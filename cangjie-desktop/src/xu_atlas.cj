// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— 图集数据模块
// 文件名：xu_atlas.cj
// 作用：内嵌 shared/atlas_base64.txt 的同一份图集数据（3391 字节 blob），
//       解码成“95 个字符 × 4×8 蒙版 + 95 字符顺序 + 256 项亮度查找表”，
//       供 xu_ascii.cj 的渲染引擎逐像素使用，保证与其它语言版本完全一致。
// 知识点：base64 解码、位图蒙版、查表法（LUT）加速。
// 难度：中等 —— 全是整数位运算，没有浮点误差，跨平台结果稳定。
// ==========================================================================

// 引入核心包（其实 core 是默认导入，这里显式写出便于阅读）。
import std.core.*

// 字符格宽度：4 像素。与原版 task6_3 的固定尺寸一致，改动会破坏跨版本一致性。
const XU_CELL_W: Int64 = 4

// 字符格高度：8 像素。总输出高度 = 行数 × 8。
const XU_CELL_H: Int64 = 8

// 字符总数：可打印 ASCII 32..126 共 95 个（空格也算一个字符）。
const XU_GLYPH_COUNT: Int64 = 95

// 图集 blob 的 base64 文本：与 shared/atlas_base64.txt 逐字节相同（构建时注入）。
// 为什么内嵌而不是读文件：单文件 exe 不能依赖外部资源，内嵌最稳妥。
let XU_ATLAS_B64: String = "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"

// 把 6 位 base64 值还原成字符：A-Z/a-z/0-9/+//，非法字符返回 -1。
func xuB64Value(c: UInt8): Int64 {
    // 'A'..'Z' 映射到 0..25。
    if (c >= 65u8 && c <= 90u8) {
        return Int64(c - 65u8)
    }
    // 'a'..'z' 映射到 26..51。
    if (c >= 97u8 && c <= 122u8) {
        return Int64(c - 97u8) + 26
    }
    // '0'..'9' 映射到 52..61。
    if (c >= 48u8 && c <= 57u8) {
        return Int64(c - 48u8) + 52
    }
    // '+' 是 62，'/' 是 63。
    if (c == 43u8) {
        return 62
    }
    if (c == 47u8) {
        return 63
    }
    // '=' 是补位符，其它字符视为非法。
    return -1
}

// 解码 base64 文本为字节数组；遇到 '=' 或非法字符立即结束。
// 为什么自己写：标准库没有 base64（strconv 风格的工具包不在 std 内），
// 自己实现只有二十行，还能避免引入额外依赖。
func xuB64Decode(text: String): Array<UInt8> {
    // 把字符串转成 UTF-8 字节，便于按字节判断。
    let src = text.toArray()
    // 结果最多 3/4 长度，先按上限分配，最后再裁剪。
    var out = Array<UInt8>(src.size, repeat: 0u8)
    // 输出下标。
    var o: Int64 = 0
    // 每 4 个有效字符合成 3 个字节，acc 累积 24 位。
    var acc: Int64 = 0
    // 已经累积了多少个 6 位块。
    var bits: Int64 = 0
    // 遍历所有输入字节。
    for (i in 0..src.size) {
        // 取一个 base64 值。
        let v = xuB64Value(src[i])
        // 非法或补位符：直接结束（图集文本末尾就是 '='）。
        if (v < 0) {
            break
        }
        // 左移 6 位后并入当前 6 位值。
        acc = (acc << 6) | v
        // 累积位数加 6。
        bits = bits + 6
        // 凑满 24 位（4 个字符）就输出 3 字节。
        if (bits == 24) {
            out[o] = UInt8((acc >> 16) & 0xFF)
            out[o + 1] = UInt8((acc >> 8) & 0xFF)
            out[o + 2] = UInt8(acc & 0xFF)
            o = o + 3
            acc = 0
            bits = 0
        }
    }
    // 剩余 18 位（3 个字符，末尾补一个 '='）：输出 2 字节。
    if (bits == 18) {
        out[o] = UInt8((acc >> 10) & 0xFF)
        out[o + 1] = UInt8((acc >> 2) & 0xFF)
        o = o + 2
    } else if (bits == 12) {
        // 剩余 12 位（2 个字符，末尾补两个 '='）：只输出 1 字节。
        out[o] = UInt8((acc >> 4) & 0xFF)
        o = o + 1
    }
    // 按实际长度切片返回，避免尾部多余 0 干扰后续解析。
    return out[0..o]
}

// 图集对象：把所有解析结果集中在一起，模块加载时构造一次。
class XuAtlas {
    // 原始 blob（3391 字节）。
    var blob: Array<UInt8>
    // 蒙版区：95 × 32 字节，每个字符 8 行 × 4 列。
    var masks: Array<UInt8>
    // 字符顺序：95 个字符，按墨量从淡到浓排列。
    var order: String
    // 亮度查找表：下标 0..255，值 0..94（字符序号）。
    var lookup: Array<UInt8>
    // 每个字符的墨量（0~1），用于反解背景色。
    var coverage: Array<Float64>

    // 构造函数：解码 + 切分三块数据。
    init() {
        // 先做 base64 解码。
        blob = xuB64Decode(XU_ATLAS_B64)
        // 蒙版字节数 = 95 × 4 × 8。
        let maskBytes = XU_GLYPH_COUNT * XU_CELL_W * XU_CELL_H
        // 切出蒙版区（拷贝，避免切片与 blob 共享视图带来的生命周期问题）。
        masks = blob[0..maskBytes]
        // 切出字符顺序区：紧跟在蒙版后面的 95 字节。
        let orderBytes = blob[maskBytes..maskBytes + XU_GLYPH_COUNT]
        // 用 UTF-8 还原成字符串，索引 i 就是字符序号。
        order = String.fromUtf8(orderBytes)
        // 切出查找表：最后 256 字节。
        lookup = blob[maskBytes + XU_GLYPH_COUNT..blob.size]
        // 预计算每个字符的平均蒙版值（墨量），供背景色反解使用。
        coverage = Array<Float64>(XU_GLYPH_COUNT, repeat: 0.0)
        // 逐个字符累加。
        for (g in 0..XU_GLYPH_COUNT) {
            // 该字符的 32 个蒙版字节之和。
            var sum: Int64 = 0
            for (k in 0..32) {
                sum = sum + Int64(masks[g * 32 + k])
            }
            // 平均值除以 255 归一化到 0~1。
            coverage[g] = Float64(sum) / 32.0 / 255.0
        }
    }

    // 取第 g 个字符、(y,x) 位置的蒙版值（0~255），越界返回 0。
    func maskAt(g: Int64, y: Int64, x: Int64): UInt8 {
        // 简单边界保护，防止越界崩溃（正常情况下不会触发）。
        if (g < 0 || g >= XU_GLYPH_COUNT || y < 0 || y >= XU_CELL_H || x < 0 || x >= XU_CELL_W) {
            return 0u8
        }
        // 蒙版排列顺序：字符 → 行 → 列，所以下标是 g*32 + y*4 + x。
        return masks[g * 32 + y * XU_CELL_W + x]
    }
}

// 全局唯一的图集实例：模块初始化时构造，所有渲染函数共用，避免每帧重复解码。
let xuAtlas: XuAtlas = XuAtlas()
