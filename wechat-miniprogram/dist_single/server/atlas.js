'use strict'; // 开启严格模式：禁止隐式全局变量等危险写法，避免字符渲染循环里出现变量泄漏
// ↑ 这一行是 Node 的模块包装语法的“开关”，所有 CommonJS 文件都会被包进一个函数里执行，严格模式只影响本文件

/**
 * 徐某 ASCII 图集数据模块（微信小程序导出服务版）
 *
 * 来源：复制自 node-web-js/src/atlas.js，图集 base64 与 shared/ascii_atlas.json 的
 * blobBase64 完全相同（3391 字节），保证小程序预览、服务端导出、桌面版三者逐像素一致。
 *
 * 为什么要把图集“内嵌”进源码而不是运行时去读 shared/ascii_atlas.json：
 *   1. 网页后端可能被单独拷走部署（例如只拷 node-web-js 目录），不能依赖仓库里的 shared 目录；
 *   2. 前端 app.js 也必须内嵌同一份数据，后端与前端用同一个字符串才能做到“逐像素一致”；
 *   3. SPEC 第 2 节明确要求所有语言版本内嵌同一份 3391 字节 blob。
 *
 * 数据布局（和 Python 版 xu_atlas_data.load_blob() 完全一致）：
 *   [0, 3040)      95 个字符 × 4×8 像素的 alpha 蒙版，每个字节 0~255 表示该像素的墨量；
 *   [3040, 3135)   95 个可打印 ASCII 字符，按“墨量升序”排好序，索引即字符序号；
 *   [3135, 3391)   256 字节亮度查找表，下标是 0~255 的整数亮度，值是字符序号。
 * 合计 95*32 + 95 + 256 = 3391 字节，base64 后 4524 个字符。
 */

// 这份 base64 与 shared/ascii_atlas.json 里的 blobBase64 字段完全相同，构建时由 build.ps1 校验长度
const BLOB_BASE64 = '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'; // 3391 字节图集二进制（含蒙版/字符顺序/查找表）的 base64 文本

// 解码成二进制缓冲；Buffer.from(..., 'base64') 是 Node 内置能力，不依赖任何第三方库
const RAW = Buffer.from(BLOB_BASE64, 'base64'); // 得到 3391 字节的原始图集数据

// 字符格固定 4×8 像素，这是 SPEC 第 2 节的硬性约定，所有版本必须一致
const CELL_W = 4; // 字符格宽度（像素），也等于蒙版每行的字节数
const CELL_H = 8; // 字符格高度（像素），也是蒙版的行数
const GLYPH_COUNT = 95; // 可打印 ASCII 32~126 共 95 个字符

// 蒙版区字节数：95 × 32 = 3040，算一次存常量，后面切分数据时反复用到
const MASK_BYTES = GLYPH_COUNT * CELL_W * CELL_H; // 3040
// 字符顺序区：紧接在蒙版后，95 个字节，每个字节就是一个 ASCII 字符
const ORDER_BYTES = GLYPH_COUNT; // 95

// 校验长度：长度不对说明内嵌的 base64 被截断或粘错，必须立刻在启动阶段报错，而不是渲染出错图
if (RAW.length !== MASK_BYTES + ORDER_BYTES + 256) { // 期望值 3040 + 95 + 256 = 3391
    // 抛出异常让 server.js 启动即失败，方便部署时第一时间发现数据损坏
    throw new Error(`图集数据长度异常：${RAW.length}，期望 3391`);
}

// 蒙版切片：subarray 只是视图，不拷贝内存，节省 3KB 且启动更快
const MASKS = RAW.subarray(0, MASK_BYTES); // Uint8Array(Buffer)，长度 3040，index = 字符序号*32 + 行*4 + 列
// 字符顺序切片：例如第 0 个字符是空格，最后一个是 'g'（墨量最重的字符）
const ORDER = RAW.subarray(MASK_BYTES, MASK_BYTES + ORDER_BYTES).toString('ascii'); // 长度 95 的字符串
// 查找表切片：下标 0~255（整数亮度），值 0~94（字符序号）
const LOOKUP = RAW.subarray(MASK_BYTES + ORDER_BYTES, MASK_BYTES + ORDER_BYTES + 256); // Uint8Array 长度 256

// 每个字符的墨量（0~1）= 32 个蒙版像素的平均不透明度，用于反推背景色
const COVERAGE = new Float32Array(GLYPH_COUNT); // 预先分配定长数组，避免渲染时动态扩容
// 外层循环遍历 95 个字符，逐个求平均；95 次计算只在模块加载时做一次，属于一次性成本
for (let g = 0; g < GLYPH_COUNT; g++) { // g 是字符序号
    // sum 累计该字符 32 个像素的 alpha 之和
    let sum = 0; // 每个字符独立累计，所以必须放在内层循环之外、字符循环之内
    // 内层循环遍历该字符的 32 个蒙版字节
    for (let i = 0; i < CELL_W * CELL_H; i++) { // 32 次
        // 取第 g 个字符第 i 个像素的 alpha（0~255）
        sum += MASKS[g * CELL_W * CELL_H + i]; // 累加
    }
    // 除以 255 归一化再除以像素数 32 得到平均值，与 Python 的 _COVERAGE = masks.mean() 完全一致
    COVERAGE[g] = sum / 255 / (CELL_W * CELL_H); // 结果范围 0~1
}

// 版本名：标题栏、关于信息共用，改一处即可全局生效（对应 Python 的 style_name）
const STYLE_NAME = 'V6 字符视频·跨平台·视频/TXT导出（微信小程序导出服务）'; // 版本标识

// 版本说明：小程序“关于”区域与 /api/health 都返回这段文字，保证各版本描述一致
const STYLE_DETAIL = [
    '播放：小程序端用 <video> 播放原声，导出服务按当前播放时间抓帧，前端 Canvas 逐格绘制彩色字符画。', // 第 1 行：播放原理
    '帧率：字符画刷新帧率默认 12 fps（受网络抓帧限制），可调 1~60 fps；画面比例始终与原视频一致，字符格固定 4×8 像素。', // 第 2 行：帧率与比例
    '显示：列数滑块 10~800（默认 300），画布等比最大填充，黑底显示。', // 第 3 行：显示参数
    '导出视频：解码→渲染→编码双管道流式处理，自动实测 NVENC / QSV / AMF，失败回退 libx264 / libx265；可选 H.264/HEVC、MP4/MKV、质量三档、音频与背景填充。', // 第 4 行：导出视频
    '导出文本：把当前字符画导出为 TXT（每格一个字符，行尾 \\n），写入小程序用户目录。', // 第 5 行：导出文本
    '长视频修复：音频 apad 补静音 + shortest 由视频帧数收尾；帧数少于期望 98% 判“导出中断”并删除临时文件；导出后 ffprobe 复查时长（容差 1.5%）；临时文件原子改名，同名自动 _1 绝不覆盖。', // 第 6 行：核心修复
].join('\n'); // 用换行拼成一段多行说明文字

// 导出模块公开的对象；server.js / ascii.js 通过 require('./atlas') 取得这些常量
module.exports = { // 模块导出声明
    BLOB_BASE64, // 原始 base64，调试时可打印长度自检
    CELL_W, // 字符格宽 4
    CELL_H, // 字符格高 8
    GLYPH_COUNT, // 字符个数 95
    MASKS, // 蒙版视图（Uint8Array，长度 3040）
    ORDER, // 字符顺序字符串（长度 95）
    LOOKUP, // 亮度查找表（Uint8Array，长度 256）
    COVERAGE, // 字符墨量（Float32Array，长度 95）
    STYLE_NAME, // 版本名
    STYLE_DETAIL, // 版本说明
};
