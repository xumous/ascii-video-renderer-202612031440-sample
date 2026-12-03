/**
 * 徐某 ASCII 字符视频播放器 —— 网页版前端应用（Vue3）
 *
 * 运行方式：index.html 里通过 <script src="vendor/vue.global.prod.js"> 引入 Vue3 全局构建，
 * 本文件用 Vue.createApp({...}).mount('#app') 挂载。**不依赖任何 CDN / 构建工具**，
 * 断网时把整个 node-web-vue 目录拷到目标机器照样能跑。
 *
 * 职责划分：
 *   app.js           交互与状态（打开/播放/暂停/停止/导出/进度）
 *   ascii-client.js  像素级渲染（与后端同一套图集算法）
 *   server/*.js      解码、探测、导出视频（调用本机 ffmpeg）
 *
 * 播放原理：
 *   浏览器向后端请求 /api/frames，后端用 ffmpeg 把视频解码成"列×行"的 RGB 小网格，
 *   按固定帧长流式推送；前端按 Frame-Bytes 切包，再用内嵌图集逐格画到 canvas。
 *   声音由 <audio> 指向 /api/media（支持 Range）播放原视频音轨，音量由面板控制。
 */
(function () {
    'use strict';

    // Vue3 全局构建已经挂在 window.Vue 上（本地文件，非 CDN）。
    var Vue = window.Vue;
    // 前端渲染器：负责把网格帧画成字符画、生成 TXT、把图片转成网格。
    var client = window.XuAsciiClient;

    /**
     * 把秒数格式化成 mm:ss（超过 1 小时则 h:mm:ss）。
     */
    function formatTime(seconds) {
        // 非法/负数统一显示 00:00。
        var sec = Math.floor(Number(seconds) || 0);
        if (sec < 0) sec = 0;
        // 时、分、秒拆开。
        var h = Math.floor(sec / 3600);
        var m = Math.floor((sec % 3600) / 60);
        var s = sec % 60;

        // 补零工具。
        function pad(n) {
            return n < 10 ? '0' + n : String(n);
        }

        // 超过一小时才显示小时段。
        return (h > 0 ? h + ':' : '') + pad(m) + ':' + pad(s);
    }

    /**
     * 触发浏览器下载（Blob → 临时 URL → <a download> → 释放 URL）。
     *
     * 用到的知识：浏览器只能下载"同源或 blob:"地址，所以 PNG/TXT 都在本地生成 Blob，
     * 完全不经过后端，也就不需要额外的下载接口。
     */
    function downloadBlob(blob, fileName) {
        // 生成临时对象 URL。
        var url = URL.createObjectURL(blob);
        // 创建隐藏的 a 标签。
        var a = document.createElement('a');
        a.href = url;
        a.download = fileName;
        // 插入文档后才能在某些浏览器里触发点击。
        document.body.appendChild(a);
        a.click();
        // 移除并释放，避免内存泄漏。
        document.body.removeChild(a);
        setTimeout(function revoke() {
            URL.revokeObjectURL(url);
        }, 2000);
    }

    /**
     * 数值夹到区间内（滑块/输入框可能被用户手动改成越界值）。
     */
    function clampInt(value, min, max, fallback) {
        var n = Math.round(Number(value));
        if (!Number.isFinite(n)) return fallback;
        return Math.min(max, Math.max(min, n));
    }

    // 创建 Vue 应用。
    var app = Vue.createApp({
        /**
         * 响应式数据：只有需要驱动界面的值才放这里（大块像素数据不放，避免被代理拖慢）。
         */
        data: function data() {
            return {
                // 后端返回的版本/能力信息（应用名、版本名、说明、ffmpeg 状态等）。
                info: {
                    appName: '',
                    styleName: '',
                    styleDetail: '',
                    author: '徐某',
                    ffmpeg: null,
                },
                // 白名单目录下的媒体文件（分组展示）。
                fileGroups: [],
                // 字符列数：默认 300，范围 10~800（与原版一致）。
                columns: 300,
                // 播放帧率：默认 24，范围 1~60。
                fps: 24,
                // 音量：默认 50（0~100）。
                volume: 50,
                // 背景颜色填充开关：默认开。
                fill: true,
                // 当前打开的媒体绝对路径（空表示没打开）。
                currentPath: '',
                // 当前文件名（只用于显示）。
                fileName: '',
                // 媒体类型：video / image。
                kind: '',
                // 媒体信息：宽高、时长、是否有音轨。
                media: {width: 0, height: 0, duration: 0, hasAudio: false, fps: 0, error: ''},
                // 播放状态。
                playing: false,
                paused: false,
                // 当前帧流从第几秒开始（暂停续播用）。
                seekBase: 0,
                // 本次流已渲染的帧数（用于算播放位置）。
                playedFrames: 0,
                // 源视频时长（秒），图片为 0。
                duration: 0,
                // 状态栏左侧提示。
                statusText: '就绪：打开视频或图片后开始逐帧转换',
                // 是否已经有可保存的画面（决定 PNG/TXT 按钮是否可用）。
                hasFrame: false,
                // 导出对话框显隐。
                showExport: false,
                // 导出表单。
                exportForm: {
                    name: '',
                    hevc: false,
                    matroska: false,
                    fps: 24,
                    columns: 300,
                    quality: 1,
                    encoder: 'auto',
                    audio: true,
                    fill: true,
                },
                // 当前导出任务快照。
                job: null,
                // 是否正在导出（决定按钮禁用与轮询）。
                exporting: false,
            };
        },

        /**
         * 计算属性：所有由其它状态推导出来的展示值。
         */
        computed: {
            /**
             * 当前字符布局：列数、行数、输出像素尺寸。
             * 行数按原视频宽高比换算（与后端/原版完全同一公式）。
             */
            layout: function layout() {
                // 列数夹到 10~800。
                var cols = clampInt(this.columns, 10, 800, 300);
                // 源宽高（没有媒体时为 0）。
                var w = this.media.width || 0;
                var h = this.media.height || 0;
                // 没有媒体时行数为 0，界面显示 0×0。
                var rows = w > 0 && h > 0 ? client.rowCount(w, h, cols) : 0;
                // 返回布局信息。
                return {
                    columns: cols,
                    rows: rows,
                    width: cols * client.cellW,
                    height: rows * client.cellH,
                };
            },
            // 导出对话框里预计的行数（按导出表单的列数算）。
            exportRows: function exportRows() {
                var cols = clampInt(this.exportForm.columns, 10, 800, 300);
                var w = this.media.width || 0;
                var h = this.media.height || 0;
                return w > 0 && h > 0 ? client.rowCount(w, h, cols) : 0;
            },
            // 分辨率文案。
            mediaText: function mediaText() {
                if (this.media.width > 0 && this.media.height > 0) return this.media.width + '×' + this.media.height;
                return '—';
            },
            // 时长文案。
            durationText: function durationText() {
                if (this.duration > 0) return formatTime(this.duration);
                return this.kind === 'image' ? '静态图片' : '—';
            },
            // 当前播放位置文案。
            positionText: function positionText() {
                // 起播秒 + 已渲染帧数/帧率。
                var pos = this.seekBase + this.playedFrames / Math.max(1, this.fps);
                return formatTime(pos);
            },
            // 可选文件总数（用于提示）。
            fileCount: function fileCount() {
                var total = 0;
                (this.fileGroups || []).forEach(function sum(group) {
                    total += group.files.length;
                });
                return total;
            },
            // 是否有音轨（决定音量滑块是否可用）。
            hasAudio: function hasAudio() {
                return Boolean(this.media && this.media.hasAudio);
            },
        },

        /**
         * 实例创建后：初始化非响应式成员。
         *
         * 为什么不在 data 里声明它们：AbortController、Uint8Array 帧数据、
         * Audio 元素、定时器都不需要驱动视图，放进 data 会被 Vue 做深层代理，
         * 每帧几十万次代理访问会明显掉帧。
         */
        created: function created() {
            // 帧流的中断控制器（停止/暂停/切换参数时用）。
            this.frameAbort = null;
            // 最近一帧网格数据（保存 PNG/TXT 用）。
            this.grid = null;
            // 最近一帧的列/行数（与 grid 配套）。
            this.gridCols = 0;
            this.gridRows = 0;
            // 音频元素（延迟创建，避免没有音轨时也占资源）。
            this.audioEl = null;
            // 导出进度轮询定时器。
            this.pollTimer = null;
            // 当前加载的图片元素（静态图模式下用于重新渲染）。
            this.imageEl = null;
        },

        /**
         * 挂载完成：拉取版本信息与文件列表，并注册快捷键。
         */
        mounted: function mounted() {
            // 拉版本信息（应用名/说明/ffmpeg 状态/范围常量）。
            this.loadVersion();
            // 拉白名单目录下的文件清单。
            this.loadFileList();
            // 快捷键：空格播放/暂停，Ctrl+O 打开，Ctrl+S 保存 PNG，Ctrl+T 导出 TXT，Ctrl+E 导出视频。
            var self = this;
            this.keyHandler = function keyHandler(event) {
                // 正在输入框里打字时不抢键（否则空格会变成播放/暂停）。
                var tag = (event.target && event.target.tagName) || '';
                if (tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA') return;
                // Ctrl 组合键。
                if (event.ctrlKey || event.metaKey) {
                    var key = event.key.toLowerCase();
                    if (key === 'o') {
                        event.preventDefault();
                        self.pickFile();
                        return;
                    }
                    if (key === 's') {
                        event.preventDefault();
                        self.savePng();
                        return;
                    }
                    if (key === 't') {
                        event.preventDefault();
                        self.saveTxt();
                        return;
                    }
                    if (key === 'e') {
                        event.preventDefault();
                        self.openExport();
                        return;
                    }
                    return;
                }
                // 空格：播放/暂停。
                if (event.code === 'Space') {
                    event.preventDefault();
                    self.togglePlay();
                }
            };
            window.addEventListener('keydown', this.keyHandler);
        },

        /**
         * 卸载前清理：中断帧流、停止轮询、注销快捷键，避免"关页面还在后台解码"。
         */
        beforeUnmount: function beforeUnmount() {
            // 中断帧流。
            this.abortStream();
            // 停止音频。
            this.stopAudio();
            // 停止轮询。
            if (this.pollTimer) clearTimeout(this.pollTimer);
            // 注销快捷键。
            window.removeEventListener('keydown', this.keyHandler);
        },

        /**
         * 所有交互方法。
         */
        methods: {
            // -----------------------------------------------------------------
            // 一、初始化
            // -----------------------------------------------------------------

            /**
             * 读取 /api/version：应用名、版本说明、列数/帧率范围、ffmpeg 状态。
             */
            loadVersion: function loadVersion() {
                var self = this;
                fetch('/api/version')
                    .then(function parse(res) {
                        return res.json();
                    })
                    .then(function apply(res) {
                        // 整体保存，模板直接读 info.*。
                        self.info = res;
                        // 用后端给的默认值初始化列数与帧率（保证与 SPEC 一致）。
                        if (res.columns) self.columns = res.columns.default || 300;
                        if (res.fps) self.fps = res.fps.default || 24;
                        // 导出表单也同步默认值。
                        self.exportForm.fps = self.fps;
                        self.exportForm.columns = self.columns;
                        // ffmpeg 缺失时直接在状态栏提示。
                        if (res.ffmpeg && !res.ffmpeg.found) {
                            self.statusText = '未找到 ffmpeg：播放与导出不可用，请把 ffmpeg 放进 node-web-vue/ffmpeg/ 目录';
                        }
                    })
                    .catch(function onError() {
                        // 版本接口失败不致命，界面仍可用（只是没有说明文字）。
                        self.statusText = '无法读取版本信息（服务是否已启动？）';
                    });
            },

            /**
             * 读取 /api/list：白名单目录下的媒体文件，填充"服务器文件"下拉。
             */
            loadFileList: function loadFileList() {
                var self = this;
                fetch('/api/list')
                    .then(function parse(res) {
                        return res.json();
                    })
                    .then(function apply(res) {
                        self.fileGroups = res.groups || [];
                    })
                    .catch(function onError() {
                        self.fileGroups = [];
                    });
            },

            // -----------------------------------------------------------------
            // 二、打开文件（本地选择 / 拖拽 / 服务器列表）
            // -----------------------------------------------------------------

            /**
             * 触发隐藏的 <input type="file">。
             */
            pickFile: function pickFile() {
                // 清空上次选择，保证选同一个文件也会触发 change。
                this.$refs.fileInput.value = '';
                this.$refs.fileInput.click();
            },

            /**
             * 选择本地文件后的处理：上传到服务端，再用返回的路径打开。
             *
             * 为什么必须上传：浏览器出于安全限制拿不到本地文件路径，
             * 而后端 ffmpeg 需要真实文件才能解码，所以走一次上传（落 uploads/ 目录）。
             */
            onFileInput: function onFileInput(event) {
                var file = event.target.files && event.target.files[0];
                if (file) this.uploadFile(file);
            },

            /**
             * 把 File 对象以原始二进制上传（不构造 multipart，服务端实现最简单）。
             */
            uploadFile: function uploadFile(file) {
                var self = this;
                // 状态栏提示进度（上传大文件时用户知道没卡住）。
                this.statusText = '正在上传 ' + file.name + '（' + Math.round(file.size / 1024 / 1024) + ' MB）…';
                fetch('/api/upload?name=' + encodeURIComponent(file.name), {
                    method: 'POST',
                    body: file,
                    headers: {'Content-Type': 'application/octet-stream'},
                })
                    .then(function parse(res) {
                        return res.json();
                    })
                    .then(function apply(res) {
                        // 失败抛错，统一在 catch 里显示。
                        if (!res.ok) throw new Error(res.error || '上传失败');
                        // 上传成功后直接打开。
                        self.openMedia(res.path, res);
                        // 刷新文件列表，新上传的文件会出现在下拉里。
                        self.loadFileList();
                    })
                    .catch(function onError(err) {
                        self.statusText = '上传失败：' + err.message;
                    });
            },

            /**
             * 拖拽：阻止浏览器默认的"打开文件"行为。
             */
            onDragOver: function onDragOver() {
                // 仅用于触发 :dragover.prevent，无需其它处理。
            },

            /**
             * 放下文件：与"打开"走同一条上传流程。
             */
            onDrop: function onDrop(event) {
                var file = event.dataTransfer && event.dataTransfer.files && event.dataTransfer.files[0];
                if (file) this.uploadFile(file);
            },

            /**
             * 从"服务器文件"下拉里选择：直接按路径打开，不需要上传。
             */
            onSelectFile: function onSelectFile(event) {
                var path = event.target.value;
                if (path) this.openMedia(path);
            },

            /**
             * 打开任意媒体路径（视频或图片）。
             *
             * @param {string} path 白名单目录内的绝对路径
             * @param {object} [uploaded] 上传接口的返回值（可选，用于少一次探测请求）
             */
            openMedia: function openMedia(path, uploaded) {
                var self = this;
                // 切文件前先停掉旧的播放（否则旧帧流会继续往画布上画）。
                this.stopPlayback();
                // 记录当前文件。
                this.currentPath = path;
                this.fileName = path.split(/[\\/]/).pop() || path;
                // 新文件没有可保存的画面。
                this.hasFrame = false;
                this.grid = null;
                this.imageEl = null;
                this.kind = '';
                this.media = {width: 0, height: 0, duration: 0, hasAudio: false, fps: 0, error: ''};
                this.duration = 0;
                this.statusText = '正在读取媒体信息…';
                // 上传接口已经带了媒体信息就直接用，避免再探测一次。
                if (uploaded && uploaded.media) {
                    this.kind = uploaded.kind || 'video';
                    this.applyMedia(uploaded.media, uploaded.name || this.fileName);
                    return;
                }
                // 其它情况走 /api/probe。
                fetch('/api/probe?path=' + encodeURIComponent(path) + '&columns=' + this.columns)
                    .then(function parse(res) {
                        return res.json();
                    })
                    .then(function apply(res) {
                        // 探测失败给出明确原因（例如没有视频流）。
                        if (!res.ok) throw new Error(res.error || (res.media && res.media.error) || '无法读取该文件');
                        // 记录类型。
                        self.kind = res.kind || 'video';
                        // 图片：用浏览器加载并渲染。
                        if (res.kind === 'image') {
                            self.loadImage(path, res.name || self.fileName);
                            return;
                        }
                        // 视频：保存媒体信息，等用户点播放。
                        self.applyMedia(res.media, res.name || self.fileName);
                    })
                    .catch(function onError(err) {
                        self.statusText = '打开失败：' + err.message;
                        self.currentPath = '';
                    });
            },

            /**
             * 应用媒体信息（视频路径）。
             */
            applyMedia: function applyMedia(media, name) {
                // 保存宽高/时长/音轨信息。
                this.media = media;
                this.duration = media.duration || 0;
                this.kind = 'video';
                // 文件名以服务端返回为准（上传重名时可能带 _1）。
                if (name) this.fileName = name;
                // 记录起播点，等待播放。
                this.seekBase = 0;
                this.playedFrames = 0;
                // 状态栏提示（含字符布局）。
                this.statusText = '已打开 ' + this.fileName + '：' + this.mediaText + '，' + this.layout.columns + ' 列 × ' + this.layout.rows + ' 行，点击播放';
                // 视频若没有音轨，音量滑块置灰不影响。
            },

            /**
             * 加载静态图片：用 <img> 读进浏览器，再用离屏 canvas 缩成网格后绘制。
             */
            loadImage: function loadImage(path, name) {
                var self = this;
                // 新建图片对象。
                var img = new Image();
                // 加载成功：拿原始宽高、渲染字符画。
                img.onload = function onLoad() {
                    // 保存图片元素，改列数/背景填充时可以重新渲染。
                    self.imageEl = img;
                    // 用图片自然尺寸充当"源分辨率"，保证行数换算比例正确。
                    self.media = {
                        width: img.naturalWidth,
                        height: img.naturalHeight,
                        duration: 0,
                        hasAudio: false,
                        fps: 0,
                        error: '',
                    };
                    // 静态图不需要播放。
                    self.duration = 0;
                    self.kind = 'image';
                    if (name) self.fileName = name;
                    // 渲染到画布。
                    self.renderImage();
                    // 状态提示。
                    self.statusText = '图片已转为字符画：' + self.layout.columns + ' 列 × ' + self.layout.rows + ' 行（改列数会重新渲染）';
                };
                // 加载失败：给出可读提示。
                img.onerror = function onError() {
                    self.statusText = '图片加载失败：' + name;
                    self.currentPath = '';
                };
                // 走 /api/media（白名单校验后再返回文件内容）。
                img.src = '/api/media?path=' + encodeURIComponent(path);
            },

            /**
             * 把当前图片渲染成字符画（图片缩放 → 网格 → 逐格绘制）。
             */
            renderImage: function renderImage() {
                // 没有图片就直接返回。
                if (!this.imageEl) return;
                // 当前布局。
                var cols = this.layout.columns;
                var rows = this.layout.rows;
                // 行数为 0 说明宽高信息还没准备好。
                if (rows <= 0) return;
                // 图片缩放到网格尺寸并取像素。
                var grid = client.imageToGrid(this.imageEl, cols, rows);
                // 保存网格，供保存 PNG/TXT 使用。
                this.grid = grid;
                this.gridCols = cols;
                this.gridRows = rows;
                // 绘制到画布。
                client.renderTo(this.$refs.canvas, grid, cols, rows, this.fill);
                // 有画面了，按钮可用。
                this.hasFrame = true;
            },

            // -----------------------------------------------------------------
            // 三、播放控制
            // -----------------------------------------------------------------

            /**
             * 播放/暂停切换。
             */
            togglePlay: function togglePlay() {
                // 播放中 → 暂停；否则 → 播放（含暂停后继续）。
                if (this.playing) this.pause();
                else this.play();
            },

            /**
             * 开始（或继续）播放。
             */
            play: function play() {
                // 没有打开文件就不做任何事。
                if (!this.currentPath) return;
                // 图片是静态的，不进入帧流。
                if (this.kind === 'image') {
                    this.statusText = '静态图片不需要播放（可直接保存 PNG / 导出 TXT）';
                    return;
                }
                // 已经在播就不用重复启动。
                if (this.playing) return;
                // 暂停后续播从暂停点开始，否则从头开始。
                var seek = this.paused ? this.seekBase : 0;
                // 启动帧流。
                this.startStream(seek);
                // 启动音频（有音轨才播）。
                this.startAudio(seek);
                // 更新状态。
                this.playing = true;
                this.paused = false;
                this.statusText = '播放中：' + this.layout.columns + ' 列 × ' + this.layout.rows + ' 行，' + this.fps + ' fps';
            },

            /**
             * 暂停：中断帧流并记住当前位置。
             */
            pause: function pause() {
                // 当前绝对位置 = 起播点 + 已播帧数/帧率。
                var pos = this.seekBase + this.playedFrames / Math.max(1, this.fps);
                // 中断帧流（后端收到断开事件会杀掉解码进程，不浪费 CPU）。
                this.abortStream();
                // 暂停音频。
                this.stopAudio();
                // 更新状态。
                this.playing = false;
                this.paused = true;
                this.seekBase = pos;
                this.playedFrames = 0;
                this.statusText = '已暂停于 ' + formatTime(pos) + '，再次点击「播放」继续';
            },

            /**
             * 停止：中断播放、回到起点、清空画面。
             */
            stop: function stop() {
                // 先停播放与音频。
                this.stopPlayback();
                // 重置位置。
                this.seekBase = 0;
                this.playedFrames = 0;
                // 清空画面与可保存状态。
                this.grid = null;
                this.hasFrame = false;
                // 画布涂黑。
                this.clearCanvas();
                // 状态提示。
                this.statusText = '已停止：画面已清空，可重新播放或选择其它文件';
            },

            /**
             * 停止播放（内部复用）：中断帧流 + 停音频 + 复位标志。
             */
            stopPlayback: function stopPlayback() {
                this.abortStream();
                this.stopAudio();
                this.playing = false;
                this.paused = false;
            },

            /**
             * 中断当前帧流。
             */
            abortStream: function abortStream() {
                if (this.frameAbort) {
                    try {
                        // abort 会让 fetch 的 read 抛 AbortError，被下面的 catch 忽略。
                        this.frameAbort.abort();
                    } catch (err) {
                        // 已结束的控制器再 abort 也不会出错，这里只是保险。
                    }
                    // 清空引用，避免误用旧的控制器。
                    this.frameAbort = null;
                }
            },

            /**
             * 把画布涂黑（停止时用）。
             */
            clearCanvas: function clearCanvas() {
                var canvas = this.$refs.canvas;
                if (!canvas) return;
                // 至少给个可见尺寸，避免 0×0 画布报错。
                if (!canvas.width || !canvas.height) {
                    canvas.width = 16;
                    canvas.height = 16;
                }
                var ctx = canvas.getContext('2d');
                ctx.fillStyle = '#000';
                ctx.fillRect(0, 0, canvas.width, canvas.height);
            },

            /**
             * 启动帧流：从 seek 秒开始请求 /api/frames，边收边画。
             */
            startStream: function startStream(seek) {
                var self = this;
                // 先中断可能存在的旧流。
                this.abortStream();
                // 新建控制器。
                var controller = new AbortController();
                this.frameAbort = controller;
                // 记录起播点（暂停续播以它为基准）。
                this.seekBase = seek;
                this.playedFrames = 0;
                // 请求地址：路径、列数、帧率、起播点全部作为参数传给后端。
                var url = '/api/frames?path=' + encodeURIComponent(this.currentPath)
                    + '&columns=' + this.columns
                    + '&fps=' + this.fps
                    + '&seek=' + seek.toFixed(3);
                // 发起请求（流式响应）。
                fetch(url, {signal: controller.signal})
                    .then(function onResponse(res) {
                        // 非 200：后端返回 JSON 错误，转成异常。
                        if (!res.ok) {
                            return res.json().then(function throwErr(json) {
                                throw new Error(json.error || ('帧流失败 ' + res.status));
                            });
                        }
                        // 从响应头读出网格尺寸与每帧字节数。
                        var cols = Number(res.headers.get('X-Xu-Cols')) || 0;
                        var rows = Number(res.headers.get('X-Xu-Rows')) || 0;
                        var frameBytes = Number(res.headers.get('X-Xu-Frame-Bytes')) || 0;
                        // 头信息不全说明服务版本不匹配，直接报错。
                        if (!cols || !rows || !frameBytes) throw new Error('帧流响应缺少网格参数');
                        // 记录尺寸（保存 PNG/TXT 依赖它）。
                        self.gridCols = cols;
                        self.gridRows = rows;
                        // 后端给的时长（源文件时长）用于进度显示。
                        var duration = Number(res.headers.get('X-Xu-Duration')) || 0;
                        if (duration > 0) self.duration = duration;
                        // 取流读取器。
                        var reader = res.body.getReader();
                        // 未凑满一帧的残余数据。
                        var carry = new Uint8Array(0);

                        // 递归读取下一块（用 Promise 链避免 while+await 的老浏览器兼容问题）。
                        function pump() {
                            return reader.read().then(function onChunk(result) {
                                // 流结束：收尾。
                                if (result.done) {
                                    self.onStreamEnd();
                                    return;
                                }
                                // 本次收到的数据块。
                                var chunk = result.value;
                                // 拼上前一次残余。
                                var buf;
                                if (carry.length > 0) {
                                    buf = new Uint8Array(carry.length + chunk.length);
                                    buf.set(carry, 0);
                                    buf.set(chunk, carry.length);
                                } else {
                                    // 没有残余就零拷贝直接用原始块。
                                    buf = chunk;
                                }
                                // 依次切出完整帧。
                                var offset = 0;
                                while (buf.length - offset >= frameBytes) {
                                    // 一帧的视图（不复制）。
                                    var frame = buf.subarray(offset, offset + frameBytes);
                                    // 渲染这一帧。
                                    self.onFrame(frame, cols, rows);
                                    // 前进一帧。
                                    offset += frameBytes;
                                }
                                // 保存残余（必须复制，因为 buf 可能被回收）。
                                carry = buf.slice(offset);
                                // 继续读下一块。
                                return pump();
                            });
                        }

                        // 启动读取。
                        return pump();
                    })
                    .catch(function onError(err) {
                        // 用户主动中断（暂停/停止/切参数）不算错误。
                        if (err && err.name === 'AbortError') return;
                        // 播放状态复位并提示。
                        self.playing = false;
                        self.paused = false;
                        self.stopAudio();
                        self.statusText = '播放失败：' + (err && err.message ? err.message : err);
                    });
            },

            /**
             * 渲染一帧网格数据。
             */
            onFrame: function onFrame(frame, cols, rows) {
                // 保存最近一帧（保存 PNG/TXT 与背景填充切换都用它）。
                this.grid = frame;
                // 帧计数用于播放位置。
                this.playedFrames += 1;
                // 绘制到画布（渲染器内部复用 ImageData，避免每帧分配大块内存）。
                client.renderTo(this.$refs.canvas, frame, cols, rows, this.fill);
                // 标记已有画面。
                this.hasFrame = true;
            },

            /**
             * 帧流自然结束（视频播完）。
             */
            onStreamEnd: function onStreamEnd() {
                // 已经停止/暂停的场合不重复提示。
                if (!this.playing) return;
                // 复位播放状态。
                this.playing = false;
                this.paused = false;
                // 停止音频。
                this.stopAudio();
                // 位置回到起点，方便再播一次。
                this.seekBase = 0;
                this.playedFrames = 0;
                // 提示完成。
                this.statusText = '播放结束：共 ' + this.gridRows + ' 行 × ' + this.gridCols + ' 列（可保存 PNG / 导出 TXT / 导出视频）';
            },

            // -----------------------------------------------------------------
            // 四、音频
            // -----------------------------------------------------------------

            /**
             * 启动原视频声音（<audio> 指向 /api/media，支持 Range）。
             *
             * 说明：浏览器只允许用户手势触发 play()，本方法都由按钮点击链式调用，
             * 所以不会被自动播放策略拦截；万一被拦截也只是静音，不影响画面。
             */
            startAudio: function startAudio(seek) {
                // 没有音轨就不播。
                if (!this.media.hasAudio) return;
                // 延迟创建音频元素。
                if (!this.audioEl) this.audioEl = new Audio();
                var audio = this.audioEl;
                // 设置音源（每次重新设置都会从头加载，正好用于 seek）。
                audio.src = '/api/media?path=' + encodeURIComponent(this.currentPath);
                // 音量 0~100 → 0~1。
                audio.volume = Math.min(1, Math.max(0, this.volume / 100));
                // 元数据加载完成后再定位与播放，避免 currentTime 设置无效。
                audio.onloadedmetadata = function onMeta() {
                    try {
                        // 定位到起播点。
                        audio.currentTime = seek;
                    } catch (err) {
                        // 极少数格式不支持跳转，忽略即可（从 0 开始播）。
                    }
                    // 开始播放；被浏览器策略拦截时静默失败。
                    audio.play().catch(function ignore() { /* 静音播放即可，不影响字符画 */
                    });
                };
            },

            /**
             * 停止音频。
             */
            stopAudio: function stopAudio() {
                if (this.audioEl) {
                    try {
                        this.audioEl.pause();
                    } catch (err) {
                        // 忽略：音频可能还没加载。
                    }
                }
            },

            /**
             * 音量变化：直接作用到音频元素（无需重启播放）。
             */
            onVolumeChange: function onVolumeChange() {
                if (this.audioEl) this.audioEl.volume = Math.min(1, Math.max(0, this.volume / 100));
            },

            // -----------------------------------------------------------------
            // 五、参数变化（列数 / 帧率 / 背景填充）
            // -----------------------------------------------------------------

            /**
             * 列数变化：图片重渲染；视频在播放中则按新列数重启帧流。
             */
            onColumnsChange: function onColumnsChange() {
                // 夹到 10~800（用户可能在数字框里输入越界值）。
                this.columns = clampInt(this.columns, 10, 800, 300);
                // 图片模式：直接重画。
                if (this.kind === 'image') {
                    this.renderImage();
                    return;
                }
                // 没有打开视频时只需更新状态栏（layout 是计算属性，会自动变）。
                if (!this.currentPath || !this.media.width) return;
                // 播放中：按新列数从当前位置重启帧流。
                if (this.playing) {
                    var pos = this.seekBase + this.playedFrames / Math.max(1, this.fps);
                    this.startStream(pos);
                    this.startAudio(pos);
                }
                // 提示新布局。
                this.statusText = '列数已调整为 ' + this.layout.columns + '，行数 ' + this.layout.rows + '（' + this.layout.width + '×' + this.layout.height + ' px）';
            },

            /**
             * 帧率变化：播放中需要重启帧流（后端 fps 参数变了）。
             */
            onFpsChange: function onFpsChange() {
                // 夹到 1~60。
                this.fps = clampInt(this.fps, 1, 60, 24);
                if (this.playing) {
                    // 位置按"当前帧数/旧帧率"换算后重启，避免时间跳变。
                    var pos = this.seekBase + this.playedFrames / Math.max(1, this.fps);
                    this.startStream(pos);
                    this.startAudio(pos);
                }
                this.statusText = '帧率已调整为 ' + this.fps + ' fps';
            },

            /**
             * 背景填充开关变化：用同一帧网格重画，不必重新解码。
             */
            onFillChange: function onFillChange() {
                if (!this.grid) return;
                // 有网格就立即重绘（图片/视频统一处理）。
                client.renderTo(this.$refs.canvas, this.grid, this.gridCols, this.gridRows, this.fill);
                this.statusText = this.fill ? '已开启背景颜色填充' : '已关闭背景填充（纯黑底，只显示彩色笔画）';
            },

            // -----------------------------------------------------------------
            // 六、保存 PNG / 导出 TXT
            // -----------------------------------------------------------------

            /**
             * 保存当前字符画为 PNG。
             *
             * 为什么用 canvas.toBlob：画布上就是最终像素结果，
             * 直接导出的 PNG 与预览逐像素一致，不需要后端再渲染一遍。
             */
            savePng: function savePng() {
                var self = this;
                var canvas = this.$refs.canvas;
                // 没有画面时按钮本来就是禁用的，这里再兜一层。
                if (!this.hasFrame || !canvas) return;
                // 文件名：原文件名 + -ascii.png。
                var base = (this.fileName || 'ascii').replace(/\.[^.]+$/, '');
                canvas.toBlob(function onBlob(blob) {
                    if (!blob) {
                        self.statusText = '保存 PNG 失败：无法生成图片数据';
                        return;
                    }
                    downloadBlob(blob, base + '-ascii.png');
                    self.statusText = '已保存 PNG：' + base + '-ascii.png（' + canvas.width + '×' + canvas.height + '）';
                }, 'image/png');
            },

            /**
             * 把当前画面导出为 TXT 字符画。
             */
            saveTxt: function saveTxt() {
                // 没有网格就没有字符画。
                if (!this.grid) return;
                // 用前端渲染器把网格转成文本（与画面同一套查表逻辑）。
                var text = client.textArt(this.grid, this.gridCols, this.gridRows);
                // UTF-8 编码成 Blob（加 BOM 让 Windows 记事本正确识别中文/符号）。
                var blob = new Blob(['\ufeff' + text], {type: 'text/plain;charset=utf-8'});
                // 文件名。
                var base = (this.fileName || 'ascii').replace(/\.[^.]+$/, '');
                downloadBlob(blob, base + '-ascii.txt');
                // 状态提示（含字符行列数）。
                this.statusText = '已导出 TXT：' + base + '-ascii.txt（' + this.gridCols + ' 列 × ' + this.gridRows + ' 行）';
            },

            // -----------------------------------------------------------------
            // 七、导出视频
            // -----------------------------------------------------------------

            /**
             * 打开导出对话框，并用当前参数预填表单。
             */
            openExport: function openExport() {
                // 没有打开文件时不能导出。
                if (!this.currentPath) return;
                // 图片不能导出视频。
                if (this.kind === 'image') {
                    this.statusText = '图片不支持导出视频，请打开视频文件';
                    return;
                }
                // 默认输出名：原文件名 + -ascii。
                this.exportForm.name = (this.fileName || 'ascii-video').replace(/\.[^.]+$/, '') + '-ascii';
                // 帧率/列数/背景填充沿用面板当前值。
                this.exportForm.fps = this.fps;
                this.exportForm.columns = this.columns;
                this.exportForm.fill = this.fill;
                // 清空上次任务显示。
                this.job = null;
                this.exporting = false;
                // 显示对话框。
                this.showExport = true;
            },

            /**
             * 开始导出：创建后端任务，然后轮询进度。
             */
            startExport: function startExport() {
                var self = this;
                if (this.exporting) return;
                // 表单数值先夹到合法范围，避免后端返回参数错误。
                this.exportForm.fps = clampInt(this.exportForm.fps, 1, 60, 24);
                this.exportForm.columns = clampInt(this.exportForm.columns, 10, 800, 300);
                // 构建请求体。
                var body = {
                    path: this.currentPath,
                    name: this.exportForm.name || ((this.fileName || 'ascii-video').replace(/\.[^.]+$/, '') + '-ascii'),
                    columns: this.exportForm.columns,
                    fps: this.exportForm.fps,
                    encoder: this.exportForm.encoder,
                    hevc: this.exportForm.hevc,
                    matroska: this.exportForm.matroska,
                    quality: this.exportForm.quality,
                    fill: this.exportForm.fill,
                    audio: this.exportForm.audio,
                };
                // 状态提示。
                this.statusText = '已提交导出任务，正在准备…';
                this.exporting = true;
                this.job = null;
                // 创建任务。
                fetch('/api/export', {
                    method: 'POST',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify(body),
                })
                    .then(function parse(res) {
                        return res.json();
                    })
                    .then(function apply(res) {
                        if (!res.ok) throw new Error(res.error || '创建导出任务失败');
                        // 保存任务快照并开始轮询。
                        self.job = res.job;
                        self.pollJob();
                    })
                    .catch(function onError(err) {
                        // 失败：复位状态并显示原因。
                        self.exporting = false;
                        self.job = {status: 'error', percent: 0, message: '创建任务失败', error: err.message};
                        self.statusText = '导出失败：' + err.message;
                    });
            },

            /**
             * 轮询导出进度（每 600ms 一次）。
             *
             * 为什么用轮询而不是 WebSocket：进度接口极轻（几百字节 JSON），
             * 轮询实现简单、断线自动恢复，也不需要服务端维护长连接。
             */
            pollJob: function pollJob() {
                var self = this;
                // 清掉旧的定时器，避免重复轮询。
                if (this.pollTimer) clearTimeout(this.pollTimer);
                // 没有任务就不轮询。
                if (!this.job || !this.job.id) return;
                // 已结束的任务不再轮询。
                if (this.job.status === 'done' || this.job.status === 'error' || this.job.status === 'cancelled') return;
                // 600ms 后再查。
                this.pollTimer = setTimeout(function tick() {
                    fetch('/api/export/status?id=' + encodeURIComponent(self.job.id))
                        .then(function parse(res) {
                            return res.json();
                        })
                        .then(function apply(res) {
                            // 任务被服务端清理（重启等）时停止轮询。
                            if (!res.ok) {
                                self.exporting = false;
                                self.statusText = '进度查询失败：' + (res.error || '任务不存在');
                                return;
                            }
                            // 更新快照。
                            self.job = res.job;
                            // 状态栏同步显示。
                            self.statusText = '导出中 ' + res.job.percent + '%：' + res.job.message;
                            // 结束态：停止轮询并给出最终提示。
                            if (res.job.status === 'done') {
                                self.exporting = false;
                                self.statusText = '导出完成：' + res.job.outputName + '（' + res.job.frames + ' 帧，编码器 ' + res.job.encoder + '）';
                                return;
                            }
                            if (res.job.status === 'error') {
                                self.exporting = false;
                                self.statusText = '导出失败：' + (res.job.error ? res.job.error.split('\n')[0] : '未知错误');
                                return;
                            }
                            if (res.job.status === 'cancelled') {
                                self.exporting = false;
                                self.statusText = '已取消导出（临时文件已删除，原文件未受影响）';
                                return;
                            }
                            // 还在跑：继续轮询。
                            self.pollJob();
                        })
                        .catch(function onError(err) {
                            // 网络抖动：稍后重试，不直接判定失败。
                            self.statusText = '进度查询异常，稍后重试：' + err.message;
                            self.pollJob();
                        });
                }, 600);
            },

            /**
             * 取消导出。
             */
            cancelExport: function cancelExport() {
                var self = this;
                if (!this.job || !this.job.id) return;
                // 通知后端置取消标志并杀掉子进程。
                fetch('/api/export/cancel?id=' + encodeURIComponent(this.job.id), {method: 'POST'})
                    .then(function parse(res) {
                        return res.json();
                    })
                    .then(function apply(res) {
                        // 更新快照，轮询会继续直到状态变成 cancelled。
                        if (res.ok && res.job) self.job = res.job;
                        self.statusText = '正在取消导出…';
                        self.pollJob();
                    })
                    .catch(function onError(err) {
                        self.statusText = '取消失败：' + err.message;
                    });
            },
        },
    });

    // 挂载到 #app（index.html 里的根节点）。
    app.mount('#app');
})();
