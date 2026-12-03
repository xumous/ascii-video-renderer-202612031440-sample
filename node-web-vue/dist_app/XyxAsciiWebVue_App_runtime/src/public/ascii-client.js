/**
 * 徐某 ASCII 字符画前端渲染器（浏览器版）
 *
 * 职责：拿到后端推来的"列×行"RGB 网格帧，用内嵌图集逐格画到 canvas 上。
 * 保存 PNG/TXT 也直接基于这份网格数据生成，保证"看到的"和"存下来的"完全一致。
 *
 * 算法与 src/server/engine.js、python-tk/xu_ascii.py、qt-cpp/x.. 的 Xyx **逐条相同**：
 *   1. luma = (0.2126R + 0.7152G + 0.0722B) / 255；
 *   2. 字符序号 = 查找表[round(luma*255)]；
 *   3. 前景 wantFg = min(1, luma + 0.26)，保持色相缩放；
 *   4. 背景（可选）bgY = clamp((luma - cov*fgY)/(1-cov), 0, 1)；
 *   5. 用 4×8 alpha 蒙版在 bg→fg 之间插值，写出不透明像素。
 *
 * 性能考虑：每帧要写 1200×1352×4 ≈ 6.5MB 像素数据，所以
 *   * ImageData 只在尺寸变化时创建一次，后面反复复用（否则每帧 6MB 垃圾会让 GC 拖慢播放）；
 *   * 所有颜色运算用局部变量，避免在热循环里创建数组/对象。
 */
(function () {
    'use strict';

    // 图集数据由 atlas-data.js 提前挂到 window 上。
    var RAW = window.XU_ATLAS_DATA;
    // 数据缺失说明脚本没加载成功，直接抛出可读错误，免得后面画成一团黑。
    if (!RAW || !RAW.blobBase64) throw new Error('缺少图集数据 atlas-data.js');

    // 字符格宽度（4 像素）。
    var CELL_W = RAW.cellW;
    // 字符格高度（8 像素）。
    var CELL_H = RAW.cellH;
    // 可打印 ASCII 字符数量（95）。
    var GLYPHS = RAW.glyphCount;
    // 每个字符的蒙版字节数（32）。
    var MASK_BYTES = CELL_W * CELL_H;

    /**
     * 把 base64 文本解码成字节数组。
     *
     * 用到的知识：浏览器自带 atob 只能解出"每字符一字节"的二进制字符串，
     * 所以还要逐字符取 charCodeAt 填进 Uint8Array。
     */
    function decodeBase64(text) {
        // atob 解码（内容均为合法 base64）。
        var binary = window.atob(text);
        // 预分配同样长度的字节数组。
        var bytes = new Uint8Array(binary.length);
        // 逐字符转成 0~255 的字节。
        for (var i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
        // 返回字节数组。
        return bytes;
    }

    // 解码整个图集 blob（3391 字节）。
    var BLOB = decodeBase64(RAW.blobBase64);
    // 蒙版区：前 95×32 字节。
    var MASKS = BLOB.subarray(0, GLYPHS * MASK_BYTES);
    // 字符顺序区：紧接蒙版后的 95 字节。
    var ORDER = '';
    // 逐个字符转成字符串（String.fromCharCode 支持 ASCII）。
    for (var oi = 0; oi < GLYPHS; oi += 1) ORDER += String.fromCharCode(BLOB[GLYPHS * MASK_BYTES + oi]);
    // 查找表区：最后 256 字节（亮度 → 字符序号）。
    var LOOKUP = BLOB.subarray(GLYPHS * MASK_BYTES + GLYPHS);

    // 预计算每个字符的墨量（0~1）：蒙版 32 个像素的平均 alpha。
    var COVERAGE = new Float32Array(GLYPHS);
    // 外层遍历字符。
    for (var gi = 0; gi < GLYPHS; gi += 1) {
        // 累加 32 个 alpha。
        var sum = 0;
        // 内层遍历蒙版字节。
        for (var mi = 0; mi < MASK_BYTES; mi += 1) sum += MASKS[gi * MASK_BYTES + mi];
        // 平均并归一化到 0~1。
        COVERAGE[gi] = sum / MASK_BYTES / 255;
    }

    // Rec.709 亮度权重（绿色最大，与人眼感知一致）。
    var W_R = 0.2126;
    // 绿色权重。
    var W_G = 0.7152;
    // 蓝色权重。
    var W_B = 0.0722;

    /**
     * 按原视频宽高比换算字符行数（与后端 rowCount 同一公式）。
     */
    function rowCount(srcW, srcH, columns) {
        // 参数非法返回 0。
        if (!(srcW > 0) || !(srcH > 0) || !(columns > 0)) return 0;
        // 四舍五入，最少 1 行。
        return Math.max(1, Math.round((columns * srcH * CELL_W) / (srcW * CELL_H)));
    }

    /**
     * 把网格帧渲染到 canvas。
     *
     * @param {HTMLCanvasElement} canvas 目标画布（会自动设成 cols*4 × rows*8）
     * @param {Uint8Array|Uint8ClampedArray|ArrayBufferView} grid 长度 cols*rows*3 的 RGB 数据
     * @param {number} cols 字符列数
     * @param {number} rows 字符行数
     * @param {boolean} fillBackground 是否填充字符格背景
     */
    function renderTo(canvas, grid, cols, rows, fillBackground) {
        // 输出像素宽高。
        var w = cols * CELL_W;
        var h = rows * CELL_H;
        // 尺寸变了才重置画布（重置会清空缓存），并丢弃旧的 ImageData 缓存。
        if (canvas.width !== w || canvas.height !== h) {
            canvas.width = w;
            canvas.height = h;
            canvas.__xuImageData = null;
        }
        // 取 2D 上下文（willReadFrequently 关闭，因为这里只写不读）。
        var ctx = canvas.getContext('2d');
        // 取出缓存的 ImageData，尺寸不符就重建。
        var img = canvas.__xuImageData;
        if (!img || img.width !== w || img.height !== h) {
            // 新建一块与画布同尺寸的像素缓冲。
            img = ctx.createImageData(w, h);
            // 缓存到画布对象上，下一帧直接复用。
            canvas.__xuImageData = img;
        }
        // 像素数据（RGBA，每像素 4 字节）。
        var px = img.data;
        // 每行像素的字节数。
        var stride = w * 4;

        // 外层遍历字符行。
        for (var y = 0; y < rows; y += 1) {
            // 该字符行在输出中的起始像素行。
            var baseRow = y * CELL_H;
            // 内层遍历字符列。
            for (var x = 0; x < cols; x += 1) {
                // 该字符格在网格中的起始下标。
                var si = (y * cols + x) * 3;
                // 源红色。
                var r = grid[si];
                // 源绿色。
                var gch = grid[si + 1];
                // 源蓝色。
                var b = grid[si + 2];
                // 加权亮度（0~255）。
                var luma255f = W_R * r + W_G * gch + W_B * b;
                // 归一化亮度（0~1）。
                var luma = luma255f / 255;
                // 查找表下标（四舍五入 + 裁剪）。
                var l255 = Math.round(luma255f);
                if (l255 < 0) l255 = 0;
                else if (l255 > 255) l255 = 255;
                // 字符序号。
                var idx = LOOKUP[l255];

                // ---- 前景色：保持色相缩放到 wantFg ----
                var wantFg = luma + 0.26;
                if (wantFg > 1) wantFg = 1;
                // 前景 RGB 分量。
                var fgR = 0;
                var fgG = 0;
                var fgB = 0;
                // 亮度接近 0 时整格为黑（避免 0 除）。
                if (luma >= 1e-6) {
                    // 缩放系数。
                    var scale = wantFg / luma;
                    // 三分量等比放大。
                    var rr = r * scale;
                    var gg = gch * scale;
                    var bb = b * scale;
                    // 峰值。
                    var peak = rr > gg ? (rr > bb ? rr : bb) : (gg > bb ? gg : bb);
                    // 峰值超过 255 就整体压回，保持色相。
                    if (peak > 255) {
                        var k = 255 / peak;
                        rr *= k;
                        gg *= k;
                        bb *= k;
                    }
                    // 裁剪后截断取整（与后端 / python-tk 的 astype(uint8) 一致）。
                    fgR = Math.min(255, Math.max(0, Math.trunc(rr)));
                    fgG = Math.min(255, Math.max(0, Math.trunc(gg)));
                    fgB = Math.min(255, Math.max(0, Math.trunc(bb)));
                }

                // ---- 背景色 ----
                var bgR = 0;
                var bgG = 0;
                var bgB = 0;
                // 只有开启填充且源像素非黑时才计算背景。
                if (fillBackground && luma >= 1e-6) {
                    // 该字符的墨量。
                    var cov = COVERAGE[idx];
                    // 反解背景亮度：前景亮度统一用 wantFg，与后端/其它版本口径一致。
                    var denom = 1 - cov;
                    if (denom < 1e-6) denom = 1e-6;
                    var bgY = (luma - cov * wantFg) / denom;
                    // 裁剪到 0~1。
                    if (bgY < 0) bgY = 0;
                    else if (bgY > 1) bgY = 1;
                    // 同样按色相缩放。
                    var s2 = bgY / luma;
                    var r2 = r * s2;
                    var g2 = gch * s2;
                    var b2 = b * s2;
                    // 峰值压回。
                    var peak2 = r2 > g2 ? (r2 > b2 ? r2 : b2) : (g2 > b2 ? g2 : b2);
                    if (peak2 > 255) {
                        var k2 = 255 / peak2;
                        r2 *= k2;
                        g2 *= k2;
                        b2 *= k2;
                    }
                    // 量化：裁剪后截断取整（与后端一致）。
                    bgR = Math.min(255, Math.max(0, Math.trunc(r2)));
                    bgG = Math.min(255, Math.max(0, Math.trunc(g2)));
                    bgB = Math.min(255, Math.max(0, Math.trunc(b2)));
                }

                // 前景与背景差值（逐像素插值用）。
                var dR = fgR - bgR;
                var dG = fgG - bgG;
                var dB = fgB - bgB;
                // 该字符蒙版的起始下标。
                var maskBase = idx * MASK_BYTES;

                // 逐像素行（8 行）。
                for (var py = 0; py < CELL_H; py += 1) {
                    // 该像素行第一个像素在 px 中的下标。
                    var rowStart = (baseRow + py) * stride + x * CELL_W * 4;
                    // 蒙版该行的起始下标。
                    var mrow = maskBase + py * CELL_W;
                    // 逐像素列（4 列）。
                    for (var pxx = 0; pxx < CELL_W; pxx += 1) {
                        // alpha 0~255。
                        var a = MASKS[mrow + pxx];
                        // 当前像素下标。
                        var dst = rowStart + pxx * 4;
                        // 红通道线性插值（四舍五入，与后端实现一致）。
                        px[dst] = bgR + Math.round((dR * a) / 255);
                        // 绿通道。
                        px[dst + 1] = bgG + Math.round((dG * a) / 255);
                        // 蓝通道。
                        px[dst + 2] = bgB + Math.round((dB * a) / 255);
                        // 不透明。
                        px[dst + 3] = 255;
                    }
                }
            }
        }
        // 把像素缓冲一次性贴到画布（比逐格 fillRect 快几十倍）。
        ctx.putImageData(img, 0, 0);
    }

    /**
     * 把网格帧转成 TXT 字符画（每格一个字符，行尾换行）。
     */
    function textArt(grid, cols, rows) {
        // 逐行拼接。
        var lines = [];
        // 外层行。
        for (var y = 0; y < rows; y += 1) {
            // 单行字符数组。
            var line = new Array(cols);
            // 内层列。
            for (var x = 0; x < cols; x += 1) {
                // 网格下标。
                var si = (y * cols + x) * 3;
                // 亮度。
                var l255 = Math.round(W_R * grid[si] + W_G * grid[si + 1] + W_B * grid[si + 2]);
                // 裁剪。
                if (l255 < 0) l255 = 0;
                else if (l255 > 255) l255 = 255;
                // 查表取字符。
                line[x] = ORDER[LOOKUP[l255]];
            }
            // 拼成一行。
            lines.push(line.join(''));
        }
        // 每行都带换行。
        return lines.join('\n') + '\n';
    }

    /**
     * 用一张静态图片生成网格帧（把图片缩到 cols×rows 后取像素）。
     *
     * 用到的知识：drawImage 的平滑缩放效果等价于原版的 SmoothTransformation，
     * 因此静态图预览与视频预览的取色口径一致。
     */
    function imageToGrid(image, cols, rows) {
        // 用离屏 canvas 做缩放（不插入文档，纯计算）。
        var off = document.createElement('canvas');
        // 设为网格尺寸：一个像素就是一个字符格。
        off.width = cols;
        off.height = rows;
        // 取上下文。
        var ctx = off.getContext('2d', {willReadFrequently: true});
        // 先铺黑底：带透明通道的 PNG 不会因为透明变成白色。
        ctx.fillStyle = '#000';
        ctx.fillRect(0, 0, cols, rows);
        // 平滑缩放绘制。
        ctx.imageSmoothingEnabled = true;
        ctx.imageSmoothingQuality = 'high';
        ctx.drawImage(image, 0, 0, cols, rows);
        // 取像素数据（每像素 RGBA）。
        var data = ctx.getImageData(0, 0, cols, rows).data;
        // 转成 rgb24 数组（去掉 alpha）。
        var out = new Uint8Array(cols * rows * 3);
        // 逐像素搬运。
        for (var i = 0; i < cols * rows; i += 1) {
            out[i * 3] = data[i * 4];
            out[i * 3 + 1] = data[i * 4 + 1];
            out[i * 3 + 2] = data[i * 4 + 2];
        }
        // 返回网格。
        return out;
    }

    // 暴露给 app.js 使用。
    window.XuAsciiClient = {
        // 字符格尺寸。
        cellW: CELL_W,
        cellH: CELL_H,
        // 字符顺序（调试/校验用）。
        order: ORDER,
        // 行数换算。
        rowCount: rowCount,
        // 渲染到 canvas。
        renderTo: renderTo,
        // 网格转 TXT。
        textArt: textArt,
        // 图片转网格。
        imageToGrid: imageToGrid,
    };
})();
