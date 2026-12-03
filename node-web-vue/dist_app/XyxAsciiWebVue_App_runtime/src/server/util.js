/**
 * 徐某 ASCII 网页版 —— 通用工具层
 *
 * 这里只放"和业务无关"的小工具：HTTP 响应封装、JSON 请求体读取、
 * MIME 类型映射、安全的路径解析（白名单 + 拒绝路径穿越）、字节数格式化。
 *
 * 为什么独立成文件：安全相关的路径校验必须"只有一份实现"，
 * 任何接口都调用同一个 assertAllowedPath，就不可能漏掉某条路由。
 */
'use strict';

// 原生 path 模块：做路径规范化、取扩展名、判断包含关系。
const path = require('path');
// 原生 fs 模块：判断文件/目录是否存在。
const fs = require('fs');
// 配置：白名单根目录、请求体上限、媒体扩展名。
const config = require('./config');

/**
 * 带 HTTP 状态码的错误类型。
 *
 * 为什么自定义：路由层统一 catch，根据 err.status 直接回错误码，
 * 业务代码只需要 throw new HttpError(403, '...')，不用层层 return。
 */
class HttpError extends Error {
    // 构造时同时保存 status 与 message。
    constructor(status, message) {
        // 把消息交给父类，保证 err.message 可读。
        super(message);
        // 记录 HTTP 状态码，路由层据此写响应头。
        this.status = status || 500;
        // 错误类型名，便于日志区分"业务错误"与"程序 bug"。
        this.name = 'HttpError';
    }
}

/**
 * 发送 JSON 响应。
 *
 * 为什么统一封装：每个接口都要设置 Content-Type、字符集、禁止缓存，
 * 写一处可以避免某接口漏设 charset 导致中文乱码。
 */
function sendJson(res, status, payload) {
    // 先序列化：失败说明数据结构有问题，直接抛给上层（很少发生）。
    const body = Buffer.from(JSON.stringify(payload), 'utf8');
    // 写响应头：JSON + UTF-8、长度已知、禁止任何层缓存（进度类接口必须实时）。
    res.writeHead(status, {
        // 明确 UTF-8，保证中文错误信息不乱码。
        'Content-Type': 'application/json; charset=utf-8',
        // 给出精确长度，浏览器可以立即判断响应结束。
        'Content-Length': body.length,
        // 进度、探测等接口都是实时数据，禁止缓存。
        'Cache-Control': 'no-store',
        // 同源使用，禁止被第三方页面嵌入探测（轻量防护）。
        'X-Content-Type-Options': 'nosniff',
    });
    // 结束响应并写出内容。
    res.end(body);
}

/**
 * 读取并解析 JSON 请求体。
 *
 * 为什么手写而不是用框架：本项目要求零第三方依赖，
 * 用原生 'data'/'end' 事件拼 Buffer 即可，同时能限制大小防止内存被灌爆。
 */
function readJsonBody(req) {
    // 返回 Promise，路由层可以用 await 顺序书写。
    return new Promise(function executor(resolve, reject) {
        // 分片收集：不能假设一次 data 事件就是完整 JSON。
        const chunks = [];
        // 已接收字节数，用于上限判断。
        let size = 0;
        // 每来一片数据就累加。
        req.on('data', function onData(chunk) {
            // 累加长度。
            size += chunk.length;
            // 超过上限立即断开：避免恶意大包耗尽内存。
            if (size > config.MAX_JSON_BYTES) {
                // 先销毁请求流，停止继续接收。
                req.destroy();
                // 用 413 告诉调用方"请求体过大"。
                reject(new HttpError(413, '请求体过大'));
                // 直接返回，不再收集。
                return;
            }
            // 收下这一片。
            chunks.push(chunk);
        });
        // 请求体读完。
        req.on('end', function onEnd() {
            // 空请求体按空对象处理，方便接口有默认值。
            if (size === 0) {
                // 直接给空对象，避免 JSON.parse('') 抛错。
                resolve({});
                // 结束回调。
                return;
            }
            // 尝试解析 JSON。
            try {
                // Buffer 拼接后按 UTF-8 解析。
                const text = Buffer.concat(chunks).toString('utf8');
                // JSON.parse 成功即返回对象。
                resolve(JSON.parse(text));
            } catch (err) {
                // 解析失败统一报 400，提示用户检查请求体。
                reject(new HttpError(400, '请求体不是合法 JSON'));
            }
        });
        // 网络层错误（客户端中断）直接拒绝。
        req.on('error', function onError(err) {
            // 包装成 400，避免把底层错误码暴露给浏览器。
            reject(new HttpError(400, '读取请求体失败：' + err.message));
        });
    });
}

/**
 * 把上传文件名清理成安全的名字。
 *
 * 为什么必须清理：浏览器传来的 filename 可能带路径（../、C:\）或非法字符，
 * 直接拼到磁盘会变成路径穿越或写失败。
 */
function sanitizeFileName(name) {
    // 先取 basename，去掉任何目录成分（'..\\..\\x.mp4' → 'x.mp4'）。
    let base = String(name || '').replace(/\\/g, '/').split('/').pop() || '';
    // 去掉 Windows 非法字符与控制字符，避免创建文件失败。
    base = base.replace(/[\u0000-\u001f<>:"|?*]/g, '_');
    // 去掉首尾的点和空格：Windows 不允许文件以点/空格结尾。
    base = base.replace(/^[.\s]+|[.\s]+$/g, '');
    // 清理后为空说明输入无意义，给一个默认名。
    if (!base) base = 'upload.bin';
    // 过长文件名截断（保留扩展名由调用方再补），限制 120 字符避免路径超长。
    if (base.length > 120) {
        // 取末尾 120 个字符，尽量保留扩展名部分。
        base = base.slice(base.length - 120);
    }
    // 返回清理后的名字。
    return base;
}

/**
 * 判断某个绝对路径是否落在白名单根目录内（含子目录）。
 *
 * 逻辑：用 path.relative(root, target) 求相对路径，
 * 若相对路径以 '..' 开头或变成绝对路径（跨盘符），说明不在该目录下。
 */
function isInside(root, target) {
    // 统一解析，消除 'a/../b' 之类的写法。
    const rel = path.relative(path.resolve(root), path.resolve(target));
    // 空串表示就是目录本身，也算"在白名单内"。
    if (rel === '') return true;
    // 以 '..' 开头说明跑到了根目录外面。
    if (rel.startsWith('..' + path.sep) || rel === '..') return false;
    // 绝对路径说明跨盘符（Windows 上 C: → D:），同样不算在内。
    if (path.isAbsolute(rel)) return false;
    // 其余情况都在目录内。
    return true;
}

/**
 * 校验并规范化"用户传来的媒体路径"，返回绝对路径。
 *
 * 这是整个服务唯一的文件访问入口，任何接口（探测、帧流、音频、导出）
 * 都必须先过这一关，确保：
 *   1) 路径不是 URL 编码过的怪写法（由 URLSearchParams 自动解码后再校验）；
 *   2) 解析后的真实路径在白名单目录内；
 *   3) 真的存在且是文件。
 */
function assertAllowedPath(rawPath) {
    // 空路径直接拒绝，避免后续 fs 调用抛 "path must be string"。
    if (!rawPath || typeof rawPath !== 'string') {
        // 400 表示客户端参数缺失。
        throw new HttpError(400, '缺少文件路径参数');
    }
    // 含 NUL 字节的路径是典型的攻击构造，直接拒绝。
    if (rawPath.indexOf('\u0000') !== -1) {
        // 403 表示"不允许"。
        throw new HttpError(403, '非法路径');
    }
    // 统一解析成绝对路径：相对路径按服务进程工作目录计算，便于本地调试。
    const abs = path.resolve(rawPath);
    // 逐个白名单根目录比对。
    const allowed = config.WHITELIST_ROOTS.some(function match(root) {
        // isInside 内部会再 resolve 一次，双保险。
        return isInside(root, abs);
    });
    // 不在任何白名单目录下 → 拒绝（这就是"拒绝路径穿越"的核心判断）。
    if (!allowed) {
        // 提示允许访问的目录，方便使用者把素材放进正确位置。
        throw new HttpError(403, '路径不在允许访问的目录内（白名单）：' + config.WHITELIST_ROOTS.join(' ; '));
    }
    // 路径合法后还要确认文件真的存在，否则后续 ffmpeg 报错信息很难懂。
    if (!fs.existsSync(abs)) {
        // 404 表示资源不存在。
        throw new HttpError(404, '文件不存在：' + abs);
    }
    // 目录也不允许当媒体文件使用。
    if (!fs.statSync(abs).isFile()) {
        // 400 表示参数类型不对。
        throw new HttpError(400, '该路径不是文件：' + abs);
    }
    // 返回规范化后的绝对路径，后续所有操作都用它，避免二次解析产生歧义。
    return abs;
}

/**
 * 按扩展名给出 MIME 类型。
 *
 * 用到的知识：浏览器 <audio>/<video> 播放依赖 Content-Type；
 * 例如 .mkv 用 video/x-matroska、.m4v 用 video/x-m4v，给错了浏览器可能拒绝播放。
 */
const MIME_MAP = {
    // 网页与脚本资源。
    '.html': 'text/html; charset=utf-8',
    '.js': 'text/javascript; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.map': 'application/json; charset=utf-8',
    // 图片资源。
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.gif': 'image/gif',
    '.bmp': 'image/bmp',
    '.webp': 'image/webp',
    '.ico': 'image/x-icon',
    // 视频资源（供 /api/media 分片播放声音/原片使用）。
    '.mp4': 'video/mp4',
    '.m4v': 'video/x-m4v',
    '.webm': 'video/webm',
    '.mkv': 'video/x-matroska',
    '.mov': 'video/quicktime',
    '.avi': 'video/x-msvideo',
    '.wmv': 'video/x-ms-wmv',
    '.flv': 'video/x-flv',
    '.ts': 'video/mp2t',
    // 音频轨道单独封装时可能出现。
    '.mp3': 'audio/mpeg',
    '.aac': 'audio/aac',
    '.m4a': 'audio/mp4',
    '.ogg': 'audio/ogg',
    '.wav': 'audio/wav',
    // 文本：TXT 字符画下载时使用。
    '.txt': 'text/plain; charset=utf-8',
};

/**
 * 查表得到 MIME；未知扩展名统一按二进制流处理。
 */
function mimeType(filePath) {
    // 扩展名统一小写，避免 .MP4 查不到。
    const ext = path.extname(filePath).toLowerCase();
    // 查表，未命中时回退到通用二进制类型。
    return MIME_MAP[ext] || 'application/octet-stream';
}

/**
 * 把字节数格式化成便于阅读的字符串（状态栏展示文件大小用）。
 */
function formatBytes(bytes) {
    // 非法值直接返回 '0 B'。
    if (!Number.isFinite(bytes) || bytes <= 0) return '0 B';
    // 依次换算单位。
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    // 用对数求需要除多少次 1024。
    let idx = Math.floor(Math.log(bytes) / Math.log(1024));
    // 防止越界（超过 TB 仍按 TB 显示）。
    if (idx >= units.length) idx = units.length - 1;
    // 保留两位小数，B 单位不带小数。
    const value = bytes / Math.pow(1024, idx);
    // 拼成最终字符串。
    return (idx === 0 ? String(bytes) : value.toFixed(2)) + ' ' + units[idx];
}

/**
 * 在目标文件已存在时生成"自动加序号"的新路径（_1、_2…），绝不覆盖。
 *
 * 这是 SPEC 里"同名自动 _1 绝不覆盖"要求的底层实现；
 * 导出流程写入临时文件后，最终 os.rename 到这里的返回值。
 */
function uniquePath(target) {
    // 目标不存在，直接用原名。
    if (!fs.existsSync(target)) return target;
    // 分离主名与扩展名，序号插在中间：a.mp4 → a_1.mp4。
    const ext = path.extname(target);
    // 主名部分（去掉扩展名）。
    const base = target.slice(0, target.length - ext.length);
    // 从 1 开始最多试 10000 次，够用且不会死循环。
    for (let i = 1; i < 10000; i += 1) {
        // 候选名带序号。
        const candidate = base + '_' + i + ext;
        // 找到第一个不存在的就返回。
        if (!fs.existsSync(candidate)) return candidate;
    }
    // 极端情况给出时间戳兜底，保证一定返回一个不存在的名字。
    return base + '_' + Date.now() + ext;
}

/**
 * 数值裁剪到 [min, max] 区间，并把非法值（NaN）回退到默认值。
 *
 * 用到的知识：Number('abc') 是 NaN，NaN 参与比较永远 false，
 * 所以必须先判断有限性，否则会把 NaN 传进渲染导致全黑输出。
 */
function clampNumber(value, min, max, fallback) {
    // 转成数字。
    const n = Number(value);
    // 非有限数字（NaN/Infinity）用默认值。
    if (!Number.isFinite(n)) return fallback;
    // 先夹上限再夹下限，保证一定是整数区间内的值。
    return Math.min(max, Math.max(min, n));
}

// 导出工具函数，供路由与引擎共用。
module.exports = {
    HttpError,
    sendJson,
    readJsonBody,
    sanitizeFileName,
    isInside,
    assertAllowedPath,
    mimeType,
    formatBytes,
    uniquePath,
    clampNumber,
};
