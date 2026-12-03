package xumou.ascii

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.util.Locale
import java.util.concurrent.TimeUnit
import java.util.prefs.Preferences

/**
 * 徐某 ffmpeg 工具层（Kotlin 版）：定位、探测、编码器探测、参数生成。
 *
 * 设计要点（与 Python 版 xu_ffmpeg.py、Java 版 FFmpegTools 一一对应）：
 *   1. 播放/导出/探测全部使用随包分发的 ffmpeg / ffprobe / ffplay，目标机器零依赖；
 *   2. 定位顺序：环境变量 XU_FFMPEG → 用户记忆路径 → 程序目录 ffmpeg 子目录 → PATH → 常见安装目录，
 *      保证“随包自带”永远优先于系统安装（避免用户机器上的旧版本把参数吃错）；
 *   3. 没有 ffprobe 时用 `ffmpeg -i` 的文本输出兜底解析媒体信息；
 *   4. GPU 编码器一律“先拿 1 帧黑画面实测”，只有真的编码成功才敢用，否则回退 CPU。
 *
 * 为什么把这些都放进 object：它们全是无状态工具方法，object 相当于 Kotlin 的静态工具类，
 * 既能共享缓存（appDir / remembered），又不需要任何实例。
 */
object FFmpegTools {

    /** 是否 Windows：决定可执行文件要不要补 .exe 后缀。 */
    private val IS_WINDOWS: Boolean =
            System.getProperty("os.name", "").lowercase(Locale.ROOT).contains("win")

    /** 程序目录缓存，避免每次定位都反射一次 CodeSource。 */
    private var cachedAppDir: String? = null

    /** 用户上次手动指定的 ffmpeg 路径（Preferences 持久化，null 表示还没读过）。 */
    private var remembered: String? = null

    /** Preferences 节点里的键名：把“用户记忆路径”存在注册表 HKCU\Software\JavaSoft\Prefs 下。 */
    private const val PREF_KEY = "ffmpeg.path"

    /** 子进程执行结果：退出码 + 标准输出 + 标准错误。 */
    class ProcResult {
        /** 退出码，-1 表示启动失败或超时。 */
        var code: Int = -1

        /** 标准输出字节。 */
        var out: ByteArray = ByteArray(0)

        /** 标准错误字节。 */
        var err: ByteArray = ByteArray(0)

        /** 把标准输出按 UTF-8 解码成文本（解析 ffprobe 用）。 */
        fun stdout(): String {
            // ffprobe 在 Windows 上一般输出 UTF-8（-of 输出的键值就是 ASCII/UTF-8）。
            return String(out, StandardCharsets.UTF_8)
        }

        /** 把标准错误按 UTF-8 解码成文本（ffmpeg -i 的信息全在 stderr）。 */
        fun stderr(): String {
            // 容错解码：坏字节会被替换成 �，不会抛异常，错误提示永远能显示出来。
            return String(err, StandardCharsets.UTF_8)
        }
    }

    /** 返回程序所在目录：jar 所在目录（打包后是解压目录），开发时是 classes 目录。 */
    @Synchronized
    fun appDir(): String {
        // 命中缓存直接返回，保证多次调用只有一次反射开销。
        val cached = cachedAppDir
        if (cached != null) {
            // 返回上次算好的目录。
            return cached
        }
        var dir: String
        try {
            // 通过保护域拿到本类的 class/jar 位置（file: URL）。
            val loc = File(FFmpegTools::class.java.protectionDomain.codeSource.location.toURI())
            // jar 是文件，取父目录；classes 目录本身就是目录。
            dir = (if (loc.isDirectory) loc else loc.parentFile).absolutePath
        } catch (e: Exception) {
            // 极端情况（自定义类加载器）退化为当前工作目录。
            dir = File(".").absolutePath
        }
        // 写回缓存。
        cachedAppDir = dir
        // 返回统一之后的绝对路径。
        return dir
    }

    /** 按平台补全可执行文件后缀。 */
    private fun exe(base: String): String {
        // Windows 下必须带 .exe 才能直接 CreateProcess。
        return if (IS_WINDOWS) base + ".exe" else base
    }

    /** 按优先级列出可能存放 ffmpeg 的目录。 */
    private fun candidateDirs(): List<String> {
        // 程序目录（打包后 = 解压出来的 _runtime 目录）。
        val base: String = appDir()
        // 上一级目录（开发态从 kotlin-desktop 运行时，ffmpeg 在 kotlin-desktop/ffmpeg）。
        val parent: String? = File(base).parent
        // 用 MutableList 保持优先级顺序（ArrayList 在 Kotlin 里就是它）。
        val dirs = ArrayList<String>()
        // 环境变量 XU_FFMPEG 允许批处理临时指定，优先级最高。
        val env: String? = System.getenv("XU_FFMPEG")
        // 只有非空才纳入候选。
        if (env != null && env.trim().isNotEmpty()) {
            // 可能直接指向 ffmpeg.exe，也可能指向目录。
            val envFile = File(env.trim())
            // 是文件就取它的目录，否则用目录本身。
            dirs.add(if (envFile.isFile) envFile.parent else envFile.absolutePath)
        }
        // 用户上次手动定位过的路径（“记住路径”，优先级仅次于环境变量）。
        val memo: String = rememberedFfmpeg()
        // 记忆路径有效时排在最前（用户明确指定过，就该用它）。
        if (memo.isNotEmpty()) {
            // 记忆的是 exe 路径，取它所在目录加入候选。
            val memoParent: String? = File(memo).parent
            if (memoParent != null) {
                // 目录非空才加入。
                dirs.add(memoParent)
            }
        }
        // 随包分发的 ffmpeg 目录（构建脚本会把三个 exe 硬链接到这里）。
        dirs.add(File(base, "ffmpeg").absolutePath)
        // 有些发行版多一层 bin。
        dirs.add(File(base, "ffmpeg" + File.separator + "bin").absolutePath)
        // 开发态：程序目录的上一级。
        if (parent != null) {
            // 上一级的 ffmpeg 子目录。
            dirs.add(File(parent, "ffmpeg").absolutePath)
        }
        // 程序目录本身（用户把 ffmpeg.exe 直接放在 exe 旁边）。
        dirs.add(base)
        // 程序目录下的 bin。
        dirs.add(File(base, "bin").absolutePath)
        // 常见安装位置，Windows 上一般存在或直接跳过。
        dirs.add("C:\\ffmpeg\\bin")
        // Program Files 下的 ffmpeg。
        dirs.add("C:\\Program Files\\ffmpeg\\bin")
        // 返回候选列表（重复项不影响正确性，命中即返回）。
        return dirs
    }

    /** 在候选目录与系统 PATH 中查找工具，返回绝对路径；找不到返回空串。 */
    private fun findTool(name: String): String {
        // 补全后缀后的文件名。
        val file: String = exe(name)
        // 1) 先按优先级查候选目录，保证随包版本优先。
        for (dir in candidateDirs()) {
            // 候选路径。
            val f = File(dir, file)
            // 存在即命中。
            if (f.isFile) {
                // 返回绝对路径，后续命令行直接可用。
                return f.absolutePath
            }
        }
        // 2) 再查系统 PATH（用户自己装了 ffmpeg 也能用）。
        val path: String? = System.getenv("PATH")
        // PATH 可能为 null（极端环境）。
        if (path != null) {
            // Windows 用分号分隔，其它平台用冒号。
            val parts: List<String> = path.split(if (IS_WINDOWS) ";" else ":")
            // 逐目录查找。
            for (part in parts) {
                // 空项跳过（PATH 里常见连续分隔符）。
                if (part.trim().isEmpty()) {
                    // 跳过空目录。
                    continue
                }
                // 拼出完整路径。
                val f = File(part.trim(), file)
                // 存在即命中。
                if (f.isFile) {
                    // 返回绝对路径。
                    return f.absolutePath
                }
            }
        }
        // 都没找到，返回空串（界面据此引导用户手动定位）。
        return ""
    }

    /** 定位 ffmpeg；空串表示没找到。 */
    fun findFFmpeg(): String {
        // 用户记忆的路径优先（他明确指定过，就应该用它）。
        val memo: String = rememberedFfmpeg()
        // 记忆路径仍然有效就直接返回。
        if (memo.isNotEmpty() && File(memo).isFile) {
            // 直接可用。
            return memo
        }
        // 否则按环境变量 → 随包目录 → PATH 的顺序查找。
        return findTool("ffmpeg")
    }

    /** 读“用户上次手动定位的 ffmpeg 路径”，读不到返回空串（结果会缓存）。 */
    @Synchronized
    fun rememberedFfmpeg(): String {
        // 第一次访问才去读注册表，避免每次调用都有 IO。
        if (remembered == null) {
            // 准备变量，默认空串。
            var value = ""
            try {
                // Preferences 在不支持的平台（少数沙箱环境）会抛异常，这里兜底。
                value = Preferences.userNodeForPackage(FFmpegTools::class.java).get(PREF_KEY, "")
            } catch (e: Exception) {
                // 读不到就当作没有记忆。
                value = ""
            }
            // 记忆的文件被删掉/移动了就作废，避免一直找不到。
            if (value.isNotEmpty() && !File(value).isFile) {
                // 作废记忆。
                value = ""
            }
            // 写回缓存。
            remembered = value
        }
        // 返回缓存值（上面已保证非 null）。
        return remembered ?: ""
    }

    /**
     * 校验并记住用户手动指定的 ffmpeg：必须先能正常执行 `ffmpeg -version`，
     * 否则说明选错了文件（比如选成 ffplay 或损坏的 exe）。
     *
     * @return true 表示校验通过并已记住
     */
    fun rememberFfmpeg(exePath: String?): Boolean {
        // 空路径直接失败。
        if (exePath == null || exePath.trim().isEmpty()) {
            // 调用方会提示用户重新选择。
            return false
        }
        // 统一成绝对路径。
        val f = File(exePath.trim()).absoluteFile
        // 不是文件直接失败。
        if (!f.isFile) {
            // 路径不合法。
            return false
        }
        // 实测 `-version`：能跑通才算真的可用的 ffmpeg。
        val res = run(listOf(f.absolutePath, "-hide_banner", "-version"), 20000L)
        // 退出码非 0 说明不能用。
        if (res.code != 0) {
            // 让用户换个文件。
            return false
        }
        // 记住路径（进程内缓存）。
        remembered = f.absolutePath
        try {
            // 写进注册表，下次启动仍然有效。
            val prefs = Preferences.userNodeForPackage(FFmpegTools::class.java)
            // 保存路径。
            prefs.put(PREF_KEY, remembered)
            // 立刻落盘，避免异常退出丢设置。
            prefs.flush()
        } catch (ignored: Exception) {
            // 写不进去也不影响本次运行（进程内缓存已经生效）。
        }
        // 校验成功。
        return true
    }

    /** 定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配。 */
    fun findFFprobe(ffmpeg: String?): String {
        // 有 ffmpeg 路径时先看同目录。
        if (ffmpeg != null && ffmpeg.isNotEmpty()) {
            // 同目录下的 ffprobe。
            val f = File(File(ffmpeg).parentFile, exe("ffprobe"))
            // 存在就用它。
            if (f.isFile) {
                // 返回绝对路径。
                return f.absolutePath
            }
        }
        // 退化为通用查找。
        return findTool("ffprobe")
    }

    /** 定位 ffplay（只用于播放原视频声音）。 */
    fun findFFplay(ffmpeg: String?): String {
        // 有 ffmpeg 路径时先看同目录。
        if (ffmpeg != null && ffmpeg.isNotEmpty()) {
            // 同目录下的 ffplay。
            val f = File(File(ffmpeg).parentFile, exe("ffplay"))
            // 存在就用它。
            if (f.isFile) {
                // 返回绝对路径。
                return f.absolutePath
            }
        }
        // 退化为通用查找。
        return findTool("ffplay")
    }

    /**
     * 同步执行命令，返回退出码与输出。stderr 重定向到临时文件，
     * 避免长视频导出时管道写满导致的死锁（这是原版踩过的坑）。
     */
    fun run(cmd: List<String>, timeoutMs: Long): ProcResult {
        // 预置结果对象，任何分支都能安全返回。
        val res = ProcResult()
        // 临时错误日志文件，结束后删除。
        var errFile: Path? = null
        // 进程句柄，finally 里确保销毁。
        var proc: Process? = null
        try {
            // 创建唯一的临时文件存放 stderr。
            errFile = Files.createTempFile("xu-run-", ".log")
            // ProcessBuilder 是 JVM 启动子进程的标准方式。
            val pb = ProcessBuilder(cmd)
            // 错误流直接落盘，杜绝管道塞满导致子进程卡死。
            pb.redirectError(errFile.toFile())
            // 启动进程。
            proc = pb.start()
            // 标准输出通常不大（ffprobe 的 key=value），直接读到底。
            res.out = readAll(proc.inputStream)
            // 等待退出，超时则强杀，防止界面卡死。
            val done: Boolean = proc.waitFor(Math.max(1000L, timeoutMs), TimeUnit.MILLISECONDS)
            // 超时处理。
            if (!done) {
                // 强杀子进程。
                proc.destroyForcibly()
                // 再等 3 秒回收资源（不理会结果）。
                proc.waitFor(3, TimeUnit.SECONDS)
                // 退出码标记为 -1，调用方按失败处理。
                res.code = -1
            } else {
                // 正常退出，取真实退出码。
                res.code = proc.exitValue()
            }
            // 读回 stderr 内容用于错误提示。
            res.err = Files.readAllBytes(errFile)
        } catch (e: Exception) {
            // 启动失败/被中断：返回 -1 + 异常文本，绝不静默。
            res.code = -1
            // 把异常信息塞进 err，错误提示里能看到原因。
            res.err = (e.message ?: "").toByteArray(StandardCharsets.UTF_8)
            // 进程可能在启动后抛异常，这里补一刀。
            if (proc != null) {
                // 强杀，避免残留进程占着文件。
                proc.destroyForcibly()
            }
        } finally {
            // 清理临时日志。
            if (errFile != null) {
                try {
                    // 删除失败也不影响返回结果。
                    Files.deleteIfExists(errFile)
                } catch (ignored: IOException) {
                    // 临时目录清理交给系统。
                }
            }
        }
        // 返回结果。
        return res
    }

    /** 把输入流读到末尾（小数据量专用）。 */
    private fun readAll(input: InputStream): ByteArray {
        // JDK 9+ 的便捷方法，内部按块扩容。
        return input.readAllBytes()
    }

    /**
     * 读取媒体信息：优先 ffprobe（分两次查询：视频流 + 容器时长/音轨），
     * 失败再用 `ffmpeg -i` 文本兜底。
     */
    fun probeMedia(path: String?): MediaInfo {
        // 结果对象。
        val info = MediaInfo()
        // 路径为空直接返回错误，不浪费一次进程启动。
        if (path == null || path.isEmpty()) {
            // 错误信息给界面展示。
            info.error = "媒体路径为空"
            // 直接返回。
            return info
        }
        // 定位工具。
        val ffmpeg: String = findFFmpeg()
        // ffprobe 与 ffmpeg 同目录最可靠。
        val ffprobe: String = findFFprobe(ffmpeg)
        // 有 ffprobe 就走结构化查询。
        if (ffprobe.isNotEmpty()) {
            // 第一枪：只查第一条视频流的宽高、时长、旋转信息。
            val vCmd = listOf(
                    ffprobe, "-v", "error", "-select_streams", "v:0",
                    "-show_entries", "stream=width,height,duration:stream_tags=rotate:stream_side_data=rotation",
                    "-of", "default=noprint_wrappers=1", File(path).absolutePath
            )
            // 执行，30 秒足够（网络盘可能慢）。
            val vRes = run(vCmd, 30000L)
            // 视频流里声明的时长（format 时长缺失时用它兜底）。
            var streamDuration = 0.0
            // 旋转角度（手机竖拍视频常见 ±90）。
            var rotation = 0
            // 是否解析出视频流。
            var foundVideo = false
            // 解析 key=value 行。
            if (vRes.code == 0) {
                // 逐行拆分（正则 \R 同时匹配 \r\n、\n、\r）。
                for (line in vRes.stdout().split(Regex("\\R"))) {
                    // 找键值分隔符。
                    val eq: Int = line.indexOf('=')
                    // 没有等号的行（空行等）跳过。
                    if (eq <= 0) {
                        // 继续下一行。
                        continue
                    }
                    // 键（可能带 TAG: / DISPOSITION: 前缀），统一小写方便 endsWith 判断。
                    val key: String = line.substring(0, eq).trim().lowercase(Locale.ROOT)
                    // 值。
                    val value: String = line.substring(eq + 1).trim()
                    // 宽度。
                    if (key.endsWith("width")) {
                        // 解析失败当 0。
                        val w: Int = parseIntSafe(value)
                        // 大于 0 才算有效。
                        if (w > 0) {
                            // 记录宽度。
                            info.width = w
                            // 有宽高说明这是视频流。
                            foundVideo = true
                        }
                    } else if (key.endsWith("height")) {
                        // 高度。
                        val h: Int = parseIntSafe(value)
                        // 大于 0 才有效。
                        if (h > 0) {
                            // 记录高度。
                            info.height = h
                        }
                    } else if (key.endsWith("duration")) {
                        // 视频流时长（可能是空字符串或 N/A）。
                        val d: Double = parseDoubleSafe(value)
                        // 大于 0 才记录。
                        if (d > 0) {
                            // 存起来待用。
                            streamDuration = d
                        }
                    } else if (key.endsWith("rotate") || key.endsWith("rotation")) {
                        // 旋转角（side_data 里是 "rotation=-90"）。
                        rotation = Math.round(parseDoubleSafe(value)).toInt()
                    }
                }
            }
            // 第二枪：容器时长 + 音轨标记（一次调用取两类信息）。
            val fCmd = listOf(
                    ffprobe, "-v", "error",
                    "-show_entries", "format=duration:stream=codec_type",
                    "-of", "default=noprint_wrappers=1", File(path).absolutePath
            )
            // 执行。
            val fRes = run(fCmd, 30000L)
            // 解析结果。
            if (fRes.code == 0) {
                // 逐行扫描。
                for (line in fRes.stdout().split(Regex("\\R"))) {
                    // 音轨标记：只要出现一次 audio 就认为有声音。
                    if (line.startsWith("codec_type=audio")) {
                        // 标记有音频。
                        info.hasAudio = true
                    } else if (line.startsWith("duration=")) {
                        // 容器时长通常比流时长更准，取较大值。
                        val d: Double = parseDoubleSafe(line.substring("duration=".length).trim())
                        // 只在更大时覆盖，避免把有效值改小。
                        if (d > info.duration) {
                            // 记录时长。
                            info.duration = d
                        }
                    }
                }
            }
            // 容器时长缺失时用视频流时长兜底。
            if (info.duration <= 0.0) {
                // 视频流时长可能是 0（未知），此时仍然保持 0。
                info.duration = streamDuration
            }
            // 旋转 90/270 度时宽高互换（否则字符行数会算反，画面被拉成竖条）。
            val mod: Int = Math.abs(rotation) % 360
            if (mod == 90 || mod == 270) {
                // 交换宽高（用临时变量，否则赋值会互相覆盖）。
                val tmp: Int = info.width
                // 宽 ← 高。
                info.width = info.height
                // 高 ← 原宽。
                info.height = tmp
            }
            // 解析成功就直接返回。
            if (foundVideo && info.width > 0) {
                // 成功路径。
                return info
            }
            // 解析失败先记原因，后面还有 ffmpeg 兜底。
            info.error = "文件中没有可用的视频流"
        }
        // ffmpeg -i 兜底：只读输入时退出码非 0 是正常现象，能解析出信息才算成功。
        if (ffmpeg.isNotEmpty()) {
            // -v info 会把流信息打到 stderr。
            val iCmd = listOf(
                    ffmpeg, "-hide_banner", "-nostdin", "-v", "info", "-i", File(path).absolutePath
            )
            // 执行（超时 30 秒）。
            val res = run(iCmd, 30000L)
            // 用文本解析器提取信息（部分版本 ffmpeg 会把信息写到 stdout，所以两路都拼上）。
            val parsed: MediaInfo = parseFfmpegText(res.stderr() + res.stdout())
            // 拿到分辨率就认为成功。
            if (parsed.width > 0) {
                // 直接返回兜底结果。
                return parsed
            }
            // 兜底也失败，补一个原因。
            if (parsed.error.isEmpty()) {
                // 统一错误文案。
                parsed.error = "无法解析视频信息"
            }
            // 返回兜底失败信息。
            return parsed
        }
        // 两个工具都没有。
        info.error = "未找到可用的 ffmpeg / ffprobe"
        // 返回带错误的空信息。
        return info
    }

    /** 没有 ffprobe 时的兜底：从 `ffmpeg -i` 的文本里解析分辨率、时长、音频、旋转。 */
    private fun parseFfmpegText(text: String): MediaInfo {
        // 结果对象。
        val info = MediaInfo()
        // 时长正则：Duration: 00:01:23.45
        val m: java.util.regex.Matcher =
                java.util.regex.Pattern.compile("Duration:\\s*(\\d+):(\\d{1,2}):(\\d{1,2}(?:[.,]\\d+)?)").matcher(text)
        // 匹配到才计算秒数。
        if (m.find()) {
            // 小时。
            val hh: Int = Integer.parseInt(m.group(1))
            // 分钟。
            val mm: Int = Integer.parseInt(m.group(2))
            // 秒（小数分隔符可能是 . 或 ,，统一换成 .）。
            val ss: Double = java.lang.Double.parseDouble(m.group(3).replace(',', '.'))
            // 换算成总秒数。
            info.duration = hh * 3600 + mm * 60 + ss
        }
        // 是否已经找到第一条真正的视频流（跳过封面图）。
        var foundVideo = false
        // 逐行扫描。
        for (raw in text.split(Regex("\\R"))) {
            // 去掉行首尾空白。
            val line: String = raw.trim()
            // 出现 Audio: 就说明有音轨。
            if (line.contains("Audio:")) {
                // 标记有音频。
                info.hasAudio = true
            }
            // 第一条非封面图的 Video 行才是真正的视频流。
            if (!foundVideo && line.contains("Video:") && !line.contains("attached pic")) {
                // 标记已找到。
                foundVideo = true
                // 匹配 1920x1080 这类分辨率（后面必须跟空格/逗号/括号或行尾，避免匹配到位深）。
                val sm: java.util.regex.Matcher =
                        java.util.regex.Pattern.compile("(\\d{2,5})x(\\d{2,5})(?=[\\s,\\[(]|$)").matcher(line)
                // 匹配到就记录。
                if (sm.find()) {
                    // 宽度。
                    info.width = Integer.parseInt(sm.group(1))
                    // 高度。
                    info.height = Integer.parseInt(sm.group(2))
                }
            }
        }
        // 旋转信息：rotation of -90
        val rot: java.util.regex.Matcher =
                java.util.regex.Pattern.compile("rotation\\s+of\\s+(-?\\d+)").matcher(text)
        // 匹配到就处理。
        if (rot.find()) {
            // 归一化到 0~359（先取模再加 360 再取模，负数也能落到正区间）。
            val deg: Int = ((Integer.parseInt(rot.group(1)) % 360) + 360) % 360
            // 90/270 需要交换宽高。
            if (deg == 90 || deg == 270) {
                // 临时变量保存原宽。
                val tmp: Int = info.width
                // 宽 ← 高。
                info.width = info.height
                // 高 ← 原宽。
                info.height = tmp
            }
        }
        // 没找到视频流或宽高无效时补错误原因。
        if (!foundVideo || info.width <= 0 || info.height <= 0) {
            // 界面直接展示这句话。
            info.error = "文件中没有可用的视频流"
        }
        // 返回解析结果。
        return info
    }

    /** 安全解析 int：失败返回 0，绝不抛异常。 */
    private fun parseIntSafe(s: String): Int {
        try {
            // 值可能带空格。
            return Integer.parseInt(s.trim())
        } catch (e: Exception) {
            // 空串/非法值统一按 0 处理。
            return 0
        }
    }

    /** 安全解析 double：失败返回 0。 */
    private fun parseDoubleSafe(s: String): Double {
        try {
            // "N/A" 之类的非法值会抛异常并被下面的 catch 吞掉。
            return java.lang.Double.parseDouble(s.trim())
        } catch (e: Exception) {
            // 非法值按 0 处理。
            return 0.0
        }
    }

    /**
     * 用 1 帧黑画面实测编码器是否真的可用（比查 -encoders 列表可靠）。
     * 显卡驱动不匹配时编码器会出现在列表里但初始化失败，原版正是靠这一步才敢回退 CPU。
     */
    fun probeEncoder(ffmpeg: String?, encoder: String?, width: Int, height: Int): Boolean {
        // 没有 ffmpeg 或编码器名直接判不可用。
        if (ffmpeg == null || ffmpeg.isEmpty() || encoder == null || encoder.isEmpty()) {
            // false 表示“不能用这个编码器”。
            return false
        }
        // 至少 2×2，避免奇数尺寸被 yuv420p 拒绝。
        val w: Int = Math.max(2, width)
        // 高度同理。
        val h: Int = Math.max(2, height)
        // 构造实测命令：生成 0.1 秒黑画面编 1 帧，输出到 null 复用器（不落盘）。
        val cmd = listOf(
                ffmpeg, "-hide_banner", "-nostdin", "-v", "error",
                "-f", "lavfi", "-i", "color=c=black:s=" + w + "x" + h + ":r=1:d=0.1",
                "-frames:v", "1", "-c:v", encoder, "-pix_fmt", "yuv420p", "-f", "null", "-"
        )
        // 退出码 0 才算真的可用，超时 20 秒（显卡初始化可能慢）。
        return run(cmd, 20000L).code == 0
    }

    /** 按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表。 */
    fun encoderCandidates(preference: String?, hevc: Boolean): List<String> {
        // HEVC 用 hevc_ 前缀，H.264 用 h264_ 前缀。
        val prefix: String = if (hevc) "hevc_" else "h264_"
        // CPU 软编码器：H.265 用 libx265，H.264 用 libx264。
        val cpu: String = if (hevc) "libx265" else "libx264"
        // 用户偏好归一化，null/空都当自动。
        val pref: String = if (preference == null || preference.trim().isEmpty()) {
            "auto"
        } else {
            preference.trim().lowercase(Locale.ROOT)
        }
        // 用 LinkedHashSet 去重且保持插入顺序。
        val out = LinkedHashSet<String>()
        // 非“仅 CPU”时先把显卡编码器排前面。
        if (pref != "cpu") {
            // auto 表示三家显卡都试。
            val auto: Boolean = pref == "auto"
            // NVIDIA 硬件编码。
            if (auto || pref == "nvenc") {
                // 加入候选。
                out.add(prefix + "nvenc")
            }
            // Intel Quick Sync。
            if (auto || pref == "qsv") {
                // 加入候选。
                out.add(prefix + "qsv")
            }
            // AMD AMF。
            if (auto || pref == "amf") {
                // 加入候选。
                out.add(prefix + "amf")
            }
        }
        // CPU 软编码永远在最后作为兜底。
        out.add(cpu)
        // 转成 List 返回（保持插入顺序）。
        return ArrayList(out)
    }

    /** 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。 */
    fun qualityArgs(encoder: String?, quality: Int): List<String> {
        // 档位裁剪到 0~2，防止界面传越界值。
        val q: Int = Math.max(0, Math.min(2, quality))
        // libx264/libx265 用 CRF（恒定质量），数值越小画质越好、体积越大。
        if (encoder != null && encoder.startsWith("libx")) {
            // H.265 同画质下 CRF 要比 H.264 高 2~5，这里分别取值。
            val crfTable: IntArray = if (encoder == "libx265") intArrayOf(20, 26, 30) else intArrayOf(18, 23, 28)
            // preset medium 在速度与压缩率之间比较平衡。
            return listOf("-preset", "medium", "-crf", crfTable[q].toString())
        }
        // 显卡编码器统一用码率，兼容性最好（不同驱动的 CRF 语义不一致）。
        val bitrate = arrayOf("10M", "6M", "3M")
        // 返回码率参数。
        return listOf("-b:v", bitrate[q])
    }
}
