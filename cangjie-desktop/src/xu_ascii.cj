// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— 渲染引擎
// 文件名：xu_ascii.cj
// 作用：把“列×行”的颜色网格渲染成 (行*8) × (列*4) 的彩色字符画位图，
//       以及把网格导出成纯文本字符画。算法逐字对齐原版 Xyx（见 SPEC.md §2）。
// 知识点：Rec.709 亮度、字符墨量(coverage)反解背景色、查表(LUT)、逐格蒙版插值。
// 难度：算法不难但细节多，任何一个系数的偏差都会让不同语言版本画面不一致。
// ==========================================================================

// 列数下限：与原版滑块一致，小于 10 列基本看不出字符。
const XU_MIN_COLUMNS: Int64 = 10

// 列数上限：与原版滑块一致，800 列已经超过 4K 屏幕的字符密度。
const XU_MAX_COLUMNS: Int64 = 800

// 把浮点数裁剪到 [lo, hi] 区间的小工具，渲染里到处要用。
func xuClampF(v: Float64, lo: Float64, hi: Float64): Float64 {
    // 先判下界，再判上界，返回中间的合法值。
    if (v < lo) {
        return lo
    }
    if (v > hi) {
        return hi
    }
    return v
}

// 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
// 公式：rows = round(columns * srcH * cellW / (srcW * cellH))，最少 1 行。
// 说明：仓颉不支持“位置参数默认值”，所以这里拆成两个函数：
//       xuRowCount 用标准 4×8 格，xuRowCountCell 允许命令行自定义格子尺寸。
func xuRowCount(srcW: Int64, srcH: Int64, columns: Int64): Int64 {
    // 直接复用通用版本，写死 4×8，保持与图集一致。
    xuRowCountCell(srcW, srcH, columns, XU_CELL_W, XU_CELL_H)
}

// 通用版本：允许自定义格宽/格高（命令行 --render 的第 4、5 个参数会用到）。
func xuRowCountCell(srcW: Int64, srcH: Int64, columns: Int64, cellW: Int64, cellH: Int64): Int64 {
    // 参数非法（宽高或列数为 0）时返回 0，调用方据此显示“无图像”。
    if (srcW <= 0 || srcH <= 0 || columns <= 0) {
        return 0
    }
    // 格子尺寸至少 1 像素，防止外部传入 0 造成除零。
    let cw = if (cellW < 1) { 1 } else { cellW }
    // 同上，保护格高。
    let ch = if (cellH < 1) { 1 } else { cellH }
    // 浮点乘除后四舍五入（+0.5 再取整），与原版 round 一致。
    let rows = Int64(Float64(columns) * Float64(srcH) * Float64(cw) / (Float64(srcW) * Float64(ch)) + 0.5)
    // 至少 1 行，避免极扁的图片算出 0 行。
    return if (rows < 1) { 1 } else { rows }
}

// Rec.709 亮度：0.2126R + 0.7152G + 0.0722B，输入 0..255，输出 0..1。
func xuLuma(r: Int64, g: Int64, b: Int64): Float64 {
    // 三个系数与原版 QColor::luminance 完全一致，保证跨语言逐像素相同。
    (0.2126 * Float64(r) + 0.7152 * Float64(g) + 0.0722 * Float64(b)) / 255.0
}

// 把一行 RGB 缩放到指定亮度、同时保持色相；峰值超过 255 时等比压回。
// 返回 3 个 0..255 的浮点分量（用数组返回，避免定义额外的结构体）。
// 对应原版 Xyx::scaledColor。
func xuScaleColor(r: Int64, g: Int64, b: Int64, targetY: Float64): Array<Float64> {
    // 先求当前亮度。
    let y = xuLuma(r, g, b)
    // 原色接近全黑：无论目标亮度多少都只能是黑（否则会放大噪声）。
    if (y < 0.000001) {
        return [0.0, 0.0, 0.0]
    }
    // 三通道同乘一个系数 → 色相不变、亮度变成 targetY。
    let k = targetY / y
    var fr = Float64(r) * k
    var fg = Float64(g) * k
    var fb = Float64(b) * k
    // 找出最大通道，若超过 255 就整体等比压回，避免某个通道先溢出导致偏色。
    let peak = if (fr > fg) { if (fr > fb) { fr } else { fb } } else { if (fg > fb) { fg } else { fb } }
    if (peak > 255.0) {
        // 255/peak 小于 1，整体缩小。
        let s = 255.0 / peak
        fr = fr * s
        fg = fg * s
        fb = fb * s
    }
    // 返回浮点分量，由调用方统一做最后的取整/裁剪。
    [fr, fg, fb]
}

// 核心渲染：把 rows×cols 的 RGB 网格渲染成 (rows*8)×(cols*4) 的彩色字符画。
// grid 布局：逐行逐列逐通道，长度必须是 rows*cols*3。
// fillBackground=true 时每个字符格用同色暗光补齐底色，否则纯黑底只显示笔画。
func xuRenderGrid(grid: Array<UInt8>, cols: Int64, rows: Int64, fillBackground: Bool): Array<UInt8> {
    // 输出宽高：列×4、行×8，与图集字符格尺寸绑定。
    let outW = cols * XU_CELL_W
    // 输出高度。
    let outH = rows * XU_CELL_H
    // 参数非法或数据长度不匹配：返回空数组，上层会提示失败而不是崩溃。
    if (cols <= 0 || rows <= 0 || grid.size != cols * rows * 3) {
        return Array<UInt8>(0, repeat: 0u8)
    }
    // 一次性分配输出缓冲（RGB24），避免逐格扩容。
    let out = Array<UInt8>(outW * outH * 3, repeat: 0u8)
    // 遍历每一行字符。
    for (cy in 0..rows) {
        // 遍历每一列字符。
        for (cx in 0..cols) {
            // 源像素在 grid 中的起始下标。
            let si = (cy * cols + cx) * 3
            // 取 R/G/B（转成 Int64 便于整数运算）。
            let r = Int64(grid[si])
            let g = Int64(grid[si + 1])
            let b = Int64(grid[si + 2])
            // 该格的亮度（0..1）。
            let luma = xuLuma(r, g, b)
            // 整数亮度作为查找表下标：四舍五入后裁剪到 0..255。
            var li = Int64(luma * 255.0 + 0.5)
            if (li < 0) {
                li = 0
            }
            if (li > 255) {
                li = 255
            }
            // 查表得到字符序号（0..94）。
            let gi = Int64(xuAtlas.lookup[li])
            // 前景亮度：比原色亮 0.26，让笔画更清楚（原版 wantFg = min(1, t+0.26)）。
            let wantFg = xuClampF(luma + 0.26, 0.0, 1.0)
            // 前景色：保持色相缩放到 wantFg。
            let fg = xuScaleColor(r, g, b, wantFg)
            // 背景色默认为黑。
            var bgR = 0.0
            var bgG = 0.0
            var bgB = 0.0
            // 勾选“背景填充”时，用墨量反解背景亮度：
            // 平均亮度 = 墨量*前景亮度 + (1-墨量)*背景亮度 → 反解背景亮度。
            if (fillBackground) {
                // 当前字符的墨量（0..1）。
                let cov = xuAtlas.coverage[gi]
                // 反解公式，分母加 1e-6 防止 100% 墨量字符除零。
                let bgY = xuClampF((luma - cov * wantFg) / (1.0 - cov + 0.000001), 0.0, 1.0)
                // 背景也保持色相。
                let bg = xuScaleColor(r, g, b, bgY)
                // 拆出三个分量。
                bgR = bg[0]
                bgG = bg[1]
                bgB = bg[2]
            }
            // 前景减背景的差值，逐像素插值时复用。
            let dR = fg[0] - bgR
            let dG = fg[1] - bgG
            let dB = fg[2] - bgB
            // 该字符在蒙版区里的起始下标（32 字节一个字符）。
            let mbase = gi * 32
            // 逐像素绘制字符格的 8 行。
            for (py in 0..XU_CELL_H) {
                // 输出图像中的行号：字符行 × 8 + 格内行。
                let oy = cy * XU_CELL_H + py
                // 逐像素绘制字符格的 4 列。
                for (px in 0..XU_CELL_W) {
                    // 蒙版值 0..255 → 0..1 的插值系数。
                    let a = Float64(xuAtlas.masks[mbase + py * XU_CELL_W + px]) / 255.0
                    // 输出图像中的列号。
                    let ox = cx * XU_CELL_W + px
                    // 输出像素起始下标（RGB24）。
                    let oi = (oy * outW + ox) * 3
                    // 背景→前景线性插值：平均亮度正确，视觉上就是“彩色字符”。
                    out[oi] = UInt8(xuClampF(bgR + dR * a, 0.0, 255.0) + 0.5)
                    out[oi + 1] = UInt8(xuClampF(bgG + dG * a, 0.0, 255.0) + 0.5)
                    out[oi + 2] = UInt8(xuClampF(bgB + dB * a, 0.0, 255.0) + 0.5)
                }
            }
        }
    }
    // 返回 RGB24 位图。
    out
}

// 把 rows×cols 网格转成纯文本字符画（每格一个 ASCII 字符，行尾换行）。
func xuTextArtGrid(grid: Array<UInt8>, cols: Int64, rows: Int64): String {
    // 参数校验：长度不匹配直接返回空串。
    if (cols <= 0 || rows <= 0 || grid.size != cols * rows * 3) {
        return ""
    }
    // 输出按字节拼：每行 cols 个字符 + 1 个换行。
    let out = Array<UInt8>((cols + 1) * rows, repeat: 10u8)
    // 字符顺序预先取字节数组，避免在双层循环里反复分配。
    let orderBytes = xuAtlas.order.toArray()
    // 遍历每一行。
    for (cy in 0..rows) {
        // 行首在输出中的下标。
        let lineStart = cy * (cols + 1)
        // 遍历每一列。
        for (cx in 0..cols) {
            // 源像素起始下标。
            let si = (cy * cols + cx) * 3
            // 计算 0..255 的整数亮度（查表下标）。
            var li = Int64(xuLuma(Int64(grid[si]), Int64(grid[si + 1]), Int64(grid[si + 2])) * 255.0 + 0.5)
            // 下界裁剪。
            if (li < 0) {
                li = 0
            }
            // 上界裁剪。
            if (li > 255) {
                li = 255
            }
            // 查表得到字符序号，再取字符字节写入（order 本身就是 ASCII 字节串）。
            out[lineStart + cx] = orderBytes[Int64(xuAtlas.lookup[li])]
        }
        // 行尾换行（数组初值就是 10，这里显式再写一次便于阅读）。
        out[lineStart + cols] = 10u8
    }
    // 字节数组转 UTF-8 字符串（内容全是 ASCII，等价于原文）。
    String.fromUtf8(out)
}

// 版本名：标题栏和“关于”对话框共用，改一处全局生效。
func xuStyleName(): String {
    "徐某 ASCII 视频渲染器 · 仓颉版"
}

// 版本说明文字：与其它语言版本保持同一套功能描述。
func xuStyleDetail(): String {
    "播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，原视频声音同步输出。\n" +
    "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n" +
    "显示：字符图像按原比例最大程度填满窗口；列数可调（10~800），字符格固定 4×8 像素。\n" +
    "导出视频：自动尝试 NVENC / QSV / AMF 显卡加速，不可用时回退 libx264 / libx265。\n" +
    "长视频修复：音频 apad 补静音后再 -shortest，按视频帧数收尾；帧数与时长双重校验，" +
    "残缺文件绝不会报告“已完成”，同名导出自动追加 _1 而不是覆盖。"
}
