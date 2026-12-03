/* 徐某 ASCII 字符视频渲染器 · 网页版前端
 *
 * 职责：
 *   1. 解码服务端内嵌的图集（95 个 4×8 alpha 蒙版 + 字符顺序 + 亮度查找表）；
 *   2. 拿到服务端解码出的“列×行”RGB 网格后，在 Canvas 上逐格绘制彩色字符画，
 *      算法与 Java/Python/Qt 版逐像素一致（亮度 → 查表 → 前景/背景 → 蒙版插值）；
 *   3. 播放时按帧率轮询 /api/play/frame 取最新网格，渲染慢时自然丢帧；
 *   4. 保存 PNG、导出 TXT（浏览器直接生成）、提交/轮询/取消/下载字符视频导出任务。
 *
 * 本文件是静态资源，不经模板引擎处理，因此可以自由使用 ES6 语法。
 */
(function () {
    'use strict';

    // ---------------- 常量：与 Java 引擎一一对应 ----------------
    var CELL_W = 4;          // 字符格宽（像素）
    var CELL_H = 8;          // 字符格高（像素）
    var GLYPH = 95;          // 可打印 ASCII 32~126 共 95 个
    var MASK_BYTES = GLYPH * CELL_W * CELL_H; // 3040 字节蒙版区

    // ---------------- 图集解码 ----------------
    // atob 得到二进制字符串，再逐字节转成 Uint8Array（3391 字节）。
    function decodeBase64(b64) {
        var bin = atob(b64);                  // 浏览器内置解码
        var out = new Uint8Array(bin.length); // 目标字节数组
        for (var i = 0; i < bin.length; i++) {
            out[i] = bin.charCodeAt(i);         // 每字符就是一个字节（0~255）
        }
        return out;
    }

    var ATLAS = decodeBase64(window.XU_ATLAS || ''); // 图集原始字节
    var ORDER = ATLAS.subarray(MASK_BYTES, MASK_BYTES + GLYPH); // 排序后的字符
    var LOOKUP = ATLAS.subarray(MASK_BYTES + GLYPH);            // 亮度 → 字符序号

    // alpha 定点表：0→0、255→256，配合 >>8 得到 0~1（与 Java 的 ALPHA 表一致）。
    var ALPHA = new Int32Array(256);
    for (var ai = 0; ai < 256; ai++) {
        ALPHA[ai] = (ai * 256 + 127) / 255 | 0; // |0 等价于取整，这里值域很小
    }

    // 每个字符的墨量（平均 alpha / 255），用于反解背景亮度。
    var COVERAGE = new Float32Array(GLYPH);
    for (var g = 0; g < GLYPH; g++) {
        var sum = 0;                                  // alpha 累加
        var base = g * CELL_W * CELL_H;               // 该字符蒙版起点
        for (var k = 0; k < CELL_W * CELL_H; k++) {
            sum += ATLAS[base + k];                     // 逐像素累加
        }
        COVERAGE[g] = sum / 255 / (CELL_W * CELL_H);  // 0~1 的墨量
    }

    // Rec.709 亮度权重（与 Qt QColor::luminance、Java 引擎一致）。
    var WR = 0.2126, WG = 0.7152, WB = 0.0722;

    // 裁剪到 0~255 并四舍五入（与 Java clamp255 的 Math.round 对齐）。
    function clamp255(v) {
        var n = Math.round(v);      // 四舍五入
        if (n < 0) return 0;        // 下界
        if (n > 255) return 255;    // 上界
        return n;
    }

    // 保持色相把颜色缩放到目标亮度，返回打包的 0xRRGGBB。
    function scaleColor(r, g, b, y, yTarget) {
        if (y < 1e-6) return 0;           // 纯黑无法缩放
        var s = yTarget / y;              // 三通道共享缩放系数
        var fr = r * s, fg = g * s, fb = b * s;       // 缩放后的三通道
        var peak = Math.max(fr, Math.max(fg, fb));    // 最大通道
        if (peak > 255) {                 // 溢出时整体压回，避免偏色
            var kk = 255 / peak;
            fr *= kk;
            fg *= kk;
            fb *= kk;
        }
        return (clamp255(fr) << 16) | (clamp255(fg) << 8) | clamp255(fb);
    }

    // ---------------- DOM 引用 ----------------
    var $ = function (id) {
        return document.getElementById(id);
    };
    var canvas = $('screen');
    var stage = $('stage');
    var ctx = canvas.getContext('2d', {alpha: false});
    var emptyBox = $('empty');
    var hud = $('hud');
    var statusEl = $('status');
    var dimEl = $('dim');
    var playbar = $('playProgress');
    var playTime = $('playTime');
    var audio = $('audio');
    var exportBar = $('exportProgress');
    var exportMsg = $('exportMsg');
    var exportLink = $('exportDownload');
    var exportCancelBtn = $('exportCancel');
    var exportStartBtn = $('exportStart');
    var columnsInput = $('columns');
    var columnsOut = $('columnsOut');
    var fpsInput = $('fps');
    var volumeInput = $('volume');
    var fillInput = $('fill');

    // ---------------- 运行状态 ----------------
    var state = {
        path: '',           // 当前媒体（服务端返回的相对路径）
        name: '',           // 文件名
        kind: '',           // video / image
        info: null,         // 探测信息
        columns: parseInt(columnsInput.value, 10) || 300,
        fps: parseInt(fpsInput.value, 10) || 24,
        volume: parseInt(volumeInput.value, 10) || 50,
        fill: true,
        position: 0,        // 当前播放/预览位置（秒）
        playing: false,     // 是否正在播放
        timer: null,        // 播放轮询定时器
        lastSeq: -1,        // 上一帧序号
        grid: null,         // 最近一次网格字节
        cols: 0,            // 网格列数
        rows: 0,            // 网格行数
        exportId: null,     // 当前导出任务号
        exportTimer: null,  // 导出进度轮询定时器
        pendingFrame: false // 单帧请求去重（拖动滑块时避免堆积）
    };

    // 应用上下文路径（部署成 /xu 时是 "/xu/"）：所有接口都用它拼绝对路径，
    // 这样无论 WAR 叫什么名字、部署在哪个 context，前端都不需要改。
    var BASE = new URL('.', window.location.href).pathname;

    // ---------------- 基础工具 ----------------
    function setStatus(text) {
        statusEl.textContent = text;
    }

    function setDim() {
        var outW = state.cols * CELL_W;
        var outH = state.rows * CELL_H;
        if (!state.cols || !state.rows) {
            dimEl.textContent = '— · 字符 4×8 px · 徐某';
            return;
        }
        dimEl.textContent = state.cols + '×' + state.rows + ' · 字符 4×8 px · 输出 '
            + outW + '×' + outH + ' · 徐某';
    }

    // GET JSON：统一把服务端错误转成异常，调用方用 try/catch 提示。
    async function apiGet(url, params) {
        var q = '';
        if (params) {
            var usp = new URLSearchParams();
            Object.keys(params).forEach(function (k) {
                usp.set(k, params[k]);
            });
            q = '?' + usp.toString();
        }
        var res = await fetch(url + q, {cache: 'no-store'});
        var text = await res.text();
        var data;
        try {
            data = JSON.parse(text);
        } catch (e) {
            throw new Error('服务端返回了非 JSON 内容（HTTP ' + res.status + '）');
        }
        if (!res.ok && data && data.error) throw new Error(data.error);
        if (data && data.error && data.ok === false) throw new Error(data.error);
        return data;
    }

    // POST 表单：参数都是简单键值，用 application/x-www-form-urlencoded 最省事。
    async function apiPost(url, data) {
        var body = new URLSearchParams();
        Object.keys(data).forEach(function (k) {
            body.set(k, data[k]);
        });
        var res = await fetch(url, {
            method: 'POST',
            headers: {'Content-Type': 'application/x-www-form-urlencoded;charset=UTF-8'},
            body: body.toString()
        });
        var text = await res.text();
        var json;
        try {
            json = JSON.parse(text);
        } catch (e) {
            throw new Error('服务端返回了非 JSON 内容（HTTP ' + res.status + '）');
        }
        if (!res.ok && json && json.error) throw new Error(json.error);
        if (json && json.error && json.ok === false) throw new Error(json.error);
        return json;
    }

    // 触发浏览器下载（Blob）。
    function downloadBlob(blob, fileName) {
        var url = URL.createObjectURL(blob);
        var a = document.createElement('a');
        a.href = url;
        a.download = fileName;
        document.body.appendChild(a);
        a.click();
        setTimeout(function () {
            URL.revokeObjectURL(url);
            a.remove();
        }, 1500);
    }

    // 简单时间格式化（秒 → 0.00 s）。
    function fmtTime(t) {
        return (t || 0).toFixed(2) + ' s';
    }

    // ---------------- 核心：把网格画成字符画 ----------------
    // bytes: RGB24 网格（长度 = cols*rows*3）；cols/rows: 字符列行数。
    function drawGrid(bytes, cols, rows) {
        if (!bytes || !cols || !rows || bytes.length < cols * rows * 3) return;

        state.grid = bytes;
        state.cols = cols;
        state.rows = rows;

        var outW = cols * CELL_W;
        var outH = rows * CELL_H;
        // Canvas 用原始像素尺寸，CSS 负责等比缩放（保证保存 PNG 是原分辨率）。
        if (canvas.width !== outW || canvas.height !== outH) {
            canvas.width = outW;
            canvas.height = outH;
        }

        var img = ctx.createImageData(outW, outH);
        var u32 = new Uint32Array(img.data.buffer); // 直接写 32 位像素，比逐字节快
        var fill = state.fill;                       // 是否填充背景
        var p = 0;                                   // 网格游标
        var alphas = ALPHA;                          // 局部引用，避免循环里属性查找
        var atlas = ATLAS;
        var coverage = COVERAGE;
        var order = LOOKUP;

        for (var gy = 0; gy < rows; gy++) {
            var rowBase = gy * CELL_H * outW;          // 该字符行首像素序号
            for (var gx = 0; gx < cols; gx++) {
                var r = bytes[p], gg = bytes[p + 1], bb = bytes[p + 2];
                p += 3;
                // 浮点亮度（0~1）与整数亮度（查表用）。
                var y = (WR * r + WG * gg + WB * bb) / 255;
                var l255 = Math.round(WR * r + WG * gg + WB * bb);
                if (l255 < 0) l255 = 0; else if (l255 > 255) l255 = 255;
                var glyph = order[l255];
                // 前景亮度：wantFg = min(1, luma + 0.26)。
                var wantFg = Math.min(1, y + 0.26);
                var fg = scaleColor(r, gg, bb, y, wantFg);
                var bg = 0;                              // 默认纯黑背景
                if (fill) {
                    var cov = coverage[glyph];
                    var denom = 1 - cov;
                    if (denom < 1e-6) denom = 1e-6;
                    var bgY = (y - cov * wantFg) / denom;  // 反解背景亮度
                    if (bgY < 0) bgY = 0; else if (bgY > 1) bgY = 1;
                    bg = scaleColor(r, gg, bb, y, bgY);
                }
                // 拆出三通道，做整数插值。
                var fgR = (fg >> 16) & 255, fgG = (fg >> 8) & 255, fgB = fg & 255;
                var bgR = (bg >> 16) & 255, bgG = (bg >> 8) & 255, bgB = bg & 255;
                var maskBase = glyph * CELL_W * CELL_H;  // 该字符蒙版偏移
                var cellBase = rowBase + gx * CELL_W;    // 该格左上角像素序号
                // 逐像素（8 行 × 4 列）按蒙版插值。
                for (var my = 0; my < CELL_H; my++) {
                    var o = cellBase + my * outW;
                    var mb = maskBase + my * CELL_W;
                    for (var mx = 0; mx < CELL_W; mx++) {
                        var a = alphas[atlas[mb + mx]];
                        var rr = bgR + (((fgR - bgR) * a) >> 8);
                        var rgg = bgG + (((fgG - bgG) * a) >> 8);
                        var rbb = bgB + (((fgB - bgB) * a) >> 8);
                        // 小端序：低字节 = R、其次 G、B、A。
                        u32[o + mx] = 0xFF000000 | (rbb << 16) | (rgg << 8) | rr;
                    }
                }
            }
        }

        ctx.putImageData(img, 0, 0);   // 一次性提交，避免逐像素 fillRect
        emptyBox.style.display = 'none';
        // 画布按“等比最大填充”显示（与原版 task6_3 一致：小窗口缩小、大窗口放大）。
        fitCanvas();
        setDim();
    }

    // 让 Canvas 在保持宽高比的前提下最大程度填满左侧画布区。
    function fitCanvas() {
        // 画布容器的可用尺寸（CSS 像素）。
        var availW = stage ? stage.clientWidth : window.innerWidth;
        var availH = stage ? stage.clientHeight : window.innerHeight;
        if (!availW || !availH || !canvas.width || !canvas.height) return;
        // 源宽高比 = 列×4 : 行×8，本身就是原视频的宽高比。
        var ar = canvas.width / canvas.height;
        var w = availW;
        var h = w / ar;
        // 高度超出时以高度为准反算宽度。
        if (h > availH) {
            h = availH;
            w = h * ar;
        }
        // 显式写死显示尺寸，避免 CSS 只缩不放导致小列数时画面过小。
        canvas.style.width = Math.max(1, Math.floor(w)) + 'px';
        canvas.style.height = Math.max(1, Math.floor(h)) + 'px';
    }

    // ---------------- 打开媒体 ----------------
    async function openPath(path) {
        if (!path) {
            setStatus('请先填写路径或选择文件');
            return;
        }
        setStatus('正在探测：' + path);
        try {
            // 停止旧的播放/音频（换文件时不能继续播上一个）。
            await stopPlayback(true);
            var info = await apiGet(BASE + 'api/probe', {path: path, columns: state.columns});
            if (!info.ok && info.error) throw new Error(info.error);
            state.path = info.path;
            state.name = info.name;
            state.kind = info.kind;
            state.info = info;
            state.position = 0;
            $('path').value = info.path;
            // 图片不能播放声音。
            if (state.kind === 'video') {
                audio.src = BASE + 'media?path=' + encodeURIComponent(info.path);
                audio.volume = state.volume / 100;
            } else {
                audio.removeAttribute('src');
                audio.load();
            }
            // 取第 0 秒的画面（图片就是第一帧）。
            await loadFrameAt(0);
            setStatus((state.kind === 'image' ? '已打开图片：' : '已打开视频：') + info.name
                + '  ' + info.width + '×' + info.height
                + (info.duration > 0 ? '  ' + info.duration.toFixed(2) + ' s' : '')
                + (info.hasAudio ? '  含音轨' : ''));
            exportMsg.textContent = '输出固定写入：javaee-mvc/output（同名自动加 _1，绝不覆盖）';
            hud.textContent = info.name + '  ' + info.width + '×' + info.height
                + '  ' + state.cols + '×' + state.rows;
        } catch (e) {
            setStatus('打开失败：' + e.message);
        }
    }

    // 取某一时间点的单帧网格（暂停/打开/拖动列数时用）。
    async function loadFrameAt(time) {
        if (!state.path) return;
        if (state.pendingFrame) return;   // 已有请求在路上，忽略这次（避免滑块连发把服务端压垮）
        state.pendingFrame = true;
        try {
            var url = BASE + 'api/grid?path=' + encodeURIComponent(state.path)
                + '&columns=' + state.columns
                + '&time=' + encodeURIComponent(time.toFixed(3));
            var res = await fetch(url, {cache: 'no-store'});
            if (!res.ok) {
                var msg = '取帧失败（HTTP ' + res.status + '）';
                try {
                    var j = await res.json();
                    if (j.error) msg = j.error;
                } catch (e2) { /* 非 JSON 忽略 */
                }
                throw new Error(msg);
            }
            var cols = parseInt(res.headers.get('X-Columns') || '0', 10);
            var rows = parseInt(res.headers.get('X-Rows') || '0', 10);
            var buf = await res.arrayBuffer();
            drawGrid(new Uint8Array(buf), cols, rows);
            state.position = time;
            updatePlaybar();
            hud.textContent = state.name + '  ' + (state.info ? state.info.width + '×' + state.info.height + '  ' : '')
                + cols + '×' + rows;
        } finally {
            state.pendingFrame = false;
        }
    }

    // 进度条按“位置 / 时长”显示。
    function updatePlaybar() {
        var d = state.info && state.info.duration ? state.info.duration : 0;
        var pct = d > 0 ? Math.min(100, state.position / d * 100) : 0;
        playbar.style.width = pct + '%';
        playTime.textContent = fmtTime(state.position) + (d > 0 ? ' / ' + fmtTime(d) : '');
    }

    // ---------------- 播放 / 暂停 / 停止 ----------------
    async function startPlayback() {
        if (!state.path) {
            setStatus('请先打开视频');
            return;
        }
        if (state.kind === 'image') {
            setStatus('图片没有时间轴，无需播放');
            return;
        }
        if (state.playing) return;
        setStatus('正在启动解码…');
        try {
            var res = await apiPost(BASE + 'api/play/start', {
                path: state.path,
                columns: state.columns,
                fps: state.fps,
                volume: state.volume,
                time: state.position || 0
            });
            if (!res.ok) throw new Error(res.error || '无法启动播放');
            state.playing = true;
            state.lastSeq = -1;
            // 声音：从同一位置开始播（浏览器可能拒绝自动播放，忽略异常即可）。
            if (state.info && state.info.hasAudio) {
                try {
                    audio.volume = state.volume / 100;
                    if (Math.abs((audio.currentTime || 0) - (state.position || 0)) > 0.4) {
                        audio.currentTime = state.position || 0;
                    }
                    var pr = audio.play();
                    if (pr && pr.catch) pr.catch(function () { /* 自动播放被拦截，用户再点一次即可 */
                    });
                } catch (e) { /* 音频失败不影响画面 */
                }
            }
            setStatus('正在播放：' + state.name);
            scheduleFrame(0);
        } catch (e) {
            state.playing = false;
            setStatus('播放失败：' + e.message);
        }
    }

    // 按帧率轮询最新网格；用 setTimeout 串行调度，避免请求堆积。
    function scheduleFrame(delay) {
        if (state.timer) clearTimeout(state.timer);
        state.timer = setTimeout(pollFrame, delay);
    }

    async function pollFrame() {
        if (!state.playing) return;
        var started = performance.now();
        try {
            var res = await fetch(BASE + 'api/play/frame', {cache: 'no-store'});
            if (res.status === 204) {
                // 还没解出帧，稍后再试。
            } else if (res.ok) {
                var seq = parseInt(res.headers.get('X-Seq') || '-1', 10);
                var pos = parseFloat(res.headers.get('X-Position') || '0');
                if (!isNaN(pos)) state.position = pos;
                if (seq !== state.lastSeq) {
                    state.lastSeq = seq;
                    var cols = parseInt(res.headers.get('X-Columns') || '0', 10);
                    var rows = parseInt(res.headers.get('X-Rows') || '0', 10);
                    var buf = await res.arrayBuffer();
                    drawGrid(new Uint8Array(buf), cols, rows);
                }
                updatePlaybar();
                // 服务端报告已停止（视频播完）→ 收尾，不要继续空转。
                if (res.headers.get('X-Playing') === '0') {
                    endPlayback();
                    return;
                }
            }
        } catch (e) {
            // 网络抖动：这一帧跳过，下一轮继续。
        }
        var interval = 1000 / Math.max(1, state.fps);
        var spent = performance.now() - started;
        scheduleFrame(Math.max(10, interval - spent));
    }

    function endPlayback() {
        state.playing = false;
        if (state.timer) {
            clearTimeout(state.timer);
            state.timer = null;
        }
        if (audio && !audio.paused) audio.pause();
        updatePlaybar();
        setStatus('播放结束：' + (state.name || ''));
    }

    async function pausePlayback() {
        if (!state.playing) return;
        state.playing = false;
        if (state.timer) {
            clearTimeout(state.timer);
            state.timer = null;
        }
        try {
            var res = await apiGet(BASE + 'api/play/pause');
            if (res && typeof res.position === 'number') state.position = res.position;
        } catch (e) { /* 暂停失败不阻塞界面 */
        }
        if (audio && !audio.paused) audio.pause();
        updatePlaybar();
        setStatus('已暂停：' + fmtTime(state.position));
    }

    // silent=true 时不提示（换文件/停止时用）。
    async function stopPlayback(silent) {
        state.playing = false;
        if (state.timer) {
            clearTimeout(state.timer);
            state.timer = null;
        }
        try {
            await apiGet(BASE + 'api/play/stop');
        } catch (e) { /* 忽略 */
        }
        if (audio) {
            try {
                audio.pause();
                audio.currentTime = 0;
            } catch (e) { /* 忽略 */
            }
        }
        state.position = 0;
        updatePlaybar();
        if (!silent) setStatus('已停止');
    }

    // ---------------- 保存 PNG / 导出 TXT ----------------
    function savePng() {
        if (!state.grid) {
            setStatus('没有可保存的画面');
            return;
        }
        canvas.toBlob(function (blob) {
            if (!blob) {
                setStatus('PNG 生成失败');
                return;
            }
            var base = (state.name || 'xu').replace(/\.[^.]+$/, '');
            downloadBlob(blob, base + '_ascii.png');
            setStatus('已保存 PNG：' + base + '_ascii.png');
        }, 'image/png');
    }

    function saveTxt() {
        if (!state.grid) {
            setStatus('没有可导出的画面');
            return;
        }
        // 与服务端 textOfGrid 完全相同的查表逻辑。
        var lines = [];
        var p = 0;
        for (var y = 0; y < state.rows; y++) {
            var row = new Array(state.cols);
            for (var x = 0; x < state.cols; x++) {
                var r = state.grid[p], g = state.grid[p + 1], b = state.grid[p + 2];
                p += 3;
                var l = Math.round(WR * r + WG * g + WB * b);
                if (l < 0) l = 0; else if (l > 255) l = 255;
                row[x] = String.fromCharCode(ORDER[LOOKUP[l]]);
            }
            lines.push(row.join(''));
        }
        var blob = new Blob([lines.join('\n') + '\n'], {type: 'text/plain;charset=UTF-8'});
        var base = (state.name || 'xu').replace(/\.[^.]+$/, '');
        downloadBlob(blob, base + '_ascii.txt');
        setStatus('已导出 TXT：' + base + '_ascii.txt');
    }

    // ---------------- 导出字符视频 ----------------
    async function startExport() {
        if (!state.path) {
            setStatus('请先打开视频');
            return;
        }
        if (state.kind === 'image') {
            setStatus('图片不能导出视频');
            return;
        }
        exportStartBtn.disabled = true;
        exportCancelBtn.disabled = false;
        exportLink.hidden = true;
        exportBar.value = 0;
        exportMsg.textContent = '正在提交导出任务…';
        try {
            var res = await apiPost(BASE + 'api/export/start', {
                path: state.path,
                name: $('exportName').value.trim(),
                columns: state.columns,
                fps: state.fps,
                codec: $('codec').value,
                format: $('format').value,
                quality: $('quality').value,
                encoder: $('encoder').value,
                audio: $('exportAudio').checked ? '1' : '0',
                fill: state.fill ? '1' : '0'
            });
            if (!res.ok) throw new Error(res.error || '提交失败');
            state.exportId = res.id;
            exportMsg.textContent = '任务已提交：' + res.output + '（期望约 ' + res.expected + ' 帧）';
            // 每 600ms 查一次进度。
            state.exportTimer = setInterval(pollExport, 600);
            pollExport();
        } catch (e) {
            exportStartBtn.disabled = false;
            exportCancelBtn.disabled = true;
            exportMsg.textContent = '导出失败：' + e.message;
            setStatus('导出失败：' + e.message);
        }
    }

    async function pollExport() {
        if (!state.exportId) return;
        try {
            var r = await apiGet(BASE + 'api/export/status', {id: state.exportId});
            if (!r.ok) throw new Error(r.error || '任务不存在');
            exportBar.value = r.percent || 0;
            exportMsg.textContent = r.message || '';
            if (r.status === 'done') {
                stopExportPolling();
                exportStartBtn.disabled = false;
                exportCancelBtn.disabled = true;
                exportLink.hidden = false;
                exportLink.href = BASE + 'api/export/download?id=' + encodeURIComponent(state.exportId);
                exportLink.textContent = '下载导出视频：' + r.file;
                exportMsg.textContent = r.message + '（输出目录 javaee-mvc/output）';
                setStatus('导出完成：' + r.file);
            } else if (r.status === 'error' || r.status === 'cancelled') {
                stopExportPolling();
                exportStartBtn.disabled = false;
                exportCancelBtn.disabled = true;
                exportMsg.textContent = r.message || r.error || '导出失败';
                setStatus((r.status === 'error' ? '导出失败：' : '已取消：') + (r.error || ''));
            }
        } catch (e) {
            stopExportPolling();
            exportStartBtn.disabled = false;
            exportCancelBtn.disabled = true;
            exportMsg.textContent = '查询进度失败：' + e.message;
        }
    }

    function stopExportPolling() {
        if (state.exportTimer) {
            clearInterval(state.exportTimer);
            state.exportTimer = null;
        }
    }

    async function cancelExport() {
        if (!state.exportId) return;
        exportCancelBtn.disabled = true;
        exportMsg.textContent = '正在取消…';
        try {
            var r = await apiPost(BASE + 'api/export/cancel', {id: state.exportId});
            if (!r.ok) throw new Error(r.error || r.message || '取消失败');
        } catch (e) {
            exportMsg.textContent = '取消请求失败：' + e.message;
        }
    }

    // ---------------- 上传 ----------------
    async function uploadFile(file) {
        if (!file) return;
        setStatus('正在上传：' + file.name);
        var fd = new FormData();
        fd.append('file', file, file.name);
        try {
            var res = await fetch(BASE + 'api/upload', {method: 'POST', body: fd});
            var json = await res.json();
            if (!res.ok || !json.ok) throw new Error(json.error || ('HTTP ' + res.status));
            setStatus('上传完成：' + json.name);
            await openPath(json.path);
        } catch (e) {
            setStatus('上传失败：' + e.message);
        }
    }

    // ---------------- 事件绑定 ----------------
    $('open').addEventListener('click', function () {
        openPath($('path').value.trim());
    });

    $('path').addEventListener('keydown', function (e) {
        if (e.key === 'Enter') openPath($('path').value.trim());
    });

    $('media').addEventListener('change', function () {
        if (this.value) openPath(this.value);
    });

    $('file').addEventListener('change', function () {
        if (this.files && this.files[0]) uploadFile(this.files[0]);
        this.value = '';   // 允许重复选择同一个文件
    });

    $('play').addEventListener('click', startPlayback);
    $('pause').addEventListener('click', pausePlayback);
    $('stop').addEventListener('click', function () {
        stopPlayback(false);
    });

    // 列数：滑块实时更新数值，250ms 防抖后才重新取帧/重启播放。
    var columnsTimer = null;
    columnsInput.addEventListener('input', function () {
        state.columns = parseInt(this.value, 10) || 300;
        columnsOut.textContent = state.columns;
        if (columnsTimer) clearTimeout(columnsTimer);
        columnsTimer = setTimeout(function () {
            if (state.path) {
                if (state.playing) {
                    var pos = state.position;
                    pausePlayback().then(function () {
                        state.position = pos;
                        startPlayback();
                    });
                } else {
                    loadFrameAt(state.position || 0).catch(function (e) {
                        setStatus('刷新失败：' + e.message);
                    });
                }
            }
        }, 250);
    });

    // 帧率：播放中修改则从当前位置重启解码。
    fpsInput.addEventListener('change', function () {
        state.fps = Math.max(1, Math.min(60, parseInt(this.value, 10) || 24));
        this.value = state.fps;
        if (state.playing) {
            var pos = state.position;
            pausePlayback().then(function () {
                state.position = pos;
                startPlayback();
            });
        }
    });

    // 音量：直接作用于 <audio>（服务端只记录）。
    volumeInput.addEventListener('input', function () {
        state.volume = Math.max(0, Math.min(100, parseInt(this.value, 10) || 0));
        audio.volume = state.volume / 100;
    });

    // 背景填充：纯前端参数，立即重绘当前网格。
    fillInput.addEventListener('change', function () {
        state.fill = this.checked;
        if (state.grid) drawGrid(state.grid, state.cols, state.rows);
        setStatus(state.fill ? '背景颜色填充：开' : '背景颜色填充：关（纯黑底）');
    });

    $('savePng').addEventListener('click', savePng);
    $('saveTxt').addEventListener('click', saveTxt);
    exportStartBtn.addEventListener('click', startExport);
    exportCancelBtn.addEventListener('click', cancelExport);

    // 手动指定 ffmpeg：服务端会执行 ffmpeg -version 校验。
    $('ffmpegSet').addEventListener('click', async function () {
        var path = $('ffmpegPath').value.trim();
        if (!path) {
            setStatus('请填写 ffmpeg.exe 的绝对路径');
            return;
        }
        setStatus('正在校验 ffmpeg…');
        try {
            var r = await apiPost(BASE + 'api/ffmpeg', {path: path});
            if (!r.ok) throw new Error(r.error || '校验失败');
            setStatus('ffmpeg 已启用：' + r.version);
            document.querySelector('.ffmpeg-badge').className = 'ffmpeg-badge ok';
            document.querySelector('.ffmpeg-badge').textContent = 'ffmpeg：已就绪';
        } catch (e) {
            setStatus('指定失败：' + e.message);
        }
    });

    // 拖入文件到画布：直接上传后打开。
    stage.addEventListener('dragover', function (e) {
        e.preventDefault();
        stage.classList.add('dragover');
    });
    stage.addEventListener('dragleave', function () {
        stage.classList.remove('dragover');
    });
    stage.addEventListener('drop', function (e) {
        e.preventDefault();
        stage.classList.remove('dragover');
        if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0]) {
            uploadFile(e.dataTransfer.files[0]);
        }
    });

    // 快捷键：空格播放/暂停（与桌面版一致），避免在输入框里误触发。
    document.addEventListener('keydown', function (e) {
        var tag = (e.target && e.target.tagName) || '';
        if (tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA') return;
        if (e.code === 'Space') {
            e.preventDefault();
            if (state.playing) pausePlayback(); else startPlayback();
        }
    });

    // 页面关闭前停止播放，避免服务端 ffmpeg 空转（不保证一定执行，服务端也有 EOF/进程回收保护）。
    window.addEventListener('beforeunload', function () {
        try {
            // GET + keepalive：页面卸载后仍能把这个请求发出去。
            fetch(BASE + 'api/play/stop', {method: 'GET', keepalive: true}).catch(function () { /* 忽略 */
            });
        } catch (e) { /* 忽略 */
        }
    });

    // 窗口尺寸变化时重新等比填充，避免画布被裁掉或留下黑边。
    window.addEventListener('resize', function () {
        if (canvas.width && canvas.height) fitCanvas();
    });

    // 初始化：画布清黑、状态栏提示。
    ctx.fillStyle = '#000';
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    columnsOut.textContent = state.columns;
    updatePlaybar();
    setDim();
    setStatus('就绪：请打开视频或图片（拖入画布也可以）');
})();
