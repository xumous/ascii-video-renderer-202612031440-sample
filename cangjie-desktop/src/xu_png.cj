// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— PNG 编码模块
// 文件名：xu_png.cj
// 作用：把 RGB24 位图写成标准 PNG 文件，完全不依赖第三方库或 ffmpeg。
// 知识点：PNG 容器（IHDR/IDAT/IEND）、CRC32、zlib 的“存储块(stored)”压缩方式。
// 难度：中等 —— 关键是把 zlib 流的格式写对；不做压缩，所以文件比常规 PNG 大，
//       但胜在零依赖、结果稳定，任何看图软件都能打开。
// ==========================================================================

// 动态数组（ArrayList）用于逐块拼接输出。
import std.collection.*

// 文件写入用 std.fs 的 File。
import std.fs.*

// 预计算 CRC32 表（PNG 每个块都要用），模块加载时算一次。
let xuCrcTable: Array<UInt32> = xuBuildCrcTable()

// 生成 CRC32 查找表：多项式 0xEDB88320。
func xuBuildCrcTable(): Array<UInt32> {
    // 256 项的表。
    let t = Array<UInt32>(256, repeat: 0u32)
    // 逐项计算。
    for (i in 0..256) {
        // 初始值就是下标本身。
        var c = UInt32(i)
        // 每个字节做 8 轮移位异或。
        for (_ in 0..8) {
            // 最低位为 1 时异或多项式，否则只右移。
            if ((c & 1u32) == 1u32) {
                c = 0xEDB88320u32 ^ (c >> 1)
            } else {
                c = c >> 1
            }
        }
        // 存表。
        t[i] = c
    }
    // 返回整张表。
    t
}

// 计算 data[start..end) 的 CRC32（PNG 块校验用）。
func xuCrc32(data: Array<UInt8>, start: Int64, end: Int64): UInt32 {
    // CRC 初值取全 1。
    var c: UInt32 = 0xFFFFFFFFu32
    // 逐字节处理。
    for (i in start..end) {
        // 取表下标 = (当前 CRC 低 8 位) 异或 当前字节。
        let idx = Int64((c ^ UInt32(data[i])) & 0xFFu32)
        // 右移 8 位再查表异或。
        c = xuCrcTable[idx] ^ (c >> 8)
    }
    // 结果取反。
    c ^ 0xFFFFFFFFu32
}

// 计算 adler32 校验（zlib 流尾部必需）。
func xuAdler32(data: Array<UInt8>): UInt32 {
    // 两个 16 位累加器，初始 1 和 0。
    var a: UInt32 = 1u32
    var b: UInt32 = 0u32
    // 逐字节累加，按 5552 分块防止溢出（经典 zlib 做法）。
    var i: Int64 = 0
    while (i < data.size) {
        // 本块处理的字节数。
        let n = if (data.size - i > 5552) { 5552 } else { data.size - i }
        // 块内累加。
        for (k in 0..n) {
            a = a + UInt32(data[i + k])
            b = b + a
        }
        // 取模回到 16 位范围。
        a = a % 65521u32
        b = b % 65521u32
        i = i + n
    }
    // adler32 = b<<16 | a。
    (b << 16) | a
}

// 把 32 位整数按大端写入缓冲区。
func xuPutBE32(out: Array<UInt8>, pos: Int64, v: UInt32): Unit {
    // 逐字节从高到低写。
    out[pos] = UInt8((v >> 24) & 0xFFu32)
    out[pos + 1] = UInt8((v >> 16) & 0xFFu32)
    out[pos + 2] = UInt8((v >> 8) & 0xFFu32)
    out[pos + 3] = UInt8(v & 0xFFu32)
}

// 追加一个 PNG 块（长度 + 类型 + 数据 + CRC）到动态字节数组。
func xuPngChunk(dst: ArrayList<UInt8>, typ: String, data: Array<UInt8>): Unit {
    // 块长度：4 字节大端。
    let lenBuf = Array<UInt8>(4, repeat: 0u8)
    xuPutBE32(lenBuf, 0, UInt32(data.size))
    for (i in 0..4) {
        dst.add(lenBuf[i])
    }
    // 类型 4 个 ASCII 字符。
    let t = typ.toArray()
    for (i in 0..4) {
        dst.add(t[i])
    }
    // 数据本体。
    for (i in 0..data.size) {
        dst.add(data[i])
    }
    // CRC 覆盖“类型 + 数据”，所以要拼一段连续缓冲再算。
    let crcBuf = Array<UInt8>(4 + data.size, repeat: 0u8)
    for (i in 0..4) {
        crcBuf[i] = t[i]
    }
    for (i in 0..data.size) {
        crcBuf[4 + i] = data[i]
    }
    // 写 CRC（大端）。
    let crcBuf2 = Array<UInt8>(4, repeat: 0u8)
    xuPutBE32(crcBuf2, 0, xuCrc32(crcBuf, 0, crcBuf.size))
    for (i in 0..4) {
        dst.add(crcBuf2[i])
    }
}

// 把原始数据包装成 zlib 流：只用“存储块”，兼容性最好。
func xuZlibStore(raw: Array<UInt8>): Array<UInt8> {
    // 每个存储块最多 65535 字节。
    let blockMax: Int64 = 65535
    // 计算块数（至少 1 块，即使数据为空也要写结束块）。
    var blocks = (raw.size + blockMax - 1) / blockMax
    if (blocks < 1) {
        blocks = 1
    }
    // 输出长度 = 2(zlib头) + 每块 5 字节头 + 原始数据 + 4(adler32)。
    let out = Array<UInt8>(2 + blocks * 5 + raw.size + 4, repeat: 0u8)
    // zlib 头：CMF=0x78（deflate, 32K 窗口），FLG=0x01（无字典，校验位合法）。
    out[0] = 0x78u8
    out[1] = 0x01u8
    // 写指针。
    var o: Int64 = 2
    // 已处理字节数。
    var pos: Int64 = 0
    // 逐块写。
    for (bi in 0..blocks) {
        // 本块长度。
        var n = raw.size - pos
        if (n > blockMax) {
            n = blockMax
        }
        // 最后一块的 BFINAL 置 1，其余置 0。
        out[o] = if (bi == blocks - 1) { 0x01u8 } else { 0x00u8 }
        // LEN 小端。
        out[o + 1] = UInt8(n & 0xFF)
        out[o + 2] = UInt8((n >> 8) & 0xFF)
        // NLEN 是 LEN 的按位取反（小端）。
        let nlen = UInt32(n) ^ 0xFFFFu32
        out[o + 3] = UInt8(nlen & 0xFFu32)
        out[o + 4] = UInt8((nlen >> 8) & 0xFFu32)
        // 移动写指针。
        o = o + 5
        // 拷贝本块数据。
        for (k in 0..n) {
            out[o + k] = raw[pos + k]
        }
        // 更新指针。
        o = o + n
        pos = pos + n
    }
    // 尾部写 adler32（大端）。
    xuPutBE32(out, o, xuAdler32(raw))
    // 返回完整 zlib 流。
    out
}

// 编码 PNG：w×h 的 RGB24 位图 → PNG 文件字节。
func xuPngEncode(w: Int64, h: Int64, rgb: Array<UInt8>): Array<UInt8> {
    // 参数校验：尺寸必须为正且数据长度匹配。
    if (w <= 0 || h <= 0 || rgb.size != w * h * 3) {
        return Array<UInt8>(0, repeat: 0u8)
    }
    // 动态字节数组收集所有块。
    let dst = ArrayList<UInt8>()
    // 8 字节 PNG 签名。
    let sig: Array<UInt8> = [137u8, 80u8, 78u8, 71u8, 13u8, 10u8, 26u8, 10u8]
    for (i in 0..8) {
        dst.add(sig[i])
    }
    // IHDR：宽、高、位深 8、颜色类型 2(RGB)、压缩 0、滤波 0、隔行 0。
    let ihdr = Array<UInt8>(13, repeat: 0u8)
    xuPutBE32(ihdr, 0, UInt32(w))
    xuPutBE32(ihdr, 4, UInt32(h))
    ihdr[8] = 8u8
    ihdr[9] = 2u8
    ihdr[10] = 0u8
    ihdr[11] = 0u8
    ihdr[12] = 0u8
    xuPngChunk(dst, "IHDR", ihdr)
    // 准备原始扫描线数据：每行前面加一个 0（无滤波）字节。
    let raw = Array<UInt8>((w * 3 + 1) * h, repeat: 0u8)
    // 逐行填充。
    for (y in 0..h) {
        // 行首滤波字节。
        let rowStart = y * (w * 3 + 1)
        raw[rowStart] = 0u8
        // 拷贝这一行的像素。
        for (k in 0..(w * 3)) {
            raw[rowStart + 1 + k] = rgb[y * w * 3 + k]
        }
    }
    // 压缩成 zlib 存储流。
    let z = xuZlibStore(raw)
    // 写 IDAT。
    xuPngChunk(dst, "IDAT", z)
    // 写 IEND（空数据）。
    xuPngChunk(dst, "IEND", Array<UInt8>(0, repeat: 0u8))
    // 转成普通数组返回。
    dst.toArray()
}

// 保存 PNG 到文件；返回 true 表示成功。
func xuSavePng(path: String, w: Int64, h: Int64, rgb: Array<UInt8>): Bool {
    // 先编码。
    let bytes = xuPngEncode(w, h, rgb)
    // 编码失败（尺寸/长度不合法）直接返回 false。
    if (bytes.size == 0) {
        return false
    }
    // 写文件，任何 IO 异常都转成 false，由界面提示。
    try {
        File.writeTo(path, bytes)
        return true
    } catch (e: Exception) {
        return false
    }
}
