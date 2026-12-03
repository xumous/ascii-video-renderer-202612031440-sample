'use strict'; // 严格模式：HTTP 服务处理用户输入，严格模式能提前暴露拼写错误导致的隐式全局变量
// ↑ 只作用于本文件

/**
 * 徐某 ASCII 实时播放引擎（Node.js 版）
 *
 * 对应 Python 版 xu_ffmpeg.PlaybackEngine，但声音交给浏览器 <audio>，
 * 因此这里只负责“解码成 列×行 的原始 RGB 网格，并保留最新一帧”。
 *
 * 为什么用 -re：不加它 ffmpeg 会用磁盘速度瞬间读完整段视频，
 * 前端还在画第 3 帧，后端已经把整部电影解完，内存/CPU 全白费。
 * -re 让 ffmpeg 按真实帧率节奏读流，天然充当播放时钟。
 *
 * 为什么要“只保留最新帧”：浏览器轮询 /api/frame，若渲染跟不上就自动丢帧，
 * 这是实时播放的标准做法（丢帧保时序），也能避免帧队列无限增长。
 */

// 子进程模块：spawn 启动 ffmpeg
const {spawn} = require('child_process'); // 只用到 spawn
// 路径模块：拼接绝对路径
const path = require('path'); // Windows/Linux 通用
// 渲染算法常量（列数范围、行数换算、字符格尺寸）
const ascii = require('./ascii'); // 行列换算必须与导出完全一致
// ffmpeg 工具层：定位可执行文件、探测媒体信息
const ff = require('./ffmpeg'); // 复用已经实现好的 find/probe

/**
 * 播放引擎类。
 */
class XuPlaybackEngine { // 一个实例对应“当前打开的一个视频”
    constructor() { // 初始化所有字段
        this.path = ''; // 当前视频绝对路径；空串表示没有打开
        this.columns = 300; // 字符列数（默认 300，与原版滑块默认值一致）
        this.fps = 24; // 字符画刷新帧率（默认 24）
        this.info = null; // MediaInfo 对象
        this.rows = 0; // 当前列数对应的字符行数
        this.playing = false; // 是否正在播放
        this.proc = null; // ffmpeg 解码子进程
        this.grid = null; // 最新一帧的网格数据（rows*columns*3 字节）
        this.seq = 0; // 帧序号，每次解码出新帧 +1，前端据此判断是否需要重绘
        this.frames = 0; // 本轮播放已解码帧数，用于换算播放位置
        this.startOffset = 0; // 本轮播放起点（秒），暂停续播时使用
        this.volume = 50; // 音量（0~100），仅用于状态展示，实际音量由浏览器控制
    }

    /**
     * 打开视频：只做探测，不自动播放。
     * @returns {object} MediaInfo
     */
    open(filePath, columns, fps, volume) { // 参数可选
        // 先停掉上一轮播放，避免两个解码进程同时输出
        this.stop(); // 幂等
        // 记录路径
        this.path = filePath; // 绝对路径
        // 列数夹到合法范围
        this.columns = Math.max(ascii.MIN_COLUMNS, Math.min(ascii.MAX_COLUMNS, parseInt(columns, 10) || 300)); // 10~800
        // 帧率夹到 1~60
        this.fps = Math.max(1, Math.min(60, parseInt(fps, 10) || 24)); // 1~60
        // 音量夹到 0~100
        this.volume = Math.max(0, Math.min(100, parseInt(volume, 10) || 50)); // 0~100
        // 探测媒体信息（分辨率/时长/是否有音轨）
        this.info = ff.probeMedia(filePath); // 失败时 info.error 有值
        // 计算字符行数（宽高非法时为 0）
        this.rows = ascii.rowCount(this.info.width, this.info.height, this.columns); // 0 表示无法播放
        // 清空上一轮残留的帧
        this.grid = null; // 无帧
        // 序号归零
        this.seq = 0; // 前端会重新拉取
        // 已解码帧数归零
        this.frames = 0; // 位置归零
        // 起点归零
        this.startOffset = 0; // 从 0 秒开始
        // 返回信息
        return this.info; // 调用方序列化成 JSON
    }

    /**
     * 开始播放（或从 offset 秒续播）。
     * @param {number} offsetSec 起始秒数
     * @param {number} columns 列数（可选，用于滑杆改动后重启）
     * @param {number} fps 帧率（可选）
     * @returns {boolean} 是否成功启动
     */
    start(offsetSec, columns, fps) { // 返回布尔
        // 没有打开视频就没法播
        if (!this.path || !this.info || this.info.width <= 0) return false; // 早退
        // 如果调用方给了新列数，就重新算行数（列数变了网格尺寸也变）
        if (columns) this.columns = Math.max(ascii.MIN_COLUMNS, Math.min(ascii.MAX_COLUMNS, parseInt(columns, 10) || this.columns)); // 夹范围
        // 帧率同理
        if (fps) this.fps = Math.max(1, Math.min(60, parseInt(fps, 10) || this.fps)); // 夹范围
        // 列数或分辨率变化后必须重算行数，否则网格字节数对不上，帧会错位
        this.rows = ascii.rowCount(this.info.width, this.info.height, this.columns); // 行数
        // 行数为 0（分辨率非法）不能播
        if (this.rows <= 0) return false; // 早退
        // 停掉旧进程
        this.stop(); // 幂等
        // 定位 ffmpeg
        const ffmpeg = ff.findFfmpeg(); // 绝对路径
        // 没 ffmpeg 无法解码
        if (!ffmpeg) return false; // 调用方提示
        // 起始位置夹到非负
        this.startOffset = Math.max(0, Number(offsetSec) || 0); // 秒
        // 清空上一轮帧与计数
        this.grid = null; // 无帧
        // 序号归零，前端从 0 开始重新拉
        this.seq = 0; // 归零
        // 已解码帧数归零
        this.frames = 0; // 归零
        // 参数：-ss 放在 -i 前面是“快速定位”，对本程序暂停续播足够精确
        const args = [ffmpeg, '-hide_banner', '-nostdin', '-v', 'error',
            '-ss', this.startOffset.toFixed(3), // 定位（关键帧级）
            '-re', // 按真实速度读取，避免瞬间读完整个文件
            '-i', this.path, // 输入
            '-map', '0:v:0', // 只取视频流
            '-an', // 不解码音频（声音由浏览器 <audio> 播放）
            '-vf', `scale=${this.columns}:${this.rows}:flags=bilinear,fps=${this.fps}`, // 缩放到网格 + 固定帧率
            '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1']; // 原始 RGB 输出到 stdout
        // 启动解码进程
        this.proc = spawn(args[0], args.slice(1), { // spawn 返回子进程
            windowsHide: true, // Windows 下不弹黑框
            stdio: ['ignore', 'pipe', 'ignore'], // stdout 接管道，stderr 丢弃（-v error 已经很少）
        }); // 启动完成
        // 进程出错时（可执行文件被删等）不能抛出未捕获异常
        this.proc.on('error', () => {
            this.playing = false;
        }); // 标记停止
        // 标记正在播放
        this.playing = true; // 前端轮询据此判断
        // 后台异步读取帧
        this.readLoop(); // 不 await，让 HTTP 立即返回
        // 成功
        return true; // 返回
    }

    /**
     * 读帧循环：把 stdout 字节流切成 rows*columns*3 一帧，只保存最新一帧。
     * 用 async 迭代而不是 data 事件，天然带背压：读多快由本循环决定。
     */
    async readLoop() { // async 方法（不阻塞调用方）
        // 本轮的帧字节数（中途列数变了也不影响这一轮已启动的管道）
        const frameBytes = this.columns * this.rows * 3; // 一帧大小
        // 当前进程引用（避免 this.proc 被其它请求改掉）
        const proc = this.proc; // 局部变量
        // 进程不存在直接返回
        if (!proc || !proc.stdout) {
            this.playing = false;
            return;
        } // 防御
        // 待处理缓冲
        let buf = Buffer.alloc(0); // 空
        // 异常（管道被 kill 时的 ERR_STREAM_PREMATURE_CLOSE）统一在这里吞掉
        try { // 开始
            // 分块读取
            for await (const chunk of proc.stdout) { // chunk 通常 64KB
                // 拼接缓冲
                buf = buf.length ? Buffer.concat([buf, chunk]) : chunk; // 减少一次拷贝
                // 够一帧就更新最新帧
                while (buf.length >= frameBytes) { // 可能一次来好几帧
                    // 必须拷贝：subarray 是视图，buf 后续会被 concat 替换，直接存会读到错数据
                    this.grid = Buffer.from(buf.subarray(0, frameBytes)); // 最新帧
                    // 序号 +1，前端发现序号变化才重绘
                    this.seq += 1; // 递增
                    // 已解码帧数 +1，用于换算播放位置
                    this.frames += 1; // 递增
                    // 丢弃已处理部分
                    buf = buf.subarray(frameBytes); // 剩余字节
                }
            }
        } catch (e) { // 管道异常（例如 stop() 杀了进程）
            // 忽略：停止播放本来就该让读循环结束
        } finally { // 无论如何
            // 只有“当前进程还是本轮这个进程”时才标记停止；否则说明已经重新 start 了新进程，
            // 旧循环的收尾不能把新播放的状态错误改成“已停止”（这是并发重启最容易踩的坑）
            if (this.proc === proc) this.playing = false; // 前端据此显示“已停止”
        }
    }

    /**
     * 当前播放位置（秒）：起点 + 已解码帧数 / 帧率。
     */
    position() { // 返回秒数
        // 已解码帧数除以帧率就是推进的时间
        return this.startOffset + this.frames / Math.max(1, this.fps); // 至少除以 1
    }

    /**
     * 暂停：记录位置并停掉解码进程。返回当前位置供续播。
     */
    pause() { // 返回秒数
        // 先算位置（stop 会清零帧数）
        const pos = this.position(); // 当前秒
        // 停进程
        this.stop(); // 保留 grid（暂停时画面要留在屏幕上）
        // 返回位置
        return pos; // 前端记录
    }

    /**
     * 停止：杀掉解码进程并清空状态。可以重复调用。
     */
    stop() { // 无返回值
        // 取进程并置空
        const proc = this.proc; // 局部引用
        // 清空引用，避免重复 kill
        this.proc = null; // 置空
        // 有进程就杀
        if (proc && proc.exitCode === null) { // 仍在运行
            try { // kill 可能抛异常
                proc.kill(); // 温和终止
            } catch (e) { // 忽略
                // 进程可能已消失
            }
            // 1 秒后仍未退出就强杀，防止 ffmpeg 卡在写管道
            const t = setTimeout(() => { // 定时器
                try { // 同样保护
                    if (proc.exitCode === null) proc.kill('SIGKILL'); // 强杀
                } catch (e) { // 忽略
                    // 忽略
                }
            }, 1000); // 1 秒
            // 不阻止进程退出
            t.unref(); // 释放事件循环引用
        }
        // 标记停止
        this.playing = false; // 状态
        // 已解码帧数不清零（pause 需要它算位置；start 时会重置）
    }

    /**
     * 关闭视频：停止播放并清空全部状态。
     */
    close() { // 无返回值
        // 停进程
        this.stop(); // 幂等
        // 清空路径
        this.path = ''; // 无视频
        // 清空信息
        this.info = null; // 无信息
        // 清空帧
        this.grid = null; // 无画面
        // 序号归零
        this.seq = 0; // 归零
        // 帧数归零
        this.frames = 0; // 归零
        // 起点归零
        this.startOffset = 0; // 归零
        // 行数归零
        this.rows = 0; // 归零
    }
}

// 导出播放引擎
module.exports = {XuPlaybackEngine}; // server.js 解构使用
