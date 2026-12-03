//! 手写 PNG 编码器（无第三方 crate，纯 std 实现）。
//!
//! 为什么自己写：本版本坚持零依赖，而 PNG 的“存储模式 Deflate”实现只要几十行：
//!   * 文件 = 8 字节签名 + IHDR + IDAT + IEND；
//!   * IDAT 里的 Deflate 压缩允许用“非压缩块”（BTYPE=00），
//!     每块最大 65535 字节，只要写对 LEN/NLEN 就是合法数据，任何解码器都能读；
//!   * zlib 头 0x78 0x01 + 尾部 adler32 校验；
//!   * 每个 chunk 带 CRC32（多项式 0xEDB88320）。
//! 代价是文件比压缩后略大（约等于像素数据），换来的是完全确定、零依赖的输出，
//! 对“字符画截图”这种用途完全够用。

/// 生成 CRC32 查表（多项式 0xEDB88320，PNG 规范指定）。
fn crc_table() -> [u32; 256] {
    // 256 项静态表，构建一次后每个字节只需一次查表异或。
    let mut table = [0u32; 256];
    for i in 0..256u32 {
        let mut c = i;
        for _ in 0..8 {
            // 最低位为 1 时右移后异或多项式。
            c = if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
        }
        table[i as usize] = c;
    }
    table
}

/// 计算一段字节的 CRC32。
fn crc32(data: &[u8]) -> u32 {
    // 局部建表：调用次数不多（每张图 4 个 chunk），开销可忽略。
    let table = crc_table();
    let mut c: u32 = 0xFFFF_FFFF;
    for &b in data {
        // 标准做法：低 8 位与字节异或后查表。
        c = table[((c ^ b as u32) & 0xFF) as usize] ^ (c >> 8);
    }
    // 结果取反。
    c ^ 0xFFFF_FFFF
}

/// 计算 adler32（zlib 数据流尾部校验）。
fn adler32(data: &[u8]) -> u32 {
    let (mut a, mut b) = (1u32, 0u32);
    for &byte in data {
        // a 累加字节，b 累加 a；都按 65521 取模（zlib 规定）。
        a = (a + byte as u32) % 65521;
        b = (b + a) % 65521;
    }
    // 高 16 位是 b，低 16 位是 a。
    (b << 16) | a
}

/// 往输出里追加一个大端 u32。
fn push_u32_be(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_be_bytes());
}

/// 追加一个完整 PNG chunk：长度 + 类型 + 数据 + CRC。
fn push_chunk(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) {
    // 长度只算数据部分。
    push_u32_be(out, data.len() as u32);
    // 记录 chunk 起点，CRC 要覆盖“类型+数据”。
    let start = out.len();
    // 类型（4 字节 ASCII）。
    out.extend_from_slice(kind);
    // 数据。
    out.extend_from_slice(data);
    // CRC 覆盖 start..当前结尾。
    let crc = crc32(&out[start..]);
    push_u32_be(out, crc);
}

/// 用“存储模式 Deflate”压缩数据（不压缩，但格式合法）。
fn deflate_stored(raw: &[u8]) -> Vec<u8> {
    // 输出 = zlib 头 + 若干存储块 + adler32 尾部。
    let mut out = Vec::with_capacity(raw.len() + raw.len() / 65535 * 5 + 16);
    // zlib 头：CMF=0x78（deflate, 32K 窗口），FLG=0x01（无字典、校验位合法）。
    out.push(0x78);
    out.push(0x01);
    // 逐块写；每块最多 65535 字节。
    let mut pos = 0usize;
    if raw.is_empty() {
        // 空数据也要写一个“最终空块”，否则解压器读不到结束标记。
        out.extend_from_slice(&[0x01, 0x00, 0x00, 0xFF, 0xFF]);
    }
    while pos < raw.len() {
        // 本块长度。
        let n = (raw.len() - pos).min(65535);
        // 是否最后一块（BFINAL 位）。
        let last = pos + n >= raw.len();
        out.push(if last { 0x01 } else { 0x00 });
        // LEN 小端。
        out.push((n & 0xFF) as u8);
        out.push((n >> 8) as u8);
        // NLEN = LEN 的反码（小端）。
        let nlen = !(n as u16);
        out.push((nlen & 0xFF) as u8);
        out.push((nlen >> 8) as u8);
        // 原始字节。
        out.extend_from_slice(&raw[pos..pos + n]);
        pos += n;
    }
    // adler32 大端结尾。
    push_u32_be(&mut out, adler32(raw));
    out
}

/// 把 RGB24 像素编码成 PNG 字节流。
pub fn encode_png(rgb: &[u8], w: u32, h: u32) -> Vec<u8> {
    // 尺寸为 0 或缓冲不匹配时返回空，调用方按失败处理。
    if w == 0 || h == 0 || rgb.len() < (w as usize) * (h as usize) * 3 {
        return Vec::new();
    }
    // PNG 签名（8 个固定字节，用于识别格式）。
    let mut out: Vec<u8> = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
    // IHDR：宽、高、位深 8、颜色类型 2(RGB)、压缩 0、滤波 0、隔行 0。
    let mut ihdr = Vec::with_capacity(13);
    push_u32_be(&mut ihdr, w);
    push_u32_be(&mut ihdr, h);
    ihdr.push(8); // bit depth
    ihdr.push(2); // color type: truecolor
    ihdr.push(0); // compression: deflate
    ihdr.push(0); // filter: adaptive
    ihdr.push(0); // interlace: none
    push_chunk(&mut out, b"IHDR", &ihdr);
    // 原始扫描线：每行前面加 1 字节滤波类型 0（None）。
    let row_bytes = (w as usize) * 3;
    let mut raw = Vec::with_capacity((row_bytes + 1) * h as usize);
    for y in 0..h as usize {
        raw.push(0); // filter type = 0
        raw.extend_from_slice(&rgb[y * row_bytes..(y + 1) * row_bytes]);
    }
    // IDAT：存储模式 deflate 后的数据。
    let idat = deflate_stored(&raw);
    push_chunk(&mut out, b"IDAT", &idat);
    // IEND：空数据块，结束标记。
    push_chunk(&mut out, b"IEND", &[]);
    out
}

/// 保存 PNG 到文件；成功返回 true。
pub fn save_png(path: &str, rgb: &[u8], w: u32, h: u32) -> bool {
    // 编码失败直接返回。
    let data = encode_png(rgb, w, h);
    if data.is_empty() {
        return false;
    }
    // std::fs 写文件：磁盘满/无权限会返回 Err，这里统一转成 false。
    std::fs::write(path, &data).is_ok()
}
