/**
 * 徐某 ASCII 图集解码（服务端）
 *
 * 图集 blob 的结构由 SPEC 规定死了，任何版本都不能改：
 *   [0, 3040)      95 个字符的 4×8 alpha 蒙版，字符序号按"墨量升序"排列；
 *   [3040, 3135)   95 个 ASCII 字符的排列顺序（字符串）；
 *   [3135, 3391)   256 项亮度→字符序号查找表。
 *
 * 为什么启动时就解码一次：导出长视频时每秒要渲染 24 帧、每帧上万个字符格，
 * 如果每帧都去 base64 解码会白白浪费几十毫秒；常量表只算一次，后面全部复用。
 */
'use strict';

// 引内嵌的图集数据（base64 编码的 3391 字节 blob 与尺寸常量）。
const data = require('./atlas-data');

// 字符格宽度：4 像素（与图集生成时一致，不能改）。
const CELL_W = data.CELL_W;
// 字符格高度：8 像素。
const CELL_H = data.CELL_H;
// 可打印 ASCII 字符数量：95 个（32~126）。
const GLYPH_COUNT = data.GLYPH_COUNT;
// 每个字符的蒙版字节数 = 4×8 = 32。
const MASK_BYTES = CELL_W * CELL_H;

// 解码 base64：Node 的 Buffer 原生支持，不需要第三方库。
const BLOB = Buffer.from(data.BLOB_BASE64, 'base64');

// 基本校验：长度必须正好是 95*32 + 95 + 256 = 3391 字节，否则说明数据被破坏。
if (BLOB.length !== GLYPH_COUNT * MASK_BYTES + GLYPH_COUNT + 256) {
    // 直接抛错：宁可启动失败，也不要悄悄渲染出和别的版本不一致的画面。
    throw new Error('图集数据长度异常：' + BLOB.length + '，期望 ' + (GLYPH_COUNT * MASK_BYTES + GLYPH_COUNT + 256));
}

// 蒙版区：拷贝成独立 Buffer，避免后续被意外修改（Buffer.from 会复制一份）。
const MASKS = Buffer.from(BLOB.subarray(0, GLYPH_COUNT * MASK_BYTES));
// 字符顺序区：95 个 ASCII 字符，按墨量升序；用 'latin1' 解码保证一字节一字符。
const ORDER = BLOB.subarray(GLYPH_COUNT * MASK_BYTES, GLYPH_COUNT * MASK_BYTES + GLYPH_COUNT).toString('latin1');
// 查找表区：256 项，值域 0~94，直接当只读数组使用。
const LOOKUP = Buffer.from(BLOB.subarray(GLYPH_COUNT * MASK_BYTES + GLYPH_COUNT));

/**
 * 预计算每个字符的"墨量"（coverage，0~1）。
 *
 * 用到的知识：coverage = 32 个蒙版像素 alpha 的平均值；
 * 它既决定字符在查找表里的位置（生成图集时排序依据），
 * 也用于"背景填充"时反解背景亮度：luma ≈ cov*fgY + (1-cov)*bgY。
 */
const COVERAGE = new Float32Array(GLYPH_COUNT);
// 外层遍历 95 个字符。
for (let g = 0; g < GLYPH_COUNT; g += 1) {
    // 累加该字符 32 个像素的 alpha。
    let sum = 0;
    // 内层遍历 32 个蒙版字节。
    for (let i = 0; i < MASK_BYTES; i += 1) {
        // 累加 0~255 的 alpha。
        sum += MASKS[g * MASK_BYTES + i];
    }
    // 平均后除以 255 归一化到 0~1。
    COVERAGE[g] = sum / MASK_BYTES / 255;
}

// 导出只读视图：其它模块（渲染引擎）直接引用这些数组，共同保证算法一致。
module.exports = {
    // 字符格宽度。
    CELL_W,
    // 字符格高度。
    CELL_H,
    // 字符总数。
    GLYPH_COUNT,
    // 每个字符蒙版字节数。
    MASK_BYTES,
    // 蒙版数据（Uint8 序列，长度 95*32）。
    MASKS,
    // 字符顺序字符串（长度 95）。
    ORDER,
    // 亮度查找表（长度 256）。
    LOOKUP,
    // 每个字符的墨量（长度 95，0~1 浮点）。
    COVERAGE,
};
