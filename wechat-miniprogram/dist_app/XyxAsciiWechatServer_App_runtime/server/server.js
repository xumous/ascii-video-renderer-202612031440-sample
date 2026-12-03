'use strict'; // 严格模式：本文件要操作文件系统与子进程，严格模式能提前暴露拼写错误与隐式全局变量
// ↑ CommonJS 下只作用于本文件，不影响被 require 的模块

/**
 * 徐某 ASCII 字符视频 · 微信小程序导出服务（Node.js，零 npm 依赖）
 *
 * 为什么要有这个服务端：
 *   微信小程序运行在客户端沙箱里，既没有 ffmpeg，也不允许直接读写任意文件/启动进程，
 *   而“导出字符视频”必须做 解码→渲染→编码 三段处理。所以把这件事放到局域网内的
 *   一台机器上：小程序把源视频 upload 上来，服务端用 ffmpeg 导出，小程序轮询进度、
 *   下载结果。小程序端只负责预览（Canvas 逐格绘制）与交互。
 *
 * 提供的接口（全部返回 JSON，/api/frame 返回二进制）：
 *   GET  /api/health            健康检查：ffmpeg 路径、目录、图集长度、任务数
 *   GET  /api/probe?id=|path=   媒体探测（分辨率/时长/是否有音轨）
 *   POST /api/upload            上传源视频（multipart/form-data，字段名 file）
 *   POST /api/export            创建导出任务（H.264/HEVC、MP4/MKV、帧率、列数、质量、音频、填充）
 *   GET  /api/job?id=           查询任务进度（frames/expected/message/status/result）
 *   POST /api/cancel            取消任务（终止子进程 + 删除临时文件，不留半成品）
 *   GET  /api/download?id=      下载导出结果（只允许 output/ 内的文件，防路径穿越）
 *   GET  /api/frame?id=&i=&fps=&columns=  抓取第 i 帧并返回“列×行”原始 RGB 网格（预览用）
 *   GET  /                      一个纯文本/HTML 状态页，方便浏览器里手工验证
 *
 * 端口：0.0.0.0:17326（可用环境变量 XU_PORT 覆盖），与 SPEC 里的 17321~17325 错开。
 * 安全：文件名由服务端生成随机 ID，所有落盘都在 server/uploads 与 server/output 内，
 *       不接受客户端指定的任意路径；上传大小上限默认 512MB（XU_MAX_UPLOAD_MB 可调）。
 */

// ——— 内置模块（不引任何 npm 包，方便把 server 目录整个拷到任意装了 Node 的机器上跑）———
const http = require('http'); // HTTP 服务：小程序用 wx.request / wx.uploadFile / wx.downloadFile 访问
const fs = require('fs'); // 文件系统：落盘上传、删除临时文件、读取产物大小
const path = require('path'); // 路径拼接：跨 Windows/Linux
const crypto = require('crypto'); // 随机 ID：上传 ID、任务 ID，避免并发互相踩踏
const {URL} = require('url'); // 解析查询字符串（Node 内置，比手写 split 可靠）

// ——— 本项目模块（与 node-web-js 版同一份实现，逐像素一致的保证）———
const ascii = require('./ascii'); // 字符画渲染：把“列×行”网格渲染成位图、把网格转文本
const atlas = require('./atlas'); // 图集数据：掩码/字符顺序/查找表/墨量
const ffmpegTool = require('./ffmpeg'); // ffmpeg 工具层：探测、编码器实测、导出（含长视频修复）

// ——— 服务配置 ———
const SERVICE_NAME = '徐某 ASCII 字符视频导出服务（微信小程序版）'; // 健康检查里展示，便于确认连对了机器
const HOST = process.env.XU_HOST || '0.0.0.0'; // 绑定所有网卡：手机与电脑在同一局域网时才能访问
const PORT = parseInt(process.env.XU_PORT || '17326', 10); // 端口：任务指定 17326
const SERVER_DIR = __dirname; // 本文件所在目录（wechat-miniprogram/server）
const UPLOAD_DIR = path.join(SERVER_DIR, 'uploads'); // 上传的源视频都放这里，方便排查
const OUTPUT_DIR = path.join(SERVER_DIR, 'output'); // 导出结果都放这里，下载接口只认这个目录
// 上传大小上限：默认 512MB（长视频建议先在桌面版导出，小程序这条链路只做演示与短视频）
const MAX_UPLOAD_BYTES = parseInt(process.env.XU_MAX_UPLOAD_MB || '512', 10) * 1024 * 1024;
// 预览抓帧缓存容量：一张 300 列网格约 75KB，180 帧约 13MB，够覆盖 12fps 下 15 秒
const FRAME_CACHE_MAX = 180;
// 同时允许的抓帧子进程数：ffmpeg 抓帧很快但很吃 CPU，3 个够用且不会把机器打死
const FRAME_CONCURRENCY = 3;

// ——— 运行期状态（进程内存里，重启即清空，符合“服务端无状态更好恢复”的取舍）———
const uploads = new Map(); // uploadId → { id, name, path, size, info, createdAt }
const jobs = new Map(); // jobId → { id, uploadId, cfg, status, frames, expected, message, result, error, token }
const frameCache = new Map(); // `${uploadId}|${columns}|${frameIdx}|${fps}` → Buffer(rows*columns*3)

// 确保两个目录存在：首次启动不用手工建目录
fs.mkdirSync(UPLOAD_DIR, {recursive: true}); // recursive 会在父目录不存在时一起建
fs.mkdirSync(OUTPUT_DIR, {recursive: true}); // 同上

/**
 * 统一的 JSON 响应：所有 /api/* 接口成功失败都用它，小程序端只需判断 ok 字段。
 * 为什么要自己写：Node 内置没有 res.json，手写一次后面复用，避免每处重复设头。
 */
function sendJson(res, code, obj) { // code 是 HTTP 状态码
    // 序列化成 UTF-8；小程序 wx.request 默认按 utf8 解析
    const body = Buffer.from(JSON.stringify(obj, null, 1), 'utf8'); // 缩进 1 格，curl 看输出更清楚
    // 写响应头：Content-Length 必须给，否则小程序可能收到分块编码而解析异常
    res.writeHead(code, {
        'Content-Type': 'application/json; charset=utf-8', // 明确的字符集，避免中文乱码
        'Content-Length': body.length, // 字节数（不是字符数）
        'Cache-Control': 'no-store', // 进度类接口绝对不能被缓存
        'Access-Control-Allow-Origin': '*', // 允许浏览器里直接调，方便自测
    });
    // 结束响应
    res.end(body);
}

/**
 * 读取请求体并解析 JSON（限制 1MB，防止有人用超大 body 撑爆内存）。
 * 返回 Promise：调用方用 await 拿结果，异常统一被路由层 catch 成 400。
 */
function readJsonBody(req) { // req 是 http.IncomingMessage
    return new Promise((resolve, reject) => { // 手动建 Promise，Node 没有内置的 body 读取
        const chunks = []; // 收到的分片
        let size = 0; // 已收字节数
        req.on('data', (chunk) => { // 数据事件
            size += chunk.length; // 累计
            if (size > 1024 * 1024) { // 超过 1MB
                reject(new Error('请求体过大')); // 直接拒绝
                req.destroy(); // 断开连接，不再读
                return; // 结束本次处理
            }
            chunks.push(chunk); // 暂存
        });
        req.on('end', () => { // 收完
            const text = Buffer.concat(chunks).toString('utf8').trim(); // 拼成字符串
            if (!text) return resolve({}); // 空 body 当空对象，导出参数全用默认值
            try { // JSON.parse 可能抛异常
                resolve(JSON.parse(text)); // 正常解析
            } catch (e) { // 非法 JSON
                reject(new Error('请求体不是合法 JSON')); // 交给上层返回 400
            }
        });
        req.on('error', reject); // 网络错误直接透传
    });
}

/**
 * 把数字夹到 [min, max] 区间；非数字返回 def。
 * 用途：客户端传来的 columns/fps/quality 不可信，服务端必须再校验一次。
 */
function clampInt(value, min, max, def) { // 返回整数
    const n = parseInt(value, 10); // 转整数，NaN 表示非法
    if (!Number.isFinite(n)) return def; // 非法值用默认值
    return Math.max(min, Math.min(max, n)); // 夹到区间
}

/**
 * 从客户端文件名里取出安全的扩展名。
 * 为什么不能直接用客户端文件名：可能带 ../ 或奇怪字符，必须白名单过滤。
 */
function safeExt(name, def) { // name 是原始文件名
    const ext = path.extname(String(name || '')).toLowerCase(); // 取最后一个点后面的部分
    // 只允许常见视频扩展名，其它一律用默认值，防止写出 .php/.js 之类的危险文件
    return ['.mp4', '.mov', '.m4v', '.mkv', '.webm', '.avi', '.flv', '.wmv', '.ts', '.3gp'].includes(ext) ? ext : def;
}

/**
 * 生成一个短随机 ID：8 字节 → 16 个十六进制字符，碰撞概率可以忽略。
 */
function newId() { // 供 upload / job 共用
    return crypto.randomBytes(8).toString('hex'); // 例：3f2a9c1d7e0b4a65
}

/**
 * multipart/form-data 流式解析器（只实现本项目需要的部分：一个文件域 + 若干文本域）。
 *
 * 为什么要自己写：小程序 wx.uploadFile 只会发 multipart，而项目约定“零 npm 依赖”，
 * 所以按 RFC 7578 的边界规则做一个最小实现：边收边把文件字节写进磁盘，
 * 内存里只留一个“边界长度”的尾巴，长视频上传也不会撑爆内存。
 *
 * 状态机：preamble（找首个边界）→ headers（读分部头）→ body（写数据）→ afterDelim（判断结束）
 */
class XuMultipartParser { // 类名带 Xu 前缀，符合署名规范
    constructor(boundary, filePath) { // boundary 是分隔串，filePath 是文件落盘路径
        // 真正的边界在报文里出现形式是 "\r\n--<boundary>"，所以连 CRLF 一起匹配，避免误伤数据
        this.delim = Buffer.from('\r\n--' + boundary, 'utf8'); // 预编码成 Buffer，比每次拼字符串快
        // 起始先垫一个 CRLF：报文第一个边界前面没有 CRLF，垫上之后就能统一用上面的模式匹配
        this.pending = Buffer.from('\r\n', 'utf8'); // 待处理缓冲
        this.state = 'preamble'; // 当前状态
        this.filePath = filePath; // 文件域的落盘路径
        this.stream = null; // 文件写入流（只有文件域才有）
        this.streamDone = null; // 写入流关闭的 Promise，供上层等待
        this.fields = {}; // 文本域集合，例如 { name: 'a.mp4' }
        this.currentName = ''; // 当前分部的 name 属性
        this.currentFile = ''; // 当前分部的 filename 属性（空表示文本域）
        this.fieldChunks = []; // 当前文本域的字节
        this.fileBytes = 0; // 已写入文件的字节数
        this.done = false; // 是否遇到结束边界
        this.needPause = false; // 是否需要让调用方暂停读取（背压）
    }

    /** 解析一个分部的头，判断它是文件域还是文本域 */
    _parseHeaders(head) { // head 是 "\r\n\r\n" 之前的原始文本
        this.currentFile = ''; // 重置：上一分部的 filename 不能残留
        this.currentName = ''; // 重置：同上
        this.fieldChunks = []; // 文本域字节清空
        // Content-Disposition 形如：Content-Disposition: form-data; name="file"; filename="a.mp4"
        const cd = /content-disposition:([^\r\n]*)/i.exec(head); // 只关心这一行
        if (cd) { // 命中
            const nameMatch = /name="([^"]*)"/i.exec(cd[1]); // 字段名
            if (nameMatch) this.currentName = nameMatch[1]; // 记录
            const fileMatch = /filename="([^"]*)"/i.exec(cd[1]); // 文件名（可能带路径，由上层清理）
            if (fileMatch) this.currentFile = fileMatch[1]; // 有 filename 就说明是文件域
        }
        if (this.currentFile) { // 文件域：立刻打开写入流
            this.stream = fs.createWriteStream(this.filePath); // 覆盖写入（文件名是随机 ID，不会撞车）
            // 记录关闭事件，上层要等它 close 之后才能 stat 文件大小
            this.streamDone = new Promise((resolve) => this.stream.once('close', resolve)); // resolve 无值
            // 写入流自身出错（磁盘满/权限）时不能让异常冒泡打挂服务，这里只记日志
            this.stream.on('error', (err) => console.error('[徐某] 写入上传文件失败：', err.message));
        }
    }

    /** 把一个数据块写进当前分部（文件→磁盘，文本→内存） */
    _write(buf) { // buf 是 pending 的视图，零拷贝
        if (this.currentFile) { // 文件域
            if (!this.stream || this.stream.writableEnded) return; // 流已关闭就丢弃（正常不会发生）
            const ok = this.stream.write(buf); // 写入磁盘；返回 false 表示内核缓冲已满
            this.fileBytes += buf.length; // 统计大小，供上层校验上限
            if (!ok) this.needPause = true; // 让上层暂停 req，等 drain 再继续，这就是背压
        } else { // 文本域
            this.fieldChunks.push(buf); // 暂存（文本域都很小）
        }
    }

    /** 收尾当前分部：关闭文件流 / 记录文本值 */
    _endPart() { // 遇到下一个边界时调用
        if (this.currentFile) { // 文件域
            if (this.stream && !this.stream.writableEnded) this.stream.end(); // 冲刷并关闭
            if (this.currentName) this.fields[this.currentName] = this.currentFile; // 记录原始文件名
        } else if (this.currentName) { // 文本域
            this.fields[this.currentName] = Buffer.concat(this.fieldChunks).toString('utf8').trim(); // 存字符串
        }
        this.currentFile = ''; // 重置，避免影响下一个分部
        this.currentName = ''; // 同上
        this.fieldChunks = []; // 释放文本缓冲
    }

    /**
     * 喂一块数据，返回 true 表示调用方应当暂停读取（背压）。
     * 这个函数可能会在一块数据里连续推进多个状态（比如一次收到 headers+body+边界）。
     */
    feed(chunk) { // chunk 是 Buffer
        this.pending = Buffer.concat([this.pending, chunk]); // 拼到待处理缓冲
        this.needPause = false; // 每块重新判定
        for (; ;) { // 循环推进状态，直到“数据不够”或“解析完成”
            if (this.done) break; // 已结束
            if (this.state === 'preamble') { // 找第一个边界之前的垃圾数据
                const i = this.pending.indexOf(this.delim); // -1 表示还没收到
                if (i < 0) { // 数据不够
                    // 只保留可能被切断的尾部（边界长度-1），其余丢掉，防止缓冲无限增长
                    const keep = this.delim.length - 1; // 需要保留的字节数
                    if (this.pending.length > keep) this.pending = this.pending.subarray(this.pending.length - keep); // 截尾
                    break; // 等下一块
                }
                this.pending = this.pending.subarray(i + this.delim.length); // 跳过边界
                this.state = 'afterDelim'; // 边界后面可能是 CRLF 或 "--"
                continue; // 继续推进
            }
            if (this.state === 'afterDelim') { // 判断是“下一分部”还是“报文结束”
                if (this.pending.length < 2) break; // 数据不够，等
                // "--" 表示这是结束边界
                if (this.pending[0] === 0x2d && this.pending[1] === 0x2d) { // 两个减号
                    this.done = true; // 标记完成
                    break; // 退出循环
                }
                // 正常情况是 CRLF，跳过后进入头解析
                if (this.pending[0] === 0x0d && this.pending[1] === 0x0a) { // \r\n
                    this.pending = this.pending.subarray(2); // 跳过
                    this.state = 'headers'; // 进入头解析
                    continue; // 继续
                }
                // 容错：个别实现只发 \n
                if (this.pending[0] === 0x0a) { // \n
                    this.pending = this.pending.subarray(1); // 跳过一个字节
                    this.state = 'headers'; // 进入头解析
                    continue; // 继续
                }
                this.pending = this.pending.subarray(1); // 其它异常字节直接跳过，避免死循环
                continue; // 继续
            }
            if (this.state === 'headers') { // 读分部头，直到空行
                const i = this.pending.indexOf('\r\n\r\n'); // 头部结束标记
                if (i < 0) break; // 数据不够
                const head = this.pending.subarray(0, i).toString('utf8'); // 头部文本
                this.pending = this.pending.subarray(i + 4); // 跳过空行
                this._parseHeaders(head); // 解析并可能打开文件流
                this.state = 'body'; // 进入数据段
                continue; // 继续
            }
            if (this.state === 'body') { // 写数据，直到下一个边界
                const i = this.pending.indexOf(this.delim); // 边界位置
                if (i >= 0) { // 找到了
                    if (i > 0) this._write(this.pending.subarray(0, i)); // 边界前的数据全部写入
                    this.pending = this.pending.subarray(i + this.delim.length); // 跳过边界
                    this._endPart(); // 收尾当前分部
                    this.state = 'afterDelim'; // 回到“判断下一分部”
                    continue; // 继续
                }
                // 没找到边界：必须保留可能是“半个边界”的尾巴，否则会把边界字节写进文件里
                const keep = this.delim.length + 4; // 多留 4 字节冗余，兼容 CRLF/-- 组合
                const safe = this.pending.length - keep; // 可以安全写出的字节数
                if (safe > 0) { // 有可写部分
                    this._write(this.pending.subarray(0, safe)); // 写出去
                    this.pending = this.pending.subarray(safe); // 剩下的留到下一块
                }
                break; // 等下一块数据
            }
            break; // 未知状态，防御性退出
        }
        return this.needPause; // 告诉调用方是否要暂停
    }

    /** 请求结束时调用：冲刷残余并等文件流关闭 */
    async end() { // 返回 Promise<void>
        if (this.done && !this.stream) return; // 什么都没有（例如空 body）
        // 报文尾部残留（正常情况下为空）
        if (this.state === 'body' && this.pending.length) { // 极少见的残缺报文
            this._write(this.pending); // 尽力写出
            this.pending = Buffer.alloc(0); // 清空
        }
        this._endPart(); // 收尾最后分部（多数情况已经收过，这里幂等）
        if (this.streamDone) await this.streamDone; // 等文件落盘关闭，避免 stat 到 0 字节
    }
}

/**
 * 处理上传：multipart（小程序 wx.uploadFile）与裸二进制（curl --data-binary 便于自测）都支持。
 * 返回 { id, name, path, size, info }。
 */
async function handleUpload(req, url) { // url 用来取 ?name= 兜底文件名
    // 上传 ID 与落盘路径：扩展名取客户端文件名的安全白名单，其它给 .mp4
    const id = newId(); // 随机 ID
    const ext = safeExt(url.searchParams.get('name') || '', '.mp4'); // 扩展名
    const filePath = path.join(UPLOAD_DIR, id + ext); // 落盘路径（全在 uploads 内，无穿越风险）
    const contentType = String(req.headers['content-type'] || ''); // 判断是 multipart 还是裸流
    let originalName = url.searchParams.get('name') || ('upload' + ext); // 展示用文件名
    let size = 0; // 最终文件大小

    if (contentType.includes('multipart/form-data')) { // 小程序走的这条
        const m = /boundary=(?:"([^"]+)"|([^;]+))/i.exec(contentType); // 取出边界串
        if (!m) throw new Error('缺少 multipart boundary'); // 没有边界无法解析
        const boundary = m[1] || m[2]; // 两种写法兼容
        const parser = new XuMultipartParser(boundary, filePath); // 建解析器
        // 逐块喂数据；需要背压时暂停 req，等写入流 drain 再恢复
        await new Promise((resolve, reject) => { // 包成 Promise 便于 await
            let aborted = false; // 是否已因超限中止
            req.on('data', (chunk) => { // 数据事件
                if (aborted) return; // 已中止就不再处理
                const needPause = parser.feed(chunk); // 喂给解析器
                size = parser.fileBytes; // 已写字节数
                if (size > MAX_UPLOAD_BYTES) { // 超上限
                    aborted = true; // 标记
                    reject(new Error(`上传文件超过上限 ${(MAX_UPLOAD_BYTES / 1048576).toFixed(0)}MB`)); // 报错
                    req.destroy(); // 断开，省得继续占带宽
                    return; // 结束
                }
                if (needPause && parser.stream && !parser.stream.writableEnded) { // 需要背压
                    req.pause(); // 暂停读取
                    parser.stream.once('drain', () => req.resume()); // 磁盘追上来后恢复
                }
            });
            req.on('end', () => { // 收完
                if (aborted) return; // 已中止
                parser.end().then(resolve).catch(reject); // 等文件关闭后 resolve
            });
            req.on('error', reject); // 网络错误
        });
        originalName = parser.fields.name || originalName; // 客户端可带一个 name 文本域作展示名
        size = parser.fileBytes; // 实际写入大小
    } else { // 裸二进制：curl -H "Content-Type: application/octet-stream" --data-binary @a.mp4
        size = await new Promise((resolve, reject) => { // 边收边写
            const ws = fs.createWriteStream(filePath); // 目标文件
            let bytes = 0; // 计数
            req.on('data', (chunk) => { // 数据
                bytes += chunk.length; // 累计
                if (bytes > MAX_UPLOAD_BYTES) { // 超限
                    req.destroy(); // 断开
                    ws.destroy(); // 关闭文件
                    reject(new Error('上传文件超过上限')); // 报错
                    return; // 结束
                }
                if (!ws.write(chunk)) { // 背压
                    req.pause(); // 暂停
                    ws.once('drain', () => req.resume()); // 恢复
                }
            });
            req.on('end', () => ws.end(() => resolve(bytes))); // 收完关闭并返回大小
            req.on('error', reject); // 网络错误
            ws.on('error', reject); // 磁盘错误
        });
    }

    if (!size || size < 1024) { // 太小肯定不是视频
        try {
            fs.unlinkSync(filePath);
        } catch (e) { /* 删不掉也不影响主流程 */
        }
        throw new Error('上传内容为空或过小，无法作为视频使用'); // 提示
    }

    // 上传完立刻探测一次，小程序拿到宽高/时长就能算列×行并显示状态栏
    const info = ffmpegTool.probeMedia(filePath);
    const record = {id, name: originalName, path: filePath, size, info, createdAt: Date.now()}; // 记录
    uploads.set(id, record); // 存进表，后续 /api/frame、/api/export 都用 id 引用
    return record; // 返回给路由层
}

/** 把 MediaInfo 转成小程序友好的 JSON（字段名用驼峰） */
function infoToJson(info) { // info 是 ffmpeg.MediaInfo 实例
    return {
        width: info.width, // 宽（已按旋转角度纠正）
        height: info.height, // 高
        duration: info.duration, // 容器时长（秒）
        videoDuration: info.videoDuration, // 视频流时长（秒）
        hasAudio: info.hasAudio, // 是否有音轨
        error: info.error || '', // 失败原因
    };
}

/**
 * 抓帧并发闸门：把 N 个抓帧任务排队，最多同时跑 FRAME_CONCURRENCY 个 ffmpeg。
 * 为什么需要：小程序 24fps 预览时请求很密集，不限制会瞬间拉起几十个 ffmpeg 把 CPU 打满。
 */
let frameRunning = 0; // 正在跑的数量
const frameQueue = []; // 等待队列
function runFrameTask(task) { // task 是返回 Promise 的函数
    return new Promise((resolve, reject) => { // 外层 Promise
        const start = () => { // 真正启动
            frameRunning++; // 计数 +1
            task().then((v) => {
                frameRunning--;
                next();
                resolve(v);
            }) // 成功
                .catch((e) => {
                    frameRunning--;
                    next();
                    reject(e);
                }); // 失败
        };
        const next = () => { // 从队列里取下一个
            if (frameQueue.length && frameRunning < FRAME_CONCURRENCY) frameQueue.shift()(); // 有空位就启动
        };
        if (frameRunning < FRAME_CONCURRENCY) start(); // 有空位立刻跑
        else frameQueue.push(start); // 否则排队（闭包捕获 resolve/reject）
    });
}

/**
 * 取第 i 帧的“列×行”RGB 网格；命中缓存直接返回，未命中调 ffmpeg 抓一帧。
 * 返回 Buffer（长度 rows*columns*3），失败返回 null。
 */
async function frameGrid(upload, columns, rows, frameIdx, fps) { // upload 是上传记录
    const key = `${upload.id}|${columns}|${frameIdx}|${fps}`; // 缓存键：列数/帧号变化都要换一份
    const hit = frameCache.get(key); // 查缓存
    if (hit) { // 命中
        frameCache.delete(key); // 先删再插，让它排到 Map 末尾（LRU 的“最近使用”）
        frameCache.set(key, hit); // 重新插入
        return hit; // 直接返回
    }
    const t = frameIdx / fps; // 帧号换算成时间点（秒）
    const buf = await runFrameTask(() => Promise.resolve(ffmpegTool.grabGrid(upload.path, columns, rows, t))); // 抓帧
    if (!buf) return null; // 抓取失败（例如时间点超过视频长度）
    frameCache.set(key, buf); // 写入缓存
    if (frameCache.size > FRAME_CACHE_MAX) { // 超容量
        const oldest = frameCache.keys().next().value; // 最早插入的那个键
        frameCache.delete(oldest); // 删掉（近似 LRU）
    }
    return buf; // 返回网格
}

/** HTML 转义：状态页里要展示用户文件名，必须转义防止 XSS */
function esc(s) { // 简单替换 5 个字符就够
    return String(s).replace(/[&<>"']/g, (c) => ({
        '&': '&amp;',
        '<': '&lt;',
        '>': '&gt;',
        '"': '&quot;',
        "'": '&#39;'
    }[c]));
}

/** 状态页：浏览器打开 http://127.0.0.1:17326/ 就能看到服务是否正常 */
function statusPage() { // 返回 HTML 字符串
    const ffmpeg = ffmpegTool.findFfmpeg(); // ffmpeg 绝对路径
    const ffprobe = ffmpegTool.findFfprobe(ffmpeg); // ffprobe 绝对路径
    const rows = [ // 表格行：key, value
        ['服务', SERVICE_NAME], // 服务名
        ['监听', `${HOST}:${PORT}`], // 地址
        ['版本', atlas.STYLE_NAME], // 版本
        ['ffmpeg', ffmpeg || '未找到（请设置 XU_FFMPEG 或安装 ffmpeg，或拷贝到 server/ffmpeg）'], // 关键依赖
        ['ffprobe', ffprobe || '未找到（导出后的时长校验会退化为 ffmpeg 兜底）'], // 关键依赖
        ['图集', `${atlas.GLYPH_COUNT} 字符 × ${atlas.CELL_W}×${atlas.CELL_H} 蒙版（${atlas.GLYPH_COUNT * atlas.CELL_W * atlas.CELL_H} 字节）+ 查找表 ${atlas.LOOKUP.length} 字节`], // 数据自检
        ['上传目录', UPLOAD_DIR], // 排障用
        ['输出目录', OUTPUT_DIR], // 排障用
        ['上传上限', `${(MAX_UPLOAD_BYTES / 1048576).toFixed(0)} MB`], // 上限
        ['上传/任务数', `${uploads.size} / ${jobs.size}`], // 运行状态
    ];
    return `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>徐某 ASCII 导出服务</title>
<style>body{font:14px/1.7 -apple-system,"Microsoft YaHei",sans-serif;margin:0;padding:24px;background:#111;color:#ddd}
h1{font-size:18px}table{border-collapse:collapse;margin-top:12px}td{padding:4px 12px 4px 0;vertical-align:top}
td:first-child{color:#888;white-space:nowrap}code{color:#6cf}pre{background:#1b1b1b;padding:12px;overflow:auto;border-radius:6px}</style></head>
<body><h1>徐某 ASCII 字符视频导出服务 · 微信小程序版</h1>
<table>${rows.map(([k, v]) => `<tr><td>${esc(k)}</td><td>${esc(v)}</td></tr>`).join('')}</table>
<p>接口：<code>/api/health</code> <code>/api/probe</code> <code>/api/upload</code> <code>/api/export</code>
<code>/api/job</code> <code>/api/cancel</code> <code>/api/download</code> <code>/api/frame</code></p>
<pre>curl http://127.0.0.1:${PORT}/api/health
curl -F "file=@d:/test.mp4" http://127.0.0.1:${PORT}/api/upload
curl -X POST -H "Content-Type: application/json" -d '{"id":"UPLOAD_ID","columns":300,"fps":24}' http://127.0.0.1:${PORT}/api/export
curl "http://127.0.0.1:${PORT}/api/job?id=JOB_ID"</pre>
</body></html>`; // 拼出整页
}

/**
 * 路由分发：所有请求先到这里，再按 method + pathname 分流。
 * 用 async 包裹，任何抛出的异常都统一转成 500 JSON，避免进程崩溃。
 */
async function route(req, res) { // req/res 是 Node 原生对象
    const url = new URL(req.url, `http://${req.headers.host || '127.0.0.1'}`); // 解析出 pathname 与 query
    const pathname = url.pathname.replace(/\/+$/, '') || '/'; // 去掉尾部斜杠，'/' 特殊处理
    const method = req.method.toUpperCase(); // 统一大写

    // 首页：状态页
    if (pathname === '/' && method === 'GET') { // 只接受 GET
        const html = Buffer.from(statusPage(), 'utf8'); // 生成页面
        res.writeHead(200, {'Content-Type': 'text/html; charset=utf-8', 'Content-Length': html.length}); // 头
        res.end(html); // 输出
        return; // 结束
    }

    // 健康检查：小程序启动时用它判断“导出服务是否可用”
    if (pathname === '/api/health' && method === 'GET') { // GET 即可
        const ffmpeg = ffmpegTool.findFfmpeg(); // 每次现查，用户中途装 ffmpeg 也能立刻生效
        sendJson(res, 200, { // 返回服务信息
            ok: !!ffmpeg, // 没有 ffmpeg 也返回 200，但 ok=false，小程序据此提示
            service: SERVICE_NAME, // 服务名
            version: atlas.STYLE_NAME, // 版本
            detail: atlas.STYLE_DETAIL, // 版本说明（“关于”里展示）
            ffmpeg, // ffmpeg 路径
            ffprobe: ffmpegTool.findFfprobe(ffmpeg), // ffprobe 路径
            host: HOST, // 监听地址
            port: PORT, // 端口
            upload: {dir: UPLOAD_DIR, maxBytes: MAX_UPLOAD_BYTES, count: uploads.size}, // 上传信息
            output: {dir: OUTPUT_DIR, count: fs.readdirSync(OUTPUT_DIR).length}, // 输出信息
            jobs: jobs.size, // 任务数
            cell: {w: atlas.CELL_W, h: atlas.CELL_H}, // 字符格尺寸
            columns: {min: ascii.MIN_COLUMNS, max: ascii.MAX_COLUMNS}, // 列数范围
        });
        return; // 结束
    }

    // 媒体探测：?id= 查上传记录，?path= 查磁盘上的文件（限制在 uploads/output 内）
    if (pathname === '/api/probe' && method === 'GET') { // GET
        const id = url.searchParams.get('id'); // 上传 ID
        if (id) { // 按 ID 查
            const upload = uploads.get(id); // 取记录
            if (!upload) return sendJson(res, 404, {ok: false, error: '上传记录不存在（服务可能重启过，请重新上传）'}); // 404
            // 重新探测：源文件可能在导出期间被替换/删除
            upload.info = ffmpegTool.probeMedia(upload.path); // 更新信息
            return sendJson(res, 200, {
                ok: true,
                id,
                name: upload.name,
                size: upload.size,
                info: infoToJson(upload.info)
            }); // 返回
        }
        const p = url.searchParams.get('path'); // 直接给路径（自测用）
        if (!p) return sendJson(res, 400, {ok: false, error: '缺少 id 或 path 参数'}); // 参数校验
        const abs = path.resolve(p); // 规范化，消除 ../
        const allowed = [path.resolve(UPLOAD_DIR), path.resolve(OUTPUT_DIR)]; // 白名单目录
        if (!allowed.some((d) => abs.startsWith(d + path.sep))) { // 不在白名单里就拒绝，防路径穿越
            return sendJson(res, 403, {ok: false, error: '只允许探测 uploads/ 与 output/ 目录内的文件'}); // 403
        }
        if (!fs.existsSync(abs)) return sendJson(res, 404, {ok: false, error: '文件不存在'}); // 文件不存在
        const info = ffmpegTool.probeMedia(abs); // 探测
        return sendJson(res, 200, {ok: info.width > 0, path: abs, info: infoToJson(info)}); // 返回
    }

    // 上传：multipart（小程序）或裸二进制（curl 自测）
    if (pathname === '/api/upload' && method === 'POST') { // POST
        const record = await handleUpload(req, url); // 交给上传处理
        // 顺便算好这个视频在默认 300 列下的行列数，小程序端拿到就能直接画
        const rows = ascii.rowCount(record.info.width, record.info.height, 300); // 行数
        sendJson(res, 200, { // 返回
            ok: record.info.width > 0, // 有视频流才算成功
            id: record.id, // 上传 ID
            name: record.name, // 原名
            size: record.size, // 字节数
            info: infoToJson(record.info), // 媒体信息
            rows300: rows, // 300 列时的行数
            out300: rows > 0 ? {width: 300 * atlas.CELL_W, height: rows * atlas.CELL_H} : null, // 300 列时的输出尺寸
            warning: record.info.width > 0 ? '' : ('无法读取视频信息：' + (record.info.error || '未知原因')), // 提示
        });
        return; // 结束
    }

    // 创建导出任务
    if (pathname === '/api/export' && method === 'POST') { // POST + JSON
        const body = await readJsonBody(req); // 读参数
        const upload = uploads.get(String(body.id || '')); // 找上传记录
        if (!upload) return sendJson(res, 404, {ok: false, error: '上传记录不存在，请重新上传源视频'}); // 404
        if (!(upload.info.width > 0)) return sendJson(res, 400, {ok: false, error: '源文件没有可用的视频流'}); // 校验
        // 参数归一化：全部服务端再夹一次，客户端传什么都安全
        const columns = clampInt(body.columns, ascii.MIN_COLUMNS, ascii.MAX_COLUMNS, 300); // 列数 10~800
        const fps = clampInt(body.fps, 1, 60, 24); // 帧率 1~60
        const quality = clampInt(body.quality, 0, 2, 1); // 质量三档
        const hevc = !!body.hevc; // H.265
        const matroska = !!body.matroska; // MKV 封装
        const fillBackground = body.fillBackground === undefined ? true : !!body.fillBackground; // 背景填充
        const includeAudio = body.includeAudio === undefined ? true : !!body.includeAudio; // 保留音频
        const encoder = ['auto', 'cpu', 'nvenc', 'qsv', 'amf'].includes(String(body.encoder)) ? String(body.encoder) : 'auto'; // 编码器偏好
        const ext = matroska ? '.mkv' : '.mp4'; // 扩展名
        // 输出文件名：源名去扩展名 + _ascii + 扩展名；同名由 ffmpeg.js 的 uniquePath 自动加 _1
        const baseName = path.basename(upload.name, path.extname(upload.name)).replace(/[\\/:*?"<>|]/g, '_').slice(0, 60) || 'xu-ascii'; // 清掉非法字符
        const outputPath = path.join(OUTPUT_DIR, `${baseName}_ascii${ext}`); // 固定基名，便于验证“同名 _1”
        const cfg = {
            inputPath: upload.path,
            outputPath,
            columns,
            fps,
            encoderPreference: encoder,
            hevc,
            quality,
            fillBackground,
            matroska,
            includeAudio
        }; // 与 python 版字段一一对应
        const jobId = newId(); // 任务 ID
        const rows = ascii.rowCount(upload.info.width, upload.info.height, columns); // 行数
        const job = { // 任务对象
            id: jobId, // ID
            uploadId: upload.id, // 关联上传
            cfg, // 导出参数
            status: 'running', // running | done | failed | cancelled
            frames: 0, // 已渲染帧数
            expected: Math.round(upload.info.duration * fps), // 期望帧数（用于进度与截断校验）
            message: '任务已创建，等待编码器检测', // 进度文字
            result: null, // 成功后的产物信息
            error: '', // 失败原因
            token: {cancelled: false}, // 取消令牌（ffmpeg.js 每帧检查）
            createdAt: Date.now(), // 创建时间
            startedAt: Date.now(), // 开始时间
            out: {columns, rows, width: columns * atlas.CELL_W, height: rows * atlas.CELL_H}, // 输出尺寸
        };
        jobs.set(jobId, job); // 入表
        // 异步跑导出：不 await，立刻返回 jobId，小程序靠 /api/job 轮询
        (async () => { // 立即执行函数
            try { // 捕获所有异常
                const r = await ffmpegTool.exportVideo(cfg, (frames, expected, message) => { // 进度回调
                    job.frames = frames; // 更新帧数
                    job.expected = expected; // 更新期望
                    job.message = message; // 更新文字
                }, job.token); // 取消令牌
                const st = fs.statSync(r.target); // 产物大小
                job.status = 'done'; // 状态
                job.frames = r.frames; // 最终帧数
                job.expected = r.frames; // 进度条拉满
                job.message = `导出完成，共 ${r.frames} 帧`; // 文案
                job.result = { // 产物信息
                    name: path.basename(r.target), // 文件名（可能带 _1）
                    size: st.size, // 字节数
                    encoder: r.encoder, // 实际使用的编码器
                    frames: r.frames, // 帧数
                    width: r.width, // 宽
                    height: r.height, // 高
                    duration: r.duration, // 时长（秒）
                    url: `/api/download?id=${jobId}`, // 下载地址（相对路径，小程序拼上 baseUrl）
                };
                job.finishedAt = Date.now(); // 完成时间
                console.log(`[徐某] 任务 ${jobId} 完成：${path.basename(r.target)}（${r.encoder}，${r.frames} 帧）`); // 日志
            } catch (err) { // 失败或取消
                if (err && err.name === 'Cancelled') { // 用户取消
                    job.status = 'cancelled'; // 状态
                    job.message = '已取消导出'; // 文案
                } else { // 真失败
                    job.status = 'failed'; // 状态
                    job.error = (err && err.message) ? err.message : String(err); // 原因
                    job.message = '导出失败：' + job.error; // 文案
                    console.error(`[徐某] 任务 ${jobId} 失败：`, job.error); // 日志
                }
                job.finishedAt = Date.now(); // 结束时间
            }
        })();
        return sendJson(res, 200, {
            ok: true,
            jobId,
            out: job.out,
            expected: job.expected,
            name: path.basename(outputPath)
        }); // 立刻返回
    }

    // 查询任务进度
    if (pathname === '/api/job' && method === 'GET') { // GET
        const id = url.searchParams.get('id'); // 任务 ID
        const job = jobs.get(String(id || '')); // 取任务
        if (!job) return sendJson(res, 404, {ok: false, error: '任务不存在（服务可能重启过）'}); // 404
        const total = Math.max(1, job.expected); // 分母保护
        sendJson(res, 200, { // 返回
            ok: true, // 请求成功（任务本身失败看 status）
            id: job.id, // 任务 ID
            status: job.status, // 状态
            frames: job.frames, // 已渲染帧数
            expected: job.expected, // 期望帧数
            percent: Math.min(100, Math.round(job.frames / total * 100)), // 百分比
            message: job.message, // 进度文字
            error: job.error, // 失败原因
            result: job.result, // 产物（done 时非空）
            out: job.out, // 输出尺寸
            elapsed: Math.round(((job.finishedAt || Date.now()) - job.startedAt) / 1000), // 已耗时（秒）
        });
        return; // 结束
    }

    // 取消任务
    if (pathname === '/api/cancel' && method === 'POST') { // POST
        const body = await readJsonBody(req); // 读参数
        const job = jobs.get(String(body.id || '')); // 找任务
        if (!job) return sendJson(res, 404, {ok: false, error: '任务不存在'}); // 404
        job.token.cancelled = true; // 置取消位，ffmpeg.js 下一帧就会抛 Cancelled 并清理临时文件
        job.message = '正在取消…'; // 文案
        sendJson(res, 200, {ok: true, id: job.id, status: job.status}); // 立即返回，状态由轮询确认
        return; // 结束
    }

    // 下载结果：只允许当前 job 的产物，且必须落在 output/ 内
    if (pathname === '/api/download' && method === 'GET') { // GET
        const job = jobs.get(String(url.searchParams.get('id') || '')); // 取任务
        if (!job || !job.result) return sendJson(res, 404, {ok: false, error: '结果不存在或任务未完成'}); // 404
        const file = path.resolve(path.join(OUTPUT_DIR, job.result.name)); // 用文件名重新拼路径（不信 result 里的绝对路径）
        if (!file.startsWith(path.resolve(OUTPUT_DIR) + path.sep)) return sendJson(res, 403, {
            ok: false,
            error: '非法路径'
        }); // 防穿越
        if (!fs.existsSync(file)) return sendJson(res, 404, {ok: false, error: '文件已被删除'}); // 文件没了
        const st = fs.statSync(file); // 大小
        // Content-Disposition 用 RFC 5987 的 filename* 传中文名，否则中文会变乱码
        res.writeHead(200, {
            'Content-Type': /\.mkv$/i.test(file) ? 'video/x-matroska' : 'video/mp4', // 类型
            'Content-Length': st.size, // 长度：小程序下载进度才准
            'Content-Disposition': `attachment; filename="xu-ascii${path.extname(file)}"; filename*=UTF-8''${encodeURIComponent(path.basename(file))}`, // 文件名
            'Access-Control-Allow-Origin': '*', // 便于浏览器直接下载
        });
        fs.createReadStream(file).pipe(res); // 流式发送，不整文件读进内存
        return; // 结束
    }

    // 抓帧：返回“列×行”原始 RGB 网格（二进制），小程序拿去 putImageData
    if (pathname === '/api/frame' && method === 'GET') { // GET
        const id = url.searchParams.get('id'); // 上传 ID
        const upload = uploads.get(String(id || '')); // 上传记录
        if (!upload) return sendJson(res, 404, {ok: false, error: '上传记录不存在'}); // 404
        if (!(upload.info.width > 0)) return sendJson(res, 400, {ok: false, error: '源文件没有可用的视频流'}); // 校验
        const columns = clampInt(url.searchParams.get('columns'), ascii.MIN_COLUMNS, ascii.MAX_COLUMNS, 300); // 列数
        const fps = clampInt(url.searchParams.get('fps'), 1, 60, 12); // 预览帧率（用于帧号→时间换算）
        const rows = ascii.rowCount(upload.info.width, upload.info.height, columns); // 行数
        // 帧号：优先用 i（整数），没有就按 t 换算
        let idx = parseInt(url.searchParams.get('i'), 10); // 整数帧号
        if (!Number.isFinite(idx)) { // 没给 i
            const t = parseFloat(url.searchParams.get('t')); // 用时间点换算
            idx = Number.isFinite(t) ? Math.round(t * fps) : 0; // 取最接近的帧
        }
        idx = Math.max(0, idx); // 不允许负数
        // 超出时长就夹到倒数一帧：末帧号 = 时长×帧率，那个时间点正好越过结尾，用 -ss 抓不到帧
        const maxIdx = upload.info.duration > 0 ? Math.floor(upload.info.duration * fps) : Number.MAX_SAFE_INTEGER; // 末帧号
        if (maxIdx > 0 && idx >= maxIdx) idx = maxIdx - 1; // 退一帧，保证一定能抓到画面
        const grid = await frameGrid(upload, columns, rows, idx, fps); // 抓帧（带缓存与并发限制）
        if (!grid) return sendJson(res, 500, {ok: false, error: '抓帧失败（时间点超出范围或解码出错）'}); // 失败
        // 直接返回二进制，比 base64 省 33% 流量，小程序用 responseType:'arraybuffer' 接收
        res.writeHead(200, {
            'Content-Type': 'application/octet-stream', // 二进制
            'Content-Length': grid.length, // 长度
            'X-Columns': String(columns), // 列数：小程序据此校验
            'X-Rows': String(rows), // 行数
            'X-Frame': String(idx), // 实际帧号
            'Cache-Control': 'no-store', // 不要被中间层缓存
            'Access-Control-Allow-Origin': '*', // 便于自测
        });
        res.end(grid); // 发送
        return; // 结束
    }

    // 未知接口
    sendJson(res, 404, {ok: false, error: `未知接口 ${method} ${pathname}`}); // 统一 404
}

// 创建 HTTP 服务：所有请求交给 route()，异常统一兜住，保证服务不会因单个请求挂掉
const server = http.createServer((req, res) => { // 请求回调
    // 记录访问日志（只在终端，不写文件，避免长时间运行把磁盘写满）
    console.log(`[徐某] ${new Date().toLocaleTimeString()} ${req.method} ${req.url.slice(0, 120)}`); // 一行一条
    route(req, res).catch((err) => { // 捕获 route 内的所有异常
        console.error('[徐某] 请求处理失败：', err && err.message ? err.message : err); // 打印原因
        if (!res.headersSent) sendJson(res, 500, {ok: false, error: (err && err.message) || '服务内部错误'}); // 返回 500
        else res.end(); // 已经发过头就只能断开
    });
});

// 上传超时保护：长视频上传可能很慢，给 30 分钟；普通请求 2 分钟
server.requestTimeout = 30 * 60 * 1000; // Node 18+ 的整请求超时
server.headersTimeout = 60 * 1000; // 头部超时压短，防慢速攻击

// 定时清理：已完成超过 1 小时的任务与超过 6 小时的上传记录，避免内存无限增长
const cleanupTimer = setInterval(() => { // 每 10 分钟跑一次
    const now = Date.now(); // 当前时间
    for (const [id, job] of jobs) { // 遍历任务
        if (job.finishedAt && now - job.finishedAt > 3600 * 1000) jobs.delete(id); // 超过 1 小时删掉
    }
    for (const [id, up] of uploads) { // 遍历上传
        if (now - up.createdAt > 6 * 3600 * 1000) { // 超过 6 小时
            uploads.delete(id); // 删记录
            // 源文件保留在磁盘上（便于重新导出），只在记录里删，避免误删用户文件
        }
    }
}, 10 * 60 * 1000); // 10 分钟
cleanupTimer.unref(); // 不阻止进程退出

// 启动监听
server.listen(PORT, HOST, () => { // 绑定 0.0.0.0 才能在局域网被手机访问
    const ffmpeg = ffmpegTool.findFfmpeg(); // 启动时自检一次 ffmpeg
    console.log('=================================================='); // 横幅
    console.log(` ${SERVICE_NAME}`); // 服务名
    console.log(` 监听：http://${HOST}:${PORT}/`); // 地址
    console.log(` 本机：http://127.0.0.1:${PORT}/api/health`); // 本机健康检查
    console.log(` ffmpeg：${ffmpeg || '未找到！请设置环境变量 XU_FFMPEG 或安装 ffmpeg'}`); // 依赖状态
    console.log(` 上传：${UPLOAD_DIR}`); // 目录
    console.log(` 输出：${OUTPUT_DIR}`); // 目录
    console.log('=================================================='); // 横幅
});

// 优雅退出：Ctrl+C 时关服务（正在跑的子进程由 ffmpeg.js 的 killProc 在任务取消时清理）
process.on('SIGINT', () => { // Ctrl+C
    console.log('\n[徐某] 收到中断信号，服务退出'); // 提示
    server.close(() => process.exit(0)); // 关闭监听后退出
    setTimeout(() => process.exit(0), 1500).unref(); // 兜底：1.5 秒后强制退出
});
