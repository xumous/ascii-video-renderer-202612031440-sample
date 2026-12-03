/* 徐某 ASCII 播放器脚本：<video> 解码 → 缩小 → 逐格画字符画到 Canvas。
 *
 * 设计要点：
 *   1. 原视频用 <video> 播放（声音由浏览器输出），画面被隐藏，只用来取帧；
 *   2. 每帧先把视频画到一个 cols×rows 的离屏 canvas（平滑缩放），再 ReadPixels；
 *   3. 用图集把 cols×rows 的像素渲染成 cols*4 × rows*8 的字符画像素，putImageData 上屏；
 *   4. 帧率节流：按用户设定的 fps 决定每帧是否重绘，避免 60Hz 屏幕白白狂算。
 */
(function (global) {
    'use strict';

    /* DOM 引用（页面加载后填）。 */
    var video = null;         // 源视频/图片承载元素
    var canvas = null;        // 输出画布
    var ctx = null;           // 输出 2D 上下文
    var mini = null;          // 离屏小画布（cols×rows）
    var miniCtx = null;       // 离屏上下文
    var outImage = null;      // 输出 ImageData（复用以减少 GC）
    var state = {
        id: '',               // 媒体 ID
        ctx: '',              // Web 应用上下文路径
        isImage: false,       // 是不是静态图片
        columns: 300,         // 字符列数
        fps: 24,              // 目标帧率
        fill: true,           // 背景填充
        volume: 50,           // 音量 0~100
        rows: 0,              // 当前字符行数
        playing: false,       // 播放状态
        lastDraw: 0,          // 上次重绘时间（毫秒）
        ticks: 0              // 已绘制帧数（状态栏显示）
    };

    /* 取元素引用的简写。 */
    function $(id) {
        return document.getElementById(id);
    }

    /* 计算并设置画布尺寸：行列数变化时重建 ImageData。 */
    function resizeCanvas() {
        // 源尺寸：视频用 videoWidth，图片用 naturalWidth。
        var sw = state.isImage ? video.naturalWidth : video.videoWidth;
        var sh = state.isImage ? video.naturalHeight : video.videoHeight;
        // 源还没就绪（元数据未加载）时直接返回，等 loadedmetadata 再算。
        if (!sw || !sh) {
            return false;
        }
        // 字符行数：与原版一致的公式。
        var rows = global.XuAscii.rowsFor(sw, sh, state.columns);
        if (rows <= 0) {
            return false;
        }
        // 行列都没变就不用重建（避免每帧重分配内存）。
        if (rows === state.rows && canvas.width === state.columns * 4 && canvas.height === rows * 8) {
            return true;
        }
        // 记录行数。
        state.rows = rows;
        // 输出画布尺寸 = 字符格尺寸总和（1 字符 = 4×8 像素）。
        canvas.width = state.columns * 4;
        canvas.height = rows * 8;
        // 离屏小画布：一格一像素。
        mini.width = state.columns;
        mini.height = rows;
        // 平滑缩放，等价于 Python 的 BILINEAR。
        miniCtx.imageSmoothingEnabled = true;
        miniCtx.imageSmoothingQuality = 'high';
        // 输出 ImageData 重新分配（尺寸变了旧的不够用）。
        outImage = ctx.createImageData(canvas.width, canvas.height);
        // 状态栏更新尺寸。
        var sizeEl = $('statusSize');
        if (sizeEl) {
            sizeEl.textContent = state.columns + '×' + rows + ' · 字符 4×8 px · 输出 ' + canvas.width + '×' + canvas.height + ' · 徐某';
        }
        // 行列显示。
        var rowsEl = $('rowsValue');
        if (rowsEl) {
            rowsEl.textContent = String(rows);
        }
        return true;
    }

    /* 渲染当前视频帧/图片到画布。 */
    function drawOnce() {
        // 图集未就绪时先初始化，失败就跳过本帧。
        if (!global.XuAscii.init()) {
            return;
        }
        if (!resizeCanvas()) {
            return;
        }
        // 视频还没加载出画面时不要画，否则会得到一片黑并覆盖上一帧。
        if (!state.isImage && video.readyState < 2) {
            return;
        }
        // 把源画面平滑缩到 cols×rows。
        miniCtx.drawImage(video, 0, 0, mini.width, mini.height);
        // 取像素（RGBA）。
        var grid = miniCtx.getImageData(0, 0, mini.width, mini.height).data;
        // 用同一套图集算法渲染到输出像素数组。
        global.XuAscii.renderGrid(grid, state.columns, state.rows, state.fill, outImage.data);
        // 上屏（putImageData 不做缩放，CSS 负责把画布放大到页面宽度）。
        ctx.putImageData(outImage, 0, 0);
        // 统计帧数，状态栏显示。
        state.ticks++;
        var tickEl = $('statusTick');
        if (tickEl) {
            tickEl.textContent = '已渲染 ' + state.ticks + ' 帧';
        }
    }

    /* 播放循环：用 requestAnimationFrame 驱动，按 fps 节流。 */
    function loop(now) {
        // 一直排队下一帧（即使暂停也保持循环，便于拖动滑块后立即刷新）。
        global.requestAnimationFrame(loop);
        // 暂停或停止时，只在“参数变了”的那一次重绘（由 markDirty 控制）。
        if (!state.playing && !state.dirty) {
            return;
        }
        // 按目标帧率节流：1000/fps 毫秒之内不重复绘制。
        var interval = 1000 / Math.max(1, state.fps);
        if (now - state.lastDraw < interval) {
            return;
        }
        // 记录本次绘制时间。
        state.lastDraw = now;
        // 清掉“需要重绘”标记。
        state.dirty = false;
        // 真正渲染。
        drawOnce();
    }

    /* 标记需要重绘（暂停状态下改参数也能看到效果）。 */
    function markDirty() {
        state.dirty = true;
        // 立即刷新一次，避免等待下一帧的节流窗口。
        state.lastDraw = 0;
    }

    /* 播放：视频走 play()，图片只需重绘。 */
    function play() {
        if (state.isImage) {
            // 图片没有“播放”，只重绘。
            markDirty();
            return;
        }
        // play() 返回 Promise，自动播放策略可能拒绝，需要捕获避免控制台报错。
        var p = video.play();
        if (p && p.catch) {
            p.catch(function (e) {
                // 浏览器要求用户交互后才能播放，这里给状态栏提示。
                setStatus('浏览器阻止了自动播放：' + e.message);
            });
        }
        // 记状态。
        state.playing = true;
        // 状态栏。
        setStatus('播放中');
        // 更新按钮可用性。
        syncButtons();
    }

    /* 暂停：保留当前画面与播放位置。 */
    function pause() {
        if (!state.isImage) {
            video.pause();
        }
        state.playing = false;
        setStatus('已暂停');
        syncButtons();
    }

    /* 停止：暂停并回到开头，同时清空画面（重新播放会从头渲染）。 */
    function stop() {
        if (!state.isImage) {
            video.pause();
            try {
                video.currentTime = 0;
            } catch (e) { /* 元数据未加载时会抛，忽略 */
            }
        }
        state.playing = false;
        state.ticks = 0;
        // 清屏。
        ctx.clearRect(0, 0, canvas.width, canvas.height);
        ctx.fillStyle = '#000';
        ctx.fillRect(0, 0, canvas.width, canvas.height);
        setStatus('已停止');
        syncButtons();
        // 图片模式下立即重绘一次（图片没有时间轴，停止 = 回到原图）。
        if (state.isImage) {
            markDirty();
        }
    }

    /* 状态栏文字。 */
    function setStatus(msg) {
        var el = $('statusText');
        if (el) {
            el.textContent = msg;
        }
    }

    /* 根据播放状态更新按钮禁用态。 */
    function syncButtons() {
        var bPlay = $('btnPlay');
        var bPause = $('btnPause');
        var bStop = $('btnStop');
        if (bPlay) {
            bPlay.disabled = state.playing || state.isImage;
        }
        if (bPause) {
            bPause.disabled = !state.playing;
        }
        if (bStop) {
            bStop.disabled = state.isImage;
        }
    }

    /* 读取滑块当前值并同步到 state（列数变化需要重建画布）。 */
    function applyColumns(v) {
        var cols = parseInt(v, 10);
        // 钳制到 10~800，与后端一致。
        if (isNaN(cols)) {
            cols = 300;
        }
        if (cols < 10) {
            cols = 10;
        }
        if (cols > 800) {
            cols = 800;
        }
        state.columns = cols;
        // 显示数值。
        var el = $('columnsValue');
        if (el) {
            el.textContent = String(cols);
        }
        // 尺寸变了要重算画布。
        state.rows = -1;
        markDirty();
    }

    /* 同步帧率。 */
    function applyFps(v) {
        var f = parseInt(v, 10);
        if (isNaN(f)) {
            f = 24;
        }
        if (f < 1) {
            f = 1;
        }
        if (f > 60) {
            f = 60;
        }
        state.fps = f;
        var el = $('fpsValue');
        if (el) {
            el.textContent = String(f);
        }
    }

    /* 同步音量（0~100 → 0~1）。 */
    function applyVolume(v) {
        var vol = parseInt(v, 10);
        if (isNaN(vol)) {
            vol = 50;
        }
        if (vol < 0) {
            vol = 0;
        }
        if (vol > 100) {
            vol = 100;
        }
        state.volume = vol;
        // <video>.volume 是 0~1 的浮点。
        video.volume = vol / 100;
        var el = $('volumeValue');
        if (el) {
            el.textContent = String(vol);
        }
    }

    /* 初始化：绑定控件与事件。 */
    function init(cfg) {
        // 合并配置（JSP 里会传 id/ctx/isImage 与默认列数等）。
        for (var k in cfg) {
            if (Object.prototype.hasOwnProperty.call(cfg, k)) {
                state[k] = cfg[k];
            }
        }
        // 取元素。
        video = $('srcVideo');
        canvas = $('asciiCanvas');
        ctx = canvas.getContext('2d', {alpha: false});
        // 离屏画布动态创建，不插入 DOM。
        mini = document.createElement('canvas');
        miniCtx = mini.getContext('2d', {willReadFrequently: true});
        // 图片模式下 <video> 换成 <img> 语义：这里用 video 元素也能显示图片，
        // 但为了 naturalWidth 等属性，JSP 会按类型选择元素，统一用 id=srcVideo 引用。
        // 图集初始化（若 /atlas.js 还没加载完，drawOnce 里会重试）。
        global.XuAscii.init();
        // 视频元数据就绪后重建画布并画第一帧。
        video.addEventListener('loadedmetadata', function () {
            state.rows = -1;
            resizeCanvas();
            markDirty();
            setStatus('就绪：' + (state.isImage ? '图片' : '视频') + ' ' + (state.isImage ? video.naturalWidth : video.videoWidth) + '×' + (state.isImage ? video.naturalHeight : video.videoHeight));
        });
        // 图片模式：<img> 没有 loadedmetadata 事件，用 load 事件代替。
        video.addEventListener('load', function () {
            state.rows = -1;
            resizeCanvas();
            markDirty();
        });
        // 视频播放结束自动回到停止状态。
        video.addEventListener('ended', function () {
            state.playing = false;
            setStatus('播放结束');
            syncButtons();
        });
        // 视频播放事件（用户点浏览器原生控件时同步状态）。
        video.addEventListener('play', function () {
            state.playing = true;
            syncButtons();
        });
        // 暂停事件。
        video.addEventListener('pause', function () {
            state.playing = false;
            syncButtons();
        });
        // 按钮绑定。
        var bPlay = $('btnPlay');
        if (bPlay) {
            bPlay.addEventListener('click', play);
        }
        var bPause = $('btnPause');
        if (bPause) {
            bPause.addEventListener('click', pause);
        }
        var bStop = $('btnStop');
        if (bStop) {
            bStop.addEventListener('click', stop);
        }
        // 列数滑块。
        var sCols = $('columns');
        if (sCols) {
            // 初始值来自 JSP（与后端默认值一致）。
            sCols.value = String(state.columns);
            applyColumns(sCols.value);
            sCols.addEventListener('input', function () {
                applyColumns(sCols.value);
            });
        }
        // 帧率滑块。
        var sFps = $('fps');
        if (sFps) {
            sFps.value = String(state.fps);
            applyFps(sFps.value);
            sFps.addEventListener('input', function () {
                applyFps(sFps.value);
            });
        }
        // 音量滑块。
        var sVol = $('volume');
        if (sVol) {
            sVol.value = String(state.volume);
            applyVolume(sVol.value);
            sVol.addEventListener('input', function () {
                applyVolume(sVol.value);
            });
        }
        // 背景填充开关。
        var cFill = $('fill');
        if (cFill) {
            cFill.checked = !!state.fill;
            cFill.addEventListener('change', function () {
                state.fill = cFill.checked;
                markDirty();
            });
        }
        // 键盘快捷键：空格播放/暂停、S 停止（与原版一致）。
        document.addEventListener('keydown', function (e) {
            // 输入框里按空格不算快捷键。
            if (e.target && /^(INPUT|TEXTAREA|SELECT)$/.test(e.target.tagName)) {
                return;
            }
            if (e.code === 'Space') {
                e.preventDefault();
                if (state.playing) {
                    pause();
                } else {
                    play();
                }
            } else if (e.key === 'Escape') {
                stop();
            }
        });
        // 图片模式：等图片解码完成后画一次。
        if (state.isImage) {
            if (video.complete) {
                state.rows = -1;
                resizeCanvas();
                markDirty();
            }
        } else {
            // 视频模式：预加载元数据。
            video.load();
        }
        // 启动渲染循环。
        global.requestAnimationFrame(loop);
        // 初始状态栏。
        setStatus('就绪');
        syncButtons();
    }

    /* 拼接带媒体 ID 的接口地址（供“保存 PNG / 导出 TXT”按钮使用）。 */
    function apiUrl(path, extra) {
        // 带上 id 与当前列数，服务端据此渲染同一画面。
        var url = state.ctx + path + '?id=' + encodeURIComponent(state.id)
            + '&columns=' + state.columns;
        // 视频还要带上当前时间点。
        if (!state.isImage) {
            url += '&t=' + (video.currentTime || 0).toFixed(3);
        }
        // 附加参数（例如 &save=1）。
        if (extra) {
            url += extra;
        }
        return url;
    }

    /* 暴露给页面用。 */
    global.XuPlayer = {
        init: init,
        play: play,
        pause: pause,
        stop: stop,
        apiUrl: apiUrl,
        state: state
    };
})(window);
