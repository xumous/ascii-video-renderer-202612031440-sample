'use strict'; // 严格模式：图集解码与渲染都是热点路径，严格模式能提前报出拼写错误

/**
 * 徐某 ASCII 图集数据模块（微信小程序版）
 *
 * 为什么要把图集内嵌进代码：
 *   小程序包内不能随意读大文件，也没有 fetch 本地资源的简单方式；而 SPEC 第 2 节要求
 *   所有语言版本内嵌同一份 3391 字节 blob。这里的 base64 与 shared/ascii_atlas.json
 *   的 blobBase64 字段逐字符相同，保证小程序预览、服务端导出、桌面版逐像素一致。
 *
 * 数据布局（与 Python 的 xu_atlas_data.load_blob() 完全一致）：
 *   [0, 3040)    95 个字符 × 4×8 像素的 alpha 蒙版，每字节 0~255 表示该像素墨量；
 *   [3040, 3135) 95 个可打印 ASCII 字符，按“墨量升序”排序，索引即字符序号；
 *   [3135, 3391) 256 字节亮度查找表，下标是 0~255 的整数亮度，值是字符序号。
 * 合计 95*32 + 95 + 256 = 3391 字节，base64 后 4524 个字符。
 */

// 图集 base64（与 shared/ascii_atlas.json 的 blobBase64 完全一致，构建时可用脚本比对长度）
const BLOB_BASE64 = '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'; // 3391 字节图集二进制的 base64 文本

// 字符格固定 4×8 像素，SPEC 第 2 节硬性约定，所有版本必须一致
const CELL_W = 4; // 格宽（像素），也是蒙版每行字节数
const CELL_H = 8; // 格高（像素），也是蒙版行数
const GLYPH_COUNT = 95; // 可打印 ASCII 32~126 共 95 个字符

// 蒙版区字节数：95 × 32 = 3040
const MASK_BYTES = GLYPH_COUNT * CELL_W * CELL_H; // 切分数据时反复用到
// 字符顺序区长度：95 字节，每个字节就是一个 ASCII 字符
const ORDER_BYTES = GLYPH_COUNT; // 95
// 查找表区长度：256 项
const LOOKUP_BYTES = 256; // 下标 0~255
// 期望总长度
const EXPECT_BYTES = MASK_BYTES + ORDER_BYTES + LOOKUP_BYTES; // 3391

// 版本名：标题、关于、状态栏共用，改一处全局生效（对应 Python 的 style_name）
const STYLE_NAME = 'V6 字符视频·跨平台·视频/TXT导出（微信小程序版）'; // 版本标识
// 作者署名：SPEC 第 8 条要求各版本体现“徐某”
const AUTHOR = '徐某'; // 作者

// 版本说明：页面底部“关于”里展示，与其它版本的文字保持一致
const STYLE_DETAIL = [
    '播放：<video> 播放原视频并输出原声，画面用 Canvas 逐格绘制成彩色字符画；字符画由导出服务按播放时间抓帧渲染。', // 第 1 行
    '帧率：字符画刷新帧率默认 12 fps（受局域网抓帧速度限制），可调 1~60 fps；画面比例与原视频一致，字符格固定 4×8 像素。', // 第 2 行
    '显示：列数滑块 10~800（默认 300），画布等比最大填充，黑底显示；可开关“背景颜色填充”。', // 第 3 行
    '导出视频：小程序本身没有 ffmpeg，改由局域网内的“导出服务”（server/，端口 17326）完成解码→渲染→编码，小程序上传源视频、轮询进度、下载结果。', // 第 4 行
    '导出文本：把当前画面导出为 TXT 字符画，写入小程序用户目录，可分享或复制路径。', // 第 5 行
    '长视频修复：服务端音频 apad 补静音 + shortest 由视频帧数收尾；帧数少于期望 98% 判“导出中断”；完成后 ffprobe 复查时长（容差 1.5%）；临时文件原子改名，同名自动 _1 绝不覆盖。', // 第 6 行
].join('\n'); // 拼成多行说明

// —— 以下数据在首次使用时才解码，避免小程序刚启动就做无用的 base64 解码 ——
let RAW = null; // Uint8Array，长度 3391 的原始数据
let MASKS = null; // 蒙版视图，长度 3040
let ORDER = null; // 字符顺序字符串，长度 95
let LOOKUP = null; // 查找表视图，长度 256
let COVERAGE = null; // 每个字符的墨量（0~1），长度 95

/**
 * 把 base64 字符串解码成 Uint8Array。
 * 为什么用 wx.base64ToArrayBuffer：小程序没有 Node 的 Buffer，也没有 atob，
 * 这是官方提供的唯一零依赖解码方式，返回 ArrayBuffer。
 */
function decodeBase64(b64) { // 返回 Uint8Array
    // 优先用官方 API（开发者工具与真机都支持，自 1.1.0 起）
    if (typeof wx !== 'undefined' && typeof wx.base64ToArrayBuffer === 'function') { // 环境支持
        return new Uint8Array(wx.base64ToArrayBuffer(b64)); // ArrayBuffer → Uint8Array 视图
    }
    // 环境不支持时给出明确错误，而不是静默渲染出空白图
    throw new Error('当前运行环境不支持 wx.base64ToArrayBuffer，无法解码图集'); // 抛出
}

/**
 * 惰性初始化图集数据。
 * 所有对外函数（MASKS/ORDER/LOOKUP/COVERAGE 的读取）都先调用它，保证只解码一次。
 */
function ensureAtlas() { // 无返回值
    if (RAW) return; // 已初始化，直接返回（幂等）
    const raw = decodeBase64(BLOB_BASE64); // 解码 3391 字节
    if (raw.length !== EXPECT_BYTES) { // 长度校验：base64 被截断时立刻报错，避免画出错图
        throw new Error('图集数据长度异常：' + raw.length + '，期望 ' + EXPECT_BYTES); // 抛出
    }
    RAW = raw; // 存下来（保持引用，subarray 视图依赖它）
    MASKS = RAW.subarray(0, MASK_BYTES); // 蒙版：index = 字符序号*32 + 行*4 + 列
    ORDER = String.fromCharCode.apply(null, Array.from(RAW.subarray(MASK_BYTES, MASK_BYTES + ORDER_BYTES))); // 95 个 ASCII 字符
    LOOKUP = RAW.subarray(MASK_BYTES + ORDER_BYTES, MASK_BYTES + ORDER_BYTES + LOOKUP_BYTES); // 亮度→字符序号
    COVERAGE = new Float32Array(GLYPH_COUNT); // 墨量表
    for (let g = 0; g < GLYPH_COUNT; g++) { // 逐个字符求平均不透明度
        let sum = 0; // 该字符 32 个像素的 alpha 之和
        for (let i = 0; i < CELL_W * CELL_H; i++) { // 32 个蒙版字节
            sum += MASKS[g * CELL_W * CELL_H + i]; // 累加
        }
        COVERAGE[g] = sum / 255 / (CELL_W * CELL_H); // 与 Python 的 masks.mean() 完全一致
    }
}

// 对外暴露的只读访问器：调用方写 atlas.getMasks() 而不是直接拿内部变量，才能保证惰性初始化生效
module.exports = { // 模块导出
    CELL_W, // 4
    CELL_H, // 8
    GLYPH_COUNT, // 95
    MASK_BYTES, // 3040
    EXPECT_BYTES, // 3391
    BLOB_BASE64, // 原始 base64，自检时可打印长度（应为 4524）
    STYLE_NAME, // 版本名
    STYLE_DETAIL, // 版本说明
    AUTHOR, // 作者署名
    ensureAtlas, // 手动初始化（测试用）
    getMasks() {
        ensureAtlas();
        return MASKS;
    }, // 蒙版视图
    getOrder() {
        ensureAtlas();
        return ORDER;
    }, // 字符顺序
    getLookup() {
        ensureAtlas();
        return LOOKUP;
    }, // 查找表
    getCoverage() {
        ensureAtlas();
        return COVERAGE;
    }, // 墨量表
};
