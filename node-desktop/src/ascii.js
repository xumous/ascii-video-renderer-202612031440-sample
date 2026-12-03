'use strict'; // 严格模式：字符渲染是热点循环，严格模式能提前暴露未声明变量等错误
// ↑ CommonJS 模块包装下，严格模式只作用于本文件，不影响调用方（渲染进程里 <script> 同样是文件级作用域）

/**
 * 徐某 ASCII 字符画渲染引擎（Electron 版，零依赖纯 JS 实现）
 *
 * 对应 Python 版的 python-tk/src/xu_ascii.py，两边的数学必须逐项一致：
 *   luma   = (0.2126R + 0.7152G + 0.0722B) / 255        —— Rec.709 亮度
 *   wantFg = min(1, luma + 0.26)                        —— 笔画比底色亮一点
 *   fg     = scaleColor(src, wantFg)                    —— 保色相缩放到目标亮度
 *   bgY    = clamp((luma - cov*wantFg)/(1-cov), 0, 1)   —— 由“平均亮度=墨量*前景+(1-墨量)*背景”反解
 *   bg     = scaleColor(src, bgY) 或 黑
 *   pixel  = round(bg + (fg-bg) * alpha/255)
 * 输出位图尺寸 = columns*4 × rows*8，与桌面版导出的视频逐像素一致。
 *
 * 双运行环境：主进程用 require('./ascii') 做导出渲染，渲染进程用 <script> 载入做实时预览，
 * 两边跑的是同一份代码，因此“预览看到的”和“导出的”必然一致。
 *
 * 为什么要用“网格渲染”而不是“任意帧渲染”：
 *   播放与导出时 ffmpeg 已经把画面缩放成“列×行”的小网格（每格一个像素），
 *   直接对网格渲染可以省掉一次双线性缩放，速度更快，也避免两种缩放算法带来的差异。
 */

// 引入图集模块：蒙版、字符顺序、查找表、墨量表都在这里
// Node 环境用 require；浏览器环境（渲染进程）由 <script src="atlas.js"> 提前挂好 window.XuAtlas
const atlas = (typeof module === 'object' && module.exports)
    ? require('./atlas') // 主进程：Node 的 require 会缓存，第二次调用不再读盘
    : window.XuAtlas; // 渲染进程：直接取全局对象

/**
 * 分配字节缓冲：Node 有 Buffer，浏览器只有 Uint8Array。
 * 为什么不用 new Uint8Array 统一：Buffer 写入 ffmpeg 管道更方便（pipe/写入 API 都认 Buffer），
 * Node 下仍优先 Buffer.allocUnsafe（不填零、速度快）。
 */
function allocBytes(size) { // size 是字节数
    // Node 环境走 Buffer（导出视频要直接写管道，必须是 Buffer/兼容 Uint8Array）
    if (typeof Buffer !== 'undefined') return Buffer.allocUnsafe(size); // 不填零，随后每个字节都会被覆盖
    // 浏览器环境用 Uint8Array，canvasputImageData 直接吃这个
    return new Uint8Array(size); // 长度固定
} // 函数结束

// 列数下限：和原版滑块 10 一致，低于 10 列字符画没有可读性
const MIN_COLUMNS = 10; // 最小列数
// 列数上限：和原版滑块 800 一致，再大输出视频分辨率会爆掉
const MAX_COLUMNS = 800; // 最大列数

// Rec.709 亮度权重，提成常量避免每个像素反复查表
const WR = 0.2126; // 红色权重
const WG = 0.7152; // 绿色权重（人眼最敏感，权重最大）
const WB = 0.0722; // 蓝色权重（人眼最不敏感）

/**
 * 银行家舍入（四舍六入五取偶），与 Python 的 round()/numpy.rint() 行为一致。
 * 为什么不用 Math.round：Math.round(0.5)=1、Math.round(2.5)=3，是“五入”；
 * Python 的 rint 是“五取偶”（2.5→2、3.5→4）。查找表下标只差 1 级亮度肉眼不可见，
 * 但既然 SPEC 要求逐像素一致，就老老实实实现同一个舍入规则。
 */
function rint(v) { // v 是任意浮点数
    // 先取整数部分（正数向下取整）；本函数所有入参都 >= 0，所以不用处理负数分支
    const f = Math.floor(v); // 例如 2.5 → 2
    // 小数部分：0 <= d < 1
    const d = v - f; // 例如 2.5 → 0.5
    // 小于 0.5 直接舍弃小数
    if (d < 0.5) return f; // 2.4 → 2
    // 大于 0.5 进位
    if (d > 0.5) return f + 1; // 2.6 → 3
    // 正好 0.5：看整数部分奇偶，偶数保留、奇数进位（这就是“五取偶”）
    return (f % 2 === 0) ? f : f + 1; // 2.5 → 2，3.5 → 4
}

/**
 * 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
 * 公式：rows = round(columns * srcH * cellW / (srcW * cellH))，至少 1 行。
 * 例：1920×1080、300 列、4×8 格 → 300*1080*4/(1920*8) = 84.375 → 84 行。
 */
function rowCount(srcW, srcH, columns, cellW = atlas.CELL_W, cellH = atlas.CELL_H) { // 参数带默认值，调用方可省略格宽高
    // 参数非法（0 或负数）时返回 0，调用方据此显示“无图像”，避免除零得到 Infinity
    if (srcW <= 0 || srcH <= 0 || columns <= 0) return 0; // 早退分支
    // 字符格至少 1 像素，防止外部传入 0 导致除零
    const cw = Math.max(1, cellW); // 实际使用的格宽
    // 同上，格高也要保护
    const ch = Math.max(1, cellH); // 实际使用的格高
    // 浮点计算后按银行家舍入取整，最少 1 行（视频很扁时也不能是 0 行）
    return Math.max(1, rint(columns * srcH * cw / (srcW * ch))); // 例如 84
}

/**
 * 保持色相把颜色缩放到目标亮度，峰值超 255 时等比压回，避免某个通道先溢出造成偏色。
 * 对应 Python 的 _scale_color，对应原版 Qt 的 Xyx::scaledColor。
 * 注意：返回值是 0~255 的 uint8（已经四舍五入并裁剪），Python 版也是先转 uint8 再做插值，
 * 所以这里必须写回 Uint8 级精度，否则前景色/背景色会与桌面版差 1 个色阶。
 *
 * @param {number} r 源像素红（0~255）
 * @param {number} g 源像素绿（0~255）
 * @param {number} b 源像素蓝（0~255）
 * @param {number} yTarget 目标亮度（0~1）
 * @param {Array<number>} out 复用的三元数组，避免每个格子都 new 一个数组（每帧 5 万格子会很浪费）
 */
function scaleColor(r, g, b, yTarget, out) { // 纯函数式写入 out
    // 当前像素亮度（0~1）
    const y = (r * WR + g * WG + b * WB) / 255; // 与 luma 公式相同
    // 全黑像素无法缩放（方向不确定），按原版约定直接输出黑色
    if (y < 1e-6) { // 极端暗的像素
        out[0] = 0; // 红通道 0
        out[1] = 0; // 绿通道 0
        out[2] = 0; // 蓝通道 0
        return out; // 提前返回，避免后面的除法
    }
    // 缩放系数 = 目标亮度 / 当前亮度；max 保护避免除零（理论上 y>1e-6 已保证）
    const s = yTarget / Math.max(y, 1e-6); // 三个通道同乘，色相不变
    // 三个通道同时缩放
    let rr = r * s; // 红
    let gg = g * s; // 绿
    let bb = b * s; // 蓝
    // 找出最大的通道值，判断是否溢出
    const peak = Math.max(rr, gg, bb); // 三通道最大值
    // 峰值超 255 就整体压回（不能只裁单通道，那样会偏色）
    if (peak > 255) { // 只有过曝时才需要压
        const k = 255 / Math.max(peak, 1e-6); // 压回系数
        rr *= k; // 红按比例压
        gg *= k; // 绿按比例压
        bb *= k; // 蓝按比例压
    }
    // 裁剪到 0~255 后按银行家舍入转整数，写回复用数组
    out[0] = rint(Math.min(255, Math.max(0, rr))); // 红通道
    out[1] = rint(Math.min(255, Math.max(0, gg))); // 绿通道
    out[2] = rint(Math.min(255, Math.max(0, bb))); // 蓝通道
    return out; // 返回同一个数组（调用方直接读取，不再拷贝）
}

/**
 * 把“列×行”的小网格渲染成 columns*4 × rows*8 的 RGB 字符画。
 *
 * @param {Buffer|Uint8Array} grid 长度 rows*columns*3 的 RGB 字节流（必须是“一格一像素”）
 * @param {number} columns 字符列数
 * @param {number} rows 字符行数
 * @param {boolean} fillBackground true=用同色暗光补齐底色；false=纯黑底只显示彩色笔画
 * @returns {Buffer} 长度 rows*8*columns*4*3 的 RGB 图像数据（可直接喂给 ffmpeg 的 rawvideo）
 */
function renderGrid(grid, columns, rows, fillBackground) { // 主渲染入口
    // 输出位图宽度 = 列数 × 4
    const outW = columns * atlas.CELL_W; // 例如 300 列 → 1200 像素
    // 输出位图高度 = 行数 × 8
    const outH = rows * atlas.CELL_H; // 例如 84 行 → 672 像素
    // 预分配输出缓冲：allocUnsafe 不填零，速度快；每个字节随后都会被覆盖，不存在脏数据风险
    const out = allocBytes(outW * outH * 3); // 每个像素 3 字节（主进程是 Buffer，渲染进程是 Uint8Array）
    // 复用前景色数组（每个格子写一次）
    const fg = [0, 0, 0]; // 前景色 RGB
    // 复用背景色数组
    const bg = [0, 0, 0]; // 背景色 RGB
    // 取出蒙版与查找表的本地引用，减少属性访问开销（热点循环里很关键）
    const masks = atlas.MASKS; // 95×32 的 alpha 蒙版
    // 查找表引用
    const lookup = atlas.LOOKUP; // 256 项亮度→字符序号
    // 墨量表引用
    const coverage = atlas.COVERAGE; // 95 项字符墨量
    // 外层循环：逐字符行
    for (let cy = 0; cy < rows; cy++) { // cy = 字符行号
        // 该行在输出位图中的起始像素行
        const baseY = cy * atlas.CELL_H; // 例如 3 行 → 24
        // 内层循环：逐字符列
        for (let cx = 0; cx < columns; cx++) { // cx = 字符列号
            // 该格子在网格缓冲中的字节下标
            const p = (cy * columns + cx) * 3; // 每格 3 字节
            // 源像素三通道
            const r = grid[p]; // 红
            // 绿
            const g = grid[p + 1]; // 绿
            // 蓝
            const b = grid[p + 2]; // 蓝
            // 浮点亮度（0~1），用于算前景/背景亮度
            const y = (r * WR + g * WG + b * WB) / 255; // Rec.709
            // 整数亮度（0~255），作为查找表下标；先加权再四舍五入再裁剪
            const y255 = Math.min(255, Math.max(0, rint(r * WR + g * WG + b * WB))); // 与 Python _luma255 一致
            // 查表得到该格子使用哪个字符
            const idx = lookup[y255]; // 0~94
            // 该字符的墨量，用于反推背景色
            const cov = coverage[idx]; // 0~1
            // 前景亮度：原版 wantFg = min(1, t + 0.26)
            const wantFg = Math.min(1, y + 0.26); // 让笔画比底色亮
            // 计算前景色（保色相缩放到 wantFg），结果写进 fg 数组
            scaleColor(r, g, b, wantFg, fg); // fg 已是 0~255 整数
            // 背景处理
            if (fillBackground) { // 勾选“背景颜色填充”
                // 由“平均亮度 = 墨量*前景亮度 + (1-墨量)*背景亮度”反解背景亮度
                let bgY = (y - cov * wantFg) / Math.max(1e-6, 1 - cov); // 分母保护
                // 裁剪到 0~1，避免负色或过曝
                bgY = Math.min(1, Math.max(0, bgY)); // clamp
                // 背景色同样保色相缩放
                scaleColor(r, g, b, bgY, bg); // bg 已是 0~255 整数
            } else { // 未勾选：纯黑底
                bg[0] = 0; // 红 0
                bg[1] = 0; // 绿 0
                bg[2] = 0; // 蓝 0
            }
            // 该字符蒙版在 MASKS 中的起始字节
            const mOff = idx * atlas.CELL_W * atlas.CELL_H; // 32 字节/字符
            // 该格子在输出位图中的起始像素列
            const baseX = cx * atlas.CELL_W; // 例如 5 列 → 20
            // 前景色与背景色的差，循环内复用，避免重复减法
            const dr = fg[0] - bg[0]; // 红差值
            // 绿差值
            const dg = fg[1] - bg[1]; // 绿差值
            // 蓝差值
            const db = fg[2] - bg[2]; // 蓝差值
            // 逐像素行（字符格内 8 行）
            for (let gy = 0; gy < atlas.CELL_H; gy++) { // gy = 格内行
                // 该像素行在输出缓冲中的起始字节下标
                let o = ((baseY + gy) * outW + baseX) * 3; // 行偏移 + 列偏移，再乘 3
                // 该像素行对应的蒙版行起始下标
                const mRow = mOff + gy * atlas.CELL_W; // 每行 4 个蒙版字节
                // 逐像素列（字符格内 4 列）
                for (let gx = 0; gx < atlas.CELL_W; gx++) { // gx = 格内列
                    // 蒙版 alpha（0~255）
                    const a = masks[mRow + gx]; // 该像素的墨量
                    // 在背景色与前景色之间线性插值：bg + (fg-bg)*alpha/255
                    out[o] = rint(bg[0] + dr * a / 255); // 红通道
                    // 绿通道
                    out[o + 1] = rint(bg[1] + dg * a / 255); // 绿
                    // 蓝通道
                    out[o + 2] = rint(bg[2] + db * a / 255); // 蓝
                    // 移动到下一个像素
                    o += 3; // 每个像素 3 字节
                }
            }
        }
    }
    // 返回完整位图
    return out; // 调用方负责写入管道或保存
}

/**
 * 把“列×行”网格转成纯文本字符画（每格一个 ASCII 字符，行尾 \n）。
 * 对应 Python 的 text_art_grid；导出 TXT 与前端预览共用同一套查表逻辑。
 */
function textGrid(grid, columns, rows) { // 纯文本渲染
    // 结果行数组，最后 join 成字符串
    const lines = []; // 每行一个字符串
    // 取出查找表与字符顺序的本地引用
    const lookup = atlas.LOOKUP; // 亮度→序号
    // 字符顺序字符串
    const order = atlas.ORDER; // 序号→字符
    // 逐行处理
    for (let y = 0; y < rows; y++) { // y = 字符行
        // 该行所有字符先放进数组，再 join（比字符串 += 更快，V8 也不会产生大量中间字符串）
        const chars = new Array(columns); // 定长数组
        // 逐列处理
        for (let x = 0; x < columns; x++) { // x = 字符列
            // 该格子在网格缓冲中的字节下标
            const p = (y * columns + x) * 3; // 每格 3 字节
            // 整数亮度并裁剪
            const y255 = Math.min(255, Math.max(0, rint(grid[p] * WR + grid[p + 1] * WG + grid[p + 2] * WB))); // 同渲染逻辑
            // 查表取字符写进数组
            chars[x] = order[lookup[y255]]; // 一个字符
        }
        // 拼成一整行
        lines.push(chars.join('')); // 例如 "  ..::--==++##"
    }
    // 每行都以 \n 结尾（包括最后一行），与 Python 版 "\n".join(...) + "\n" 完全一致
    return lines.length ? lines.join('\n') + '\n' : ''; // 空网格返回空串
}

/**
 * 把任意尺寸的 RGB 帧用双线性插值缩到“列×行”的网格。
 * 对应 Python 的 _resize_bilinear（Pillow BILINEAR），给 --selftest 的渐变图与
 * “没有 ffmpeg 时的手工渲染”用；正常播放/导出仍让 ffmpeg 做缩放（更快且带 SIMD）。
 *
 * @param {Uint8Array|Buffer} src 源帧，长度 srcW*srcH*3
 * @param {number} srcW 源宽
 * @param {number} srcH 源高
 * @param {number} dstW 目标宽（= 列数）
 * @param {number} dstH 目标高（= 行数）
 * @returns {Uint8Array} 长度 dstW*dstH*3 的网格
 */
function resizeBilinear(src, srcW, srcH, dstW, dstH) { // 纯 JS 双线性缩放
    // 输出缓冲（一格一个像素）
    const out = allocBytes(dstW * dstH * 3); // 每格 3 字节
    // 水平方向的比例：目标像素中心映射回源图坐标
    const sx = srcW / dstW; // 例如 1920/300 = 6.4
    // 垂直方向同理
    const sy = srcH / dstH; // 例如 1080/84 ≈ 12.86
    // 逐目标行
    for (let y = 0; y < dstH; y++) { // y = 目标行
        // 源图浮点行坐标（+0.5 取像素中心，与 Pillow/Qt 的采样约定一致）
        let fy = (y + 0.5) * sy - 0.5; // 可能是负数（第一行）
        // 越界钳位到 0
        if (fy < 0) fy = 0; // 上边界
        // 越界钳位到最后一行
        if (fy > srcH - 1) fy = srcH - 1; // 下边界
        // 相邻两行行号
        const y0 = Math.floor(fy); // 上边一行
        // 下一行（越界时保持最后一行，等效边缘复制）
        const y1 = Math.min(srcH - 1, y0 + 1); // 下边一行
        // 行间权重
        const wy = fy - y0; // 0~1
        // 逐目标列
        for (let x = 0; x < dstW; x++) { // x = 目标列
            // 源图浮点列坐标
            let fx = (x + 0.5) * sx - 0.5; // 同上
            // 左边界钳位
            if (fx < 0) fx = 0; // 第一列之前
            // 右边界钳位
            if (fx > srcW - 1) fx = srcW - 1; // 最后一列之后
            // 相邻两列列号
            const x0 = Math.floor(fx); // 左边一列
            // 右边一列
            const x1 = Math.min(srcW - 1, x0 + 1); // 边缘复制
            // 列间权重
            const wx = fx - x0; // 0~1
            // 四个邻接像素在源缓冲中的字节下标
            const p00 = (y0 * srcW + x0) * 3; // 左上
            // 右上
            const p10 = (y0 * srcW + x1) * 3; // 右上
            // 左下
            const p01 = (y1 * srcW + x0) * 3; // 左下
            // 右下
            const p11 = (y1 * srcW + x1) * 3; // 右下
            // 目标像素在输出缓冲中的下标
            const q = (y * dstW + x) * 3; // 每格 3 字节
            // 三个通道分别做双线性插值
            for (let c = 0; c < 3; c++) { // c = 通道（R/G/B）
                // 上边两个像素的水平插值
                const top = src[p00 + c] * (1 - wx) + src[p10 + c] * wx; // 上边
                // 下边两个像素的水平插值
                const bot = src[p01 + c] * (1 - wx) + src[p11 + c] * wx; // 下边
                // 上下之间再按 wy 插值，四舍五入成整数
                out[q + c] = rint(top * (1 - wy) + bot * wy); // 与 numpy 双线性结果一致到 ±1
            } // 通道循环结束
        } // 列循环结束
    } // 行循环结束
    // 返回网格
    return out; // 调用方交给 renderGrid
} // 函数结束

/**
 * 把任意尺寸的 RGB 帧渲染成字符画；--selftest 的渐变图、离线渲染都走这里。
 * 对应 Python 的 render()：先缩到网格，再复用 renderGrid。
 *
 * @param {Uint8Array|Buffer} frame 源帧（srcH*srcW*3）
 * @param {number} srcW 源宽
 * @param {number} srcH 源高
 * @param {number} columns 列数（自动钳到 10~800）
 * @param {boolean} fillBackground 背景填充
 * @returns {{data: Uint8Array, width: number, height: number}} 渲染结果
 */
function render(frame, srcW, srcH, columns, fillBackground) { // 任意帧渲染入口
    // 列数限制在合法范围，防止外部传 0 或超大值拖垮内存
    const cols = Math.max(MIN_COLUMNS, Math.min(MAX_COLUMNS, Math.floor(columns))); // 整数列数
    // 按源比例算行数
    const rows = rowCount(srcW, srcH, cols); // 至少 1 行
    // 参数非法时返回 0×0，调用方据此提示“无法渲染”
    if (rows <= 0 || !frame || frame.length < srcW * srcH * 3) return {data: allocBytes(0), width: 0, height: 0}; // 空结果
    // 双线性缩到网格
    const grid = resizeBilinear(frame, srcW, srcH, cols, rows); // 一格一像素
    // 网格渲染成字符画
    const data = renderGrid(grid, cols, rows, fillBackground); // 输出位图
    // 返回位图与尺寸（宽度 = 列×4，高度 = 行×8）
    return {data, width: cols * atlas.CELL_W, height: rows * atlas.CELL_H, columns: cols, rows}; // 结果对象
} // 函数结束

// 打包成导出对象：主进程与渲染进程拿到的接口完全相同
const XU_ASCII = { // 对外接口
    MIN_COLUMNS, // 10
    MAX_COLUMNS, // 800
    CELL_W: atlas.CELL_W, // 4（方便调用方不额外 require atlas）
    CELL_H: atlas.CELL_H, // 8
    rint, // 银行家舍入（单元测试用）
    rowCount, // 行数换算
    scaleColor, // 保色相缩放（单元测试用）
    renderGrid, // 网格渲染
    textGrid, // 网格→文本
    resizeBilinear, // 任意帧缩放
    render, // 任意帧渲染
}; // 对象结束

// 双环境导出：Node（主进程）走 module.exports，浏览器（渲染进程 <script>）挂到 window 上
if (typeof module === 'object' && module.exports) { // Node 环境
    module.exports = XU_ASCII; // 主进程 require('./ascii') 得到它
} else { // 浏览器环境
    window.XuAsciiEngine = XU_ASCII; // 渲染进程 app.js 从这里取用
} // 判断结束
