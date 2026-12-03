/**
 * 徐某 ASCII 字符画渲染引擎（Node.js 版）
 *
 * 职责：把"列数 × 行数"的小网格（每个像素代表一个字符格）渲染成
 *       宽 = 列数×4、高 = 行数×8 的彩色字符画位图。
 *
 * 为什么要有这一层：后端导出视频时要逐帧把 ffmpeg 解码出的原始 RGB 帧
 * 转成字符画再喂给编码器；浏览器预览则用同一套算法（前端 ascii-client.js）
 * 逐格绘制。两边都严格照搬原版 Xyx 的公式，才能保证"预览看到的"和
 * "导出的视频"逐像素一致。
 *
 * 算法要点（逐条对应 SPEC 第 2 节，也与 python-tk/xu_ascii.py 等价）：
 *   1. luma = (0.2126R + 0.7152G + 0.0722B) / 255（Rec.709）；
 *   2. 字符序号 = 查找表[round(luma*255)]；
 *   3. 前景 wantFg = min(1, luma + 0.26)，按色相缩放到该亮度；
 *   4. 背景（可选填充）bgY = clamp((luma - cov*fgY)/(1-cov), 0, 1)；
 *   5. 用字符 4×8 alpha 蒙版在 bg→fg 之间线性插值，输出不透明像素。
 */
'use strict';

// 图集常量与查找表：所有渲染共用同一份，保证与其它版本一致。
const atlas = require('./atlas');
// 全局配置：列数范围、默认列数等。
const config = require('./config');
// 工具层：数值裁剪函数（列数/行数都要夹到合法区间）。
const util = require('./util');

// 字符格宽度（像素）——4×8 是原版固定值。
const CELL_W = atlas.CELL_W;
// 字符格高度（像素）。
const CELL_H = atlas.CELL_H;
// 每个字符的蒙版字节数（4×8=32）。
const MASK_BYTES = atlas.MASK_BYTES;
// 蒙版数据（Uint8 序列）。
const MASKS = atlas.MASKS;
// 字符顺序（按墨量升序）。
const ORDER = atlas.ORDER;
// 亮度查找表：下标 0~255，值 = 字符序号 0~94。
const LOOKUP = atlas.LOOKUP;
// 每个字符的墨量（0~1），背景填充时要用。
const COVERAGE = atlas.COVERAGE;

// Rec.709 亮度权重（与人眼感知一致，原版 QColor::luminance 就是这套系数）。
const W_R = 0.2126;
// 绿色权重最大：人眼对绿光最敏感。
const W_G = 0.7152;
// 蓝色权重最小。
const W_B = 0.0722;

/**
 * 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
 *
 * 公式：rows = round(cols * srcH * cellW / (srcW * cellH))，最少 1 行。
 * 例：1920×1080、300 列、4×8 格 → round(300*1080*4/(1920*8)) = 84 行。
 *
 * @param {number} srcW 源视频宽度（像素）
 * @param {number} srcH 源视频高度（像素）
 * @param {number} columns 字符列数
 * @returns {number} 字符行数；参数非法时返回 0，调用方据此提示"无画面"
 */
function rowCount(srcW, srcH, columns) {
    // 任一参数非正数都算非法：直接返回 0，避免除零得到 Infinity。
    if (!(srcW > 0) || !(srcH > 0) || !(columns > 0)) return 0;
    // 按公式做浮点运算，最后四舍五入（Math.round 对正数与 C++ std::round 一致）。
    const rows = Math.round((columns * srcH * CELL_W) / (srcW * CELL_H));
    // 至少 1 行：极扁的视频也不会算出 0 行导致空图。
    return Math.max(1, rows);
}

/**
 * 把 0~1 的目标亮度作用到源颜色上，得到"保持色相、亮度为 yTarget"的整数 RGB。
 *
 * 为什么不能直接乘 yTarget/255：那样会同时改变色相饱和度；
 * 原版 scaledColor 的做法是"整体等比缩放"，并且当某个通道超过 255 时
 * 再整体压回来（否则只有红通道被裁剪，颜色会发红/偏色）。
 *
 * 说明：为了性能，这里不进函数、不创建对象，直接把结果写进调用方传入的
 * 复用数组 out[0..2]——每秒 24 帧 × 5 万个字符格，任何一次对象分配都会
 * 被 V8 的垃圾回收放大成肉眼可见的卡顿。
 *
 * @param {number} r 源红 0~255
 * @param {number} g 源绿 0~255
 * @param {number} b 源蓝 0~255
 * @param {number} luma 源颜色亮度（0~1），由调用方预先算好避免重复计算
 * @param {number} yTarget 目标亮度（0~1）
 * @param {number[]} out 输出数组（复用的长度 3 数组）
 */
function scaleColorInto(r, g, b, luma, yTarget, out) {
    // 亮度接近 0 的纯黑像素：任何缩放都是 0，直接返回黑色（也避免 0 除）。
    if (luma < 1e-6) {
        // 红通道置 0。
        out[0] = 0;
        // 绿通道置 0。
        out[1] = 0;
        // 蓝通道置 0。
        out[2] = 0;
        // 结束。
        return;
    }
    // 缩放系数：目标亮度 / 当前亮度，三个通道同乘，色相不变。
    const scale = yTarget / luma;
    // 缩放后的红分量（浮点）。
    let rr = r * scale;
    // 缩放后的绿分量（浮点）。
    let gg = g * scale;
    // 缩放后的蓝分量（浮点）。
    let bb = b * scale;
    // 取三通道最大值作为峰值，用于判断是否溢出。
    const peak = rr > gg ? (rr > bb ? rr : bb) : (gg > bb ? gg : bb);
    // 峰值超过 255 说明某通道会溢出：整体等比压回，保持色相。
    if (peak > 255) {
        // 压回系数 = 255 / 峰值。
        const k = 255 / peak;
        // 红通道等比缩小。
        rr *= k;
        // 绿通道等比缩小。
        gg *= k;
        // 蓝通道等比缩小。
        bb *= k;
    }
    // 裁剪到 0~255 后**截断**取整：与 python-tk 的 `np.clip(...).astype(np.uint8)` 完全一致
    // （整数转换是截断而不是四舍五入）。前景/背景先落成整数色，逐像素插值后再统一取整一次。
    out[0] = Math.min(255, Math.max(0, Math.trunc(rr)));
    // 绿通道同上。
    out[1] = Math.min(255, Math.max(0, Math.trunc(gg)));
    // 蓝通道同上。
    out[2] = Math.min(255, Math.max(0, Math.trunc(bb)));
}

/**
 * 渲染一帧字符画。
 *
 * @param {Buffer|Uint8Array} grid 尺寸必须是 rows×columns×3 的 RGB24 原始数据，
 *        第 y 行第 x 列的像素对应字符画的第 y 行第 x 个字符格。
 * @param {number} columns 字符列数（10~800）
 * @param {number} rows 字符行数（由 rowCount 算出）
 * @param {boolean} fillBackground true=每个字符格用同色暗光补齐底色；false=纯黑底只显示笔画
 * @returns {Buffer|null} 输出 Buffer（rows*8 行 × columns*4 列 × 3 通道），参数非法返回 null
 */
function renderGrid(grid, columns, rows, fillBackground) {
    // 列数限制在原版滑块范围内，防止外部传入 0 或超大值把内存吃爆。
    const cols = Math.round(util.clampNumber(columns, config.MIN_COLUMNS, config.MAX_COLUMNS, config.DEFAULT_COLUMNS));
    // 行数至少 1 行。
    const rowN = Math.max(1, Math.round(Number(rows) || 0));
    // 数据长度必须正好等于 cols*rows*3，否则说明上游算错，直接返回 null（调用方报错）。
    if (!grid || grid.length !== cols * rowN * 3) return null;

    // 输出位图的每行字节数 = 像素宽度 × 3 通道。
    const outStride = cols * CELL_W * 3;
    // 输出位图总字节数 = 像素高度 × 每行字节数；Buffer.alloc 会清零（等价黑底）。
    const out = Buffer.alloc(rowN * CELL_H * outStride);

    // 复用的小数组：接收 scaleColorInto 的结果，避免每格创建新数组。
    const fg = [0, 0, 0];
    // 复用的数组：接收背景色结果。
    const bg = [0, 0, 0];

    // 外层按字符行遍历。
    for (let y = 0; y < rowN; y += 1) {
        // 该字符行在输出位图中的第一行像素下标。
        const outRowBase = y * CELL_H * outStride;
        // 内层按字符列遍历。
        for (let x = 0; x < cols; x += 1) {
            // 源网格中该字符格像素的起始下标（RGB 三字节）。
            const si = (y * cols + x) * 3;
            // 源红色分量。
            const r = grid[si];
            // 源绿色分量。
            const gch = grid[si + 1];
            // 源蓝色分量。
            const b = grid[si + 2];
            // 加权亮度（0~255 浮点），后面直接除 255 用；先算一次避免重复乘加。
            const luma255f = W_R * r + W_G * gch + W_B * b;
            // 归一化亮度（0~1），用于前景/背景亮度计算。
            const luma = luma255f / 255;
            // 查找表下标：四舍五入后裁剪到 0~255（与原版 luminance255 一致）。
            const l255 = Math.min(255, Math.max(0, Math.round(luma255f)));
            // 查表得到字符序号（0~94）。
            const gi = LOOKUP[l255];
            // 前景目标亮度：比原亮度亮 0.26，让笔画从底色里"浮"出来（原版固定值）。
            const wantFg = Math.min(1, luma + 0.26);
            // 计算前景色（保持色相缩放到 wantFg）。
            scaleColorInto(r, gch, b, luma, wantFg, fg);

            // 背景默认纯黑（未开启填充时）。
            let bgR = 0;
            // 背景绿默认 0。
            let bgG = 0;
            // 背景蓝默认 0。
            let bgB = 0;
            // 开启"背景颜色填充"时才反解背景亮度。
            if (fillBackground) {
                // 该字符的墨量：决定有多少面积被前景色覆盖。
                const cov = COVERAGE[gi];
                // 由"平均亮度 = 墨量*前景亮度 + (1-墨量)*背景亮度"反解背景亮度；
                // 前景亮度统一用 wantFg（与 python-tk / cpp-win32-vs / csharp 等版本口径一致）；
                // 1-cov 可能极小，用 max(1e-6) 兜底避免除零。
                let bgY = (luma - cov * wantFg) / Math.max(1e-6, 1 - cov);
                // 裁剪到 0~1，避免出现负色或过曝。
                if (bgY < 0) bgY = 0;
                // 上限裁剪。
                else if (bgY > 1) bgY = 1;
                // 用源颜色按目标亮度缩放得到背景色。
                scaleColorInto(r, gch, b, luma, bgY, bg);
                // 取红分量。
                bgR = bg[0];
                // 取绿分量。
                bgG = bg[1];
                // 取蓝分量。
                bgB = bg[2];
            }

            // 前景与背景的差值提前算好，逐像素插值时只需一次乘法（性能关键）。
            const dR = fg[0] - bgR;
            // 绿通道差值。
            const dG = fg[1] - bgG;
            // 蓝通道差值。
            const dB = fg[2] - bgB;
            // 蒙版在数组中的起始下标（每个字符 32 字节）。
            const maskBase = gi * MASK_BYTES;

            // 逐像素行（字符格高 8 行）写输出。
            for (let py = 0; py < CELL_H; py += 1) {
                // 该像素行在输出 Buffer 中的起始下标：字符行起点 + 格内行偏移 + 字符列偏移。
                let dst = outRowBase + py * outStride + x * CELL_W * 3;
                // 该像素行在蒙版中的起始下标。
                const mrow = maskBase + py * CELL_W;
                // 逐像素列（字符格宽 4 列）写输出。
                for (let px = 0; px < CELL_W; px += 1) {
                    // alpha 值 0~255：0 = 全背景，255 = 全前景。
                    const a = MASKS[mrow + px];
                    // 归一化 alpha（浮点，避免整数除法丢精度）。
                    const af = a / 255;
                    // 红通道线性插值：bg + (fg-bg)*a/255，写完统一四舍五入一次。
                    out[dst] = Math.round(bgR + dR * af);
                    // 绿通道插值。
                    out[dst + 1] = Math.round(bgG + dG * af);
                    // 蓝通道插值。
                    out[dst + 2] = Math.round(bgB + dB * af);
                    // 前进三个字节（RGB）。
                    dst += 3;
                }
            }
        }
    }
    // 返回渲染好的位图。
    return out;
}

/**
 * 把"列×行"网格转成纯文本字符画（每格一个 ASCII 字符，行尾换行）。
 *
 * 用到的知识：TXT 导出只需要字符本身，不需要颜色，所以直接查表拼字符串；
 * 用数组 join 而不是字符串 += 累加，长文本时性能更好（V8 对 += 有优化但数组更稳）。
 */
function textArtGrid(grid, columns, rows) {
    // 列数限制到合法范围，保证 TXT 与 PNG 的构图一致。
    const cols = Math.round(util.clampNumber(columns, config.MIN_COLUMNS, config.MAX_COLUMNS, config.DEFAULT_COLUMNS));
    // 行数至少 1。
    const rowN = Math.max(1, Math.round(Number(rows) || 0));
    // 长度不符说明上游算错，返回空串由调用方提示失败。
    if (!grid || grid.length !== cols * rowN * 3) return '';
    // 逐行收集字符串。
    const lines = [];
    // 外层遍历字符行。
    for (let y = 0; y < rowN; y += 1) {
        // 单行字符用一个数组拼，避免字符串反复重建。
        const line = new Array(cols);
        // 内层遍历字符列。
        for (let x = 0; x < cols; x += 1) {
            // 该格像素起始下标。
            const si = (y * cols + x) * 3;
            // 加权亮度（0~255）。
            const luma255f = W_R * grid[si] + W_G * grid[si + 1] + W_B * grid[si + 2];
            // 四舍五入 + 裁剪得到查找表下标。
            const l255 = Math.min(255, Math.max(0, Math.round(luma255f)));
            // 查表取字符序号，再从顺序串里取字符。
            line[x] = ORDER[LOOKUP[l255]];
        }
        // 该行拼接成字符串。
        lines.push(line.join(''));
    }
    // 每行后面加换行（与原版一致：最后一行也有换行）。
    return lines.join('\n') + '\n';
}

/**
 * 主动"预热"渲染引擎：第一次调用时读取常量表，避免导出第一帧时突然卡顿。
 * 同时返回图集摘要，便于 /api/version 接口向页面展示。
 */
function warmup() {
    // 构造一个 10×1 的极小网格跑一次渲染，触发所有常量访问与 JIT 编译。
    const tiny = Buffer.alloc(config.MIN_COLUMNS * 1 * 3, 128);
    // 执行一次渲染（结果不需要，直接丢弃）。
    renderGrid(tiny, config.MIN_COLUMNS, 1, true);
    // 返回图集规模信息。
    return {
        // 字符个数。
        glyphs: atlas.GLYPH_COUNT,
        // 字符格宽。
        cellW: CELL_W,
        // 字符格高。
        cellH: CELL_H,
    };
}

// 导出渲染引擎能力。
module.exports = {
    // 字符格宽。
    CELL_W,
    // 字符格高。
    CELL_H,
    // 行数换算。
    rowCount,
    // 网格渲染成位图。
    renderGrid,
    // 网格转 TXT。
    textArtGrid,
    // 预热。
    warmup,
    // 字符顺序（前端校对用）。
    ORDER,
};
