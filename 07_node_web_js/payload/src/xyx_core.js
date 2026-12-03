// 徐某 ASCII 视频工坊 · Node 核心引擎
// 负责：点阵字符渲染、PNG 编码、FFmpeg 定位与探测、健壮的字符视频导出。
// 设计：与 Python/C#/Java 等版本共享同一份 48 级梯度表与 4x8 字符格算法，画面逐像素一致。
'use strict'; // 严格模式：变量必须声明，避免拼写错误变成全局变量

const fs = require('fs'); // 文件读写
const os = require('os'); // 临时目录
const path = require('path'); // 跨平台路径
const zlib = require('zlib'); // PNG 需要的 deflate 压缩（Node 内置，零依赖）
const crypto = require('crypto'); // 随机临时文件名
const {spawn, spawnSync} = require('child_process'); // 调用 ffmpeg，不经过 shell，避免注入
const {RAMP, COVER, LUT, GLYPHS} = require('./font'); // 内嵌字库

const CELL_W = 4; // 字符格宽（像素）
const CELL_H = 8; // 字符格高（像素），形成 1:2 字符长宽比
const MIN_COLS = 10, MAX_COLS = 800; // 列数范围（同原项目滑块）
const MIN_FPS = 1, MAX_FPS = 60; // 帧率范围

// 预计算每个梯度字符的 4x8 透明度矩阵：字库是 8x8，横向两像素合并成一列
const ALPHA = []; // 形状：48 × 32
for (let gi = 0; gi < RAMP.length; gi++) { // 遍历梯度字符
    const code = RAMP.charCodeAt(gi) - 32; // 字符在 95 个可打印 ASCII 中的序号
    const a = new Float32Array(CELL_H * CELL_W); // 该字符的透明度
    for (let y = 0; y < 8; y++) { // 逐行
        const bits = GLYPHS[code * 8 + y]; // 该行 8 位
        for (let x = 0; x < CELL_W; x++) { // 每两个像素合并
            const b0 = (bits >> (7 - x * 2)) & 1; // 左像素（最高位在最左）
            const b1 = (bits >> (6 - x * 2)) & 1; // 右像素
            a[y * CELL_W + x] = (b0 + b1) * 0.5; // 0 / 0.5 / 1 三档
        }
    }
    ALPHA.push(a); // 收集
}

// 按原视频宽高比推算字符行数：columns*4 / rows*8 = srcW / srcH
function cellRows(srcW, srcH, columns) {
    srcW = Math.max(1, srcW | 0); // 防除零
    srcH = Math.max(1, srcH | 0); // 防除零
    columns = Math.max(MIN_COLS, Math.min(MAX_COLS, columns | 0)); // 夹紧
    return Math.max(1, Math.round(columns * srcH * CELL_W / (srcW * CELL_H))); // 四舍五入
}

// 判断是否是图片：图片没有音轨、时长为 0
const IMAGE_EXT = new Set(['.png', '.jpg', '.jpeg', '.bmp', '.gif', '.webp']); // 支持的图片后缀
function isImage(p) {
    return IMAGE_EXT.has(path.extname(p).toLowerCase());
} // 判断

// 可执行文件/脚本所在目录：打包成单文件后是 exe 目录，开发时是版本目录
function appDir() {
    if (process.pkg) return path.dirname(process.execPath); // pkg 打包
    if (process.isSEA) return path.dirname(process.execPath); // Node SEA 单文件
    return path.resolve(__dirname, '..'); // 开发模式：src 的上一级
}

// 内置 ffmpeg 的释放目录（单文件 exe 同级、固定名字，符合"释放路线"约束）
function runtimeDir() {
    const d = path.join(appDir(), 'XyxAscii_node_runtime'); // 唯一目录名
    fs.mkdirSync(d, {recursive: true}); // 不存在就建
    return d;
}

// 定位 ffmpeg：环境变量 → 释放目录 → exe 目录 → 常见目录 → PATH
function findFfmpeg() {
    const env = (process.env.XYX_FFMPEG || '').trim().replace(/^"|"$/g, ''); // 环境变量
    if (env && fs.existsSync(env)) return env; // 有效就用
    const exe = process.platform === 'win32' ? 'ffmpeg.exe' : 'ffmpeg'; // 平台后缀
    const cands = [path.join(runtimeDir(), exe), path.join(appDir(), exe),
        path.join(appDir(), 'ffmpeg', 'bin', exe), 'C:/ffmpeg/bin/ffmpeg.exe']; // 候选
    for (const c of cands) if (fs.existsSync(c)) return c; // 命中返回
    const r = spawnSync(process.platform === 'win32' ? 'where' : 'which', ['ffmpeg'], {
        encoding: 'utf8',
        windowsHide: true
    }); // 查 PATH
    const line = (r.stdout || '').split(/\r?\n/).find((s) => s.trim()); // 第一行
    return line ? line.trim() : ''; // 返回或空串
}

// 查同目录或 PATH 中的 ffplay/ffprobe
function findTool(name) {
    const ff = findFfmpeg(); // 先定位 ffmpeg
    if (ff) {
        const sib = path.join(path.dirname(ff), process.platform === 'win32' ? name + '.exe' : name); // 同目录
        if (fs.existsSync(sib)) return sib; // 命中
    }
    const r = spawnSync(process.platform === 'win32' ? 'where' : 'which', [name], {
        encoding: 'utf8',
        windowsHide: true
    }); // PATH
    const line = (r.stdout || '').split(/\r?\n/).find((s) => s.trim()); // 第一行
    return line ? line.trim() : ''; // 返回
}

// 运行子进程并收集输出（用于探测，不会挂住）
function run(cmd, args, timeout = 30000) {
    return new Promise((resolve) => {
        let out = '', err = '', done = false; // 累积输出
        const p = spawn(cmd, args, {windowsHide: true}); // 隐藏窗口
        const timer = setTimeout(() => {
            try {
                p.kill();
            } catch (e) { /* 忽略 */
            }
        }, timeout); // 超时强杀
        p.stdout.on('data', (d) => {
            out += d.toString();
        }); // 收集 stdout
        p.stderr.on('data', (d) => {
            err += d.toString();
        }); // 收集 stderr（ffmpeg 信息都在这里）
        p.on('error', (e) => {
            if (!done) {
                done = true;
                clearTimeout(timer);
                resolve({code: -1, out, err: String(e)});
            }
        }); // 启动失败
        p.on('close', (code) => {
            if (!done) {
                done = true;
                clearTimeout(timer);
                resolve({code, out, err});
            }
        }); // 结束
    });
}

// 探测视频/图片信息：优先 ffprobe，缺失时解析 ffmpeg -i
async function probeMedia(file) {
    const info = {width: 0, height: 0, duration: 0, hasAudio: false, error: ''}; // 结果
    const ffprobe = findTool('ffprobe'); // 找 ffprobe
    if (ffprobe) {
        const r = await run(ffprobe, ['-v', 'error', '-show_entries',
            'stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration',
            '-of', 'json', file], 25000); // JSON 输出
        if (r.code === 0) {
            try {
                const doc = JSON.parse(r.out || '{}'); // 解析
                let rot = 0; // 旋转角
                for (const s of doc.streams || []) { // 遍历流
                    if (s.codec_type === 'audio') info.hasAudio = true; // 音频
                    else if (s.codec_type === 'video' && !info.width) { // 第一条视频
                        info.width = s.width | 0;
                        info.height = s.height | 0; // 尺寸
                        if (s.duration) info.duration = parseFloat(s.duration) || 0; // 流时长
                        if (s.tags && s.tags.rotate) rot = parseInt(s.tags.rotate, 10) || 0; // 老式旋转
                        for (const sd of s.side_data_list || []) if (sd.rotation !== undefined) rot = Math.round(sd.rotation); // 新式旋转
                    }
                }
                if (doc.format && doc.format.duration) info.duration = parseFloat(doc.format.duration) || info.duration; // 容器时长
                if (info.width > 0 && rot % 180 !== 0) {
                    const t = info.width;
                    info.width = info.height;
                    info.height = t;
                } // 90/270 交换
                if (info.width > 0) return info; // 成功
            } catch (e) {
                info.error = String(e);
            } // 解析失败则继续用 ffmpeg
        }
    }
    const ff = findFfmpeg(); // 找 ffmpeg
    if (!ff) {
        info.error = '未找到 ffmpeg / ffprobe';
        return info;
    } // 没有工具
    const r = await run(ff, ['-hide_banner', '-nostdin', '-i', file], 25000); // 只读输入
    const text = (r.err || '') + (r.out || ''); // ffmpeg 信息在 stderr
    const dm = /Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)/.exec(text); // 时长
    if (dm) info.duration = (+dm[1]) * 3600 + (+dm[2]) * 60 + parseFloat(dm[3].replace(',', '.')); // 秒
    info.hasAudio = /Audio:/.test(text); // 音频
    for (const line of text.split(/\r?\n/)) { // 找视频流
        if (line.includes('Video:') && !line.includes('attached pic')) { // 跳过封面
            const sm = /(\d{2,5})x(\d{2,5})(?=[\s,\[(]|$)/.exec(line); // 分辨率
            if (sm) {
                info.width = +sm[1];
                info.height = +sm[2];
                break;
            } // 记录
        }
    }
    const rm = /rotation\s+of\s+(-?\d+(?:\.\d+)?)\s+degrees/.exec(text); // 旋转
    if (rm && Math.round(parseFloat(rm[1])) % 180 !== 0) {
        const t = info.width;
        info.width = info.height;
        info.height = t;
    } // 交换
    if (info.width <= 0) info.error = '文件中没有可用的视频流'; // 失败
    return info; // 返回
}

// 颜色保持色相地缩放到目标亮度；超过 255 时按比例压回（原项目 scaledColor 的 JS 版）
function scaleColor(r, g, b, targetY) {
    const y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255; // 当前亮度
    if (y < 1e-6) return [0, 0, 0]; // 纯黑直接返回
    const s = targetY / y; // 缩放系数
    let rr = r * s, gg = g * s, bb = b * s; // 三通道同倍
    const peak = Math.max(rr, gg, bb); // 最亮通道
    if (peak > 255) {
        const k = 255 / peak;
        rr *= k;
        gg *= k;
        bb *= k;
    } // 压回
    return [Math.max(0, Math.min(255, Math.round(rr))), Math.max(0, Math.min(255, Math.round(gg))), Math.max(0, Math.min(255, Math.round(bb)))]; // 取整
}

// 把 rows×cols 的 RGB 网格渲染成 (rows*8)×(cols*4) 的字符画（返回 RGB Buffer）
function renderASCII(rgb, cols, rows, fillBackground) {
    const out = Buffer.alloc(cols * CELL_W * rows * CELL_H * 3); // 输出位图
    const stride = cols * CELL_W * 3; // 每行字节数
    for (let cy = 0; cy < rows; cy++) { // 逐字符行
        for (let cx = 0; cx < cols; cx++) { // 逐字符列
            const si = (cy * cols + cx) * 3; // 源像素下标
            const r = rgb[si], g = rgb[si + 1], b = rgb[si + 2]; // 源颜色
            const y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255; // 亮度 0..1
            const lum = Math.max(0, Math.min(255, Math.round(y * 255))); // 量化
            const gi = LUT[lum]; // 梯度下标
            const cov = COVER[gi]; // 覆盖率
            const fgY = Math.min(1, y + 0.26); // 前景提亮
            const fg = scaleColor(r, g, b, fgY); // 前景色
            let bg = [0, 0, 0]; // 默认黑底
            if (fillBackground) { // 需要背景填充
                let bgY = (y - cov * fgY) / Math.max(1e-6, 1 - cov); // 反推背景亮度
                bgY = Math.max(0, Math.min(1, bgY)); // 夹紧
                bg = scaleColor(r, g, b, bgY); // 背景色
            }
            const alpha = ALPHA[gi]; // 字形透明度
            for (let py = 0; py < CELL_H; py++) { // 逐像素行
                const oy = (cy * CELL_H + py) * stride + cx * CELL_W * 3; // 目标行起点
                for (let px = 0; px < CELL_W; px++) { // 逐像素列
                    const a = alpha[py * CELL_W + px]; // 透明度
                    const o = oy + px * 3; // 目标像素
                    out[o] = Math.round(bg[0] + (fg[0] - bg[0]) * a); // 蓝? 这里是 R
                    out[o + 1] = Math.round(bg[1] + (fg[1] - bg[1]) * a); // G
                    out[o + 2] = Math.round(bg[2] + (fg[2] - bg[2]) * a); // B
                }
            }
        }
    }
    return out; // 返回 RGB 位图
}

// 把网格转成纯文本字符画
function textArt(rgb, cols, rows) {
    const lines = []; // 每行字符串
    for (let y = 0; y < rows; y++) { // 逐行
        let line = ''; // 当前行
        for (let x = 0; x < cols; x++) { // 逐列
            const i = (y * cols + x) * 3; // 下标
            const lum = Math.max(0, Math.min(255, Math.round((0.2126 * rgb[i] + 0.7152 * rgb[i + 1] + 0.0722 * rgb[i + 2])))); // 亮度
            line += RAMP[LUT[lum]]; // 映射字符
        }
        lines.push(line); // 收集
    }
    return lines.join('\n') + '\n'; // 拼接
}

// CRC32 表：PNG 每个块都需要校验
const CRC_TABLE = (() => {
    const t = new Int32Array(256);
    for (let n = 0; n < 256; n++) {
        let c = n;
        for (let k = 0; k < 8; k++) c = c & 1 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
        t[n] = c;
    }
    return t;
})(); // 生成表
function crc32(buf) {
    let c = -1;
    for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
    return (c ^ -1) >>> 0;
} // 计算 CRC

// 手写 PNG 编码器：不依赖任何第三方包，输出标准 8 位 RGB PNG
function pngEncode(width, height, rgb) {
    const sig = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]); // PNG 文件头
    const ihdr = Buffer.alloc(13); // IHDR 数据
    ihdr.writeUInt32BE(width, 0);
    ihdr.writeUInt32BE(height, 4); // 宽高
    ihdr[8] = 8;
    ihdr[9] = 2;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0; // 8 位、RGB、默认压缩/滤波/隔行
    const raw = Buffer.alloc((width * 3 + 1) * height); // 每行前加一个滤波类型字节
    for (let y = 0; y < height; y++) {
        raw[y * (width * 3 + 1)] = 0;
        rgb.copy(raw, y * (width * 3 + 1) + 1, y * width * 3, (y + 1) * width * 3);
    } // 复制像素
    const idat = zlib.deflateSync(raw, {level: 3}); // 压缩（级别 3 兼顾速度）
    const chunk = (type, data) => {
        const len = Buffer.alloc(4);
        len.writeUInt32BE(data.length, 0);
        const t = Buffer.from(type, 'ascii');
        const crc = Buffer.alloc(4);
        crc.writeUInt32BE(crc32(Buffer.concat([t, data])), 0);
        return Buffer.concat([len, t, data, crc]);
    }; // 组块
    return Buffer.concat([sig, chunk('IHDR', ihdr), chunk('IDAT', idat), chunk('IEND', Buffer.alloc(0))]); // 拼完整文件
}

// 生成不覆盖已有文件的输出路径：同名自动加 (1)(2)…（修复原项目会覆盖旧成果的问题）
function uniqueOutput(p) {
    if (!fs.existsSync(p)) return p; // 不存在直接用
    const ext = path.extname(p), base = p.slice(0, p.length - ext.length); // 拆名
    for (let i = 1; i < 10000; i++) {
        const c = `${base} (${i})${ext}`;
        if (!fs.existsSync(c)) return c;
    } // 找空位
    return `${base}-${Date.now()}${ext}`; // 极端情况用时间戳
}

// 质量参数：软编码用 CRF，硬件编码用码率，mpeg4 用 qscale
function qualityArgs(enc, q) {
    q = Math.max(0, Math.min(2, q | 0)); // 夹紧
    if (enc.startsWith('libx')) {
        const crf = enc === 'libx265' ? [20, 26, 30][q] : [18, 23, 28][q];
        return ['-preset', 'medium', '-crf', String(crf)];
    } // 软编码
    if (enc === 'mpeg4') return ['-q:v', ['2', '4', '6'][q]]; // 原生 mpeg4
    return ['-b:v', ['10M', '6M', '3M'][q]]; // 硬件
}

// 用一帧黑画面探测编码器是否可用
async function probeEncoder(ff, enc, w, h) {
    const r = await run(ff, ['-hide_banner', '-v', 'error', '-f', 'lavfi',
        '-i', `color=c=black:s=${Math.max(2, w)}x${Math.max(2, h)}:r=1:d=0.1`, '-frames:v', '1',
        '-c:v', enc, '-pix_fmt', 'yuv420p', '-f', 'null', '-'], 15000); // 编码到 null
    return {ok: r.code === 0, log: (r.err || '').trim().slice(-300)}; // 结果
}

// 编码器候选：硬件优先，最后一定回退 CPU / mpeg4
function encoderCandidates(pref, hevc) {
    pref = (pref || 'auto').toLowerCase(); // 归一化
    const p = hevc ? 'hevc_' : 'h264_'; // 前缀
    const out = []; // 结果
    if (pref !== 'cpu') {
        if (pref === 'auto' || pref === 'nvenc') out.push(p + 'nvenc');
        if (pref === 'auto' || pref === 'qsv') out.push(p + 'qsv');
        if (pref === 'auto' || pref === 'amf') out.push(p + 'amf');
    } // 硬件
    out.push(hevc ? 'libx265' : 'libx264'); // 软编码
    out.push('mpeg4'); // 最终兜底
    return [...new Set(out)]; // 去重
}

// 读取日志尾部
function tail(file, n = 400) {
    try {
        return fs.readFileSync(file, 'utf8').trim().slice(-n);
    } catch (e) {
        return '';
    }
} // 失败返回空

// 导出字符视频（修复版）：音频 apad 补帧、帧数校验、绝不覆盖、长视频超时自适应
async function exportVideo(cfg, onProgress = () => {
}, cancel = {value: false}) {
    const ff = cfg.ffmpeg || findFfmpeg(); // ffmpeg
    if (!ff) return {ok: false, message: '未找到 ffmpeg', frames: 0}; // 没工具
    if (!fs.existsSync(cfg.input)) return {ok: false, message: '输入视频不存在：' + cfg.input, frames: 0}; // 源缺失
    const info = await probeMedia(cfg.input); // 探测
    if (info.width <= 0) return {ok: false, message: '无法读取视频信息：' + info.error, frames: 0}; // 无视频流
    const cols = Math.max(MIN_COLS, Math.min(MAX_COLS, cfg.columns | 0)); // 列数
    const rows = cellRows(info.width, info.height, cols); // 行数
    const W = cols * CELL_W, H = rows * CELL_H; // 输出尺寸
    const fps = Math.max(MIN_FPS, Math.min(MAX_FPS, cfg.fps | 0)); // 帧率
    const frameBytes = cols * rows * 3; // 每帧字节
    const expected = info.duration > 0 ? Math.round(info.duration * fps) : 0; // 期望帧数
    const target = uniqueOutput(cfg.output); // 不覆盖
    const ext = cfg.mkv ? '.mkv' : '.mp4'; // 扩展名
    const temp = path.join(path.dirname(target), `.${path.basename(target, ext)}-ascii-${crypto.randomBytes(4).toString('hex')}${ext}`); // 临时文件
    const decLog = path.join(os.tmpdir(), `xyx-dec-${crypto.randomBytes(4).toString('hex')}.log`); // 解码日志
    const encLog = path.join(os.tmpdir(), `xyx-enc-${crypto.randomBytes(4).toString('hex')}.log`); // 编码日志
    const withAudio = !!(cfg.audio && info.hasAudio); // 是否带音频
    const attempts = []; // 失败记录
    for (const enc of encoderCandidates(cfg.encoder, cfg.hevc)) { // 逐个编码器
        if (cancel.value) return {ok: false, message: '已取消导出', frames: 0}; // 取消
        onProgress(0, Math.max(1, expected), `正在检测编码器 ${enc}`); // 提示
        if (!(await probeEncoder(ff, enc, W, H)).ok) {
            attempts.push(`${enc} 不可用`);
            continue;
        } // 探测失败
        onProgress(0, Math.max(1, expected), `使用 ${enc} 导出（${cols} 列 × ${rows} 行）`); // 提示
        const decArgs = ['-hide_banner', '-nostdin', '-v', 'error', '-i', cfg.input, '-map', '0:v:0', '-an',
            '-vf', `scale=${cols}:${rows}:flags=lanczos,fps=${fps}`, '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1']; // 解码
        const encArgs = ['-hide_banner', '-nostdin', '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'rgb24',
            '-s', `${W}x${H}`, '-r', String(fps), '-i', 'pipe:0']; // 编码输入
        if (withAudio) encArgs.push('-i', cfg.input, '-map', '0:v:0', '-map', '1:a:0?', '-c:a', 'aac', '-b:a', '192k', '-af', 'apad', '-shortest'); // 关键修复：apad 补长音频再按最短流结束
        else encArgs.push('-map', '0:v:0'); // 无音频
        encArgs.push('-c:v', enc, ...qualityArgs(enc, cfg.quality), '-pix_fmt', 'yuv420p'); // 编码器
        if (cfg.hevc && !cfg.mkv) encArgs.push('-tag:v', 'hvc1'); // HEVC 标签
        if (!cfg.mkv) encArgs.push('-movflags', '+faststart'); // 快速起播
        encArgs.push('-f', cfg.mkv ? 'matroska' : 'mp4', temp); // 输出
        const dec = spawn(ff, decArgs, {windowsHide: true}); // 启动解码
        const encp = spawn(ff, encArgs, {windowsHide: true}); // 启动编码
        const dfd = fs.openSync(decLog, 'w');
        const efd = fs.openSync(encLog, 'w'); // 日志文件
        dec.stderr.on('data', (d) => fs.writeSync(dfd, d)); // 写解码日志
        encp.stderr.on('data', (d) => fs.writeSync(efd, d)); // 写编码日志
        let frames = 0; // 已写帧数
        let acc = Buffer.alloc(0); // 累积缓冲
        let lastReport = 0; // 上次进度时间
        const decDone = new Promise((res) => dec.on('close', res)); // 解码结束
        try {
            await new Promise((resolve, reject) => { // 读帧主循环
                dec.stdout.on('data', (chunk) => { // 收到数据
                    if (cancel.value) {
                        reject(new Error('已取消导出'));
                        return;
                    } // 取消
                    acc = acc.length ? Buffer.concat([acc, chunk]) : chunk; // 拼接
                    while (acc.length >= frameBytes) { // 够一帧就处理
                        const frame = acc.subarray(0, frameBytes); // 取一帧
                        acc = acc.subarray(frameBytes); // 剩余
                        const art = renderASCII(frame, cols, rows, cfg.fill); // 渲染
                        const okWrite = encp.stdin.write(art); // 写入编码器（返回 false 时需要等待 drain）
                        frames++; // 计数
                        if (!okWrite) {
                            dec.stdout.pause();
                            encp.stdin.once('drain', () => dec.stdout.resume());
                        } // 背压
                        const now = Date.now(); // 当前时间
                        if (now - lastReport > 400) {
                            onProgress(frames, Math.max(1, expected || frames), `正在渲染第 ${frames} 帧`);
                            lastReport = now;
                        } // 进度
                    }
                });
                dec.stdout.on('end', resolve); // 解码流结束
                dec.stdout.on('error', reject); // 读错误
                dec.on('error', reject); // 启动错误
                dec.on('close', () => setTimeout(resolve, 50)); // 兜底
            });
            encp.stdin.end(); // 通知编码器结束
            await decDone; // 等解码退出
            if (dec.exitCode !== 0) throw new Error('视频解码失败：' + tail(decLog)); // 解码失败
            const waitMs = Math.max(120000, Math.min(7200000, (frames / Math.max(1, fps)) * 6000 + 60000)); // 编码超时预算
            const code = await Promise.race([new Promise((res) => encp.on('close', res)), new Promise((res) => setTimeout(() => res(-999), waitMs))]); // 等待编码
            if (code === -999) throw new Error('等待编码器完成超时'); // 超时
            if (code !== 0) throw new Error('视频编码失败：' + tail(encLog)); // 编码失败
            if (!fs.existsSync(temp) || fs.statSync(temp).size < 1024) throw new Error('编码器没有生成有效文件'); // 输出无效
            if (expected > 0 && frames < expected * 0.98) throw new Error(`画面只导出了 ${frames}/${expected} 帧，已中止，避免假报完成`); // 关键校验
            fs.renameSync(temp, target); // 原子改名
            onProgress(Math.max(frames, expected), Math.max(frames, expected), `导出完成，共 ${frames} 帧`); // 完成
            return {ok: true, message: `导出成功：${target}（${enc}，${frames} 帧）`, frames, encoder: enc}; // 成功
        } catch (e) { // 失败
            attempts.push(`${enc} 失败：${e.message}`); // 记录
            try {
                dec.kill();
            } catch (x) { /* 忽略 */
            } // 杀解码
            try {
                encp.kill();
            } catch (x) { /* 忽略 */
            } // 杀编码
            try {
                if (fs.existsSync(temp)) fs.unlinkSync(temp);
            } catch (x) { /* 忽略 */
            } // 删半成品
            if (cancel.value) return {ok: false, message: '已取消导出', frames: 0}; // 取消
        } finally { // 收尾
            try {
                fs.closeSync(dfd);
            } catch (x) { /* 忽略 */
            } // 关日志
            try {
                fs.closeSync(efd);
            } catch (x) { /* 忽略 */
            } // 关日志
            try {
                fs.unlinkSync(decLog);
            } catch (x) { /* 忽略 */
            } // 删日志
            try {
                fs.unlinkSync(encLog);
            } catch (x) { /* 忽略 */
            } // 删日志
        }
    }
    return {ok: false, message: '所有编码器均失败：\n' + attempts.join('\n'), frames: 0}; // 全部失败
}

// 解码一帧并缩放到网格（静态图片/截图用）
async function decodeGrid(file, cols, rows, seek = 0) {
    const ff = findFfmpeg(); // ffmpeg
    if (!ff) throw new Error('未找到 ffmpeg'); // 必须
    const args = ['-hide_banner', '-nostdin', '-v', 'error']; // 基础
    if (seek > 0) args.push('-ss', seek.toFixed(3)); // 跳转
    args.push('-i', file, '-map', '0:v:0', '-frames:v', '1', '-vf', `scale=${cols}:${rows}:flags=lanczos`,
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'); // 一帧
    const r = await new Promise((resolve) => {
        const p = spawn(ff, args, {windowsHide: true});
        const bufs = [];
        let err = '';
        p.stdout.on('data', (d) => bufs.push(d));
        p.stderr.on('data', (d) => {
            err += d;
        });
        p.on('close', (code) => resolve({code, buf: Buffer.concat(bufs), err}));
    }); // 收集
    const need = cols * rows * 3; // 需要字节
    if (r.code !== 0 || r.buf.length < need) throw new Error((r.err || '解码失败').trim().slice(-300)); // 失败
    return r.buf.subarray(0, need); // 返回
}

module.exports = {
    CELL_W, CELL_H, MIN_COLS, MAX_COLS, MIN_FPS, MAX_FPS,
    appDir, runtimeDir, findFfmpeg, findTool, probeMedia, cellRows, isImage,
    renderASCII, textArt, pngEncode, uniqueOutput, encoderCandidates, probeEncoder,
    exportVideo, decodeGrid, RAMP, COVER, LUT
}; // 导出接口
