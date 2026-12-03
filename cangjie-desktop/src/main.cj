// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— 程序入口与命令行
// 文件名：main.cj
// 作用：解析命令行参数，实现 --selftest / --render / --export-text / --probe /
//       --export-video / --ui-snapshot，没有参数时进入图形界面。
// 知识点：参数解析、自检设计（可重复、无人工干预）、退出码约定。
// 难度：中等 —— 自检要能真正验证“长视频不截断”和“同名不覆盖”这两条硬指标。
// ==========================================================================

// 文件读写。
import std.fs.*

// Int64.tryParse / Float64.tryParse 的扩展方法。
import std.convert.*

// 打印错误信息到 stderr 的小工具。
func xuErr(msg: String): Unit {
    // eprintln 输出到标准错误，脚本可以单独捕获。
    eprintln(msg)
}

// 取数组里第 i 个参数，越界返回空串。
func xuArg(args: Array<String>, i: Int64): String {
    // 越界保护。
    if (i < 0 || i >= args.size) {
        return ""
    }
    // 返回参数。
    args[i]
}

// 把参数解析为整数，失败返回默认值。
func xuArgInt(args: Array<String>, i: Int64, def: Int64): Int64 {
    // 取字符串。
    let s = xuArg(args, i)
    // 空串用默认值。
    if (s.size == 0) {
        return def
    }
    // 尝试解析。
    let v = Int64.tryParse(s.trimAscii())
    // 成功返回值，失败用默认值。
    if (v.isSome()) { v.getOrThrow() } else { def }
}

// --render 输入图片 输出png [列数] [格宽] [格高] [填充0/1]
func xuCmdRender(args: Array<String>): Int64 {
    // 参数不足。
    if (args.size < 2) {
        xuErr("用法：--render 输入图片 输出png [列数] [格宽] [格高] [填充0/1]")
        return 2
    }
    // 输入、输出。
    let src = args[0]
    let dst = args[1]
    // 列数（夹到 10~800）。
    var cols = xuArgInt(args, 2, 300)
    // 下限。
    if (cols < XU_MIN_COLUMNS) {
        cols = XU_MIN_COLUMNS
    }
    // 上限。
    if (cols > XU_MAX_COLUMNS) {
        cols = XU_MAX_COLUMNS
    }
    // 格宽/格高（默认 4×8）。
    let cw = xuArgInt(args, 3, XU_CELL_W)
    // 格高。
    let ch = xuArgInt(args, 4, XU_CELL_H)
    // 填充开关：只有显式传 "0" 才关闭。
    let fill = if (args.size > 5) { args[5] != "0" } else { true }
    // 找 ffmpeg。
    let ffmpeg = xuFindFfmpeg()
    // 没有 ffmpeg 无法解码图片。
    if (ffmpeg.size == 0) {
        xuErr("未找到 ffmpeg，无法解码图片")
        return 4
    }
    // 探测图片尺寸。
    let info = xuProbeMedia(src)
    // 失败。
    if (info.width <= 0 || info.height <= 0) {
        xuErr("无法读取图片：" + src)
        return 2
    }
    // 按比例算行数（允许自定义格子尺寸）。
    let rows = xuRowCountCell(info.width, info.height, cols, cw, ch)
    // 解码成 cols×rows 网格。
    let grid = xuDecodeGrid(ffmpeg, src, cols, rows)
    // 解码失败。
    if (grid.size == 0) {
        xuErr("图片解码失败：" + src)
        return 3
    }
    // 渲染字符画。
    let art = xuRenderGrid(grid, cols, rows, fill)
    // 保存 PNG。
    if (!xuSavePng(dst, cols * cw, rows * ch, art)) {
        xuErr("保存 PNG 失败：" + dst)
        return 3
    }
    // 打印结果（脚本可解析）。
    println("rendered " + dst + " " + (cols * cw).toString() + "x" + (rows * ch).toString())
    // 成功。
    0
}

// --export-text 输入图片 输出txt [列数]
func xuCmdExportText(args: Array<String>): Int64 {
    // 参数不足。
    if (args.size < 2) {
        xuErr("用法：--export-text 输入图片 输出txt [列数]")
        return 2
    }
    // 输入输出。
    let src = args[0]
    let dst = args[1]
    // 列数。
    var cols = xuArgInt(args, 2, 300)
    // 夹范围。
    if (cols < XU_MIN_COLUMNS) {
        cols = XU_MIN_COLUMNS
    }
    // 上限。
    if (cols > XU_MAX_COLUMNS) {
        cols = XU_MAX_COLUMNS
    }
    // 找 ffmpeg。
    let ffmpeg = xuFindFfmpeg()
    // 缺失则失败。
    if (ffmpeg.size == 0) {
        xuErr("未找到 ffmpeg，无法解码图片")
        return 4
    }
    // 尺寸。
    let info = xuProbeMedia(src)
    // 失败。
    if (info.width <= 0 || info.height <= 0) {
        xuErr("无法读取图片：" + src)
        return 2
    }
    // 行数。
    let rows = xuRowCount(info.width, info.height, cols)
    // 解码。
    let grid = xuDecodeGrid(ffmpeg, src, cols, rows)
    // 解码失败。
    if (grid.size == 0) {
        xuErr("图片解码失败：" + src)
        return 3
    }
    // 生成文本。
    let text = xuTextArtGrid(grid, cols, rows)
    // 文本为空视为失败。
    if (text.size == 0) {
        xuErr("生成字符文本失败")
        return 3
    }
    // 写文件（UTF-8）。
    try {
        File.writeTo(dst, text.toArray())
    } catch (e: Exception) {
        xuErr("导出 TXT 失败：" + dst)
        return 3
    }
    // 打印字符数。
    println("exported " + dst + " (" + text.size.toString() + " chars)")
    // 成功。
    0
}

// --probe 输入视频
func xuCmdProbe(args: Array<String>): Int64 {
    // 参数不足。
    if (args.size < 1) {
        xuErr("用法：--probe 输入视频")
        return 2
    }
    // 探测。
    let info = xuProbeMedia(args[0])
    // 分辨率无效。
    if (info.width <= 0) {
        xuErr("读取视频信息失败：" + info.error)
        return 5
    }
    // 输出格式与 Python 版一致，便于对比脚本。
    println("video " + info.width.toString() + "x" + info.height.toString() +
            " duration=" + xuFormatFloat(info.duration, 3) +
            " audio=" + (if (info.hasAudio) { "1" } else { "0" }))
    // 成功。
    0
}

// 浮点数格式化（固定小数位），避免依赖格式化库。
func xuFormatFloat(v: Float64, digits: Int64): String {
    // 负数先取绝对值，最后补符号。
    var neg = false
    // 工作值。
    var x = v
    // 处理负号。
    if (x < 0.0) {
        neg = true
        x = -x
    }
    // 放大 10^digits 后四舍五入。
    var scale: Int64 = 1
    // 计算倍数。
    for (_ in 0..digits) {
        scale = scale * 10
    }
    // 整数化。
    let n = Int64(x * Float64(scale) + 0.5)
    // 整数部分。
    let ip = n / scale
    // 小数部分。
    let fp = n % scale
    // 小数补前导 0。
    var frac = fp.toString()
    // 位数不够时补 0。
    while (frac.size < digits) {
        frac = "0" + frac
    }
    // 组装。
    let body = if (digits > 0) { ip.toString() + "." + frac } else { ip.toString() }
    // 补负号。
    if (neg) { "-" + body } else { body }
}

// --export-video 输入 输出 [列数] [帧率] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
func xuCmdExportVideo(args: Array<String>): Int64 {
    // 参数不足。
    if (args.size < 2) {
        xuErr("用法：--export-video 输入 输出 [列数] [帧率] [编码器] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]")
        return 2
    }
    // 组装配置。
    let cfg = XuExportConfig()
    // 输入。
    cfg.inputPath = args[0]
    // 输出。
    cfg.outputPath = args[1]
    // 列数。
    cfg.columns = xuArgInt(args, 2, 300)
    // 帧率。
    cfg.fps = xuArgInt(args, 3, 24)
    // 编码器偏好。
    let pref = xuArg(args, 4)
    cfg.encoderPref = if (pref.size > 0) { pref } else { "auto" }
    // 是否 HEVC。
    cfg.hevc = xuArg(args, 5).toAsciiLower() == "hevc"
    // 质量档。
    cfg.quality = xuArgInt(args, 6, 1)
    // 背景填充。
    cfg.fill = if (args.size > 7) { args[7] != "0" } else { true }
    // 封装格式。
    cfg.matroska = xuArg(args, 8).toAsciiLower() == "mkv"
    // 命令行默认保留音频。
    cfg.includeAudio = true
    // 找 ffmpeg。
    if (xuFindFfmpeg().size == 0) {
        xuErr("未找到 ffmpeg")
        return 4
    }
    // 取消标志（命令行不会取消，创建出来只为接口统一）。
    let control = XuExportControl()
    // 进度回调：直接打印，节流由导出模块控制。
    let progress = {
        cur: Int64, total: Int64, msg: String =>
        // 打印状态文本。
        println(msg)
    }
    // 执行导出。
    let r = xuExportVideo(cfg, progress, control)
    // 已取消。
    if (r.cancelled) {
        xuErr("已取消")
        return 4
    }
    // 失败。
    if (!r.ok) {
        xuErr("导出失败：" + r.error)
        return 4
    }
    // 成功。
    println("exported " + r.target + " encoder=" + r.encoder + " frames=" + r.frames.toString())
    // 返回 0。
    0
}

// --selftest：无人工干预的全链路自检。
func xuCmdSelftest(): Int64 {
    // 打印标题。
    println("== 徐某 ASCII 仓颉版自检开始 ==")
    // 1) 图集加载校验。
    if (xuAtlas.blob.size != 3391 || xuAtlas.order.size != 95 || xuAtlas.lookup.size != 256) {
        xuErr("[FAIL] 图集数据尺寸异常")
        return 1
    }
    // 输出结果。
    println("[ok] 图集加载 blob=3391 order=95 lookup=256")
    // 2) 渐变测试图（直接生成网格，不依赖外部素材）。
    let cols: Int64 = 120
    // 网格行数（按 640×360 比例算）。
    let rows = xuRowCount(640, 360, cols)
    // 网格缓冲。
    let grid = Array<UInt8>(cols * rows * 3, repeat: 0u8)
    // 填渐变。
    for (y in 0..rows) {
        for (x in 0..cols) {
            // 目标下标。
            let i = (y * cols + x) * 3
            // 红通道随 x 变化。
            grid[i] = UInt8(x * 255 / cols)
            // 绿通道随 y 变化。
            grid[i + 1] = UInt8(y * 255 / rows)
            // 蓝通道取平均。
            grid[i + 2] = UInt8((x * 255 / cols + y * 255 / rows) / 2)
        }
    }
    // 渲染。
    let art = xuRenderGrid(grid, cols, rows, true)
    // 尺寸校验。
    if (art.size != cols * 4 * rows * 8 * 3) {
        xuErr("[FAIL] 渲染尺寸不符")
        return 1
    }
    // 内容非空且不是单一颜色（说明真的画了字符）。
    var nonzero = false
    // 扫描前 300 个字节。
    for (i in 0..300) {
        if (art[i] != 0u8) {
            nonzero = true
            break
        }
    }
    // 全黑说明渲染失败。
    if (!nonzero) {
        xuErr("[FAIL] 渲染结果全黑")
        return 1
    }
    // 输出结果。
    println("[ok] 渲染尺寸 " + (cols * 4).toString() + "x" + (rows * 8).toString() +
            "（" + cols.toString() + " 列 × " + rows.toString() + " 行）")
    // 3) TXT 导出校验。
    let text = xuTextArtGrid(grid, cols, rows)
    // 行数必须等于行数 + 1（末尾换行）。
    let lineCount = text.split("\n").size - 1
    // 校验。
    if (text.size == 0 || lineCount != rows) {
        xuErr("[FAIL] TXT 字符画行数异常：" + lineCount.toString())
        return 1
    }
    // 输出结果。
    println("[ok] TXT 字符画 " + text.size.toString() + " 字符")
    // 4) 错误路径：长度不匹配必须返回空数组而不是崩溃。
    let bad = xuRenderGrid(Array<UInt8>(10, repeat: 0u8), 10, 5, true)
    // 校验。
    if (bad.size != 0) {
        xuErr("[FAIL] 错误路径没有返回空数组")
        return 1
    }
    // 输出结果。
    println("[ok] 错误路径返回空结果，未崩溃")
    // 5) PNG 编码校验（写到临时目录再删）。
    let pngPath = xuJoin(xuTempDir(), "xu-selftest-" + xuRandomTag() + ".png")
    // 保存。
    let pngOk = xuSavePng(pngPath, cols * 4, rows * 8, art)
    // 文件大小。
    let pngSize = if (pngOk) { xuFileSizeAtLeast(pngPath, 1000) } else { false }
    // 删除临时文件。
    xuDeleteFile(pngPath)
    // 校验。
    if (!pngOk || !pngSize) {
        xuErr("[FAIL] PNG 编码失败")
        return 1
    }
    // 输出结果。
    println("[ok] PNG 编码成功（自研 zlib 存储块）")
    // 6) ffmpeg 相关：找不到就明确说明跳过，不算失败。
    let ffmpeg = xuFindFfmpeg()
    // 缺失跳过。
    if (ffmpeg.size == 0) {
        println("[warn] 未找到 ffmpeg，跳过视频导出自检")
        println("== 自检通过（视频部分跳过） ==")
        return 0
    }
    // 输出 ffmpeg 路径。
    println("[ok] ffmpeg " + ffmpeg)
    // 临时工作目录：直接用系统临时目录，避免依赖“创建目录”接口。
    let work = xuTempDir()
    // 本次自检的随机标签，保证多个进程同时自检也不互相覆盖。
    let tag = "xu-selftest-" + xuRandomTag()
    // 测试源视频：4 秒画面 + 1 秒音频，正是原版被截断的场景。
    let src = xuJoin(work, tag + "-long.mp4")
    // 生成命令。
    let gen = xuProcRun(ffmpeg, ["-hide_banner", "-v", "error", "-y",
                                 "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10:duration=4",
                                 "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
                                 "-map", "0:v:0", "-map", "1:a:0", "-c:v", "libx264",
                                 "-pix_fmt", "yuv420p", "-c:a", "aac", src],
                        xuJoin(work, tag + "-gen.log"))
    // 生成失败。
    if (gen[0] != 0 || !xuExists(src)) {
        xuErr("[FAIL] 生成测试视频失败：" + gen[2])
        return 1
    }
    // 校验源信息。
    let srcInfo = xuProbeMedia(src)
    // 必须识别出 320 宽且有音频。
    if (srcInfo.width != 320 || !srcInfo.hasAudio) {
        xuErr("[FAIL] 测试视频信息不符：" + srcInfo.width.toString())
        return 1
    }
    // 输出结果。
    println("[ok] 生成 4 秒视频 + 1 秒音频（320x240）")
    // 导出配置：80 列、10fps、CPU 编码，保证任何机器都能跑。
    let out = xuJoin(work, tag + "-out.mp4")
    // 配置对象。
    let cfg = XuExportConfig()
    // 输入。
    cfg.inputPath = src
    // 输出。
    cfg.outputPath = out
    // 列数。
    cfg.columns = 80
    // 帧率。
    cfg.fps = 10
    // 强制 CPU，避免显卡差异影响自检结果。
    cfg.encoderPref = "cpu"
    // 低质量档，快。
    cfg.quality = 2
    // 填充背景。
    cfg.fill = true
    // 保留音频（就是要验证短音频不会截断视频）。
    cfg.includeAudio = true
    // 自检不打印每一帧进度。
    let progress = {
        cur: Int64, total: Int64, msg: String =>
        // 什么都不做。
        ()
    }
    // 第一次导出。
    let r1 = xuExportVideo(cfg, progress, XuExportControl())
    // 失败。
    if (!r1.ok) {
        xuErr("[FAIL] 导出失败：" + r1.error)
        return 1
    }
    // 探测产物时长。
    let outInfo = xuProbeMedia(out)
    // 关键断言：必须接近 4 秒（而不是音频的 1 秒）。
    let drift = if (outInfo.duration > 4.0) { outInfo.duration - 4.0 } else { 4.0 - outInfo.duration }
    // 容差 0.5 秒。
    if (drift > 0.5) {
        xuErr("[FAIL] 长视频/短音频导出被截断：" + xuFormatFloat(outInfo.duration, 2) + "s")
        return 1
    }
    // 输出结果。
    println("[ok] 长视频/短音频导出 " + xuFormatFloat(outInfo.duration, 2) + "s，" +
            r1.frames.toString() + " 帧，编码器 " + r1.encoder)
    // 第二次导出到同一路径：必须生成 _1，原文件保持不变。
    let r2 = xuExportVideo(cfg, progress, XuExportControl())
    // 失败。
    if (!r2.ok) {
        xuErr("[FAIL] 第二次导出失败：" + r2.error)
        return 1
    }
    // 原文件必须还在。
    let base = xuPathStem(out)
    // 目录。
    let dir = xuPathDir(out)
    // 期望的 _1 文件。
    let alt = xuJoin(dir, base + "_1.mp4")
    // 校验。
    if (!xuExists(out) || !xuExists(alt)) {
        xuErr("[FAIL] 同名导出没有生成 _1，或原文件被覆盖")
        return 1
    }
    // 输出结果。
    println("[ok] 同名导出自动改名为 _1，未覆盖旧文件")
    // 清理本次自检生成的临时文件。
    xuDeleteFile(src)
    xuDeleteFile(out)
    xuDeleteFile(alt)
    xuDeleteFile(xuJoin(work, tag + "-gen.log"))
    // 全部通过。
    println("== 自检全部通过 ==")
    // 返回 0。
    0
}

// 打印帮助。
func xuPrintHelp(): Unit {
    // 逐行输出用法。
    println(xuStyleName())
    println("用法：")
    println("  xu_ascii_cangjie                      打开图形界面")
    println("  --selftest                            全链路自检")
    println("  --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]")
    println("  --export-text <图片> <输出txt> [列数]")
    println("  --probe <视频>                        打印分辨率/时长/音轨")
    println("  --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]")
    println("  --ui-snapshot <图片> <输出png> [列数] 打开窗口并截图")
}

// 程序入口。
main(): Int64 {
    // 把控制台输出代码页切成 UTF-8，命令行里打印中文路径才不会乱码。
    unsafe { SetConsoleOutputCP(65001u32) }
    // 重新解析命令行：仓颉运行时的 args 会把中文按 ANSI 代码页解码，
    // 含中文路径的参数会变成非法 UTF-8，所以这里读宽字符命令行自行转换。
    let argv = xuCommandLineArgs()
    // 没有任何参数：进入图形界面。
    if (argv.size == 0) {
        // 返回 GUI 的退出码。
        return xuRunGui("")
    }
    // 第一个参数决定子命令。
    let first = argv[0]
    // 截图命令。
    if (first == "--ui-snapshot") {
        // 参数不足。
        if (argv.size < 3) {
            xuErr("用法：--ui-snapshot 输入图片 输出png [列数]")
            return 2
        }
        // 列数。
        let cols = xuArgInt(argv, 3, 300)
        // 调用 GUI 截图。
        return xuUiSnapshot(argv[1], argv[2], cols)
    }
    // 自检。
    if (first == "--selftest") {
        return xuCmdSelftest()
    }
    // 渲染。
    if (first == "--render") {
        // 把后续参数切成独立数组。
        let rest = argv[1..argv.size]
        return xuCmdRender(rest)
    }
    // 导出文本。
    if (first == "--export-text") {
        let rest = argv[1..argv.size]
        return xuCmdExportText(rest)
    }
    // 探测。
    if (first == "--probe") {
        let rest = argv[1..argv.size]
        return xuCmdProbe(rest)
    }
    // 导出视频。
    if (first == "--export-video") {
        let rest = argv[1..argv.size]
        return xuCmdExportVideo(rest)
    }
    // 帮助。
    if (first == "--help" || first == "-h") {
        xuPrintHelp()
        return 0
    }
    // 其它情况：把第一个参数当成要打开的文件，直接进 GUI。
    if (first.startsWith("-")) {
        xuErr("未知参数：" + first)
        xuPrintHelp()
        return 2
    }
    // 打开文件。
    xuRunGui(first)
}
