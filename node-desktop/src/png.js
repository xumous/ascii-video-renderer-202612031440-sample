'use strict'; // 严格模式：二进制格式处理最怕变量拼错，严格模式能让这类错误立刻暴露

/**
 * 徐某 PNG 编码模块（零第三方依赖，只用 Node 内置 zlib）
 *
 * 为什么自己写 PNG 编码：
 *   1. Electron 主进程没有 canvas 之类的绘图库，装第三方包会破坏“随包零依赖”的目标；
 *   2. 字符画是“纯 RGB、无 alpha、尺寸可预测”的位图，PNG 结构非常简单，
 *      只要 IHDR + IDAT(zlib) + IEND 三个块即可，60 行代码就能覆盖；
 *   3. 保存 PNG 是热路径（点一次就要立刻出图），写内存比再启动一次 ffmpeg 进程快得多。
 *
 * PNG 结构知识（RFC 2083）：
 *   文件头 8 字节魔数 89 50 4E 47 0D 0A 1A 0A → 若干数据块 → 结束块。
 *   每个数据块 = 长度(4,大端) + 类型(4 个 ASCII 字母) + 数据 + CRC32(4，覆盖类型+数据)。
 */

// zlib 内置模块：deflateSync 提供 PNG 需要的 zlib 流（带 2 字节头 + adler32 校验）
const zlib = require('zlib'); // 不引 pngjs 之类的包
// 文件系统模块：把最终字节写进磁盘
const fs = require('fs'); // 同步写足够，文件通常几十 KB 到几 MB

// CRC32 查表：PNG 每个块都要算 CRC，预先算好 256 项表，之后查表比逐位快一个数量级
const CRC_TABLE = (function buildTable() { // 立即执行函数，模块加载时算一次
    // 定长 256 项无符号数组
    const table = new Uint32Array(256); // 每项 32 位
    // 逐字节值 0~255 生成对应 CRC
    for (let n = 0; n < 256; n++) { // n = 当前字节
        // 初始值就是字节本身
        let c = n; // 参与 8 轮移位
        // CRC32 多项式是反射后的 0xEDB88320，循环 8 次处理 8 个比特
        for (let k = 0; k < 8; k++) { // 8 位
            // 最低位为 1 时右移后异或多项式，否则只右移
            c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1); // 标准算法
        } // 8 轮结束
        // 写入表
        table[n] = c >>> 0; // 转成无符号
    } // 256 项结束
    // 返回表
    return table; // 供 crc32 使用
})(); // 建表结束

/**
 * 计算一段字节的 CRC32（PNG 规范要求的校验值）。
 * @param {Buffer} buf 待校验数据
 * @returns {number} 32 位无符号 CRC
 */
function crc32(buf) { // 查表法实现
    // 初始值全 1（标准做法）
    let crc = 0xFFFFFFFF; // 32 位
    // 逐字节滚动
    for (let i = 0; i < buf.length; i++) { // 遍历每个字节
        // 当前 CRC 低 8 位与字节异或后查表，再与右移 8 位的 CRC 异或
        crc = CRC_TABLE[(crc ^ buf[i]) & 0xFF] ^ (crc >>> 8); // 标准滚动公式
    } // 遍历结束
    // 取反并转无符号，得到最终校验值
    return (crc ^ 0xFFFFFFFF) >>> 0; // 例如 0xC0FFEE12
} // 函数结束

/**
 * 组装一个 PNG 数据块。
 * @param {string} type 4 个 ASCII 字母的块类型，如 'IHDR'
 * @param {Buffer} data 块内容（可为空）
 * @returns {Buffer} 完整的块字节
 */
function makeChunk(type, data) { // 长度+类型+数据+CRC
    // 块内容长度
    const len = data ? data.length : 0; // 空块为 0
    // 先分配总长：4 长度 + 4 类型 + 数据 + 4 CRC
    const out = Buffer.alloc(12 + len); // 12 = 4+4+4 固定开销
    // 写长度（大端 32 位）
    out.writeUInt32BE(len, 0); // 偏移 0
    // 写类型（ASCII）
    out.write(type, 4, 4, 'ascii'); // 偏移 4
    // 写数据（如果有）
    if (len > 0) data.copy(out, 8); // 偏移 8
    // CRC 覆盖“类型+数据”，所以从偏移 4 开始算 len+4 字节
    const crc = crc32(out.subarray(4, 8 + len)); // 不包含长度字段
    // 写 CRC（大端 32 位）到末尾
    out.writeUInt32BE(crc >>> 0, 8 + len); // 偏移 8+len
    // 返回整块
    return out; // 调用方按顺序拼起来
} // 函数结束

/**
 * 把 RGB 位图写成 PNG 文件。
 * 输入格式与 ascii.renderGrid 的输出完全对齐：紧密排列的 R,G,B 三字节像素。
 *
 * @param {Uint8Array|Buffer} rgb 长度 width*height*3 的像素数据
 * @param {number} width 图像宽度
 * @param {number} height 图像高度
 * @param {string} filePath 输出路径（目录必须已存在）
 * @returns {number} 写入的字节数
 */
function writePng(rgb, width, height, filePath) { // 同步写文件，返回字节数
    // 参数校验：空图直接抛错，避免生成 0 字节的坏 PNG
    if (!rgb || rgb.length < width * height * 3 || width <= 0 || height <= 0) { // 尺寸不符
        throw new Error('PNG 尺寸与像素数据不匹配'); // 由调用方转成中文提示
    } // 校验结束
    // 每行字节数：3 通道 × 宽度
    const stride = width * 3; // 例如 1200 宽 → 3600
    // 原始扫描线数据：每行前面多 1 字节“过滤器类型”，这里统一用 0（None，不做行过滤）
    const raw = Buffer.alloc((stride + 1) * height); // 高度行，每行 stride+1
    // 逐行拷贝
    for (let y = 0; y < height; y++) { // y = 行号
        // 该行在 raw 中的起始偏移
        const d = y * (stride + 1); // 每行多 1 字节
        // 过滤器类型写 0；字符画是索引色风格的图，行过滤收益不大，写 0 最简单也最快
        raw[d] = 0; // None
        // 拷贝这一行像素
        for (let i = 0; i < stride; i++) { // 逐字节
            raw[d + 1 + i] = rgb[y * stride + i]; // 源到目标
        } // 行内拷贝结束
    } // 行循环结束
    // IHDR：宽、高、位深 8、颜色类型 2（真彩色 RGB）、压缩 0、过滤 0、隔行 0
    const ihdr = Buffer.alloc(13); // IHDR 固定 13 字节
    // 宽（大端）
    ihdr.writeUInt32BE(width, 0); // 偏移 0
    // 高（大端）
    ihdr.writeUInt32BE(height, 4); // 偏移 4
    // 位深 8
    ihdr[8] = 8; // 每通道 8 位
    // 颜色类型 2 = RGB（无 alpha）
    ihdr[9] = 2; // 真彩色
    // 压缩方法 0 = deflate
    ihdr[10] = 0; // 固定值
    // 过滤方法 0
    ihdr[11] = 0; // 固定值
    // 隔行 0 = 不隔行
    ihdr[12] = 0; // 固定值
    // 压缩像素数据；等级 6 是体积/速度的平衡点
    const idat = zlib.deflateSync(raw, {level: 6}); // 输出 zlib 流
    // 按顺序拼：魔数 + IHDR + IDAT + IEND
    const png = Buffer.concat([ // concat 会复制一次，字符画数据量小，无所谓
        Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), // PNG 文件魔数
        makeChunk('IHDR', ihdr), // 头块
        makeChunk('IDAT', idat), // 数据块
        makeChunk('IEND', Buffer.alloc(0)), // 结束块
    ]); // 拼接结束
    // 写盘
    fs.writeFileSync(filePath, png); // 目录不存在会抛错，由调用方提示
    // 返回文件字节数，便于日志
    return png.length; // 例如 1200×672 的字符画约 40~120 KB
} // 函数结束

// 对外只暴露 writePng 与 crc32（crc32 供自检核对实现正确性）
module.exports = {writePng, crc32}; // CommonJS 导出
