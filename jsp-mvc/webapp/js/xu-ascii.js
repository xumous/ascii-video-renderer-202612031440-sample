/* 徐某 ASCII 字符画渲染引擎（前端版）。
 *
 * 为什么前端也要实现一遍：播放时必须 24fps 实时出画，不能每帧都发请求给服务器；
 * 所以浏览器本地用同一份图集（由 /atlas.js 提供）逐格绘制。
 *
 * 算法必须与 Java 的 XuMouAsciiEngine / Python 的 xu_ascii.py 完全一致：
 *   luma = (0.2126R + 0.7152G + 0.0722B) / 255
 *   字符序号 = lookup[round(luma*255)]
 *   wantFg = min(1, luma + 0.26)
 *   fg = scaleColor(src, wantFg)
 *   bg = 填充开关 ? scaleColor(src, clamp((luma - cov*wantFg)/(1-cov),0,1)) : 黑
 *   像素 = bg + (fg - bg) * 蒙版alpha
 */
(function (global) {
    'use strict';

    /* 图集常量：与 Java/Python 完全一致。 */
    var CELL_W = 4;          // 字符格宽（像素）
    var CELL_H = 8;          // 字符格高（像素）
    var CELL_PIXELS = 32;    // 4×8
    var GLYPH_COUNT = 95;    // 可打印 ASCII 32~126
    var W_R = 0.2126;        // Rec.709 红色权重
    var W_G = 0.7152;        // 绿色权重
    var W_B = 0.0722;        // 蓝色权重
    var FG_BOOST = 0.26;     // 前景提亮量

    /* 解码后的图集数据（只读）。 */
    var masks = null;        // Uint8Array(95*32)，0~255 的蒙版 alpha
    var order = '';          // 95 个字符，按墨量升序
    var lookup = null;       // Uint8Array(256)，亮度 → 字符序号
    var coverage = null;     // Float32Array(95)，每字符墨量（0~1）

    /* 把 base64 字符串解码成字节数组；浏览器自带 atob。 */
    function b64ToBytes(b64) {
        // atob 得到的是“每个字符一字节”的二进制字符串。
        var bin = global.atob(b64);
        // 分配目标数组。
        var out = new Uint8Array(bin.length);
        // 逐字符取码位（charCodeAt 就是 0~255）。
        for (var i = 0; i < bin.length; i++) {
            out[i] = bin.charCodeAt(i);
        }
        return out;
    }

    /* 解析图集：必须先加载 /atlas.js（它提供 window.XU_ATLAS）。 */
    function init() {
        // 已经解码过就不重复做。
        if (masks) {
            return true;
        }
        // 图集数据还没到（脚本顺序错了）就返回 false，调用方稍后重试。
        if (!global.XU_ATLAS || !global.XU_ATLAS.base64) {
            return false;
        }
        var blob = b64ToBytes(global.XU_ATLAS.base64);
        // 长度校验：3391 = 3040 + 95 + 256，任何偏差都说明数据有问题。
        var need = GLYPH_COUNT * CELL_PIXELS + GLYPH_COUNT + 256;
        if (blob.length !== need) {
            // 抛出错误让页面上报，而不是静默画出错图。
            throw new Error('图集长度异常：期望 ' + need + '，实际 ' + blob.length);
        }
        // 前 3040 字节是蒙版，直接切片（subarray 不拷贝，省内存）。
        masks = blob.subarray(0, GLYPH_COUNT * CELL_PIXELS);
        // 中间 95 字节是字符顺序。
        var ord = '';
        for (var i = 0; i < GLYPH_COUNT; i++) {
            ord += String.fromCharCode(blob[GLYPH_COUNT * CELL_PIXELS + i]);
        }
        order = ord;
        // 最后 256 字节是亮度查找表。
        lookup = blob.subarray(GLYPH_COUNT * CELL_PIXELS + GLYPH_COUNT, need);
        // 计算每个字符的墨量：32 个像素 alpha 的平均值 / 255。
        coverage = new Float32Array(GLYPH_COUNT);
        for (var g = 0; g < GLYPH_COUNT; g++) {
            var sum = 0;
            for (var p = 0; p < CELL_PIXELS; p++) {
                sum += masks[g * CELL_PIXELS + p];
            }
            coverage[g] = sum / CELL_PIXELS / 255.0;
        }
        // 标记就绪，供调试查看。
        global.XU_ATLAS.ready = true;
        return true;
    }

    /* 按列数计算字符行数：rows = round(cols * srcH * 4 / (srcW * 8))，至少 1 行。 */
    function rowsFor(srcW, srcH, cols) {
        if (!srcW || !srcH || !cols) {
            return 0;
        }
        var v = cols * srcH * CELL_W / (srcW * CELL_H);
        // Math.round 是四舍五入（half-up），与 Java 的 rint 在 .5 边界略有差异，
        // 但行数只影响布局，1 行差异肉眼不可见，这里取更直观的 round。
        return Math.max(1, Math.round(v));
    }

    /* 保持色相缩放颜色到目标亮度，峰值超 255 时等比压回（与 Java scaleColor 一致）。 */
    function scaleColor(r, g, b, yTarget, y, out) {
        if (y < 1e-6) {
            out[0] = 0;
            out[1] = 0;
            out[2] = 0;
            return;
        }
        var scale = yTarget / y;
        var rr = r * scale, gg = g * scale, bb = b * scale;
        var peak = rr > gg ? (rr > bb ? rr : bb) : (gg > bb ? gg : bb);
        if (peak > 255) {
            var k = 255 / peak;
            rr *= k;
            gg *= k;
            bb *= k;
        }
        out[0] = rr;
        out[1] = gg;
        out[2] = bb;
    }

    /* 渲染一帧：把 cols×rows 的像素数据画成 cols*4 × rows*8 的字符画。
     *
     * grid 是 ImageData.data（RGBA 四通道），output 是目标 ImageData.data。
     * 为了性能，内层循环全部用局部变量与整数运算。
     */
    function renderGrid(grid, cols, rows, fill, out) {
        // 复用的临时数组，避免每格 new 数组。
        var fg = [0, 0, 0];
        var bg = [0, 0, 0];
        // 输出行宽（像素）。
        var outW = cols * CELL_W;
        // 写指针。
        var o = 0;
        // 逐字符行。
        for (var gy = 0; gy < rows; gy++) {
            // 逐字符列。
            for (var gx = 0; gx < cols; gx++) {
                // 源网格像素下标（RGBA 四通道，所以 ×4）。
                var si = (gy * cols + gx) * 4;
                var r = grid[si], g = grid[si + 1], b = grid[si + 2];
                // 亮度（0~255 浮点）。
                var lv = r * W_R + g * W_G + b * W_B;
                // 查表下标：四舍五入后裁剪到 0~255。
                var li = Math.round(lv);
                if (li < 0) {
                    li = 0;
                } else if (li > 255) {
                    li = 255;
                }
                // 字符序号。
                var idx = lookup[li];
                // 0~1 亮度。
                var luma = lv / 255;
                // 前景目标亮度。
                var wantFg = luma + FG_BOOST;
                if (wantFg > 1) {
                    wantFg = 1;
                }
                // 前景色。
                scaleColor(r, g, b, wantFg, luma, fg);
                // 背景色：默认黑。
                var bgR = 0, bgG = 0, bgB = 0;
                if (fill) {
                    // 该字符的墨量。
                    var cov = coverage[idx];
                    var denom = 1 - cov;
                    if (denom < 1e-6) {
                        denom = 1e-6;
                    }
                    // 反解背景亮度。
                    var bgY = (luma - cov * wantFg) / denom;
                    if (bgY < 0) {
                        bgY = 0;
                    } else if (bgY > 1) {
                        bgY = 1;
                    }
                    scaleColor(r, g, b, bgY, luma, bg);
                    bgR = bg[0];
                    bgG = bg[1];
                    bgB = bg[2];
                }
                // 前景与背景差值。
                var dR = fg[0] - bgR, dG = fg[1] - bgG, dB = fg[2] - bgB;
                // 蒙版基址。
                var mBase = idx * CELL_PIXELS;
                // 逐像素填充 4×8。
                for (var py = 0; py < CELL_H; py++) {
                    // 该像素在输出中的起点。
                    var rowStart = (gy * CELL_H + py) * outW + gx * CELL_W;
                    // 蒙版行内偏移。
                    var mb = mBase + py * CELL_W;
                    // 输出数组下标 = 像素下标 × 4。
                    var oi = rowStart * 4;
                    for (var px = 0; px < CELL_W; px++) {
                        // 蒙版 alpha（0~255）归一化成 0~1。
                        var a = masks[mb + px] / 255;
                        // 三通道线性插值后写入（ImageData 需要 0~255 整数）。
                        out[oi] = bgR + dR * a;
                        out[oi + 1] = bgG + dG * a;
                        out[oi + 2] = bgB + dB * a;
                        // alpha 固定 255（不透明）。
                        out[oi + 3] = 255;
                        oi += 4;
                    }
                }
                o += CELL_W;
            }
        }
    }

    /* 纯文本字符画：用于“导出 TXT”预览（可选，不参与实时渲染）。 */
    function textArt(grid, cols, rows) {
        var lines = [];
        for (var y = 0; y < rows; y++) {
            var line = '';
            for (var x = 0; x < cols; x++) {
                var si = (y * cols + x) * 4;
                var lv = grid[si] * W_R + grid[si + 1] * W_G + grid[si + 2] * W_B;
                var li = Math.round(lv);
                if (li < 0) {
                    li = 0;
                } else if (li > 255) {
                    li = 255;
                }
                line += order.charAt(lookup[li]);
            }
            lines.push(line);
        }
        return lines.join('\n') + '\n';
    }

    /* 导出到全局命名空间（避免污染）。 */
    global.XuAscii = {
        init: init,
        rowsFor: rowsFor,
        renderGrid: renderGrid,
        textArt: textArt,
        // 只读查询接口，调试与状态栏用。
        order: function () {
            return order;
        },
        glyphAt: function (i) {
            return order.charAt(i);
        },
        CELL_W: CELL_W,
        CELL_H: CELL_H
    };
})(window);
