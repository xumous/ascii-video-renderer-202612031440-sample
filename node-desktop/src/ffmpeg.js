'use strict'; // 严格模式：拼 ffmpeg 参数时最容易写错字符串，严格模式能挡住隐式全局变量之类的低级错误

/**
 * 徐某 ffmpeg 工具层（Electron 版）：定位、探测、编码器实测、导出、图片解码。
 *
 * 对应 Python 版 python-tk/src/xu_ffmpeg.py，参数逐条照抄，尤其是长视频修复的三件套：
 *   1. 音频 -af apad + -shortest      → 让“视频帧数”决定输出长度，而不是被更短的音轨截断；
 *   2. 逐帧计数，帧数 < 期望×0.98     → 判“导出中断”，删除临时文件，绝不报完成；
 *   3. 导出后 ffprobe 复查时长        → 容差 1.5%，残缺文件同样删除；
 *   另外：临时文件 + 原子改名，同名自动 _1/_2，绝不覆盖已有文件。
 *
 * 依赖约束：只用 Node 内置模块（fs/path/child_process/crypto），不引任何第三方包，
 * 这样打包成 portable 单文件时不需要额外的 node_modules 运行时依赖。
 */

// 文件系统模块：判断文件是否存在、删除临时文件、原子改名
const fs = require('fs'); // 同步 API 足够：导出本身是秒级以上的长任务，不差这几毫秒
// 路径模块：跨平台的 join/dirname/basename/extname
const path = require('path'); // Windows 下自动用反斜杠
// 子进程模块：spawn 用于长管道，spawnSync 用于短命令（探测/编码器实测）
const {spawn, spawnSync} = require('child_process'); // 两个都要用
// 随机 ID：临时文件名加随机后缀，避免并发导出互相踩踏
const crypto = require('crypto'); // 只用 randomBytes，无需第三方 uuid 包
// 渲染引擎：导出时对每帧网格做字符画渲染，与界面预览共用同一套算法
const ascii = require('./ascii'); // 同一份代码保证“预览=导出”

// 当前平台是否 Windows：决定可执行文件后缀与控制台隐藏方式
const IS_WIN = process.platform === 'win32'; // 后面多处判断
// 子进程通用参数：不打印横幅、禁止从标准输入读交互命令（否则 ffmpeg 可能卡在“按 q 退出”）
const BASE_FLAGS = ['-hide_banner', '-nostdin']; // 与 Python 版保持一致

// 用户手动指定的 ffmpeg 路径（对应原版“记忆路径”），由 main.js 从设置文件读出后注入
let preferredFfmpegPath = ''; // 空串表示没有用户指定

/**
 * 记下用户手动定位的 ffmpeg 路径。
 * 原版要求“校验通过后记住路径”，校验逻辑在 main.js 里做，这里只保存。
 */
function setPreferredFfmpeg(p) { // p 可以是 ffmpeg.exe 或所在目录
    // 统一转成字符串，null/undefined 当空
    preferredFfmpegPath = p ? String(p) : ''; // 供候选目录列表使用
} // 函数结束

/**
 * 按平台补全可执行文件后缀：Windows 需要 .exe，Linux/macOS 不需要。
 */
function exeName(name) { // name 例如 'ffmpeg'
    // Windows 加后缀，其它平台原样
    return IS_WIN ? name + '.exe' : name; // 返回真实文件名
} // 函数结束

/**
 * 程序所在目录（打包后是 exe 所在目录；开发态是 node-desktop/）。
 * portable 单文件运行时 electron-builder 会把自己解压到临时目录，exe 与 resources 同级，
 * 所以这里用 process.execPath 的目录是可靠的。
 */
function appRoot() { // 返回绝对路径
    // 打包后 process.execPath 是 ...\徐某ASCII视频渲染器.exe；开发态是 node_modules\electron\dist\electron.exe
    return path.dirname(process.execPath); // 取目录
} // 函数结束

/**
 * 按优先级列出可能存放 ffmpeg 的目录。
 * 顺序原则：环境变量 → 用户记忆路径 → 程序自带 → resources 内置 → 开发态仓库 → 系统安装 → PATH。
 */
function candidateDirs() { // 返回目录数组
    // 基础候选列表（越靠前优先级越高）
    const dirs = []; // 逐个探测
    // 1) 环境变量 XU_FFMPEG：可能是目录，也可能是 ffmpeg.exe 本身
    const env = process.env.XU_FFMPEG; // 便于批处理临时指定
    // 只有设置了才处理
    if (env) { // 非空
        // 是文件就取目录，是目录就原样
        dirs.push(fs.existsSync(env) && fs.statSync(env).isFile() ? path.dirname(env) : env); // 提升到最前
    } // 环境变量处理结束
    // 2) 用户记忆路径（“定位 ffmpeg”对话框保存下来的）
    if (preferredFfmpegPath) { // 有记忆值
        // 同样区分文件/目录
        dirs.push(fs.existsSync(preferredFfmpegPath) && fs.statSync(preferredFfmpegPath).isFile()
            ? path.dirname(preferredFfmpegPath) // 指向 exe → 取目录
            : preferredFfmpegPath); // 指向目录 → 原样
    } // 记忆路径处理结束
    // 3) 程序目录下的 ffmpeg/（开发态 node-desktop/ffmpeg，构建脚本硬链接到这里）
    dirs.push(path.join(__dirname, '..', 'ffmpeg')); // 源码/打包后的 app 目录
    // 4) exe 同级 ffmpeg/（portable 自解压、SFX 解压到 <exe>_runtime 后的布局）
    dirs.push(path.join(appRoot(), 'ffmpeg')); // 例如 ...\_runtime\ffmpeg
    // 5) electron-builder 的 extraResources 会把 ffmpeg 放进 resources/ffmpeg
    if (process.resourcesPath) dirs.push(path.join(process.resourcesPath, 'ffmpeg')); // 打包版优先命中这里
    // 6) 多一层 bin 的发行版布局
    dirs.push(path.join(__dirname, '..', 'ffmpeg', 'bin')); // 兼容
    // 7) 开发态：仓库 shared/ffmpeg/bin（本仓库共享的正版 ffmpeg）
    dirs.push(path.join(__dirname, '..', '..', 'shared', 'ffmpeg', 'bin')); // 只在仓库里存在
    // 8) 程序根目录 / bin 子目录
    dirs.push(path.join(__dirname, '..'), path.join(appRoot(), 'bin')); // 少见的放置方式
    // 9) Linux 常见位置（本项目主要面向 Windows，保留是为了跨平台编译时能跑）
    dirs.push('/usr/bin', '/usr/local/bin'); // CentOS/Kali 通用
    // 10) Windows 常见安装位置；不存在时后面的 existsSync 会自动跳过
    dirs.push('C:\\ffmpeg\\bin', 'C:\\Program Files\\ffmpeg\\bin', '/opt/ffmpeg/bin'); // 兜底
    // 返回候选目录
    return dirs; // 调用方逐个探测
} // 函数结束

/**
 * 在候选目录与系统 PATH 中查找工具，返回绝对路径；找不到返回空串。
 */
function findTool(name) { // name 例如 'ffprobe'
    // 补全平台后缀
    const file = exeName(name); // ffprobe.exe / ffprobe
    // 遍历候选目录
    for (const dir of candidateDirs()) { // 逐个试
        // 拼出完整路径
        const p = path.join(dir, file); // 例如 ...\node-desktop\ffmpeg\ffprobe.exe
        // statSync 可能抛异常（权限/路径非法），单个目录出错不影响继续找
        try { // 用 try 包裹
            // 存在且是普通文件才算命中（避免同名目录）
            if (fs.existsSync(p) && fs.statSync(p).isFile()) return path.resolve(p); // 命中即返回绝对路径
        } catch (e) { // 忽略该候选
            // 继续下一个
        } // try 结束
    } // 候选目录遍历结束
    // 再扫系统 PATH（手写扫描，避免依赖 which/where 命令）
    const pathEnv = process.env.PATH || ''; // PATH 可能为空
    // Windows 用分号分隔，Linux 用冒号
    const sep = IS_WIN ? ';' : ':'; // 分隔符
    // 逐个 PATH 目录查找
    for (const dir of pathEnv.split(sep)) { // 可能包含空项
        // 空项跳过（例如结尾多余的分号）
        if (!dir) continue; // 下一个
        // 拼路径
        const p = path.join(dir, file); // 候选可执行文件
        // 同样要保护异常
        try { // try 包裹
            // 存在即命中
            if (fs.existsSync(p) && fs.statSync(p).isFile()) return path.resolve(p); // 命中
        } catch (e) { // 忽略
            // 下一个
        } // try 结束
    } // PATH 遍历结束
    // 都没找到
    return ''; // 调用方据此提示“未找到 ffmpeg”
} // 函数结束

/**
 * 定位 ffmpeg；空串表示没找到，界面会引导用户手动指定。
 */
function findFfmpeg() { // 公开函数
    // 直接复用 findTool
    return findTool('ffmpeg'); // 调用频率低，不做缓存以免用户换了路径后不生效
} // 函数结束

/**
 * 定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配（不同版本混用可能解析字段不一致）。
 */
function findFfprobe(ffmpegPath) { // 参数可省略
    // 有 ffmpeg 路径就先看同目录
    if (ffmpegPath) { // 非空
        // 同目录下的 ffprobe
        const p = path.join(path.dirname(ffmpegPath), exeName('ffprobe')); // 拼路径
        // 存在就返回
        if (fs.existsSync(p)) return path.resolve(p); // 命中
    } // 判断结束
    // 退回通用查找
    return findTool('ffprobe'); // 可能返回空串
} // 函数结束

/**
 * 定位 ffplay：桌面版用它播放原视频声音（对应原版 QMediaPlayer 的音轨输出）。
 */
function findFfplay(ffmpegPath) { // 参数可省略
    // 同目录优先
    if (ffmpegPath) { // 非空
        // 同目录 ffplay
        const p = path.join(path.dirname(ffmpegPath), exeName('ffplay')); // 拼路径
        // 存在即返回
        if (fs.existsSync(p)) return path.resolve(p); // 命中
    } // 判断结束
    // 退回通用查找
    return findTool('ffplay'); // 可能为空
} // 函数结束

/**
 * 同步执行一条命令，返回 { code, stdout, stderr }。
 * 为什么同步：探测/编码器实测都是秒级命令，同步写法最简单，也不会和长导出抢事件循环。
 */
function run(args, timeoutMs = 30000) { // args 是完整参数数组（含可执行文件）
    // spawnSync 带超时，超时会杀掉子进程
    const r = spawnSync(args[0], args.slice(1), { // 拆出可执行文件与参数
        windowsHide: true, // Windows 下不弹黑框
        timeout: timeoutMs, // 超时保护，避免界面卡死
        maxBuffer: 16 * 1024 * 1024, // ffprobe JSON / ffmpeg -i 文本最大 16MB
        encoding: 'buffer', // 用 Buffer 接收，避免编码转换报错
        stdio: ['ignore', 'pipe', 'pipe'], // 不读 stdin（防止 ffmpeg 等按键）
    }); // spawnSync 返回结果对象
    // 超时/启动失败时 r.status 为 null，统一按 -1 处理
    const code = (r.status === null || r.status === undefined) ? -1 : r.status; // 退出码
    // 返回统一结构（stdout/stderr 保证是 Buffer）
    return {code, stdout: r.stdout || Buffer.alloc(0), stderr: r.stderr || Buffer.alloc(0)}; // 调用方按需解析
} // 函数结束

/**
 * 媒体信息结构（对应 Python 的 MediaInfo 数据类）。
 */
class MediaInfo { // 用一个类描述，便于直接序列化给渲染进程
    constructor() { // 默认值即“未知”
        this.width = 0; // 视频宽（已考虑旋转）
        this.height = 0; // 视频高
        this.duration = 0; // 容器时长（秒）
        this.videoDuration = 0; // 视频流时长（秒）
        this.hasAudio = false; // 是否有音轨
        this.error = ''; // 错误说明（空串表示成功）
    } // 构造函数结束
} // 类结束

/**
 * 没有 ffprobe 时的兜底方案：从 `ffmpeg -i` 的文本里解析分辨率、时长、音频。
 * 关键点：ffmpeg 只读输入时会以非 0 退出，所以不能看退出码，只能看能否解析出信息。
 */
function parseFfmpegInfo(text) { // text 是 stderr+stdout 的合并文本
    // 新建信息对象
    const info = new MediaInfo(); // 默认未知
    // 匹配 Duration: 00:01:23.45
    const m = /Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)/.exec(text); // 正则捕获时分秒
    // 命中就换算成秒
    if (m) { // 有 Duration 行
        // 时*3600 + 分*60 + 秒（把逗号小数点统一成点）
        info.duration = parseInt(m[1], 10) * 3600 + parseInt(m[2], 10) * 60 + parseFloat(m[3].replace(',', '.')); // 秒
    } // 判断结束
    // 是否已经找到第一条视频流
    let videoFound = false; // 只看第一条 Video 流（跳过封面图）
    // 逐行扫描
    for (const rawLine of text.split(/\r?\n/)) { // 兼容 CRLF
        // 去空白，避免行首缩进干扰判断
        const line = rawLine.trim(); // 去掉首尾空格
        // 有 Audio: 说明存在音轨
        if (line.includes('Audio:')) info.hasAudio = true; // 标记
        // 找第一条非封面图的视频流
        if (!videoFound && line.includes('Video:') && !line.includes('attached pic')) { // 排除 attached pic
            // 标记已找到，后面不再覆盖
            videoFound = true; // 只取第一条
            // 匹配形如 1920x1080（后面可能是逗号/方括号/行尾）
            const sm = /(\d{2,5})x(\d{2,5})(?=[\s,[(]|$)/.exec(line); // 宽高
            // 命中就写入
            if (sm) { // 解析成功
                info.width = parseInt(sm[1], 10); // 宽
                info.height = parseInt(sm[2], 10); // 高
            } // 判断结束
        } // 视频流判断结束
    } // 行循环结束
    // 手机竖拍视频带 rotation 元数据，需要交换宽高，否则字符画被压扁
    const rot = /rotation\s+of\s+(-?\d+)/.exec(text); // 匹配 rotation of -90
    // 命中就处理
    if (rot) { // 有旋转信息
        // 归一化到 0~359（负数也能归一）
        const deg = ((parseInt(rot[1], 10) % 360) + 360) % 360; // 例如 -90 → 270
        // 只有 90/270 才交换宽高
        if (deg === 90 || deg === 270) { // 竖拍
            // 交换宽高（用临时变量）
            const t = info.width; // 暂存宽
            info.width = info.height; // 高变宽
            info.height = t; // 宽变高
        } // 判断结束
    } // 旋转处理结束
    // 没有视频流或宽高非法都算失败
    if (!videoFound || info.width <= 0 || info.height <= 0) { // 判定失败
        // 给出可直接展示给用户的中文原因
        info.error = '文件中没有可用的视频流'; // 文案与其它版本一致
    } // 判断结束
    // 视频流时长未知时用容器时长兜底
    if (!info.videoDuration) info.videoDuration = info.duration; // 兜底
    // 返回结果
    return info; // 可能就是带 error 的对象
} // 函数结束

/**
 * 读取媒体信息：优先 ffprobe（JSON 稳定），失败再用 ffmpeg -i 文本兜底。
 * 图片文件（png/jpg/bmp…）同样能探测出宽高，代码因此不需要区分“视频/图片”。
 */
function probeMedia(filePath, timeoutMs = 30000) { // 公开函数
    // 先找工具
    const ffmpeg = findFfmpeg(); // ffmpeg 绝对路径
    // ffprobe 与 ffmpeg 同目录
    const ffprobe = findFfprobe(ffmpeg); // ffprobe 绝对路径
    // 优先用 ffprobe：字段齐全、解析稳定
    if (ffprobe) { // 有 ffprobe
        // 只取需要的字段，减少输出体积；stream_side_data=rotation 兼容新版旋转信息
        const r = run([ffprobe, '-v', 'error', '-show_entries',
            'stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration',
            '-of', 'json', filePath], timeoutMs); // 注意 -v error 让失败信息更短
        // 成功且有输出才尝试解析
        if (r.code === 0 && r.stdout.length > 0) { // 正常退出
            try { // JSON 解析可能失败
                const data = JSON.parse(r.stdout.toString('utf8')); // 解析成对象
                // 新建信息对象
                const info = new MediaInfo(); // 默认值
                // format.duration 通常最准，优先使用
                info.duration = parseFloat((data.format && data.format.duration) || 0) || 0; // 秒
                // 旋转角度累计变量
                let rotation = 0; // 0 表示不旋转
                // 是否找到视频流
                let found = false; // 只取第一条
                // 遍历所有流
                for (const s of (data.streams || [])) { // 视频/音频/字幕
                    // 音频流只打标记
                    if (s.codec_type === 'audio') { // 有音轨
                        info.hasAudio = true; // 标记
                    } else if (s.codec_type === 'video' && !found) { // 第一条视频流
                        // 标记已找到
                        found = true; // 后续视频流（如封面）忽略
                        // 宽高转整数，非法值按 0
                        info.width = parseInt(s.width, 10) || 0; // 宽
                        // 高
                        info.height = parseInt(s.height, 10) || 0; // 高
                        // 视频流时长（用于严格校验）
                        info.videoDuration = parseFloat(s.duration || 0) || 0; // 秒
                        // 容器时长缺失时用流时长兜底
                        if (!info.duration) info.duration = info.videoDuration; // 兜底
                        // 老式 tags.rotate
                        if (s.tags && s.tags.rotate) rotation = parseInt(parseFloat(s.tags.rotate), 10) || 0; // 可能带小数点
                        // 新式 side_data_list 里的 rotation
                        for (const sd of (s.side_data_list || [])) { // 逐个 side data
                            // 有 rotation 字段就覆盖（新字段更可信）
                            if (sd && typeof sd.rotation !== 'undefined') rotation = Math.round(parseFloat(sd.rotation)) || 0; // 取整
                        } // side data 循环结束
                    } // 视频流分支结束
                } // 流循环结束
                // 90/270 度要交换宽高，保证字符画比例正确
                const deg = ((rotation % 360) + 360) % 360; // 归一化
                // 竖拍判定
                if (deg === 90 || deg === 270) { // 需要交换
                    // 交换宽高
                    const t = info.width; // 暂存
                    info.width = info.height; // 高变宽
                    info.height = t; // 宽变高
                } // 判断结束
                // 视频流时长缺失时用容器时长
                if (!info.videoDuration) info.videoDuration = info.duration; // 兜底
                // 找到视频流且宽高有效才返回成功
                if (found && info.width > 0) return info; // 成功
                // 否则给出错误说明（ffprobe 已明确没有视频流，不必再走 ffmpeg 兜底）
                info.error = '文件中没有可用的视频流'; // 文案
                // 返回失败信息
                return info; // 调用方用 error 字段提示
            } catch (e) { // JSON 异常
                // 继续往下走 ffmpeg -i 兜底，不在这里抛错
            } // try 结束
        } // 判断结束
    } // ffprobe 分支结束
    // 兜底：解析 `ffmpeg -i` 文本
    if (ffmpeg) { // 有 ffmpeg
        // 只读输入时 ffmpeg 会以非 0 退出，属正常现象
        const r = run([ffmpeg, ...BASE_FLAGS, '-v', 'info', '-i', filePath], timeoutMs); // 读信息
        // stderr 才是信息输出，stdout 一般是空的，两段都拼上更保险
        const info = parseFfmpegInfo(r.stderr.toString('utf8') + r.stdout.toString('utf8')); // 解析
        // 解析出宽高即成功
        if (info.width > 0) return info; // 成功
        // 没解析出来给出兜底原因
        if (!info.error) info.error = '无法解析视频信息'; // 文案
        // 返回失败信息
        return info; // 调用方提示
    } // ffmpeg 分支结束
    // 连 ffmpeg 都没有
    const none = new MediaInfo(); // 空对象
    // 错误原因
    none.error = '未找到可用的 ffmpeg / ffprobe'; // 文案
    // 返回
    return none; // 调用方提示用户安装/指定 ffmpeg
} // 函数结束

/**
 * 用 1 帧黑画面实测编码器是否真的可用（比查 `-encoders` 列表可靠）。
 * 为什么必须实测：显卡驱动不匹配时编码器虽然出现在列表里，初始化仍会失败，
 * 原版就是靠这一步才敢自动回退 CPU 编码器。
 */
function probeEncoder(ffmpeg, encoder, width, height) { // 返回布尔
    // 生成 0.1 秒的纯黑画面，强制编码 1 帧后丢弃（-f null -）
    const r = run([ffmpeg, ...BASE_FLAGS,
        '-v', 'error', '-f', 'lavfi', '-i', `color=c=black:s=${Math.max(2, width)}x${Math.max(2, height)}:r=1:d=0.1`,
        '-frames:v', '1', '-c:v', encoder, '-pix_fmt', 'yuv420p', '-f', 'null', '-'], 15000); // 15 秒超时
    // 退出码 0 表示编码器初始化成功并且编码成功
    return r.code === 0; // 布尔结果
} // 函数结束

/**
 * 按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表。
 * 例：auto + h264 → [h264_nvenc, h264_qsv, h264_amf, libx264]
 */
function encoderCandidates(pref, hevc) { // pref: auto|cpu|nvenc|qsv|amf
    // HEVC 的硬件编码器前缀是 hevc_，H.264 是 h264_
    const prefix = hevc ? 'hevc_' : 'h264_'; // 前缀
    // CPU 编码器分别是 libx265 / libx264
    const cpu = hevc ? 'libx265' : 'libx264'; // 兜底编码器
    // 归一化用户偏好，空值当 auto
    const p = String(pref || 'auto').trim().toLowerCase(); // 小写
    // 候选数组（按顺序尝试）
    const out = []; // 结果
    // 只要不是强制 CPU，就尝试硬件编码
    if (p !== 'cpu') { // 允许硬件
        // auto 表示全都试
        const auto = p === 'auto'; // 布尔
        // NVENC（NVIDIA）
        if (auto || p === 'nvenc') out.push(prefix + 'nvenc'); // 追加
        // QSV（Intel）
        if (auto || p === 'qsv') out.push(prefix + 'qsv'); // 追加
        // AMF（AMD）
        if (auto || p === 'amf') out.push(prefix + 'amf'); // 追加
    } // 判断结束
    // 最后一定追加 CPU 编码器，保证总能导出
    out.push(cpu); // 兜底
    // 去重但保持顺序（用 Set 记录已出现项）
    const seen = new Set(); // 去重集合
    // 过滤并返回
    return out.filter((e) => { // 保留首次出现
        // 已出现过就丢弃
        if (seen.has(e)) return false; // 重复项
        // 记录并保留
        seen.add(e); // 标记
        // 保留
        return true; // 结果
    }); // 返回数组
} // 函数结束

/**
 * 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。
 */
function qualityArgs(encoder, quality) { // 返回参数数组
    // 质量钳到 0~2，防止界面传进越界值
    const q = Math.max(0, Math.min(2, parseInt(quality, 10) || 0)); // 0=高 1=中 2=低
    // CPU 编码器用 CRF（恒定质量）
    if (encoder.startsWith('libx')) { // libx264 / libx265
        // H.265 同画质下 CRF 比 H.264 高 2~5，这里分别取值
        const crf = (encoder === 'libx265' ? [20, 26, 30] : [18, 23, 28])[q]; // 越小越清晰
        // preset medium 在速度/压缩率之间比较均衡
        return ['-preset', 'medium', '-crf', String(crf)]; // 返回参数
    } // 判断结束
    // NVENC/QSV/AMF 统一用码率，兼容性最好（不同驱动对 CRF 支持差异大）
    return ['-b:v', ['10M', '6M', '3M'][q]]; // 10M/6M/3M
} // 函数结束

/**
 * 目标文件已存在时自动追加 _1/_2…，绝不覆盖已有文件（修复原版“同名覆盖”问题）。
 * @param {string} p 期望的输出路径
 * @returns {string} 实际可用的路径
 */
function uniquePath(p) { // 返回不冲突的路径
    // 不存在直接可用
    if (!fs.existsSync(p)) return p; // 最常见情况
    // 拆成主名 + 扩展名（'a.mp4' → 'a' + '.mp4'）
    const ext = path.extname(p); // 含点
    // 去掉扩展名的主体
    const base = p.slice(0, p.length - ext.length); // 例如 D:\out\demo
    // 从 1 开始试到 9999
    for (let i = 1; i < 10000; i++) { // 序号
        // 候选名：主体_序号.扩展名
        const cand = `${base}_${i}${ext}`; // 例如 demo_1.mp4
        // 找到空位就返回
        if (!fs.existsSync(cand)) return cand; // 绝不覆盖
    } // 循环结束
    // 极端情况下用时间戳兜底，保证不覆盖
    return `${base}_${Date.now()}${ext}`; // 例如 demo_1755000000000.mp4
} // 函数结束

/**
 * 生成同目录下的临时文件名，形如 `.demo-ascii-1a2b3c4d.mp4`。
 * 为什么必须和目标同目录：最后一步 fs.renameSync 只有同盘才是原子的（跨盘会退化成复制）。
 */
function tempPathFor(outAbs, ext) { // 参数：目标绝对路径、扩展名
    // 目标所在目录（保证同盘）
    const dir = path.dirname(outAbs); // 例如 D:\out
    // 目标主名（不含扩展名）
    const stem = path.basename(outAbs, path.extname(outAbs)); // 例如 demo
    // 随机码：4 字节十六进制，足够避免并发冲突
    const salt = crypto.randomBytes(4).toString('hex'); // 例如 1a2b3c4d
    // 以点开头，资源管理器默认隐藏，用户不会误点
    return path.join(dir, `.${stem}-ascii-${salt}.${ext}`); // 完整临时路径
} // 函数结束

/**
 * 收集子进程 stderr 的末尾内容，用于错误提示（长视频导出时不能无限增长，因此只留最后 8KB）。
 */
function makeStderrCollector(proc) { // 返回 { text(), dispose() }
    // 环形缓冲：用数组模拟，超过上限就丢掉前面的
    let buf = ''; // 已收集文本
    // 上限 8192 字符
    const LIMIT = 8 * 1024; // 够显示关键报错
    // 数据回调
    const onData = (chunk) => { // stderr 是 Buffer
        // 追加解码（ffmpeg 输出可能是 UTF-8 也可能本地编码，ignore 避免抛错）
        buf += chunk.toString('utf8'); // 简单追加
        // 超限时截断前面部分
        if (buf.length > LIMIT) buf = buf.slice(buf.length - LIMIT); // 只留尾部
    }; // 回调结束
    // 绑定事件
    if (proc.stderr) proc.stderr.on('data', onData); // 可能没有 stderr（stdio 配置不同）
    // 返回读取接口
    return { // 对象
        text: () => buf.trim() || '无详细信息', // 没内容时给一句占位
        dispose: () => { // 解绑，避免进程对象被引用后泄漏
            if (proc.stderr) proc.stderr.removeListener('data', onData); // 移除监听
        }, // 结束
    }; // 返回
} // 函数结束

/**
 * 安全终止子进程：Windows 下 kill() 等价 TerminateProcess，无需再等 SIGTERM。
 */
function killProc(proc) { // 参数可为 null
    // 空对象直接返回
    if (!proc) return; // 防御
    // try 包裹：进程可能已经退出，kill 会抛 ESRCH
    try { // try
        // 还活着才动手
        if (!proc.killed) proc.kill(); // 终止
    } catch (e) { // 忽略
        // 进程已消失，无需处理
    } // try 结束
} // 函数结束

/**
 * 导出中止：用户点“取消”。
 */
class Cancelled extends Error { // 继承 Error 便于 instanceof 判断
    constructor() { // 无参
        super('已取消'); // 固定文案
        this.name = 'Cancelled'; // 便于日志
    } // 结束
} // 类结束

/**
 * 导出失败（含长视频截断校验失败）。
 */
class ExportError extends Error { // 继承 Error
    constructor(msg) { // 中文原因
        super(msg); // 交给父类
        this.name = 'ExportError'; // 便于日志
    } // 结束
} // 类结束

/**
 * 向编码器 stdin 写一帧，带背压：写不进去就等 drain，避免内存爆掉。
 */
function writeFrame(stream, buf, errRef) { // errRef 是可变的 {err} 对象
    // 已经出过错直接拒绝
    if (errRef.err) return Promise.reject(errRef.err); // 快速失败
    // 返回 Promise，让 await 形成背压
    return new Promise((resolve, reject) => { // 手动封装
        // 写成功（缓冲未满）就立即完成，不必挂监听（避免长视频累积监听器）
        if (stream.write(buf)) return resolve(); // 最常见情况
        // 清理函数：两个监听器都要摘掉，否则导出几万帧会累积成内存/监听器泄漏
        const cleanup = () => { // 定义清理
            stream.removeListener('drain', onDrain); // 移除 drain
            stream.removeListener('error', onErr); // 移除 error
        }; // 清理结束
        // 缓冲满了：等编码器消费（drain）再继续
        function onDrain() {
            cleanup();
            resolve();
        } // 继续
        // 等待期间管道断了（BrokenPipe）要立刻失败，否则会永远挂着
        function onErr(e) {
            cleanup();
            reject(e);
        } // 失败
        // 挂一次性监听
        stream.once('drain', onDrain); // 可写
        // 挂一次性监听
        stream.once('error', onErr); // 出错
    }); // Promise 结束
} // 函数结束

/**
 * 导出字符视频（核心功能）。
 *
 * 流程：解码进程（ffmpeg rawvideo rgb24）→ 本程序渲染 → 编码进程（ffmpeg H.264/HEVC）。
 * 全程流式，逐帧处理，长视频不会把整段画面读进内存。
 *
 * 与原版相比的强制修复（SPEC 第 3 节）：
 *   1. 音频加 `-af apad` + `-shortest`：用视频长度收尾，不再被较短音轨截断；
 *   2. 逐帧计数，结束帧数不足期望的 98% 判“导出中断”，绝不报完成；
 *   3. 写临时文件 + 原子改名，目标同名自动加序号，不覆盖旧文件；
 *   4. 完成后二次 ffprobe 探测时长，容差 1.5%，防止封装层异常导致文件残缺。
 *
 * @param {object} cfg 导出配置
 * @param {function} onProgress (frames, expected, message) 进度回调
 * @param {object} token {cancelled:boolean} 取消令牌
 * @returns {Promise<{encoder:string, frames:number, path:string}>}
 */
async function exportVideo(cfg, onProgress, token) { // 主函数
    // 进度回调兜底，避免调用方传 undefined
    const report = onProgress || (() => {
    }); // 空函数
    // 取消令牌兜底
    const cancel = token || {cancelled: false}; // 默认永不取消
    // 输入视频必须存在
    if (!cfg.inputPath || !fs.existsSync(cfg.inputPath)) throw new ExportError(`输入视频不存在：${cfg.inputPath}`); // 参数校验
    // 输出路径不能为空
    if (!cfg.outputPath || !cfg.outputPath.trim()) throw new ExportError('输出文件路径为空'); // 参数校验
    // 输出不能覆盖输入本身（同一个文件读写会互相破坏）
    if (path.resolve(cfg.inputPath).toLowerCase() === path.resolve(cfg.outputPath).toLowerCase()) {
        throw new ExportError('输出文件不能与原视频相同'); // 直接拒绝
    } // 判断结束
    // 找 ffmpeg
    const ffmpeg = findFfmpeg(); // 绝对路径
    // 没有 ffmpeg 无法导出
    if (!ffmpeg) throw new ExportError('未找到 ffmpeg，无法导出视频'); // 提示用户定位
    // 读源视频信息（宽高/时长/是否有音轨）
    const info = probeMedia(cfg.inputPath); // MediaInfo
    // 没有有效视频流就失败
    if (info.width <= 0 || info.height <= 0) throw new ExportError(`无法读取视频信息：${info.error || '未知原因'}`); // 提示
    // 列数钳到 10~800
    const columns = Math.max(ascii.MIN_COLUMNS, Math.min(ascii.MAX_COLUMNS, parseInt(cfg.columns, 10) || 300)); // 列数
    // 按源比例算字符行数（保证输出画面比例与原视频一致）
    const rows = ascii.rowCount(info.width, info.height, columns); // 行数
    // 输出位图尺寸：宽 = 列×4，高 = 行×8
    const outW = columns * ascii.CELL_W; // 例如 1200
    // 高
    const outH = rows * ascii.CELL_H; // 例如 672
    // 帧率钳到 1~60
    const fps = Math.max(1, Math.min(60, parseInt(cfg.fps, 10) || 24)); // 帧率
    // 期望帧数 = 时长 × 帧率（时长未知时为 0，跳过比例校验）
    const expected = info.duration > 0 ? Math.round(info.duration * fps) : 0; // 期望帧数
    // 一帧网格的字节数：列×行×3
    const frameBytes = columns * rows * 3; // 例如 300*84*3 = 75600
    // 是否保留音频：源文件真的有音轨、且用户勾选
    const withAudio = !!(cfg.includeAudio && info.hasAudio); // 布尔
    // 封装格式：mkv 还是 mp4
    const matroska = !!cfg.matroska; // 布尔
    // 临时文件扩展名
    const ext = matroska ? 'mkv' : 'mp4'; // 与封装一致
    // 目标绝对路径
    const outAbs = path.resolve(cfg.outputPath); // 转绝对
    // 输出目录
    const outDir = path.dirname(outAbs); // 必须已存在
    // 目录不存在就报错（不自动创建，避免用户路径写错还不知道）
    if (!fs.existsSync(outDir)) throw new ExportError(`输出目录不存在：${outDir}`); // 提示
    // 临时文件（同目录，保证最后 rename 是原子操作）
    const tmp = tempPathFor(outAbs, ext); // 例如 .demo-ascii-1a2b3c4d.mp4
    // 是否是 HEVC（H.265）
    const hevc = !!cfg.hevc; // 布尔
    // 质量 0/1/2
    const quality = parseInt(cfg.quality, 10) || 0; // 默认高质量
    // 解码参数：把输入视频按 fps 缩放到“列×行”的小网格，输出原始 RGB 字节流
    const decArgs = [ffmpeg, ...BASE_FLAGS, '-v', 'error',
        '-i', path.resolve(cfg.inputPath), // 输入
        '-map', '0:v:0', '-an', // 只要第一条视频流，不要音频（音频是编码器那边另外接一份）
        '-vf', `scale=${columns}:${rows}:flags=lanczos,fps=${fps}`, // 缩放到网格 + 固定帧率
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1']; // 原始 RGB 输出到 stdout
    // 失败原因收集（逐个编码器尝试，最后一起报给用户）
    const failures = []; // 数组
    // 按候选顺序尝试编码器（GPU 失败自动回退 CPU）
    for (const encoder of encoderCandidates(cfg.encoderPreference, hevc)) { // 候选循环
        // 用户可能在等编码器检测时就点了取消
        if (cancel.cancelled) throw new Cancelled(); // 立刻退出
        // 上报“正在检测编码器”，让用户知道界面没卡
        report(0, Math.max(1, expected), `正在检测编码器 ${encoder}（GPU 不可用时自动回退 CPU）`); // 进度
        // 实测编码器是否真的可用（驱动不匹配时列表里有但初始化会失败）
        if (!probeEncoder(ffmpeg, encoder, outW, outH)) { // 不可用
            // 记录并换下一个
            failures.push(`${encoder} 不可用`); // 提示
            // 继续下一个候选
            continue; // 下一轮
        } // 判断结束
        // 组装编码参数（每个编码器都要重新生成质量参数）
        const encArgs = [ffmpeg, '-hide_banner', '-v', 'error', '-y', // -y 覆盖的是临时文件，不是用户文件
            '-f', 'rawvideo', '-pix_fmt', 'rgb24', // 输入是原始 RGB
            '-s', `${outW}x${outH}`, '-r', String(fps), '-i', 'pipe:0']; // 尺寸/帧率/从 stdin 读
        // 需要音频时追加第二个输入与映射
        if (withAudio) { // 有音频
            // apad：音轨不够长就无限补静音；配合 -shortest 时，输出长度由“视频管道结束”决定，
            // 这正是原版长视频被截断的根因修复（原版 -shortest 单独使用时音频短就砍视频）。
            encArgs.push('-i', path.resolve(cfg.inputPath), // 第二个输入：原视频（取音轨）
                '-map', '0:v:0', '-map', '1:a:0?', // 视频来自管道，音频来自原文件（? 表示没音轨也不报错）
                '-c:a', 'aac', '-b:a', '192k', // AAC 192k，兼容性最好
                '-af', 'apad', '-shortest'); // 关键修复：补静音 + 由视频收尾
        } else { // 不需要音频
            // 只映射管道里的视频流，避免把封面图等误当输入
            encArgs.push('-map', '0:v:0'); // 只留视频
        } // 判断结束
        // 编码器 + 质量参数
        encArgs.push('-c:v', encoder); // 指定编码器
        // 追加质量参数（CRF 或码率）
        for (const a of qualityArgs(encoder, quality)) encArgs.push(a); // 逐个追加
        // 统一像素格式：yuv420p 兼容性最好（多数播放器/网页都认）
        encArgs.push('-pix_fmt', 'yuv420p'); // 固定
        // HEVC 在 MP4 里打 hvc1 标签，QuickTime/Safari 更兼容
        if (hevc && !matroska) encArgs.push('-tag:v', 'hvc1'); // 可选标签
        // MP4 把索引放文件头（faststart），网页/流式播放更友好
        if (!matroska) encArgs.push('-movflags', '+faststart'); // MKV 不支持该参数
        // 输出封装格式与临时文件路径
        encArgs.push('-f', matroska ? 'matroska' : 'mp4', tmp); // 写到临时文件
        // 本轮使用的两个子进程
        let dec = null; // 解码进程
        let enc = null; // 编码进程
        // 编码器 stdin 的错误引用（异步错误不能直接 throw）
        const encErrRef = {err: null}; // 容器
        // 已写入的帧数（64 位安全：JS number 到 2^53，长视频完全够用）
        let frames = 0; // 逐帧累加
        // 上一次上报时间，用于限流（每 0.4 秒最多一次，避免刷爆 IPC）
        let lastReport = 0; // 毫秒时间戳
        // try/finally 保证任何路径都回收子进程
        try { // 开始
            // 上报“开始导出”
            report(0, Math.max(1, expected), `使用 ${encoder} 导出`); // 进度
            // 启动解码进程：stdout 是原始帧管道
            dec = spawn(ffmpeg, decArgs.slice(1), {windowsHide: true, stdio: ['ignore', 'pipe', 'pipe']}); // 参数去掉第一个元素（可执行文件）
            // 启动编码进程：stdin 接收字符画帧
            enc = spawn(ffmpeg, encArgs.slice(1), {windowsHide: true, stdio: ['pipe', 'ignore', 'pipe']}); // 同上
            // 收集两边的 stderr（只留尾部，避免长视频日志无限增长）
            const decLog = makeStderrCollector(dec); // 解码日志
            // 编码日志
            const encLog = makeStderrCollector(enc); // 编码日志
            // 编码器 stdin 出错（BrokenPipe 等）时记录下来，下一帧写入时抛出
            enc.stdin.on('error', (e) => {
                encErrRef.err = e;
            }); // 记录
            // 解码进程启动失败（找不到文件等）
            dec.on('error', (e) => {
                decLog.error = e;
            }); // 记录
            // 编码进程启动失败
            enc.on('error', (e) => {
                encErrRef.err = e;
            }); // 记录
            // 待处理的字节（可能一次读到半帧，也可能一次读到多帧）
            let pending = Buffer.alloc(0); // 初始空
            // 用异步迭代读 stdout：for-await 期间流自动暂停，天然形成背压，
            // 不会像 'data' 事件那样在渲染慢时把整段视频堆进内存。
            for await (const chunk of dec.stdout) { // 逐块
                // 用户取消：立刻跳出（由 finally 清理）
                if (cancel.cancelled) throw new Cancelled(); // 取消
                // 拼接到待处理缓冲（chunk 是不可变的，必须新分配）
                pending = pending.length ? Buffer.concat([pending, chunk]) : chunk; // 首次直接引用，省一次复制
                // 只要凑够一帧就处理
                while (pending.length >= frameBytes) { // 可能一次多帧
                    // 切出一帧（subarray 是视图，不复制）
                    const frame = pending.subarray(0, frameBytes); // rows*columns*3 字节
                    // 剩余部分（同样只是视图，下一轮 concat 时才复制）
                    pending = pending.subarray(frameBytes); // 后移
                    // 渲染成字符画位图（每帧 4×8 格，RGB）
                    const art = ascii.renderGrid(frame, columns, rows, !!cfg.fillBackground); // 与预览同一算法
                    // 写入编码器 stdin（带背压，管道满时自动等）
                    try { // 捕获 BrokenPipe
                        await writeFrame(enc.stdin, art, encErrRef); // 阻塞直到编码器消费
                    } catch (e) { // 写失败
                        throw new ExportError('写入编码器失败：' + encLog.text()); // 转成中文错误
                    } // try 结束
                    // 帧计数 +1
                    frames += 1; // 64 位整数概念
                    // 限流上报进度
                    const now = Date.now(); // 当前毫秒
                    // 每 0.4 秒最多上报一次
                    if (now - lastReport > 400) { // 判断
                        lastReport = now; // 更新
                        // 上报帧数/期望帧数
                        report(frames, Math.max(1, expected), `正在渲染第 ${frames} / ${expected || '?'} 帧`); // 进度
                    } // 判断结束
                } // while 结束
            } // for-await 结束（stdout EOF）
            // 1) 解码器必须正常退出（退出码非 0 说明解码出错，不能当成功）
            const decCode = await new Promise((resolve) => { // 等 close 事件确保 stdout 已完全读完
                if (dec.exitCode !== null) return resolve(dec.exitCode); // 已经退出就直接用
                dec.on('close', (code) => resolve(code === null ? -1 : code)); // 否则等 close
            }); // Promise 结束
            // 解码失败
            if (decCode !== 0) throw new ExportError('视频解码失败：' + decLog.text()); // 报错
            // 2) 帧数校验：长视频截断的核心防线
            if (expected > 0 && frames < expected * 0.98) { // 不足 98% 视为中断
                throw new ExportError(`导出中断：只得到 ${frames} 帧，期望约 ${expected} 帧（视频未导出完整）`); // 绝不报完成
            } // 判断结束
            // 一帧都没有说明输入不是有效视频
            if (frames <= 0) throw new ExportError('解码器没有输出任何视频帧'); // 报错
            // 3) 关闭编码器 stdin，让 ffmpeg 冲洗最后几帧并写完文件尾
            try { // close 可能抛错（进程已退出）
                enc.stdin.end(); // 结束输入
            } catch (e) { // 忽略
                // 进程已退出
            } // try 结束
            // 等编码器退出（最多 30 分钟，超长视频留足时间）
            const encCode = await new Promise((resolve) => { // 包成 Promise
                if (enc.exitCode !== null) return resolve(enc.exitCode); // 已退出
                // 记录是否超时
                let done = false; // 防重复 resolve
                // 超时定时器
                const timer = setTimeout(() => {
                    if (!done) {
                        done = true;
                        resolve(-1);
                    }
                }, 1800000); // 30 分钟
                // 等 close
                enc.on('close', (code) => { // 回调
                    if (done) return; // 已超时
                    done = true; // 标记
                    clearTimeout(timer); // 清定时器
                    resolve(code === null ? -1 : code); // 退出码
                }); // 回调结束
            }); // Promise 结束
            // 编码失败
            if (encCode !== 0) throw new ExportError('视频编码失败：' + encLog.text()); // 报错
            // 产物必须存在且不是空壳（小于 1KB 基本是坏文件）
            if (!fs.existsSync(tmp) || fs.statSync(tmp).size < 1024) throw new ExportError('编码器没有生成有效的输出文件'); // 报错
            // 4) 二次探测时长：与“写入帧数/帧率”比对，容差 max(0.5s, 1.5%)
            const produced = probeMedia(tmp); // 读产物信息
            // 期望时长
            const want = frames / fps; // 秒
            // 探测到的时长与期望差太多 → 说明文件残缺
            if (produced.duration > 0 && Math.abs(produced.duration - want) > Math.max(0.5, want * 0.015)) {
                throw new ExportError(`导出结果时长异常：${produced.duration.toFixed(2)}s，应为 ${want.toFixed(2)}s`); // 报错
            } // 判断结束
            // 5) 原子改名到最终路径；同名自动加 _1，绝不覆盖
            const target = uniquePath(outAbs); // 取可用路径
            // 同目录 rename：Windows 上同盘是原子的，要么成功要么不存在中间状态
            fs.renameSync(tmp, target); // 成功落盘
            // 上报完成（进度到 100%）
            report(frames, Math.max(1, frames), `导出完成，共 ${frames} 帧 → ${path.basename(target)}`); // 完成
            // 释放日志监听
            decLog.dispose();
            encLog.dispose(); // 清理
            // 返回结果
            return {encoder, frames, path: target}; // 调用方展示“使用的编码器/帧数/实际路径”
        } catch (e) { // 失败或取消
            // 任何异常都要先杀掉两个子进程，否则它们会继续占 CPU/句柄
            killProc(dec); // 杀解码
            // 杀编码
            killProc(enc); // 杀编码
            // 删除临时文件，不留半成品
            try {
                if (fs.existsSync(tmp)) fs.unlinkSync(tmp);
            } catch (err) { /* 清理失败不掩盖原错误 */
            } // 删除
            // 用户取消：直接抛给上层（不再尝试其它编码器）
            if (e instanceof Cancelled) throw e; // 取消
            // 是“导出中断/时长异常”这类硬错误：不再尝试其它编码器，直接把原因给用户
            if (e instanceof ExportError && /导出中断|时长异常/.test(e.message)) throw e; // 直接抛
            // 其它错误先记下来，换下一个编码器再试
            failures.push(`${encoder} 失败：${e.message || e}`); // 记录
        } finally { // 无论如何都回收子进程
            // 再次确保子进程结束（成功路径上它们已经自己退出）
            killProc(dec); // 解码
            // 编码
            killProc(enc); // 编码
        } // finally 结束
    } // 候选编码器循环结束
    // 全部候选都失败
    throw new ExportError('所有编码器均失败：\n' + failures.join('\n')); // 汇总原因
} // 函数结束

/**
 * 把一张静态图片解码成“列×行”的 RGB 网格，用于图片预览。
 * 为什么用 ffmpeg：bmp/png/jpg/gif/webp 解码都交给它，主进程不需要任何图像库。
 *
 * @param {string} filePath 图片路径
 * @param {number} columns 列数（10~800）
 * @returns {{grid: Buffer, columns: number, rows: number, width: number, height: number, srcW: number, srcH: number}}
 */
function imageToGrid(filePath, columns) { // 同步执行（单帧，毫秒级）
    // 找 ffmpeg
    const ffmpeg = findFfmpeg(); // 绝对路径
    // 没有 ffmpeg
    if (!ffmpeg) throw new Error('未找到 ffmpeg，无法读取图片'); // 中文提示
    // 读图片尺寸
    const info = probeMedia(filePath, 15000); // 图片同样能被 ffprobe 解析
    // 尺寸非法
    if (info.width <= 0 || info.height <= 0) throw new Error(`无法读取图片：${info.error || '未知格式'}`); // 提示
    // 列数钳位
    const cols = Math.max(ascii.MIN_COLUMNS, Math.min(ascii.MAX_COLUMNS, parseInt(columns, 10) || 300)); // 列数
    // 按比例算行数
    const rows = ascii.rowCount(info.width, info.height, cols); // 行数
    // 用 ffmpeg 直接把图片缩放到网格尺寸并输出 rawvideo（-frames:v 1 只取第一帧，GIF 也一样）
    const r = run([ffmpeg, ...BASE_FLAGS, '-v', 'error',
        '-i', filePath, // 输入图片
        '-map', '0:v:0', // 第一条视频流（图片就是一条视频流）
        '-vf', `scale=${cols}:${rows}:flags=lanczos`, // 平滑缩放，与导出视频一致
        '-frames:v', '1', // 只输出一帧
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'], 30000); // 原始 RGB
    // 字节数必须正好等于网格大小
    if (r.code !== 0 || r.stdout.length !== cols * rows * 3) {
        throw new Error('图片解码失败：' + (r.stderr.toString('utf8').trim() || '无详细信息')); // 中文提示
    } // 判断结束
    // 返回网格与元数据
    return {
        grid: r.stdout,
        columns: cols,
        rows,
        width: cols * ascii.CELL_W,
        height: rows * ascii.CELL_H,
        srcW: info.width,
        srcH: info.height
    }; // 结果
} // 函数结束

/**
 * 校验一个用户手动指定的 ffmpeg 是否可用（执行 `ffmpeg -version`）。
 * @returns {string} 通过时返回 ffmpeg 绝对路径，失败返回空串
 */
function validateFfmpeg(candidate) { // 参数可能是 ffmpeg.exe 或目录
    // 空值直接失败
    if (!candidate) return ''; // 快速返回
    // 统一成文件路径：如果给的是目录，就拼上 ffmpeg.exe
    let file = candidate; // 变量
    // 目录判断
    try { // statSync 可能抛错
        if (fs.statSync(candidate).isDirectory()) file = path.join(candidate, exeName('ffmpeg')); // 拼文件名
    } catch (e) { // 路径不存在
        return ''; // 失败
    } // try 结束
    // 文件必须存在
    if (!fs.existsSync(file)) return ''; // 失败
    // 执行 -version 验证（能跑起来才算真可用）
    const r = run([file, '-version'], 15000); // 15 秒超时
    // 输出里应包含 "ffmpeg version"
    if (r.code === 0 && /ffmpeg version/i.test(r.stdout.toString('utf8'))) return path.resolve(file); // 通过
    // 否则失败
    return ''; // 调用方提示“该文件不是有效的 ffmpeg”
} // 函数结束

// 对外导出
module.exports = { // 主进程通过 require('./ffmpeg') 使用
    BASE_FLAGS, // 公共参数（playback 也用）
    MediaInfo, // 信息结构
    ExportError, // 导出失败
    Cancelled, // 用户取消
    setPreferredFfmpeg, // 注入用户记忆路径
    findFfmpeg, // 定位 ffmpeg
    findFfprobe, // 定位 ffprobe
    findFfplay, // 定位 ffplay
    validateFfmpeg, // 校验用户指定路径
    probeMedia, // 读媒体信息
    probeEncoder, // 实测编码器
    encoderCandidates, // 编码器候选
    qualityArgs, // 质量参数
    uniquePath, // 不覆盖的唯一路径
    exportVideo, // 导出视频
    imageToGrid, // 图片→网格
    run, // 短命令执行（自检用）
}; // 导出结束
