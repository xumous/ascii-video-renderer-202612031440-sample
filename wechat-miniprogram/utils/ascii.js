'use strict'; // 严格模式：渲染是热点循环，严格模式能提前发现变量作用域问题

/**
 * 徐某 ASCII 字符画渲染引擎（微信小程序版，纯 JS + Canvas 2D）
 *
 * 与 python-tk/src/xu_ascii.py、node-web-js/src/ascii.js、server/ascii.js 的数学逐项一致：
 *   luma   = (0.2126R + 0.7152G + 0.0722B) / 255        —— Rec.709 亮度
 *   wantFg = min(1, luma + 0.26)                        —— 笔画比底色亮一点
 *   fg     = scaleColor(src, wantFg)                    —— 保持色相缩放到目标亮度
 *   bgY    = clamp((luma - cov*wantFg)/(1-cov), 0, 1)   —— 由“平均亮度=墨量*前景+(1-墨量)*背景”反解
 *   bg     = scaleColor(src, bgY) 或 黑                  —— 关掉“背景填充”时纯黑
 *   pixel  = round(bg + (fg-bg) * alpha/255)            —— 用 4×8 蒙版在 bg→fg 之间线性插值
 * 输出位图尺寸 = columns*4 × rows*8，与桌面版导出的视频逐像素一致。
 *
 * 小程序端的三个不同点（都只是“怎么把结果送到屏幕”）：
 *   1. 不能直接写文件，渲染结果是 RGBA（不是 RGB），要包成 ImageData 再 putImageData；
 *   2. 预览用的帧网格来自导出服务的 /api/frame（小程序无法从 <video> 取像素）；
 *   3. 图片模式下网格由隐藏 canvas 的 drawImage + getImageData 得到（浏览器自带平滑缩放）。
 */

// 图集模块：蒙版、字符顺序、查找表、墨量都在这里
const atlas = require('./atlas.js'); // CommonJS 引用，小程序与 Node 单测都能用

// 列数下限：与原版滑块 10 一致
const MIN_COLUMNS = 10; // 最小列数
// 列数上限：与原版滑块 800 一致
const MAX_COLUMNS = 800; // 最大列数
// Rec.709 亮度权重，提成常量避免每个像素重复写数字
const WR = 0.2126; // 红色权重
const WG = 0.7152; // 绿色权重（人眼最敏感，权重最大）
const WB = 0.0722; // 蓝色权重（人眼最不敏感）

/**
 * 银行家舍入（四舍六入五取偶），与 Python 的 round()/numpy.rint() 行为一致。
 * 为什么不用 Math.round：Math.round(2.5)=3 是“五入”，Python 的 rint 是“五取偶”（2.5→2）。
 * 查找表下标只差 1 级亮度肉眼不可见，但既然要求逐像素一致，就实现同一个舍入规则。
 */
function rint(v) { // v 是任意浮点数（本函数入参都 >= 0）
    const f = Math.floor(v); // 整数部分，例如 2.5 → 2
    const d = v - f; // 小数部分，0 <= d < 1
    if (d < 0.5) return f; // 2.4 → 2
    if (d > 0.5) return f + 1; // 2.6 → 3
    return (f % 2 === 0) ? f : f + 1; // 正好 0.5：偶留奇进（2.5 → 2，3.5 → 4）
}

/**
 * 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
 * 公式：rows = round(columns * srcH * cellW / (srcW * cellH))，最少 1 行。
 * 例：1920×1080、300 列、4×8 格 → 300*1080*4/(1920*8) = 84.375 → 84 行。
 */
function rowCount(srcW, srcH, columns) { // 返回字符行数
    if (srcW <= 0 || srcH <= 0 || columns <= 0) return 0; // 参数非法返回 0，调用方据此显示“无图像”
    // 字符格至少 1 像素，防止外部传入 0 导致除零
    const cw = Math.max(1, atlas.CELL_W); // 实际格宽
    const ch = Math.max(1, atlas.CELL_H); // 实际格高
    return Math.max(1, rint(columns * srcH * cw / (srcW * ch))); // 银行家舍入，最少 1 行
}

/**
 * 保持色相把颜色缩放到目标亮度，峰值超 255 时等比压回，避免某个通道先溢出造成偏色。
 * 对应 Python 的 _scale_color，对应原版 Qt 的 Xyx::scaledColor。
 * 注意：结果要先转成 0~255 的整数（与 Python 版“先转 uint8 再插值”一致），否则会差 1 个色阶。
 *
 * @param {number} r 源像素红 0~255
 * @param {number} g 源像素绿 0~255
 * @param {number} b 源像素蓝 0~255
 * @param {number} yTarget 目标亮度 0~1
 * @param {Array<number>} out 复用的三元数组（每帧几万个格子，不能每个都 new）
 */
function scaleColor(r, g, b, yTarget, out) { // 结果写进 out
    // 当前像素亮度（0~1）
    const y = (r * WR + g * WG + b * WB) / 255; // 与 luma 公式相同
    if (y < 1e-6) { // 全黑像素无法缩放（方向不确定），按原版约定直接输出黑
        out[0] = 0; // 红 0
        out[1] = 0; // 绿 0
        out[2] = 0; // 蓝 0
        return out; // 提前返回
    }
    // 缩放系数 = 目标亮度 / 当前亮度；max 保护避免除零
    const s = yTarget / Math.max(y, 1e-6); // 三通道同乘，色相不变
    let rr = r * s; // 红
    let gg = g * s; // 绿
    let bb = b * s; // 蓝
    const peak = Math.max(rr, gg, bb); // 三通道最大值
    if (peak > 255) { // 过曝时整体压回（只裁单通道会偏色）
        const k = 255 / Math.max(peak, 1e-6); // 压回系数
        rr *= k; // 红
        gg *= k; // 绿
        bb *= k; // 蓝
    }
    out[0] = rint(Math.min(255, Math.max(0, rr))); // 红：裁剪 + 银行家舍入
    out[1] = rint(Math.min(255, Math.max(0, gg))); // 绿
    out[2] = rint(Math.min(255, Math.max(0, bb))); // 蓝
    return out; // 返回同一个数组
}

/**
 * 把“列×行”的网格渲染成 RGBA 像素缓冲（可直接塞进 ImageData）。
 *
 * @param {Uint8Array|Uint8ClampedArray} grid 长度 rows*columns*3 的 RGB 字节流（一格一像素）
 * @param {number} columns 字符列数
 * @param {number} rows 字符行数
 * @param {boolean} fillBackground true=用同色暗光补齐底色；false=纯黑底只显示彩色笔画
 * @returns {Uint8ClampedArray} 长度 rows*8 * columns*4 * 4 的 RGBA
 */
function renderGridRgba(grid, columns, rows, fillBackground) { // 主渲染入口
    // 输出位图宽高：列数×4、行数×8（char cell 固定）
    const outW = columns * atlas.CELL_W; // 例如 300 列 → 1200 像素
    const outH = rows * atlas.CELL_H; // 例如 84 行 → 672 像素
    // 输出缓冲：RGBA 每像素 4 字节；new 出来的 Uint8ClampedArray 自动填 0（黑色 + 全透明）
    const out = new Uint8ClampedArray(outW * outH * 4); // 直接被 ImageData.data 接管
    const fg = [0, 0, 0]; // 复用的前景色数组
    const bg = [0, 0, 0]; // 复用的背景色数组
    const masks = atlas.getMasks(); // 95×32 蒙版视图
    const lookup = atlas.getLookup(); // 256 项亮度→字符序号
    const coverage = atlas.getCoverage(); // 95 项字符墨量
    for (let cy = 0; cy < rows; cy++) { // 逐字符行
        const baseY = cy * atlas.CELL_H; // 该行在输出位图中的起始像素行
        for (let cx = 0; cx < columns; cx++) { // 逐字符列
            const p = (cy * columns + cx) * 3; // 该格子在网格里的字节下标（每格 3 字节）
            const r = grid[p]; // 源像素红
            const g = grid[p + 1]; // 源像素绿
            const b = grid[p + 2]; // 源像素蓝
            const y = (r * WR + g * WG + b * WB) / 255; // 浮点亮度 0~1
            const y255 = Math.min(255, Math.max(0, rint(r * WR + g * WG + b * WB))); // 整数亮度，查表下标
            const idx = lookup[y255]; // 该格子用哪个字符（0~94）
            const cov = coverage[idx]; // 该字符墨量，用于反推背景色
            const wantFg = Math.min(1, y + 0.26); // 前景亮度：笔画比底色亮一点
            scaleColor(r, g, b, wantFg, fg); // 前景色（0~255 整数）
            if (fillBackground) { // 勾选“背景颜色填充”
                let bgY = (y - cov * wantFg) / Math.max(1e-6, 1 - cov); // 反解背景亮度
                bgY = Math.min(1, Math.max(0, bgY)); // 裁剪到 0~1
                scaleColor(r, g, b, bgY, bg); // 背景色保持色相缩放
            } else { // 未勾选：纯黑底
                bg[0] = 0; // 红
                bg[1] = 0; // 绿
                bg[2] = 0; // 蓝
            }
            const mOff = idx * atlas.CELL_W * atlas.CELL_H; // 该字符蒙版起始字节（32 字节/字符）
            const baseX = cx * atlas.CELL_W; // 该格子在输出位图中的起始像素列
            const dr = fg[0] - bg[0]; // 红差值：循环内复用
            const dg = fg[1] - bg[1]; // 绿差值
            const db = fg[2] - bg[2]; // 蓝差值
            for (let gy = 0; gy < atlas.CELL_H; gy++) { // 格内 8 行
                const rowStart = ((baseY + gy) * outW + baseX) * 4; // 该像素行起始字节（RGBA 每像素 4 字节）
                const mRow = mOff + gy * atlas.CELL_W; // 蒙版对应行起始
                for (let gx = 0; gx < atlas.CELL_W; gx++) { // 格内 4 列
                    const a = masks[mRow + gx]; // 蒙版 alpha 0~255
                    const o = rowStart + gx * 4; // 该像素在输出缓冲中的下标
                    out[o] = rint(bg[0] + dr * a / 255); // 红：bg + (fg-bg)*alpha/255
                    out[o + 1] = rint(bg[1] + dg * a / 255); // 绿
                    out[o + 2] = rint(bg[2] + db * a / 255); // 蓝
                    out[o + 3] = 255; // alpha 固定不透明：与桌面版输出的 RGB 位图等价
                }
            }
        }
    }
    return out; // 交给调用方 putImageData
}

/**
 * 把“列×行”网格转成纯文本字符画（每格一个字符，行尾 \n）。
 * 对应 Python 的 text_art_grid；导出 TXT 用它。
 */
function textGrid(grid, columns, rows) { // 返回字符串
    const lookup = atlas.getLookup(); // 亮度→序号
    const order = atlas.getOrder(); // 序号→字符
    const lines = []; // 行数组，最后 join
    for (let y = 0; y < rows; y++) { // 逐行
        const chars = new Array(columns); // 定长数组，比字符串 += 快
        for (let x = 0; x < columns; x++) { // 逐列
            const p = (y * columns + x) * 3; // 该格字节下标
            const y255 = Math.min(255, Math.max(0, rint(grid[p] * WR + grid[p + 1] * WG + grid[p + 2] * WB))); // 整数亮度
            chars[x] = order[lookup[y255]]; // 查表取字符
        }
        lines.push(chars.join('')); // 拼成一行
    }
    return lines.length ? lines.join('\n') + '\n' : ''; // 每行都以 \n 结尾，与 Python 版一致
}

/**
 * 把 canvas getImageData 拿到的 RGBA 像素转成“列×行”的 RGB 网格。
 * 用途：图片模式下，先把图片画到 columns×rows 的隐藏 canvas 上（浏览器做平滑缩放），
 *      再把像素读出来交给 renderGridRgba，等于复用了 Python 版的 _resize_bilinear + render_grid。
 */
function imageDataToGrid(imageData) { // imageData 是 { data, width, height }
    const w = imageData.width; // 网格宽 = 列数
    const h = imageData.height; // 网格高 = 行数
    const src = imageData.data; // RGBA
    const grid = new Uint8Array(w * h * 3); // 目标 RGB
    for (let i = 0, j = 0; i < src.length; i += 4, j += 3) { // 每 4 字节读一次，写 3 字节
        grid[j] = src[i]; // 红
        grid[j + 1] = src[i + 1]; // 绿
        grid[j + 2] = src[i + 2]; // 蓝
    }
    return grid; // 返回网格
}

/**
 * 把渲染结果直接画到 Canvas 2D 上下文上。
 * 为什么不用 fillRect 逐像素画：300 列 × 84 行 = 80 万个像素，逐点 fillRect 会卡死；
 * putImageData 是一次性的位图上传，GPU 侧最快。
 * 返回 { width, height } 供页面更新画布尺寸与状态栏。
 */
function drawToContext(ctx, canvasNode, grid, columns, rows, fillBackground) { // 直接落屏
    const outW = columns * atlas.CELL_W; // 位图宽
    const outH = rows * atlas.CELL_H; // 位图高
    if (!canvasNode) return {width: 0, height: 0}; // 防御：画布还没初始化
    // 尺寸变了要重设 node.width/height（会清空画布，所以放在 putImageData 之前）
    if (canvasNode.width !== outW) canvasNode.width = outW; // 宽
    if (canvasNode.height !== outH) canvasNode.height = outH; // 高
    const rgba = renderGridRgba(grid, columns, rows, fillBackground); // 渲染成 RGBA
    const img = ctx.createImageData(outW, outH); // 创建与画布同尺寸的 ImageData
    img.data.set(rgba); // 拷贝像素（set 是内存复制，很快）
    ctx.putImageData(img, 0, 0); // 一次性上传到画布
    return {width: outW, height: outH}; // 返回尺寸
}

// 对外导出
module.exports = { // 模块导出
    MIN_COLUMNS, // 10
    MAX_COLUMNS, // 800
    rint, // 银行家舍入（自检用）
    rowCount, // 行数换算
    scaleColor, // 保色相缩放（自检用）
    renderGridRgba, // 网格 → RGBA
    textGrid, // 网格 → 文本
    imageDataToGrid, // ImageData → 网格
    drawToContext, // 网格 → 画布
};
