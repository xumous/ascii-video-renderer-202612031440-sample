/**
 * 徐某 ffmpeg 工具层（Node.js 版）：定位、探测、编码器挑选、导出视频
 *
 * 与 python-tk/src/xu_ffmpeg.py 一一对应，核心是**长视频截断 bug 的强制修复**：
 *   1. 音频加 `-af apad`（无限补静音）再 `-shortest`，让"视频帧结束"决定收尾，
 *      绝不允许较短的音轨把视频提前砍断；
 *   2. 逐帧计数，结束帧数 < 期望帧数 × 0.98 → 判"导出中断"，删除临时文件，不报完成；
 *   3. 先写临时文件（同目录 `.名字-ascii-随机码.ext`），全部校验通过才原子改名；
 *      目标已存在时自动追加 `_1`、`_2`…，绝不覆盖旧文件；
 *   4. 导出完成后再用 ffprobe 读产物时长，与期望时长/源视频时长比对（容差 1.5%）；
 *   5. 逐帧流式处理，不把整段视频读进内存，长视频也不会内存膨胀；
 *   6. 取消导出时杀掉两个子进程并删除临时文件，不留半成品。
 *
 * 为什么用"解码进程 → 本进程渲染 → 编码进程"的三段式管道：
 * ffmpeg 只会解码/编码，把视频帧变成字符画是纯 CPU 的像素运算，
 * 只能在 Node 里做；三段式能用管道背压天然限流，不会一帧一帧堆在内存里。
 */
'use strict';

// 原生 child_process：spawn 启动长驻子进程，spawnSync 跑短命令（探测/编码器自检）。
const {spawn, spawnSync} = require('child_process');
// 原生 fs：判断文件、读日志、改名前后的清理。
const fs = require('fs');
// 原生 path：拼临时文件路径、取扩展名。
const path = require('path');
// events.once：把流事件包成 Promise，用来等 'drain'（背压）与子进程退出。
const {once} = require('events');
// 图集尺寸常量：输出像素宽高 = 列数×4、行数×8。
const atlas = require('./atlas');
// 渲染引擎：把解码出的网格帧渲染成字符画位图。
const engine = require('./engine');
// 全局配置：目录、列数范围、容差等。
const config = require('./config');
// 工具层：唯一路径、字节格式化等。
const util = require('./util');

// 基础参数：-hide_banner 去掉版权横幅；-nostdin 禁止 ffmpeg 抢标准输入（否则会挂住）。
const BASE_FLAGS = ['-hide_banner', '-nostdin'];

// 把 stderr 尾部保存在内存里的字节上限：够定位错误，又不会被长视频刷爆内存。
const STDERR_TAIL_LIMIT = 8000;

/**
 * 按平台补全可执行文件后缀。
 * Windows 上 ffmpeg 必须是 ffmpeg.exe，Linux/macOS 上没有后缀。
 */
function exeName(name) {
    // 判断是否 Windows（用 process.platform 而不是路径风格，更可靠）。
    return process.platform === 'win32' ? name + '.exe' : name;
}

/**
 * 列出可能放着 ffmpeg 的目录，顺序即优先级。
 *
 * 优先级设计：
 *   1) 环境变量 XU_FFMPEG（可指向目录，也可直接指向 ffmpeg 可执行文件）——便于批处理临时指定；
 *   2) 版本目录自带 ffmpeg/ 与 ffmpeg/bin（构建脚本会把 shared/ffmpeg/bin 复制过来）；
 *   3) 仓库 shared/ffmpeg/bin（开发时无需复制也能直接用）；
 *   4) 系统常见安装位置；
 *   最后才落到 PATH 查找，保证"随包分发"永远优先于系统安装（版本可控）。
 */
function candidateDirs() {
    // 结果数组，按优先级追加。
    const dirs = [];
    // 环境变量指定的目录/文件。
    const env = process.env.XU_FFMPEG;
    // 只有非空才处理。
    if (env) {
        try {
            // 是文件就取它的父目录。
            if (fs.statSync(env).isFile()) dirs.push(path.dirname(env));
            // 否则当成目录。
            else dirs.push(env);
        } catch (err) {
            // 路径不存在就当目录处理（后面 isFile 判断会自动跳过）。
            dirs.push(env);
        }
    }
    // 版本目录下的 ffmpeg（构建时复制进来）。
    dirs.push(path.join(config.PACKAGE_ROOT, 'ffmpeg'));
    // 有些发行包多一层 bin。
    dirs.push(path.join(config.PACKAGE_ROOT, 'ffmpeg', 'bin'));
    // 仓库共享目录（开发态直接可用，避免每次复制几百 MB 的二进制作业）。
    dirs.push(path.join(config.REPO_ROOT, 'shared', 'ffmpeg', 'bin'));
    // Windows 常见安装位置。
    dirs.push('C:\\ffmpeg\\bin');
    // Program Files 下的安装。
    dirs.push('C:\\Program Files\\ffmpeg\\bin');
    // Linux/macOS 常见位置。
    dirs.push('/usr/bin');
    // 本地编译安装的默认位置。
    dirs.push('/usr/local/bin');
    // 去重：重复目录不会造成错误，但少一次 stat 更快。
    const seen = new Set();
    // 过滤并返回。
    return dirs.filter(function keep(d) {
        // 空值直接丢弃。
        if (!d) return false;
        // 已经出现过就丢弃。
        if (seen.has(d)) return false;
        // 记录后保留。
        seen.add(d);
        return true;
    });
}

/**
 * 在候选目录与 PATH 中查找 ffmpeg 系列工具。
 *
 * 返回绝对路径；找不到返回空串（由调用方提示"未找到 ffmpeg"）。
 */
function findTool(name) {
    // 带平台后缀的可执行文件名。
    const exe = exeName(name);
    // 先扫候选目录：这里命中就是"自带版本"，优先级最高。
    for (const dir of candidateDirs()) {
        // 拼出候选绝对路径。
        const candidate = path.join(dir, exe);
        // 必须是存在的文件（目录不算）。
        if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
            // 返回绝对路径。
            return path.resolve(candidate);
        }
    }
    // 再试 PATH：spawnSync 直接跑 `-version`，能跑通说明 PATH 里确实有。
    const probe = spawnSync(exe, ['-version'], {encoding: 'utf8', timeout: 8000, windowsHide: true});
    // status === 0 说明命令存在且可执行。
    if (probe.status === 0) {
        // 继续用不带路径的名字（交给系统 PATH 解析），这样跨机器更稳。
        return name;
    }
    // 两边都没找到。
    return '';
}

// 缓存 ffmpeg 路径：探测一次就够，避免每个接口都扫一遍目录。
let cachedFfmpeg = null;
// 缓存 ffprobe 路径（依赖 ffmpeg 的目录）。
let cachedFfprobe = null;

/**
 * 定位 ffmpeg（带缓存）。
 */
function findFfmpeg() {
    // 已缓存且仍然有效就直接返回（文件可能被删，所以要再判断一次）。
    if (cachedFfmpeg && (cachedFfmpeg === 'ffmpeg' || fs.existsSync(cachedFfmpeg))) return cachedFfmpeg;
    // 重新查找并缓存。
    cachedFfmpeg = findTool('ffmpeg');
    // 返回结果。
    return cachedFfmpeg;
}

/**
 * 定位 ffprobe：优先与 ffmpeg 同目录，保证版本一致（混用版本偶尔会解析出不同字段）。
 */
function findFfprobe() {
    // 有缓存且有效直接返回。
    if (cachedFfprobe && (cachedFfprobe === 'ffprobe' || fs.existsSync(cachedFfprobe))) return cachedFfprobe;
    // 先找 ffmpeg，用它的目录推导 ffprobe。
    const ffmpeg = findFfmpeg();
    // ffmpeg 是绝对路径时，同目录找 ffprobe。
    if (ffmpeg && ffmpeg !== 'ffmpeg') {
        // 拼同目录 ffprobe。
        const sibling = path.join(path.dirname(ffmpeg), exeName('ffprobe'));
        // 存在就用它。
        if (fs.existsSync(sibling) && fs.statSync(sibling).isFile()) {
            // 缓存并返回。
            cachedFfprobe = path.resolve(sibling);
            return cachedFfprobe;
        }
    }
    // 回退到通用查找。
    cachedFfprobe = findTool('ffprobe');
    // 返回结果。
    return cachedFfprobe;
}

/**
 * 同步执行一条命令，返回 { code, stdout, stderr }。
 *
 * 为什么同步：探测、编码器自检都是"短命令 + 需要结果才能继续"，
 * 同步写起来直观，也不会让路由逻辑变成一堆 await 嵌套。
 */
function run(args, timeoutMs) {
    // spawnSync 一次性拿全量输出；windowsHide 防止弹出黑框。
    const r = spawnSync(args[0], args.slice(1), {
        // 用 Buffer 收输出，后面按 UTF-8 解释（ffmpeg 输出是 UTF-8）。
        encoding: 'buffer',
        // 超时保护：卡住的命令不能让整个服务僵死。
        timeout: timeoutMs || 30000,
        // 不读标准输入，避免 ffmpeg 等待按键。
        stdio: ['ignore', 'pipe', 'pipe'],
        // Windows 下隐藏控制台窗口。
        windowsHide: true,
    });
    // 超时或被信号杀死时 status 为 null，统一按 -1 处理。
    const code = typeof r.status === 'number' ? r.status : -1;
    // 返回码 + 输出。
    return {
        code,
        stdout: r.stdout || Buffer.alloc(0),
        stderr: r.stderr || Buffer.alloc(0),
    };
}

/**
 * 把 ffprobe 的 r_frame_rate（形如 "30000/1001"）解析成小数。
 */
function parseRate(text) {
    // 空值返回 0。
    if (!text) return 0;
    // 拆分分子/分母。
    const parts = String(text).split('/');
    // 分子。
    const num = Number(parts[0]);
    // 分母（缺省按 1 处理）。
    const den = parts.length > 1 ? Number(parts[1]) : 1;
    // 非法数据返回 0。
    if (!Number.isFinite(num) || !Number.isFinite(den) || den === 0) return 0;
    // 计算小数帧率。
    return num / den;
}

/**
 * 从 `ffmpeg -i` 的文本里解析媒体信息（没有 ffprobe 时的兜底方案）。
 */
function parseFfmpegInfo(text) {
    // 结果对象：宽高、时长、是否有音轨、错误信息。
    const info = {width: 0, height: 0, duration: 0, fps: 0, hasAudio: false, error: ''};
    // 匹配 Duration: 00:01:23.45（小时:分:秒，秒可能带小数）。
    const m = text.match(/Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)/);
    // 命中就换算成秒。
    if (m) info.duration = Number(m[1]) * 3600 + Number(m[2]) * 60 + Number(m[3].replace(',', '.'));
    // 是否找到第一条视频流（封面图 attached pic 不算）。
    let videoFound = false;
    // 逐行扫描。
    for (const rawLine of text.split(/\r?\n/)) {
        // 去掉行首空格，便于判断。
        const line = rawLine.trim();
        // 出现 Audio: 就认为有音轨（后续可用 -map 1:a:0? 容错）。
        if (line.includes('Audio:')) info.hasAudio = true;
        // 第一条真正的视频流。
        if (!videoFound && line.includes('Video:') && !line.includes('attached pic')) {
            // 标记已找到，后面的视频流（例如封面）跳过。
            videoFound = true;
            // 匹配形如 1920x1080 的分辨率。
            const sm = line.match(/(\d{2,5})x(\d{2,5})(?=[\s,[(]|$)/);
            // 命中则记录宽高。
            if (sm) {
                // 宽。
                info.width = Number(sm[1]);
                // 高。
                info.height = Number(sm[2]);
            }
            // 匹配帧率形如 24 fps / 29.97 fps。
            const fm = line.match(/([\d.]+)\s*fps/);
            // 命中则记录。
            if (fm) info.fps = Number(fm[1]);
        }
    }
    // 旋转 90/270 度时宽高要交换，否则字符画比例会错。
    const rot = text.match(/rotation\s+of\s+(-?\d+)/);
    // 命中就处理。
    if (rot) {
        // 归一化到 0~359。
        const deg = ((Number(rot[1]) % 360) + 360) % 360;
        // 90/270 度需要交换宽高。
        if (deg === 90 || deg === 270) {
            // 交换宽高（用临时变量）。
            const t = info.width;
            // 宽 = 原高。
            info.width = info.height;
            // 高 = 原宽。
            info.height = t;
        }
    }
    // 没找到视频流或分辨率无效时给出可读错误。
    if (!videoFound || info.width <= 0 || info.height <= 0) info.error = '文件中没有可用的视频流';
    // 返回解析结果。
    return info;
}

/**
 * 读取媒体信息：优先 ffprobe（JSON 输出，字段稳定），失败再用 `ffmpeg -i` 文本兜底。
 *
 * @param {string} filePath 已通过白名单校验的绝对路径
 * @returns {{width:number,height:number,duration:number,fps:number,hasAudio:boolean,error:string}}
 */
function probeMedia(filePath) {
    // 先拿工具路径。
    const ffmpeg = findFfmpeg();
    // ffprobe 可能不存在（精简版 ffmpeg 包就没有）。
    const ffprobe = findFfprobe();
    // 有 ffprobe 时走 JSON 解析。
    if (ffprobe) {
        // 只取需要的字段，输出体积小、解析快；side_data 里可能带旋转信息。
        const r = run([
            ffprobe, '-v', 'error',
            '-show_entries', 'stream=codec_type,width,height,duration,r_frame_rate:stream_tags=rotate:stream_side_data=rotation:format=duration',
            '-of', 'json', filePath,
        ], 30000);
        // 退出码 0 且拿到输出才解析。
        if (r.code === 0 && r.stdout.length > 0) {
            // 尝试 JSON 解析，失败不抛错，继续走 ffmpeg 兜底。
            try {
                // 转成对象。
                const data = JSON.parse(r.stdout.toString('utf8'));
                // 结果对象。
                const info = {width: 0, height: 0, duration: 0, fps: 0, hasAudio: false, error: ''};
                // format.duration 通常是整段时长，最准，优先采用。
                info.duration = Number((data.format && data.format.duration) || 0) || 0;
                // 旋转角度，默认 0。
                let rotation = 0;
                // 是否已经取到第一条视频流。
                let found = false;
                // 遍历所有流。
                for (const s of data.streams || []) {
                    // 音频流只关心"有没有"。
                    if (s.codec_type === 'audio') {
                        // 标记有音轨。
                        info.hasAudio = true;
                        // 继续看下一个流。
                        continue;
                    }
                    // 只看第一条视频流。
                    if (s.codec_type === 'video' && !found) {
                        // 标记已找到。
                        found = true;
                        // 宽度。
                        info.width = Number(s.width || 0) || 0;
                        // 高度。
                        info.height = Number(s.height || 0) || 0;
                        // 流时长兜底（format 没有时长时用）。
                        if (!info.duration) info.duration = Number(s.duration || 0) || 0;
                        // 帧率（原始帧率，用于展示）。
                        info.fps = parseRate(s.r_frame_rate);
                        // 老版本用 tags.rotate 表示旋转。
                        if (s.tags && s.tags.rotate) rotation = Number(s.tags.rotate) || 0;
                        // 新版本用 side_data_list[].rotation。
                        for (const sd of s.side_data_list || []) {
                            // 命中 rotation 字段。
                            if (sd && sd.rotation !== undefined) rotation = Math.round(Number(sd.rotation) || 0);
                        }
                    }
                }
                // 旋转 90/270 度交换宽高，保证字符画比例正确。
                const deg = ((rotation % 360) + 360) % 360;
                // 需要交换的情况。
                if (deg === 90 || deg === 270) {
                    // 临时保存宽度。
                    const t = info.width;
                    // 宽 = 原高。
                    info.width = info.height;
                    // 高 = 原宽。
                    info.height = t;
                }
                // 有视频流且宽高有效，直接返回。
                if (found && info.width > 0 && info.height > 0) return info;
                // 没有可用视频流时返回带错误信息的结果。
                info.error = '文件中没有可用的视频流';
                // 返回。
                return info;
            } catch (err) {
                // JSON 异常（半截输出等）时静默失败，交给下面的 ffmpeg 兜底。
            }
        }
    }
    // 没有 ffprobe 或解析失败：用 `ffmpeg -i` 兜底。
    if (ffmpeg) {
        // 只读输入时 ffmpeg 退出码非 0 是正常现象，能不能解析出信息才是判据。
        const r = run([ffmpeg].concat(BASE_FLAGS, ['-v', 'info', '-i', filePath]), 30000);
        // 解析 stderr（ffmpeg 的媒体信息都打在 stderr 上）。
        const info = parseFfmpegInfo((r.stderr.toString('utf8') + r.stdout.toString('utf8')));
        // 有宽高就算成功。
        if (info.width > 0) return info;
        // 解析不到时补一个通用错误。
        if (!info.error) info.error = '无法解析视频信息';
        // 返回失败结果。
        return info;
    }
    // 连 ffmpeg 都没有。
    return {width: 0, height: 0, duration: 0, fps: 0, hasAudio: false, error: '未找到可用的 ffmpeg / ffprobe'};
}

/**
 * 实测某个编码器是否真的能用（比查 `-encoders` 列表可靠得多）。
 *
 * 为什么必须实测：显卡驱动/硬件不匹配时，编码器虽然出现在列表里，
 * 初始化照样失败；只有真的编码一帧黑画面才知道能不能用。
 * 这一步是"GPU 失败自动回退 CPU"的判据。
 */
function probeEncoder(ffmpeg, encoder, width, height) {
    // 用 lavfi 生成 1 帧黑色，编码到 null 输出（不落盘）。
    const r = run([
        ffmpeg,
    ].concat(BASE_FLAGS, [
        '-v', 'error',
        // lavfi 造画面：2 秒内只出 1 帧，尺寸取实际输出的宽高（至少 2×2 防非法）。
        '-f', 'lavfi', '-i', 'color=c=black:s=' + Math.max(2, width) + 'x' + Math.max(2, height) + ':r=1:d=0.1',
        // 只编 1 帧就够判断初始化是否成功。
        '-frames:v', '1',
        // 指定待测编码器。
        '-c:v', encoder,
        // 编码器普遍要求 yuv420p，与真正导出时保持一致。
        '-pix_fmt', 'yuv420p',
        // 输出到空设备，不产生文件。
        '-f', 'null', '-',
    ]), 15000);
    // 退出码 0 才算可用。
    return r.code === 0;
}

/**
 * 按"用户偏好 → 显卡 → CPU"给出编码器候选顺序。
 *
 * @param {string} pref auto|cpu|nvenc|qsv|amf
 * @param {boolean} hevc true=H.265，false=H.264
 */
function encoderCandidates(pref, hevc) {
    // 显卡编码器前缀：h264_ / hevc_。
    const prefix = hevc ? 'hevc_' : 'h264_';
    // CPU 编码器：libx265 / libx264。
    const cpu = hevc ? 'libx265' : 'libx264';
    // 统一小写，容忍大写输入。
    const p = String(pref || 'auto').trim().toLowerCase();
    // 候选列表。
    const out = [];
    // 只要不是强制 CPU，就按 自动/指定 追加显卡编码器。
    if (p !== 'cpu') {
        // auto = 三个显卡编码器全试。
        const auto = p === 'auto';
        // NVIDIA 显卡。
        if (auto || p === 'nvenc') out.push(prefix + 'nvenc');
        // Intel 核显。
        if (auto || p === 'qsv') out.push(prefix + 'qsv');
        // AMD 显卡。
        if (auto || p === 'amf') out.push(prefix + 'amf');
    }
    // 最后一定是 CPU 兜底（保证总能导出）。
    out.push(cpu);
    // 去重但保持顺序。
    return out.filter(function unique(v, i, arr) {
        return arr.indexOf(v) === i;
    });
}

/**
 * 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。
 *
 * 用到的知识：libx264 的 CRF 越小画质越好、体积越大；
 * H.265 同画质下 CRF 要比 H.264 高 2~5（压缩效率更高）；
 * 显卡编码器的质量档位不统一，统一改用码率最稳。
 */
function qualityArgs(encoder, quality) {
    // 质量档位夹到 0~2。
    const q = Math.min(2, Math.max(0, Math.round(Number(quality) || 0)));
    // CPU 编码器用 preset + crf。
    if (encoder.indexOf('libx') === 0) {
        // 三档 CRF：H.265 用 [20,26,30]，H.264 用 [18,23,28]。
        const crf = encoder === 'libx265' ? [20, 26, 30][q] : [18, 23, 28][q];
        // medium 预设：速度与体积平衡，长视频导出不会慢得离谱。
        return ['-preset', 'medium', '-crf', String(crf)];
    }
    // 显卡编码器统一用目标码率，兼容性最好。
    return ['-b:v', ['10M', '6M', '3M'][q]];
}

/**
 * 用户主动取消导出时抛出的错误（与"导出失败"区分，界面提示"已取消"）。
 */
class CancelledError extends Error {
    // 固定消息，路由层据此回 200 + cancelled 状态。
    constructor(message) {
        // 交给父类。
        super(message || '已取消');
        // 标记错误类型。
        this.name = 'CancelledError';
        // 业务错误码，方便前端区分。
        this.code = 'CANCELLED';
    }
}

/**
 * 导出失败（含"长视频截断/时长校验失败"这类必须报错而不是报完成的情况）。
 */
class ExportError extends Error {
    // 构造时可选带上编码器候选的失败原因。
    constructor(message) {
        // 交给父类。
        super(message || '导出失败');
        // 标记错误类型。
        this.name = 'ExportError';
        // 业务错误码。
        this.code = 'EXPORT_FAILED';
    }
}

/**
 * 安全终止子进程：先 SIGTERM，等 1 秒还在就 SIGKILL。
 *
 * Windows 上 Node 的 kill('SIGTERM') 实际调用 TerminateProcess，效果等价于强杀，
 * 对 ffmpeg 这种会写文件的进程来说"强杀 + 我们自己删临时文件"最干净。
 */
function killProcess(child) {
    // 空值直接返回。
    if (!child) return;
    // 已经退出就没什么可做。
    if (child.exitCode !== null || child.signalCode) return;
    // 尝试温和终止。
    try {
        // SIGTERM 在 Windows 上也会直接结束进程。
        child.kill('SIGTERM');
    } catch (err) {
        // 杀不动（权限/已退出）就忽略，后面还有 SIGKILL 兜底。
    }
    // 1 秒后仍在运行就强杀。
    setTimeout(function forceKill() {
        // 再判断一次是否已退出。
        if (child.exitCode === null && !child.signalCode) {
            // 强杀。
            try {
                child.kill('SIGKILL');
            } catch (err) {
                // 忽略：进程可能刚好自己退了。
            }
        }
    }, 1000).unref();  // unref 让这个定时器不阻塞进程退出
}

/**
 * 创建一个"只保留尾部 N 字节"的 stderr 收集器。
 *
 * 为什么不在内存里无限收集：长视频导出几小时，ffmpeg 即使只打 error 也可能累积很多；
 * 只留尾部足够定位问题，又不会让服务内存一直涨。
 */
function createTailCollector(limit) {
    // 保存最近一段文本。
    let tail = '';
    // 返回收集回调与读取函数。
    return {
        // 绑定到子进程 stderr 的 'data' 事件。
        push: function push(chunk) {
            // 追加新内容。
            tail += chunk.toString('utf8');
            // 超过上限就截取尾部。
            if (tail.length > limit) tail = tail.slice(tail.length - limit);
        },
        // 读取当前尾部内容（去掉首尾空白，方便拼错误信息）。
        read: function read() {
            // 空内容时给一句可读的默认值。
            return tail.trim() || '无详细信息';
        },
    };
}

/**
 * 把解码器的 rawvideo 字节流切成"一帧一帧"的异步生成器。
 *
 * 用到的知识：Node 的可读流在 async/await 里可以直接 for-await 遍历，
 * 每块数据的长度不固定，所以要自己攒够 frameBytes 再吐出一帧。
 * 用异步生成器还有个好处：消费慢的时候 for-await 会自动暂停读取，
 * 天然形成背压，不会把整段视频读进内存（长视频的关键）。
 *
 * @param {import('stream').Readable} stream 解码器 stdout
 * @param {number} frameBytes 每帧字节数 = 列数×行数×3
 */
async function* frameReader(stream, frameBytes) {
    // 上次没凑满一帧的残余数据。
    let carry = Buffer.alloc(0);
    // 逐块读取。
    for await (const chunk of stream) {
        // 把残余和本次数据拼起来（没有残余时直接用本次数据，避免复制）。
        const buf = carry.length ? Buffer.concat([carry, chunk]) : chunk;
        // 当前读取位置。
        let offset = 0;
        // 只要还剩至少一帧就吐出去。
        while (buf.length - offset >= frameBytes) {
            // 吐出一帧（subarray 是零拷贝视图，后面的写操作不会修改原始数据）。
            yield buf.subarray(offset, offset + frameBytes);
            // 前进一帧。
            offset += frameBytes;
        }
        // 剩余不足一帧的数据留到下次（必须复制，因为 chunk 可能被回收）。
        carry = offset === 0 ? Buffer.from(buf) : Buffer.from(buf.subarray(offset));
    }
    // 流结束时 carry 里不足一帧的残片直接丢弃：不足一帧说明解码被截断，由帧数校验兜底。
}

/**
 * 等待子进程退出，带超时兜底。
 *
 * 为什么要超时：编码器在收尾时可能因为磁盘慢/文件系统卡住而长时间不返回，
 * 没有超时的话整个导出任务会永久挂住，用户以为程序死了。
 */
function waitExit(child, timeoutMs, timeoutMessage) {
    // 返回 Promise。
    return new Promise(function executor(resolve, reject) {
        // 已经退出的话立即返回。
        if (child.exitCode !== null || child.signalCode) {
            // 用已有退出码。
            resolve({code: child.exitCode, signal: child.signalCode});
            // 结束。
            return;
        }
        // 超时定时器。
        const timer = setTimeout(function onTimeout() {
            // 清理监听，避免泄漏。
            child.removeListener('close', onClose);
            // 超时按失败处理，由调用方决定杀进程。
            reject(new ExportError(timeoutMessage || '等待编码器结束超时'));
        }, timeoutMs);
        // 不让定时器阻止进程退出。
        timer.unref();

        // 退出监听。
        function onClose(code, signal) {
            // 清掉定时器。
            clearTimeout(timer);
            // 返回退出码与信号。
            resolve({code, signal});
        }

        // 注册监听（'close' 比 'exit' 更晚，能保证 stdio 已关闭）。
        child.once('close', onClose);
    });
}

/**
 * 导出字符视频（完整实现）。
 *
 * @param {object} cfg 导出参数：
 *   inputPath  源视频绝对路径（已通过白名单校验）
 *   outputDir  输出目录（固定为项目 output/）
 *   outputName 输出文件名（不含扩展名也可；最终同名自动 _1 不覆盖）
 *   columns    列数 10~800
 *   fps        帧率 1~60
 *   encoder    auto|cpu|nvenc|qsv|amf
 *   hevc       true=H.265，false=H.264
 *   quality    0|1|2
 *   fill       true=背景填充
 *   audio      true=保留音频
 *   matroska   true=MKV，false=MP4
 * @param {object} hooks 回调：
 *   onProgress(frames, expected, message) 进度回调（约 0.4 秒一次）
 *   isCancelled() 返回 true 时中断导出
 *   onProcesses(list|null) 把子进程交给上层，便于"取消"时立即杀掉
 * @returns {Promise<{encoder:string, frames:number, outputPath:string, duration:number, width:number, height:number}>}
 */
async function exportVideo(cfg, hooks) {
    // 回调对象兜底，避免调用方少传导致崩溃。
    const opt = hooks || {};
    // 进度回调默认空函数。
    const onProgress = typeof opt.onProgress === 'function' ? opt.onProgress : function noop() {
    };
    // 取消判断默认永不取消。
    const isCancelled = typeof opt.isCancelled === 'function' ? opt.isCancelled : function never() {
        return false;
    };
    // 子进程登记回调默认空函数。
    const onProcesses = typeof opt.onProcesses === 'function' ? opt.onProcesses : function noop() {
    };

    // ---- 1. 参数校验 ----
    // 输入必须是真实存在的文件。
    if (!cfg.inputPath || !fs.existsSync(cfg.inputPath) || !fs.statSync(cfg.inputPath).isFile()) {
        // 抛业务错误，路由层转成 400。
        throw new ExportError('输入视频不存在：' + (cfg.inputPath || '(空)'));
    }
    // 输出目录必须存在（路由层保证是项目 output/）。
    const outDir = cfg.outputDir;
    // 目录不存在直接报错，而不是偷偷创建到别处。
    if (!outDir || !fs.existsSync(outDir) || !fs.statSync(outDir).isDirectory()) {
        // 报错。
        throw new ExportError('输出目录不存在：' + (outDir || '(空)'));
    }
    // 定位 ffmpeg：没有它什么也做不了。
    const ffmpeg = findFfmpeg();
    // 没找到就明确提示（页面会显示"未找到 ffmpeg"）。
    if (!ffmpeg) throw new ExportError('未找到 ffmpeg，无法导出视频');

    // ---- 2. 读取源视频信息，计算输出布局 ----
    // 探测源视频（宽高/时长/是否有音轨）。
    const info = probeMedia(cfg.inputPath);
    // 没有可用视频流就别继续了。
    if (info.width <= 0 || info.height <= 0) throw new ExportError('无法读取视频信息：' + (info.error || '未知错误'));
    // 列数夹到原版滑块范围内。
    const columns = Math.round(util.clampNumber(cfg.columns, config.MIN_COLUMNS, config.MAX_COLUMNS, config.DEFAULT_COLUMNS));
    // 行数按原比例换算（字符格 4×8）。
    const rows = engine.rowCount(info.width, info.height, columns);
    // 输出位图宽度 = 列数 × 4。
    const width = columns * atlas.CELL_W;
    // 输出位图高度 = 行数 × 8。
    const height = rows * atlas.CELL_H;
    // 帧率夹到 1~60。
    const fps = Math.round(util.clampNumber(cfg.fps, config.MIN_FPS, config.MAX_FPS, config.DEFAULT_FPS));
    // 期望帧数 = 源时长 × 帧率；时长未知时为 0（跳过比例校验，只做其它检查）。
    const expected = info.duration > 0 ? Math.round(info.duration * fps) : 0;
    // 每帧原始数据字节数（解码器输出的网格帧）。
    const frameBytes = columns * rows * 3;
    // 是否保留音频：源文件真有音轨且用户勾选了才算。
    const withAudio = Boolean(cfg.audio && info.hasAudio);
    // 封装格式：MKV 还是 MP4。
    const matroska = Boolean(cfg.matroska);
    // 容器扩展名。
    const ext = matroska ? 'mkv' : 'mp4';
    // 是否 H.265。
    const hevc = Boolean(cfg.hevc);

    // ---- 3. 计算输出文件名（同名自动加序号，绝不覆盖） ----
    // 用户给的名字去掉目录部分，防止用 ../ 写到别处。
    let rawName = util.sanitizeFileName(cfg.outputName || 'ascii-video');
    // 去掉用户可能自带的扩展名，统一由服务决定（避免 mp4 内容存成 .mkv）。
    const userExt = path.extname(rawName);
    // 有扩展名就剥掉。
    if (userExt) rawName = rawName.slice(0, rawName.length - userExt.length);
    // 剥完可能为空，给默认名。
    if (!rawName) rawName = 'ascii-video';
    // 目标路径：输出目录 + 名字 + 正确扩展名。
    const targetPath = path.join(outDir, rawName + '.' + ext);
    // 临时文件与目标同目录，保证最后 rename 是同一磁盘上的原子操作。
    const tempPath = path.join(outDir, '.' + rawName + '-ascii-' + Math.random().toString(16).slice(2, 10) + '.' + ext);

    // ---- 4. 组装解码器参数 ----
    // 解码器：把源视频按目标帧率缩放到"列×行"的小网格，输出 rgb24 原始字节流。
    const decoderArgs = [ffmpeg].concat(BASE_FLAGS, [
        // 只打 error，减少管道数据量。
        '-v', 'error',
        // 输入文件（绝对路径，避免工作目录不同导致找不到）。
        '-i', cfg.inputPath,
        // 只要第一条视频流，不要音频（音频由第二个进程单独读源文件）。
        '-map', '0:v:0', '-an',
        // scale 用 lanczos 平滑缩放（与原版 SmoothTransformation 对应），fps 强制恒定帧率。
        '-vf', 'scale=' + columns + ':' + rows + ':flags=lanczos,fps=' + fps,
        // 原始视频帧输出：不带封装、不带压缩，Node 侧直接按字节切帧。
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1',
    ]);

    // 编码器参数构造函数：每个候选编码器都要单独生成一份参数（质量参数不同）。
    // 说明：返回的数组**不含**可执行文件路径，路径由 spawn(ffmpeg, args) 单独给出，
    // 避免把 ffmpeg.exe 自身当成输出文件名（这是最容易踩的坑）。
    function buildEncoderArgs(encoder) {
        // 从 rawvideo 标准输入读渲染好的字符画。
        const args = ['-hide_banner', '-v', 'error', '-y',
            // 输入 0：Node 管道送来的原始 RGB 帧。
            '-f', 'rawvideo', '-pix_fmt', 'rgb24',
            // 明确尺寸与帧率，否则 ffmpeg 不知道一帧有多长。
            '-s', width + 'x' + height, '-r', String(fps), '-i', 'pipe:0'];
        // 需要音频时把源文件作为输入 1。
        if (withAudio) {
            // 第二个输入：源视频（只取音轨）。
            args.push('-i', cfg.inputPath);
            // 视频来自管道，音频来自源文件；`1:a:0?` 的问号表示"没有音轨也不报错"。
            args.push('-map', '0:v:0', '-map', '1:a:0?');
            // 音频统一转 AAC 192k：兼容性最好，网页/播放器都能播。
            args.push('-c:a', 'aac', '-b:a', '192k');
            // ★ 长视频修复核心：apad 给音频无限补静音，让音频永远不会比视频短；
            //   再配合 -shortest，输出就会在"视频帧写完之后"结束，而不是被短音轨截断。
            args.push('-af', 'apad', '-shortest');
        } else {
            // 不保留音频时只映射视频流，避免把封面图等附属流当输入。
            args.push('-map', '0:v:0');
        }
        // 视频编码器 + 质量参数。
        args.push('-c:v', encoder);
        // 追加质量参数（CRF 或码率）。
        args.push.apply(args, qualityArgs(encoder, cfg.quality));
        // yuv420p：几乎所有播放器/浏览器都支持，编码器也普遍要求。
        args.push('-pix_fmt', 'yuv420p');
        // MP4 里的 H.265 打 hvc1 标签，QuickTime/Safari 才认。
        if (hevc && !matroska) args.push('-tag:v', 'hvc1');
        // MP4 把索引放到文件头（faststart），网页边下边播更友好；MKV 不需要。
        if (!matroska) args.push('-movflags', '+faststart');
        // 输出到临时文件（成功校验后才改名成正式文件）。
        args.push('-f', matroska ? 'matroska' : 'mp4', tempPath);
        // 返回参数数组。
        return args;
    }

    // 记录每个候选编码器的失败原因，全失败时一次性告诉用户。
    const failures = [];
    // 按偏好生成候选列表（auto 时依次尝试 NVENC → QSV → AMF → CPU）。
    const candidates = encoderCandidates(cfg.encoder, hevc);

    // ---- 5. 逐个尝试编码器 ----
    for (const encoder of candidates) {
        // 每换一个编码器都先看用户是否取消。
        if (isCancelled()) throw new CancelledError();
        // 上报"正在检测编码器"，让页面知道不是卡住了。
        onProgress(0, Math.max(1, expected), '正在检测编码器 ' + encoder + '（GPU 不可用会自动回退 CPU）');
        // 实测编码器可用性（显卡驱动不对时这里就会失败）。
        if (!probeEncoder(ffmpeg, encoder, width, height)) {
            // 记录失败原因。
            failures.push(encoder + ' 不可用');
            // 试下一个编码器。
            continue;
        }

        // 本次尝试的解码器进程。
        let decoder = null;
        // 本次尝试的编码器进程。
        let encoderProc = null;
        // 解码器 stderr 收集器。
        const decTail = createTailCollector(STDERR_TAIL_LIMIT);
        // 编码器 stderr 收集器。
        const encTail = createTailCollector(STDERR_TAIL_LIMIT);
        // 已写入的帧数（用 Number 表示，最大 2^53，远超任何视频的帧数，等价 64 位）。
        let frames = 0;
        // 上次上报进度的时间戳，用于节流（避免每帧都回调）。
        let lastReport = 0;
        // 编码器 stdin 是否已经报错（管道破裂），用于在等 drain 时及时失败。
        let stdinBroken = false;

        // 用 try/finally 保证无论成功失败都回收子进程。
        try {
            // 上报当前使用的编码器。
            onProgress(0, Math.max(1, expected), '使用 ' + encoder + ' 导出（' + width + '×' + height + '，' + columns + ' 列 × ' + rows + ' 行）');
            // 启动解码器：stdout 走管道给我们，stderr 收集，stdin 忽略。
            decoder = spawn(decoderArgs[0], decoderArgs.slice(1), {
                // 标准输入忽略，防止 ffmpeg 等待按键。
                stdio: ['ignore', 'pipe', 'pipe'],
                // Windows 隐藏黑框。
                windowsHide: true,
            });
            // 解码器 stderr 收集。
            decoder.stderr.on('data', decTail.push);
            // 解码器自身错误（例如文件被占用）记录到 stderr 尾部，避免进程崩溃。
            decoder.on('error', function onDecoderError(err) {
                decTail.push(Buffer.from('解码器启动失败：' + err.message));
            });
            // 启动编码器：stdin 由我们写，stderr 收集，stdout 忽略。
            encoderProc = spawn(ffmpeg, buildEncoderArgs(encoder), {
                // 标准输入管道（Node 写渲染结果）。
                stdio: ['pipe', 'ignore', 'pipe'],
                // Windows 隐藏黑框。
                windowsHide: true,
            });
            // 编码器 stderr 收集。
            encoderProc.stderr.on('data', encTail.push);
            // 给 stdin 挂一个常驻 error 监听：管道破裂时不能让它变成未捕获异常。
            encoderProc.stdin.on('error', function onStdinError(err) {
                // 标记管道已破，等 drain 的逻辑可以据此立即失败。
                stdinBroken = true;
                // 记录错误信息，稍后拼进异常消息。
                encTail.push(Buffer.from('写入管道异常：' + err.message));
            });
            // 编码器自身错误（例如参数不合法）同样记录下来。
            encoderProc.on('error', function onEncoderError(err) {
                encTail.push(Buffer.from('编码器启动失败：' + err.message));
            });
            // 只注册一次的"编码器退出"Promise：避免每帧都新增 close 监听导致监听器泄漏。
            const encoderClosed = new Promise(function executor(resolve) {
                // 'close' 在 stdio 全部关闭后才触发，能保证日志已收完。
                encoderProc.once('close', function onClose(code, signal) {
                    // 返回退出码与信号。
                    resolve({code, signal});
                });
            });
            // 把两个子进程交给上层，取消导出时可以立即杀掉（不用等下一帧）。
            onProcesses([decoder, encoderProc]);

            // 逐帧处理：frameReader 会自动按背压读，不会一次性读完整个视频。
            for await (const grid of frameReader(decoder.stdout, frameBytes)) {
                // 每一帧都检查取消标志（最长延迟约 1/帧率 秒）。
                if (isCancelled()) throw new CancelledError();
                // 编码器已经退出说明它内部报错了（例如显存不足），立刻停止渲染。
                if (encoderProc.exitCode !== null) {
                    // 带上编码器日志尾部，方便定位。
                    throw new ExportError('编码器提前退出（' + encoder + '）：' + encTail.read());
                }
                // 把"列×行"的网格渲染成字符画位图（这一步是纯 CPU 运算）。
                const art = engine.renderGrid(grid, columns, rows, Boolean(cfg.fill));
                // 渲染失败（尺寸不匹配）说明解码参数和预期不一致，直接报错。
                if (!art) throw new ExportError('渲染失败：帧尺寸与列×行不匹配');
                // 写入编码器标准输入；write 返回 false 表示内部缓冲已满。
                if (!encoderProc.stdin.write(art)) {
                    // 等待 'drain'（可写缓冲排空）或编码器退出，二者先到者决定后续。
                    // catch 用来吞掉 'error' 导致的拒绝，真正的错误由 stdinBroken 标记判断。
                    await Promise.race([
                        // 等缓冲排空（pipe 破裂时这个 Promise 会 reject，被下面的 catch 吞掉）。
                        once(encoderProc.stdin, 'drain').catch(function ignore() {
                            return 'broken';
                        }),
                        // 编码器提前退出时不要死等 drain（否则会挂住整个导出）。
                        encoderClosed,
                    ]);
                    // 管道破裂：编码器已经不接受数据了。
                    if (stdinBroken) throw new ExportError('写入编码器失败（' + encoder + '）：' + encTail.read());
                    // 等完之后再看一次退出码，退出了就报错。
                    if (encoderProc.exitCode !== null) {
                        // 抛出带日志的错误。
                        throw new ExportError('编码器提前退出（' + encoder + '）：' + encTail.read());
                    }
                }
                // 帧数加一（每一帧都实际写进了管道，得到的计数是可信的）。
                frames += 1;
                // 每 0.4 秒上报一次进度，避免回调过于频繁拖慢渲染。
                const now = Date.now();
                // 节流判断。
                if (now - lastReport > 400 || expected === 0) {
                    // 记录上报时间。
                    lastReport = now;
                    // 上报进度：已写帧数 / 期望帧数。
                    onProgress(frames, Math.max(1, expected), '正在渲染第 ' + frames + ' / ' + (expected || '?') + ' 帧');
                }
            }

            // ---- 6. 收尾校验（长视频不截断的核心防线） ----
            // 先确认解码器正常退出：非 0 说明解码失败，绝不能报完成。
            const decExit = await waitExit(decoder, 60000, '等待解码器结束超时');
            // 解码失败直接报错（错误信息带解码器日志尾部）。
            if (decExit.code !== 0) throw new ExportError('视频解码失败：' + decTail.read());
            // 一帧都没有说明解码器根本没输出（格式不支持/文件损坏）。
            if (frames <= 0) throw new ExportError('解码器没有输出任何视频帧');
            // ★ 帧数校验：少于期望帧数的 98% 就是被截断，判定"导出中断"，绝不报完成。
            if (expected > 0 && frames < expected * config.FRAME_TOLERANCE) {
                // 这条消息必须显式包含"导出中断"，前端据此提示用户重试。
                throw new ExportError('导出中断：只得到 ' + frames + ' 帧，期望约 ' + expected + ' 帧（视频未导出完整）');
            }

            // 关闭编码器 stdin，告诉它"没有更多帧了"，让它冲洗并写完索引。
            try {
                // end() 会等缓冲写完后关闭管道。
                encoderProc.stdin.end();
            } catch (err) {
                // 管道已关闭时忽略（编码器可能已经退出，下面用退出码判断）。
            }
            // 等待编码器结束（最长 30 分钟，超长视频足够；卡住就判失败）。
            const encExit = await waitExit(encoderProc, 30 * 60 * 1000, '等待编码器结束超时');
            // 非 0 退出码说明编码失败。
            if (encExit.code !== 0) throw new ExportError('视频编码失败（' + encoder + '）：' + encTail.read());
            // 确认临时文件真的生成且不是空文件。
            if (!fs.existsSync(tempPath) || fs.statSync(tempPath).size < 1024) {
                // 文件缺失或过小都视为失败，避免把 0 字节文件当成果。
                throw new ExportError('编码器没有生成有效的输出文件');
            }

            // ---- 7. 二次时长校验（容差 1.5%） ----
            // 用 ffprobe 读产物时长；读不到（0）时跳过这项校验（仍已通过帧数校验）。
            const produced = probeMedia(tempPath);
            // 期望时长 = 实际渲染帧数 / 帧率。
            const wantSec = frames / fps;
            // 产物时长与期望时长偏差超过 1.5%（且至少 0.5 秒）即判失败。
            if (produced.duration > 0 && Math.abs(produced.duration - wantSec) > Math.max(0.5, wantSec * config.DURATION_TOLERANCE)) {
                // 删除残缺文件。
                throw new ExportError('导出结果时长异常：' + produced.duration.toFixed(2) + 's，应为 ' + wantSec.toFixed(2) + 's');
            }
            // 再和源视频时长比对：产物明显短于源视频（差超过 1.5%）同样判失败。
            if (info.duration > 0 && produced.duration > 0 && produced.duration < info.duration * (1 - config.DURATION_TOLERANCE)) {
                // 这就是典型的"视频只导出了前几十分钟"的 bug 场景。
                throw new ExportError('导出中断：产物时长 ' + produced.duration.toFixed(2) + 's 明显短于源视频 ' + info.duration.toFixed(2) + 's');
            }

            // ---- 8. 原子改名（同名自动 _1，绝不覆盖） ----
            const finalPath = util.uniquePath(targetPath);
            // rename 在同一磁盘上通常是原子操作，用户不会看到"半个文件"。
            fs.renameSync(tempPath, finalPath);
            // 上报完成进度（进度条满格）。
            onProgress(frames, Math.max(1, frames), '导出完成，共 ' + frames + ' 帧 → ' + path.basename(finalPath));
            // 返回导出结果给路由层/前端。
            return {
                // 实际使用的编码器（可能是回退后的 CPU 编码器）。
                encoder,
                // 实际写入帧数。
                frames,
                // 最终文件路径。
                outputPath: finalPath,
                // 产物时长（秒）。
                duration: produced.duration > 0 ? produced.duration : wantSec,
                // 输出宽高与列行数，便于页面展示。
                width,
                height,
                columns,
                rows,
                // 是否保留了音频。
                audio: withAudio,
            };
        } catch (err) {
            // 无论何种异常都先清理临时文件，避免半成品留在 output/ 里。
            try {
                if (fs.existsSync(tempPath)) fs.unlinkSync(tempPath);
            } catch (cleanupErr) {
                // 清理失败不应掩盖真正的错误，忽略。
            }
            // 用户取消：不再尝试其它编码器，直接向上抛。
            if (err instanceof CancelledError) throw err;
            // 业务错误里如果是"中断/时长异常"，说明是数据完整性问题，
            // 换编码器也救不回来，直接抛出真实原因（不要被"所有编码器均失败"掩盖）。
            if (err instanceof ExportError && (err.message.indexOf('导出中断') !== -1 || err.message.indexOf('时长异常') !== -1)) {
                // 直接抛。
                throw err;
            }
            // 其它错误（编码器初始化失败、显卡不支持该编码参数等）记录后继续试下一个候选。
            failures.push(encoder + ' 失败：' + err.message);
        } finally {
            // 回收两个子进程（正常结束时它们已经退出，这里只是兜底）。
            killProcess(decoder);
            // 回收编码器。
            killProcess(encoderProc);
            // 注销子进程登记，避免任务结束后"取消"仍去杀已完成的进程。
            onProcesses(null);
        }
    }

    // 所有候选编码器都失败：把每个失败原因拼给用户看。
    throw new ExportError('所有编码器均失败：\n' + failures.join('\n'));
}

// 导出 ffmpeg 工具层能力。
module.exports = {
    // 常量：基础参数（其它模块拼命令时复用）。
    BASE_FLAGS,
    // 定位工具。
    findFfmpeg,
    findFfprobe,
    // 媒体探测。
    probeMedia,
    // 编码器可用性实测。
    probeEncoder,
    // 候选列表与质量参数。
    encoderCandidates,
    qualityArgs,
    // 导出主流程。
    exportVideo,
    // 错误类型。
    CancelledError,
    ExportError,
    // 进程回收（路由/任务层取消时使用）。
    killProcess,
};
