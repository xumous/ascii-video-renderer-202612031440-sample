'use strict'; // 严格模式：网络层要处理各种回调与错误，严格模式能避免变量泄漏到全局

/**
 * 徐某 ASCII 字符视频 · 导出服务客户端（微信小程序版本）
 *
 * 为什么需要客户端封装：
 *   小程序里没有 ffmpeg，导出字符视频必须交给局域网内的导出服务（server/，端口 17326）。
 *   这个模块把“上传源视频 / 抓帧 / 导出 / 轮询进度 / 取消 / 下载”全部包成 Promise，
 *   页面只关心业务状态，不用重复写 wx.request 的成功/失败分支。
 *
 * 对应接口（详见 server/server.js 文件头注释）：
 *   GET  /api/health   健康检查
 *   POST /api/upload   上传源视频（multipart，字段名 file）
 *   GET  /api/probe    媒体探测
 *   GET  /api/frame    抓一帧，返回 rows*columns*3 字节的原始 RGB
 *   POST /api/export   创建导出任务
 *   GET  /api/job      查询任务进度
 *   POST /api/cancel   取消任务
 *   GET  /api/download 下载结果
 *
 * 真机注意：微信要求所有请求域名在“request/uploadFile/downloadFile 合法域名”里备案；
 *   开发阶段可在开发者工具“详情 → 本地设置”勾选“不校验合法域名”，真机调试则需要在
 *   微信公众平台配置该 IP/域名，或使用同一局域网内的内网穿透域名（详见 README.md）。
 */

// 默认服务地址：开发者工具里连本机；真机改成电脑的局域网 IP，例如 http://192.168.1.10:17326
const DEFAULT_BASE_URL = 'http://127.0.0.1:17326'; // 端口与 SPEC 约定的 17326 一致

// 网络超时：抓帧很快（本地 ~100ms），给 8 秒；导出的轮询间隔由页面控制
const REQUEST_TIMEOUT = 8000; // 毫秒
// 上传超时：大视频可能上传几分钟，给 10 分钟
const UPLOAD_TIMEOUT = 10 * 60 * 1000; // 毫秒
// 下载超时：同上
const DOWNLOAD_TIMEOUT = 10 * 60 * 1000; // 毫秒

/**
 * 读取当前服务地址。
 * 优先级：App.globalData（用户本次输入）→ 本地缓存 → 默认值，
 * 这样“改一次就记住”，重启小程序不用再填。
 */
function getBaseUrl() { // 返回形如 http://192.168.1.10:17326
    const app = getApp(); // 小程序全局实例
    // 先从全局拿（可能存在，也可能还没初始化完）
    if (app && app.globalData && app.globalData.baseUrl) return normalizeUrl(app.globalData.baseUrl); // 直接用
    // 再退到本地缓存
    const saved = wx.getStorageSync('xu_base_url'); // 空串表示没存过
    if (saved) return normalizeUrl(saved); // 用缓存的
    // 都没有就用默认值
    return DEFAULT_BASE_URL; // 默认本机
}

/**
 * 规范化地址：去掉尾部斜杠、补上 http:// 前缀。
 * 为什么要做：用户经常只输入 “192.168.1.10:17326”，wx.request 会报非法 URL。
 */
function normalizeUrl(url) { // 返回合法 baseUrl
    let u = String(url || '').trim(); // 去掉首尾空格
    if (!u) return DEFAULT_BASE_URL; // 空串回默认
    if (!/^https?:\/\//i.test(u)) u = 'http://' + u; // 没写协议就补 http
    return u.replace(/\/+$/, ''); // 去掉尾部斜杠，后面拼路径时不会出现双斜杠
}

/**
 * 保存服务地址：同时写全局与缓存，立刻生效。
 */
function setBaseUrl(url) { // 返回规范化后的地址
    const u = normalizeUrl(url); // 规范化
    const app = getApp(); // 全局实例
    if (app && app.globalData) app.globalData.baseUrl = u; // 写全局
    wx.setStorageSync('xu_base_url', u); // 写缓存（同步写，数据量极小）
    return u; // 返回给调用方显示
}

/**
 * 统一请求封装：把 wx.request 的回调风格包成 Promise，并统一错误文案。
 *
 * @param {string} path 以 / 开头的接口路径
 * @param {object} options { method, data, responseType, timeout }
 * @returns {Promise<any>} 成功时返回响应体（JSON 对象或 ArrayBuffer）
 */
function request(path, options) { // 返回 Promise
    const opt = options || {}; // 允许省略
    return new Promise((resolve, reject) => { // 手动建 Promise
        wx.request({ // 小程序网络请求
            url: getBaseUrl() + path, // 拼完整地址
            method: opt.method || 'GET', // 默认 GET
            data: opt.data || {}, // 请求体（JSON 时自动序列化）
            header: opt.header || {'Content-Type': 'application/json'}, // 默认 JSON
            responseType: opt.responseType || 'text', // /api/frame 要 arraybuffer
            timeout: opt.timeout || REQUEST_TIMEOUT, // 超时保护
            success: (res) => { // 收到响应
                // 二进制响应直接返回 ArrayBuffer
                if (opt.responseType === 'arraybuffer') { // 抓帧接口
                    if (res.statusCode !== 200) { // 出错时后端返回的是 JSON，但类型被声明成 arraybuffer
                        reject(new Error('抓帧失败：HTTP ' + res.statusCode)); // 用状态码提示
                        return; // 结束
                    }
                    resolve(res.data); // ArrayBuffer
                    return; // 结束
                }
                // 文本响应：后端约定返回 JSON
                let body = res.data; // 可能是字符串（旧基础库）或对象
                if (typeof body === 'string') { // 字符串要自己解析
                    try {
                        body = JSON.parse(body);
                    } catch (e) {
                        body = null;
                    } // 解析失败当 null
                }
                if (res.statusCode !== 200 || !body) { // HTTP 错误或不是 JSON
                    const msg = body && body.error ? body.error : ('HTTP ' + res.statusCode); // 优先用后端的错误信息
                    reject(new Error(msg)); // 抛出
                    return; // 结束
                }
                resolve(body); // 正常返回
            },
            fail: (err) => { // 网络失败（服务没启动 / 域名没配置 / 手机不在同一局域网）
                const msg = (err && err.errMsg) ? err.errMsg : '未知网络错误'; // 原始错误
                reject(new Error('无法连接导出服务（' + msg + '）：请确认 server 已启动、地址与端口正确、开发工具已勾选“不校验合法域名”')); // 中文可操作提示
            },
        });
    });
}

/**
 * 健康检查：页面启动时调用，决定导出/预览功能是否可用。
 */
function health() { // 返回 Promise<{ok, ffmpeg, detail, ...}>
    return request('/api/health', {method: 'GET'}); // 简单 GET
}

/**
 * 按上传 ID 探测媒体信息（分辨率/时长/是否有音轨）。
 */
function probe(uploadId) { // 返回 Promise
    return request('/api/probe?id=' + encodeURIComponent(uploadId), {method: 'GET'}); // 查询参数要编码
}

/**
 * 上传源视频到导出服务。
 * 用 wx.uploadFile 而不是 wx.request：它内部按流式发送文件，不会把整段视频读进内存。
 *
 * @param {string} filePath 小程序临时文件路径（wx.chooseMedia 返回）
 * @param {function} onProgress 进度回调，参数 0~100
 * @returns {Promise<{id, name, size, info, rows300, out300}>}
 */
function upload(filePath, onProgress) { // 返回 Promise
    return new Promise((resolve, reject) => { // 手动建 Promise
        // 从路径里取文件名（小程序临时路径形如 wxfile://tmp_xxx.mp4）
        const name = String(filePath).split('/').pop() || 'upload.mp4'; // 展示用
        const task = wx.uploadFile({ // 上传任务
            url: getBaseUrl() + '/api/upload', // 上传接口
            filePath, // 要上传的文件
            name: 'file', // 服务端约定的字段名
            formData: {name}, // 额外的文本域：服务端用它做展示文件名
            timeout: UPLOAD_TIMEOUT, // 上传可能很久
            success: (res) => { // 收到响应
                let body = res.data; // uploadFile 的 data 一定是字符串
                try {
                    body = JSON.parse(body);
                } catch (e) {
                    body = null;
                } // 解析 JSON
                if (res.statusCode !== 200 || !body) { // 失败
                    reject(new Error('上传失败：' + (body && body.error ? body.error : ('HTTP ' + res.statusCode)))); // 提示
                    return; // 结束
                }
                if (!body.ok) { // 服务端明确说源文件不可用
                    reject(new Error(body.warning || body.error || '源文件没有可用的视频流')); // 提示
                    return; // 结束
                }
                resolve(body); // 成功：带 id 与 info
            },
            fail: (err) => { // 网络失败
                reject(new Error('上传失败（' + ((err && err.errMsg) || '未知错误') + '）：请检查导出服务地址与合法域名设置')); // 提示
            },
        });
        // 上传进度：绑定回调时要做类型判断，避免调用方传 null
        if (typeof onProgress === 'function' && task && task.onProgressUpdate) { // 支持进度
            task.onProgressUpdate((e) => onProgress(e.progress)); // progress 是 0~100
        }
    });
}

/**
 * 抓取某一帧的“列×行”RGB 网格（预览用）。
 * 返回 Promise<{ grid: Uint8Array, columns, rows, frame }>。
 *
 * 为什么把帧号而不是时间点发过去：
 *   视频播放时 currentTime 是浮点秒，先换算成整数帧号再请求，可以让同一帧的请求命中服务端缓存，
 *   否则 3.201 与 3.203 会被当成两帧，缓存永远不命中。
 */
function grabFrame(uploadId, frameIndex, fps, columns) { // 返回 Promise
    // 拼查询参数：id / i（帧号）/ fps（帧率）/ columns（列数）
    const query = '?id=' + encodeURIComponent(uploadId) + '&i=' + frameIndex + '&fps=' + fps + '&columns=' + columns;
    return new Promise((resolve, reject) => { // 手动建 Promise
        wx.request({ // 请求二进制
            url: getBaseUrl() + '/api/frame' + query, // 抓帧接口
            method: 'GET', // 只读
            responseType: 'arraybuffer', // 关键：拿原始字节，不用 base64 多耗 33% 流量
            timeout: REQUEST_TIMEOUT, // 超时
            success: (res) => { // 收到
                if (res.statusCode !== 200) { // 失败
                    // 失败时服务端发的是 JSON，但 responseType 是 arraybuffer，这里只能给通用提示
                    reject(new Error('抓帧失败：HTTP ' + res.statusCode)); // 提示
                    return; // 结束
                }
                // 从响应头拿行列数，和服务端渲染时用的完全一致
                const h = res.header || {}; // 头字段大小写不固定（iOS 会转成小写）
                const cols = parseInt(h['X-Columns'] || h['x-columns'] || columns, 10); // 列数
                const rows = parseInt(h['X-Rows'] || h['x-rows'] || 0, 10); // 行数
                const frame = parseInt(h['X-Frame'] || h['x-frame'] || frameIndex, 10); // 实际帧号（服务端可能夹到末帧）
                const grid = new Uint8Array(res.data); // ArrayBuffer → Uint8Array
                // 长度自检：rows*columns*3，长度不对说明服务端版本不匹配
                if (!rows || grid.length !== rows * cols * 3) { // 校验
                    reject(new Error('抓帧返回的数据长度异常：' + grid.length + '，期望 ' + (rows * cols * 3))); // 提示
                    return; // 结束
                }
                resolve({grid, columns: cols, rows, frame}); // 成功
            },
            fail: (err) => { // 网络失败
                reject(new Error('抓帧失败（' + ((err && err.errMsg) || '未知错误') + '）')); // 提示
            },
        });
    });
}

/**
 * 创建导出任务。
 *
 * @param {object} params { id, columns, fps, quality, hevc, matroska, includeAudio, fillBackground, encoder }
 * @returns {Promise<{jobId, expected, out, name}>}
 */
function startExport(params) { // 返回 Promise
    // 只挑服务端认识的字段传，避免把页面状态一股脑发过去
    const body = {
        id: params.id, // 上传 ID
        columns: params.columns, // 列数 10~800
        fps: params.fps, // 帧率 1~60
        quality: params.quality, // 质量 0/1/2
        hevc: !!params.hevc, // H.265
        matroska: !!params.matroska, // MKV
        includeAudio: params.includeAudio !== false, // 默认保留音频
        fillBackground: params.fillBackground !== false, // 默认背景填充
        encoder: params.encoder || 'auto', // 编码器偏好：auto/cpu/nvenc/qsv/amf
    };
    // 统一封装只保证 HTTP 200；这里再校验业务字段 ok，避免把失败响应当成功继续往下走
    return request('/api/export', {method: 'POST', data: body}).then((res) => { // 发送请求
        if (!res || res.ok === false || !res.jobId) { // 业务失败或字段缺失
            throw new Error((res && res.error) || '导出服务没有返回任务编号'); // 抛出可读错误
        }
        return res; // 正常返回 { jobId, expected, out, name }
    });
}

/**
 * 查询任务进度。
 */
function job(jobId) { // 返回 Promise
    return request('/api/job?id=' + encodeURIComponent(jobId), {method: 'GET'}); // GET
}

/**
 * 取消任务：服务端会终止 ffmpeg 子进程并删除临时文件，不留半成品。
 */
function cancel(jobId) { // 返回 Promise
    return request('/api/cancel', {method: 'POST', data: {id: jobId}}); // POST
}

/**
 * 下载导出结果到小程序临时目录。
 *
 * @param {string} jobId 任务 ID
 * @param {function} onProgress 可选进度回调 0~100
 * @returns {Promise<string>} 临时文件路径
 */
function download(jobId, onProgress) { // 返回 Promise
    return new Promise((resolve, reject) => { // 手动建 Promise
        const task = wx.downloadFile({ // 下载任务
            url: getBaseUrl() + '/api/download?id=' + encodeURIComponent(jobId), // 下载接口
            timeout: DOWNLOAD_TIMEOUT, // 超时
            success: (res) => { // 完成
                if (res.statusCode !== 200) { // 失败
                    reject(new Error('下载失败：HTTP ' + res.statusCode)); // 提示
                    return; // 结束
                }
                resolve(res.tempFilePath); // 临时文件路径，可用于保存到相册
            },
            fail: (err) => { // 网络失败
                reject(new Error('下载失败（' + ((err && err.errMsg) || '未知错误') + '）')); // 提示
            },
        });
        if (typeof onProgress === 'function' && task && task.onProgressUpdate) { // 支持进度
            task.onProgressUpdate((e) => onProgress(e.progress)); // 0~100
        }
    });
}

// 导出客户端 API
module.exports = { // 模块导出
    DEFAULT_BASE_URL, // 默认地址
    getBaseUrl, // 读当前地址
    setBaseUrl, // 写地址（同时持久化）
    normalizeUrl, // 地址规范化（自检用）
    health, // 健康检查
    probe, // 媒体探测
    upload, // 上传源视频
    grabFrame, // 抓一帧网格
    startExport, // 创建导出任务
    job, // 查询进度
    cancel, // 取消
    download, // 下载结果
};
