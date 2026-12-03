// 徐某 ASCII 视频工坊 · Vue 3 单文件式前端逻辑（运行时编译，无需打包）
// 与 Node 服务端约定：/api/stream 返回 [4 字节长度][PNG]；/api/audio 支持 Range 拖动。
'use strict'; // 严格模式

const {createApp} = Vue; // 全局构建导出的 Vue

createApp({ // 创建应用
    data() { // 响应式状态
        return {
            health: {}, // 后端健康信息
            path: '', // 当前媒体
            pathInput: '', // 路径输入框
            isVideo: false, // 是否视频
            duration: 0, // 总时长
            status: '等待打开文件', // 状态文字
            meta: '', // 元信息
            cols: 300, // 列数
            fps: 24, // 帧率
            fill: true, // 背景填充
            volume: 80, // 音量
            encoder: 'auto', // 编码器
            quality: 1, // 质量
            mkv: false, // 封装
            hevc: false, // 编码
            audio: true, // 音频
            playing: false, // 播放中
            base: 0, // 播放起点
            t0: 0, // 计时起点
            seekVal: 0, // 进度条
            nowTick: 0, // 定时器心跳，用于刷新显示
            dragging: false, // 拖拽高亮
            uploading: false, // 上传中
            uploadPct: 0, // 上传百分比
            exporting: false, // 导出中
            exportPct: 0, // 导出百分比
            exportMsg: '长视频会自动校验帧数，绝不假报完成', // 导出文字
            abortCtl: null, // 帧流中断器
            audioSrc: '', // 音频地址
            refreshTimer: null, // 防抖计时器
            tickTimer: null, // 进度刷新计时器
        };
    },
    computed: { // 计算属性
        displayPos() { // 当前显示位置（依赖 nowTick 触发刷新）
            void this.nowTick; // 读取心跳以建立依赖
            return this.playing ? Math.min(this.duration || 1e9, this.base + (performance.now() - this.t0) / 1000) : this.base; // 计算
        },
    },
    mounted() { // 挂载后
        fetch('/api/health').then((r) => r.json()).then((h) => { // 健康检查
            this.health = h; // 保存
            this.status = h.ffmpeg ? '服务已就绪，打开视频即可开始' : '缺少 FFmpeg，无法播放/导出'; // 提示
        }).catch(() => {
            this.status = '无法连接后端服务';
        }); // 失败
        this.tickTimer = setInterval(() => { // 每 200ms
            this.nowTick = Date.now(); // 触发计算属性刷新
            if (this.playing && this.duration > 0) this.seekVal = Math.round(this.displayPos / this.duration * 1000); // 进度条
        }, 200); // 间隔
        document.addEventListener('keydown', (e) => { // 空格快捷键
            if (e.code === 'Space' && !/INPUT|SELECT|TEXTAREA/.test(document.activeElement.tagName)) {
                e.preventDefault();
                this.toggle();
            } // 播放暂停
        });
    },
    beforeUnmount() { // 卸载
        clearInterval(this.tickTimer); // 清理定时器
    },
    methods: { // 方法
        fmt(sec) {
            const s = Math.max(0, Math.floor(sec || 0));
            return String(Math.floor(s / 60)).padStart(2, '0') + ':' + String(s % 60).padStart(2, '0');
        }, // 时间格式化
        qs(obj) {
            return Object.entries(obj).map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&');
        }, // 查询串
        async probe(path) {
            const r = await fetch('/api/probe?' + this.qs({path}));
            const j = await r.json();
            if (!j || j.width <= 0) throw new Error(j.error || '无法读取媒体');
            return j;
        }, // 探测
        async openPath(path) { // 打开媒体
            if (!path) return; // 空
            try { // 捕获
                this.status = '正在读取：' + path; // 提示
                this.stop(); // 先停
                const info = await this.probe(path); // 探测
                this.path = path;
                this.pathInput = path; // 记录
                this.duration = info.duration || 0; // 时长
                this.isVideo = !/\.(png|jpe?g|bmp|gif|webp)$/i.test(path); // 类型
                this.meta = `${info.width}×${info.height} · ${info.hasAudio ? '含音频' : '无音频'}`; // 元信息
                this.seekVal = 0;
                this.base = 0; // 归零
                this.audioSrc = this.isVideo ? '/api/audio?' + this.qs({path}) : ''; // 音频
                await this.$nextTick(); // 等音频元素更新
                const au = this.$refs.audio; // 音频
                if (au) {
                    au.volume = this.volume / 100;
                    if (this.isVideo) au.src = this.audioSrc; else au.removeAttribute('src');
                } // 配置
                await this.renderOnce(0); // 首帧
                this.status = this.isVideo ? '已载入，点击播放' : '静态图片已载入'; // 状态
            } catch (e) {
                this.status = '打开失败：' + e.message;
                alert('打开失败：' + e.message);
            } // 失败
        },
        async renderOnce(t) { // 渲染单帧
            if (!this.path) return; // 没文件
            const r = await fetch('/api/frame?' + this.qs({
                path: this.path,
                t,
                cols: this.cols,
                fill: this.fill ? 1 : 0
            })); // 请求
            if (!r.ok) {
                const e = await r.json().catch(() => ({}));
                throw new Error(e.error || '渲染失败');
            } // 失败
            this.draw(await createImageBitmap(await r.blob())); // 绘制
        },
        draw(bmp) { // 绘制位图
            const cv = this.$refs.screen; // 画布
            if (!cv) return; // 未就绪
            if (cv.width !== bmp.width || cv.height !== bmp.height) {
                cv.width = bmp.width;
                cv.height = bmp.height;
            } // 调整尺寸
            const ctx = cv.getContext('2d'); // 上下文
            ctx.imageSmoothingEnabled = false; // 关闭平滑
            ctx.drawImage(bmp, 0, 0); // 绘制
        },
        async play() { // 播放
            if (!this.path || !this.isVideo || this.playing) return; // 条件
            this.playing = true; // 标记
            this.base = Math.min(this.base, this.duration || this.base); // 起点
            this.t0 = performance.now(); // 计时
            this.status = '正在播放（字符流）'; // 状态
            const au = this.$refs.audio; // 音频
            if (au && au.src) {
                try {
                    au.currentTime = this.base;
                    await au.play();
                } catch (e) { /* 浏览器可能拦截自动播放 */
                }
            } // 播放
            this.streamLoop(this.base); // 帧流
        },
        async streamLoop(start) { // 帧流循环
            const ctl = new AbortController(); // 中断器
            this.abortCtl = ctl; // 记录
            try { // 捕获
                const r = await fetch('/api/stream?' + this.qs({
                    path: this.path,
                    t: start,
                    cols: this.cols,
                    fps: this.fps,
                    fill: this.fill ? 1 : 0
                }), {signal: ctl.signal}); // 请求
                if (!r.ok) throw new Error('帧流失败'); // 失败
                const reader = r.body.getReader(); // 读流
                let buf = new Uint8Array(0); // 缓冲
                while (this.playing) { // 播放中
                    const {value, done} = await reader.read(); // 读一块
                    if (done) break; // 结束
                    if (!value || !value.length) continue; // 空块
                    const merged = new Uint8Array(buf.length + value.length); // 合并
                    merged.set(buf, 0);
                    merged.set(value, buf.length); // 复制
                    buf = merged; // 更新
                    while (buf.length >= 4) { // 解析
                        const len = new DataView(buf.buffer, buf.byteOffset, 4).getUint32(0); // 帧长
                        if (buf.length < 4 + len) break; // 不够
                        const png = buf.slice(4, 4 + len); // PNG
                        buf = buf.slice(4 + len); // 剩余
                        this.draw(await createImageBitmap(new Blob([png], {type: 'image/png'}))); // 显示
                    }
                }
                if (this.playing) {
                    this.stop();
                    this.status = '播放结束';
                } // 自然结束
            } catch (e) { // 中断/失败
                if (this.playing && e.name !== 'AbortError') {
                    this.stop();
                    this.status = '播放中断：' + e.message;
                } // 报错
            }
        },
        pause() { // 暂停
            if (!this.playing) return; // 未播放
            this.base = this.displayPos; // 记住位置
            this.playing = false; // 标记
            this.abortStream(); // 停流
            const au = this.$refs.audio;
            if (au) au.pause(); // 停音频
            this.status = '已暂停于 ' + this.fmt(this.base); // 状态
        },
        toggle() {
            this.playing ? this.pause() : this.play();
        }, // 切换
        abortStream() {
            if (this.abortCtl) {
                try {
                    this.abortCtl.abort();
                } catch (e) { /* 忽略 */
                }
                this.abortCtl = null;
            }
        }, // 中断帧流
        stop() { // 停止
            this.playing = false; // 标记
            this.abortStream(); // 停流
            const au = this.$refs.audio;
            if (au) {
                try {
                    au.pause();
                    au.currentTime = 0;
                } catch (e) { /* 忽略 */
                }
            } // 停音频
            this.base = 0;
            this.seekVal = 0; // 归零
        },
        async seek() { // 拖动进度条
            const t = this.seekVal / 1000 * (this.duration || 0); // 目标
            if (this.playing) {
                this.playing = false;
                this.abortStream();
                this.base = t;
                await this.play();
            } // 重启
            else {
                this.base = t;
                try {
                    await this.renderOnce(t);
                } catch (e) {
                    this.status = '跳转失败：' + e.message;
                }
            } // 单帧
        },
        scheduleRefresh() { // 参数变化防抖
            clearTimeout(this.refreshTimer); // 取消
            this.refreshTimer = setTimeout(async () => { // 排程
                if (!this.path) return; // 没文件
                if (this.playing) {
                    const t = this.displayPos;
                    this.playing = false;
                    this.abortStream();
                    this.base = t;
                    await this.play();
                } // 重启
                else {
                    try {
                        await this.renderOnce(this.base);
                    } catch (e) { /* 忽略 */
                    }
                } // 重绘
            }, 200); // 200ms
        },
        applyVolume() {
            const au = this.$refs.audio;
            if (au) au.volume = this.volume / 100;
        }, // 音量
        onPick(e) {
            const f = e.target.files[0];
            if (f) this.upload(f);
        }, // 选择文件
        onDrop(e) {
            this.dragging = false;
            const f = e.dataTransfer.files[0];
            if (f) this.upload(f);
        }, // 拖放
        upload(file) { // 上传
            this.uploading = true;
            this.uploadPct = 0; // 显示
            const xhr = new XMLHttpRequest(); // XHR
            xhr.open('POST', '/api/upload?' + this.qs({name: file.name})); // 请求
            xhr.upload.onprogress = (e) => {
                if (e.lengthComputable) this.uploadPct = e.loaded / e.total * 100;
            }; // 进度
            xhr.onload = () => { // 完成
                this.uploading = false; // 隐藏
                try {
                    const j = JSON.parse(xhr.responseText);
                    if (j.path) this.openPath(j.path); else alert(j.error || '上传失败');
                } catch (e) {
                    alert('上传失败');
                } // 打开
            };
            xhr.onerror = () => {
                this.uploading = false;
                alert('上传失败');
            }; // 失败
            xhr.send(file); // 发送
        },
        async exportVideo() { // 导出视频
            if (!this.path) {
                alert('请先打开视频');
                return;
            } // 校验
            if (!confirm('将按当前列数/帧率导出字符视频，输出到源文件同目录，是否继续？')) return; // 确认
            this.exporting = true;
            this.exportPct = 0;
            this.exportMsg = '正在启动…'; // 界面
            try { // 请求
                const body = {
                    path: this.path, cols: this.cols, fps: this.fps, encoder: this.encoder, quality: this.quality,
                    mkv: this.mkv, hevc: this.hevc, audio: this.audio, fill: this.fill
                }; // 参数
                const r = await fetch('/api/export', {
                    method: 'POST',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify(body)
                }); // 发送
                const j = await r.json(); // 结果
                if (!j.id) throw new Error(j.error || '启动失败'); // 失败
                this.pollExport(j.id); // 轮询
            } catch (e) {
                this.exporting = false;
                this.exportMsg = '导出失败：' + e.message;
            } // 失败
        },
        pollExport(id) { // 轮询导出
            const timer = setInterval(async () => { // 300ms
                try { // 请求
                    const j = await (await fetch('/api/export/' + id)).json(); // 状态
                    this.exportPct = j.total > 0 ? Math.min(100, j.progress / j.total * 100) : 0; // 百分比
                    this.exportMsg = j.message || ''; // 文本
                    if (j.done) { // 完成
                        clearInterval(timer);
                        this.exporting = false; // 收尾
                        this.exportPct = j.ok ? 100 : 0; // 进度
                        alert((j.ok ? '导出成功：\n' : '导出失败：\n') + j.message); // 提示
                    }
                } catch (e) {
                    clearInterval(timer);
                    this.exporting = false;
                    this.exportMsg = '查询失败：' + e.message;
                } // 失败
            }, 300); // 间隔
        },
        async savePng() { // 保存 PNG
            if (!this.path) return; // 校验
            const r = await fetch('/api/frame?' + this.qs({
                path: this.path,
                t: this.displayPos,
                cols: this.cols,
                fill: this.fill ? 1 : 0
            })); // 请求
            if (!r.ok) {
                alert('保存失败');
                return;
            } // 失败
            this.download(await r.blob(), 'xyx-ascii.png'); // 下载
        },
        async saveTxt() { // 保存 TXT
            if (!this.path) return; // 校验
            const r = await fetch('/api/text?' + this.qs({path: this.path, t: this.displayPos, cols: this.cols})); // 请求
            if (!r.ok) {
                alert('保存失败');
                return;
            } // 失败
            this.download(await r.blob(), 'xyx-ascii.txt'); // 下载
        },
        download(blob, name) { // 触发下载
            const a = document.createElement('a');
            a.href = URL.createObjectURL(blob);
            a.download = name;
            a.click(); // 链接点击
            setTimeout(() => URL.revokeObjectURL(a.href), 5000); // 释放
        },
    },
}).mount('#app'); // 挂载
