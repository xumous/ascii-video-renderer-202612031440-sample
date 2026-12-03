'use strict'; // 严格模式：页面逻辑里有大量定时器与异步回调，严格模式能提前暴露拼写错误

/**
 * 徐某 ASCII 字符视频 · 微信小程序版 —— 主页面逻辑
 *
 * 功能对照 SPEC 第 1 节（能保留的都保留）：
 *   * 选择视频（wx.chooseMedia）→ <video> 播放原声；
 *   * 字符画用 <canvas type="2d"> 逐格绘制，画面比例始终与原视频一致；
 *   * 列数滑块 10~800（默认 300）、帧率 1~60（默认 12）、背景填充开关；
 *   * 播放/暂停/停止、保存 PNG（canvasToTempFilePath + saveImageToPhotosAlbum）；
 *   * 导出 TXT（写入小程序用户目录，可分享或复制路径）；
 *   * 导出字符视频（H.264/HEVC、MP4/MKV）—— 小程序里没有 ffmpeg，
 *     由局域网内的导出服务（server/，端口 17326）完成，这里负责上传、轮询、下载、取消。
 *
 * 为什么预览要靠服务端抓帧：
 *   小程序运行环境不提供“从 <video> 读像素”的能力（Canvas 2D 的 drawImage 不接受 video 组件，
 *   也没有任何 getFrameData 接口）。所以把“按时间点抓一帧、缩成列×行网格”放到导出服务里做，
 *   小程序用当前播放时间算出帧号去请求，再交给本地同一套图集渲染算法画字符画。
 *   这样预览的像素与导出的视频来自同一个 renderGrid 实现，视觉完全一致。
 *
 * 性能取舍：
 *   1. 帧缓存 + 并发上限（最多 2 个在途请求）+ 预取后面 2 帧，尽量让播放不卡；
 *   2. 高频数据（缓存、帧号、上下文）不放 data，避免 setData 序列化开销；
 *   3. ticker 用 canvas.requestAnimationFrame，绘制只在“目标帧号变化”时发生。
 */

// 字符画渲染算法（与 Python / Node 服务端同一套数学）
const ascii = require('../../utils/ascii.js');
// 图集与版本信息
const atlas = require('../../utils/atlas.js');
// 导出服务客户端（上传/抓帧/导出/轮询/取消/下载）
const svc = require('../../utils/ffmpeg-service.js');

// 默认列数：与原版滑块默认值一致
const DEFAULT_COLUMNS = 300;
// 默认字符画刷新帧率：比桌面版的 24 低，因为每帧都要走一次局域网抓帧
const DEFAULT_FPS = 12;
// 帧缓存上限：300 列一帧约 75KB，120 帧约 9MB，够 12fps 跑 10 秒
const FRAME_CACHE_MAX = 120;
// 同时在途的抓帧请求数：太多会把服务端 CPU 打满，太少会掉帧
const MAX_INFLIGHT = 2;
// 预取帧数：当前帧之后再多要 2 帧，播放时能提前准备好
const PREFETCH = 2;

Page({ // 注册页面

    /**
     * 页面数据：所有要渲染到 WXML 的字段都必须放这里（小程序只认 data 里的数据）。
     * 注意：帧缓存、canvas 上下文这类高频对象刻意不放 data。
     */
    data: {
        // —— 版本与署名 ——
        styleName: atlas.STYLE_NAME, // 版本名
        styleDetail: atlas.STYLE_DETAIL, // 版本说明（关于区域）
        author: atlas.AUTHOR, // 作者：徐某
        version: '1.0.0', // 版本号

        // —— 导出服务 ——
        serviceOk: false, // 服务是否可用（能连上且找到 ffmpeg）
        serviceMessage: '正在连接导出服务…', // 状态文案
        servicePanelOpen: false, // 地址设置面板是否展开
        baseUrlInput: '', // 输入框里的地址

        // —— 素材 ——
        mediaType: '', // '' | 'video' | 'image'
        mediaPath: '', // 临时文件路径（video 的 src / image 的 src）
        mediaName: '', // 展示用文件名
        hasMedia: false, // 是否已选素材
        videoInfo: null, // 服务端探测出的宽高/时长/音轨

        // —— 参数 ——
        columns: DEFAULT_COLUMNS, // 字符列数
        fps: DEFAULT_FPS, // 字符画帧率
        fillBackground: true, // 背景颜色填充（对应原版复选框）

        // —— 播放与渲染状态 ——
        playing: false, // 是否正在播放（驱动 ticker）
        canPlay: false, // 播放按钮是否可用（只有视频可播放）
        hasFrame: false, // 是否已经画出过至少一帧
        uploading: false, // 是否正在上传源视频
        uploadPercent: 0, // 上传进度
        canExport: false, // 是否允许导出视频（需要上传完成）

        // —— 画布尺寸 ——
        stageWidth: 300, // 画布 CSS 宽（px）
        stageHeight: 169, // 画布 CSS 高（px），按输出宽高比算

        // —— 状态栏 ——
        statusText: '请选择视频或图片（视频需要先启动导出服务）', // 底部操作提示
        metaText: '徐某 · 字符 4×8 px', // 状态栏左侧：列×行 · 输出尺寸

        // —— 导出视频 ——
        exporting: false, // 是否正在导出
        exportPercent: 0, // 导出进度
        exportMessage: '', // 导出进度文案
        exportResultName: '', // 结果文件名

        // —— 导出 TXT ——
        txtPreview: '', // TXT 前若干字符的预览
    },

    // ——————————————————————————————————————————————————————————————
    // 生命周期
    // ——————————————————————————————————————————————————————————————

    /**
     * onLoad：计算画布宽度、恢复服务地址、初始化内部状态、发起一次健康检查。
     * 为什么在这里算画布宽度：小程序没有 CSS 的 aspect-ratio 支持保证，用 windowWidth 直接算最稳。
     */
    onLoad() { // 页面加载
        // 取窗口信息：新基础库用 getWindowInfo，老版本退回 getSystemInfoSync
        const info = (typeof wx.getWindowInfo === 'function') ? wx.getWindowInfo() : wx.getSystemInfoSync();
        // 画布宽度 = 屏宽 - 左右各 12px 内边距（与 wxss 里的 padding 对应）
        const stageW = Math.max(120, Math.round(info.windowWidth - 24));
        // 全局实例：拿版本号等配置
        const app = getApp();
        // 一次性把这些基础字段写进 data
        this.setData({
            styleName: atlas.STYLE_NAME, // 版本名
            styleDetail: atlas.STYLE_DETAIL, // 版本说明
            author: atlas.AUTHOR, // 作者
            version: (app && app.globalData && app.globalData.version) || '1.0.0', // 版本号
            baseUrlInput: svc.getBaseUrl(), // 当前服务地址
            stageWidth: stageW, // 画布宽
            stageHeight: Math.round(stageW * 9 / 16), // 没素材时先用 16:9 占位
        });

        // —— 内部状态（不放 data：变更频繁，放 data 会触发大量 setData）——
        this.canvas = null; // 主画布节点（canvas type="2d" 的 node）
        this.ctx = null; // 主画布 2D 上下文
        this.workCanvas = null; // 隐藏画布节点（图片解码用）
        this.frameCache = new Map(); // 帧缓存：key = 列数|帧率|帧号 → { grid, columns, rows, frame }
        this.inflight = new Set(); // 在途请求的 key 集合，用于并发去重与限流
        this.lastGrid = null; // 最近一次渲染用的网格（导出 TXT / 切背景填充时复用）
        this.lastColumns = 0; // 最近一次网格的列数
        this.lastRows = 0; // 最近一次网格的行数
        this.wantedKey = ''; // 当前“想要的帧”的缓存 key，异步返回时用来判断是否还要画
        this.baseTime = 0; // 播放基准时间（秒），timeupdate 时更新
        this.baseTimeAt = 0; // 基准时间对应的本机时间戳（毫秒），用于插值推算当前时间
        this.uploadId = ''; // 服务端返回的上传 ID
        this.seq = 0; // 请求代次：切素材/改参数时 +1，用来丢弃过期响应
        this.ticking = false; // ticker 是否在跑
        this.exportJobId = ''; // 当前导出任务 ID
        this.pollTimer = null; // 轮询定时器
        this.videoCtx = null; // VideoContext（播放/暂停/seek）

        // 启动就检测一次导出服务，让用户第一时间知道能不能用
        this.checkService();
    },

    /**
     * onReady：页面节点渲染完成，可以查询 canvas 节点了。
     * 注意必须等 onReady，onLoad 里查节点会拿到 null。
     */
    onReady() { // 页面首次渲染完成
        this.initCanvas(); // 初始化两块画布
    },

    /**
     * onHide：切到后台时停掉 ticker 并暂停视频，省电也避免后台继续发请求。
     */
    onHide() { // 页面隐藏
        this.stopTicker(); // 停掉动画循环
        if (this.videoCtx && this.data.playing) { // 正在播放
            this.videoCtx.pause(); // 暂停（会触发 bindpause 把 playing 置 false）
        }
    },

    /**
     * onUnload：页面销毁，清理定时器，防止内存泄漏。
     */
    onUnload() { // 页面卸载
        this.stopTicker(); // 停动画
        if (this.pollTimer) clearTimeout(this.pollTimer); // 停轮询
        this.frameCache.clear(); // 释放帧缓存
        this.inflight.clear(); // 清在途集合
    },

    // ——————————————————————————————————————————————————————————————
    // 画布初始化
    // ——————————————————————————————————————————————————————————————

    /**
     * 查询并初始化两块 canvas：
     *   #xuCanvas      —— 屏幕上显示字符画，用 putImageData 贴图；
     *   #xuWorkCanvas  —— 隐藏的离屏画布，图片模式下把原图缩到“列×行”再读像素。
     * 为什么要用 createSelectorQuery().fields({node:true})：canvas type="2d" 必须拿 node 才能用标准 API。
     */
    initCanvas() { // 无返回值
        const query = wx.createSelectorQuery(); // 页面级查询：页面里不需要 .in(this)（那是自定义组件才需要的）
        query.select('#xuCanvas').fields({node: true, size: true}); // 主画布
        query.select('#xuWorkCanvas').fields({node: true, size: true}); // 隐藏画布
        query.exec((res) => { // 查询结果数组，顺序与上面一致
            const main = res && res[0]; // 主画布结果
            const work = res && res[1]; // 隐藏画布结果
            if (!main || !main.node) { // 拿不到节点（极少见：页面还没渲染完）
                this.setData({statusText: '画布初始化失败，请重新进入页面'}); // 提示
                return; // 结束
            }
            this.canvas = main.node; // 保存节点
            this.ctx = this.canvas.getContext('2d'); // 取 2D 上下文
            // 初始位图尺寸设成画布 CSS 尺寸，避免默认 300×150 造成拉伸
            this.canvas.width = Math.max(2, this.data.stageWidth); // 宽
            this.canvas.height = Math.max(2, this.data.stageHeight); // 高
            if (work && work.node) { // 隐藏画布（图片模式才用）
                this.workCanvas = work.node; // 保存节点
                this.workCanvas.width = 2; // 先给个极小尺寸，真正用的时候按列×行重设
                this.workCanvas.height = 2; // 同上
            }
            // 画布就绪后，如果之前因为没画布而挂起了网格，这里补画一次
            if (this.pendingGrid) { // 有挂起的网格
                const p = this.pendingGrid; // 取出来
                this.pendingGrid = null; // 清空标记
                this.applyGrid(p.grid, p.columns, p.rows); // 补画
            }
        });
    },

    // ——————————————————————————————————————————————————————————————
    // 导出服务
    // ——————————————————————————————————————————————————————————————

    /**
     * 健康检查：连得上且服务端找得到 ffmpeg 才算可用。
     * 为什么“可用”要包含 ffmpeg：没有 ffmpeg 时抓帧与导出都不能做，预览也就没有画面。
     */
    checkService() { // 无返回值
        this.setData({serviceMessage: '正在连接导出服务…'}); // 先给个中间态
        svc.health().then((h) => { // 成功
            if (h && h.ok) { // 服务正常
                this.setData({
                    serviceOk: true, // 可用
                    serviceMessage: '导出服务已连接：' + h.service, // 显示服务名
                });
            } else { // 连上了但没有 ffmpeg
                this.setData({
                    serviceOk: false, // 视为不可用
                    serviceMessage: '已连接服务，但未找到 ffmpeg：' + ((h && h.ffmpeg) || '（请查看服务端日志）'), // 明确原因
                });
            }
        }).catch((err) => { // 连接失败
            this.setData({
                serviceOk: false, // 不可用
                serviceMessage: '导出服务不可用：' + err.message, // 带可操作提示
                servicePanelOpen: true, // 自动展开地址设置，方便马上改
            });
        });
    },

    /**
     * 展开/收起服务地址设置面板。
     */
    toggleServicePanel() { // 无返回值
        this.setData({servicePanelOpen: !this.data.servicePanelOpen}); // 取反
    },

    /**
     * 输入框实时回写：只更新 data，不发请求（避免每敲一个字符就请求一次）。
     */
    onBaseUrlInput(e) { // e.detail.value 是当前文本
        this.setData({baseUrlInput: e.detail.value}); // 同步到 data
    },

    /**
     * 保存地址并立刻测试：写缓存 → 更新输入框 → 重新健康检查。
     */
    saveBaseUrl() { // 无返回值
        const url = svc.setBaseUrl(this.data.baseUrlInput); // 会写 App.globalData 与本地缓存
        this.setData({baseUrlInput: url}); // 回显规范化后的地址（补了 http:// 等）
        wx.showToast({title: '已保存服务地址', icon: 'none'}); // 轻提示
        this.checkService(); // 立刻复测
    },

    // ——————————————————————————————————————————————————————————————
    // 选择素材
    // ——————————————————————————————————————————————————————————————

    /**
     * 选择视频：从相册或拍摄。
     * 为什么用 wx.chooseMedia：它是新版统一接口，能直接返回临时文件路径，不用再 getVideoInfo。
     */
    chooseVideo() { // 无返回值
        wx.chooseMedia({ // 打开系统选择器
            count: 1, // 只选一个
            mediaType: ['video'], // 只允许视频
            sourceType: ['album', 'camera'], // 相册 + 拍摄
            maxDuration: 60, // 拍摄时长上限（相册选择不受此限制）
            camera: 'back', // 拍摄优先后置
            success: (res) => { // 选择成功
                const file = res.tempFiles && res.tempFiles[0]; // 第一个文件
                if (!file) return; // 防御：理论上不会为空
                this.openVideo(file.tempFilePath, file.size || 0); // 进入视频流程
            },
            fail: (err) => { // 失败（多为用户取消）
                if (!/cancel/i.test((err && err.errMsg) || '')) { // 取消不提示
                    wx.showToast({title: '选择视频失败', icon: 'none'}); // 其它错误提示
                }
            },
        });
    },

    /**
     * 选择图片：图片不需要上传，客户端本地解码 + 同一套渲染算法直接出字符画。
     */
    chooseImage() { // 无返回值
        wx.chooseMedia({ // 系统选择器
            count: 1, // 一张
            mediaType: ['image'], // 只允许图片
            sourceType: ['album', 'camera'], // 相册 + 拍摄
            sizeType: ['original', 'compressed'], // 允许原图或压缩图
            success: (res) => { // 成功
                const file = res.tempFiles && res.tempFiles[0]; // 第一个文件
                if (!file) return; // 防御
                this.openImage(file.tempFilePath); // 进入图片流程
            },
            fail: (err) => { // 失败
                if (!/cancel/i.test((err && err.errMsg) || '')) { // 用户取消不提示
                    wx.showToast({title: '选择图片失败', icon: 'none'}); // 其它错误
                }
            },
        });
    },

    /**
     * 清空当前素材，回到空状态。
     */
    clearMedia() { // 无返回值
        this.stopTicker(); // 停动画
        if (this.videoCtx) this.videoCtx.pause(); // 暂停视频
        this.seq++; // 代次 +1，丢弃所有在途抓帧响应
        this.frameCache.clear(); // 清缓存
        this.inflight.clear(); // 清在途
        this.uploadId = ''; // 清上传 ID
        this.lastGrid = null; // 清最近网格
        this.exportJobId = ''; // 清导出任务
        if (this.pollTimer) clearTimeout(this.pollTimer); // 停轮询
        // 画布擦干净，回到空状态
        if (this.ctx && this.canvas) this.ctx.clearRect(0, 0, this.canvas.width, this.canvas.height);
        this.setData({
            mediaType: '', // 空
            mediaPath: '', // 空
            mediaName: '', // 空
            hasMedia: false, // 未选素材
            hasFrame: false, // 无画面
            videoInfo: null, // 清信息
            playing: false, // 未播放
            canPlay: false, // 不可播放
            canExport: false, // 不可导出
            uploading: false, // 未上传
            uploadPercent: 0, // 进度归零
            exporting: false, // 未导出
            exportPercent: 0, // 进度归零
            exportMessage: '', // 清文案
            exportResultName: '', // 清结果
            txtPreview: '', // 清预览
            metaText: '徐某 · 字符 4×8 px', // 状态栏复位
            statusText: '已清空，请重新选择视频或图片', // 提示
            stageHeight: Math.round(this.data.stageWidth * 9 / 16), // 画布回到 16:9
        });
    },

    // ——————————————————————————————————————————————————————————————
    // 视频流程
    // ——————————————————————————————————————————————————————————————

    /**
     * 打开视频：先把状态复位，再把源文件上传到导出服务（抓帧与导出都要用这个上传 ID）。
     */
    openVideo(path, size) { // path 是临时文件路径
        this.stopTicker(); // 停掉旧的动画
        this.seq++; // 代次 +1：旧的抓帧响应全部作废
        this.frameCache.clear(); // 清帧缓存
        this.inflight.clear(); // 清在途集合
        this.uploadId = ''; // 清旧上传 ID
        this.lastGrid = null; // 清旧网格
        if (this.pollTimer) clearTimeout(this.pollTimer); // 停旧轮询
        const name = String(path).split('/').pop() || 'video'; // 展示用文件名
        this.setData({
            mediaType: 'video', // 视频模式
            mediaPath: path, // <video> 的 src
            mediaName: name, // 显示名
            hasMedia: true, // 有素材
            hasFrame: false, // 还没画面
            videoInfo: null, // 信息待服务端探测
            playing: false, // 未播放
            canPlay: true, // 视频可以播放（播放时若没上传完，字符画会暂时空着）
            canExport: false, // 上传完成后才能导出
            uploading: true, // 进入上传态
            uploadPercent: 0, // 进度归零
            exporting: false, // 清导出态
            exportResultName: '', // 清结果
            exportMessage: '', // 清文案
            txtPreview: '', // 清 TXT 预览
            statusText: '正在上传源视频到导出服务…（大小 ' + (size ? (size / 1048576).toFixed(1) + ' MB' : '未知') + '）', // 提示
        });
        this.uploadVideo(path); // 开始上传
    },

    /**
     * 上传源视频；成功后请求第 0 帧把首屏画出来。
     */
    uploadVideo(path) { // path 是临时文件路径
        if (!this.data.serviceOk) { // 服务不可用就别传了，省用户流量
            this.setData({
                uploading: false, // 退出上传态
                statusText: '导出服务不可用：无法抓帧与导出。请点上方“设置”填写服务地址并启动 server/ 服务', // 明确指引
            });
            return; // 结束
        }
        svc.upload(path, (percent) => { // 上传，第二个参数是进度回调
            this.setData({uploadPercent: percent}); // 实时更新进度条
        }).then((res) => { // 上传成功
            this.uploadId = res.id; // 记住上传 ID
            const info = res.info || {width: 0, height: 0, duration: 0, hasAudio: false}; // 服务端探测到的信息
            this.setData({
                videoInfo: info, // 存进 data 便于界面展示
                uploading: false, // 退出上传态
                uploadPercent: 100, // 进度满
                canExport: true, // 可以导出
                statusText: '已就绪：' + info.width + '×' + info.height + '，' + info.duration.toFixed(2) + ' 秒' + (info.hasAudio ? '，含音轨' : '，无音轨'), // 状态
            });
            // 画布尺寸按该视频的宽高比重排：先把播放基准归零，再走一次 tick()
            // （tick 会设置“目标帧”并请求第 0 帧，返回后自动绘制；直接 requestFrame(0) 会因为
            //   wantedKey 还是空串而只入缓存不落屏，所以这里必须走 tick）
            this.baseTime = 0; // 从头开始
            this.baseTimeAt = Date.now(); // 基准时间戳
            this.tick(); // 抓第 0 帧（并预取 1、2 帧）
        }).catch((err) => { // 上传失败
            this.setData({
                uploading: false, // 退出上传态
                statusText: '上传失败：' + err.message, // 显示原因
            });
        });
    },

    /**
     * 播放/暂停切换：把动作交给 VideoContext，状态由 bindplay / bindpause 回调更新。
     * 为什么不在点击时直接改 playing：以视频组件的真实状态为准，避免界面与播放器不同步。
     */
    togglePlay() { // 无返回值
        if (!this.videoCtx) this.videoCtx = wx.createVideoContext('xuVideo', this); // 懒创建
        if (this.data.playing) { // 正在播放
            this.videoCtx.pause(); // 暂停
        } else { // 暂停中
            this.videoCtx.play(); // 播放
        }
    },

    /**
     * 停止：回到开头、暂停、清掉画布上的字符画（对应原版“停止”按钮）。
     */
    stopPlay() { // 无返回值
        if (!this.videoCtx) this.videoCtx = wx.createVideoContext('xuVideo', this); // 懒创建
        this.videoCtx.seek(0); // 回到 0 秒
        this.videoCtx.pause(); // 暂停
        this.stopTicker(); // 停动画循环
        this.baseTime = 0; // 基准时间归零
        this.baseTimeAt = Date.now(); // 更新基准时间戳
        this.wantedKey = ''; // 清当前目标帧
        if (this.ctx && this.canvas) this.ctx.clearRect(0, 0, this.canvas.width, this.canvas.height); // 清画布
        this.setData({
            playing: false, // 未播放
            hasFrame: false, // 无画面
            statusText: '已停止：点“播放”从头开始', // 提示
        });
    },

    /**
     * 视频开始播放：记录基准时间、启动 ticker。
     */
    onVideoPlay() { // <video> 的 bindplay
        this.baseTimeAt = Date.now(); // 记录“现在”对应上一次 timeupdate 的时间
        this.setData({playing: true, statusText: '播放中：字符画按帧率实时重绘'}); // 更新状态
        this.startTicker(); // 启动动画循环
    },

    /**
     * 视频暂停：停 ticker（但要保留最后一帧画面）。
     */
    onVideoPause() { // <video> 的 bindpause
        this.stopTicker(); // 停动画（省请求）
        this.setData({playing: false, statusText: '已暂停（可拖动下方进度条预览任意时刻）'}); // 提示
        this.tick(); // 再画一次，保证暂停时画面与当前时间一致
    },

    /**
     * 播放结束：停 ticker 并提示（原版支持循环，这里保持简单：手动重播）。
     */
    onVideoEnded() { // <video> 的 bindended
        this.stopTicker(); // 停动画
        this.setData({playing: false, statusText: '播放结束，点“播放”重播'}); // 提示
    },

    /**
     * 视频播放/解码错误：把原因显示到状态栏，方便排查（比如编码不被支持）。
     */
    onVideoError(e) { // e.detail.errMsg
        const msg = (e && e.detail && e.detail.errMsg) || '未知错误'; // 取错误文案
        this.setData({statusText: '视频播放失败：' + msg + '（可换 H.264 编码的 mp4 试试）'}); // 提示
    },

    /**
     * timeupdate 回调：这是驱动字符画的主时钟。
     * 组件每 250ms 左右回调一次，我们在 tick() 里用“上次时间 + 经过的毫秒”插值，
     * 这样即使回调稀疏，字符画也能按 fps 平滑推进。
     */
    onTimeUpdate(e) { // e.detail.currentTime 是当前播放位置（秒）
        const t = (e && e.detail && Number(e.detail.currentTime)) || 0; // 取时间，非法值按 0
        this.baseTime = t; // 更新基准时间
        this.baseTimeAt = Date.now(); // 更新基准时间戳
        this.tick(); // 立刻按新时间画一帧（暂停拖进度条时也靠它）
    },

    // ——————————————————————————————————————————————————————————————
    // 抓帧与绘制
    // ——————————————————————————————————————————————————————————————

    /**
     * 单次“走针”：按当前时间算出目标帧号，命中缓存就画，未命中就请求。
     * 这是播放流畅度的核心，所以尽量少做 setData。
     */
    tick() { // 无返回值
        if (this.data.mediaType !== 'video' || !this.uploadId) return; // 没有视频或还没上传完，什么都不做
        const fps = this.data.fps; // 当前帧率
        const columns = this.data.columns; // 当前列数
        const now = Date.now(); // 本机当前时间
        let t = this.baseTime; // 从基准时间开始
        if (this.data.playing) t += (now - this.baseTimeAt) / 1000; // 播放中按经过毫秒插值
        if (t < 0) t = 0; // 防负数（seek 到 0 前可能算出负值）
        const idx = Math.max(0, Math.floor(t * fps)); // 目标帧号
        const key = columns + '|' + fps + '|' + idx; // 缓存 key（列数/帧率变了就是另一份数据）
        this.wantedKey = key; // 记下“现在想要哪一帧”，异步返回时用来判断是否还需要画
        const cached = this.frameCache.get(key); // 查缓存
        if (cached) { // 命中
            this.drawBuffer(cached); // 直接画
        } else { // 未命中
            this.requestFrame(idx); // 发起请求（返回后会自动画）
        }
        for (let i = 1; i <= PREFETCH; i++) { // 预取后面几帧
            this.requestFrame(idx + i); // 提前准备好，播放时不至于干等
        }
    },

    /**
     * 请求某一帧的网格。
     * 三重去重：缓存命中直接画、同 key 已在途则跳过、在途数量达到上限则放弃本次
     * （放弃也没关系，tick 下一轮还会再要当前帧）。
     */
    requestFrame(idx) { // idx 是帧号
        if (!this.uploadId || idx < 0) return; // 没上传或非法帧号
        const columns = this.data.columns; // 列数
        const fps = this.data.fps; // 帧率
        const key = columns + '|' + fps + '|' + idx; // 缓存 key
        if (this.frameCache.has(key)) { // 已有缓存
            if (key === this.wantedKey) this.drawBuffer(this.frameCache.get(key)); // 恰是当前帧就立刻画
            return; // 结束
        }
        if (this.inflight.has(key)) return; // 同一帧正在请求
        if (this.inflight.size >= MAX_INFLIGHT) return; // 并发已满，放弃
        this.inflight.add(key); // 标记在途
        const seq = this.seq; // 记下本次请求所属代次
        svc.grabFrame(this.uploadId, idx, fps, columns).then((res) => { // 请求服务端抓帧
            this.inflight.delete(key); // 去掉在途标记
            if (seq !== this.seq) return; // 期间切换了素材/参数，丢弃结果
            this.storeFrame(key, res); // 入缓存
            if (key === this.wantedKey) this.drawBuffer(res); // 还是当前想要的帧就画
        }).catch((err) => { // 失败
            this.inflight.delete(key); // 去掉在途标记
            // 只把错误写到状态栏，不打断播放；轻微失败（比如超出末帧）会自愈
            this.setData({statusText: '抓帧失败：' + err.message}); // 提示
        });
    },

    /**
     * 把一帧放进缓存，超容量时淘汰最早插入的一帧（近似 LRU，足够用）。
     */
    storeFrame(key, res) { // res = { grid, columns, rows, frame }
        this.frameCache.set(key, res); // 写入
        if (this.frameCache.size > FRAME_CACHE_MAX) { // 超容量
            const oldest = this.frameCache.keys().next().value; // Map 保持插入顺序，取第一个就是最早插入的
            this.frameCache.delete(oldest); // 淘汰
        }
    },

    /**
     * 画一帧缓存数据，并把画布尺寸按输出宽高比重排。
     */
    drawBuffer(res) { // res = { grid, columns, rows }
        this.applyGrid(res.grid, res.columns, res.rows); // 真正绘制
    },

    /**
     * 核心绘制：调用 utils/ascii.js 的 drawToContext，把网格渲染成字符画贴到画布。
     * 同时更新阶段高度（保持与原视频一致的比例）和状态栏文字。
     */
    applyGrid(grid, columns, rows) { // grid 是 rows*columns*3 的 RGB 字节
        if (!this.canvas || !this.ctx) { // 画布还没就绪
            this.pendingGrid = {grid, columns, rows}; // 挂起，等 initCanvas 回调补画
            return; // 结束
        }
        // 调渲染引擎：内部会按需重设 canvas.width/height 并 putImageData
        const size = ascii.drawToContext(this.ctx, this.canvas, grid, columns, rows, this.data.fillBackground);
        if (!size.width) return; // 防御：尺寸非法
        // 画布 CSS 高度 = 显示宽度 × 输出高 / 输出宽，保证字符不被拉伸
        const stageH = Math.max(60, Math.round(this.data.stageWidth * size.height / size.width));
        // 记住最近一次的网格，供导出 TXT、切换背景填充时重新渲染
        this.lastGrid = grid; // 网格
        this.lastColumns = columns; // 列
        this.lastRows = rows; // 行
        // 更新界面：尺寸 + 状态栏（对齐 SPEC：列×行 · 字符 4×8 px · 输出 W×H）
        this.setData({
            hasFrame: true, // 有画面了
            stageHeight: stageH, // 画布高度
            metaText: columns + '×' + rows + ' · 字符 4×8 px · 输出 ' + size.width + '×' + size.height, // 状态栏左侧
        });
    },

    /**
     * 启动动画循环：优先用 canvas.requestAnimationFrame（与屏幕刷新同步，最省电）。
     * 为什么不用 setInterval：rAF 在页面不可见时自动停止，不会在后台空跑。
     */
    startTicker() { // 无返回值
        if (this.ticking) return; // 已经在跑
        this.ticking = true; // 标记
        const loop = () => { // 每帧回调
            if (!this.ticking) return; // 已停止
            this.tick(); // 走一针
            if (this.canvas && typeof this.canvas.requestAnimationFrame === 'function') { // 有原生 rAF
                this.canvas.requestAnimationFrame(loop); // 下一帧继续
            } else { // 老基础库兜底
                setTimeout(loop, Math.max(16, Math.round(1000 / Math.max(1, this.data.fps)))); // 按帧率延时
            }
        };
        loop(); // 立刻跑第一针
    },

    /**
     * 停止动画循环。
     */
    stopTicker() { // 无返回值
        this.ticking = false; // 标记停止，下一帧回调会直接 return
    },

    // ——————————————————————————————————————————————————————————————
    // 图片流程
    // ——————————————————————————————————————————————————————————————

    /**
     * 打开图片：本地解码 → 缩到“列×行” → 用同一套渲染算法画字符画。
     * 图片不需要上传服务端，所以即使服务不可用也能用。
     */
    openImage(path) { // path 是临时文件路径
        this.stopTicker(); // 停动画
        this.seq++; // 代次 +1
        this.frameCache.clear(); // 清帧缓存
        this.inflight.clear(); // 清在途
        this.uploadId = ''; // 图片不涉及上传
        this.lastGrid = null; // 清旧网格
        if (this.videoCtx) this.videoCtx.pause(); // 如果之前有视频，先暂停
        const name = String(path).split('/').pop() || 'image'; // 展示用名字
        this.setData({
            mediaType: 'image', // 图片模式
            mediaPath: path, // 图片路径
            mediaName: name, // 显示名
            hasMedia: true, // 有素材
            hasFrame: false, // 还没画
            videoInfo: null, // 无视频信息
            playing: false, // 不播放
            canPlay: false, // 播放按钮不可用
            canExport: false, // 图片不能导出视频，只能存 PNG / 导 TXT
            uploading: false, // 非上传态
            exporting: false, // 非导出态
            exportResultName: '', // 清结果
            exportMessage: '', // 清文案
            txtPreview: '', // 清预览
            statusText: '正在解码图片…', // 提示
        });
        this.renderImage(); // 开始渲染
    },

    /**
     * 图片渲染：把图先画进“列×行”的隐藏画布（浏览器平滑缩放，等价 Python 的 BILINEAR），
     * 再用 getImageData 取像素，交给 ascii 渲染成字符画。
     */
    renderImage() { // 无返回值
        if (!this.workCanvas) { // 隐藏画布没就绪
            this.setData({statusText: '画布尚未初始化，请稍后再试'}); // 提示
            return; // 结束
        }
        const columns = this.data.columns; // 列数
        const work = this.workCanvas; // 隐藏画布节点
        const img = work.createImage(); // canvas 2d 提供的图片对象（唯一可靠的本地图片解码方式）
        img.onload = () => { // 解码完成
            // 行数按原图宽高比换算，保证画面比例不变
            const rows = Math.max(1, ascii.rowCount(img.width, img.height, columns));
            // 把隐藏画布设成“一格一像素”的网格尺寸
            work.width = columns; // 宽 = 列数
            work.height = rows; // 高 = 行数
            const wctx = work.getContext('2d'); // 取上下文
            wctx.clearRect(0, 0, columns, rows); // 清空（重设尺寸后本来也会清，这里保险）
            if ('imageSmoothingEnabled' in wctx) wctx.imageSmoothingEnabled = true; // 打开平滑缩放（双线性）
            wctx.drawImage(img, 0, 0, columns, rows); // 缩放到网格
            let data = null; // 像素数据
            try { // getImageData 在同源本地文件上可用，异常时代码要给出提示而不是白屏
                data = wctx.getImageData(0, 0, columns, rows); // 取 RGBA
            } catch (e) { // 极少数环境会拒绝读像素
                this.setData({statusText: '读取图片像素失败：' + ((e && e.message) || '未知原因')}); // 提示
                return; // 结束
            }
            const grid = ascii.imageDataToGrid(data); // RGBA → RGB 网格
            this.applyGrid(grid, columns, rows); // 渲染成字符画
            this.setData({
                statusText: '图片 ' + img.width + '×' + img.height + ' → ' + columns + '×' + rows + ' 字符', // 状态
            });
        };
        img.onerror = () => { // 解码失败
            this.setData({statusText: '图片解码失败（格式不支持或文件损坏）'}); // 提示
        };
        img.src = this.data.mediaPath; // 触发解码
    },

    // ——————————————————————————————————————————————————————————————
    // 参数调整
    // ——————————————————————————————————————————————————————————————

    /**
     * 拖动列数滑块（未松手）：只更新数字显示，不重绘。
     * 为什么：每移动一格就抓一次帧会把服务端打爆，松手（bindchange）再真正重绘。
     */
    onColumnsChanging(e) { // e.detail.value 是滑块当前值
        this.setData({columns: parseInt(e.detail.value, 10) || DEFAULT_COLUMNS}); // 更新显示
    },

    /**
     * 列数松手：更新列数并重绘（视频抓新一帧 / 图片重新渲染）。
     */
    onColumnsChange(e) { // e.detail.value
        const columns = parseInt(e.detail.value, 10) || DEFAULT_COLUMNS; // 取整并兜底
        this.setData({columns}); // 写入 data
        this.resetPreview(); // 清缓存重绘
    },

    /**
     * 帧率拖动中：只更新显示。
     */
    onFpsChanging(e) { // e.detail.value
        this.setData({fps: parseInt(e.detail.value, 10) || DEFAULT_FPS}); // 更新显示
    },

    /**
     * 帧率松手：帧率变化会改变“帧号↔时间”的换算，必须清缓存重绘。
     */
    onFpsChange(e) { // e.detail.value
        const fps = parseInt(e.detail.value, 10) || DEFAULT_FPS; // 取整
        this.setData({fps}); // 写入
        this.resetPreview(); // 清缓存重绘
    },

    /**
     * 背景填充开关：不需要重新抓帧，直接用最近一次的网格重渲染即可（纯本地计算）。
     */
    onFillChange(e) { // e.detail.value 是布尔
        this.setData({fillBackground: !!e.detail.value}); // 写入
        if (this.lastGrid) { // 有网格
            this.applyGrid(this.lastGrid, this.lastColumns, this.lastRows); // 立即按新设置重画
        }
    },

    /**
     * 参数变化后的统一重绘：清缓存、代次 +1、按素材类型重画。
     */
    resetPreview() { // 无返回值
        this.seq++; // 代次 +1，丢弃在途响应
        this.frameCache.clear(); // 清缓存（列数/帧率变了，旧缓存都用不上）
        this.inflight.clear(); // 清在途
        this.wantedKey = ''; // 清目标帧
        if (this.data.mediaType === 'image') { // 图片
            this.renderImage(); // 重新渲染
        } else if (this.data.mediaType === 'video') { // 视频
            this.tick(); // 按当前时间重新抓帧
        }
    },

    // ——————————————————————————————————————————————————————————————
    // 保存 PNG / 导出 TXT
    // ——————————————————————————————————————————————————————————————

    /**
     * 保存当前字符画为 PNG：canvasToTempFilePath 导出临时文件，再 saveImageToPhotosAlbum 存相册。
     * 权限处理：用户拒绝过相册权限时，引导去设置页重新授权（否则会一直失败）。
     */
    savePng() { // 无返回值
        if (!this.canvas || !this.data.hasFrame) { // 没有画面
            wx.showToast({title: '还没有字符画可保存', icon: 'none'}); // 提示
            return; // 结束
        }
        wx.canvasToTempFilePath({ // 把 canvas 导出成临时 PNG
            canvas: this.canvas, // canvas 2d 必须传 node
            fileType: 'png', // PNG 无损，字符边缘清晰
            quality: 1, // 最高质量（PNG 下该参数无效但保留）
            success: (res) => { // 导出成功
                wx.saveImageToPhotosAlbum({ // 保存到系统相册
                    filePath: res.tempFilePath, // 临时文件
                    success: () => { // 保存成功
                        wx.showToast({title: '已保存到相册', icon: 'success'}); // 提示
                        this.setData({statusText: 'PNG 已保存到相册'}); // 状态栏
                    },
                    fail: (err) => { // 保存失败
                        const msg = (err && err.errMsg) || ''; // 错误信息
                        if (/auth|deny|authorize/i.test(msg)) { // 权限问题
                            wx.showModal({ // 引导授权
                                title: '需要相册权限', // 标题
                                content: '保存 PNG 需要“保存到相册”权限，是否去设置里开启？', // 说明
                                confirmText: '去设置', // 确认
                                success: (r) => {
                                    if (r.confirm) wx.openSetting();
                                }, // 打开设置页
                            });
                        } else { // 其它失败
                            wx.showToast({title: '保存失败：' + msg, icon: 'none'}); // 提示
                        }
                    },
                });
            },
            fail: (err) => { // canvas 导出失败
                this.setData({statusText: '导出 PNG 失败：' + ((err && err.errMsg) || '未知错误')}); // 状态栏
            },
        }, this); // 第二个参数传页面实例，保证在组件环境下也能找到 canvas
    },

    /**
     * 导出 TXT：把当前网格转成纯文本，写入小程序用户目录，然后可分享或复制路径。
     * 为什么不用 wx.openDocument：它只支持 doc/pdf/ppt 等，不支持 txt，所以改成“分享文件/复制路径”。
     */
    exportTxt() { // 无返回值
        if (!this.lastGrid) { // 没有网格
            wx.showToast({title: '还没有字符画可导出', icon: 'none'}); // 提示
            return; // 结束
        }
        const text = ascii.textGrid(this.lastGrid, this.lastColumns, this.lastRows); // 网格 → 文本
        const fs = wx.getFileSystemManager(); // 拿到文件系统管理器
        const fileName = 'xu-ascii-' + Date.now() + '.txt'; // 文件名带时间戳，避免重名
        const filePath = wx.env.USER_DATA_PATH + '/' + fileName; // 用户目录（小程序私有，可分享）
        fs.writeFile({ // 写入文件
            filePath, // 目标路径
            data: text, // 文本内容
            encoding: 'utf8', // UTF-8，中文环境通用
            success: () => { // 写入成功
                const lineCount = text.split('\n').length; // 行数
                // 界面上展示前 400 个字符，让用户确认内容
                this.setData({
                    txtPreview: text.slice(0, 400), // 预览
                    statusText: 'TXT 已写入：' + filePath, // 状态栏显示路径
                });
                wx.showModal({ // 让用户选择后续动作
                    title: '已导出 TXT', // 标题
                    content: lineCount + ' 行 × ' + this.lastColumns + ' 字符\n' + filePath, // 内容与路径
                    confirmText: '分享文件', // 确认=分享
                    cancelText: '复制路径', // 取消=复制路径
                    success: (r) => { // 用户选择
                        if (r.confirm) { // 分享
                            if (typeof wx.shareFileMessage === 'function') { // 基础库支持
                                wx.shareFileMessage({ // 调起“发送给朋友”
                                    filePath, // 文件路径
                                    fileName, // 展示文件名
                                    fail: () => wx.setClipboardData({data: filePath}), // 分享失败就退化成复制路径
                                });
                            } else { // 老基础库不支持分享
                                wx.setClipboardData({data: filePath}); // 复制路径兜底
                            }
                        } else { // 复制路径
                            wx.setClipboardData({data: filePath}); // 复制到剪贴板
                        }
                    },
                });
            },
            fail: (err) => { // 写入失败
                this.setData({statusText: 'TXT 写入失败：' + ((err && err.errMsg) || '未知错误')}); // 状态栏
            },
        });
    },

    // ——————————————————————————————————————————————————————————————
    // 导出字符视频（H.264 / HEVC / MP4 / MKV）
    // ——————————————————————————————————————————————————————————————

    /**
     * 导出 H.264 + MP4（最通用的组合）。
     */
    exportVideoH264() { // 无返回值
        this.startExport({hevc: false, matroska: false}); // 交给统一入口
    },

    /**
     * 导出 HEVC + MP4（体积更小，部分老设备不支持播放）。
     */
    exportVideoHevc() { // 无返回值
        this.startExport({hevc: true, matroska: false}); // 交给统一入口
    },

    /**
     * 导出 H.264 + MKV（封装差异，兼容一些严格要求 MKV 的场景）。
     */
    exportVideoMkv() { // 无返回值
        this.startExport({hevc: false, matroska: true}); // 交给统一入口
    },

    /**
     * 创建导出任务的统一入口：把当前参数发给服务端，然后开始轮询进度。
     */
    startExport(opts) { // opts 里是 hevc / matroska
        if (!this.uploadId) { // 没有上传的源视频
            wx.showToast({title: '请先选择视频并等待上传完成', icon: 'none'}); // 提示
            return; // 结束
        }
        if (!this.data.serviceOk) { // 服务不可用
            wx.showToast({title: '导出服务不可用', icon: 'none'}); // 提示
            return; // 结束
        }
        // 组装参数：质量固定中档（1），其余取当前界面设置
        const params = {
            id: this.uploadId, // 上传 ID
            columns: this.data.columns, // 列数
            fps: this.data.fps, // 帧率
            quality: 1, // 质量三档取中：H.264 CRF23 / HEVC CRF26
            hevc: !!opts.hevc, // 是否 HEVC
            matroska: !!opts.matroska, // 是否 MKV
            includeAudio: true, // 保留音频（服务端会用 apad 补静音，防止截断）
            fillBackground: this.data.fillBackground, // 背景填充
            encoder: 'auto', // 自动尝试 GPU，失败回退 CPU
        };
        this.setData({
            exporting: true, // 进入导出态
            exportPercent: 0, // 进度归零
            exportMessage: '正在创建导出任务…', // 文案
            exportResultName: '', // 清旧结果
        });
        svc.startExport(params).then((res) => { // 创建成功
            this.exportJobId = res.jobId; // 记住任务 ID
            const out = res.out || {width: 0, height: 0}; // 输出尺寸（兜底，防止服务端版本差异导致取不到）
            this.setData({
                exportMessage: '任务已创建：输出 ' + out.width + '×' + out.height + '，预计 ' + (res.expected || 0) + ' 帧（' + (res.name || '') + '）', // 信息
            });
            this.pollJob(res.jobId, 0); // 开始轮询
        }).catch((err) => { // 创建失败
            this.setData({
                exporting: false, // 退出导出态
                exportMessage: '创建任务失败：' + err.message, // 原因
            });
        });
    },

    /**
     * 轮询任务进度：每秒一次，直到完成/失败/取消。
     * attempt 用来防死循环（最多约 60 分钟，够长视频用了）。
     */
    pollJob(jobId, attempt) { // jobId 任务 ID，attempt 已轮询次数
        svc.job(jobId).then((j) => { // 查询
            if (jobId !== this.exportJobId) return; // 任务已被新的替换，丢弃本次结果
            this.setData({
                exportPercent: j.percent, // 进度条
                exportMessage: j.message || '', // 进度文案
            });
            if (j.status === 'running') { // 还在跑
                if (attempt > 3600) { // 超过 1 小时（约 3600 次）
                    this.setData({exporting: false, exportMessage: '轮询超时，请到服务端查看任务状态'}); // 提示
                    return; // 结束
                }
                this.pollTimer = setTimeout(() => this.pollJob(jobId, attempt + 1), 1000); // 1 秒后再查
                return; // 结束本轮
            }
            this.setData({exporting: false}); // 任务结束，退出导出态
            if (j.status === 'done') { // 成功
                const r = j.result || {}; // 产物信息
                this.setData({
                    exportPercent: 100, // 进度满
                    exportResultName: r.name || '', // 文件名（可能带 _1）
                    exportMessage: '导出完成：' + r.name + '（' + r.frames + ' 帧，' + (r.duration || 0).toFixed(2) + ' 秒，编码器 ' + r.encoder + '）', // 详细信息
                });
                wx.showModal({ // 弹窗告知
                    title: '导出完成', // 标题
                    content: '文件：' + r.name + '\n帧数：' + r.frames + '\n时长：' + (r.duration || 0).toFixed(2) + ' 秒\n编码器：' + r.encoder, // 内容
                    showCancel: false, // 只确认
                    confirmText: '好', // 按钮
                });
            } else if (j.status === 'cancelled') { // 用户取消
                this.setData({exportMessage: '已取消导出（服务端已删除临时文件）'}); // 文案
            } else { // 失败
                this.setData({exportMessage: '导出失败：' + (j.error || '未知原因')}); // 原因
                wx.showModal({ // 弹窗
                    title: '导出失败', // 标题
                    content: j.error || '未知原因', // 内容
                    showCancel: false, // 只确认
                });
            }
        }).catch((err) => { // 查询失败（网络中断等）
            this.setData({
                exporting: false, // 退出导出态
                exportMessage: '查询进度失败：' + err.message, // 原因
            });
        });
    },

    /**
     * 取消导出：服务端会终止 ffmpeg 并删掉临时文件。
     */
    cancelExport() { // 无返回值
        if (!this.exportJobId) return; // 没有任务
        svc.cancel(this.exportJobId).then(() => { // 请求取消
            this.setData({exportMessage: '正在取消…（服务端会删除临时文件）'}); // 提示
        }).catch((err) => { // 取消失败
            this.setData({exportMessage: '取消失败：' + err.message}); // 提示
        });
    },

    /**
     * 下载导出结果并保存到相册。
     * MKV 无法存相册（系统只认常见视频格式），失败时退化为“分享文件”。
     */
    downloadResult() { // 无返回值
        if (!this.exportJobId) { // 没有任务
            wx.showToast({title: '还没有可下载的结果', icon: 'none'}); // 提示
            return; // 结束
        }
        this.setData({exportMessage: '正在下载导出结果…'}); // 提示
        svc.download(this.exportJobId, (p) => { // 下载，带进度
            this.setData({exportMessage: '正在下载导出结果… ' + p + '%'}); // 更新进度
        }).then((tempPath) => { // 下载完成
            this.setData({exportMessage: '下载完成：' + tempPath}); // 显示临时路径
            wx.saveVideoToPhotosAlbum({ // 保存到相册
                filePath: tempPath, // 临时文件
                success: () => { // 成功
                    wx.showToast({title: '已保存到相册', icon: 'success'}); // 提示
                },
                fail: (err) => { // 失败（多半是 MKV 或权限）
                    const msg = (err && err.errMsg) || ''; // 错误信息
                    if (/auth|deny|authorize/i.test(msg)) { // 权限
                        wx.showModal({ // 引导授权
                            title: '需要相册权限', // 标题
                            content: '保存视频需要“保存到相册”权限，是否去设置里开启？', // 说明
                            confirmText: '去设置', // 确认
                            success: (r) => {
                                if (r.confirm) wx.openSetting();
                            }, // 打开设置
                        });
                        return; // 结束
                    }
                    // 其它失败：退化为分享文件（MKV 通常走这里）
                    if (typeof wx.shareFileMessage === 'function') { // 支持分享
                        wx.shareFileMessage({ // 直接发给朋友/文件传输助手
                            filePath: tempPath, // 文件
                            fail: () => wx.showModal({ // 分享也失败就显示路径
                                title: '无法保存到相册', // 标题
                                content: 'MKV 等格式系统相册不支持，文件已下载到：' + tempPath, // 内容
                                showCancel: false, // 只确认
                            }),
                        });
                    } else { // 老基础库
                        wx.showModal({
                            title: '无法保存到相册', // 标题
                            content: '文件已下载到：' + tempPath, // 内容
                            showCancel: false, // 只确认
                        });
                    }
                },
            });
        }).catch((err) => { // 下载失败
            this.setData({exportMessage: '下载失败：' + err.message}); // 提示
        });
    },
});
