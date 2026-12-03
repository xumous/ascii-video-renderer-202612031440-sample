package xumou.ascii

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.Locale
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 徐某字符视频导出器（Kotlin 版），核心是“解码进程 → 本程序渲染 → 编码进程”的流式管道。
 *
 * 为什么必须这样写（对应 SPEC 第 3 节的长视频 bug 修复）：
 *   1. 音频用 -af apad（无限补静音）再配 -shortest，让输出长度由“视频帧”决定，
 *      而不是由较短的音轨决定 —— 这是原版长视频被砍断的直接原因；
 *   2. 全部帧写进同目录的临时文件，成功后才原子改名；目标同名自动追加 _1/_2…，绝不覆盖；
 *   3. 逐帧计数（Long，64 位），解码结束后校验“实际帧数 ≥ 期望帧数×0.98”，
 *      不足就删临时文件并报“导出中断”，绝不报告“已完成”；
 *   4. 导出完再用 ffprobe 读一次产物时长，与 帧数/帧率 比对（容差 1.5% 或 0.5 秒）；
 *   5. 逐帧流式处理，不缓存整段视频，长视频也不会把内存撑爆；
 *   6. 只在 stdin 阻塞写入形成背压，捕获管道断开；异常立即杀掉两个子进程并清理临时文件。
 *
 * Kotlin 没有受检异常，调用方用 try/catch 处理 ExportException / CancelledException 即可。
 */
object VideoExporter {

    /** 导出进度回调：current/total 单位是帧，message 是给用户看的中文提示。 */
    fun interface Progress {
        /** 报告一次进度（可能在后台线程被调用，界面实现需自行切回 UI 线程）。 */
        fun report(current: Long, total: Long, message: String)
    }

    /** 导出失败（含长视频截断校验失败），message 直接展示给用户。 */
    class ExportException(message: String) : Exception(message)

    /** 用户主动取消导出。 */
    class CancelledException : Exception("已取消导出")

    /** 导出成功的结果：用了哪个编码器、一共写了多少帧、最终落盘路径（可能加了 _1 后缀）。 */
    class Result internal constructor(
            /** 实际使用的编码器名（如 libx264 / h264_nvenc）。 */
            val encoder: String,
            /** 实际写入的帧数（64 位，长视频不溢出）。 */
            val frames: Long,
            /** 真正保存的文件（同名时已自动加 _1/_2…，因此可能与用户输入的路径不同）。 */
            val target: File
    )

    /** 导出参数，字段与原版 AsciiExportConfig 一一对应。 */
    class Config {
        /** 输入视频路径。 */
        var inputPath: String = ""

        /** 用户期望的输出路径（真正落盘时会自动避免重名）。 */
        var outputPath: String = ""

        /** 字符列数（10~800）。 */
        var columns: Int = 300

        /** 输出帧率（1~60）。 */
        var fps: Int = 24

        /** 编码器偏好：auto / cpu / nvenc / qsv / amf。 */
        var encoderPreference: String = "auto"

        /** true = HEVC(H.265)，false = H.264。 */
        var hevc: Boolean = false

        /** 质量档位 0=高质量、1=标准、2=小体积。 */
        var quality: Int = 1

        /** 是否做背景颜色填充。 */
        var fillBackground: Boolean = true

        /** true = MKV 封装，false = MP4。 */
        var matroska: Boolean = false

        /** 是否保留原视频声音（源文件没有音轨时自动忽略）。 */
        var includeAudio: Boolean = true
    }

    /**
     * 执行导出。成功返回结果；失败抛 ExportException；用户取消抛 CancelledException。
     */
    fun export(cfg: Config, progress: Progress, cancel: AtomicBoolean?): Result {
        // 参数基本校验：输入必须是真实存在的文件。
        if (cfg.inputPath.isEmpty() || !File(cfg.inputPath).isFile) {
            // 提示用户重新选择输入。
            throw ExportException("输入视频不存在：" + cfg.inputPath)
        }
        // 输出路径不能为空。
        if (cfg.outputPath.trim().isEmpty()) {
            // 空路径无法导出。
            throw ExportException("输出文件路径为空")
        }
        // 输入文件对象（绝对路径）。
        val inFile = File(cfg.inputPath).absoluteFile
        // 输出文件对象（绝对路径）。
        val outAbs = File(cfg.outputPath.trim()).absoluteFile
        // 输出不能覆盖输入本身（否则会把源视频文件写坏）。
        if (inFile == outAbs) {
            // 明确提示换名字。
            throw ExportException("输出文件不能与原视频相同")
        }
        // 定位 ffmpeg。
        val ffmpeg: String = FFmpegTools.findFFmpeg()
        // 没有 ffmpeg 无法编码。
        if (ffmpeg.isEmpty()) {
            // 提示随包缺失或手动指定。
            throw ExportException("未找到 ffmpeg，无法导出视频")
        }
        // 读源视频信息（分辨率、时长、是否有音轨）。
        val info: MediaInfo = FFmpegTools.probeMedia(cfg.inputPath)
        // 读不到分辨率就没法算字符行数。
        if (!info.isValid()) {
            // 把内部错误原因带给用户。
            throw ExportException("无法读取视频信息：" + info.error)
        }
        // 列数裁剪到合法范围，避免 0 列或超大列。
        val columns: Int = Math.max(XuMouAsciiEngine.MIN_COLUMNS, Math.min(XuMouAsciiEngine.MAX_COLUMNS, cfg.columns))
        // 行数按 4×8 字符格换算，保持画面比例。
        val rows: Int = XuMouAsciiEngine.rowCount(
                info.width, info.height, columns, XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H
        )
        // 字符画位图宽度。
        val width: Int = columns * XuMouAsciiEngine.CELL_W
        // 字符画位图高度。
        val height: Int = rows * XuMouAsciiEngine.CELL_H
        // 帧率至少 1。
        val fps: Int = Math.max(1, cfg.fps)
        // 期望帧数 = 时长 × 帧率；时长未知时为 0，跳过比例校验。用 Long 防长视频溢出。
        val expected: Long = if (info.duration > 0) Math.round(info.duration * fps) else 0L
        // 每帧原始字节数（解码器给的是“列×行”RGB24）。
        val frameBytes: Int = columns * rows * 3
        // 只有源文件真的有音轨、且用户勾选时才保留音频。
        val withAudio: Boolean = cfg.includeAudio && info.hasAudio
        // 输出目录（必须已存在，不自动创建，避免路径写错时在意外位置生成文件）。
        val outDir: File? = outAbs.parentFile
        // 目录不存在直接报错。
        if (outDir == null || !outDir.isDirectory) {
            // 提示用户先建目录。
            throw ExportException("输出目录不存在：" + outDir)
        }
        // 封装扩展名。
        val ext: String = if (cfg.matroska) "mkv" else "mp4"
        // 目标文件名（不含扩展名），用于生成临时文件名。
        var baseName: String = outAbs.name
        // 找到最后一个点，去掉扩展名。
        val dot: Int = baseName.lastIndexOf('.')
        // 有点且不在开头才截断。
        if (dot > 0) {
            // 只保留主文件名。
            baseName = baseName.substring(0, dot)
        }
        // 随机码：纳秒时间戳 + 进程号，几乎不可能重复，避免并发导出互相覆盖。
        val token: String = java.lang.Long.toHexString(System.nanoTime()) + ProcessHandle.current().pid().toString()
        // 临时文件与目标同目录：保证最后改名是同盘原子操作（跨盘 rename 会退化成复制）。
        val temp = File(outDir, "." + baseName + "-ascii-" + token + "." + ext)
        // 解码日志放系统临时目录，出错时能看 ffmpeg 的原始报错。
        val decLog = File(System.getProperty("java.io.tmpdir", "."), "xu-decode-" + token + ".log")
        // 编码日志同理。
        val encLog = File(System.getProperty("java.io.tmpdir", "."), "xu-encode-" + token + ".log")
        // 解码命令只准备一次：把源视频按目标 fps 缩到“列×行”，输出 RGB24 裸帧。
        val decoderCmd = listOf(
                ffmpeg, "-hide_banner", "-nostdin", "-v", "error",
                "-i", inFile.absolutePath,
                "-map", "0:v:0", "-an",
                "-vf", "scale=" + columns + ":" + rows + ":flags=lanczos,fps=" + fps,
                "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"
        )
        // 失败原因收集：所有编码器都挂掉时一次性告诉用户。
        val failures = ArrayList<String>()
        // 按“显卡优先、CPU 兜底”的顺序逐个尝试。
        for (encoder in FFmpegTools.encoderCandidates(cfg.encoderPreference, cfg.hevc)) {
            // 每个编码器开始前检查一次取消。
            if (cancel != null && cancel.get()) {
                // 取消就抛专门的异常，界面提示“已取消”。
                throw CancelledException()
            }
            // 告诉用户正在检测哪个编码器。
            progress.report(0L, Math.max(1L, expected), "正在检测编码器 " + encoder + "（GPU 失败自动回退 CPU）")
            // 实测编码器是否可用，不可用就换下一个。
            if (!FFmpegTools.probeEncoder(ffmpeg, encoder, width, height)) {
                // 记录不可用原因。
                failures.add(encoder + " 不可用")
                // 尝试下一个候选。
                continue
            }
            // 本轮的编码器进程句柄（用于异常清理）。
            var decoder: Process? = null
            // 本轮的编码进程句柄。
            var encoderProc: Process? = null
            // 已写帧数，64 位。
            var frames = 0L
            try {
                // 提示开始导出。
                progress.report(0L, Math.max(1L, expected), "使用 " + encoder + " 导出")
                // 启动解码进程，stderr 落盘（长视频几小时，接管道会塞满卡死）。
                val decPb = ProcessBuilder(decoderCmd)
                // 错误流写入日志文件。
                decPb.redirectError(decLog)
                // 启动。
                decoder = decPb.start()
                // 启动编码进程；命令行里已带上真实编码器与对应质量参数。
                val encPb = ProcessBuilder(
                        encoderCommand(ffmpeg, cfg, encoder, width, height, fps, withAudio, inFile, temp)
                )
                // 编码器自己的标准输出没用，直接丢弃，防止占内存。
                encPb.redirectOutput(ProcessBuilder.Redirect.DISCARD)
                // 错误流写日志。
                encPb.redirectError(encLog)
                // 启动。
                encoderProc = encPb.start()
                // 解码器标准输出 = 裸帧流。
                val decOut: InputStream = decoder.inputStream
                // 编码器标准输入 = 我们写字符画帧的入口（阻塞写形成背压）。
                val encIn: OutputStream = encoderProc.outputStream
                // 复用的单帧缓冲，避免每帧 new 一次（长视频会产生百万级分配）。
                val buf = ByteArray(frameBytes)
                // 上次上报进度的时间戳，用于节流（0.4 秒一次）。
                var lastReport = 0L
                // 主循环：读一帧 → 渲染 → 写一帧。
                while (true) {
                    // 每帧都检查取消，保证点“取消”能立刻响应。
                    if (cancel != null && cancel.get()) {
                        // 抛异常统一走清理逻辑。
                        throw CancelledException()
                    }
                    // readNBytes 会一直阻塞，直到凑满一帧或解码器 EOF（返回更少字节）。
                    val got: Int = decOut.readNBytes(buf, 0, frameBytes)
                    // 不足一帧说明解码结束（或管道断开），退出主循环。
                    if (got < frameBytes) {
                        // 跳出循环，进入收尾校验。
                        break
                    }
                    // 编码器先退出通常意味着参数错/磁盘满，必须立刻报错而不是继续白跑。
                    if (!encoderProc.isAlive) {
                        // 带上日志尾部，用户能看懂。
                        throw ExportException("编码器提前退出：" + tail(encLog))
                    }
                    // 把“列×行”网格渲染成字符画位图（RGB24）。
                    val art: ByteArray = XuMouAsciiEngine.renderGrid(buf, columns, rows, cfg.fillBackground)
                    // 渲染失败（尺寸异常）说明上游算错，直接报错更利于排查。
                    if (art.isEmpty()) {
                        // 绝不写入 0 字节造成编码器卡死。
                        throw ExportException("字符画渲染失败（网格尺寸异常）")
                    }
                    try {
                        // 阻塞写入：管道满时自动等待编码器消费，形成背压。
                        encIn.write(art)
                        // 每 8 帧刷新一次，兼顾吞吐与进度实时性（(frames and 7) == 0 等价于 frames % 8 == 0）。
                        if ((frames and 7L) == 0L) {
                            // 刷新缓冲。
                            encIn.flush()
                        }
                    } catch (e: IOException) {
                        // BrokenPipe 等写入失败：编码器已经死了，带上日志尾部报错。
                        throw ExportException("写入编码器失败：" + tail(encLog))
                    }
                    // 帧数自增（64 位，几百万帧也不会溢出）。
                    frames++
                    // 取当前时间用于进度节流。
                    val now: Long = System.currentTimeMillis()
                    // 每 0.4 秒上报一次，避免把界面刷新压垮。
                    if (now - lastReport > 400L) {
                        // 记录上报时刻。
                        lastReport = now
                        // 上报已写帧数 / 期望帧数。
                        progress.report(
                                frames, Math.max(1L, expected),
                                "正在渲染第 " + frames + " / " + (if (expected > 0) expected else "?") + " 帧"
                        )
                    }
                }
                // 1) 解码器必须正常退出，非 0 说明解码失败（坏帧、磁盘问题等）。
                val decRc: Int = decoder.waitFor()
                // 非 0 立即报错，绝不把残缺结果当成功。
                if (decRc != 0) {
                    // 带上解码日志尾部。
                    throw ExportException("视频解码失败：" + tail(decLog))
                }
                // 2) 帧数校验：长视频被截断的核心防线。
                if (expected > 0 && frames < (expected * 0.98).toLong()) {
                    // 明确告诉用户“没导完”，而不是“已完成”。
                    throw ExportException(
                            "导出中断：只得到 " + frames + " 帧，期望约 " + expected + " 帧（视频未导出完整）"
                    )
                }
                // 一帧都没有说明解码器根本没输出。
                if (frames <= 0) {
                    // 报错而不是生成 0 字节文件。
                    throw ExportException("解码器没有输出任何视频帧")
                }
                // 3) 关闭编码器 stdin，通知它没有更多帧了，触发冲洗收尾（写 mp4 索引）。
                try {
                    // 关闭输入流。
                    encIn.close()
                } catch (ignored: IOException) {
                    // 已经断开就无需处理，下面的 waitFor 会给结论。
                }
                // 等待编码器收尾，长视频最多等 30 分钟。
                val finished: Boolean = encoderProc.waitFor(1800, TimeUnit.SECONDS)
                // 超时说明编码器卡死。
                if (!finished) {
                    // 报错并交给清理逻辑。
                    throw ExportException("视频编码超时（30 分钟未完成）")
                }
                // 编码器退出码非 0 视为失败。
                if (encoderProc.exitValue() != 0) {
                    // 带上编码日志尾部。
                    throw ExportException("视频编码失败：" + tail(encLog))
                }
                // 产物不存在或小得离谱，说明没真正写出来。
                if (!temp.isFile || temp.length() < 1024L) {
                    // 报错，绝不提示“已完成”。
                    throw ExportException("编码器没有生成有效的输出文件")
                }
                // 4) 二次探测产物时长，与“帧数/帧率”比对（容差 max(0.5 秒, 1.5%)）。
                val produced: MediaInfo = FFmpegTools.probeMedia(temp.absolutePath)
                // 应有时长。
                val want: Double = frames / fps.toDouble()
                // 允差：至少 0.5 秒，长视频按 1.5% 放宽，避免关键帧对齐造成误报。
                val tolerance: Double = Math.max(0.5, want * 0.015)
                // 时长明显不符说明封装层丢了数据，判失败。
                if (produced.duration > 0 && Math.abs(produced.duration - want) > tolerance) {
                    // 带上两个数值便于定位。
                    throw ExportException(
                            String.format(
                                    Locale.ROOT, "导出结果时长异常：%.2f 秒，应为 %.2f 秒", produced.duration, want
                            )
                    )
                }
                // 5) 目标重名时自动加 _1/_2…（绝不覆盖已有文件）。
                val target: File = uniqueOutput(outAbs)
                // 原子改名：成功后临时文件消失，用户目录里只出现最终文件。
                moveAtomically(temp, target)
                // 成功后清理日志。
                cleanupFiles(decLog, encLog)
                // 上报完成（total 用实际帧数，进度条走满）。
                progress.report(frames, Math.max(1L, frames), "导出完成，共 " + frames + " 帧")
                // 返回编码器与实际帧数（target 让界面显示真正落盘的文件名）。
                return Result(encoder, frames, target)
            } catch (ce: CancelledException) {
                // 取消：杀掉两个子进程、删临时文件，不留半成品。
                kill(decoder)
                // 编码器也要杀。
                kill(encoderProc)
                // 清理临时文件与日志。
                cleanupFiles(temp, decLog, encLog)
                // 把取消继续抛给界面。
                throw ce
            } catch (ee: ExportException) {
                // 失败：同样要杀掉进程、删临时文件。
                kill(decoder)
                // 编码器也要杀。
                kill(encoderProc)
                // 清理残留。
                cleanupFiles(temp, decLog, encLog)
                // 记录失败原因。
                failures.add(encoder + " 失败：" + ee.message)
                // “导出中断/时长异常”说明是内容完整性问题，换编码器也没用，直接抛给用户。
                val msg: String = ee.message ?: ""
                // 判定是否为不可重试的错误。
                if (msg.contains("导出中断") || msg.contains("时长异常")) {
                    // 直接抛出，保留真实原因。
                    throw ee
                }
            } catch (ioe: IOException) {
                // IO 异常（磁盘满、管道断开）按本轮失败处理。
                kill(decoder)
                // 编码器也要杀。
                kill(encoderProc)
                // 清理残留。
                cleanupFiles(temp, decLog, encLog)
                // 记录原因。
                failures.add(encoder + " 异常：" + ioe.message)
            } catch (ie: InterruptedException) {
                // 线程被中断视为取消，补充中断标记后抛取消。
                Thread.currentThread().interrupt()
                // 杀掉进程。
                kill(decoder)
                // 编码器也要杀。
                kill(encoderProc)
                // 清理残留。
                cleanupFiles(temp, decLog, encLog)
                // 抛取消。
                throw CancelledException()
            } finally {
                // 无论成功失败都确保子进程被回收（成功路径下 waitFor 已完成，这里是幂等的）。
                kill(decoder)
                // 编码器同理。
                kill(encoderProc)
            }
        }
        // 走到这里说明所有候选编码器都失败。
        cleanupFiles(temp, decLog, encLog)
        // 把所有失败原因拼起来一次性给用户。
        throw ExportException("所有编码器均失败：\n" + failures.joinToString("\n"))
    }

    /** 组装编码器命令行（参数语义与原版 / Python 版完全一致）。 */
    private fun encoderCommand(
            ffmpeg: String, cfg: Config, encoder: String, width: Int, height: Int,
            fps: Int, withAudio: Boolean, inFile: File, temp: File
    ): List<String> {
        // 用 ArrayList 逐段拼接，便于条件添加。
        val cmd = ArrayList<String>()
        // ffmpeg 可执行文件。
        cmd.add(ffmpeg)
        // 少打印 banner，日志更干净。
        cmd.add("-hide_banner")
        // 只要错误信息。
        cmd.add("-v")
        // 错误级别。
        cmd.add("error")
        // 临时文件允许覆盖（文件名带随机码，实际不会重名）。
        cmd.add("-y")
        // 第一路输入：来自 stdin 的裸视频帧。
        cmd.add("-f")
        // 原始像素格式。
        cmd.add("rawvideo")
        // RGB24 三通道交织。
        cmd.add("-pix_fmt")
        // 像素格式值。
        cmd.add("rgb24")
        // 帧尺寸 = 字符画位图尺寸。
        cmd.add("-s")
        // 宽×高。
        cmd.add(width.toString() + "x" + height)
        // 输入帧率。
        cmd.add("-r")
        // 帧率值。
        cmd.add(fps.toString())
        // 输入来自管道。
        cmd.add("-i")
        // 标准输入。
        cmd.add("pipe:0")
        // 需要音频时再挂第二路输入（原视频）。
        if (withAudio) {
            // 第二个输入：原视频（取音轨）。
            cmd.add("-i")
            // 源视频绝对路径。
            cmd.add(inFile.absolutePath)
            // 视频取第一路（管道里的字符画帧）。
            cmd.add("-map")
            // 0:v:0 表示第一个输入的视频流。
            cmd.add("0:v:0")
            // 音频取第二路。
            cmd.add("-map")
            // 1:a:0? 结尾的问号表示“可选流”：源视频没声音时不会让 ffmpeg 失败。
            cmd.add("1:a:0?")
            // AAC 音频编码。
            cmd.add("-c:a")
            // 编码器名。
            cmd.add("aac")
            // 音频码率。
            cmd.add("-b:a")
            // 192kbps 足够清晰。
            cmd.add("192k")
            // apad：音频不够长就无限补静音，避免短音轨把视频截断。
            cmd.add("-af")
            // 补静音滤镜。
            cmd.add("apad")
            // -shortest：配合 apad，此时“最短”的是视频，输出长度由视频决定。
            cmd.add("-shortest")
        } else {
            // 没有音频时只映射视频流，避免把封面图等误当输入。
            cmd.add("-map")
            // 第一个输入的第一条视频流。
            cmd.add("0:v:0")
        }
        // 视频编码器。
        cmd.add("-c:v")
        // 编码器名（libx264 / h264_nvenc …）。
        cmd.add(encoder)
        // 质量参数：CPU 用 CRF、显卡用码率（按当前编码器生成，语义与原版一致）。
        cmd.addAll(FFmpegTools.qualityArgs(encoder, cfg.quality))
        // 统一 yuv420p，保证任何播放器都能解。
        cmd.add("-pix_fmt")
        // 像素格式值。
        cmd.add("yuv420p")
        // HEVC 在 MP4 里打 hvc1 标签，QuickTime/Safari 才认。
        if (cfg.hevc && !cfg.matroska) {
            // 标签参数。
            cmd.add("-tag:v")
            // hvc1 标签。
            cmd.add("hvc1")
        }
        // MP4 把索引放文件头，网页可边下边播。
        if (!cfg.matroska) {
            // 参数名。
            cmd.add("-movflags")
            // faststart。
            cmd.add("+faststart")
        }
        // 封装格式。
        cmd.add("-f")
        // matroska 或 mp4。
        cmd.add(if (cfg.matroska) "matroska" else "mp4")
        // 输出到临时文件（成功后原子改名）。
        cmd.add(temp.absolutePath)
        // 返回完整命令。
        return cmd
    }

    /** 目标已存在时自动追加 _1/_2…，绝不覆盖已有文件（修复原版同名覆盖问题）。 */
    fun uniqueOutput(target: File): File {
        // 不存在就直接用原路径。
        if (!target.exists()) {
            // 原样返回。
            return target
        }
        // 目录与文件名分开处理。
        val dir: File? = target.parentFile
        // 文件名。
        val name: String = target.name
        // 找扩展名的位置。
        val dot: Int = name.lastIndexOf('.')
        // 主名（无扩展名）。
        val base: String = if (dot > 0) name.substring(0, dot) else name
        // 扩展名（含点）。
        val ext: String = if (dot > 0) name.substring(dot) else ""
        // 从 1 开始试，最多 9999，足够覆盖任何真实场景。
        for (i in 1 until 10000) {
            // 候选文件名。
            val cand = File(dir, base + "_" + i + ext)
            // 找到不存在的就用。
            if (!cand.exists()) {
                // 返回候选路径。
                return cand
            }
        }
        // 极端情况用时间戳兜底，几乎不可能走到。
        return File(dir, base + "_" + System.currentTimeMillis() + ext)
    }

    /** 原子改名：优先 ATOMIC_MOVE，个别文件系统不支持时退化为普通移动。 */
    private fun moveAtomically(from: File, to: File) {
        try {
            // 同盘原子改名，成功即“要么没有、要么完整”。
            Files.move(from.toPath(), to.toPath(), StandardCopyOption.ATOMIC_MOVE)
        } catch (first: Exception) {
            try {
                // 退化为普通移动（例如目标分区不支持原子改名）。
                Files.move(from.toPath(), to.toPath())
            } catch (second: Exception) {
                // 两种方式都失败，抛中文错误给用户。
                throw ExportException("无法保存输出文件：" + to.absolutePath + "（" + second.message + "）")
            }
        }
    }

    /** 安全终止子进程：先 destroy，1 秒内没退就 destroyForcibly。 */
    private fun kill(proc: Process?) {
        // 空引用直接返回。
        if (proc == null) {
            // 无需处理。
            return
        }
        try {
            // 还活着才需要杀，避免对已退出进程做多余等待。
            if (proc.isAlive) {
                // 先温和终止（让 ffmpeg 自己收尾）。
                proc.destroy()
                // 最多等 1 秒。
                if (!proc.waitFor(1, TimeUnit.SECONDS)) {
                    // 还没退就强杀。
                    proc.destroyForcibly()
                    // 再等 2 秒回收，防止子进程变僵尸。
                    proc.waitFor(2, TimeUnit.SECONDS)
                }
            }
        } catch (ie: InterruptedException) {
            // 被杀线程的中断标记要恢复。
            Thread.currentThread().interrupt()
        } catch (ignored: Exception) {
            // 杀进程失败不应掩盖真正的导出错误。
        }
    }

    /** 删除临时文件/日志，任何异常都吞掉（清理失败不应该盖掉真正的错误）。 */
    private fun cleanupFiles(vararg files: File) {
        // 逐个删除。
        for (f in files) {
            try {
                // 不存在也不会抛异常。
                Files.deleteIfExists(f.toPath())
            } catch (ignored: Exception) {
                // 文件被占用时删不掉，系统重启后会清理临时目录。
            }
        }
    }

    /** 读取日志末尾一段（最多 400 字节）作为错误详情。 */
    private fun tail(log: File): String {
        // 日志不存在说明还没写。
        if (!log.isFile) {
            // 统一返回“无详细信息”。
            return "无详细信息"
        }
        try {
            // RandomAccessFile 支持随机定位，避免把几百 MB 的日志整块读进内存。
            RandomAccessFile(log, "r").use { raf ->
                // 文件长度。
                val len: Long = raf.length()
                // 最多看最后 400 字节。
                val start: Long = Math.max(0L, len - 400L)
                // 定位到读取起点。
                raf.seek(start)
                // 按剩余长度分配缓冲（不会超过 400 字节）。
                val buf = ByteArray((len - start).toInt())
                // 读满。
                raf.readFully(buf)
                // 解码成文本并去掉首尾空白。
                val text: String = String(buf, StandardCharsets.UTF_8).trim()
                // 空日志给个占位。
                return if (text.isEmpty()) "无详细信息" else text
            }
        } catch (e: Exception) {
            // 读取失败不影响主流程。
            return "无详细信息"
        }
    }
}
