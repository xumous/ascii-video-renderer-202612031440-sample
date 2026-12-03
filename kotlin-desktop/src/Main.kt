package xumou.ascii

import java.awt.Rectangle
import java.awt.Robot
import java.awt.image.BufferedImage
import java.io.File
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.imageio.ImageIO
import javax.swing.SwingUtilities
import javax.swing.Timer

/**
 * 徐某 ASCII 视频渲染器（Kotlin/JVM 版）入口。
 *
 * 两种运行方式（与原版 Qt 的 main.cpp、Python 版 main.py、Java 版 Main 保持一致）：
 *   1) 双击/直接运行：打开图形界面；
 *   2) 命令行参数：无界面渲染/导出/自检，便于自动化验证。
 *
 * 支持的命令行（SPEC 第 7 节）：
 *   --selftest
 *   --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
 *   --export-text <图片> <输出txt> [列数]
 *   --probe <视频>
 *   --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
 *   --ui-snapshot <图片> <输出png> [列数]
 */
object Main {

    /**
     * 程序入口。Kotlin 的 object 里没有真正的 static main，
     * 加 @JvmStatic 后 JVM 才能把它当成标准的 `public static void main(String[])`（jar 的 Main-Class 靠它启动）。
     */
    @JvmStatic
    fun main(args: Array<String>) {
        // 执行命令行分派；>=0 表示命令行已经处理完毕，直接作为进程退出码。
        val code: Int = runCli(args)
        // 命令行模式：按结果退出。
        if (code >= 0) {
            // 立即退出，避免残留 AWT 线程让进程挂着不退。
            System.exit(code)
        }
        // 图形界面模式：把启动动作放进事件分发线程（Swing 的硬性要求）。
        SwingUtilities.invokeLater {
            // 创建主窗口。
            val win = MainWindow()
            // 显示。
            win.isVisible = true
            // 如果带了文件路径参数，直接打开。
            val path: String? = firstPathArg(args)
            // 有路径就打开。
            if (path != null) {
                // 按扩展名分派视频/图片。
                win.openAny(path)
            }
        }
    }

    /**
     * 解析并执行命令行。
     *
     * @return 进程退出码；-1 表示没有匹配到命令行模式，应进入图形界面
     */
    private fun runCli(args: Array<String>): Int {
        // 空参数一律进 GUI。
        if (args.isEmpty()) {
            // -1 表示 GUI。
            return -1
        }
        // 自检：不打开界面，直接返回退出码。
        if (args.contains("--selftest")) {
            // 执行自检。
            return cmdSelftest()
        }
        // 渲染静态图。
        if (args.contains("--render")) {
            // 取子命令后的参数并执行。
            return cmdRender(rest(args, "--render"))
        }
        // 导出 TXT。
        if (args.contains("--export-text")) {
            // 取参数并执行。
            return cmdExportText(rest(args, "--export-text"))
        }
        // 探测媒体信息。
        if (args.contains("--probe")) {
            // 取参数并执行。
            return cmdProbe(rest(args, "--probe"))
        }
        // 导出字符视频。
        if (args.contains("--export-video")) {
            // 取参数并执行。
            return cmdExportVideo(rest(args, "--export-video"))
        }
        // 界面截图：函数内部建窗口、截图、等待完成后再返回。
        if (args.contains("--ui-snapshot")) {
            // 取参数并执行。
            return cmdUiSnapshot(rest(args, "--ui-snapshot"))
        }
        // 帮助。
        if (args.contains("--help") || args.contains("-h")) {
            // 打印用法并以 0 退出。
            printUsage()
            // 成功。
            return 0
        }
        // 第一个参数不是选项，说明是“带文件路径启动 GUI”。
        if (!args[0].startsWith("-")) {
            // -1 表示进 GUI。
            return -1
        }
        // 未知选项：提示用法并返回参数错误码。
        System.err.println("未知参数：" + args[0])
        // 打印用法。
        printUsage()
        // 2 是“用法错误”的约定退出码。
        return 2
    }

    /** 取出某个子命令后面的全部参数。 */
    private fun rest(args: Array<String>, key: String): Array<String> {
        // 找到子命令位置。
        val i: Int = args.indexOf(key)
        // 找不到（理论上不会发生）就返回空数组。
        if (i < 0) {
            // 空数组。
            return emptyArray()
        }
        // 返回后面的参数切片（copyOfRange 会新建数组，安全）。
        return args.copyOfRange(i + 1, args.size)
    }

    /** 取第一个非选项参数（GUI 启动时作为待打开文件）。 */
    private fun firstPathArg(args: Array<String>): String? {
        // 逐个检查。
        for (a in args) {
            // 跳过选项和空串。
            if (a.isNotEmpty() && !a.startsWith("-")) {
                // 返回第一个路径。
                return a
            }
        }
        // 没有路径。
        return null
    }

    /** 打印命令行用法。 */
    private fun printUsage() {
        // 与 SPEC 第 7 节完全一致的参数说明。
        println("用法：")
        println("  app.jar --selftest")
        println("  app.jar --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]")
        println("  app.jar --export-text <图片> <输出txt> [列数]")
        println("  app.jar --probe <视频>")
        println(
                "  app.jar --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] " +
                        "[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]"
        )
        println("  app.jar --ui-snapshot <图片> <输出png> [列数]")
        println("不带参数直接启动图形界面。")
    }

    /** 生成 640×360 的渐变测试图（不依赖任何外部素材）。 */
    private fun gradientImage(): XuMouAsciiEngine.Image32 {
        // 宽高固定，便于自检时校验输出尺寸。
        val w = 640
        // 高度。
        val h = 360
        // RGB24 缓冲。
        val rgb = ByteArray(w * h * 3)
        // 写像素游标。
        var p = 0
        // 逐行。
        for (y in 0 until h) {
            // 逐列。
            for (x in 0 until w) {
                // 红：水平渐变。
                rgb[p] = (x * 255 / (w - 1)).toByte()
                // 绿：垂直渐变。
                rgb[p + 1] = (y * 255 / (h - 1)).toByte()
                // 蓝：水平和垂直的平均值，形成斜向渐变。
                rgb[p + 2] = (((x * 255 / (w - 1)) + (y * 255 / (h - 1))) / 2).toByte()
                // 前进 3 字节。
                p += 3
            }
        }
        // 打包成 Image32（构造器是 internal，同模块可直接用）。
        return XuMouAsciiEngine.Image32(w, h, rgb)
    }

    /** --render：把图片渲染成字符画 PNG/JPEG。 */
    private fun cmdRender(a: Array<String>): Int {
        // 至少需要输入和输出两个参数。
        if (a.size < 2) {
            // 用法错误。
            System.err.println("用法：--render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]")
            // 返回 2。
            return 2
        }
        // 输入路径。
        val src: String = a[0]
        // 输出路径。
        val dst: String = a[1]
        // 列数默认 300。
        val columns: Int = if (a.size > 2) parseOrDefault(a[2], 300) else 300
        // 格宽默认 4。
        var cellW: Int = if (a.size > 3) parseOrDefault(a[3], XuMouAsciiEngine.CELL_W) else XuMouAsciiEngine.CELL_W
        // 格高默认 8。
        var cellH: Int = if (a.size > 4) parseOrDefault(a[4], XuMouAsciiEngine.CELL_H) else XuMouAsciiEngine.CELL_H
        // 填充默认开（只有传 "0" 才关）。
        val fill: Boolean = a.size <= 5 || a[5] != "0"
        // 图集只支持 4×8 像素的字符格，其它值会破坏蒙版对齐，这里强制回落并提示。
        if (cellW != XuMouAsciiEngine.CELL_W || cellH != XuMouAsciiEngine.CELL_H) {
            // 提示用户参数被修正。
            System.err.println("提示：字符格固定 4×8 像素，已忽略传入的 " + cellW + "×" + cellH)
            // 回落默认值。
            cellW = XuMouAsciiEngine.CELL_W
            // 回落默认值。
            cellH = XuMouAsciiEngine.CELL_H
        }
        // 读图。
        val img: XuMouAsciiEngine.Image32 = XuMouAsciiEngine.loadImage(src)
        // 读失败提示。
        if (img.isEmpty()) {
            // 错误输出。
            System.err.println("无法读取图片：" + src)
            // 返回 2。
            return 2
        }
        // 渲染。
        val art: ByteArray = XuMouAsciiEngine.renderImage(img.rgb, img.width, img.height, columns, cellW, cellH, fill)
        // 渲染失败提示。
        if (art.isEmpty()) {
            // 错误输出。
            System.err.println("渲染失败：" + dst)
            // 返回 3。
            return 3
        }
        // 列数裁剪到合法范围（与渲染器内部一致）。
        val cols: Int = Math.max(XuMouAsciiEngine.MIN_COLUMNS, Math.min(XuMouAsciiEngine.MAX_COLUMNS, columns))
        // 行数由输出高度反推（渲染器保证 height = rows×cellH）。
        val rows: Int = art.size / 3 / (cols * cellW) / cellH
        // 转图片。
        val out: BufferedImage? = XuMouAsciiEngine.toBufferedImage(art, cols * cellW, rows * cellH)
        // 保存（失败或图片为空都算失败）。
        if (out == null || !XuMouAsciiEngine.saveImage(out, dst)) {
            // 保存失败提示。
            System.err.println("保存失败：" + dst)
            // 返回 3。
            return 3
        }
        // 打印结果（与 Python 版格式一致）。
        println("rendered " + dst + " " + out.width + "x" + out.height)
        // 成功。
        return 0
    }

    /** --export-text：把图片导出成 TXT 字符画。 */
    private fun cmdExportText(a: Array<String>): Int {
        // 至少输入、输出两个参数。
        if (a.size < 2) {
            // 用法错误。
            System.err.println("用法：--export-text 输入图片 输出txt [列数]")
            // 返回 2。
            return 2
        }
        // 输入路径。
        val src: String = a[0]
        // 输出路径。
        val dst: String = a[1]
        // 列数默认 300。
        val columns: Int = if (a.size > 2) parseOrDefault(a[2], 300) else 300
        // 读图。
        val img: XuMouAsciiEngine.Image32 = XuMouAsciiEngine.loadImage(src)
        // 读失败提示。
        if (img.isEmpty()) {
            // 错误输出。
            System.err.println("无法读取图片：" + src)
            // 返回 2。
            return 2
        }
        // 生成文本。
        val text: String = XuMouAsciiEngine.textOfImage(
                img.rgb, img.width, img.height, columns, XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H
        )
        // 生成失败提示。
        if (text.isEmpty()) {
            // 错误输出。
            System.err.println("生成字符文本失败")
            // 返回 3。
            return 3
        }
        try {
            // 统一 UTF-8 写入（跨平台打开都不乱码）。
            Files.write(File(dst).toPath(), text.toByteArray(StandardCharsets.UTF_8))
        } catch (e: Exception) {
            // 写失败提示。
            System.err.println("导出 TXT 失败：" + e.message)
            // 返回 3。
            return 3
        }
        // 打印结果（字符数与 Python 版一致）。
        println("exported " + dst + " (" + text.length + " chars)")
        // 成功。
        return 0
    }

    /** --probe：打印视频分辨率/时长/是否有音频。 */
    private fun cmdProbe(a: Array<String>): Int {
        // 需要一个参数。
        if (a.isEmpty()) {
            // 用法错误。
            System.err.println("用法：--probe 输入视频")
            // 返回 2。
            return 2
        }
        // 探测。
        val info: MediaInfo = FFmpegTools.probeMedia(a[0])
        // 读不到分辨率说明失败。
        if (!info.isValid()) {
            // 错误输出。
            System.err.println("读取视频信息失败：" + info.error)
            // 返回 5（与 Python 版一致的约定）。
            return 5
        }
        // 打印格式化信息（MediaInfo.toString 已按固定格式拼好）。
        println(info.toString())
        // 成功。
        return 0
    }

    /** --export-video：命令行导出字符视频（进度直接打印）。 */
    private fun cmdExportVideo(a: Array<String>): Int {
        // 至少输入、输出两个参数。
        if (a.size < 2) {
            // 用法错误。
            System.err.println(
                    "用法：--export-video 输入 输出 [列数] [帧率] [auto|cpu|nvenc|qsv|amf] " +
                            "[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]"
            )
            // 返回 2。
            return 2
        }
        // 组装配置。
        val cfg = VideoExporter.Config()
        // 输入。
        cfg.inputPath = a[0]
        // 输出。
        cfg.outputPath = a[1]
        // 列数（默认 300）。
        cfg.columns = if (a.size > 2) parseOrDefault(a[2], 300) else 300
        // 帧率（默认 24）。
        cfg.fps = if (a.size > 3) parseOrDefault(a[3], 24) else 24
        // 编码器偏好（默认 auto）。
        cfg.encoderPreference = if (a.size > 4) a[4] else "auto"
        // 编码格式：hevc 才算 HEVC（忽略大小写）。
        cfg.hevc = a.size > 5 && "hevc".equals(a[5], ignoreCase = true)
        // 质量（默认 1）。
        cfg.quality = if (a.size > 6) parseOrDefault(a[6], 1) else 1
        // 背景填充（只有传 "0" 才关）。
        cfg.fillBackground = a.size <= 7 || a[7] != "0"
        // 封装格式：mkv 才算 MKV。
        cfg.matroska = a.size > 8 && "mkv".equals(a[8], ignoreCase = true)
        // 命令行默认保留音频。
        cfg.includeAudio = true
        // 没有 ffmpeg 直接失败。
        if (FFmpegTools.findFFmpeg().isEmpty()) {
            // 错误输出。
            System.err.println("未找到 ffmpeg")
            // 返回 4。
            return 4
        }
        try {
            // 执行导出；进度直接打印到控制台。
            val result: VideoExporter.Result = VideoExporter.export(
                    cfg, { _, _, msg -> println(msg) }, AtomicBoolean(false)
            )
            // 打印结果（用真正落盘的路径，同名时会带 _1 序号）。
            println(
                    "exported " + result.target.absolutePath + " encoder=" + result.encoder + " frames=" + result.frames
            )
            // 成功。
            return 0
        } catch (e: Exception) {
            // 失败原因完整打印，便于排错。
            System.err.println("导出失败：" + e.message)
            // 返回 4。
            return 4
        }
    }

    /** --ui-snapshot：打开真实窗口、载入图片、截图保存（用于核对界面）。 */
    private fun cmdUiSnapshot(a: Array<String>): Int {
        // 至少输入、输出两个参数。
        if (a.size < 2) {
            // 用法错误。
            System.err.println("用法：--ui-snapshot 输入图片 输出png [列数]")
            // 返回 2（参数错误）。
            return 2
        }
        // 列数参数（可选）。
        val columns: Int = if (a.size > 2) parseOrDefault(a[2], 300) else 300
        // 用倒计数栅栏等截图完成：主线程（不是 EDT）可以安全阻塞等待。
        val done = CountDownLatch(1)
        // 必须在事件分发线程里建窗口。
        SwingUtilities.invokeLater {
            // 主窗口。
            val win = MainWindow()
            // 固定尺寸，截图结果稳定。
            win.size = java.awt.Dimension(1500, 900)
            // 放到左上角，避免被其它窗口遮挡。
            win.setLocation(20, 20)
            // 置顶，保证截图抓到的是本窗口。
            win.isAlwaysOnTop = true
            // 显示窗口。
            win.isVisible = true
            // 打开图片并按指定列数渲染。
            win.openAny(File(a[0]).absolutePath)
            // 应用列数。
            win.setColumns(columns)
            // 回到最前。
            win.toFront()
            // 延迟 1.5 秒等界面完成绘制与渲染（Timer 只触发一次）。
            val timer = Timer(1500) { _ ->
                try {
                    // 窗口在屏幕上的矩形。
                    val r = Rectangle(win.bounds)
                    // 屏幕截图。
                    val shot: BufferedImage = Robot().createScreenCapture(r)
                    // 保存 PNG。
                    ImageIO.write(shot, "png", File(a[1]))
                    // 打印结果。
                    println("snapshot " + a[1] + " " + r.width + "x" + r.height)
                } catch (ex: Exception) {
                    // 截图失败也要给出原因（例如会话被锁屏时只能截到桌面）。
                    System.err.println("截图失败：" + ex.message)
                }
                // 关闭窗口。
                win.dispose()
                // 通知主线程可以退出。
                done.countDown()
            }
            // 只触发一次。
            timer.isRepeats = false
            // 开始计时。
            timer.start()
        }
        try {
            // 最多等 60 秒，避免异常情况下永远挂住。
            done.await(60, TimeUnit.SECONDS)
        } catch (ie: InterruptedException) {
            // 恢复中断标记。
            Thread.currentThread().interrupt()
        }
        // 成功。
        return 0
    }

    /** 解析整数，失败返回默认值（命令行参数容错）。 */
    private fun parseOrDefault(text: String, def: Int): Int {
        try {
            // 去掉空格再解析。
            return text.trim().toInt()
        } catch (e: Exception) {
            // 非法输入用默认值，避免整个命令挂掉。
            return def
        }
    }

    // ------------------------------------------------------------------
    // 自检
    // ------------------------------------------------------------------

    /** --selftest：无界面全链路自检（渲染 / TXT / 错误路径 / 长视频导出 / 防覆盖）。 */
    private fun cmdSelftest(): Int {
        // 打印标题。
        println("== 徐某 ASCII 自检开始 ==")
        try {
            // 1) 图集加载 + 渲染：用合成渐变图，完全不依赖外部素材。
            val img: XuMouAsciiEngine.Image32 = gradientImage()
            // 期望行数（按公式算）。
            val rows: Int = XuMouAsciiEngine.rowCount(
                    img.width, img.height, 120, XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H
            )
            // 渲染。
            val art: ByteArray = XuMouAsciiEngine.renderImage(
                    img.rgb, img.width, img.height, 120,
                    XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H, true
            )
            // 期望字节数（宽×高×3，用 Long 防止乘法溢出）。
            val want: Long = (120 * XuMouAsciiEngine.CELL_W).toLong() * (rows * XuMouAsciiEngine.CELL_H) * 3L
            // 尺寸必须完全符合公式。
            check(art.size.toLong() == want, "渲染尺寸不符：得到 " + art.size + " 字节，期望 " + want)
            // 打印成功信息。
            println(
                    "[ok] 渲染尺寸 " + (120 * XuMouAsciiEngine.CELL_W) + "x" +
                            (rows * XuMouAsciiEngine.CELL_H) + "（120 列 × " + rows + " 行）"
            )
            // 2) TXT 字符画：行数与行数公式一致，且内容非空。
            val text: String = XuMouAsciiEngine.textOfImage(
                    img.rgb, img.width, img.height, 80, XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H
            )
            // 期望行数。
            val textRows: Int = XuMouAsciiEngine.rowCount(
                    img.width, img.height, 80, XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H
            )
            // 统计换行数（每个字符行的结尾都有一个 \n）。
            val lines: Long = text.count { it == '\n' }.toLong()
            // 校验行数。
            check(lines == textRows.toLong(), "TXT 行数不符：得到 " + lines + "，期望 " + textRows)
            // 校验非空。
            check(text.isNotEmpty(), "TXT 内容为空")
            // 打印成功信息。
            println("[ok] TXT 字符画 " + text.length + " 字符")
            // 3) 错误路径：不存在的文件必须安全返回空图，而不是抛异常。
            val missing: XuMouAsciiEngine.Image32 = XuMouAsciiEngine.loadImage(
                    File(System.getProperty("java.io.tmpdir"), "xu-not-exist-12345.png").absolutePath
            )
            // 必须是空图。
            check(missing.isEmpty(), "错误路径没有返回空图")
            // 空图渲染也必须安全返回空数组。
            check(
                    XuMouAsciiEngine.renderImage(
                            missing.rgb, missing.width, missing.height, 100,
                            XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H, true
                    ).isEmpty(),
                    "空图渲染应返回空结果"
            )
            // 打印成功信息。
            println("[ok] 错误路径（不存在文件）安全返回空结果")
            // 4) PNG 往返：写盘再读回，校验尺寸一致（验证 ImageIO 保存链路）。
            val outImg: BufferedImage? = XuMouAsciiEngine.toBufferedImage(
                    art, 120 * XuMouAsciiEngine.CELL_W, rows * XuMouAsciiEngine.CELL_H
            )
            // 转换失败说明渲染链路有问题。
            check(outImg != null, "字符画转图片失败")
            // 临时目录（结束后不删，便于出问题时排查；系统临时目录会自行回收）。
            val tmpDir: File = Files.createTempDirectory("xu-selftest-").toFile()
            // 临时 PNG 路径。
            val roundPng = File(tmpDir, "round.png")
            // 保存。
            check(XuMouAsciiEngine.saveImage(outImg, roundPng.absolutePath), "PNG 保存失败")
            // 读回。
            val back: XuMouAsciiEngine.Image32 = XuMouAsciiEngine.loadImage(roundPng.absolutePath)
            // 尺寸必须一致。
            check(
                    back.width == outImg!!.width && back.height == outImg.height,
                    "PNG 往返尺寸不一致"
            )
            // 打印成功信息。
            println("[ok] PNG 往返 " + back.width + "x" + back.height)
            // 5) 长视频修复验证：造 4 秒视频 + 1 秒音频，导出后必须约 4 秒。
            val ffmpeg: String = FFmpegTools.findFFmpeg()
            // 没有 ffmpeg 就跳过导出部分（不判失败，便于纯源码环境自检）。
            if (ffmpeg.isEmpty()) {
                // 给出警告。
                println("[warn] 未找到 ffmpeg，跳过导出与防覆盖自检")
                // 打印总结。
                println("== 自检全部通过（部分跳过） ==")
                // 成功。
                return 0
            }
            // 源视频路径。
            val src = File(tmpDir, "long.mp4")
            // 用 lavfi 合成：4 秒视频 + 1 秒音频（音频明显短于视频，正是原版被截断的场景）。
            val gen = listOf(
                    ffmpeg, "-hide_banner", "-nostdin", "-v", "error", "-y",
                    "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10:duration=4",
                    "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
                    "-map", "0:v:0", "-map", "1:a:0", "-c:v", "libx264", "-pix_fmt", "yuv420p",
                    "-c:a", "aac", src.absolutePath
            )
            // 生成测试视频。
            val genRes = FFmpegTools.run(gen, 120000L)
            // 生成失败就跳过（例如 ffmpeg 精简版没有 libx264）。
            if (genRes.code != 0 || !src.isFile) {
                // 给出警告与原因。
                println("[warn] 生成测试视频失败，跳过导出自检：" + genRes.stderr().trim())
                // 打印总结。
                println("== 自检全部通过（部分跳过） ==")
                // 成功。
                return 0
            }
            // 探测源视频。
            val info: MediaInfo = FFmpegTools.probeMedia(src.absolutePath)
            // 分辨率与音轨必须符合预期。
            check(info.width == 320 && info.hasAudio, "测试视频信息异常：" + info)
            // 输出路径。
            val out = File(tmpDir, "out.mp4")
            // 导出配置：80 列、10fps、小体积、仅 CPU（保证任何机器都能跑）。
            val cfg = VideoExporter.Config()
            // 输入。
            cfg.inputPath = src.absolutePath
            // 输出。
            cfg.outputPath = out.absolutePath
            // 列数。
            cfg.columns = 80
            // 帧率与源一致，避免帧数换算误差。
            cfg.fps = 10
            // 小体积档，编码更快。
            cfg.quality = 2
            // 只测 CPU 编码器，排除显卡环境影响。
            cfg.encoderPreference = "cpu"
            // 保留音频（这是关键：短音轨不能把视频截断）。
            cfg.includeAudio = true
            // 执行导出（自检不刷屏，进度回调什么都不做）。
            val result: VideoExporter.Result = VideoExporter.export(cfg, { _, _, _ -> }, AtomicBoolean(false))
            // 探测产物。
            val produced: MediaInfo = FFmpegTools.probeMedia(out.absolutePath)
            // 关键断言：时长必须接近视频的 4 秒，而不是音频的 1 秒。
            check(
                    Math.abs(produced.duration - 4.0) < 0.5,
                    "长视频导出被截断：产物 " + produced.duration + " 秒，应为约 4.0 秒"
            )
            // 打印成功信息。
            println(
                    "[ok] 长视频/短音频导出 " + String.format(Locale.ROOT, "%.2f", produced.duration) +
                            "s，" + result.frames + " 帧，编码器 " + result.encoder
            )
            // 6) 防覆盖：同名再导一次，必须生成 _1 文件且原文件保持不变。
            val second: VideoExporter.Result = VideoExporter.export(cfg, { _, _, _ -> }, AtomicBoolean(false))
            // 原文件必须还在。
            check(out.isFile, "原输出文件被覆盖或删除")
            // 期望的 _1 文件。
            val numbered = File(tmpDir, "out_1.mp4")
            // 必须存在。
            check(numbered.isFile, "同名导出没有生成 out_1.mp4（防覆盖失效）")
            // 打印成功信息。
            println("[ok] 同名导出自动改名为 _1（" + second.frames + " 帧），未覆盖旧文件")
            // 全部通过。
            println("== 自检全部通过 ==")
            // 退出码 0。
            return 0
        } catch (t: Throwable) {
            // 任何断言失败或异常都打印原因。
            System.err.println("[fail] " + t.message)
            // 返回失败码。
            return 1
        }
    }

    /** 断言辅助：条件不成立时抛异常，由自检统一捕获并打印。 */
    private fun check(condition: Boolean, message: String) {
        // 条件不成立直接抛。
        if (!condition) {
            // 用 IllegalStateException 表示自检失败。
            throw IllegalStateException(message)
        }
    }
}
