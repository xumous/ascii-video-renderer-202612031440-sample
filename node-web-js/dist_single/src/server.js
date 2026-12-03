'use strict'; // 严格模式：服务端处理外部输入，严格模式能避免隐式全局变量污染进程
// ↑ 只作用于本文件

/**
 * 徐某 ASCII 字符视频播放/导出器 —— Node.js 网页版 HTTP 服务
 *
 * 职责（对应 Python 桌面版的 GUI + 控制层）：
 *   1. 静态页面：/ → index.html，/app.js，/style.css，/atlas.js（前端内嵌图集）；
 *   2. 媒体输入：multipart 上传到 uploads/，或直接传入服务器本地绝对路径；
 *   3. 探测：ffprobe 优先，ffmpeg -i 文本兜底（见 ffmpeg.js）；
 *   4. 播放：-re 解码成 列×行 rawvideo，只保留最新一帧，前端轮询 /api/frame 绘制；
 *   5. 原声：/api/media 支持 HTTP Range，浏览器 <audio> 直接播放；
 *   6. 导出：调用 ffmpeg.exportVideo 双管道流式渲染，进度轮询 + 取消；
 *   7. 导出 TXT、结果下载、输出目录列表；
 *   8. 安全：只允许 uploads/、output/ 与用户显式传入的绝对路径，拒绝路径穿越。
 *
 * 端口：SPEC 规定网页版监听 0.0.0.0:17321（非常用端口）。
 */

// HTTP 模块：Node 自带，不引第三方 Web 框架
const http = require('http'); // createServer
// 文件系统模块
const fs = require('fs'); // 同步 API 用于小文件/目录操作，流 API 用于大文件传输
// 路径模块
const path = require('path'); // 跨平台路径处理
// 播放引擎
const {XuPlaybackEngine} = require('./playback'); // 解码并用 -re 限速
// ffmpeg 工具层
const ff = require('./ffmpeg'); // 探测/编码/导出
// 渲染算法（行数换算、TXT 生成）
const ascii = require('./ascii'); // 与前端逐像素一致的算法
// 图集模块（版本说明文字在这里）
const atlas = require('./atlas'); // STYLE_NAME / STYLE_DETAIL

// 监听地址：0.0.0.0 表示同时接受本机与局域网访问（SPEC 硬性要求）
const HOST = '0.0.0.0'; // 不能写成 127.0.0.1，否则局域网访问不到
// 监听端口：17321 是 SPEC 为本版本分配的非常用端口
const PORT = 17321; // 与 node-web-vue(17322) 等兄弟版本区分

// 版本根目录（node-web-js/）
const ROOT_DIR = ff.appRoot(); // src 的上一级
// 上传目录：所有上传文件落在这里，也是允许读取的白名单目录之一
const UPLOAD_DIR = path.join(ROOT_DIR, 'uploads'); // 例如 D:\...\node-web-js\uploads
// 输出目录：导出视频/TXT 只允许写到这里
const OUTPUT_DIR = path.join(ROOT_DIR, 'output'); // 例如 D:\...\node-web-js\output
// 前端静态资源目录
const PUBLIC_DIR = path.join(ROOT_DIR, 'src', 'public'); // index.html 所在目录

// 启动时确保两个目录存在（首次运行不会因为目录缺失而报错）
function ensureDirs() { // 无返回值
    // 逐个检查
    for (const dir of [UPLOAD_DIR, OUTPUT_DIR]) { // 两个目录都要
        // 不存在就递归创建
        if (!fs.existsSync(dir)) fs.mkdirSync(dir, {recursive: true}); // recursive 等价 mkdir -p
    }
}

// 立即执行一次
ensureDirs(); // 模块加载时创建目录

// 全局唯一的播放引擎实例（单用户网页演示，单实例足够，也避免多进程抢 ffmpeg）
const engine = new XuPlaybackEngine(); // 构造即初始化字段

// 导出任务表：id → 任务状态对象；用 Map 保证插入顺序
const jobs = new Map(); // 任务不落盘，进程重启即清空
// 任务自增序号
let jobSeq = 0; // 每次导出 +1

// 导出编码器实测结果缓存（探测一次要几秒，缓存起来避免每次请求都卡）
let encoderCache = null; // null 表示还没测过

/**
 * 统一的 JSON 响应。
 */
function sendJson(res, code, obj) { // 参数：响应对象、状态码、任意可序列化对象
    // 序列化成 UTF-8 字节
    const body = Buffer.from(JSON.stringify(obj), 'utf8'); // 中文不会乱码
    // 写响应头：JSON 用 charset=utf-8 声明编码
    res.writeHead(code, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': body.length,
        'Cache-Control': 'no-store'
    }); // no-store 防止浏览器缓存状态
    // 发送响应体
    res.end(body); // 结束请求
}

/**
 * 统一的错误响应（保证前端拿到的永远是 {ok:false,error:"中文原因"}）。
 */
function sendError(res, code, message) { // 参数：状态码、中文原因
    // 复用 sendJson
    sendJson(res, code, {ok: false, error: String(message || '未知错误')}); // 字符串化，避免 undefined
}

/**
 * 判断 child 是否位于 parent 目录之内（防止 ../ 路径穿越）。
 * 用 path.relative 而不是字符串 startsWith：后者会把 /output2 误判为 /output 的子路径。
 */
function isInside(parent, child) { // 返回布尔
    // 计算相对路径
    const rel = path.relative(parent, child); // 例如 "..\\windows\\system32"
    // 空串表示同一个目录，也算在内
    if (rel === '') return true; // 相等
    // 以 .. 开头或仍是绝对路径（跨盘符）说明不在内部
    return !rel.startsWith('..') && !path.isAbsolute(rel); // 布尔
}

/**
 * 读取请求体（限制大小，防止有人用超大 JSON 打爆内存）。
 */
function readBody(req, limitBytes = 1024 * 1024) { // 默认 1MB
    // 用 Promise 包装事件式 API
    return new Promise((resolve, reject) => { // 返回
        // 分块收集
        const chunks = []; // 数组
        // 已接收字节数
        let size = 0; // 累计
        // 收到数据
        req.on('data', (chunk) => { // 每个 chunk
            // 累加长度
            size += chunk.length; // 统计
            // 超过上限直接拒绝并销毁连接
            if (size > limitBytes) { // 超限
                // 报错
                reject(new Error('请求体过大')); // 中文原因
                // 销毁请求流
                req.destroy(); // 停止接收
                // 结束回调
                return; // 不再收集
            }
            // 收集
            chunks.push(chunk); // 追加
        }); // data 结束
        // 接收完毕
        req.on('end', () => resolve(Buffer.concat(chunks))); // 拼接返回
        // 网络错误
        req.on('error', reject); // 透传
    }); // Promise 结束
}

/**
 * 读取并解析 JSON 请求体；空体返回空对象。
 */
async function readJson(req) { // async
    // 先拿原始字节
    const buf = await readBody(req); // 可能为空
    // 空体直接返回空对象，方便调用方统一处理
    if (!buf.length) return {}; // 无参数请求
    // 解析 JSON；格式错误抛给上层变成 400
    try { // try 保护
        return JSON.parse(buf.toString('utf8')); // 解析
    } catch (e) { // 解析失败
        // 抛出可读错误
        throw new Error('请求体不是合法 JSON'); // 中文
    }
}

/**
 * 根据扩展名返回 MIME 类型（静态资源与媒体流都要用）。
 */
function mimeOf(filePath) { // 返回字符串
    // 统一小写扩展名
    const ext = path.extname(filePath).toLowerCase(); // 例如 ".mp4"
    // 查表
    const table = { // 常用类型足够
        '.html': 'text/html; charset=utf-8', // 页面
        '.js': 'text/javascript; charset=utf-8', // 脚本
        '.css': 'text/css; charset=utf-8', // 样式
        '.json': 'application/json; charset=utf-8', // 数据
        '.png': 'image/png', // 图片
        '.jpg': 'image/jpeg', // 图片
        '.jpeg': 'image/jpeg', // 图片
        '.ico': 'image/x-icon', // 图标
        '.mp4': 'video/mp4', // MP4
        '.m4v': 'video/mp4', // M4V
        '.mkv': 'video/x-matroska', // MKV
        '.webm': 'video/webm', // WebM
        '.avi': 'video/x-msvideo', // AVI
        '.mov': 'video/quicktime', // MOV
        '.wmv': 'video/x-ms-wmv', // WMV
        '.flv': 'video/x-flv', // FLV
        '.mp3': 'audio/mpeg', // MP3
        '.m4a': 'audio/mp4', // M4A
        '.aac': 'audio/aac', // AAC
        '.wav': 'audio/wav', // WAV
        '.ogg': 'audio/ogg', // OGG
        '.txt': 'text/plain; charset=utf-8', // 文本
    }; // 表结束
    // 命中就返回，否则用二进制流
    return table[ext] || 'application/octet-stream'; // 兜底
}

/**
 * 把文件名清洗成安全的名字：去掉目录部分与 Windows 非法字符。
 * 为什么必须清洗：浏览器可能传来 "../../windows/system32/x.exe" 这种文件名。
 */
function safeName(name) { // 返回安全文件名
    // 先取最后一段（去掉任何目录成分）
    let base = path.basename(String(name || '')); // 例如 "a.mp4"
    // 替换 Windows 非法字符与控制字符
    base = base.replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_'); // 统一换成下划线
    // 去掉首尾空格和点（Windows 不允许文件名以点结尾）
    base = base.replace(/^[\s.]+|[\s.]+$/g, ''); // 清理
    // 还是空就用默认名
    if (!base) base = 'upload.bin'; // 兜底
    // 限制长度，避免超出文件系统上限
    if (base.length > 120) { // 太长
        // 保留扩展名，截断主名
        const ext = path.extname(base); // 扩展名
        // 截断
        base = base.slice(0, 120 - ext.length) + ext; // 拼回
    }
    // 返回
    return base; // 安全名称
}

/**
 * 解析 multipart/form-data 的单个 part 头，取出 name 与 filename。
 */
function parsePartHeaders(headerText) { // 返回 {name, filename}
    // 结果对象
    const out = {name: '', filename: ''}; // 默认空
    // 逐行解析（头块用 \r\n 分隔）
    for (const line of headerText.split('\r\n')) { // 每行形如 Content-Disposition: form-data; name="file"
        // 跳过空行
        if (!line) continue; // 空行
        // 冒号前是头名
        const idx = line.indexOf(':'); // 第一个冒号
        // 没有冒号说明不是合法头
        if (idx < 0) continue; // 跳过
        // 头名小写便于比较
        const key = line.slice(0, idx).trim().toLowerCase(); // 例如 "content-disposition"
        // 头值
        const val = line.slice(idx + 1).trim(); // 去掉前导空格
        // 只关心 Content-Disposition
        if (key === 'content-disposition') { // 表单字段描述
            // 普通 name="xxx"
            const nm = /name="([^"]*)"/.exec(val); // 捕获
            // 命中就记录
            if (nm) out.name = nm[1]; // 字段名
            // 普通 filename="xxx"（浏览器通常用 UTF-8 原始字节塞进这里）
            const fn = /filename="([^"]*)"/.exec(val); // 捕获
            // 命中就记录
            if (fn) out.filename = fn[1]; // 原始文件名
            // RFC 5987 的 filename*=UTF-8''xxx 形式优先
            const fnStar = /filename\*=UTF-8''([^;\r\n]+)/.exec(val); // 捕获
            // 命中就覆盖（更标准）
            if (fnStar) { // 有扩展形式
                // decodeURIComponent 可能抛异常，这里保护一下
                try {
                    out.filename = decodeURIComponent(fnStar[1]);
                } catch (e) { /* 保持原值 */
                } // 解码失败忽略
            }
        }
    }
    // 返回
    return out; // 结果
}

/**
 * 流式解析 multipart/form-data，把文件写进 uploads/，字段放进内存。
 * 为什么手写解析：项目要求零第三方依赖，而 busboy/formidable 都是 npm 包。
 * 为什么流式：视频可能有几个 GB，整包读进内存会直接把 Node 撑爆。
 *
 * @returns {Promise<{fields:object, files:Array}>}
 */
async function parseMultipart(req, boundary) { // async
    // 每个 part 之间的分隔符是 CRLF + "--" + boundary
    const delim = Buffer.from('\r\n--' + boundary); // 关键分隔串
    // 头块结束标记
    const HEAD_END = Buffer.from('\r\n\r\n'); // 空行
    // 普通字段集合
    const fields = {}; // name → string
    // 文件列表
    const files = []; // 每个元素 {name, filename, path, size}
    // 滚动缓冲：预置一个 CRLF，让“文件最开始的分隔符”也能被 delim 检索到（经典技巧）
    let buf = Buffer.from('\r\n'); // 初始值
    // 状态机：start(找第一个分隔符) → after(分隔符后) → headers(读头) → body(读内容) → done
    let state = 'start'; // 初始状态
    // 当前文件写流
    let sink = null; // 仅在文件 part 时非空
    // 当前 part 的描述
    let cur = null; // {name, filename, kind, path}
    // 当前字段已收到的字节
    let fieldBuf = null; // 仅字段 part 时非空
    // 是否已经遇到结束分隔符
    let done = false; // 标记

    // 把数据写到当前文件流，并处理背压（返回 false 时等 drain）
    const writeOut = async (data) => { // async
        // 空数据直接返回
        if (!data || !data.length) return; // 没内容
        // 只有文件 part 才需要写盘
        if (!sink) return; // 字段由 fieldBuf 收集
        // 累计大小，便于前端显示/校验
        cur.size += data.length; // 字节数
        // 写入文件流
        const ok = sink.write(data); // false 表示内核缓冲已满
        // 缓冲满就等排空，避免大文件把内存吃掉
        if (!ok) await new Promise((resolve) => sink.once('drain', resolve)); // 等待
    };

    // 结束当前 part：文件收尾 or 字段落值
    const closePart = async () => { // async
        // 没有 part 就返回
        if (!cur) return; // 防御
        // 文件 part
        if (cur.kind === 'file') { // 有写流
            // 等文件流彻底关闭，保证字节全部落盘
            await new Promise((resolve) => sink.end(resolve)); // end 的回调在 flush 后触发
            // 记录到文件列表
            files.push({name: cur.name, filename: cur.filename, path: cur.path, size: cur.size}); // 结果
            // 清空写流
            sink = null; // 置空
        } else { // 字段 part
            // 存成 UTF-8 字符串（列数、帧率等都是 ASCII，中文说明也能正常保存）
            fields[cur.name] = fieldBuf.toString('utf8'); // 落值
            // 清空字段缓冲
            fieldBuf = null; // 置空
        }
        // 清空 current
        cur = null; // 置空
    };

    // 消费滚动缓冲，能推进多少推进多少
    const consume = async () => { // async
        // 循环直到需要更多数据
        for (; ;) { // 死循环 + return 退出
            // 阶段 1：寻找第一个分隔符（忽略前导垃圾）
            if (state === 'start') { // 起始
                // 缓冲过大说明根本没有分隔符，直接报错，防止内存被撑爆
                if (buf.length > 64 * 1024) throw new Error('multipart 数据格式错误'); // 保护
                // 查找分隔符
                const i = buf.indexOf(delim); // -1 表示还没到
                // 没找到就等更多数据
                if (i < 0) return; // 需要更多字节
                // 丢弃分隔符及之前的内容
                buf = buf.subarray(i + delim.length); // 剩余
                // 进入“分隔符后”状态
                state = 'after'; // 状态推进
                // 继续处理
                continue; // 下一轮
            }
            // 阶段 2：分隔符后面要么是 "--"（整体结束），要么是 CRLF（还有一个 part）
            if (state === 'after') { // 分隔符后
                // 至少要 2 个字节才能判断
                if (buf.length < 2) return; // 等待
                // "--" 表示传输结束
                if (buf[0] === 0x2d && buf[1] === 0x2d) { // 0x2d 就是 '-'
                    // 标记结束
                    done = true; // 完成
                    // 清空缓冲
                    buf = Buffer.alloc(0); // 释放
                    // 退出消费循环
                    return; // 结束
                }
                // 正常情况是 CRLF
                if (buf[0] === 0x0d && buf[1] === 0x0a) { // \r\n
                    // 跳过 CRLF
                    buf = buf.subarray(2); // 剩余
                    // 进入读头状态
                    state = 'headers'; // 状态推进
                    // 继续
                    continue; // 下一轮
                }
                // 既不是 -- 也不是 CRLF，说明 boundary 解析错位
                throw new Error('multipart 分隔符异常'); // 报错
            }
            // 阶段 3：读取 part 头
            if (state === 'headers') { // 读头
                // 查找 \r\n\r\n
                const i = buf.indexOf(HEAD_END); // 头块结束位置
                // 没找全就等
                if (i < 0) return; // 等待
                // 头块内容按 UTF-8 解码（中文文件名可能直接以 UTF-8 字节出现）
                const head = buf.subarray(0, i).toString('utf8'); // 头文本
                // 跳过 \r\n\r\n
                buf = buf.subarray(i + HEAD_END.length); // 剩余（已经进入正文）
                // 解析出字段名与文件名
                const info = parsePartHeaders(head); // {name, filename}
                // 有 filename 说明是文件
                if (info.filename) { // 文件 part
                    // 清洗文件名
                    const safe = safeName(info.filename); // 去掉目录成分
                    // 生成 uploads 下的唯一目标路径（同名自动 _1，不覆盖）
                    const target = ff.uniquePath(path.join(UPLOAD_DIR, safe)); // 唯一路径
                    // 创建写流
                    sink = fs.createWriteStream(target); // 落盘
                    // 写流出错（磁盘满/无权限）必须让整个上传失败
                    sink.on('error', () => { /* 由外层 try/catch 处理 */
                    }); // 避免未捕获事件
                    // 记录当前 part
                    cur = {
                        name: info.name || 'file',
                        filename: path.basename(target),
                        kind: 'file',
                        path: target,
                        size: 0
                    }; // 描述
                } else { // 普通字段
                    // 新建字段缓冲
                    fieldBuf = Buffer.alloc(0); // 空
                    // 记录字段名
                    cur = {name: info.name || '', kind: 'field'}; // 描述
                }
                // 进入读正文状态
                state = 'body'; // 状态推进
                // 继续
                continue; // 下一轮
            }
            // 阶段 4：读取 part 正文，直到遇到下一个分隔符
            if (state === 'body') { // 正文
                // 查找下一个分隔符
                const i = buf.indexOf(delim); // -1 表示还没到
                // 找到分隔符：正文到此为止
                if (i >= 0) { // 完整结尾
                    // 写出分隔符之前的全部字节
                    await writeOut(buf.subarray(0, i)); // 写盘/收字段
                    // 跳过分隔符
                    buf = buf.subarray(i + delim.length); // 剩余
                    // 收尾当前 part
                    await closePart(); // 关闭文件流/保存字段
                    // 回到“分隔符后”状态
                    state = 'after'; // 状态推进
                    // 继续
                    continue; // 下一轮
                }
                // 没找到分隔符：保留末尾可能被截断的分隔符前缀，其余全部写出
                const keep = Math.min(buf.length, delim.length - 1); // 需要保留的字节数
                // 可以安全写出的字节数
                const cut = buf.length - keep; // 剩余
                // 有内容才写
                if (cut > 0) { // 正常情况
                    // 写出前 cut 字节
                    await writeOut(buf.subarray(0, cut)); // 写盘/累积字段
                    // 保留尾部
                    buf = buf.subarray(cut); // 剩余
                }
                // 需要更多数据
                return; // 等待下一个 chunk
            }
            // done 状态：忽略 epilogue（浏览器一般不发）
            return; // 结束
        }
    };

    // 逐块读取请求体，读一块消费一块，内存占用与文件大小无关
    for await (const chunk of req) { // chunk 是 Buffer
        // 拼接滚动缓冲
        buf = Buffer.concat([buf, chunk]); // 注意：这里 buf 一般很小（最多保留一个分隔符长度）
        // 消费
        await consume(); // 可能会 await 写盘背压
        // 已经遇到结束分隔符就停止接收
        if (done) break; // 提前结束
    }
    // 数据读完了但没看到结束分隔符，说明传输被中断
    if (!done) { // 异常
        // 清理已经写出的文件，避免留下半个视频
        for (const f of files) { // 已完成的文件
            // 删除
            try {
                fs.unlinkSync(f.path);
            } catch (e) { /* 忽略 */
            } // 忽略删除失败
        }
        // 如果还有正在写的文件，也要删掉
        if (cur && cur.kind === 'file' && cur.path) { // 未收尾的文件
            // 关闭写流后删除
            try {
                await new Promise((resolve) => sink.end(resolve));
            } catch (e) { /* 忽略 */
            } // 先 flush
            // 删除
            try {
                fs.unlinkSync(cur.path);
            } catch (e) { /* 忽略 */
            } // 忽略
        }
        // 抛出可读错误
        throw new Error('上传数据不完整（连接可能被中断）'); // 中文
    }
    // 返回字段与文件
    return {fields, files}; // 结果
}

/**
 * 解析“要打开哪个媒体文件”。
 * 规则（SPEC 第 10 节安全要求）：
 *   * 绝对路径：视为用户显式指定，允许（这是本机工具，前端由用户自己操作）；
 *   * 相对路径：只允许在 uploads/ 内解析，防止 ../../etc/passwd 这类穿越。
 */
function resolveMediaInput(input) { // 返回绝对路径
    // 空值直接报错
    if (!input || !String(input).trim()) throw new Error('未指定媒体文件路径'); // 中文
    // 去掉首尾空白（Windows 复制路径常带空格）
    const raw = String(input).trim(); // 清理
    // 绝对路径走显式授权分支
    if (path.isAbsolute(raw)) { // 例如 D:\videos\a.mp4
        // 规范化，消除 .. 与重复分隔符
        const abs = path.resolve(raw); // 绝对路径
        // 必须存在且是文件
        if (!fs.existsSync(abs) || !fs.statSync(abs).isFile()) throw new Error('文件不存在：' + abs); // 报错
        // 返回
        return abs; // 授权通过
    }
    // 相对路径只在 uploads/ 内解析
    const abs = path.resolve(UPLOAD_DIR, raw); // 拼绝对路径
    // 必须仍在 uploads 内
    if (!isInside(UPLOAD_DIR, abs)) throw new Error('路径不允许：只能访问 uploads 目录或传入绝对路径'); // 拒绝穿越
    // 必须存在且是文件
    if (!fs.existsSync(abs) || !fs.statSync(abs).isFile()) throw new Error('文件不存在：' + abs); // 报错
    // 返回
    return abs; // 通过
}

/**
 * 组装当前状态（前端状态栏、控制面板都靠它刷新）。
 */
function buildStatus() { // 返回可序列化对象
    // 媒体信息（可能为 null）
    const info = engine.info; // 引用
    // 输出尺寸：列数×4、行数×8
    const outW = engine.columns * atlas.CELL_W; // 宽
    // 高
    const outH = engine.rows * atlas.CELL_H; // 高
    // 定位 ffmpeg，用于页面显示“已找到/未找到”
    const ffmpeg = ff.findFfmpeg(); // 每次请求都查一次，成本可忽略（会走文件存在性检查）
    // 返回
    return { // 结构
        ok: true, // 成功标记
        media: info ? { // 有媒体时输出信息
            path: engine.path, // 绝对路径
            name: path.basename(engine.path), // 文件名
            width: info.width, // 源宽
            height: info.height, // 源高
            duration: info.duration, // 容器时长
            videoDuration: info.videoDuration, // 视频流时长
            hasAudio: info.hasAudio, // 是否有音轨
            error: info.error || '', // 探测错误
        } : null, // 无媒体
        layout: { // 布局信息
            columns: engine.columns, // 列数
            rows: engine.rows, // 行数
            cellW: atlas.CELL_W, // 字符格宽
            cellH: atlas.CELL_H, // 字符格高
            outW, // 输出像素宽
            outH, // 输出像素高
        }, // 布局结束
        playing: engine.playing, // 是否正在播放
        position: Number(engine.position().toFixed(3)), // 当前播放位置（秒）
        seq: engine.seq, // 帧序号
        fps: engine.fps, // 帧率
        volume: engine.volume, // 音量
        ffmpeg: { // 工具状态
            found: !!ffmpeg, // 是否找到
            path: ffmpeg, // 绝对路径
            ffprobe: ff.findFfprobe(ffmpeg), // ffprobe 路径
        }, // 工具状态结束
        dirs: {uploads: UPLOAD_DIR, output: OUTPUT_DIR}, // 目录（前端提示用）
        about: {name: atlas.STYLE_NAME, detail: atlas.STYLE_DETAIL}, // 版本说明
    }; // 返回
}

/**
 * 打开（或切换）媒体文件。
 */
function openMedia(filePath) { // 返回 MediaInfo
    // 调用播放引擎打开：只探测、不播放
    const info = engine.open(filePath, engine.columns, engine.fps, engine.volume); // 保持当前列数/帧率
    // 如果探测失败，清空状态，避免前端显示一个不能播的文件
    if (info.width <= 0) { // 无效
        // 保留 path 便于显示错误，但把行数清 0
        engine.rows = 0; // 无法播放
    }
    // 返回探测结果
    return info; // 调用方序列化
}

/**
 * 处理 GET/POST 的 API 路由。返回 true 表示已处理。
 */
async function handleApi(req, res, urlObj) { // async
    // request method
    const method = req.method; // 例如 'GET'
    // 路径
    const p = urlObj.pathname; // 例如 '/api/frame'

    // ---------- 状态 ----------
    if (p === '/api/status' && method === 'GET') { // 状态查询
        // 直接返回
        sendJson(res, 200, buildStatus()); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 版本说明 ----------
    if (p === '/api/about' && method === 'GET') { // 关于信息
        // 返回版本名与说明
        sendJson(res, 200, {ok: true, name: atlas.STYLE_NAME, detail: atlas.STYLE_DETAIL}); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 打开服务器本地文件 ----------
    if (p === '/api/open' && method === 'POST') { // 打开请求
        // 解析 JSON
        const body = await readJson(req); // {path}
        // 校验并解析路径
        const abs = resolveMediaInput(body.path); // 可能抛错
        // 打开
        const info = openMedia(abs); // 探测
        // 探测失败返回 400，让前端弹出原因
        if (info.width <= 0) { // 打不开
            // 错误
            sendError(res, 400, info.error || '无法打开该文件'); // 400
            // 已处理
            return true; // 结束
        }
        // 成功返回完整状态
        sendJson(res, 200, buildStatus()); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 上传文件 ----------
    if (p === '/api/upload' && method === 'POST') { // 上传
        // 取 Content-Type 里的 boundary
        const ct = req.headers['content-type'] || ''; // 例如 multipart/form-data; boundary=----WebKitFormBoundary...
        // 必须带 boundary
        const m = /boundary=(?:"([^"]+)"|([^;]+))/i.exec(ct); // 支持带引号
        // 没找到就是非法请求
        if (!m) { // 格式不对
            // 报错
            sendError(res, 400, '上传请求缺少 multipart boundary'); // 400
            // 已处理
            return true; // 结束
        }
        // 取出 boundary 字符串
        const boundary = (m[1] || m[2] || '').trim(); // 去空格
        // 流式解析并落盘
        const parsed = await parseMultipart(req, boundary); // {fields, files}
        // 没有文件就没意义
        if (!parsed.files.length) { // 空上传
            // 报错
            sendError(res, 400, '没有收到文件'); // 400
            // 已处理
            return true; // 结束
        }
        // 取第一个文件（前端一次只传一个视频）
        const file = parsed.files[0]; // {path, filename}
        // 打开它
        const info = openMedia(file.path); // 探测
        // 探测失败：删除刚上传的文件，避免 uploads 里堆垃圾
        if (info.width <= 0) { // 无效媒体
            // 删除
            try {
                fs.unlinkSync(file.path);
            } catch (e) { /* 忽略 */
            } // 忽略删除失败
            // 报错
            sendError(res, 400, info.error || '上传的文件不是可用的视频'); // 400
            // 已处理
            return true; // 结束
        }
        // 成功返回状态（附带文件名，前端提示用）
        const status = buildStatus(); // 状态
        // 附加落盘文件名
        status.uploaded = file.filename; // 文件名
        // 返回
        sendJson(res, 200, status); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 播放 ----------
    if (p === '/api/play' && method === 'POST') { // 播放/续播
        // 解析参数
        const body = await readJson(req); // {offset, columns, fps, volume}
        // 没有打开任何视频
        if (!engine.path) { // 未打开
            // 报错
            sendError(res, 400, '请先打开视频文件'); // 400
            // 已处理
            return true; // 结束
        }
        // 音量（只记录状态，实际音量由浏览器设置）
        if (typeof body.volume !== 'undefined') { // 传了才更新
            // 夹到 0~100
            engine.volume = Math.max(0, Math.min(100, parseInt(body.volume, 10) || 0)); // 整数
        }
        // 起点：默认从 0 开始
        const offset = Number(body.offset) || 0; // 秒
        // 启动解码（内部会先停掉旧进程）
        const ok = engine.start(offset, body.columns, body.fps); // 返回是否成功
        // 启动失败
        if (!ok) { // 失败
            // 报错
            sendError(res, 500, '无法启动解码器（请检查 ffmpeg 是否可用）'); // 500
            // 已处理
            return true; // 结束
        }
        // 返回状态
        sendJson(res, 200, buildStatus()); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 暂停 ----------
    if (p === '/api/pause' && method === 'POST') { // 暂停
        // 记录位置
        const pos = engine.pause(); // 秒
        // 返回位置与状态
        sendJson(res, 200, {ok: true, position: Number(pos.toFixed(3)), status: buildStatus()}); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 停止 ----------
    if (p === '/api/stop' && method === 'POST') { // 停止
        // 停进程
        engine.stop(); // 保留最后一帧画面
        // 位置归零
        engine.frames = 0; // 从头开始
        // 起点归零
        engine.startOffset = 0; // 归零
        // 返回状态
        sendJson(res, 200, buildStatus()); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 帧数据 ----------
    if (p === '/api/frame' && method === 'GET') { // 取最新一帧网格
        // 前端已渲染的序号
        const after = parseInt(urlObj.searchParams.get('after') || '-1', 10); // 默认 -1 强制返回
        // 没有帧数据
        if (!engine.grid) { // 还没解码出第一帧
            // 204 表示“没有内容”，前端跳过绘制
            res.writeHead(204, {'Cache-Control': 'no-store'}); // 无 body
            // 结束
            res.end(); // 发送
            // 已处理
            return true; // 结束
        }
        // 序号没变说明没有新帧，同样 204，省一次 100KB 传输
        if (engine.seq === after) { // 前端已是最新
            // 204
            res.writeHead(204, {'Cache-Control': 'no-store'}); // 无 body
            // 结束
            res.end(); // 发送
            // 已处理
            return true; // 结束
        }
        // 网格数据（rows*columns*3 字节）
        const grid = engine.grid; // 引用，不拷贝
        // 返回原始 RGB，附带尺寸与播放状态头，前端据此绘制
        res.writeHead(200, { // 200
            'Content-Type': 'application/octet-stream', // 二进制
            'Content-Length': grid.length, // 长度
            'Cache-Control': 'no-store', // 不缓存
            'X-Frame-Seq': String(engine.seq), // 帧序号
            'X-Frame-Cols': String(engine.columns), // 列数
            'X-Frame-Rows': String(engine.rows), // 行数
            'X-Playing': engine.playing ? '1' : '0', // 是否播放中
            'X-Position': engine.position().toFixed(3), // 播放位置（秒）
            'X-Source-W': String(engine.info ? engine.info.width : 0), // 源宽
            'X-Source-H': String(engine.info ? engine.info.height : 0), // 源高
        }); // 头结束
        // 发送帧数据
        res.end(grid); // 结束
        // 已处理
        return true; // 结束
    }

    // ---------- 原声媒体流（支持 Range） ----------
    if (p === '/api/media' && method === 'GET') { // 播放原声
        // 没打开视频
        if (!engine.path) { // 无媒体
            // 404
            sendError(res, 404, '当前没有打开媒体文件'); // 404
            // 已处理
            return true; // 结束
        }
        // 只允许访问“当前打开的那个文件”，避免把 /api/media 变成任意文件读取接口
        serveFileStream(req, res, engine.path, false); // 内联播放（非附件下载）
        // 已处理
        return true; // 结束
    }

    // ---------- 导出视频 ----------
    if (p === '/api/export' && method === 'POST') { // 启动导出任务
        // 没打开视频
        if (!engine.path || !engine.info) { // 无媒体
            // 报错
            sendError(res, 400, '请先打开视频文件'); // 400
            // 已处理
            return true; // 结束
        }
        // 解析参数
        const body = await readJson(req); // 各种可选参数
        // 列数（默认沿用当前列数）
        const columns = Math.max(ascii.MIN_COLUMNS, Math.min(ascii.MAX_COLUMNS, parseInt(body.columns, 10) || engine.columns)); // 10~800
        // 帧率（默认沿用当前帧率）
        const fps = Math.max(1, Math.min(60, parseInt(body.fps, 10) || engine.fps)); // 1~60
        // 是否背景填充
        const fillBackground = typeof body.fillBackground === 'boolean' ? body.fillBackground : true; // 默认开
        // 是否 HEVC
        const hevc = !!body.hevc; // 默认 H.264
        // 质量档位
        const quality = Math.max(0, Math.min(2, parseInt(body.quality, 10) || 1)); // 默认 1（中）
        // 编码器偏好
        const encoderPreference = String(body.encoderPreference || 'auto'); // auto/cpu/nvenc/qsv/amf
        // 封装格式
        const matroska = !!body.matroska; // 默认 mp4
        // 是否保留音频
        const includeAudio = body.includeAudio !== false; // 默认保留
        // 输出扩展名
        const ext = matroska ? 'mkv' : 'mp4'; // 与 ffmpeg.js 一致
        // 源文件名（去扩展名）
        const srcBase = path.basename(engine.path, path.extname(engine.path)); // 例如 "世界很温柔…~1"
        // 默认输出文件名：源名 + _ascii
        const outName = body.outputName ? safeName(body.outputName) : safeName(`${srcBase}_ascii.${ext}`); // 允许自定义
        // 输出绝对路径（限定在 output/ 内）
        const outAbs = path.resolve(OUTPUT_DIR, path.basename(outName)); // 只用文件名，杜绝 ../ 逃逸
        // 再校验一次必须在 output 内
        if (!isInside(OUTPUT_DIR, outAbs)) { // 理论上不会触发
            // 报错
            sendError(res, 400, '输出路径不合法'); // 400
            // 已处理
            return true; // 结束
        }
        // 生成任务 ID
        jobSeq += 1; // 自增
        // 形如 "1-mk3x9f"
        const jobId = String(jobSeq); // 简化：自增即可
        // 任务对象
        const job = { // 前端轮询这个
            id: jobId, // 任务号
            state: 'running', // running | done | error | cancelled
            frames: 0, // 已渲染帧数
            expected: 0, // 期望帧数（ffmpeg.js 会通过回调给出）
            percent: 0, // 百分比
            message: '准备导出…', // 状态描述
            error: '', // 失败原因
            result: null, // 成功后填 {name, url, encoder, frames}
            startedAt: Date.now(), // 开始时间
            finishedAt: 0, // 结束时间
            cancelToken: {cancelled: false}, // 取消令牌（只有本进程能改）
        }; // 任务对象结束
        // 存进任务表
        jobs.set(jobId, job); // 登记
        // 记住导出参数，便于前端展示
        job.config = {columns, fps, fillBackground, hevc, quality, encoderPreference, matroska, includeAudio}; // 参数快照
        // 立即返回任务 ID，导出在后台跑（HTTP 不阻塞）
        sendJson(res, 200, {ok: true, id: jobId, config: job.config}); // 200
        // 后台执行导出（不 await）
        (async () => { // 立即执行的 async 匿名函数
            // 先上报一次，避免前端看到 0% 不动
            job.message = '正在检测编码器…'; // 状态
            // 调用导出核心
            try { // 捕获所有异常
                // ff.exportVideo 内部会实测编码器、逐帧渲染、校验帧数与时长、原子改名
                const result = await ff.exportVideo({ // 参数
                    inputPath: engine.path, // 源视频
                    outputPath: outAbs, // 目标（内部会 uniquePath 防覆盖）
                    columns, fps, encoderPreference, hevc, quality, fillBackground, matroska, includeAudio, // 其余参数
                }, (frames, expected, message) => { // 进度回调
                    // 记录帧数
                    job.frames = frames; // 已渲染
                    // 记录期望帧数
                    job.expected = expected; // 期望
                    // 百分比（expected 为 1 时避免除 0）
                    job.percent = Math.max(0, Math.min(100, Math.round(frames / Math.max(1, expected) * 100))); // 0~100
                    // 状态文字
                    job.message = message; // 中文描述
                }, job.cancelToken); // 取消令牌
                // 成功：记录结果
                job.state = 'done'; // 状态
                // 百分比拉满
                job.percent = 100; // 100%
                // 帧数
                job.frames = result.frames; // 实际帧数
                // 结束时间
                job.finishedAt = Date.now(); // 时间戳
                // 结果对象：文件名 + 下载地址 + 编码器
                job.result = { // 前端据此显示“下载导出结果”
                    name: path.basename(result.target), // 文件名（可能带 _1）
                    url: '/api/download?name=' + encodeURIComponent(path.basename(result.target)), // 下载地址
                    encoder: result.encoder, // 实际使用的编码器
                    frames: result.frames, // 帧数
                    width: result.width, // 输出宽
                    height: result.height, // 输出高
                    duration: result.duration, // 时长
                }; // 结果结束
                // 完成文案
                job.message = `导出完成：${job.result.name}（${result.encoder}，${result.frames} 帧）`; // 中文
            } catch (err) { // 失败/取消
                // 取消
                if (err instanceof ff.Cancelled) { // 用户点了取消
                    // 状态
                    job.state = 'cancelled'; // 已取消
                    // 文案
                    job.message = '已取消导出（临时文件已删除）'; // 中文
                } else { // 真失败
                    // 状态
                    job.state = 'error'; // 失败
                    // 原因（可能是“导出中断”“时长异常”等）
                    job.error = err && err.message ? err.message : String(err); // 字符串
                    // 文案
                    job.message = '导出失败：' + job.error; // 中文
                }
                // 结束时间
                job.finishedAt = Date.now(); // 时间戳
            } finally { // 兜底清理
                // 释放取消令牌（防止误用）
                job.cancelToken = null; // 置空
            }
        })(); // 立即执行
        // 已处理
        return true; // 结束
    }

    // ---------- 导出进度 ----------
    if (p === '/api/export/status' && method === 'GET') { // 轮询进度
        // 任务 ID
        const id = urlObj.searchParams.get('id') || ''; // 缺省空
        // 查任务
        const job = jobs.get(id); // 可能 undefined
        // 不存在返回 404
        if (!job) { // 没有该任务
            // 报错
            sendError(res, 404, '导出任务不存在'); // 404
            // 已处理
            return true; // 结束
        }
        // 返回进度（不返回取消令牌这种内部对象）
        sendJson(res, 200, { // 200
            ok: true, // 成功
            id: job.id, // 任务号
            state: job.state, // 状态
            frames: job.frames, // 已渲染帧数
            expected: job.expected, // 期望帧数
            percent: job.percent, // 百分比
            message: job.message, // 文案
            error: job.error, // 错误
            result: job.result, // 结果
            elapsed: Math.round(((job.finishedAt || Date.now()) - job.startedAt) / 1000), // 已耗时（秒）
        }); // 结束
        // 已处理
        return true; // 结束
    }

    // ---------- 取消导出 ----------
    if (p === '/api/export/cancel' && method === 'POST') { // 取消
        // 解析参数
        const body = await readJson(req); // {id}
        // 查任务
        const job = jobs.get(String(body.id || '')); // 可能 undefined
        // 不存在
        if (!job) { // 无任务
            // 404
            sendError(res, 404, '导出任务不存在'); // 404
            // 已处理
            return true; // 结束
        }
        // 只有运行中的任务能取消
        if (job.cancelToken) { // 有令牌说明还在跑
            // 置取消标记，ffmpeg.js 每帧检查后会抛 Cancelled 并删除临时文件
            job.cancelToken.cancelled = true; // 请求取消
        }
        // 返回
        sendJson(res, 200, {ok: true, id: job.id}); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 导出 TXT ----------
    if (p === '/api/export-txt' && method === 'POST') { // 当前画面导出 TXT
        // 没打开视频
        if (!engine.path) { // 无媒体
            // 报错
            sendError(res, 400, '请先打开视频文件'); // 400
            // 已处理
            return true; // 结束
        }
        // 解析参数
        const body = await readJson(req); // {columns}
        // 列数：以请求参数为准（默认沿用当前列数），这样拖动滑块后导出 TXT 的构图与滑杆一致
        const columns = Math.max(ascii.MIN_COLUMNS, Math.min(ascii.MAX_COLUMNS, parseInt(body.columns, 10) || engine.columns)); // 10~800
        // 行数按源视频宽高比换算
        let rows = ascii.rowCount(engine.info.width, engine.info.height, columns); // 行数
        // 行数无效说明视频信息不可用
        if (rows <= 0) { // 无法渲染
            // 报错
            sendError(res, 400, '无法计算字符行数'); // 400
            // 已处理
            return true; // 结束
        }
        // 取网格：当前播放网格尺寸与本次参数一致时直接复用（就是“当前画面”）
        let grid = (engine.grid && engine.columns === columns && engine.rows === rows) ? engine.grid : null; // 当前帧
        // 尺寸不一致或还没播放过，就从播放位置抓一帧
        if (!grid) { // 需要解码
            // 从当前位置（未播放时是 0 秒）抓一帧
            grid = ff.grabGrid(engine.path, columns, rows, engine.playing ? engine.position() : 0); // 可能 null
        }
        // 还是失败
        if (!grid) { // 抓帧失败
            // 报错
            sendError(res, 500, '无法解码视频帧（请检查 ffmpeg）'); // 500
            // 已处理
            return true; // 结束
        }
        // 渲染成文本
        const text = ascii.textGrid(grid, columns, rows); // 每格一个字符
        // 文本为空说明网格非法
        if (!text) { // 异常
            // 报错
            sendError(res, 500, '生成 TXT 失败（网格尺寸异常）'); // 500
            // 已处理
            return true; // 结束
        }
        // 输出文件名：源名 + _ascii.txt
        const srcBase = path.basename(engine.path, path.extname(engine.path)); // 源主名
        // 唯一路径（同名自动 _1）
        const target = ff.uniquePath(path.resolve(OUTPUT_DIR, safeName(`${srcBase}_ascii.txt`))); // 输出
        // 写盘（UTF-8，行尾 \n 与桌面版一致）
        fs.writeFileSync(target, text, 'utf8'); // 同步写小文件，毫秒级
        // 返回下载信息
        sendJson(res, 200, { // 200
            ok: true, // 成功
            name: path.basename(target), // 文件名
            url: '/api/download?name=' + encodeURIComponent(path.basename(target)), // 下载地址
            columns, // 列数
            rows, // 行数
            bytes: Buffer.byteLength(text, 'utf8'), // 字节数
        }); // 结束
        // 已处理
        return true; // 结束
    }

    // ---------- 输出目录列表 ----------
    if (p === '/api/outputs' && method === 'GET') { // 列出导出结果
        // 读目录
        let names = []; // 文件名数组
        // 目录读取可能失败（权限/被删）
        try { // 保护
            // 过滤出 mp4/mkv/txt
            names = fs.readdirSync(OUTPUT_DIR).filter((n) => /\.(mp4|mkv|txt)$/i.test(n)); // 只列导出结果
        } catch (e) { // 忽略
            // 目录不存在就是空
        }
        // 组装信息（按修改时间倒序，最新的在前）
        const list = names.map((n) => { // 逐个
            // 绝对路径
            const full = path.join(OUTPUT_DIR, n); // 拼路径
            // 文件信息
            let st = null; // stat
            // 读取可能失败
            try {
                st = fs.statSync(full);
            } catch (e) { /* 忽略 */
            } // 忽略
            // 返回条目
            return {
                name: n,
                size: st ? st.size : 0,
                mtime: st ? st.mtimeMs : 0,
                url: '/api/download?name=' + encodeURIComponent(n)
            }; // 结果
        }).sort((a, b) => b.mtime - a.mtime); // 新的在前
        // 返回
        sendJson(res, 200, {ok: true, dir: OUTPUT_DIR, files: list}); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 编码器实测 ----------
    if (p === '/api/encoders' && method === 'GET') { // 列出可用编码器
        // 有缓存直接返回（探测要几秒，不能每次刷新页面都测）
        if (!encoderCache) { // 第一次
            // 定位 ffmpeg
            const ffmpeg = ff.findFfmpeg(); // 绝对路径
            // 依次实测（320×180 足够验证初始化）
            const list = []; // 结果数组
            // 遍历 H.264 与 HEVC 的常见编码器
            for (const enc of ['libx264', 'h264_nvenc', 'h264_qsv', 'h264_amf', 'libx265', 'hevc_nvenc', 'hevc_qsv', 'hevc_amf']) { // 全部试一遍
                // 有 ffmpeg 才测
                const ok = ffmpeg ? ff.probeEncoder(ffmpeg, enc, 320, 180) : false; // 实测
                // 记录
                list.push({encoder: enc, available: ok}); // 条目
            }
            // 缓存
            encoderCache = list; // 保存
        }
        // 返回
        sendJson(res, 200, {ok: true, encoders: encoderCache}); // 200
        // 已处理
        return true; // 结束
    }

    // ---------- 下载 ----------
    if (p === '/api/download' && method === 'GET') { // 下载导出结果
        // 文件名参数
        const name = urlObj.searchParams.get('name') || ''; // 例如 "a_ascii.mp4"
        // 只允许文件名，不允许路径
        const base = safeName(name); // 清洗（会去掉目录）
        // 目标路径
        const full = path.resolve(OUTPUT_DIR, base); // 限定在 output/
        // 必须在 output 内
        if (!isInside(OUTPUT_DIR, full)) { // 双保险
            // 403
            sendError(res, 403, '路径不允许'); // 403
            // 已处理
            return true; // 结束
        }
        // 不存在
        if (!fs.existsSync(full) || !fs.statSync(full).isFile()) { // 无文件
            // 404
            sendError(res, 404, '文件不存在：' + base); // 404
            // 已处理
            return true; // 结束
        }
        // 以附件形式发送（浏览器直接下载）
        serveFileStream(req, res, full, true); // attachment=true
        // 已处理
        return true; // 结束
    }

    // 没有匹配到任何 API
    return false; // 交给静态资源处理或 404
}

/**
 * 输出文件流：支持 HTTP Range（<audio> 拖动进度、Safari 播放必须）。
 */
function serveFileStream(req, res, filePath, asAttachment) { // 无返回值
    // 读取文件信息
    let stat = null; // stat 对象
    // 读取可能失败
    try {
        stat = fs.statSync(filePath);
    } catch (e) {
        stat = null;
    } // 失败置空
    // 不存在直接 404
    if (!stat || !stat.isFile()) {
        sendError(res, 404, '文件不存在');
        return;
    } // 早退
    // 总字节数
    const total = stat.size; // 大小
    // MIME
    const type = mimeOf(filePath); // 类型
    // 基础响应头
    const headers = { // 公共头
        'Content-Type': type, // 类型
        'Accept-Ranges': 'bytes', // 声明支持分段（<audio> 必需）
        'Cache-Control': 'no-store', // 不缓存，避免看到旧视频
    }; // 头结束
    // 附件下载时补 Content-Disposition（中文文件名用 RFC 5987 编码）
    if (asAttachment) { // 下载模式
        // ASCII 兜底名：非 ASCII 字符替换成下划线，防止响应头非法
        const fallback = path.basename(filePath).replace(/[^\x20-\x7e]/g, '_'); // 兜底
        // 中文名用 filename* 传递
        headers['Content-Disposition'] = `attachment; filename="${fallback}"; filename*=UTF-8''${encodeURIComponent(path.basename(filePath))}`; // 标准写法
    }
    // Range 请求头
    const range = req.headers.range; // 例如 "bytes=0-"
    // 解析 Range
    if (range) { // 分段请求
        // 只支持单段（浏览器 <audio> 只用单段）
        const m = /^bytes=(\d*)-(\d*)$/.exec(String(range).trim()); // 解析
        // 解析成功
        if (m) { // 合法
            // 起始字节
            let start = m[1] === '' ? 0 : parseInt(m[1], 10); // 省略表示 0
            // 结束字节
            let end = m[2] === '' ? total - 1 : parseInt(m[2], 10); // 省略表示末尾
            // 处理 "bytes=-500" 形式（最后 500 字节）
            if (m[1] === '' && m[2] !== '') { // 后缀范围
                // 从末尾倒数
                start = Math.max(0, total - parseInt(m[2], 10)); // 起点
                // 到末尾
                end = total - 1; // 终点
            }
            // 越界保护
            end = Math.min(end, total - 1); // 不能超过文件大小
            // 起点非法（超过文件末尾）返回 416
            if (start > end || start >= total) { // 非法范围
                // 416 并要求客户端重新请求
                res.writeHead(416, {'Content-Range': `bytes */${total}`}); // 416 头
                // 结束
                res.end(); // 发送
                // 返回
                return; // 结束
            }
            // 206 Partial Content
            res.writeHead(206, { // 部分内容
                ...headers, // 公共头
                'Content-Range': `bytes ${start}-${end}/${total}`, // 范围声明
                'Content-Length': end - start + 1, // 本段长度
            }); // 头结束
            // 按范围读取并直接 pipe 给响应（流式，不占内存）
            const stream = fs.createReadStream(filePath, {start, end}); // 范围流
            // 读文件出错时结束响应，避免连接挂死
            stream.on('error', () => res.end()); // 兜底
            // 管道输出
            stream.pipe(res); // 发送
            // 返回
            return; // 结束
        }
    }
    // 没有 Range：返回整个文件
    res.writeHead(200, {...headers, 'Content-Length': total}); // 200
    // 流式发送
    const stream = fs.createReadStream(filePath); // 全文件流
    // 出错兜底
    stream.on('error', () => res.end()); // 结束
    // 管道输出
    stream.pipe(res); // 发送
}

/**
 * 静态资源服务（只暴露 src/public 目录，禁止穿越到源码/系统目录）。
 */
function serveStatic(req, res, pathname) { // 返回布尔（是否已处理）
    // 只允许 GET/HEAD
    if (req.method !== 'GET' && req.method !== 'HEAD') return false; // 交给 404
    // 根路径映射到 index.html
    const rel = pathname === '/' ? 'index.html' : pathname.replace(/^\/+/, ''); // 去掉前导斜杠
    // 规范化后的绝对路径
    const full = path.resolve(PUBLIC_DIR, rel); // 例如 .../src/public/app.js
    // 必须在 public 目录内
    if (!isInside(PUBLIC_DIR, full)) { // 路径穿越
        // 403
        sendError(res, 403, '禁止访问'); // 拒绝
        // 已处理
        return true; // 结束
    }
    // 必须是文件
    let stat = null; // stat
    // 读取可能失败
    try {
        stat = fs.statSync(full);
    } catch (e) {
        stat = null;
    } // 失败置空
    // 不存在
    if (!stat || !stat.isFile()) return false; // 交给 404
    // 响应头
    const headers = {'Content-Type': mimeOf(full), 'Content-Length': stat.size, 'Cache-Control': 'no-store'}; // 不缓存便于开发调试
    // 写头
    res.writeHead(200, headers); // 200
    // HEAD 只要头
    if (req.method === 'HEAD') {
        res.end();
        return true;
    } // 结束
    // 流式发送
    const stream = fs.createReadStream(full); // 文件流
    // 出错兜底
    stream.on('error', () => res.end()); // 结束
    // 管道
    stream.pipe(res); // 发送
    // 已处理
    return true; // 结束
}

/**
 * HTTP 总入口：先 API，再静态资源，最后 404。
 */
async function handleRequest(req, res) { // async
    // 解析 URL（第二个参数 base 只是为了兼容相对路径，这里不会用到）
    const urlObj = new URL(req.url, 'http://' + (req.headers.host || 'localhost')); // 得到 pathname 与 searchParams
    // API 分支
    if (urlObj.pathname.startsWith('/api/')) { // 所有接口都以 /api/ 开头
        // 交给 API 处理器
        const handled = await handleApi(req, res, urlObj); // 可能抛错
        // 没匹配到
        if (!handled) sendError(res, 404, '接口不存在：' + urlObj.pathname); // 404
        // 结束
        return; // API 已处理
    }
    // 静态资源
    const ok = serveStatic(req, res, urlObj.pathname); // 返回是否命中
    // 没命中就 404
    if (!ok) { // 不存在
        // 返回纯文本 404，前端看不到资源时会比较容易排查
        res.writeHead(404, {'Content-Type': 'text/plain; charset=utf-8'}); // 404
        // 内容
        res.end('404 Not Found'); // 结束
    }
}

// 创建 HTTP 服务
const server = http.createServer((req, res) => { // 每个请求都会进来
    // 统一异常兜底：任何未捕获异常都返回 500，绝不让进程崩掉
    handleRequest(req, res).catch((err) => { // Promise 链
        // 打印到控制台便于排查（不记录敏感数据）
        console.error('[徐某 ASCII] 请求处理失败：', err && err.message ? err.message : err); // 日志
        // 如果响应还没开始，就返回 500
        if (!res.headersSent) sendError(res, 500, err && err.message ? err.message : '服务器内部错误'); // 500
        // 已经开始发送就只结束连接
        else res.end(); // 结束
    }); // 链结束
}); // 服务创建完成

// 请求体上限由各接口自行控制（readBody 1MB，multipart 流式无上限）
server.timeout = 0; // 关闭默认 2 分钟超时：长视频导出/上传可能持续很久

// 启动监听
server.listen(PORT, HOST, () => { // 回调在监听成功后触发
    // 打印启动信息，方便用户点开链接
    console.log('============================================================'); // 分隔线
    // 版本名
    console.log('  ' + atlas.STYLE_NAME); // 标题
    // 地址
    console.log(`  监听地址：http://${HOST}:${PORT}/  （本机可用 http://127.0.0.1:${PORT}/）`); // 访问地址
    // 目录
    console.log('  上传目录：' + UPLOAD_DIR); // uploads
    // 输出目录
    console.log('  输出目录：' + OUTPUT_DIR); // output
    // ffmpeg 状态
    const ffmpegPath = ff.findFfmpeg(); // 定位
    // 打印
    console.log('  ffmpeg：' + (ffmpegPath || '未找到（导出/播放将不可用）')); // 状态
    // ffprobe 状态
    console.log('  ffprobe：' + (ff.findFfprobe(ffmpegPath) || '未找到（将用 ffmpeg -i 兜底）')); // 状态
    // 署名
    console.log('  项目署名：徐某    按 Ctrl+C 停止服务'); // 署名
    // 分隔线
    console.log('============================================================'); // 分隔线
}); // 监听结束

// 监听失败（端口被占用等）给出明确提示
server.on('error', (err) => { // 错误事件
    // 打印原因
    console.error('[徐某 ASCII] 服务启动失败：', err && err.message ? err.message : err); // 日志
    // 端口占用是最常见情况，单独提示
    if (err && err.code === 'EADDRINUSE') console.error(`端口 ${PORT} 已被占用，请先关闭占用该端口的程序。`); // 提示
    // 退出码 1
    process.exitCode = 1; // 让批处理脚本能感知失败
}); // 错误处理结束

/**
 * 优雅退出：停掉播放与导出子进程，避免留下孤儿 ffmpeg。
 */
function shutdown(signal) { // 参数：信号名
    // 打印
    console.log(`\n[徐某 ASCII] 收到 ${signal}，正在关闭服务…`); // 日志
    // 停播放
    engine.stop(); // 杀解码进程
    // 取消所有运行中的导出
    for (const job of jobs.values()) { // 遍历任务
        // 有令牌说明还在跑
        if (job && job.cancelToken) job.cancelToken.cancelled = true; // 请求取消
    }
    // 关闭 HTTP 服务（不再接收新连接）
    server.close(() => { // 回调
        // 打印
        console.log('[徐某 ASCII] 服务已关闭。'); // 日志
        // 正常退出
        process.exit(0); // 退出
    }); // close 结束
    // 兜底：3 秒后强制退出，防止有连接卡住
    const t = setTimeout(() => process.exit(0), 3000); // 定时器
    // 不阻止退出
    t.unref(); // 释放引用
}

// Ctrl+C
process.on('SIGINT', () => shutdown('SIGINT')); // 中断信号
// kill / 关闭终端
process.on('SIGTERM', () => shutdown('SIGTERM')); // 终止信号
