'use strict'; // 严格模式：操作子进程的代码比较危险，严格模式能避免拼错变量名导致命令参数丢失
// ↑ 只作用于本文件

/**
 * 徐某 ffmpeg 工具层（微信小程序导出服务版）：定位、探测、编码器实测、导出、抓单帧。
 *
 * 来源：复制自 node-web-js/src/ffmpeg.js（同一套参数、同一套校验），只改了两个地方：
 *   1. appRoot()/candidateDirs() 的路径推断（本文件在 server/ 下，没有 src/ 这一层）；
 *   2. 文件头注释补充“供小程序导出服务调用”，逻辑一行没动。
 *
 * 对应 Python 版 python-tk/src/xu_ffmpeg.py，参数逐条照抄，特别是长视频修复的三件套：
 *   -af apad  +  -shortest      让视频帧数决定输出长度，而不是被更短的音轨截断；
 *   帧数 < 期望×0.98            判“导出中断”，删除临时文件，绝不报完成；
 *   导出后 ffprobe 复查时长      容差 1.5%，残缺文件同样删除。
 *
 * 依赖约束：只用 Node 内置模块（fs/path/child_process），不引任何 npm 包。
 */

// 文件系统模块：判断程序/文件是否存在、删除临时文件、原子改名
const fs = require('fs'); // 同步 API 足够，导出是长任务不差这几毫秒
// 路径模块：跨平台的 join/dirname/basename/extname
const path = require('path'); // Windows 下自动用反斜杠
// 子进程模块：spawn 用于长管道，spawnSync 用于短命令
const {spawn, spawnSync} = require('child_process'); // 两个都要
// 随机 ID：临时文件名加随机后缀，避免并发导出互相踩踏
const crypto = require('crypto'); // 只用 randomBytes，无需第三方 uuid 包
// 渲染引擎：导出时对每帧网格做字符画渲染
const ascii = require('./ascii'); // 同一套渲染算法，保证导出结果与预览一致

// Windows 下隐藏控制台黑框，其它平台该值为 0（spawn 的 windowsHide 已经是布尔参数，这里额外保留常量语义）
const IS_WIN = process.platform === 'win32'; // 后面多处判断平台
// 子进程通用参数：不打印横幅、禁止从标准输入读交互命令（否则 ffmpeg 可能卡在等按键）
const BASE_FLAGS = ['-hide_banner', '-nostdin']; // 与 Python 版保持一致

/**
 * 按平台补全可执行文件后缀：Windows 需要 .exe，Linux/macOS 不需要。
 */
function exeName(name) { // name 例如 "ffmpeg"
    // Windows 加 .exe
    return IS_WIN ? name + '.exe' : name; // 返回真实文件名
}

/**
 * 程序根目录：本文件放在 wechat-miniprogram/server/ 下，__dirname 就是导出服务目录。
 * 之所以要算根目录：ffmpeg 可能被复制到 server/ffmpeg/，uploads/output 也在 server/ 下。
 * 与 node-web-js 版的唯一区别就是这里——那边多一层 src/，这边没有。
 */
function appRoot() { // 返回绝对路径
    // __dirname 是 wechat-miniprogram/server 的绝对路径（小程序没有 ffmpeg，只有这个 Node 服务端用它）
    return path.resolve(__dirname); // 服务目录本身
}

/**
 * 按优先级列出可能存放 ffmpeg 的目录。
 * 顺序原则：环境变量 → 本服务自带 → 仓库共享目录 → 开发态其它版本目录 → 系统安装 → PATH。
 */
function candidateDirs() { // 返回目录数组
    // 本服务根目录
    const root = appRoot(); // wechat-miniprogram/server/
    // 仓库根目录（wechat-miniprogram/server → 上一级 wechat-miniprogram → 再上一级 task6_3 根）
    const repo = path.resolve(root, '..', '..'); // task6_3-.../
    // 基础候选列表
    const dirs = [ // 越靠前优先级越高
        path.join(root, 'ffmpeg'), // 手动复制进来的 ffmpeg/
        path.join(root, 'ffmpeg', 'bin'), // 有些发行版多一层 bin
        path.join(repo, 'shared', 'ffmpeg', 'bin'), // 仓库共享的正版 ffmpeg
        path.join(repo, 'shared', 'ffmpeg'), // 共享目录的另一种布局
        path.join(repo, 'python-tk', 'ffmpeg'), // 开发态复用 python 版自带的 ffmpeg，省流量
        root, // 直接把 ffmpeg 放在 server 目录下
        path.join(root, 'bin'), // bin 子目录
        '/usr/bin', // Linux 常见位置（CentOS/Kali）
        '/usr/local/bin', // Linux 手工安装位置
    ]; // 列表结束
    // 环境变量 XU_FFMPEG 优先于一切，便于批处理临时指定
    const env = process.env.XU_FFMPEG; // 可能是目录，也可能是 ffmpeg 可执行文件本身
    // 只有设置了才处理
    if (env) { // 非空字符串
        // 判断是不是文件
        const isFile = fs.existsSync(env) && fs.statSync(env).isFile(); // 文件/目录两种形态
        // 文件就取所在目录，目录就原样插入
        dirs.unshift(isFile ? path.dirname(env) : env); // unshift 放到最前面
    }
    // Windows 常见安装位置；Linux 上这些路径不存在，existsSync 会自动跳过
    dirs.push('C:\\ffmpeg\\bin', 'C:\\Program Files\\ffmpeg\\bin', '/opt/ffmpeg/bin'); // 追加到末尾
    // 返回候选目录
    return dirs; // 调用方逐个探测
}

/**
 * 在候选目录与系统 PATH 中查找工具，返回绝对路径；找不到返回空串。
 */
function findTool(name) { // name 例如 "ffprobe"
    // 补全平台后缀
    const file = exeName(name); // ffprobe.exe / ffprobe
    // 遍历候选目录
    for (const dir of candidateDirs()) { // 逐个试
        // 拼出完整路径
        const p = path.join(dir, file); // 例如 D:\...\shared\ffmpeg\bin\ffprobe.exe
        // 存在且是文件才算命中（避免同名目录）
        try { // statSync 可能抛异常（权限/路径非法）
            if (fs.existsSync(p) && fs.statSync(p).isFile()) return path.resolve(p); // 命中，返回绝对路径
        } catch (e) { // 单个目录出错不影响继续找
            // 忽略该候选目录
        }
    }
    // 再扫系统 PATH（手写扫描，避免依赖 which 命令）
    const pathEnv = process.env.PATH || ''; // PATH 可能为空
    // Windows 用分号分隔，Linux 用冒号
    const sep = IS_WIN ? ';' : ':'; // 分隔符
    // 逐个 PATH 目录查找
    for (const dir of pathEnv.split(sep)) { // 可能包含空项
        // 空项跳过
        if (!dir) continue; // 例如结尾多余的分号
        // 拼路径
        const p = path.join(dir, file); // 候选可执行文件
        // 存在即命中
        try { // 同样要保护异常
            if (fs.existsSync(p) && fs.statSync(p).isFile()) return path.resolve(p); // 命中
        } catch (e) { // 忽略
            // 继续下一个
        }
    }
    // 都没找到
    return ''; // 调用方据此提示“未找到 ffmpeg”
}

/**
 * 定位 ffmpeg；空串表示没找到。
 */
function findFfmpeg() { // 公开函数
    // 直接复用 findTool
    return findTool('ffmpeg'); // 内部带缓存价值不大，调用频率很低
}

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
    }
    // 退回通用查找
    return findTool('ffprobe'); // 可能返回空串
}

/**
 * 定位 ffplay：仅桌面版用它放声音，网页版用浏览器 <audio>，这里保留函数是为了命令行自检与文档一致。
 */
function findFfplay(ffmpegPath) { // 参数可省略
    // 同目录优先
    if (ffmpegPath) { // 非空
        // 同目录 ffplay
        const p = path.join(path.dirname(ffmpegPath), exeName('ffplay')); // 拼路径
        // 存在即返回
        if (fs.existsSync(p)) return path.resolve(p); // 命中
    }
    // 退回通用查找
    return findTool('ffplay'); // 可能为空
}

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
        stdio: ['ignore', 'pipe', 'pipe'], // 不读 stdin
    }); // spawnSync 返回结果对象
    // 超时情况下 r.error 存在且 code 为 null，统一按 -1 返回
    const code = (r.status === null || r.status === undefined) ? -1 : r.status; // 退出码
    // 返回码值
    return {code, stdout: r.stdout || Buffer.alloc(0), stderr: r.stderr || Buffer.alloc(0)}; // 统一结构
}

/**
 * 媒体信息结构（对应 Python 的 MediaInfo 数据类）。
 */
class MediaInfo { // 用一个类描述，便于 JSON 序列化给前端
    constructor() { // 默认值即“未知”
        this.width = 0; // 视频宽（考虑旋转后）
        this.height = 0; // 视频高
        this.duration = 0; // 容器时长（秒）
        this.videoDuration = 0; // 视频流时长（秒），用于严格校验
        this.hasAudio = false; // 是否有音轨
        this.error = ''; // 错误说明
    }
}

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
    }
    // 是否已经找到第一条视频流
    let videoFound = false; // 只看第一条 Video 流（跳过封面图）
    // 逐行扫描
    for (const rawLine of text.split(/\r?\n/)) { // 兼容 CRLF
        // 去空白，避免行首缩进干扰判断
        const line = rawLine.trim(); // 去掉首尾空格
        // 有 Audio: 说明存在音轨
        if (line.includes('Audio:')) info.hasAudio = true; // 标记
        // 找第一条非封面图的视频流
        if (!videoFound && line.includes('Video:') && !line.includes('attached pic')) { // 排除 attached pic 封面
            // 标记已找到，后面不再覆盖
            videoFound = true; // 只取第一条
            // 匹配形如 1920x1080（后面可能是逗号/方括号/行尾）
            const sm = /(\d{2,5})x(\d{2,5})(?=[\s,\[\(]|$)/.exec(line); // 宽高
            // 命中就写入
            if (sm) { // 解析成功
                info.width = parseInt(sm[1], 10); // 宽
                info.height = parseInt(sm[2], 10); // 高
            }
        }
    }
    // 手机竖拍视频会带 rotation 元数据，需要交换宽高，否则字符画被压扁
    const rot = /rotation\s+of\s+(-?\d+)/.exec(text); // 匹配 rotation of -90
    // 命中就处理
    if (rot) { // 有旋转信息
        // 归一化到 0~359
        const deg = ((parseInt(rot[1], 10) % 360) + 360) % 360; // 负数也能归一
        // 只有 90/270 才交换宽高
        if (deg === 90 || deg === 270) { // 竖拍
            // 交换
            const t = info.width; // 暂存
            info.width = info.height; // 高变宽
            info.height = t; // 宽变高
        }
    }
    // 没有视频流或宽高非法都算失败
    if (!videoFound || info.width <= 0 || info.height <= 0) { // 判定失败
        // 给出可直接展示给用户的中文原因
        info.error = '文件中没有可用的视频流'; // 文案与桌面版一致
    }
    // 视频流时长未知时用容器时长兜底
    if (!info.videoDuration) info.videoDuration = info.duration; // 兜底
    // 返回结果
    return info; // 可能就是带 error 的对象
}

/**
 * 读取媒体信息：优先 ffprobe（JSON 稳定），失败再用 ffmpeg -i 文本兜底。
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
                        }
                    }
                }
                // 90/270 度要交换宽高，保证字符画比例正确
                if ((((rotation % 360) + 360) % 360) === 90 || (((rotation % 360) + 360) % 360) === 270) { // 竖拍
                    // 交换
                    const t = info.width; // 暂存
                    info.width = info.height; // 高变宽
                    info.height = t; // 宽变高
                }
                // 视频流时长缺失时用容器时长
                if (!info.videoDuration) info.videoDuration = info.duration; // 兜底
                // 找到视频流且宽高有效才返回成功
                if (found && info.width > 0) return info; // 成功
                // 否则给出错误说明
                info.error = '文件中没有可用的视频流'; // 文案
                // 返回失败信息（不再走 ffmpeg 兜底，因为 ffprobe 已经明确没有视频流）
                return info; // 返回
            } catch (e) { // JSON 异常
                // 继续往下走 ffmpeg -i 兜底，不在这里抛错
            }
        }
    }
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
        // 返回
        return info; // 失败信息
    }
    // 连 ffmpeg 都没有
    const none = new MediaInfo(); // 空对象
    // 错误原因
    none.error = '未找到可用的 ffmpeg / ffprobe'; // 文案
    // 返回
    return none; // 调用方提示用户安装/指定 ffmpeg
}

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
}

/**
 * 按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表。
 */
function encoderCandidates(pref, hevc) { // pref: auto|cpu|nvenc|qsv|amf
    // HEVC 的硬件编码器前缀是 hevc_，H.264 是 h264_
    const prefix = hevc ? 'hevc_' : 'h264_'; // 前缀
    // CPU 编码器分别是 libx265 / libx264
    const cpu = hevc ? 'libx265' : 'libx264'; // 兜底编码器
    // 归一化用户偏好，空值当 auto
    const p = String(pref || 'auto').trim().toLowerCase(); // 小写
    // 候选数组
    const out = []; // 按顺序尝试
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
    }
    // 最后一定追加 CPU 编码器，保证总能导出
    out.push(cpu); // 兜底
    // 去重但保持顺序（用 Set 记录已出现项）
    const seen = new Set(); // 去重集合
    // 过滤并返回
    return out.filter((e) => { // 保留首次出现
        // 已出现过就丢弃
        if (seen.has(e)) return false; // 重复
        // 记录并保留
        seen.add(e); // 标记
        // 保留
        return true; // 结果
    }); // 返回数组
}

/**
 * 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。
 */
function qualityArgs(encoder, quality) { // 返回参数数组
    // 质量夹到 0~2，防止外部传入非法值
    const q = Math.max(0, Math.min(2, parseInt(quality, 10) || 0)); // 整数
    // libx264/libx265 用 CRF
    if (encoder.startsWith('libx')) { // CPU 编码器
        // H.265 同画质下 CRF 比 H.264 高 2~5，所以分别取值（与 Python 版一致）
        const crf = (encoder === 'libx265' ? [20, 26, 30] : [18, 23, 28])[q]; // 取对应档位
        // preset medium 是速度/压缩率的平衡点
        return ['-preset', 'medium', '-crf', String(crf)]; // 返回
    }
    // NVENC/QSV/AMF 统一用码率，兼容性最好
    return ['-b:v', ['10M', '6M', '3M'][q]]; // 返回
}

/**
 * 用户主动取消导出。
 */
class Cancelled extends Error { // 自定义错误类型便于 server 区分
    constructor() { // 构造
        // 固定文案
        super('已取消导出'); // 调父类
        // 错误名，日志里更好看
        this.name = 'Cancelled'; // 名称
    }
}

/**
 * 导出失败（含长视频截断校验失败）。
 */
class ExportError extends Error { // 业务错误
    constructor(msg) { // 构造
        // 传入具体原因
        super(msg); // 调父类
        // 错误名
        this.name = 'ExportError'; // 名称
    }
}

/**
 * 目标已存在时自动追加 _1/_2…，绝不覆盖已有文件（这是原版“同名导出被覆盖”bug 的修复之一）。
 */
function uniquePath(target) { // 返回可用路径
    // 不存在就直接用
    if (!fs.existsSync(target)) return target; // 常见情况
    // 拆出主名与扩展名
    const ext = path.extname(target); // 例如 .mp4
    // 去掉扩展名的主名
    const base = target.slice(0, target.length - ext.length); // 例如 D:\output\a_ascii
    // 从 1 开始试到 9999
    for (let i = 1; i < 10000; i++) { // 绝大多数情况第一次就命中
        // 候选名 a_ascii_1.mp4
        const cand = `${base}_${i}${ext}`; // 拼名字
        // 不存在就用它
        if (!fs.existsSync(cand)) return cand; // 命中
    }
    // 极端情况用时间戳兜底，保证一定能拿到唯一名字
    return `${base}_${Date.now()}${ext}`; // 兜底
}

/**
 * 安全终止子进程：先 SIGTERM，1 秒后仍在就 SIGKILL。
 * Windows 上 Node 的 kill() 等价于 TerminateProcess，对 ffmpeg 有效。
 */
function killProc(proc) { // 可能为 null
    // 空对象直接返回
    if (!proc) return; // 防御
    // 已经退出就不用管
    if (proc.exitCode !== null || proc.killed) return; // 已结束
    try { // kill 可能抛异常（进程已消失）
        proc.kill(); // 先温和终止
    } catch (e) { // 忽略
        // 忽略异常
    }
    // 兜底强杀定时器：1 秒后仍未退出就 SIGKILL
    const timer = setTimeout(() => { // 定时器
        try { // 强杀可能抛异常
            if (proc.exitCode === null) proc.kill('SIGKILL'); // 强杀
        } catch (e) { // 忽略
            // 忽略
        }
    }, 1000); // 1 秒
    // 定时器不阻止进程退出
    timer.unref(); // 释放事件循环引用
}

/**
 * 把可读流按“固定字节数一帧”切分，逐帧产出。
 * 为什么不用 data 事件手工攒：async 迭代天然带背压，解码器读多快由消费方决定，
 * 长视频导出时内存不会堆积（对应 SPEC 要求的“逐帧流式处理，不缓存整段视频”）。
 */
async function* readFrames(stream, frameBytes) { // 生成器
    // 待处理缓冲，初始为空
    let buf = Buffer.alloc(0); // 空 Buffer
    // async 迭代分块读取
    for await (const chunk of stream) { // chunk 大小由 OS 管道决定（通常 64KB）
        // 追加到缓冲：buf 为空时直接引用 chunk，避免一次拷贝
        buf = buf.length ? Buffer.concat([buf, chunk]) : chunk; // 拼接
        // 只要够一帧就产出
        while (buf.length >= frameBytes) { // 可能一次收到多帧
            // 产出一帧（subarray 是视图，零拷贝）
            yield buf.subarray(0, frameBytes); // 一帧原始 RGB
            // 剩余部分留到下一轮（subarray 同样零拷贝，但会一直引用原 chunk，下一轮 concat 时会释放）
            buf = buf.subarray(frameBytes); // 剩余
        }
    }
    // 末尾不足一帧的残留直接丢弃（ffmpeg 正常情况下不会产生半帧）
}

/**
 * 等待子进程退出，返回退出码（'close' 事件保证 stdio 已冲刷完）。
 */
function waitExit(proc) { // 返回 Promise<number>
    // 已经退出就直接返回
    if (proc.exitCode !== null) return Promise.resolve(proc.exitCode); // 快速路径
    // 监听 close：比 exit 更严格，stdio 都关闭后才触发
    return new Promise((resolve) => { // 手动建 Promise
        // 只监听一次
        proc.once('close', (code) => resolve(code === null ? -1 : code)); // 返回退出码
    }); // 返回
}

/**
 * 等到编码器 stdin 可写（或编码器已经退出）。
 * 为什么要自己写而不是直接 `await once(stdin,'drain')`：
 *   1. 进程提前退出时 drain 永远不会触发，必须同时监听 close，否则导出会永久卡住；
 *   2. 每帧都注册 once 监听而不移除的话，长视频会累积上万个监听器，
 *      Node 会打印 MaxListenersExceededWarning 并让内存缓慢增长（本次实测已复现该告警）。
 *      所以这里在任一事件触发后立即把两个监听器都摘掉。
 */
function waitWritable(proc) { // 返回 Promise<void>
    // 手动构造 Promise，便于精确控制监听器的添加与移除
    return new Promise((resolve) => { // 只需 resolve
        // 统一清理：两个监听器都摘掉，避免重复触发与泄漏
        const cleanup = () => { // 无参
            // 移除 drain
            proc.stdin.removeListener('drain', onDrain); // 幂等
            // 移除 close
            proc.removeListener('close', onClose); // 幂等
        }; // 清理结束
        // 可写时结束等待
        const onDrain = () => {
            cleanup();
            resolve();
        }; // 排空
        // 进程退出时也结束等待（下一轮循环会检测到 exitCode 并报错）
        const onClose = () => {
            cleanup();
            resolve();
        }; // 结束
        // 只监听一次
        proc.stdin.once('drain', onDrain); // 可写
        // 进程退出兜底
        proc.once('close', onClose); // 关闭
    }); // 返回
}

/**
 * 导出字符视频，返回 { encoder, frames, target }。
 * 失败抛 ExportError，取消抛 Cancelled。
 *
 * 参数 cfg：
 *   inputPath        源视频绝对路径
 *   outputPath       目标视频绝对路径（必须在 output/ 内，由 server.js 把关）
 *   columns          列数 10~800
 *   fps              帧率 1~60
 *   encoderPreference auto|cpu|nvenc|qsv|amf
 *   hevc             是否 HEVC
 *   quality          0/1/2
 *   fillBackground   背景填充
 *   matroska         是否 MKV 封装
 *   includeAudio     是否保留音频
 * onProgress(frames, expected, message) 进度回调
 * token = { cancelled: false } 取消令牌（server 置 true，本函数每帧检查）
 */
async function exportVideo(cfg, onProgress, token) { // 主导出函数
    // 进度回调兜底，避免调用方不传导致 TypeError
    const report = typeof onProgress === 'function' ? onProgress : () => {
    }; // 空函数
    // 取消令牌兜底
    const cancel = token || {cancelled: false}; // 默认永不取消
    // 基本参数校验：输入必须存在
    if (!cfg.inputPath || !fs.existsSync(cfg.inputPath)) { // 源文件
        // 抛业务错误，server 会把它变成 400/500 响应
        throw new ExportError(`输入视频不存在：${cfg.inputPath}`); // 明确原因
    }
    // 输出路径不能为空
    if (!cfg.outputPath || !cfg.outputPath.trim()) { // 目标
        // 抛错
        throw new ExportError('输出文件路径为空'); // 原因
    }
    // 输出不能覆盖输入本身（同名同路径）
    if (path.resolve(cfg.inputPath).toLowerCase() === path.resolve(cfg.outputPath).toLowerCase()) { // 大小写无关比较
        // 抛错
        throw new ExportError('输出文件不能与原视频相同'); // 原因
    }
    // 定位 ffmpeg
    const ffmpeg = findFfmpeg(); // 绝对路径
    // 找不到就没法导出
    if (!ffmpeg) { // 空串
        // 抛错，前端会提示安装 ffmpeg
        throw new ExportError('未找到 ffmpeg，无法导出视频'); // 原因
    }
    // 读取源视频信息（分辨率/时长/是否有音轨）
    const info = probeMedia(cfg.inputPath); // 探测
    // 宽高非法直接失败
    if (info.width <= 0 || info.height <= 0) { // 无效视频
        // 抛错
        throw new ExportError(`无法读取视频信息：${info.error}`); // 原因
    }
    // 列数夹到合法范围
    const columns = Math.max(ascii.MIN_COLUMNS, Math.min(ascii.MAX_COLUMNS, parseInt(cfg.columns, 10) || 300)); // 默认 300
    // 按宽高比换算行数，保证画面比例不变
    const rows = ascii.rowCount(info.width, info.height, columns); // 行数
    // 输出视频宽 = 列数 × 4
    const width = columns * 4; // 必须偶数，h264 的 yuv420p 要求
    // 输出视频高 = 行数 × 8
    const height = rows * 8; // 同样是偶数
    // 帧率夹到 1~60
    const fps = Math.max(1, Math.min(60, parseInt(cfg.fps, 10) || 24)); // 默认 24
    // 期望帧数 = 时长×帧率，用于“是否被截断”的判定；时长未知时为 0，跳过比例校验
    const expected = info.duration > 0 ? Math.round(info.duration * fps) : 0; // 整数帧
    // 一帧网格的字节数
    const frameBytes = columns * rows * 3; // RGB 三通道
    // 音频只在源视频真的有音轨且用户勾选时保留
    const withAudio = !!(cfg.includeAudio && info.hasAudio); // 布尔
    // 输出扩展名
    const ext = cfg.matroska ? 'mkv' : 'mp4'; // MP4 或 MKV
    // 输出绝对路径
    const outAbs = path.resolve(cfg.outputPath); // 目标
    // 输出目录
    const outDir = path.dirname(outAbs); // output/
    // 目录必须存在（server 会提前创建，这里再兜一层）
    if (!fs.existsSync(outDir)) { // 不存在
        // 抛错
        throw new ExportError(`输出目录不存在：${outDir}`); // 原因
    }
    // 临时文件：与目标同目录，名字以点开头 + 随机后缀，保证最后 rename 是同一磁盘上的原子操作
    const tempPath = path.join(outDir,
        `.${path.basename(outAbs, path.extname(outAbs))}-ascii-${crypto.randomBytes(4).toString('hex')}.${ext}`); // 例如 .a_ascii-ascii-1a2b3c4d.mp4
    // 解码参数：把输入按 fps 缩放到“列×行”网格，输出原始 RGB 字节流
    const decoderArgs = [ffmpeg, ...BASE_FLAGS,
        '-v', 'error', // 只输出错误，日志量小
        '-i', path.resolve(cfg.inputPath), // 输入绝对路径
        '-map', '0:v:0', // 只要第一条视频流（排除封面/字幕）
        '-an', // 解码侧不要音频，音频由编码器的第二个输入直接取
        '-vf', `scale=${columns}:${rows}:flags=lanczos,fps=${fps}`, // 缩放 + 固定帧率
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1']; // 原始 RGB 到 stdout
    // 编码参数基础部分：从 stdin 读原始帧
    const encBase = [ffmpeg, '-hide_banner', '-v', 'error', '-y',
        '-f', 'rawvideo', '-pix_fmt', 'rgb24',
        '-s', `${width}x${height}`, '-r', String(fps), '-i', 'pipe:0']; // 视频来自管道
    // 音频参数：只有需要保留音频时才追加第二个输入
    const audioArgs = []; // 先空
    // 需要音频时
    if (withAudio) { // 有音轨且勾选
        // apad：音轨比视频短就无限补静音；shortest 在视频输入结束时收尾
        // 这两者配合才不会让较短的音轨把视频截断（原版长视频 bug 的根因，必须保留）
        audioArgs.push('-i', path.resolve(cfg.inputPath), // 第二个输入（原视频，取它的音轨）
            '-map', '0:v:0', '-map', '1:a:0?', // 视频取管道，音频取原视频（? 表示有就用）
            '-c:a', 'aac', '-b:a', '192k', // AAC 192k，兼容性最好
            '-af', 'apad', '-shortest'); // 补静音 + 以较短“已补齐”的流收尾
    } else { // 不要音频
        // 没有音频时只映射管道视频
        audioArgs.push('-map', '0:v:0'); // 避免误把封面图当输入
    }
    // 输出格式参数
    const tailArgs = ['-pix_fmt', 'yuv420p']; // 兼容所有播放器
    // HEVC + MP4 需要 hvc1 标签，QuickTime/Safari 才认
    if (cfg.hevc && !cfg.matroska) tailArgs.push('-tag:v', 'hvc1'); // 标签
    // MP4 用 faststart 把索引放到文件头，网页播放更友好
    if (!cfg.matroska) tailArgs.push('-movflags', '+faststart'); // moov 前置
    // 指定封装格式，避免靠扩展名猜测
    tailArgs.push('-f', cfg.matroska ? 'matroska' : 'mp4', tempPath); // 输出临时文件

    // 记录每个编码器的失败原因，全部失败时一次性告诉用户
    const failures = []; // 数组
    // 按候选顺序逐个尝试
    for (const encoder of encoderCandidates(cfg.encoderPreference, cfg.hevc)) { // GPU 优先，CPU 兜底
        // 每一轮都要检查取消
        if (cancel.cancelled) throw new Cancelled(); // 用户点了取消
        // 上报“正在实测编码器”
        report(0, Math.max(1, expected), `正在检测编码器 ${encoder}（GPU 不可用时自动回退 CPU）`); // 进度 0
        // 实测编码器（1 帧黑画面）
        if (!probeEncoder(ffmpeg, encoder, width, height)) { // 不可用
            // 记录失败原因并试下一个
            failures.push(`${encoder} 不可用`); // 累积
            // 继续下一个候选
            continue; // 跳过本轮
        }
        // 组装完整编码命令：基础 + 音频 + 编码器 + 质量 + 输出
        const encoderArgs = [...encBase, ...audioArgs,
            '-c:v', encoder, ...qualityArgs(encoder, cfg.quality), ...tailArgs]; // 参数顺序与 Python 版一致

        // 解码进程：stdout 接管道，stderr 单独收集（只留最后一段用于报错）
        const decoder = spawn(decoderArgs[0], decoderArgs.slice(1), { // spawn 长任务
            windowsHide: true, // 不弹黑框
            stdio: ['ignore', 'pipe', 'pipe'], // 不读 stdin
        }); // 返回子进程
        // 编码进程：stdin 接管道
        const encoderProc = spawn(encoderArgs[0], encoderArgs.slice(1), { // spawn
            windowsHide: true, // 不弹黑框
            stdio: ['pipe', 'ignore', 'pipe'], // 输出写文件，stdout 丢弃
        }); // 返回子进程
        // 解码器日志尾部（限制长度，避免长视频把内存吃光）
        let decTail = ''; // 字符串
        // 编码器日志尾部
        let encTail = ''; // 字符串
        // spawn 失败（可执行文件被删/无权限）会以 'error' 事件异步抛出，
        // 不监听就会变成未捕获异常直接把整个 HTTP 服务打挂，这里必须兜住
        decoder.on('error', () => {
        }); // 忽略，退出码/EOF 会在下面体现
        // 编码器同理
        encoderProc.on('error', () => {
        }); // 忽略
        // 收集 stderr：只保留最后 4000 字符
        decoder.stderr.on('data', (d) => { // 数据事件
            // 追加并截断
            decTail = (decTail + d.toString('utf8')).slice(-4000); // 尾部 4000 字符
        }); // 结束
        // 编码器 stderr 同理
        encoderProc.stderr.on('data', (d) => { // 数据事件
            // 追加并截断
            encTail = (encTail + d.toString('utf8')).slice(-4000); // 尾部
        }); // 结束
        // stdin 的 error 事件必须监听，否则 BrokenPipe 会变成未捕获异常直接把服务打挂
        encoderProc.stdin.on('error', () => {
        }); // 忽略，写失败会在下面 write 抛错/退出码里体现
        // 已写入帧数（64 位安全：JS number 在 2^53 内都是精确整数，远超任何视频帧数）
        let frames = 0; // 计数器
        // 上次上报时间，用于限流（每 0.4 秒一次，避免刷爆 HTTP 状态接口）
        let lastReport = 0; // 毫秒时间戳
        // 本轮是否成功
        let ok = false; // 标记
        // 记录本轮要抛出的错误
        let failure = null; // Error 对象
        // 尝试导出：任何异常都在 catch 里统一清理
        try { // 开始
            // 上报“开始导出”
            report(0, Math.max(1, expected), `使用 ${encoder} 导出`); // 进度 0
            // 逐帧读取解码结果
            for await (const frame of readFrames(decoder.stdout, frameBytes)) { // 一帧 = rows*columns*3 字节
                // 每帧都检查取消，保证点“取消”后最多 1 帧延迟
                if (cancel.cancelled) throw new Cancelled(); // 抛取消
                // 编码器提前退出说明写管道会失败，直接报错
                if (encoderProc.exitCode !== null) { // 已退出
                    // 抛业务错误，带上编码器日志尾部
                    throw new ExportError('编码器提前退出：' + (encTail.trim() || '无详细信息')); // 原因
                }
                // 网格渲染成字符画位图（与预览完全同一套算法）
                const art = ascii.renderGrid(frame, columns, rows, !!cfg.fillBackground); // 返回 rows*8 × columns*4 × 3
                // 写入编码器 stdin；返回 false 表示内核缓冲已满
                const flushed = encoderProc.stdin.write(art); // 阻塞式背压：false 时等 drain
                // 缓冲满就等编码器消费完再继续，避免内存无限增长
                if (!flushed) { // 需要等待
                    // 等待 drain 或进程退出，任一发生都继续（进程退出会在下一轮检查里报错）
                    await waitWritable(encoderProc); // 同时会摘掉监听器，长视频不会累积泄漏
                }
                // 帧数 +1
                frames += 1; // 累计
                // 当前时间
                const now = Date.now(); // 毫秒
                // 限流上报
                if (now - lastReport > 400) { // 超过 0.4 秒
                    // 记录上报时间
                    lastReport = now; // 更新
                    // 回报进度（expected 为 0 时显示 ?）
                    report(frames, Math.max(1, expected), `正在渲染第 ${frames} / ${expected || '?'} 帧`); // 进度
                }
            }
            // 1) 解码器必须正常退出（退出码 0）
            const decCode = await waitExit(decoder); // 等解码器结束
            // 非 0 说明解码失败（文件损坏/源被删）
            if (decCode !== 0) throw new ExportError('视频解码失败：' + (decTail.trim() || '无详细信息')); // 抛错
            // 2) 帧数校验：长视频截断的核心防线，少于期望 98% 一律判中断
            if (expected > 0 && frames < expected * 0.98) { // 98% 容差（ffmpeg fps 滤镜可能少 1~2 帧）
                // 抛错，明确告诉用户“没导完”，绝不报完成
                throw new ExportError(`导出中断：只得到 ${frames} 帧，期望约 ${expected} 帧（视频未导出完整）`); // 原因
            }
            // 一帧都没有说明解码器根本没输出（例如选了纯音频文件）
            if (frames <= 0) throw new ExportError('解码器没有输出任何视频帧'); // 抛错
            // 3) 关闭编码器 stdin，让 ffmpeg 冲刷收尾（这一步不做文件会缺尾部）
            try { // end 可能抛异常
                encoderProc.stdin.end(); // 结束输入
            } catch (e) { // 忽略
                // 进程可能已退出
            }
            // 等编码器结束：长视频可能还要几分钟，这里给 30 分钟上限
            const encCode = await Promise.race([ // 竞速超时
                waitExit(encoderProc), // 正常等待
                new Promise((resolve) => {
                    const t = setTimeout(() => resolve(-1), 1800000);
                    t.unref();
                }), // 30 分钟兜底
            ]); // 结束
            // 非 0 或超时都按失败处理
            if (encCode !== 0) throw new ExportError('视频编码失败：' + (encTail.trim() || '无详细信息')); // 抛错
            // 临时文件必须存在且有实际内容
            if (!fs.existsSync(tempPath) || fs.statSync(tempPath).size < 1024) { // 小于 1KB 视为空文件
                // 抛错
                throw new ExportError('编码器没有生成有效的输出文件'); // 原因
            }
            // 4) 二次探测时长：先与“写入帧数/帧率”比对，容差 1.5% + 0.5 秒
            const produced = probeMedia(tempPath); // 探测产物
            // 期望时长 = 写入帧数 / 帧率
            const want = frames / fps; // 秒
            // 有有效时长才校验（探测失败时不能误判）
            if (produced.duration > 0 && Math.abs(produced.duration - want) > Math.max(0.5, want * 0.015)) { // 容差
                // 抛错：文件残缺
                throw new ExportError(`导出结果时长异常：${produced.duration.toFixed(2)}s，应为 ${want.toFixed(2)}s`); // 原因
            }
            // 再与源视频时长比对（SPEC 第 3 节第 4 条要求，容差 1.5%）
            const srcDur = info.videoDuration || info.duration; // 优先视频流时长，避免音轨更长导致误判
            // 源时长有效且产物有效才比
            if (srcDur > 0 && produced.duration > 0 && Math.abs(produced.duration - srcDur) > Math.max(0.5, srcDur * 0.015)) { // 容差 1.5%
                // 抛错
                throw new ExportError(`导出结果与源时长不符：${produced.duration.toFixed(2)}s / 源 ${srcDur.toFixed(2)}s`); // 原因
            }
            // 5) 原子改名到最终文件名；同名自动加 _1，绝不覆盖
            const target = uniquePath(outAbs); // 取得唯一路径
            // rename 在同一磁盘上是原子操作，不会出现“半个文件”
            fs.renameSync(tempPath, target); // 改名
            // 上报完成
            report(frames, Math.max(1, frames), `导出完成，共 ${frames} 帧`); // 100%
            // 本轮成功
            ok = true; // 标记
            // 返回结果
            return {encoder, frames, target, width, height, rows, columns, duration: want}; // 成功退出函数
        } catch (err) { // 捕获任何错误
            // 记录错误，稍后统一处理
            failure = err; // 保存
            // 取消就直接抛出（由 server 标记为“已取消”）
            if (err instanceof Cancelled) { // 用户取消
                // 抛出
                throw err; // 上层处理
            }
        } finally { // 无论成功失败都要清理进程
            // 没成功就杀掉两个子进程（成功时它们已经退出，kill 无副作用）
            if (!ok) { // 失败或取消
                // 杀解码器
                killProc(decoder); // SIGTERM → 1 秒后 SIGKILL
                // 杀编码器
                killProc(encoderProc); // 同上
                // 等待 200ms 让文件句柄释放，Windows 上不释放会删不掉文件
                await new Promise((resolve) => setTimeout(resolve, 200)); // 短等待
                // 删除临时文件，绝不留下半成品
                try { // 删除可能失败
                    if (fs.existsSync(tempPath)) fs.unlinkSync(tempPath); // 删掉
                } catch (e) { // 忽略
                    // 删不掉也不影响主流程（下次导出用新随机名，不会冲突）
                }
            }
        }
        // 到这里说明本轮失败，把原因加入失败列表
        if (failure) { // 有错误
            // 记录“编码器 + 原因”
            failures.push(`${encoder} 失败：${failure.message}`); // 累积
            // “导出中断/时长异常”是源视频/管道层面的真问题，换编码器也没用，直接抛出真实原因
            if (/导出中断|时长异常|与源时长不符/.test(failure.message)) { // 关键词判断
                // 抛出
                throw failure; // 让用户看到真正的原因
            }
        }
    }
    // 所有候选都失败
    throw new ExportError('所有编码器均失败：\n' + failures.join('\n')); // 汇总原因
}

/**
 * 单帧抓取：把指定时间点的一帧解码成“列×行”网格（导出 TXT 时若没有当前帧则用它）。
 */
function grabGrid(inputPath, columns, rows, offsetSec = 0) { // 返回 Buffer 或 null
    // 定位 ffmpeg
    const ffmpeg = findFfmpeg(); // 绝对路径
    // 没有工具就没法抓帧
    if (!ffmpeg) return null; // 调用方提示
    // 一帧字节数
    const frameBytes = columns * rows * 3; // RGB
    // 参数：ss 放在 -i 前是快速定位（关键帧），抓 1 帧即可
    const r = run([ffmpeg, ...BASE_FLAGS, '-v', 'error',
        '-ss', offsetSec.toFixed(3), // 定位
        '-i', path.resolve(inputPath), // 输入
        '-map', '0:v:0', '-an', // 只要视频
        '-vf', `scale=${columns}:${rows}:flags=lanczos`, // 缩放到网格
        '-frames:v', '1', // 只抓一帧
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'], 30000); // 原始 RGB
    // 长度不足说明失败
    if (r.code !== 0 || r.stdout.length < frameBytes) return null; // 失败
    // 只取第一帧（多余字节裁掉）
    return r.stdout.subarray(0, frameBytes); // 返回网格
}

// 导出工具层 API
module.exports = { // 模块导出
    IS_WIN, // 平台标记
    appRoot, // 版本根目录
    findFfmpeg, // 定位 ffmpeg
    findFfprobe, // 定位 ffprobe
    findFfplay, // 定位 ffplay（网页版不直接用，保留给自检/文档）
    probeMedia, // 媒体探测
    probeEncoder, // 编码器实测
    encoderCandidates, // 候选列表
    qualityArgs, // 质量参数
    uniquePath, // 唯一文件名
    exportVideo, // 导出视频
    grabGrid, // 抓单帧网格
    Cancelled, // 取消错误类型
    ExportError, // 业务错误类型
    MediaInfo, // 信息类
};
