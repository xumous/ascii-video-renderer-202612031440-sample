// 徐某 ASCII 视频工坊 · Node 网页版服务端（零第三方依赖）
// 职责：静态页面、文件上传、视频探测、字符画帧流、音频流、导出任务管理。
// 端口固定 18763，绑定 0.0.0.0，方便手机/局域网访问；单文件 exe 运行时自动打开浏览器。
'use strict'; // 严格模式

const http = require('http'); // 内置 HTTP 服务器
const fs = require('fs'); // 文件系统
const path = require('path'); // 路径
const url = require('url'); // URL 解析
const {spawn} = require('child_process'); // 启动 ffmpeg/浏览器
const core = require('./xyx_core'); // 核心引擎

const PORT = Number(process.env.XYX_PORT || 18764); // 端口可通过环境变量覆盖（Vue 版固定 18764，避免与 JS 版冲突）
const HOST = '0.0.0.0'; // 绑定所有网卡（需求：0.0.0.0 + 不常用端口）
const ROOT = path.resolve(__dirname, '..'); // 版本根目录
const PUBLIC = path.join(ROOT, 'public-vue'); // 静态资源目录（Vue 版专用）
const UPLOADS = path.join(ROOT, 'uploads'); // 上传目录
fs.mkdirSync(UPLOADS, {recursive: true}); // 确保存在

const jobs = new Map(); // 导出任务：id -> {progress,total,message,done,ok,frames}

// MIME 表：静态资源与媒体
const MIME = {
    '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
    '.css': 'text/css; charset=utf-8', '.json': 'application/json; charset=utf-8',
    '.png': 'image/png', '.ico': 'image/x-icon', '.mp4': 'video/mp4', '.mkv': 'video/x-matroska',
    '.webm': 'video/webm', '.mp3': 'audio/mpeg', '.wav': 'audio/wav', '.txt': 'text/plain; charset=utf-8'
};

// 统一的 JSON 响应
function json(res, code, obj) {
    const body = Buffer.from(JSON.stringify(obj), 'utf8'); // 序列化
    res.writeHead(code, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': body.length,
        'Cache-Control': 'no-store'
    }); // 头
    res.end(body); // 发送
}

// 读取请求体（限制 20MB，用于导出参数；上传走独立流式接口）
function readBody(req, limit = 20 * 1024 * 1024) {
    return new Promise((resolve, reject) => {
        const chunks = [];
        let size = 0; // 累积
        req.on('data', (d) => {
            size += d.length;
            if (size > limit) {
                reject(new Error('请求体过大'));
                req.destroy();
            } else chunks.push(d);
        }); // 收集
        req.on('end', () => resolve(Buffer.concat(chunks))); // 完成
        req.on('error', reject); // 错误
    });
}

// 安全拼接静态路径，防止 ../ 穿越
function safeJoin(base, rel) {
    const p = path.normalize(path.join(base, rel)); // 规范化
    return p.startsWith(base) ? p : null; // 越界返回 null
}

// 列出目录下可播放的媒体文件，供网页端"浏览本机"使用
function listMedia(dir) {
    const out = []; // 结果
    try {
        for (const name of fs.readdirSync(dir)) { // 遍历
            const full = path.join(dir, name); // 全路径
            try {
                const st = fs.statSync(full); // 状态
                if (st.isDirectory()) continue; // 只要文件
                if (!/\.(mp4|mkv|avi|mov|webm|flv|ts|m4v|gif|png|jpg|jpeg|bmp|webp)$/i.test(name)) continue; // 过滤媒体
                out.push({name, path: full, size: st.size}); // 记录
            } catch (e) { /* 跳过无权限文件 */
            }
        }
    } catch (e) { /* 目录不存在 */
    }
    return out.slice(0, 500); // 限制数量
}

// 静默启动子进程
function quietSpawn(cmd, args, opts = {}) {
    const p = spawn(cmd, args, {windowsHide: true, ...opts}); // 隐藏窗口
    p.on('error', () => { /* 忽略 */
    }); // 防止未处理异常
    return p; // 返回
}

// 流式字符画帧：每帧 = 4 字节大端长度 + PNG 数据
function streamFrames(req, res, q) {
    const file = q.get('path') || ''; // 源文件
    if (!file || !fs.existsSync(file)) {
        json(res, 400, {error: '文件不存在'});
        return;
    } // 校验
    const cols = Math.max(core.MIN_COLS, Math.min(core.MAX_COLS, parseInt(q.get('cols') || '300', 10))); // 列数
    const fps = Math.max(core.MIN_FPS, Math.min(core.MAX_FPS, parseInt(q.get('fps') || '24', 10))); // 帧率
    const fill = q.get('fill') !== '0'; // 背景填充
    const t = Math.max(0, parseFloat(q.get('t') || '0')); // 起始秒
    const ff = core.findFfmpeg(); // ffmpeg
    if (!ff) {
        json(res, 500, {error: '未找到 ffmpeg'});
        return;
    } // 必须
    core.probeMedia(file).then((info) => { // 先探测尺寸
        if (info.width <= 0) {
            json(res, 400, {error: info.error || '无法读取视频'});
            return;
        } // 失败
        const rows = core.cellRows(info.width, info.height, cols); // 行数
        res.writeHead(200, {
            'Content-Type': 'application/octet-stream',
            'Cache-Control': 'no-store',
            'X-Cols': String(cols),
            'X-Rows': String(rows),
            'X-Duration': String(info.duration)
        }); // 响应头
        const args = ['-hide_banner', '-nostdin', '-v', 'error', '-re']; // 基础：-re 让 ffmpeg 按真实时间输出，音画同步且不会一次灌满
        if (t > 0) args.push('-ss', t.toFixed(3)); // 跳转
        args.push('-i', file, '-map', '0:v:0', '-an', '-vf', `scale=${cols}:${rows}:flags=bilinear,fps=${fps}`, '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'); // 原始帧
        const p = quietSpawn(ff, args); // 启动
        let acc = Buffer.alloc(0); // 缓冲
        const need = cols * rows * 3; // 帧字节
        let stopped = false; // 客户端是否断开
        res.on('close', () => {
            if (!res.writableEnded) {
                stopped = true;
                try {
                    p.kill();
                } catch (e) { /* 忽略 */
                }
            }
        }); // 客户端关闭响应时立即停止解码
        p.stdout.on('data', (chunk) => { // 收到数据
            if (stopped) return; // 已断开
            acc = acc.length ? Buffer.concat([acc, chunk]) : chunk; // 拼接
            while (acc.length >= need) { // 够一帧
                const frame = acc.subarray(0, need);
                acc = acc.subarray(need); // 取帧
                const png = core.pngEncode(cols * core.CELL_W, rows * core.CELL_H, core.renderASCII(frame, cols, rows, fill)); // 渲染 + 编码
                const head = Buffer.alloc(4);
                head.writeUInt32BE(png.length, 0); // 长度头
                if (!res.write(Buffer.concat([head, png]))) {
                    p.stdout.pause();
                    res.once('drain', () => p.stdout.resume());
                } // 背压
            }
        });
        p.on('close', () => {
            if (!stopped) res.end();
        }); // 正常结束
        p.stderr.on('data', () => { /* 丢弃错误输出，避免管道写满 */
        });
    }).catch((e) => json(res, 500, {error: String(e)})); // 异常
}

// 单帧 PNG（导出当前画面用）
async function frameOnce(res, q) {
    const file = q.get('path') || ''; // 源
    if (!file || !fs.existsSync(file)) {
        json(res, 400, {error: '文件不存在'});
        return;
    } // 校验
    const cols = Math.max(core.MIN_COLS, Math.min(core.MAX_COLS, parseInt(q.get('cols') || '300', 10))); // 列数
    const fill = q.get('fill') !== '0'; // 背景
    const t = Math.max(0, parseFloat(q.get('t') || '0')); // 时间
    try {
        const info = await core.probeMedia(file); // 尺寸
        const rows = core.cellRows(info.width, info.height, cols); // 行数
        const rgb = await core.decodeGrid(file, cols, rows, t); // 解码
        const png = core.pngEncode(cols * core.CELL_W, rows * core.CELL_H, core.renderASCII(rgb, cols, rows, fill)); // 渲染
        res.writeHead(200, {'Content-Type': 'image/png', 'Content-Length': png.length, 'Cache-Control': 'no-store'}); // 头
        res.end(png); // 发送
    } catch (e) {
        json(res, 500, {error: String(e.message || e)});
    } // 失败
}

// 文本字符画（导出 TXT 用）
async function textOnce(res, q) {
    const file = q.get('path') || ''; // 源
    if (!file || !fs.existsSync(file)) {
        json(res, 400, {error: '文件不存在'});
        return;
    } // 校验
    const cols = Math.max(core.MIN_COLS, Math.min(core.MAX_COLS, parseInt(q.get('cols') || '300', 10))); // 列数
    const t = Math.max(0, parseFloat(q.get('t') || '0')); // 时间
    try {
        const info = await core.probeMedia(file); // 尺寸
        const rows = core.cellRows(info.width, info.height, cols); // 行数
        const rgb = await core.decodeGrid(file, cols, rows, t); // 解码
        const text = core.textArt(rgb, cols, rows); // 文本
        res.writeHead(200, {'Content-Type': 'text/plain; charset=utf-8'}); // 头
        res.end(text); // 发送
    } catch (e) {
        json(res, 500, {error: String(e.message || e)});
    } // 失败
}

// 音频流：支持 Range，浏览器 <audio> 拖动进度必需
function audioStream(req, res, q) {
    const file = q.get('path') || ''; // 源
    if (!file || !fs.existsSync(file)) {
        json(res, 404, {error: '文件不存在'});
        return;
    } // 校验
    const st = fs.statSync(file); // 大小
    const range = req.headers.range; // Range 头
    const type = MIME[path.extname(file).toLowerCase()] || 'application/octet-stream'; // 类型
    if (range) { // 分片
        const m = /bytes=(\d*)-(\d*)/.exec(range); // 解析
        let start = m && m[1] ? parseInt(m[1], 10) : 0; // 起点
        let end = m && m[2] ? parseInt(m[2], 10) : st.size - 1; // 终点
        start = Math.max(0, start);
        end = Math.min(st.size - 1, end); // 夹紧
        res.writeHead(206, {
            'Content-Type': type,
            'Content-Range': `bytes ${start}-${end}/${st.size}`,
            'Accept-Ranges': 'bytes',
            'Content-Length': end - start + 1
        }); // 206
        fs.createReadStream(file, {start, end}).pipe(res); // 发送
    } else { // 整文件
        res.writeHead(200, {'Content-Type': type, 'Accept-Ranges': 'bytes', 'Content-Length': st.size}); // 200
        fs.createReadStream(file).pipe(res); // 发送
    }
}

// 上传：请求体直接落盘，支持大文件
function upload(req, res, q) {
    const name = (q.get('name') || 'video.mp4').replace(/[\\/:*?"<>|]/g, '_'); // 清洗文件名
    const dest = path.join(UPLOADS, `${Date.now()}-${name}`); // 防重名
    const ws = fs.createWriteStream(dest); // 写流
    req.pipe(ws); // 边收边写
    ws.on('finish', () => json(res, 200, {path: dest, name})); // 完成返回路径
    ws.on('error', (e) => json(res, 500, {error: String(e)})); // 失败
}

// 启动导出任务，进度存内存供轮询
async function startExport(req, res) {
    try {
        const body = JSON.parse((await readBody(req)).toString('utf8')); // 参数
        const id = Math.random().toString(36).slice(2, 10); // 任务 id
        jobs.set(id, {progress: 0, total: 1, message: '准备导出', done: false, ok: false, frames: 0}); // 初始状态
        const cfg = {
            input: body.path, output: body.output, columns: body.cols || 300, fps: body.fps || 24,
            encoder: body.encoder || 'auto', hevc: !!body.hevc, quality: body.quality == null ? 1 : body.quality,
            fill: body.fill !== false, mkv: !!body.mkv, audio: body.audio !== false, ffmpeg: core.findFfmpeg()
        }; // 配置
        if (!cfg.output) cfg.output = path.join(path.dirname(cfg.input), path.basename(cfg.input, path.extname(cfg.input)) + '_ascii.mp4'); // 默认输出
        const cancel = {value: false}; // 取消标志
        jobs.get(id).cancel = cancel; // 挂到任务上
        res.writeHead(200, {'Content-Type': 'application/json'}); // 立即返回
        res.end(JSON.stringify({id, output: cfg.output})); // 前端随后轮询
        core.exportVideo(cfg, (cur, total, msg) => {
            const j = jobs.get(id);
            if (j) {
                j.progress = cur;
                j.total = total;
                j.message = msg;
            }
        }, cancel) // 执行
            .then((r) => {
                const j = jobs.get(id);
                if (j) {
                    j.done = true;
                    j.ok = r.ok;
                    j.message = r.message;
                    j.frames = r.frames;
                    j.output = r.ok ? r.message.match(/：(.+)（/)?.[1] || cfg.output : '';
                }
            }) // 记录结果
            .catch((e) => {
                const j = jobs.get(id);
                if (j) {
                    j.done = true;
                    j.ok = false;
                    j.message = String(e);
                }
            }); // 异常
    } catch (e) {
        json(res, 400, {error: String(e)});
    } // 参数错误
}

// 静态文件
function staticFile(req, res, pathname) {
    let rel = pathname === '/' ? '/index.html' : pathname; // 默认首页
    const file = safeJoin(PUBLIC, rel); // 安全路径
    if (!file || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
        res.writeHead(404);
        res.end('Not Found');
        return;
    } // 404
    const body = fs.readFileSync(file); // 读文件（页面很小，直接读）
    res.writeHead(200, {
        'Content-Type': MIME[path.extname(file).toLowerCase()] || 'application/octet-stream',
        'Content-Length': body.length
    }); // 头
    res.end(body); // 发送
}

// 主服务器
const server = http.createServer(async (req, res) => { // 请求入口
    const u = url.parse(req.url, true); // 解析 URL
    const q = new URLSearchParams(u.query); // 查询参数（统一用 URLSearchParams，取值更安全）
    const p = u.pathname; // 路径
    try {
        if (p === '/api/health') return json(res, 200, {
            ok: true,
            version: '1.0',
            sign: '徐某',
            ffmpeg: core.findFfmpeg(),
            ffplay: core.findTool('ffplay'),
            port: PORT
        }); // 健康检查
        if (p === '/api/list') return json(res, 200, {files: listMedia(q.get('dir') || process.cwd())}); // 目录浏览
        if (p === '/api/probe') {
            const info = await core.probeMedia(q.path || '');
            return json(res, 200, info);
        } // 探测
        if (p === '/api/stream') return streamFrames(req, res, q); // 帧流
        if (p === '/api/frame') return await frameOnce(res, q); // 单帧
        if (p === '/api/text') return await textOnce(res, q); // 文本
        if (p === '/api/audio') return audioStream(req, res, q); // 音频
        if (p === '/api/upload' && req.method === 'POST') return upload(req, res, q); // 上传
        if (p === '/api/export' && req.method === 'POST') return await startExport(req, res); // 导出
        if (p.startsWith('/api/export/')) {
            const id = p.split('/').pop();
            const j = jobs.get(id);
            return j ? json(res, 200, j) : json(res, 404, {error: '任务不存在'});
        } // 查询进度
        if (p.startsWith('/api/cancel/')) {
            const j = jobs.get(p.split('/').pop());
            if (j && j.cancel) j.cancel.value = true;
            return json(res, 200, {ok: true});
        } // 取消
        return staticFile(req, res, p); // 静态资源
    } catch (e) {
        return json(res, 500, {error: String(e.message || e)});
    } // 兜底
});

// 打开系统默认浏览器（仅桌面环境；失败不影响服务）
function openBrowser() {
    const target = `http://127.0.0.1:${PORT}/`; // 本机地址
    try {
        if (process.platform === 'win32') quietSpawn('cmd', ['/c', 'start', '', target]); // Windows
        else if (process.platform === 'darwin') quietSpawn('open', [target]); // macOS
        else quietSpawn('xdg-open', [target]); // Linux
    } catch (e) { /* 无桌面环境时忽略 */
    }
}

// 启动
server.listen(PORT, HOST, () => { // 监听
    console.log(`徐某 ASCII 视频工坊（Node + Vue 网页版）已启动：http://${HOST}:${PORT}/`); // 控制台提示
    console.log('ffmpeg =', core.findFfmpeg() || '未找到'); // 显示工具
    if (!process.argv.includes('--no-browser')) openBrowser(); // 自动开浏览器
});
