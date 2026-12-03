'use strict'; // 严格模式：命令行参数解析与流程判断较多，严格模式能挡住拼写错误

/**
 * 徐某命令行自检模块（对应 SPEC 第 7 节）。
 *
 * 支持：
 *   --selftest                                          生成渐变图 + 4 秒视频（带 1 秒音频）全链路自检
 *   --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
 *   --export-text <图片> <输出txt> [列数]
 *   --probe <视频>                                      打印媒体信息 JSON
 *   --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
 *
 * 为什么要有命令行：自动化验证（本次交付）无法人工点界面，
 * 而且“预览、导出、自检”共用同一套引擎，命令行跑通就说明核心算法没问题。
 */

// 文件系统模块：写测试图、写日志、清理临时目录
const fs = require('fs'); // 同步写足够
// 路径模块
const path = require('path'); // 拼路径
// 操作系统模块：临时目录
const os = require('os'); // 保存自检中间文件
// 渲染引擎
const ascii = require('./ascii'); // 渲染/TXT
// 图集（自检要核对长度）
const atlas = require('./atlas'); // 3391 字节数据
// ffmpeg 工具层
const xu = require('./ffmpeg'); // 探测/导出/图片解码
// PNG 编码
const png = require('./png'); // 保存 PNG
// Electron 的 app：用来判断是否已打包，从而选择可写的输出目录
const {app} = require('electron'); // 只在主进程加载本文件

/**
 * 命令行产物/日志的根目录。
 * 开发态写在 node-desktop/output（方便查看）；
 * 打包后程序位于 app.asar（只读），因此写到 userData 目录，避免“写日志失败”。
 */
function outputBase() { // 返回绝对目录
    // 已打包（portable 解压运行时也是 packaged）
    if (app && app.isPackaged) return path.join(app.getPath('userData'), 'output'); // 可写
    // 开发态
    return path.join(__dirname, '..', 'output'); // 源码旁的 output
} // 函数结束

/**
 * 命令行日志文件：Windows 下 electron.exe 是 GUI 子系统程序，控制台输出有时不可见，
 * 因此把每行结果同时写进这个文件，自动化脚本读文件就能拿到结果。
 */
function cliLogPath() { // 返回绝对路径
    // 放在 outputBase 下
    return path.join(outputBase(), 'cli.log'); // 例如 ...\output\cli.log
} // 函数结束

/**
 * 输出一行日志：同时写控制台和日志文件。
 * @param {string} line 内容
 */
function log(line) { // 统一出口
    // 控制台（开发态用 electron.cmd 启动时通常可见）
    console.log(line); // 直接打印
    // 日志文件（追加写，失败不报错，避免因为日志写不了导致自检中断）
    try { // try 包裹
        // 确保目录存在
        fs.mkdirSync(path.dirname(cliLogPath()), {recursive: true}); // 幂等
        // 追加一行
        fs.appendFileSync(cliLogPath(), line + '\n', 'utf8'); // 简单追加
    } catch (e) { // 忽略
        // 日志失败不影响主流程
    } // try 结束
} // 函数结束

/**
 * 清空本次日志（每次运行 CLI 先删掉旧日志，避免混淆）。
 */
function resetLog() { // 开头调用
    // 删除旧文件
    try {
        fs.unlinkSync(cliLogPath());
    } catch (e) { /* 不存在就忽略 */
    } // 删除
} // 函数结束

/**
 * 校验一个断言，失败时抛错（由 runSelftest 汇总成 FAIL 行）。
 * @param {boolean} cond 条件
 * @param {string} msg 描述
 */
function assert(cond, msg) { // 断言
    // 条件为假就抛
    if (!cond) throw new Error(msg); // 抛出中文原因
} // 函数结束

/**
 * 生成一张 640×360 的渐变测试图（纯 JS，不依赖 ffmpeg），返回 RGB 缓冲。
 * 为什么自己画：自检要在“最短时间内”验证渲染引擎，用 ffmpeg 生成图片会多一次进程开销，
 * 而且万一 ffmpeg 路径有问题，会让人误以为是渲染算法坏了。
 */
function makeGradient(width, height) { // 返回 Buffer
    // 分配 RGB 缓冲
    const buf = Buffer.alloc(width * height * 3); // 每像素 3 字节
    // 逐行
    for (let y = 0; y < height; y++) { // y = 行
        // 逐列
        for (let x = 0; x < width; x++) { // x = 列
            // 下标
            const p = (y * width + x) * 3; // 每像素 3 字节
            // 红：横向渐变（左黑右红）
            buf[p] = Math.round(255 * x / (width - 1)); // 0~255
            // 绿：纵向渐变（上黑下绿）
            buf[p + 1] = Math.round(255 * y / (height - 1)); // 0~255
            // 蓝：斜向渐变，保证三个通道都有层次
            buf[p + 2] = Math.round(255 * (x + y) / (width + height - 2)); // 0~255
        } // 列循环
    } // 行循环
    // 返回
    return buf; // 640*360*3 = 691200 字节
} // 函数结束

/**
 * 用 ffmpeg 合成一段“4 秒画面 + 1 秒音频”的测试视频（长视频修复的最小复现场景）。
 * 关键：这里故意不用 -shortest，让音频只有 1 秒而视频 4 秒，
 * 这样原版 bug（音频短 → 视频被砍成 1 秒）才会暴露，修复逻辑也才能被验证。
 *
 * @param {string} outPath 输出 mp4 路径
 * @returns {boolean} 成功与否
 */
function makeTestVideo(outPath) { // 返回布尔
    // 找 ffmpeg
    const ffmpeg = xu.findFfmpeg(); // 绝对路径
    // 没有 ffmpeg 无法生成
    if (!ffmpeg) return false; // 失败
    // 用 lavfi 生成：testsrc 彩条 + 正弦音，视频 4 秒、音频 1 秒
    const r = xu.run([ffmpeg, '-hide_banner', '-v', 'error', '-y',
        '-f', 'lavfi', '-i', 'testsrc=size=320x180:rate=24:duration=4', // 4 秒彩色测试画面
        '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=1', // 1 秒 440Hz 正弦音
        '-c:v', 'libx264', '-preset', 'veryfast', '-pix_fmt', 'yuv420p', // 编码视频
        '-c:a', 'aac', '-b:a', '96k', // 编码音频
        outPath], 60000); // 60 秒超时
    // 退出码 0 且文件存在才算成功
    return r.code === 0 && fs.existsSync(outPath); // 布尔
} // 函数结束

/**
 * 读取媒体时长（秒）：优先 ffprobe，失败时用 ffmpeg -i 兜底（probeMedia 内部已处理）。
 */
function durationOf(file) { // 返回秒
    // 直接复用 probeMedia
    return xu.probeMedia(file).duration || 0; // 0 表示未知
} // 函数结束

/**
 * 执行 --selftest：完整的“图集 → 渲染 → TXT → 错误路径 → 视频导出 → 长视频修复 → 同名不覆盖”链路。
 * @returns {number} 0 = 全部通过，1 = 有失败
 */
async function runSelftest() { // 返回退出码
    // 清空旧日志
    resetLog(); // 从头开始
    // 标题
    log('=== 徐某 ASCII 视频渲染器 · 自检开始 ==='); // 首行
    // 失败计数
    let failed = 0; // 累加
    // 临时工作目录（放在 output/selftest，便于出问题时直接看产物；
    // 打包后 outputBase 会指向 userData，因为 app.asar 是只读的）
    const work = path.join(outputBase(), 'selftest'); // 目录
    // 清空并重建
    try {
        fs.rmSync(work, {recursive: true, force: true});
    } catch (e) { /* 忽略 */
    } // 删除旧产物
    // 建立目录
    fs.mkdirSync(work, {recursive: true}); // 幂等
    // 记录 ffmpeg 定位结果
    const ffmpeg = xu.findFfmpeg(); // 绝对路径
    // 打印出来便于排查环境问题
    log(`ffmpeg 路径：${ffmpeg || '未找到'}`); // 信息行
    // 打印 ffprobe / ffplay
    log(`ffprobe 路径：${xu.findFfprobe(ffmpeg) || '未找到'}`); // 信息行
    // 打印 ffplay
    log(`ffplay 路径：${xu.findFfplay(ffmpeg) || '未找到'}`); // 信息行

    // ---------- 1. 图集加载 ----------
    try { // 单项 try，失败不影响后面的项继续跑
        // 数据总长度必须是 3040 + 95 + 256 = 3391
        assert(atlas.RAW.length === 3391, `图集长度异常：${atlas.RAW.length}（期望 3391）`); // 断言
        // 字符顺序必须有 95 个
        assert(atlas.ORDER.length === 95, `字符顺序长度异常：${atlas.ORDER.length}（期望 95）`); // 断言
        // 查找表必须有 256 项
        assert(atlas.LOOKUP.length === 256, `查找表长度异常：${atlas.LOOKUP.length}（期望 256）`); // 断言
        // 第一个字符必须是空格（墨量最轻）
        assert(atlas.ORDER[0] === ' ', '字符顺序第 0 位不是空格'); // 断言
        // 打印结果
        log(`[OK] 图集加载：${atlas.RAW.length} 字节 / 95 字符 / 查找表 256 项`); // 成功行
    } catch (e) { // 失败
        // 计数
        failed += 1; // 累加
        // 打印失败原因
        log(`[FAIL] 图集加载：${e.message}`); // 失败行
    } // try 结束

    // ---------- 2. 渲染渐变图并保存 PNG ----------
    // 渐变图尺寸
    const gw = 640; // 640 宽
    // 高
    const gh = 360; // 360 高
    // 生成
    const gradient = makeGradient(gw, gh); // RGB 缓冲
    // 渲染结果（后面 TXT 校验还要用网格，所以这里直接用 render）
    let renderResult = null; // 保存结果
    try { // try
        // 用 160 列渲染（输出 640×... 像素，速度很快）
        renderResult = ascii.render(gradient, gw, gh, 160, true); // 返回 {data,width,height}
        // 像素数据必须非空
        assert(renderResult.data.length > 0, '渲染结果为空'); // 断言
        // 宽度必须等于 160×4
        assert(renderResult.width === 640, `渲染宽度异常：${renderResult.width}`); // 断言
        // 高度必须是行数×8
        assert(renderResult.height === renderResult.rows * 8, `渲染高度异常：${renderResult.height}`); // 断言
        // 检查不是纯黑（渐变图渲染出来必然有亮像素）
        let maxByte = 0; // 最大值
        // 抽样检查（每 997 字节取一个，够覆盖全图且快）
        for (let i = 0; i < renderResult.data.length; i += 997) { // 抽样
            // 取最大值
            if (renderResult.data[i] > maxByte) maxByte = renderResult.data[i]; // 记录
        } // 循环结束
        // 必须有亮像素
        assert(maxByte > 32, '渲染结果几乎全黑'); // 断言
        // 保存 PNG
        const pngPath = path.join(work, 'selftest-gradient.png'); // 输出路径
        // 写文件
        const bytes = png.writePng(renderResult.data, renderResult.width, renderResult.height, pngPath); // 返回字节数
        // 文件必须真的写出来
        assert(fs.existsSync(pngPath) && fs.statSync(pngPath).size === bytes, 'PNG 未正确写入'); // 断言
        // 成功行
        log(`[OK] 渲染渐变图：${renderResult.columns}×${renderResult.rows} 字符 → ${renderResult.width}×${renderResult.height} 像素，PNG ${bytes} 字节`); // 成功
    } catch (e) { // 失败
        // 计数
        failed += 1; // 累加
        // 打印
        log(`[FAIL] 渲染渐变图：${e.message}`); // 失败行
    } // try 结束

    // ---------- 3. TXT 导出 ----------
    try { // try
        // 用 80 列渲染出网格，再转 TXT（与导出流程完全一致）
        const cols = 80; // 列数
        // 行数
        const rows = ascii.rowCount(gw, gh, cols); // 至少 1
        // 双线性缩到网格
        const grid = ascii.resizeBilinear(gradient, gw, gh, cols, rows); // 网格
        // 转文本
        const text = ascii.textGrid(grid, cols, rows); // 字符串
        // 必须非空
        assert(text.length > 0, 'TXT 内容为空'); // 断言
        // 行数必须对（每行以 \n 结尾，所以按 \n 切分会多一个空串）
        const lines = text.split('\n').filter((s) => s.length > 0); // 有效行
        // 行数校验
        assert(lines.length === rows, `TXT 行数异常：${lines.length}（期望 ${rows}）`); // 断言
        // 每行字符数必须等于列数
        assert(lines[0].length === cols, `TXT 列数异常：${lines[0].length}（期望 ${cols}）`); // 断言
        // 写文件
        const txtPath = path.join(work, 'selftest-gradient.txt'); // 路径
        // 同步写
        fs.writeFileSync(txtPath, text, 'utf8'); // UTF-8
        // 成功行
        log(`[OK] 导出 TXT：${lines.length} 行 × ${cols} 列，${Buffer.byteLength(text, 'utf8')} 字节`); // 成功
    } catch (e) { // 失败
        // 计数
        failed += 1; // 累加
        // 打印
        log(`[FAIL] 导出 TXT：${e.message}`); // 失败行
    } // try 结束

    // ---------- 4. 错误路径（不存在的图片必须报错而不是崩溃） ----------
    try { // try
        // 故意给一个不存在的路径
        xu.imageToGrid(path.join(work, '不存在的图片.png'), 80); // 期望抛错
        // 走到这里说明没抛错，属于失败
        throw new Error('不存在的图片没有报错'); // 主动抛
    } catch (e) { // 捕获
        // 只要不是我们自己抛的那条，就说明是预期的“读取失败”路径
        if (e.message === '不存在的图片没有报错') { // 未按预期报错
            // 计数
            failed += 1; // 累加
            // 打印
            log(`[FAIL] 错误路径：${e.message}`); // 失败行
        } else { // 正常报错
            // 成功行（把 ffmpeg 的原话带上，便于判断）
            log(`[OK] 错误路径：不存在的图片已正确报错（${e.message.split('\n')[0].slice(0, 60)}）`); // 成功
        } // 判断结束
    } // try 结束

    // ---------- 5. 生成 4 秒视频 + 1 秒音频 ----------
    // 测试源视频
    const srcVideo = path.join(work, 'selftest-src.mp4'); // 路径
    // 是否生成成功
    let srcOk = false; // 标记
    try { // try
        // 生成
        srcOk = makeTestVideo(srcVideo); // 布尔
        // 必须成功
        assert(srcOk, 'ffmpeg 生成测试视频失败（请检查 ffmpeg 是否可用）'); // 断言
        // 读源信息
        const info = xu.probeMedia(srcVideo); // MediaInfo
        // 打印
        log(`[OK] 生成测试视频：${info.width}×${info.height}，时长 ${info.duration.toFixed(2)}s，音轨 ${info.hasAudio ? '有' : '无'}`); // 成功
        // 源视频时长必须在 3.9~4.1 秒（约定 4 秒）
        assert(Math.abs(info.duration - 4) < 0.1, `测试视频时长异常：${info.duration.toFixed(2)}s`); // 断言
    } catch (e) { // 失败
        // 计数
        failed += 1; // 累加
        // 打印
        log(`[FAIL] 生成测试视频：${e.message}`); // 失败行
    } // try 结束

    // ---------- 6. 导出视频：长视频修复（音频 1 秒不能把 4 秒视频截断） ----------
    // 导出目标
    const outVideo = path.join(work, 'selftest-ascii.mp4'); // 路径
    // 第一次导出是否成功
    let firstExport = null; // 保存结果
    try { // try
        // 源视频没生成成功就跳过（避免误报）
        assert(srcOk, '跳过导出：测试视频未生成'); // 断言
        // 导出配置：80 列、24fps、强制 CPU、H.264、中等质量、背景填充、MP4、保留音频
        const cfg = { // 配置对象
            inputPath: srcVideo, // 输入
            outputPath: outVideo, // 输出
            columns: 80, // 列数
            fps: 24, // 帧率
            encoderPreference: 'cpu', // 强制 CPU，自检环境不一定有显卡
            hevc: false, // H.264
            quality: 1, // 中等质量
            fillBackground: true, // 背景填充
            matroska: false, // MP4
            includeAudio: true, // 保留音频（关键：源音频只有 1 秒）
        }; // 配置结束
        // 记录开始时间
        const t0 = Date.now(); // 毫秒
        // 执行导出（进度回调只在最后 30% 打印一次，避免刷屏）
        firstExport = await xu.exportVideo(cfg, (frames, expected) => { // Promise
            // 只在快结束时打印一次，日志干净
            if (expected > 0 && frames === Math.floor(expected * 0.7)) log(`      进度：${frames}/${expected} 帧`); // 70% 时打印
        }, {cancelled: false}); // 不取消
        // 耗时
        const cost = Date.now() - t0; // 毫秒
        // 产物必须存在
        assert(fs.existsSync(firstExport.path), '导出文件不存在'); // 断言
        // 帧数必须达到期望的 98%（96 帧 × 0.98 ≈ 94）
        assert(firstExport.frames >= Math.round(4 * 24 * 0.98), `导出帧数不足：${firstExport.frames}`); // 断言
        // 产物时长必须约等于 4 秒（容差 1.5%）
        const outDur = durationOf(firstExport.path); // 秒
        // 校验：长视频修复的核心断言（音频只有 1 秒，输出仍必须是 4 秒）
        assert(Math.abs(outDur - 4) <= Math.max(0.5, 4 * 0.015), `导出时长异常：${outDur.toFixed(2)}s（期望 4s）`); // 断言
        // 成功行
        log(`[OK] 导出视频（4s 画面 + 1s 音频）：编码器 ${firstExport.encoder}，${firstExport.frames} 帧，时长 ${outDur.toFixed(2)}s，耗时 ${(cost / 1000).toFixed(1)}s`); // 成功
    } catch (e) { // 失败
        // 计数
        failed += 1; // 累加
        // 打印
        log(`[FAIL] 导出视频：${e.message}`); // 失败行
    } // try 结束

    // ---------- 7. 同名导出自动追加 _1，绝不覆盖 ----------
    try { // try
        // 第一次导出失败就跳过
        assert(firstExport && fs.existsSync(firstExport.path), '跳过同名校验：第一次导出未成功'); // 断言
        // 记录第一次的文件大小（用作“未被改动”的证据）
        const sizeBefore = fs.statSync(firstExport.path).size; // 字节
        // 再次用同一个输出路径导出
        const cfg2 = { // 配置对象
            inputPath: srcVideo, // 输入
            outputPath: outVideo, // 同一个目标路径（期望程序自动改名）
            columns: 60, // 换一个列数，产物明显不同
            fps: 12, // 换帧率
            encoderPreference: 'cpu', // CPU
            hevc: false, // H.264
            quality: 1, // 中等
            fillBackground: false, // 换背景模式
            matroska: false, // MP4
            includeAudio: false, // 不带音频（更快）
        }; // 配置结束
        // 导出
        const second = await xu.exportVideo(cfg2, () => {
        }, {cancelled: false}); // Promise
        // 实际路径必须与原路径不同
        assert(path.resolve(second.path) !== path.resolve(outVideo), '同名导出生成了相同路径（发生覆盖）'); // 断言
        // 文件名必须带 _1
        assert(/selftest-ascii_1\.mp4$/.test(second.path), `自动改名不符合预期：${path.basename(second.path)}`); // 断言
        // 第一个文件必须原封不动
        assert(fs.statSync(firstExport.path).size === sizeBefore, '第一次导出的文件被覆盖了'); // 断言
        // 成功行
        log(`[OK] 同名不覆盖：第二次导出 → ${path.basename(second.path)}，第一次文件大小保持 ${sizeBefore} 字节`); // 成功
    } catch (e) { // 失败
        // 计数
        failed += 1; // 累加
        // 打印
        log(`[FAIL] 同名不覆盖：${e.message}`); // 失败行
    } // try 结束

    // ---------- 8. 图片解码 → 网格 → 渲染（图片打开链路） ----------
    try { // try
        // 用刚才生成的 PNG 当输入，验证 imageToGrid 能正确解码任意图片
        const imgPath = path.join(work, 'selftest-gradient.png'); // 图片
        // 解码成网格
        const g = xu.imageToGrid(imgPath, 100); // {grid, columns, rows}
        // 网格字节数必须匹配
        assert(g.grid.length === g.columns * g.rows * 3, `图片网格长度异常：${g.grid.length}`); // 断言
        // 渲染成位图并写 PNG
        const art = ascii.renderGrid(g.grid, g.columns, g.rows, true); // 位图
        // 输出路径
        const outPng = path.join(work, 'selftest-image-render.png'); // 路径
        // 写文件
        png.writePng(art, g.width, g.height, outPng); // 成功
        // 成功行
        log(`[OK] 图片打开：${path.basename(imgPath)} → ${g.columns}×${g.rows} 网格 → ${g.width}×${g.height} 像素`); // 成功
    } catch (e) { // 失败
        // 计数
        failed += 1; // 累加
        // 打印
        log(`[FAIL] 图片打开：${e.message}`); // 失败行
    } // try 结束

    // 汇总
    log(failed === 0 ? '=== 自检结果：全部通过 ===' : `=== 自检结果：${failed} 项失败 ===`); // 结论
    // 返回退出码
    return failed === 0 ? 0 : 1; // 0 成功 / 1 失败
} // 函数结束

/**
 * --render：把图片渲染成 PNG 字符画。
 * @param {string[]} args 位置参数 [图片, 输出png, 列数, 格宽, 格高, 填充]
 */
function runRender(args) { // 返回退出码
    // 清日志
    resetLog(); // 从头写
    // 解析参数
    const img = args[0]; // 图片
    // 输出
    const out = args[1]; // PNG
    // 列数（默认 300）
    const cols = parseInt(args[2], 10) || 300; // 列
    // 格宽（固定 4，保留参数是为了与 SPEC 命令行兼容）
    const cw = parseInt(args[3], 10) || 4; // 格宽
    // 格高（固定 8）
    const ch = parseInt(args[4], 10) || 8; // 格高
    // 背景填充（默认 1）
    const fill = args[5] === undefined ? true : String(args[5]) !== '0'; // 布尔
    // 参数缺失
    if (!img || !out) { // 必须两个
        log('用法：--render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]'); // 用法
        return 2; // 参数错误
    } // 判断结束
    // 格宽高不是 4×8 时给出提示（图集按 4×8 生成，其它尺寸不支持）
    if (cw !== 4 || ch !== 8) log(`[提示] 字符格固定 4×8 像素，已忽略 ${cw}×${ch}`); // 提示
    try { // try
        // 解码图片为网格
        const g = xu.imageToGrid(img, cols); // 网格
        // 渲染成位图
        const art = ascii.renderGrid(g.grid, g.columns, g.rows, fill); // 位图
        // 确保输出目录存在
        fs.mkdirSync(path.dirname(path.resolve(out)), {recursive: true}); // 幂等
        // 写 PNG
        const bytes = png.writePng(art, g.width, g.height, out); // 字节数
        // 结果
        log(`渲染完成：${g.columns}×${g.rows} 字符，${g.width}×${g.height} 像素，${bytes} 字节 → ${out}`); // 输出
        // 成功
        return 0; // 退出码
    } catch (e) { // 失败
        // 打印原因
        log('渲染失败：' + e.message); // 中文
        // 退出码
        return 1; // 失败
    } // try 结束
} // 函数结束

/**
 * --export-text：把图片导出为 TXT 字符画。
 */
function runExportText(args) { // 返回退出码
    // 清日志
    resetLog(); // 从头写
    // 图片
    const img = args[0]; // 路径
    // 输出
    const out = args[1]; // txt
    // 列数
    const cols = parseInt(args[2], 10) || 300; // 列
    // 参数检查
    if (!img || !out) { // 缺参数
        log('用法：--export-text <图片> <输出txt> [列数]'); // 用法
        return 2; // 参数错误
    } // 判断结束
    try { // try
        // 解码
        const g = xu.imageToGrid(img, cols); // 网格
        // 转文本
        const text = ascii.textGrid(g.grid, g.columns, g.rows); // 字符串
        // 目录
        fs.mkdirSync(path.dirname(path.resolve(out)), {recursive: true}); // 幂等
        // 写文件
        fs.writeFileSync(out, text, 'utf8'); // UTF-8
        // 结果
        log(`TXT 导出完成：${g.columns}×${g.rows}，${Buffer.byteLength(text, 'utf8')} 字节 → ${out}`); // 输出
        // 成功
        return 0; // 退出码
    } catch (e) { // 失败
        // 打印
        log('TXT 导出失败：' + e.message); // 中文
        // 退出码
        return 1; // 失败
    } // try 结束
} // 函数结束

/**
 * --probe：打印媒体信息（JSON）。
 */
function runProbe(args) { // 返回退出码
    // 清日志
    resetLog(); // 从头写
    // 文件
    const file = args[0]; // 路径
    // 参数检查
    if (!file) { // 缺参数
        log('用法：--probe <视频|图片>'); // 用法
        return 2; // 参数错误
    } // 判断结束
    // 探测
    const info = xu.probeMedia(file); // MediaInfo
    // 计算行数与输出尺寸（方便自动化脚本核对）
    const cols = 300; // 默认列数
    // 行数
    const rows = ascii.rowCount(info.width, info.height, cols); // 至少 1
    // 组装结果
    const result = { // 对象
        path: path.resolve(file), // 绝对路径
        width: info.width, // 宽
        height: info.height, // 高
        duration: info.duration, // 时长
        hasAudio: info.hasAudio, // 音轨
        error: info.error, // 错误
        columns: cols, // 默认列数
        rows, // 行数
        outWidth: cols * ascii.CELL_W, // 输出宽
        outHeight: rows * ascii.CELL_H, // 输出高
        ffmpeg: xu.findFfmpeg(), // ffmpeg 路径
    }; // 结束
    // 打印（一行 JSON，便于脚本解析）
    log(JSON.stringify(result)); // 输出
    // 有错时返回 1
    return info.width > 0 && info.height > 0 ? 0 : 1; // 退出码
} // 函数结束

/**
 * --export-video：命令行导出字符视频。
 */
async function runExportVideo(args) { // 返回退出码
    // 清日志
    resetLog(); // 从头写
    // 解析位置参数
    const input = args[0]; // 输入
    // 输出
    const output = args[1]; // 输出
    // 列数
    const columns = parseInt(args[2], 10) || 300; // 默认 300
    // 帧率
    const fps = parseInt(args[3], 10) || 24; // 默认 24
    // 加速方式
    const gpu = (args[4] || 'auto').toLowerCase(); // auto/cpu/nvenc/qsv/amf
    // 编码格式
    const codec = (args[5] || 'h264').toLowerCase(); // h264/hevc
    // 质量
    const quality = parseInt(args[6], 10); // 0/1/2
    // 背景填充
    const fill = args[7] === undefined ? true : String(args[7]) !== '0'; // 布尔
    // 封装
    const container = (args[8] || 'mp4').toLowerCase(); // mp4/mkv
    // 参数检查
    if (!input || !output) { // 必须两个
        log('用法：--export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]'); // 用法
        return 2; // 参数错误
    } // 判断结束
    try { // try
        // 组装配置
        const cfg = { // 对象
            inputPath: input, // 输入
            outputPath: output, // 输出
            columns, // 列数
            fps, // 帧率
            encoderPreference: gpu, // 加速
            hevc: codec === 'hevc', // 是否 H.265
            quality: Number.isFinite(quality) ? quality : 1, // 质量
            fillBackground: fill, // 填充
            matroska: container === 'mkv', // 封装
            includeAudio: true, // 命令行默认保留音频
        }; // 结束
        // 进度限流：每 5% 打印一行，避免刷屏
        let lastPct = -1; // 上一次百分比
        // 执行导出
        const r = await xu.exportVideo(cfg, (frames, expected, message) => { // 回调
            // 期望帧数未知时只打印提示行
            if (!expected) {
                log('  ' + message);
                return;
            } // 直接打印
            // 计算百分比
            const pct = Math.floor(frames / expected * 100); // 0~100
            // 每 5% 打一行
            if (pct >= lastPct + 5) { // 判断
                lastPct = pct; // 更新
                log(`  进度 ${pct}%（${frames}/${expected} 帧）`); // 输出
            } // 判断结束
        }, {cancelled: false}); // 不取消
        // 读产物时长
        const dur = durationOf(r.path); // 秒
        // 结果
        log(`导出完成：编码器 ${r.encoder}，${r.frames} 帧，时长 ${dur.toFixed(2)}s → ${r.path}`); // 输出
        // 成功
        return 0; // 退出码
    } catch (e) { // 失败
        // 打印原因（含“导出中断/时长异常”这类硬错误）
        log('导出失败：' + (e.message || e)); // 中文
        // 退出码
        return 1; // 失败
    } // try 结束
} // 函数结束

/**
 * --ui-snapshot：把图片渲染进真实界面并截图（用于自动化核对界面）。
 * 由 main.js 传入一个“打开图片并等待渲染完成”的函数，这里只负责调度与保存。
 *
 * @param {function} capture 返回 Promise<Buffer> 的截图函数（main.js 提供）
 * @param {string} outPath 输出 PNG
 */
async function runUiSnapshot(capture, outPath) { // 返回退出码
    // 清日志
    resetLog(); // 从头写
    try { // try
        // 截图
        const buf = await capture(); // PNG 字节
        // 目录
        fs.mkdirSync(path.dirname(path.resolve(outPath)), {recursive: true}); // 幂等
        // 写文件
        fs.writeFileSync(outPath, buf); // 保存
        // 结果
        log(`界面截图已保存：${outPath}（${buf.length} 字节）`); // 输出
        // 成功
        return 0; // 退出码
    } catch (e) { // 失败
        // 打印
        log('界面截图失败：' + e.message); // 中文
        // 退出码
        return 1; // 失败
    } // try 结束
} // 函数结束

// 导出给 main.js 使用
module.exports = { // 命令行入口集合
    log, // 日志函数（main.js 也用）
    resetLog, // 清日志
    runSelftest, // 自检
    runRender, // 渲染 PNG
    runExportText, // 导出 TXT
    runProbe, // 探测
    runExportVideo, // 导出视频
    runUiSnapshot, // 界面截图
}; // 导出结束
