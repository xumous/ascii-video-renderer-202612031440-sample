'use strict'; // 严格模式：进程管理代码必须严谨，避免变量拼错导致子进程泄漏

/**
 * 徐某播放引擎（Electron 主进程版）：ffmpeg 解码视频帧 + ffplay 播放原声。
 *
 * 为什么不用 <video> 标签：
 *   1. 原版要求“每一帧都转成字符画”，需要拿到原始 RGB 像素，<video> 受同源/CORS 限制不方便；
 *   2. 统一走随包分发的 ffmpeg，Windows 上不依赖系统解码器（HEVC、MKV 等格式都能播）；
 *   3. 与导出共用同一套解码参数（scale 到“列×行”网格），保证预览与导出画面一致。
 *
 * 数据流：
 *   ffmpeg(-re 实时) --rawvideo rgb24--> 主进程读帧 --> 渲染进程 Canvas 绘制
 *   ffplay (只播声音，-nodisp)  —— 与视频解码同时启动，音量由 -volume 控制
 */

// 子进程模块：spawn 用于长管道
const {spawn} = require('child_process'); // 只需 spawn
// ffmpeg 工具层：定位工具、读媒体信息
const xu = require('./ffmpeg'); // 复用 BASE_FLAGS / probeMedia / findFfmpeg 等
// 渲染引擎：算行数、格宽高
const ascii = require('./ascii'); // rowCount / CELL_W / CELL_H

/**
 * 播放引擎类。
 * 一个实例对应一个打开的文件；换文件时先 close() 再 open()。
 */
class XuPlayback { // 类名带徐某拼音，呼应署名规范
    /**
     * @param {function} onFrame 每解码出一帧网格时回调 (grid:Buffer, seq:number, columns:number, rows:number)
     * @param {function} onEnd 播放自然结束时回调
     */
    constructor(onFrame, onEnd) { // 回调由 main.js 注入（把帧转发给渲染进程）
        // 帧回调
        this.onFrame = onFrame || (() => {
        }); // 兜底空函数
        // 结束回调
        this.onEnd = onEnd || (() => {
        }); // 兜底空函数
        // 当前文件路径
        this.path = ''; // 空表示没打开
        // 媒体信息（宽高/时长/音轨）
        this.info = new xu.MediaInfo(); // 默认未知
        // 列数
        this.columns = 300; // 默认 300，与 SPEC 一致
        // 帧率
        this.fps = 24; // 默认 24
        // 音量 0~100
        this.volume = 50; // 默认 50
        // 解码进程
        this.decoder = null; // ffmpeg
        // 音频进程
        this.audio = null; // ffplay
        // 停止标志：给读帧循环用
        this.stopped = true; // 初始未播放
        // 已解码帧数（换算播放位置）
        this.frames = 0; // 逐帧累加
        // 起始偏移（暂停后从当前位置继续）
        this.startOffset = 0; // 秒
        // 帧序号（渲染进程用来丢旧帧）
        this.seq = 0; // 递增
        // 是否正在播放
        this.playing = false; // 状态位
        // 是否循环播放（SPEC 要求保留“播放循环”能力）
        this.loop = false; // 默认关闭
    } // 构造函数结束

    /**
     * 打开媒体文件（只探测信息，不自动播放）。
     * @returns {object} 媒体信息（含 rows 与输出尺寸，供界面显示）
     */
    open(filePath, options) { // options = {columns, fps, volume}
        // 先彻底停止上一轮播放，避免两个解码进程抢资源
        this.stop(); // 内部会清空进程
        // 记录路径
        this.path = filePath; // 绝对路径
        // 列数钳位 10~800
        this.columns = Math.max(ascii.MIN_COLUMNS, Math.min(ascii.MAX_COLUMNS, parseInt(options && options.columns, 10) || 300)); // 列数
        // 帧率钳位 1~60
        this.fps = Math.max(1, Math.min(60, parseInt(options && options.fps, 10) || 24)); // 帧率
        // 音量钳位 0~100
        this.volume = Math.max(0, Math.min(100, parseInt(options && options.volume, 10)));
        // 音量可能是 NaN（options 没传），兜底 50
        if (!Number.isFinite(this.volume)) this.volume = 50; // 兜底
        // 探测媒体信息（首次打开会有几百毫秒的 ffprobe 开销，可接受）
        this.info = xu.probeMedia(filePath); // MediaInfo
        // 按源比例算字符行数
        const rows = ascii.rowCount(this.info.width, this.info.height, this.columns); // 至少 1 行
        // 返回给渲染进程展示的信息
        return { // 对象
            width: this.info.width, // 源宽
            height: this.info.height, // 源高
            duration: this.info.duration, // 时长
            hasAudio: this.info.hasAudio, // 是否有音轨
            error: this.info.error, // 错误说明
            columns: this.columns, // 列数
            rows, // 行数
            outWidth: this.columns * ascii.CELL_W, // 输出位图宽
            outHeight: rows * ascii.CELL_H, // 输出位图高
            fps: this.fps, // 帧率
            volume: this.volume, // 音量
        }; // 返回结束
    } // 方法结束

    /**
     * 当前列数对应的字符行数。
     */
    rows() { // 每次按最新列数计算，避免列数改动后行数不同步
        return ascii.rowCount(this.info.width, this.info.height, this.columns); // 与渲染/导出同一公式
    } // 方法结束

    /**
     * 播放位置（秒）：起始偏移 + 已解码帧数 / 帧率。
     */
    position() { // 供暂停续播使用
        return this.startOffset + this.frames / Math.max(1, this.fps); // 浮点秒
    } // 方法结束

    /**
     * 从 offset 秒开始播放（暂停后恢复也走这里）。
     * @returns {boolean} 成功启动返回 true
     */
    start(offset) { // 参数可省略
        // 没有打开文件不能播
        if (!this.path) return false; // 失败
        // 源尺寸无效不能播
        if (this.info.width <= 0 || this.info.height <= 0) return false; // 失败
        // 先停掉可能存在的旧进程（暂停续播时旧进程已经停了，这里是保险）
        this.stop(); // 清理
        // 起始偏移（不能为负）
        this.startOffset = Math.max(0, Number(offset) || 0); // 秒
        // 帧计数归零（位置由 startOffset 表示）
        this.frames = 0; // 清零
        // 清除停止标志
        this.stopped = false; // 允许读帧
        // 找 ffmpeg
        const ffmpeg = xu.findFfmpeg(); // 绝对路径
        // 没找到就失败（界面会提示定位 ffmpeg）
        if (!ffmpeg) return false; // 失败
        // 行数
        const rows = this.rows(); // 至少 1
        // 行数非法
        if (rows <= 0) return false; // 失败
        // 解码参数：
        //   -ss 放在 -i 前是“快速定位”（跳到最近关键帧），对本程序暂停续播足够精确；
        //   -re 让 ffmpeg 按原速输出，否则会一瞬间读完整个文件；
        //   fps 滤镜保证输出帧率与界面设定一致（原视频 60fps 也能降到 24fps 播放）。
        const args = [...xu.BASE_FLAGS, '-v', 'error',
            '-ss', this.startOffset.toFixed(3), // 起始时间
            '-re', // 实时读取
            '-i', this.path, // 输入
            '-map', '0:v:0', '-an', // 只要视频
            '-vf', `scale=${this.columns}:${rows}:flags=bilinear,fps=${this.fps}`, // 缩到网格
            '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1']; // 原始 RGB 到 stdout
        // 启动解码进程；stderr 丢弃（-v error 已经很少输出，避免管道塞满）
        this.decoder = spawn(ffmpeg, args, {windowsHide: true, stdio: ['ignore', 'pipe', 'ignore']}); // 进程
        // 有音轨且找到 ffplay 才播声音
        if (this.info.hasAudio) { // 判断
            // 找 ffplay（与 ffmpeg 同目录）
            const ffplay = xu.findFfplay(ffmpeg); // 可能为空
            // 找到就启动
            if (ffplay) { // 判断
                // ffplay 只播声音：-nodisp 不出窗口，-autoexit 播完自动退出，-volume 0~100
                this.audio = spawn(ffplay, ['-nodisp', '-autoexit', '-loglevel', 'error',
                    '-ss', this.startOffset.toFixed(3), // 与视频对齐（同样快速定位）
                    '-volume', String(this.volume), // 音量
                    this.path], {windowsHide: true, stdio: 'ignore'}); // 不接管任何管道
            } // 判断结束
        } // 音轨判断结束
        // 标记播放中
        this.playing = true; // 状态
        // 启动读帧循环（不 await，后台跑）
        this._readLoop(rows); // 传入行数避免循环里重复计算
        // 成功
        return true; // 返回
    } // 方法结束

    /**
     * 读帧循环：把 ffmpeg 的原始字节流切成“一帧网格”并回调出去。
     * 用异步迭代（for-await）读取 stdout，天然带背压：渲染进程处理慢时流会自动暂停，
     * 内存不会随着播放时长增长（对应 SPEC“逐帧流式处理”）。
     */
    async _readLoop(rows) { // 私有方法（下划线前缀约定）
        // 一帧网格字节数
        const frameBytes = this.columns * rows * 3; // 例如 300*84*3 = 75600
        // 当前解码进程引用（循环里不变，避免中途被 stop 改掉后误读新进程）
        const proc = this.decoder; // 快照
        // 进程不存在直接返回
        if (!proc || !proc.stdout) return; // 防御
        // 待处理字节
        let pending = Buffer.alloc(0); // 初始空
        // 逐块读取；进程被 kill 时迭代会自动结束
        try { // try 包裹，kill 时可能抛 ERR_STREAM_PREMATURE_CLOSE
            for await (const chunk of proc.stdout) { // 逐块
                // 已被停止：立即退出，不再回调
                if (this.stopped) break; // 跳出
                // 拼接缓冲
                pending = pending.length ? Buffer.concat([pending, chunk]) : chunk; // 首次引用省复制
                // 凑够一帧就回调
                while (pending.length >= frameBytes) { // 可能多帧
                    // 切出一帧（视图，不复制）
                    const grid = pending.subarray(0, frameBytes); // 网格
                    // 后移游标
                    pending = pending.subarray(frameBytes); // 剩余
                    // 帧计数 +1
                    this.frames += 1; // 用于算播放位置
                    // 序号 +1
                    this.seq += 1; // 渲染进程据此丢弃过时帧
                    // 回调给 main.js（转发给渲染进程）
                    this.onFrame(Buffer.from(grid), this.seq, this.columns, rows); // Buffer.from 复制一份，因为 subarray 依赖大缓冲
                } // while 结束
            } // for-await 结束
        } catch (e) { // 进程被终止时迭代器会抛错，这是正常现象
            // 停止状态下的异常一律忽略
        } // try 结束
        // 循环结束说明视频播完了（或被打断）
        if (this.stopped) return; // 被打断就不再触发 onEnd
        // 标记不再播放
        this.playing = false; // 状态复位
        // 自然结束：清理进程
        this._killAll(); // 回收 ffmpeg/ffplay
        // 是否循环播放
        if (this.loop) { // 循环
            // 从头再来
            this.start(0); // 递归启动
            // 结束本轮
            return; // 返回
        } // 判断结束
        // 通知界面“播放结束”
        this.onEnd(); // 回调
    } // 方法结束

    /**
     * 暂停：记录当前位置并停止进程（对应原版“暂停”按钮）。
     * @returns {number} 当前位置（秒）
     */
    pause() { // 返回位置供续播
        // 先取位置（stop 会清进程但不清 frames）
        const pos = this.position(); // 秒
        // 停止进程
        this.stop(); // 停
        // 返回位置
        return pos; // 调用方保存
    } // 方法结束

    /**
     * 设置音量：ffplay 命令行音量无法热改，因此下次播放生效。
     * 正在播放时为了让用户立刻听到变化，会以当前位置重启音频进程。
     */
    setVolume(v) { // 0~100
        // 钳位
        this.volume = Math.max(0, Math.min(100, parseInt(v, 10) || 0)); // 整数
        // 正在播放且有音轨，才需要重启音频
        if (this.playing && this.info.hasAudio && this.audio) { // 判断
            // 结束旧音频进程
            try {
                this.audio.kill();
            } catch (e) { /* 已退出 */
            } // 忽略异常
            // 找工具
            const ffmpeg = xu.findFfmpeg(); // ffmpeg 路径
            // ffplay 与 ffmpeg 同目录
            const ffplay = ffmpeg ? xu.findFfplay(ffmpeg) : ''; // 路径
            // 找到才重启
            if (ffplay) { // 判断
                // 用当前位置重启音频，保持与画面大致同步
                this.audio = spawn(ffplay, ['-nodisp', '-autoexit', '-loglevel', 'error',
                    '-ss', this.position().toFixed(3), // 当前位置
                    '-volume', String(this.volume), // 新音量
                    this.path], {windowsHide: true, stdio: 'ignore'}); // 不接管管道
            } // 判断结束
        } // 判断结束
    } // 方法结束

    /**
     * 停止播放并回收所有子进程（不改变 startOffset 以外的状态）。
     */
    stop() { // 停止
        // 置停止标志，读帧循环会自行跳出
        this.stopped = true; // 标志
        // 回收进程
        this._killAll(); // 杀进程
        // 状态复位
        this.playing = false; // 不再播放
    } // 方法结束

    /**
     * 真正杀进程的地方：Windows 下 kill() 就是 TerminateProcess，立即生效。
     */
    _killAll() { // 内部方法
        // 杀解码进程
        if (this.decoder) { // 存在
            try {
                this.decoder.kill();
            } catch (e) { /* 已退出 */
            } // 忽略异常
            // 断开引用，避免对象被悬挂进程引用
            this.decoder = null; // 置空
        } // 判断结束
        // 杀音频进程
        if (this.audio) { // 存在
            try {
                this.audio.kill();
            } catch (e) { /* 已退出 */
            } // 忽略异常
            // 置空
            this.audio = null; // 置空
        } // 判断结束
    } // 方法结束

    /**
     * 关闭当前文件：停止 + 清空状态（换文件时调用）。
     */
    close() { // 关闭
        // 停止播放
        this.stop(); // 停
        // 清空路径
        this.path = ''; // 空
        // 清空信息
        this.info = new xu.MediaInfo(); // 新的空对象
        // 位置清零
        this.frames = 0; // 帧数
        // 偏移清零
        this.startOffset = 0; // 秒
        // 序号清零
        this.seq = 0; // 序号
    } // 方法结束
} // 类结束

// 导出
module.exports = {XuPlayback}; // main.js 里 new XuPlayback(...)
