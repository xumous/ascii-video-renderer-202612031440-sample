'use strict';
/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 前端逻辑
 *
 * 分工（与后端约定）：
 *   * 后端只负责“把视频解成 列×行 的小网格 RGB”（ffmpeg scale + fps），
 *     以及“把网格渲染成成品视频/TXT”（PHP 侧用同一套图集算法）；
 *   * 前端负责“把网格逐格画成彩色字符画”——用内嵌的同一份图集（base64），
 *     按 SPEC 第 2 节的公式逐像素插值，保证浏览器里看到的和导出文件一致；
 *   * 原声交给 <audio> 播放 /api/audio（HTTP Range），音量由前端调节。
 *
 * 帧流：/api/frame?since=序号 返回二进制（16 字节头 + RGB），序号没变返回 204，
 * 所以轮询开销很小；网络/解码慢时自动丢帧，永远只画最新一帧。
 */

/* ============================================================
   一、图集（与后端 XuAtlasData::BLOB_BASE64 是同一串 base64）
   布局：95×32 字节蒙版 + 95 字节字符顺序 + 256 字节亮度查找表 = 3391 字节
   ============================================================ */
const ATLAS_B64 = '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';

/** 字符格尺寸与字符数量，必须与后端 XuConfig 一致。 */
const CELL_W = 4;
const CELL_H = 8;
const GLYPH_COUNT = 95;

/**
 * 解码图集：base64 → 蒙版 / 字符顺序 / 查找表 / 墨量。
 * 为什么在前端再算一次墨量：背景色反推需要它，而图集里没直接存，
 * 用与后端完全相同的公式（32 个蒙版字节求和 / (32*255)）算出来即可。
 */
function decodeAtlas(b64) {
    // atob 得到“每个字符一字节”的字符串。
    const bin = atob(b64);
    // 转成字节数组，方便按偏移切分。
    const bytes = new Uint8Array(bin.length);
    // 逐字节复制（charCodeAt 对 base64 解出来的二进制是准确的）。
    for (let i = 0; i < bin.length; i++) {
        bytes[i] = bin.charCodeAt(i);
    }
    // 长度校验：对不上说明数据被改坏了，直接抛错让页面提示，而不是画花屏。
    if (bytes.length !== 3391) {
        throw new Error('图集长度错误：' + bytes.length + '，应为 3391');
    }
    // 前 3040 字节是蒙版（95×32）。
    const masks = bytes.subarray(0, GLYPH_COUNT * 32);
    // 中间 95 字节是排序后的字符（下标即字符序号）。
    const order = new TextDecoder('ascii').decode(bytes.subarray(GLYPH_COUNT * 32, GLYPH_COUNT * 32 + GLYPH_COUNT));
    // 最后 256 字节是亮度查找表。
    const lookup = bytes.subarray(GLYPH_COUNT * 32 + GLYPH_COUNT);
    // 墨量数组（0~1）。
    const coverage = new Float32Array(GLYPH_COUNT);
    // 逐字符累加 32 个蒙版字节。
    for (let g = 0; g < GLYPH_COUNT; g++) {
        // 累加器。
        let sum = 0;
        // 32 个像素。
        for (let i = 0; i < 32; i++) {
            // 直接读字节。
            sum += masks[g * 32 + i];
        }
        // 归一化成 0~1。
        coverage[g] = sum / 8160;
    }
    // 返回解码结果。
    return {masks, order, lookup, coverage};
}

/** 启动时解码一次，全局复用（避免每帧重复解码）。 */
const ATLAS = decodeAtlas(ATLAS_B64);

/* ============================================================
   二、全局状态
   ============================================================ */
const S = {
    token: null,          // 媒体会话 token
    media: null,          // {name,width,height,duration,hasAudio,isImage,fps}
    columns: 300,         // 列数
    fps: 24,              // 播放/导出帧率
    volume: 50,           // 音量 0~100
    fill: true,           // 背景颜色填充
    rows: 0,              // 当前字符行数
    cols: 0,              // 当前帧的列数（可能与滑块同步）
    seq: 0,               // 最新帧序号
    workerFrames: 0,      // 后端已解码帧数
    offset: 0,            // 播放位置（秒）
    playing: false,       // 是否正在播放
    pumping: false,       // 帧轮询是否在跑
    lastFrame: null,      // 最近一帧 {rgb, cols, rows}，改列数/填充时重绘用
    exportId: null,       // 导出任务号
    exportTimer: null,    // 导出轮询定时器
    rendered: 0,          // 已渲染帧数（估算前端帧率）
    lastFpsAt: 0,         // 帧率统计起点
    busy: false,          // 打开中/导出中，防止重复点击
};

// 常用 DOM 元素（缓存引用，事件处理里直接取）。
const $ = (id) => document.getElementById(id);
const canvasEl = $('canvas');
const ctx = canvasEl.getContext('2d', {alpha: false});
const audioEl = $('audio');

/* ============================================================
   三、工具函数
   ============================================================ */
/** 等待若干毫秒（用 Promise 写法，方便 async 流程排版）。 */
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** 秒 → mm:ss 文本。 */
function fmtTime(sec) {
    // 非法值显示 0。
    const s = Math.max(0, Math.floor(sec || 0));
    // 取分钟与秒。
    const m = Math.floor(s / 60);
    // 两位数对齐。
    return String(m).padStart(2, '0') + ':' + String(s % 60).padStart(2, '0');
}

/** 设置左侧状态提示。 */
function setHint(text) {
    // 直接写文本，避免把用户内容当 HTML 解析。
    $('hint').textContent = text;
}

/** 更新右侧统计栏（格式与桌面版一致，末尾署名“徐某”）。 */
function updateStat() {
    // 行列与输出尺寸；没有媒体时显示占位。
    const cols = S.cols || S.columns;
    // 行数。
    const rows = S.rows || 0;
    // 输出像素宽高。
    const w = cols * CELL_W;
    // 输出像素高。
    const h = rows * CELL_H;
    // 拼装统计文本。
    $('stat').textContent = (rows > 0 ? cols + '×' + rows : '列 × 行') +
        ' · 字符 4×8 px · 输出 ' + (rows > 0 ? w + '×' + h : '— × —') + ' · 徐某';
}

/** 统一调用后端 JSON 接口，返回 {ok,...}；网络错误也转成 {ok:false,error}。 */
async function api(path, params, method) {
    // 默认 POST（带 JSON 体），GET 用一个特殊标记。
    const opt = method === 'GET'
        ? {method: 'GET', cache: 'no-store'}
        : {
            method: 'POST',
            // JSON 提交，后端 XuApi::input 会解析。
            headers: {'Content-Type': 'application/json'},
            // 参数序列化。
            body: JSON.stringify(params || {}),
        };
    try {
        // 发起请求。
        const res = await fetch(path + (method === 'GET' && params ? '?' + new URLSearchParams(params) : ''), opt);
        // 解析 JSON；204 之类没有响应体。
        const text = await res.text();
        // 空响应体按成功处理（比如 204）。
        if (!text) {
            return {ok: res.ok};
        }
        // 解析。
        const data = JSON.parse(text);
        // 补齐 ok 字段。
        if (typeof data.ok !== 'boolean') {
            data.ok = res.ok;
        }
        // 返回。
        return data;
    } catch (e) {
        // 网络异常。
        return {ok: false, error: '请求失败：' + e.message};
    }
}

/* ============================================================
   四、字符画渲染（与 SPEC 第 2 节公式逐项对应）
   ============================================================ */
// 复用的 ImageData（尺寸不变就不重建，减少 GC）。
let imageData = null;
// 当前 ImageData 宽。
let imgW = 0;
// 当前 ImageData 高。
let imgH = 0;

/**
 * 把 列×行 的 RGB 网格逐格绘制成字符画。
 *
 * @param {Uint8Array} rgb  长度必须为 cols*rows*3
 * @param {number} cols     列数
 * @param {number} rows     行数
 * @param {boolean} fill    是否填充背景
 */
function renderAscii(rgb, cols, rows, fill) {
    // 输出像素尺寸。
    const W = cols * CELL_W;
    // 输出像素高度。
    const H = rows * CELL_H;
    // 画布尺寸变了就同步（会清空画布，但紧接着就重绘）。
    if (canvasEl.width !== W || canvasEl.height !== H) {
        canvasEl.width = W;
        canvasEl.height = H;
    }
    // 尺寸变化时重建 ImageData。
    if (!imageData || imgW !== W || imgH !== H) {
        imageData = ctx.createImageData(W, H);
        imgW = W;
        imgH = H;
    }
    // 直接写像素数组，最后一次性 putImageData，比逐格 fillRect 快得多。
    const d = imageData.data;
    // 局部引用，避免循环里反复查属性。
    const masks = ATLAS.masks;
    const lookup = ATLAS.lookup;
    const cov = ATLAS.coverage;
    // 源字节游标。
    let p = 0;
    // 逐行（字符行）。
    for (let gy = 0; gy < rows; gy++) {
        // 本字符行对应的像素行起点（字节偏移）。
        const rowBase = (gy * CELL_H) * W * 4;
        // 逐列（字符列）。
        for (let gx = 0; gx < cols; gx++) {
            // 取本格 RGB。
            const r = rgb[p];
            const g = rgb[p + 1];
            const b = rgb[p + 2];
            // 前进一个像素。
            p += 3;
            // Rec.709 亮度（0~1）。
            const luma = (r * 0.2126 + g * 0.7152 + b * 0.0722) / 255;
            // 查表下标（0~255）。
            let l255 = Math.round(r * 0.2126 + g * 0.7152 + b * 0.0722);
            // 裁剪，防浮点误差越界。
            if (l255 < 0) l255 = 0; else if (l255 > 255) l255 = 255;
            // 字符序号。
            const idx = lookup[l255];
            // 前景目标亮度。
            let wantFg = luma + 0.26;
            // 上限 1。
            if (wantFg > 1) wantFg = 1;
            // 前景三通道（整数）。
            let fr, fgc, fb;
            // 全黑格子直接黑。
            if (luma < 1e-6) {
                fr = 0;
                fgc = 0;
                fb = 0;
            } else {
                // 保色相缩放。
                const sc = wantFg / luma;
                fr = r * sc;
                fgc = g * sc;
                fb = b * sc;
                // 峰值溢出等比压回。
                let peak = fr;
                if (fgc > peak) peak = fgc;
                if (fb > peak) peak = fb;
                if (peak > 255) {
                    const k = 255 / peak;
                    fr *= k;
                    fgc *= k;
                    fb *= k;
                }
                // 截断（|0 等价于 Python 的 astype(uint8)）。
                fr = fr | 0;
                fgc = fgc | 0;
                fb = fb | 0;
            }
            // 背景三通道。
            let br, bgc, bb;
            // 是否填充。
            if (fill) {
                // 该字符墨量。
                const c = cov[idx];
                // 1-cov，防除零。
                let den = 1 - c;
                if (den < 1e-6) den = 1e-6;
                // 反推背景亮度。
                let by = (luma - c * wantFg) / den;
                // 钳到 0~1。
                if (by < 0) by = 0; else if (by > 1) by = 1;
                // 全黑格子背景也是黑。
                if (luma < 1e-6) {
                    br = 0;
                    bgc = 0;
                    bb = 0;
                } else {
                    // 背景保色相缩放。
                    const sc = by / luma;
                    br = r * sc;
                    bgc = g * sc;
                    bb = b * sc;
                    // 峰值压回。
                    let peak = br;
                    if (bgc > peak) peak = bgc;
                    if (bb > peak) peak = bb;
                    if (peak > 255) {
                        const k = 255 / peak;
                        br *= k;
                        bgc *= k;
                        bb *= k;
                    }
                    // 截断。
                    br = br | 0;
                    bgc = bgc | 0;
                    bb = bb | 0;
                }
            } else {
                // 纯黑背景，只显示彩色笔画。
                br = 0;
                bgc = 0;
                bb = 0;
            }
            // 该字符 32 个蒙版字节起点。
            const base = idx * 32;
            // 前景与背景差。
            const dr = fr - br, dg = fgc - bgc, db = fb - bb;
            // 本字符格左上角像素列。
            const colBase = gx * CELL_W;
            // 4×8 = 32 个像素，行优先（与图集生成顺序一致）。
            for (let i = 0; i < 32; i++) {
                // 格内像素行（0~7）。
                const py = i >> 2;
                // 格内像素列（0~3）。
                const px = i & 3;
                // 目标字节偏移。
                const o = rowBase + (py * W + colBase + px) * 4;
                // 蒙版 alpha（0~1）。
                const a = masks[base + i] * (1 / 255);
                // Uint8ClampedArray 会自动四舍五入并裁剪，正好等价于 Python 的 rint + clip。
                d[o] = br + dr * a;
                d[o + 1] = bgc + dg * a;
                d[o + 2] = bb + db * a;
                // alpha 固定不透明。
                d[o + 3] = 255;
            }
        }
    }
    // 一次性提交到画布。
    ctx.putImageData(imageData, 0, 0);
}

/** 重绘最近一帧（改“背景填充”时不用重新拉帧）。 */
function redrawLast() {
    // 没有帧就只更新统计。
    if (!S.lastFrame) {
        // 更新统计栏。
        updateStat();
        // 结束。
        return;
    }
    // 用新参数重绘。
    renderAscii(S.lastFrame.rgb, S.lastFrame.cols, S.lastFrame.rows, S.fill);
}

/** 清空画布（停止播放时用）。 */
function clearCanvas() {
    // 只填黑，不改变尺寸。
    ctx.fillStyle = '#000';
    ctx.fillRect(0, 0, canvasEl.width, canvasEl.height);
}

/* ============================================================
   五、打开媒体
   ============================================================ */
/** 打开成功后统一处理：更新状态、界面与空状态提示。 */
function applyMedia(media) {
    // 记录媒体。
    S.media = media;
    // token。
    S.token = media.token;
    // 重置播放位置与帧序号。
    S.offset = 0;
    S.seq = 0;
    S.workerFrames = 0;
    S.lastFrame = null;
    // 行数按当前列数算（后端 open 也给了默认列数的行数，这里以当前列数为准）。
    S.rows = Math.max(1, Math.round(S.columns * media.height * CELL_W / (media.width * CELL_H)));
    // 记录当前帧列数。
    S.cols = S.columns;
    // 隐藏空状态提示。
    $('emptyTip').style.display = 'none';
    // 启用按钮。
    $('btnPlay').disabled = false;
    $('btnStop').disabled = false;
    $('btnPng').disabled = false;
    $('btnTxt').disabled = false;
    $('btnExport').disabled = false;
    // 音频勾选框：没有音轨时取消勾选并禁用。
    $('audioChk').checked = !!media.hasAudio;
    $('audioChk').disabled = !media.hasAudio;
    // 状态栏提示。
    setHint('已打开：' + media.name + '　' + media.width + '×' + media.height +
        (media.isImage ? '（静态图片）' : '　时长 ' + fmtTime(media.duration)));
    // 更新统计。
    updateStat();
    // 播放按钮文案复位。
    setPlayButton(false);
}

/** 打开本地白名单路径。 */
async function openPath(path) {
    // 空路径不处理。
    if (!path) {
        // 提示。
        setHint('请填写服务端文件路径');
        // 结束。
        return;
    }
    // 防止重复点击。
    if (S.busy) return;
    // 标记忙碌。
    S.busy = true;
    // 先停掉当前播放。
    await stopPlay(true);
    // 提示。
    setHint('正在打开：' + path);
    // 调接口。
    const r = await api('/api/open', {path});
    // 复位忙碌标记。
    S.busy = false;
    // 失败提示。
    if (!r.ok) {
        // 状态栏显示原因。
        setHint('打开失败：' + (r.error || '未知错误'));
        // 结束。
        return;
    }
    // 应用媒体信息。
    applyMedia(r.media);
    // 图片直接渲染一帧预览。
    if (r.media.isImage) {
        // 拉一帧。
        await fetchFrameOnce();
    }
}

/** 上传文件并打开（大文件按流上传，PHP 端限制 4GB）。 */
async function openFile(file) {
    // 空文件不处理。
    if (!file) return;
    // 防重入。
    if (S.busy) return;
    // 标记忙碌。
    S.busy = true;
    // 先停止播放。
    await stopPlay(true);
    // 提示（带文件名与大小）。
    setHint('正在上传：' + file.name + '（' + (file.size / 1048576).toFixed(1) + ' MB）');
    // 组 multipart 表单。
    const fd = new FormData();
    // 字段名必须是 file（与后端约定一致）。
    fd.append('file', file, file.name);
    // 发起请求（不要设置 Content-Type，浏览器会自动带 boundary）。
    let data;
    try {
        // POST。
        const res = await fetch('/api/open', {method: 'POST', body: fd});
        // 解析 JSON。
        data = await res.json();
    } catch (e) {
        // 网络异常。
        data = {ok: false, error: e.message};
    }
    // 复位忙碌。
    S.busy = false;
    // 失败提示。
    if (!data.ok) {
        // 状态栏。
        setHint('上传失败：' + (data.error || '未知错误'));
        // 结束。
        return;
    }
    // 应用媒体。
    applyMedia(data.media);
    // 图片立刻预览一帧。
    if (data.media.isImage) {
        // 拉帧。
        await fetchFrameOnce();
    }
}

/* ============================================================
   六、播放控制
   ============================================================ */
/** 切换播放按钮文案与样式。 */
function setPlayButton(playing) {
    // 文案随状态变化。
    $('btnPlay').textContent = playing ? '⏸ 暂停' : '▶ 播放';
}

/** 开始/继续播放。 */
async function startPlay(offset) {
    // 没有媒体不能播。
    if (!S.token) {
        // 提示。
        setHint('请先打开视频');
        // 结束。
        return;
    }
    // 图片不可播放。
    if (S.media && S.media.isImage) {
        // 提示。
        setHint('静态图片只有一帧预览');
        // 结束。
        return;
    }
    // 起始位置。
    const from = Math.max(0, offset || 0);
    // 先把上一轮轮询关掉，避免旧帧混进来。
    S.pumping = false;
    // 等一小会儿让旧请求自然结束。
    await sleep(30);
    // 重置帧序号（后端会重新从 1 开始编号）。
    S.seq = 0;
    // 记录起点。
    S.offset = from;
    // 调接口启动后台 worker。
    setHint('正在启动解码器…');
    // 请求。
    const r = await api('/api/player/start', {
        token: S.token,
        columns: S.columns,
        fps: S.fps,
        offset: from,
    });
    // 失败提示。
    if (!r.ok) {
        // 显示原因。
        setHint('播放失败：' + (r.error || '未知错误'));
        // 结束。
        return;
    }
    // 后端算出的行列数（可能与前端估算一致）。
    S.rows = r.status.rows || S.rows;
    S.cols = r.status.columns || S.columns;
    // 标记播放中。
    S.playing = true;
    // 按钮变“暂停”。
    setPlayButton(true);
    // 启动音频（有音轨才播）。
    if (S.media && S.media.hasAudio) {
        // 换源要带时间戳，强制浏览器重新请求（避免复用旧 Range 状态）。
        if (audioEl.dataset.token !== S.token || from === 0) {
            audioEl.src = '/api/audio?token=' + encodeURIComponent(S.token) + '&t=' + Date.now();
            audioEl.dataset.token = S.token;
            // 重新加载。
            audioEl.load();
        }
        // 音量 0~1。
        audioEl.volume = Math.max(0, Math.min(1, S.volume / 100));
        // 定位到播放起点（可能与解码器有几十毫秒误差，肉眼可接受）。
        try {
            audioEl.currentTime = from;
        } catch (e) {
            // 元数据还没加载时可能抛错，忽略即可。
        }
        // 播放（浏览器允许自动播放策略下，这里由用户点击触发，不会被拦）。
        try {
            await audioEl.play();
        } catch (e) {
            // 播放被拒绝只影响声音，画面照常。
        }
    }
    // 启动帧轮询。
    S.pumping = true;
    // 不等 await，让 UI 立刻响应。
    pumpFrames();
    // 启动状态轮询（判断播放结束/出错）。
    pollPlayStatus();
    // 状态栏。
    setHint('正在播放　' + fmtTime(from) + ' / ' + fmtTime(S.media ? S.media.duration : 0));
}

/** 暂停：让后端 worker 停下并回报当前位置。 */
async function pausePlay() {
    // 没有 token 直接返回。
    if (!S.token) return;
    // 停轮询。
    S.pumping = false;
    // 暂停音频。
    try {
        audioEl.pause();
    } catch (e) {
        // 忽略。
    }
    // 调接口。
    const r = await api('/api/player/pause', {token: S.token});
    // 标记未播放。
    S.playing = false;
    // 按钮复位。
    setPlayButton(false);
    // 记录位置（下次从这里继续）。
    if (r.ok && r.status && typeof r.status.offset === 'number') {
        S.offset = r.status.offset;
    }
    // 提示。
    setHint('已暂停于 ' + fmtTime(S.offset) + '，再次点击播放继续');
}

/** 停止：位置归零并清空画面。 */
async function stopPlay(silent) {
    // 停轮询。
    S.pumping = false;
    // 停音频。
    try {
        audioEl.pause();
    } catch (e) {
        // 忽略。
    }
    // 有 token 才需要通知后端。
    if (S.token) {
        // 调接口。
        await api('/api/player/stop', {token: S.token});
    }
    // 状态复位。
    S.playing = false;
    // 位置归零。
    S.offset = 0;
    // 帧序号归零。
    S.seq = 0;
    // 丢掉缓存帧。
    S.lastFrame = null;
    // 按钮复位。
    setPlayButton(false);
    // 清空画布。
    clearCanvas();
    // 提示（静默调用时不打扰用户）。
    if (!silent) {
        setHint('已停止');
    }
}

/** 播放状态轮询：判断自然结束 / 解码失败。 */
async function pollPlayStatus() {
    // 记录本次播放的序号，切视频后旧循环自动退出。
    const token = S.token;
    // 循环直到停止。
    while (S.playing && S.token === token) {
        // 每秒查一次即可。
        await sleep(1000);
        // 状态可能已被新操作改变。
        if (!S.playing || S.token !== token) break;
        // 查询。
        const r = await api('/api/player/status', {token}, 'GET');
        // 接口失败（会话被清）就退出。
        if (!r.ok || !r.status) continue;
        // 更新位置。
        if (typeof r.status.offset === 'number') {
            S.offset = r.status.offset;
        }
        // 刷新提示里的时间。
        setHint('正在播放　' + fmtTime(S.offset) + ' / ' + fmtTime(S.media ? S.media.duration : 0));
        // 播放结束。
        if (r.status.state === 'ended') {
            // 标记停止。
            S.playing = false;
            // 停轮询。
            S.pumping = false;
            // 停音频。
            try {
                audioEl.pause();
            } catch (e) {
                // 忽略。
            }
            // 按钮复位。
            setPlayButton(false);
            // 提示。
            setHint('播放结束（共 ' + (r.status.frames || 0) + ' 帧）');
            // 退出循环。
            break;
        }
        // 解码出错。
        if (r.status.state === 'error') {
            // 标记停止。
            S.playing = false;
            // 停轮询。
            S.pumping = false;
            // 提示错误。
            setHint('解码失败：' + (r.status.message || '未知错误'));
            // 退出。
            break;
        }
    }
}

/* ============================================================
   七、帧拉取与绘制
   ============================================================ */
/** 处理一次二进制帧（16 字节头 + RGB）。 */
function onFrameBuffer(buf) {
    // 太短说明不是合法帧。
    if (buf.byteLength <= 16) return;
    // DataView 方便按小端解析。
    const dv = new DataView(buf);
    // 魔数必须是 XFRM。
    const magic = String.fromCharCode(dv.getUint8(0), dv.getUint8(1), dv.getUint8(2), dv.getUint8(3));
    // 不符就丢弃（可能是代理/缓存插入了内容）。
    if (magic !== 'XFRM') return;
    // 帧序号。
    const seq = dv.getUint32(4, true);
    // 列数。
    const cols = dv.getUint16(8, true);
    // 行数。
    const rows = dv.getUint16(10, true);
    // 后端已解码总帧数。
    const frames = dv.getUint32(12, true);
    // 像素数据（与 buf 共享内存，渲染时只读）。
    const rgb = new Uint8Array(buf, 16);
    // 长度校验。
    if (rgb.length < cols * rows * 3) return;
    // 更新状态。
    S.seq = seq;
    S.cols = cols;
    S.rows = rows;
    S.workerFrames = frames;
    // 缓存最近一帧（拷贝一份，避免缓冲区被回收后失效）。
    S.lastFrame = {rgb: rgb.slice(), cols, rows};
    // 绘制。
    renderAscii(rgb, cols, rows, S.fill);
    // 统计前端渲染帧率。
    S.rendered++;
    // 每秒刷新一次统计文本。
    const now = performance.now();
    // 统计窗口。
    if (now - S.lastFpsAt > 1000) {
        // 重置。
        S.lastFpsAt = now;
        // 渲染帧数归零。
        S.rendered = 0;
        // 更新统计栏。
        updateStat();
    }
}

/** 帧轮询主循环：拿最新帧 → 绘制 → 立刻下一轮。 */
async function pumpFrames() {
    // 退出条件。
    while (S.pumping && S.token) {
        // 记录本次循环的 token，切换媒体后自动退出。
        const token = S.token;
        // 请求。
        let res;
        try {
            res = await fetch('/api/frame?token=' + encodeURIComponent(token) + '&since=' + S.seq, {cache: 'no-store'});
        } catch (e) {
            // 网络抖动：稍等再来。
            await sleep(120);
            // 继续。
            continue;
        }
        // 期间切换了媒体/停止播放，丢弃这次结果。
        if (!S.pumping || token !== S.token) break;
        // 没有新帧：短暂等待，避免打满 CPU。
        if (res.status === 204) {
            await sleep(18);
            // 继续。
            continue;
        }
        // 其他错误：等久一点（可能是 worker 还没起来）。
        if (!res.ok) {
            await sleep(150);
            // 继续。
            continue;
        }
        // 读二进制。
        const buf = await res.arrayBuffer();
        // 绘制。
        onFrameBuffer(buf);
        // 让出一帧给浏览器事件循环（保证按钮、滚动仍然流畅）。
        await sleep(0);
    }
}

/** 一次性拉一帧（图片预览/TXT 导出前保证有画面）。 */
async function fetchFrameOnce() {
    // 图片可能是首次渲染，带上当前列数。
    const res = await fetch('/api/frame?token=' + encodeURIComponent(S.token) + '&since=0&columns=' + S.columns, {cache: 'no-store'});
    // 成功才有内容。
    if (res.ok && res.status !== 204) {
        // 读数据。
        const buf = await res.arrayBuffer();
        // 绘制。
        onFrameBuffer(buf);
    }
}

/* ============================================================
   八、保存 PNG / 导出 TXT
   ============================================================ */
/** 保存当前字符画为 PNG（直接取画布内容，所见即所得）。 */
function savePng() {
    // 没有画面就提示。
    if (!S.lastFrame) {
        // 提示。
        setHint('还没有可保存的画面');
        // 结束。
        return;
    }
    // toBlob 是异步的。
    canvasEl.toBlob((blob) => {
        // 失败提示。
        if (!blob) {
            // 状态栏。
            setHint('PNG 生成失败');
            // 结束。
            return;
        }
        // 生成下载链接。
        const url = URL.createObjectURL(blob);
        // 文件名：源文件名 + _ascii.png。
        const base = (S.media ? S.media.name : 'ascii').replace(/\.[^.]+$/, '');
        // 创建临时 <a> 触发下载。
        const a = document.createElement('a');
        // 链接。
        a.href = url;
        // 文件名。
        a.download = base + '_ascii.png';
        // 插入文档（部分浏览器要求）。
        document.body.appendChild(a);
        // 点击。
        a.click();
        // 移除。
        a.remove();
        // 释放内存。
        setTimeout(() => URL.revokeObjectURL(url), 4000);
        // 提示。
        setHint('已保存 PNG：' + a.download + '（' + Math.round(blob.size / 1024) + ' KB）');
    }, 'image/png');
}

/** 导出当前画面为 TXT（后端渲染，保证与视频导出一致）。 */
async function exportText() {
    // 没有媒体不能导。
    if (!S.token) {
        // 提示。
        setHint('请先打开视频或图片');
        // 结束。
        return;
    }
    // 提示。
    setHint('正在导出 TXT…');
    // 调接口。
    const r = await api('/api/text', {token: S.token, columns: S.columns});
    // 失败。
    if (!r.ok) {
        // 显示原因。
        setHint('TXT 导出失败：' + (r.error || '未知错误'));
        // 结束。
        return;
    }
    // 结果。
    const t = r.text;
    // 展示下载链接。
    $('expResult').innerHTML = 'TXT：<a href="' + t.url + '" download>下载 ' + escapeHtml(t.file) + '</a>（' +
        t.columns + '×' + t.rows + '，' + t.bytes + ' 字节）';
    // 展开导出面板，让用户看到结果。
    $('exportBox').open = true;
    // 触发下载。
    const a = document.createElement('a');
    // 地址。
    a.href = t.url;
    // 文件名。
    a.download = t.file;
    // 插入文档。
    document.body.appendChild(a);
    // 点击。
    a.click();
    // 移除。
    a.remove();
    // 提示。
    setHint('TXT 已生成：' + t.file + '（' + t.columns + '×' + t.rows + '）');
}

/** 把文本转义成安全 HTML（防 XSS，文件名来自用户输入）。 */
function escapeHtml(s) {
    // 替换四个关键字符。
    return String(s).replace(/[&<>"']/g, (c) => ({
        '&': '&amp;',
        '<': '&lt;',
        '>': '&gt;',
        '"': '&quot;',
        "'": '&#39;'
    }[c]));
}

/* ============================================================
   九、整段视频导出（后台任务 + 进度轮询）
   ============================================================ */
/** 开始导出。 */
async function startExport() {
    // 没媒体不能导。
    if (!S.token) {
        // 提示。
        setHint('请先打开视频');
        // 结束。
        return;
    }
    // 图片不能导视频。
    if (S.media && S.media.isImage) {
        // 提示。
        setHint('静态图片请用“导出 TXT”或“保存 PNG”');
        // 结束。
        return;
    }
    // 已经在导出了。
    if (S.exportId) {
        // 提示。
        setHint('已有导出任务在进行');
        // 结束。
        return;
    }
    // 组装参数。
    const params = {
        token: S.token,                                   // 媒体会话
        columns: S.columns,                               // 列数
        fps: S.fps,                                       // 帧率
        encoder: $('gpuSel').value,                       // GPU 偏好
        codec: $('encSel').value,                         // h264 / hevc
        container: $('contSel').value,                    // mp4 / mkv
        quality: parseInt($('qualSel').value, 10) || 0,   // 质量档
        audio: $('audioChk').checked,                     // 保留音频
        fill: $('exportFillChk').checked,                 // 背景填充
        name: $('nameInput').value.trim(),                // 自定义文件名
    };
    // 提示。
    $('expMsg').className = 'expmsg';
    $('expMsg').textContent = '正在创建导出任务…';
    // 进度条归零。
    $('expBar').style.width = '0%';
    // 清空旧结果。
    $('expResult').innerHTML = '';
    // 请求。
    const r = await api('/api/export/start', params);
    // 失败。
    if (!r.ok) {
        // 显示原因。
        $('expMsg').className = 'expmsg error';
        $('expMsg').textContent = '导出失败：' + (r.error || '未知错误');
        // 结束。
        return;
    }
    // 记录任务号。
    S.exportId = r.job.id;
    // 按钮状态。
    $('btnExport').disabled = true;
    $('btnCancelExport').disabled = false;
    // 提示预计帧数。
    $('expMsg').textContent = '任务已创建：' + (r.job.expected > 0 ? ('预计 ' + r.job.expected + ' 帧') : '时长未知，按实际解码结束');
    // 开始轮询。
    pollExport();
}

/** 轮询导出进度。 */
async function pollExport() {
    // 没有任务号就退出。
    if (!S.exportId) return;
    // 记下任务号，任务切换后旧循环自动退出。
    const id = S.exportId;
    // 循环。
    while (S.exportId === id) {
        // 查询。
        const r = await api('/api/export/status', {id}, 'GET');
        // 查询失败：稍后重试。
        if (!r.ok || !r.job) {
            await sleep(800);
            // 继续。
            continue;
        }
        // 任务状态。
        const job = r.job;
        // 更新进度条。
        const pct = job.state === 'done' ? 100 : Math.max(0, Math.min(100, job.percent || 0));
        // 写入宽度。
        $('expBar').style.width = pct.toFixed(1) + '%';
        // 文案。
        $('expMsg').className = 'expmsg';
        $('expMsg').textContent = (job.message || job.state) + '　' + (job.encoder ? '[' + job.encoder + ']' : '');
        // 完成。
        if (job.state === 'done') {
            // 清任务号。
            S.exportId = null;
            // 按钮复位。
            $('btnExport').disabled = false;
            $('btnCancelExport').disabled = true;
            // 成功样式。
            $('expMsg').className = 'expmsg done';
            $('expMsg').textContent = job.message || '导出完成';
            // 下载链接（带文件大小）。
            $('expResult').innerHTML = '视频：<a href="' + job.url + '" download>下载 ' + escapeHtml(job.output) + '</a>（' +
                (job.size ? (job.size / 1048576).toFixed(1) + ' MB' : '') + '）';
            // 状态栏提示。
            setHint('导出完成：' + job.output);
            // 退出循环。
            break;
        }
        // 取消。
        if (job.state === 'cancelled') {
            // 清任务号。
            S.exportId = null;
            // 按钮复位。
            $('btnExport').disabled = false;
            $('btnCancelExport').disabled = true;
            // 文案。
            $('expMsg').textContent = '已取消导出（临时文件已删除）';
            // 状态栏。
            setHint('已取消导出');
            // 退出。
            break;
        }
        // 出错（含“导出中断”“时长异常”）。
        if (job.state === 'error') {
            // 清任务号。
            S.exportId = null;
            // 按钮复位。
            $('btnExport').disabled = false;
            $('btnCancelExport').disabled = true;
            // 错误样式。
            $('expMsg').className = 'expmsg error';
            $('expMsg').textContent = '导出失败：' + (job.message || '未知错误');
            // 状态栏。
            setHint('导出失败：' + (job.message || '未知错误'));
            // 退出。
            break;
        }
        // 每 400ms 查一次。
        await sleep(400);
    }
}

/** 取消导出。 */
async function cancelExport() {
    // 没有任务就返回。
    if (!S.exportId) return;
    // 提示。
    $('expMsg').textContent = '正在取消…';
    // 调接口。
    await api('/api/export/cancel', {id: S.exportId});
    // 轮询会读到 cancelled 状态。
}

/* ============================================================
   十、界面事件绑定
   ============================================================ */
/** 列数变化（滑动/输入统一处理）。 */
function onColumnsChange(value, restart) {
    // 钳到合法范围。
    let v = Math.max(10, Math.min(800, parseInt(value, 10) || 300));
    // 更新状态。
    S.columns = v;
    // 同步两个控件。
    $('colRange').value = String(v);
    $('colNum').value = String(v);
    // 行数按当前媒体重算。
    if (S.media) {
        S.rows = Math.max(1, Math.round(v * S.media.height * CELL_W / (S.media.width * CELL_H)));
        // 同步画布尺寸（不重绘内容，等下一帧）。
        S.cols = v;
    }
    // 更新统计。
    updateStat();
    // 播放中改列数：重启解码器，从当前位置继续。
    if (restart && S.playing) {
        // 记下当前位置。
        const at = S.offset;
        // 重启（用新列数）。
        startPlay(at);
    }
    // 图片没有解码器，改列数时重新请求一帧即可（后端会按新列数重画）。
    if (restart && S.media && S.media.isImage && S.token) {
        // 拉一帧新密度的画面。
        fetchFrameOnce();
    }
}

/** 绑定所有控件事件。 */
function bindEvents() {
    // 打开按钮 → 触发隐藏的文件选择框。
    $('btnOpen').addEventListener('click', () => $('fileInput').click());
    // 选中文件后上传。
    $('fileInput').addEventListener('change', (e) => {
        // 取第一个文件。
        const f = e.target.files && e.target.files[0];
        // 清空选择，允许再次选同一个文件。
        e.target.value = '';
        // 打开。
        if (f) openFile(f);
    });
    // 本地路径打开。
    $('btnOpenPath').addEventListener('click', () => openPath($('pathInput').value.trim()));
    // 回车也能打开。
    $('pathInput').addEventListener('keydown', (e) => {
        // 回车触发。
        if (e.key === 'Enter') openPath($('pathInput').value.trim());
    });

    // 播放/暂停按钮。
    $('btnPlay').addEventListener('click', () => {
        // 按当前状态切换。
        if (S.playing) {
            // 暂停。
            pausePlay();
        } else {
            // 从记录的位置继续。
            startPlay(S.offset);
        }
    });
    // 停止按钮。
    $('btnStop').addEventListener('click', () => stopPlay(false));
    // 保存 PNG。
    $('btnPng').addEventListener('click', savePng);
    // 导出 TXT。
    $('btnTxt').addEventListener('click', exportText);

    // 列数滑块：拖动时只更新显示，松手后重启解码（避免每像素都重启 ffmpeg）。
    $('colRange').addEventListener('input', (e) => onColumnsChange(e.target.value, false));
    // 松手才真正生效。
    $('colRange').addEventListener('change', (e) => onColumnsChange(e.target.value, true));
    // 数字框直接生效。
    $('colNum').addEventListener('change', (e) => onColumnsChange(e.target.value, true));

    // 帧率变化。
    $('fpsNum').addEventListener('change', (e) => {
        // 钳到 1~60。
        S.fps = Math.max(1, Math.min(60, parseInt(e.target.value, 10) || 24));
        // 回写控件。
        e.target.value = String(S.fps);
        // 播放中重启解码器。
        if (S.playing) startPlay(S.offset);
    });

    // 音量滑块：只影响 audio 元素，不用重启解码。
    $('volRange').addEventListener('input', (e) => {
        // 记录音量。
        S.volume = parseInt(e.target.value, 10) || 0;
        // 显示数值。
        $('volText').textContent = String(S.volume);
        // 音频实时生效。
        audioEl.volume = Math.max(0, Math.min(1, S.volume / 100));
    });

    // 背景填充复选框：立刻用缓存帧重绘。
    $('fillChk').addEventListener('change', (e) => {
        // 记录开关。
        S.fill = e.target.checked;
        // 重绘。
        redrawLast();
    });

    // 导出按钮。
    $('btnExport').addEventListener('click', startExport);
    // 取消导出。
    $('btnCancelExport').addEventListener('click', cancelExport);

    // 拖放：整页接受文件。
    document.addEventListener('dragover', (e) => {
        // 必须阻止默认行为，否则浏览器会直接打开文件。
        e.preventDefault();
    });
    // 落点。
    document.addEventListener('drop', (e) => {
        // 阻止默认。
        e.preventDefault();
        // 取文件。
        const f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
        // 打开。
        if (f) openFile(f);
    });

    // 快捷键（与桌面版一致）。
    document.addEventListener('keydown', (e) => {
        // Ctrl 组合键。
        if (!e.ctrlKey) {
            // 空格播放/暂停。
            if (e.code === 'Space' && !/INPUT|SELECT|TEXTAREA/.test(document.activeElement.tagName)) {
                // 阻止页面滚动。
                e.preventDefault();
                // 切换。
                if (S.playing) pausePlay(); else startPlay(S.offset);
            }
            // 结束。
            return;
        }
        // Ctrl+O 打开。
        if (e.key.toLowerCase() === 'o') {
            // 阻止浏览器打开对话框。
            e.preventDefault();
            // 触发文件选择。
            $('fileInput').click();
        }
        // Ctrl+S 保存 PNG。
        if (e.key.toLowerCase() === 's') {
            // 阻止浏览器“保存网页”。
            e.preventDefault();
            // 保存。
            savePng();
        }
        // Ctrl+E 导出视频。
        if (e.key.toLowerCase() === 'e') {
            // 阻止默认。
            e.preventDefault();
            // 开始导出。
            startExport();
        }
        // Ctrl+T 导出 TXT。
        if (e.key.toLowerCase() === 't') {
            // 阻止默认。
            e.preventDefault();
            // 导出。
            exportText();
        }
    });

    // 音频播放出错时给出提示（例如 MKV 音频浏览器不支持）。
    audioEl.addEventListener('error', () => {
        // 提示，但不影响画面。
        setHint('音频无法在浏览器播放（容器/编码可能不受支持），画面不受影响');
    });
}

/* ============================================================
   十一、初始化
   ============================================================ */
/** 读取服务端信息（ffmpeg 状态、白名单目录、默认值）。 */
async function loadInfo() {
    // 请求。
    const r = await api('/api/info', null, 'GET');
    // 失败也不影响基本使用。
    if (!r.ok) {
        // 提示。
        $('serverInfo').textContent = '服务信息读取失败';
        // 结束。
        return;
    }
    // 顶栏显示 ffmpeg 状态。
    $('serverInfo').textContent = (r.ffmpeg && r.ffmpeg.path ? '✓ ' + (r.ffmpeg.version || r.ffmpeg.path) : '✗ 未找到 ffmpeg') +
        '　PHP ' + r.app.php;
    // 空状态提示里列出允许的目录。
    $('rootHint').textContent = '允许的本地目录：' + (r.roots || []).join('　|　');
    // 用服务端默认值初始化控件（避免两边写死不一致）。
    if (r.defaults) {
        // 初始列数。
        S.columns = r.defaults.columns || S.columns;
        S.fps = r.defaults.fps || S.fps;
        S.volume = r.defaults.volume || S.volume;
        // 同步控件。
        $('colRange').value = String(S.columns);
        $('colNum').value = String(S.columns);
        $('fpsNum').value = String(S.fps);
        $('volRange').value = String(S.volume);
        $('volText').textContent = String(S.volume);
        audioEl.volume = S.volume / 100;
    }
    // 初始统计。
    updateStat();
    // 如果 ffmpeg 缺失，明确警告。
    if (!r.ffmpeg || !r.ffmpeg.path) {
        // 状态栏提示。
        setHint('未找到 ffmpeg：请把 ffmpeg.exe/ffprobe.exe 放到 php-web/ffmpeg 或加入 PATH');
    }
}

// 页面加载完成后初始化。
window.addEventListener('DOMContentLoaded', async () => {
    // 绑定事件。
    bindEvents();
    // 初始统计。
    updateStat();
    // 读服务信息。
    await loadInfo();
    // 初始画布为黑。
    clearCanvas();
});
