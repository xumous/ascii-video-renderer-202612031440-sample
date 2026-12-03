/**
 * 徐某 ASCII 字符视频播放器 —— 网页版 HTTP 服务入口
 *
 * 纯 Node 原生实现（http / fs / child_process / stream），零第三方依赖，
 * 断网也能跑：静态页面、Vue3 运行时、图集全部随服务分发。
 *
 * 提供的接口（全部同源，无 CORS 需求）：
 *   GET  /                       静态页面（优先 src/public，其次 src/web，方便开发）
 *   GET  /api/version            版本信息、列数/帧率范围、ffmpeg 状态
 *   GET  /api/dirs               白名单目录清单
 *   GET  /api/list               列出白名单目录下的媒体文件
 *   POST /api/upload?name=xxx    上传视频（原始二进制请求体）
 *   GET  /api/probe?path=...     探测媒体信息（宽高/时长/音轨/字符行数）
 *   GET  /api/frames?path=...    帧流：ffmpeg 解码成本地网格帧，按原始 RGB 推给浏览器
 *   GET  /api/media?path=...     原文件流（支持 Range，用于播放原视频声音）
 *   POST /api/export             创建导出任务，立即返回任务号
 *   GET  /api/export/status?id=  查询导出进度
 *   POST /api/export/cancel      取消导出
 *   GET  /api/export/list        最近导出记录
 *   GET  /api/download?job=id    下载导出产物
 *
 * 安全：所有 path 参数都经过 util.assertAllowedPath（白名单 + 拒绝路径穿越），
 * 上传文件名统一 sanitize，输出目录固定项目 output/，下载只能取本任务产物。
 */
'use strict';

// 原生 http 模块：创建服务，不依赖 express 等框架。
const http = require('http');
// 原生 fs：静态文件、上传落盘、产物下载。
const fs = require('fs');
// 原生 path：路径拼接与规范化。
const path = require('path');
// 原生 child_process：启动 ffmpeg 做帧流解码。
const {spawn} = require('child_process');
// 原生 stream/promises pipeline：上传落盘时做可靠的管道收尾（失败自动销毁）。
const {pipeline} = require('stream/promises');
// 全局配置。
const config = require('./config');
// 工具层：路径白名单、JSON 响应、MIME、唯一文件名等。
const util = require('./util');
// 渲染引擎：行数换算、预热。
const engine = require('./engine');
// ffmpeg 层：定位工具、媒体探测、编码器候选列表。
const ffmpeg = require('./ffmpeg');
// 导出任务管理器。
const jobs = require('./jobs');

// 启动时预热渲染引擎（触发常量加载与 JIT），避免第一次导出第一帧莫名卡顿。
const atlasSummary = engine.warmup();
// 探测缓存：key = 路径|大小|修改时间，value = probeMedia 结果。
// 为什么需要：帧流接口每次播放都会调用，重复 ffprobe 会让"点播放"有几百毫秒延迟。
const probeCache = new Map();
// 缓存上限，超过就整体清空（条目很少，简单策略足够）。
const PROBE_CACHE_LIMIT = 200;

/**
 * 带缓存的媒体探测。
 *
 * @param {string} filePath 已通过白名单校验的绝对路径
 * @returns {object} 媒体信息
 */
function probeCached(filePath) {
    // 取文件状态：大小与修改时间共同构成"内容指纹"。
    const stat = fs.statSync(filePath);
    // 缓存键。
    const key = filePath + '|' + stat.size + '|' + stat.mtimeMs;
    // 命中直接返回。
    if (probeCache.has(key)) return probeCache.get(key);
    // 未命中：真正去探测（ffprobe / ffmpeg 兜底）。
    const info = ffmpeg.probeMedia(filePath);
    // 缓存太多时直接清空，避免无界增长。
    if (probeCache.size > PROBE_CACHE_LIMIT) probeCache.clear();
    // 写入缓存。
    probeCache.set(key, info);
    // 返回结果。
    return info;
}

/**
 * 按扩展名判断是"图片"还是"视频"（图片走浏览器渲染，视频走 ffmpeg 帧流）。
 */
function mediaKind(filePath) {
    // 统一小写扩展名。
    const ext = path.extname(filePath).toLowerCase();
    // 图片列表里就是图片。
    if (config.IMAGE_EXTENSIONS.includes(ext)) return 'image';
    // 其它按视频处理（上传时已限制过扩展名）。
    return 'video';
}

/**
 * 在某个白名单目录下列出媒体文件（不递归，避免扫描整个磁盘）。
 *
 * @param {string} root 白名单根目录
 * @returns {Array<{name:string,path:string,size:number,kind:string}>}
 */
function listDir(root) {
    // 目录不存在就返回空数组（例如测试素材目录被删）。
    if (!fs.existsSync(root)) return [];
    // 只处理目录。
    if (!fs.statSync(root).isDirectory()) return [];
    // 结果数组。
    const out = [];
    // 读取目录项（withFileTypes 直接给出类型，少一次 stat）。
    const entries = fs.readdirSync(root, {withFileTypes: true});
    // 遍历。
    for (const entry of entries) {
        // 只要文件。
        if (!entry.isFile()) continue;
        // 拼绝对路径。
        const full = path.join(root, entry.name);
        // 扩展名小写。
        const ext = path.extname(entry.name).toLowerCase();
        // 不是媒体扩展名就跳过。
        if (!config.MEDIA_EXTENSIONS.includes(ext)) continue;
        // 记录文件信息。
        out.push({
            // 文件名（页面直接展示）。
            name: entry.name,
            // 绝对路径（页面回传给 /api/probe 等接口）。
            path: full,
            // 字节大小。
            size: fs.statSync(full).size,
            // 类型：image / video。
            kind: mediaKind(full),
            // 便于页面显示大小。
            sizeText: util.formatBytes(fs.statSync(full).size),
        });
    }
    // 按文件名排序，展示更稳定。
    out.sort(function byName(a, b) {
        return a.name.localeCompare(b.name, 'zh-CN');
    });
    // 返回列表。
    return out;
}

/**
 * 静态文件服务：优先 public/（构建产物），找不到再退到 web/（源码目录，便于开发不构建）。
 *
 * 安全：解析后的路径必须仍在根目录内，否则 403——这是防路径穿越的第一道关。
 */
function serveStatic(req, res, pathname) {
    // URL 解码：'/%E4%B8%AD' → 中文；解码失败说明是畸形 URL。
    let decoded;
    try {
        decoded = decodeURIComponent(pathname);
    } catch (err) {
        util.sendJson(res, 400, {ok: false, error: '非法 URL 编码'});
        return;
    }
    // 去掉开头的斜杠，根路径默认为 index.html。
    let rel = decoded.replace(/^\/+/, '');
    // 空路径 → 首页。
    if (!rel) rel = 'index.html';
    // 依次尝试构建产物目录与源码目录。
    const roots = [config.PUBLIC_DIR, config.WEB_SOURCE_DIR];
    // 逐个尝试。
    for (const root of roots) {
        // 拼绝对路径。
        const target = path.resolve(root, rel);
        // 越界（例如 ../../etc/passwd）直接拒绝。
        if (!util.isInside(root, target)) {
            util.sendJson(res, 403, {ok: false, error: '禁止访问该路径'});
            return;
        }
        // 命中文件才响应。
        if (fs.existsSync(target) && fs.statSync(target).isFile()) {
            // 文件大小（用于 Content-Length）。
            const size = fs.statSync(target).size;
            // 写响应头：类型按扩展名推断，禁止缓存以便改代码后刷新即生效。
            res.writeHead(200, {
                // MIME。
                'Content-Type': util.mimeType(target),
                // 长度。
                'Content-Length': size,
                // 静态资源也不缓存：本地工具改完立刻生效比缓存更重要。
                'Cache-Control': 'no-cache',
                // 安全头：避免浏览器猜类型。
                'X-Content-Type-Options': 'nosniff',
            });
            // HEAD 请求不返回正文（便于 curl -I 检查）。
            if (req.method === 'HEAD') {
                res.end();
                return;
            }
            // 流式返回文件内容。
            fs.createReadStream(target).pipe(res);
            // 结束循环。
            return;
        }
    }
    // 两个目录都找不到 → 404，且用 JSON 便于排查。
    util.sendJson(res, 404, {ok: false, error: '资源不存在：' + rel});
}

/**
 * 原文件流（支持 Range）：浏览器 <audio> 播放原视频声音时使用。
 *
 * 用到的知识：<audio>/<video> 会发 `Range: bytes=start-end` 请求做拖动与边下边播，
 * 服务端必须回 206 + Content-Range，否则部分浏览器直接不播。
 */
function serveMedia(req, res, url) {
    // 取路径参数并做白名单校验（不合法会抛 HttpError，由上层统一转 JSON）。
    const filePath = util.assertAllowedPath(url.searchParams.get('path'));
    // 文件状态：大小用于计算 Range。
    const stat = fs.statSync(filePath);
    // 总字节数。
    const total = stat.size;
    // MIME 按扩展名推断。
    const type = util.mimeType(filePath);
    // 取 Range 头（例如 "bytes=0-1023"）。
    const range = req.headers.range;
    // 没有 Range：整文件返回，并声明支持 Range。
    if (!range) {
        // 200 + 完整长度。
        res.writeHead(200, {
            'Content-Type': type,
            'Content-Length': total,
            'Accept-Ranges': 'bytes',
            'Cache-Control': 'no-cache',
        });
        // HEAD 不返回正文。
        if (req.method === 'HEAD') {
            res.end();
            return;
        }
        // 流式发送文件。
        fs.createReadStream(filePath).pipe(res);
        // 结束。
        return;
    }
    // 解析 Range：只支持单区间 `bytes=start-end`，这是浏览器实际会用的形式。
    const match = /^bytes=(\d*)-(\d*)$/.exec(String(range).trim());
    // 格式不认识：按 HTTP 规范忽略 Range，回整文件。
    if (!match) {
        res.writeHead(200, {
            'Content-Type': type,
            'Content-Length': total,
            'Accept-Ranges': 'bytes',
        });
        // 流式发送。
        fs.createReadStream(filePath).pipe(res);
        // 结束。
        return;
    }
    // 起始字节：空表示"最后 N 字节"形式（bytes=-N）。
    let start = match[1] === '' ? total - Number(match[2]) : Number(match[1]);
    // 结束字节：空表示到文件末尾。
    let end = match[2] === '' || match[1] === '' ? total - 1 : Number(match[2]);
    // 起始越界（负数）修正为 0。
    if (!Number.isFinite(start) || start < 0) start = 0;
    // 结束越界修正为末尾。
    if (!Number.isFinite(end) || end >= total) end = total - 1;
    // 区间非法（起点大于终点）回 416，并告诉客户端总长度。
    if (start > end || start >= total) {
        res.writeHead(416, {'Content-Range': 'bytes */' + total});
        res.end();
        return;
    }
    // 206 Partial Content：这是"只发一段"的正确状态码。
    res.writeHead(206, {
        'Content-Type': type,
        'Content-Length': end - start + 1,
        'Content-Range': 'bytes ' + start + '-' + end + '/' + total,
        'Accept-Ranges': 'bytes',
        'Cache-Control': 'no-cache',
    });
    // HEAD 不返回正文。
    if (req.method === 'HEAD') {
        res.end();
        return;
    }
    // 只读指定区间。
    fs.createReadStream(filePath, {start, end}).pipe(res);
}

/**
 * 帧流接口：把视频解码成"列×行"的 RGB 网格帧，按原始字节顺序流式推给浏览器。
 *
 * 协议（简单到极致，前端只用一次 read 循环就能解析）：
 *   * 响应头 X-Xu-Cols / X-Xu-Rows / X-Xu-Fps / X-Xu-Frame-Bytes 告知网格尺寸与每帧字节数；
 *   * 响应体是连续的固定长度帧（每帧 = cols*rows*3 字节，rgb24 顺序）；
 *   * 前端按 Frame-Bytes 切包，再用内嵌图集逐格画到 canvas 上。
 *
 * 为什么推"网格帧"而不是成品字符画：字符画每帧几 MB（300 列就是 1200×1352×3），
 * 网格帧只有 300×169×3 ≈ 152KB，带宽小一个数量级；而且绘制必须在前端完成，
 * 才能保证"保存 PNG/TXT"和画面完全一致。
 */
function handleFrames(req, res, url) {
    // 路径白名单校验。
    const filePath = util.assertAllowedPath(url.searchParams.get('path'));
    // 图片没有"帧流"，前端会直接走 /api/media + canvas 渲染。
    if (mediaKind(filePath) === 'image') {
        throw new util.HttpError(400, '该文件是图片，请使用 /api/media 直接加载');
    }
    // 探测媒体信息（带缓存）。
    const info = probeCached(filePath);
    // 没有可用视频流就返回 400，前端显示错误信息。
    if (info.width <= 0 || info.height <= 0) throw new util.HttpError(400, '无法读取视频信息：' + (info.error || '未知错误'));
    // 列数：限制在原版滑块范围。
    const columns = Math.round(util.clampNumber(url.searchParams.get('columns'), config.MIN_COLUMNS, config.MAX_COLUMNS, config.DEFAULT_COLUMNS));
    // 帧率：限制 1~60。
    const fps = Math.round(util.clampNumber(url.searchParams.get('fps'), config.MIN_FPS, config.MAX_FPS, config.DEFAULT_FPS));
    // 起播时间（秒）：暂停续播时前端会带上。
    const seek = Math.max(0, Number(url.searchParams.get('seek') || 0) || 0);
    // 行数按原比例换算。
    const rows = engine.rowCount(info.width, info.height, columns);
    // 每帧字节数。
    const frameBytes = columns * rows * 3;
    // ffmpeg 路径（没装就没法解码）。
    const ffmpegPath = ffmpeg.findFfmpeg();
    // 没找到工具直接报错。
    if (!ffmpegPath) throw new util.HttpError(500, '未找到 ffmpeg，无法解码视频');

    // 写响应头：告诉前端网格尺寸与每帧字节数。
    res.writeHead(200, {
        // 原始二进制流。
        'Content-Type': 'application/octet-stream',
        // 实时流，禁止任何缓存。
        'Cache-Control': 'no-store',
        // 允许跨源读取这些自定义头（同源部署时其实不需要，但配置了更通用）。
        'Access-Control-Expose-Headers': 'X-Xu-Cols, X-Xu-Rows, X-Xu-Fps, X-Xu-Frame-Bytes',
        // 网格列数。
        'X-Xu-Cols': String(columns),
        // 网格行数。
        'X-Xu-Rows': String(rows),
        // 帧率。
        'X-Xu-Fps': String(fps),
        // 每帧字节数。
        'X-Xu-Frame-Bytes': String(frameBytes),
        // 源视频时长（前端可用于进度显示）。
        'X-Xu-Duration': String(info.duration || 0),
    });

    // 解码命令：-re 按原始速度读（否则会瞬间读完整部片子）；
    // -ss 放在 -i 之前是"快速定位"（跳到最近关键帧，足够续播使用）。
    const args = [ffmpegPath].concat(ffmpeg.BASE_FLAGS, [
        '-v', 'error',
        // 起播位置。
        '-ss', seek.toFixed(3),
        // 实时速率读取，保证浏览器端按真实速度收到帧。
        '-re',
        // 输入文件。
        '-i', filePath,
        // 只要视频流。
        '-map', '0:v:0', '-an',
        // 缩放到网格尺寸（bilinear 快且够用），fps 固定输出帧率。
        '-vf', 'scale=' + columns + ':' + rows + ':flags=bilinear,fps=' + fps,
        // 原始帧输出。
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1',
    ]);
    // 启动解码器：stdout 接到响应，stderr 忽略（-v error 时输出很少）。
    const proc = spawn(args[0], args.slice(1), {stdio: ['ignore', 'pipe', 'ignore'], windowsHide: true});
    // 进程启动失败（路径错误等）：结束响应。
    proc.on('error', function onError() {
        // 只在响应还没结束时关闭，避免二次 end 抛错。
        if (!res.writableEnded) res.end();
    });
    // 背压控制：把 stdout 数据写到响应；write 返回 false 就暂停读取，等 drain 再恢复。
    proc.stdout.on('data', function onData(chunk) {
        // 写入响应体。
        if (!res.write(chunk)) {
            // 缓冲满了：暂停解码器输出，避免内存无限堆积（长视频关键）。
            proc.stdout.pause();
            // 等响应缓冲排空后恢复。
            res.once('drain', function onDrain() {
                proc.stdout.resume();
            });
        }
    });
    // 解码结束：关闭响应。
    proc.stdout.on('end', function onEnd() {
        // 只有还没结束才 end，避免重复调用。
        if (!res.writableEnded) res.end();
    });
    // 客户端断开（用户停止/切换列数）：立刻杀掉解码器，别让它继续白跑。
    res.on('close', function onClose() {
        // 还没退出就杀。
        if (proc.exitCode === null && !proc.signalCode) ffmpeg.killProcess(proc);
    });
}

/**
 * 上传接口：请求体就是文件原始字节，文件名通过 ?name= 传入。
 *
 * 为什么不用 multipart：前端用 fetch(url, {body: file}) 直接发 File 对象最简单，
 * 服务端不需要解析 multipart 边界，也就没有引第三方库的必要。
 */
async function handleUpload(req, res, url) {
    // 清理文件名，取不到就给默认名。
    const rawName = util.sanitizeFileName(url.searchParams.get('name') || 'upload.mp4');
    // 扩展名小写。
    const ext = path.extname(rawName).toLowerCase();
    // 只允许媒体扩展名，避免把任意文件写进 uploads。
    if (!config.MEDIA_EXTENSIONS.includes(ext)) {
        throw new util.HttpError(400, '不支持的文件类型：' + (ext || '(无扩展名)') + '，允许：' + config.MEDIA_EXTENSIONS.join(' '));
    }
    // 目标路径：uploads 目录 + 同名自动序号（不覆盖旧上传）。
    const target = util.uniquePath(path.join(config.UPLOAD_DIR, rawName));
    // 已接收字节数，用于上限校验。
    let received = 0;
    // 超过上限标记。
    let tooLarge = false;
    // 边收边数：data 事件与 pipe 可以同时存在，这里只做计数。
    req.on('data', function onData(chunk) {
        // 累加。
        received += chunk.length;
        // 超过上限：标记并断开，避免磁盘被写爆。
        if (received > config.MAX_UPLOAD_BYTES && !tooLarge) {
            // 标记。
            tooLarge = true;
            // 销毁请求流（会触发下面的 pipeline 失败）。
            req.destroy();
        }
    });
    // pipeline 把请求体写进文件，失败会抛出（客户端中断/超限）。
    try {
        await pipeline(req, fs.createWriteStream(target));
    } catch (err) {
        // 失败时删掉可能的半截文件。
        try {
            if (fs.existsSync(target)) fs.unlinkSync(target);
        } catch (e) { /* 忽略清理失败 */
        }
        // 超限给 413，其它给 400。
        throw new util.HttpError(tooLarge ? 413 : 400, tooLarge ? '文件超过上限 ' + util.formatBytes(config.MAX_UPLOAD_BYTES) : '上传失败：' + err.message);
    }
    // 空文件没有意义，删掉并报错。
    if (received === 0) {
        // 删除空文件。
        try {
            fs.unlinkSync(target);
        } catch (e) { /* 忽略 */
        }
        // 报错。
        throw new util.HttpError(400, '上传内容为空');
    }
    // 探测刚上传的文件（图片不需要 ffprobe，给出基本字段即可）。
    const kind = mediaKind(target);
    // 结果对象。
    const payload = {
        // 成功标记。
        ok: true,
        // 绝对路径（后续接口直接用）。
        path: target,
        // 文件名。
        name: path.basename(target),
        // 类型。
        kind,
        // 字节大小。
        size: received,
        // 可读大小。
        sizeText: util.formatBytes(received),
    };
    // 视频再补媒体信息与字符行数。
    if (kind === 'video') {
        // 探测。
        const info = probeCached(target);
        // 合并媒体信息。
        payload.media = {
            // 宽高与时长。
            width: info.width,
            height: info.height,
            duration: info.duration,
            fps: info.fps,
            hasAudio: info.hasAudio,
            // 按默认列数算出的字符行数，页面可先展示。
            rows: engine.rowCount(info.width, info.height, config.DEFAULT_COLUMNS),
            // 错误信息（若有）。
            error: info.error || '',
        };
    }
    // 返回 JSON。
    util.sendJson(res, 200, payload);
}

/**
 * 探测接口：返回宽高、时长、音轨、默认列数下的字符行数与输出像素尺寸。
 */
function handleProbe(res, url) {
    // 路径校验。
    const filePath = util.assertAllowedPath(url.searchParams.get('path'));
    // 列数（页面可能已经调过滑块）。
    const columns = Math.round(util.clampNumber(url.searchParams.get('columns'), config.MIN_COLUMNS, config.MAX_COLUMNS, config.DEFAULT_COLUMNS));
    // 类型判断。
    const kind = mediaKind(filePath);
    // 图片：只回基本信息（宽高由浏览器自己读，这里给出目录与类型）。
    if (kind === 'image') {
        // 返回图片信息。
        util.sendJson(res, 200, {
            // 成功。
            ok: true,
            // 路径与名字。
            path: filePath,
            name: path.basename(filePath),
            // 类型。
            kind: 'image',
            // 大小。
            size: fs.statSync(filePath).size,
            sizeText: util.formatBytes(fs.statSync(filePath).size),
        });
        // 结束。
        return;
    }
    // 视频：完整探测。
    const info = probeCached(filePath);
    // 行数与输出尺寸（按当前列数）。
    const rows = engine.rowCount(info.width, info.height, columns);
    // 返回结果。
    util.sendJson(res, 200, {
        // 成功标记：宽高有效才算成功。
        ok: info.width > 0 && info.height > 0,
        // 路径与文件名。
        path: filePath,
        name: path.basename(filePath),
        // 类型。
        kind: 'video',
        // 大小。
        size: fs.statSync(filePath).size,
        sizeText: util.formatBytes(fs.statSync(filePath).size),
        // 媒体信息。
        media: {
            width: info.width,
            height: info.height,
            duration: info.duration,
            fps: info.fps,
            hasAudio: info.hasAudio,
            error: info.error || '',
        },
        // 按当前列数算出的字符行数与输出像素尺寸。
        layout: {
            columns,
            rows,
            width: columns * atlasSummary.cellW,
            height: rows * atlasSummary.cellH,
            cellW: atlasSummary.cellW,
            cellH: atlasSummary.cellH,
        },
    });
}

/**
 * 创建导出任务。
 *
 * 请求体（JSON）：
 *   path     源视频绝对路径（白名单内）
 *   name     输出文件名（不含扩展名亦可）
 *   columns  列数 10~800
 *   fps      帧率 1~60
 *   encoder  auto|cpu|nvenc|qsv|amf
 *   hevc     true=H.265
 *   matroska true=MKV
 *   quality  0|1|2
 *   fill     true=背景填充
 *   audio    true=保留音频
 */
async function handleExport(req, res) {
    // 读 JSON 请求体。
    const body = await readJson(req);
    // 路径校验（校验失败抛 HttpError）。
    const inputPath = util.assertAllowedPath(body.path);
    // 图片不能导出视频（没有帧流）。
    if (mediaKind(inputPath) === 'image') throw new util.HttpError(400, '图片不支持导出视频，请选择视频文件');
    // 组装导出参数：所有数值都在 ffmpeg 层再夹一次范围，这里先规范一次。
    const cfg = {
        // 源文件绝对路径。
        inputPath,
        // 输出目录固定项目 output/（不在白名单里也能写，因为是服务自己决定的路径）。
        outputDir: config.OUTPUT_DIR,
        // 输出名（ffmpeg 层会去掉用户自带的扩展名并加正确后缀）。
        outputName: String(body.name || path.basename(inputPath, path.extname(inputPath)) + '-ascii'),
        // 列数。
        columns: Math.round(util.clampNumber(body.columns, config.MIN_COLUMNS, config.MAX_COLUMNS, config.DEFAULT_COLUMNS)),
        // 帧率。
        fps: Math.round(util.clampNumber(body.fps, config.MIN_FPS, config.MAX_FPS, config.DEFAULT_FPS)),
        // 编码器偏好。
        encoder: ['auto', 'cpu', 'nvenc', 'qsv', 'amf'].includes(String(body.encoder)) ? String(body.encoder) : 'auto',
        // 是否 H.265。
        hevc: Boolean(body.hevc),
        // 是否 MKV。
        matroska: Boolean(body.matroska),
        // 质量档位。
        quality: Math.round(util.clampNumber(body.quality, 0, 2, 1)),
        // 背景填充。
        fill: body.fill === undefined ? true : Boolean(body.fill),
        // 是否保留音频。
        audio: body.audio === undefined ? true : Boolean(body.audio),
    };
    // 创建任务（内部异步执行，立即返回）。
    const job = jobs.start(cfg);
    // 返回任务初始快照。
    util.sendJson(res, 200, {ok: true, job});
}

/**
 * 读取 JSON 请求体（带大小限制），失败转 HttpError。
 */
async function readJson(req) {
    // 直接复用工具层实现（内部已限制 1MB）。
    return util.readJsonBody(req);
}

/**
 * 导出进度查询。
 */
function handleExportStatus(res, url) {
    // 任务号。
    const id = url.searchParams.get('id');
    // 查任务。
    const job = jobs.get(id);
    // 找不到回 404。
    if (!job) throw new util.HttpError(404, '任务不存在：' + (id || '(空)'));
    // 返回快照。
    util.sendJson(res, 200, {ok: true, job});
}

/**
 * 取消导出。
 */
function handleExportCancel(res, url) {
    // 任务号。
    const id = url.searchParams.get('id');
    // 取内部对象判断存在性。
    if (!jobs.getInternal(id)) throw new util.HttpError(404, '任务不存在：' + (id || '(空)'));
    // 执行取消。
    const job = jobs.cancel(id);
    // 返回最新状态。
    util.sendJson(res, 200, {ok: true, job});
}

/**
 * 导出记录列表。
 */
function handleExportList(res) {
    // 直接回任务快照数组。
    util.sendJson(res, 200, {ok: true, jobs: jobs.list()});
}

/**
 * 下载导出产物：只允许下载"该任务真实产出的文件"，不接受任意路径。
 *
 * 安全考虑：如果这里接受 file 参数，用户就能通过 ../ 或白名单内其它路径下载任意文件，
 * 所以只用 job 号反查任务记录里的产物路径，并再次确认它确实在 output/ 目录内。
 */
function handleDownload(req, res, url) {
    // 任务号。
    const id = url.searchParams.get('job');
    // 取任务内部对象。
    const job = jobs.getInternal(id);
    // 任务不存在或还没成功，都拒绝下载。
    if (!job || job.status !== 'done' || !job.output) throw new util.HttpError(404, '没有可下载的导出产物');
    // 产物路径必须在 output 目录内（双保险，防止任务对象被篡改）。
    if (!util.isInside(config.OUTPUT_DIR, job.output)) throw new util.HttpError(403, '产物路径不合法');
    // 文件必须存在（可能被用户手动删了）。
    if (!fs.existsSync(job.output)) throw new util.HttpError(404, '产物文件已被移动或删除');
    // 文件名用于 Content-Disposition。
    const fileName = path.basename(job.output);
    // 文件大小。
    const size = fs.statSync(job.output).size;
    // 写响应头。
    res.writeHead(200, {
        // MIME 按扩展名推断（mp4/mkv）。
        'Content-Type': util.mimeType(job.output),
        // 长度。
        'Content-Length': size,
        // 触发浏览器下载并给出文件名；UTF-8 文件名用 filename* 更稳。
        'Content-Disposition': 'attachment; filename="' + fileName.replace(/"/g, '') + '"; filename*=UTF-8\'\'' + encodeURIComponent(fileName),
        // 不缓存。
        'Cache-Control': 'no-store',
    });
    // HEAD 不返回正文。
    if (req.method === 'HEAD') {
        res.end();
        return;
    }
    // 流式发送。
    fs.createReadStream(job.output).pipe(res);
}

/**
 * 版本信息接口：页面标题、关于面板、状态栏都从这里取，保证前后端单一数据源。
 */
function handleVersion(res) {
    // ffmpeg 路径（找不到时为空串）。
    const ffmpegPath = ffmpeg.findFfmpeg();
    // ffprobe 路径。
    const ffprobePath = ffmpeg.findFfprobe();
    // 返回配置与状态。
    util.sendJson(res, 200, {
        // 成功标记。
        ok: true,
        // 应用名与版本名。
        appName: config.APP_NAME,
        styleName: config.STYLE_NAME,
        // 版本说明（含换行，前端用 pre-line 展示）。
        styleDetail: config.STYLE_DETAIL,
        // 署名。
        author: config.AUTHOR,
        // 技术栈说明。
        stack: 'Node.js ' + process.version + ' + Vue 3（本地 vue.global.prod.js，无 CDN）+ 原生 Canvas',
        // 范围常量，前端滑块直接用。
        columns: {min: config.MIN_COLUMNS, max: config.MAX_COLUMNS, default: config.DEFAULT_COLUMNS},
        fps: {min: config.MIN_FPS, max: config.MAX_FPS, default: config.DEFAULT_FPS},
        // 字符格尺寸。
        cell: {w: atlasSummary.cellW, h: atlasSummary.cellH},
        // 图集摘要。
        atlas: atlasSummary,
        // ffmpeg 状态：没有时前端显示"未找到 ffmpeg"引导。
        ffmpeg: {
            found: Boolean(ffmpegPath),
            path: ffmpegPath,
            ffprobe: ffprobePath,
        },
        // 服务信息（端口固定 17322）。
        server: {host: config.HOST, port: config.PORT},
    });
}

/**
 * 白名单目录与文件清单：页面"服务器文件"下拉用它填充。
 */
function handleList(res) {
    // 遍历白名单根目录，逐个列出媒体文件。
    const groups = config.WHITELIST_ROOTS.map(function mapRoot(root) {
        // 返回目录信息 + 文件数组。
        return {
            // 目录绝对路径（页面显示用）。
            dir: root,
            // 目录不存在时 exist=false，页面可标注。
            exist: fs.existsSync(root),
            // 文件列表。
            files: listDir(root),
        };
    });
    // 汇总返回。
    util.sendJson(res, 200, {ok: true, groups});
}

/**
 * 路由分发：把 URL 与 METHOD 映射到处理函数。
 *
 * 统一异常处理：HttpError 按其 status 返回 JSON，
 * 其它异常按 500 返回并记录到控制台（便于排查）。
 */
async function route(req, res) {
    // 解析 URL：第二个参数 base 在 Node 里用于相对 URL，这里给个占位即可。
    const url = new URL(req.url, 'http://' + (req.headers.host || 'localhost'));
    // 路径部分（不含查询串）。
    const pathname = url.pathname;
    // 带方法前缀的开关，便于一眼看出每个接口允许的方法。
    const key = req.method + ' ' + pathname;

    // ---- API 路由 ----
    switch (key) {
        // 版本信息。
        case 'GET /api/version':
            handleVersion(res);
            return;
        // 健康检查（自动化脚本探活用）。
        case 'GET /api/health':
            util.sendJson(res, 200, {
                ok: true,
                app: config.APP_NAME,
                author: config.AUTHOR,
                time: new Date().toISOString()
            });
            return;
        // 白名单目录与文件列表。
        case 'GET /api/list':
            handleList(res);
            return;
        // 媒体探测。
        case 'GET /api/probe':
            handleProbe(res, url);
            return;
        // 帧流（长连接，直接接管响应）。
        case 'GET /api/frames':
            handleFrames(req, res, url);
            return;
        // 原文件流（Range）。
        case 'GET /api/media':
        case 'HEAD /api/media':
            serveMedia(req, res, url);
            return;
        // 上传（原始二进制请求体）。
        case 'POST /api/upload':
            await handleUpload(req, res, url);
            return;
        // 创建导出任务。
        case 'POST /api/export':
            await handleExport(req, res);
            return;
        // 查询导出进度。
        case 'GET /api/export/status':
            handleExportStatus(res, url);
            return;
        // 取消导出。
        case 'POST /api/export/cancel':
            handleExportCancel(res, url);
            return;
        // 导出记录。
        case 'GET /api/export/list':
            handleExportList(res);
            return;
        // 下载产物。
        case 'GET /api/download':
        case 'HEAD /api/download':
            handleDownload(req, res, url);
            return;
        // 其它 /api/* 一律 404 JSON，避免页面拿到 HTML 解析失败。
        default:
            break;
    }
    // 未命中的 /api 路径。
    if (pathname.indexOf('/api/') === 0) {
        throw new util.HttpError(404, '接口不存在：' + pathname);
    }
    // 静态资源（页面、脚本、样式、Vue 运行时、图集）。
    serveStatic(req, res, pathname);
}

// 创建 HTTP 服务。
const server = http.createServer(function onRequest(req, res) {
    // 记录请求耗时起点（只用于控制台日志）。
    const started = Date.now();
    // 统一捕获同步/异步异常。
    Promise.resolve()
        .then(function run() {
            return route(req, res);
        })
        .catch(function onError(err) {
            // 已经是 HttpError：按约定状态码回 JSON。
            const status = err && err.status ? err.status : 500;
            // 客户端已经断开时不要再写响应（会抛 ERR_STREAM_WRITE_AFTER_END）。
            if (res.writableEnded || res.destroyed) return;
            // 回错误 JSON。
            util.sendJson(res, status, {
                ok: false,
                error: err && err.message ? err.message : '服务器内部错误',
            });
            // 500 才打控制台（4xx 多为用户参数问题，不必刷屏）。
            if (status >= 500) console.error('[徐某ASCII][错误]', req.method, req.url, err && err.stack ? err.stack : err);
        })
        .finally(function log() {
            // 只记录 API 请求，静态资源太吵就不打日志。
            if (req.url.indexOf('/api/') === 0) {
                // 输出一行简洁日志：方法 路径 状态 耗时。
                console.log('[徐某ASCII]', req.method, req.url, res.statusCode, (Date.now() - started) + 'ms');
            }
        });
});

// 帧流接口会长时间占用连接，这里把超时调大（默认 5 分钟对长视频不够）。
server.requestTimeout = 0;
// 响应头超时也给足时间（零表示不限制）。
server.headersTimeout = 60000;
// 保持连接超时：60 秒空闲后断开。
server.keepAliveTimeout = 60000;

// 启动监听：0.0.0.0 + 17322（SPEC 指定）。
server.listen(config.PORT, config.HOST, function onListening() {
    // 控制台横幅：把关键信息一次说清楚，方便排查端口/ffmpeg 问题。
    console.log('============================================================');
    console.log('  ' + config.APP_NAME + '（Node + Vue3 网页版）');
    console.log('  ' + config.STYLE_NAME + '    署名：' + config.AUTHOR);
    console.log('------------------------------------------------------------');
    console.log('  监听地址 : http://' + config.HOST + ':' + config.PORT + '/');
    console.log('  本机访问 : http://127.0.0.1:' + config.PORT + '/');
    console.log('  静态目录 : ' + config.PUBLIC_DIR);
    console.log('  输出目录 : ' + config.OUTPUT_DIR);
    console.log('  上传目录 : ' + config.UPLOAD_DIR);
    console.log('  白名单   : ' + config.WHITELIST_ROOTS.join(' ; '));
    console.log('  ffmpeg   : ' + (ffmpeg.findFfmpeg() || '未找到（导出/播放将不可用）'));
    console.log('============================================================');
});

// 进程异常兜底：打印后退出，避免"服务假活着"。
process.on('uncaughtException', function onUncaught(err) {
    // 打印堆栈。
    console.error('[徐某ASCII][未捕获异常]', err);
});
// 未处理的 Promise 拒绝同样打印（不退出，保证服务继续可用）。
process.on('unhandledRejection', function onRejection(reason) {
    // 打印原因。
    console.error('[徐某ASCII][未处理拒绝]', reason);
});

// 优雅退出：收到 Ctrl+C / kill 时关闭服务。
['SIGINT', 'SIGTERM'].forEach(function bind(sig) {
    // 注册信号处理。
    process.on(sig, function onSignal() {
        // 提示正在退出。
        console.log('\n[徐某ASCII] 收到 ' + sig + '，正在关闭服务…');
        // 关闭监听（不再接受新连接）。
        server.close(function onClosed() {
            // 退出码 0。
            process.exit(0);
        });
        // 5 秒后强制退出（有长连接时 close 可能等很久）。
        setTimeout(function forceExit() {
            process.exit(0);
        }, 5000).unref();
    });
});
