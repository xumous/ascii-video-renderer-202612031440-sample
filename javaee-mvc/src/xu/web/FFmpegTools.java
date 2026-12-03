package xu.web;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.TimeUnit;

/**
 * 徐某 ffmpeg 工具层（Java EE 版）：定位、探测、编码器实测、命令行生成。
 * <p>
 * 设计要点（与 Python 版 xu_ffmpeg.py 一一对应）：
 * 1. 探测/抽帧/导出全部使用随项目分发的 ffmpeg / ffprobe，目标机器零依赖；
 * 2. 定位顺序：环境变量 XU_FFMPEG → 页面记住的路径 → javaee-mvc/ffmpeg →
 * shared/ffmpeg/bin → 项目里的 FFmpeg-n9.0.2 → PATH → 常见安装目录，
 * “随包自带”永远优先于系统安装，避免用户机器上的旧版本把参数吃错；
 * 3. 网页版没有 AWT/Swing，ffplay 不再用于放声（改由浏览器 <audio> 播放），因此只找 ffmpeg/ffprobe；
 * 4. 没有 ffprobe 时用 `ffmpeg -i` 的文本输出兜底解析媒体信息；
 * 5. GPU 编码器一律“先拿 1 帧黑画面实测”，只有真的编码成功才敢用，否则回退 CPU。
 */
public final class FFmpegTools {

    /**
     * 是否 Windows：决定可执行文件要不要补 .exe 后缀。
     */
    private static final boolean IS_WINDOWS =
            System.getProperty("os.name", "").toLowerCase(Locale.ROOT).contains("win");

    /**
     * 用户上次通过页面手动指定的 ffmpeg 路径（null 表示还没读过）。
     */
    private static String remembered = null;

    /**
     * 工具类不需要实例，私有化构造器。
     */
    private FFmpegTools() {
    }

    /**
     * 按平台补全可执行文件后缀。
     */
    private static String exe(String base) {
        // Windows 下必须带 .exe 才能直接 CreateProcess。
        return IS_WINDOWS ? base + ".exe" : base;
    }

    /**
     * “页面记住的 ffmpeg 路径”存盘位置：javaee-mvc/runtime/ffmpeg-path.txt。
     */
    private static Path rememberFile() {
        // 放在 runtime 目录，跟 Tomcat 运行时文件在一起，不会污染源码目录。
        return WebConfig.runtimeDir().resolve("ffmpeg-path.txt");
    }

    /**
     * 按优先级列出可能存放 ffmpeg 的目录。
     */
    private static List<String> candidateDirs() {
        // 项目根（javaee-mvc）。
        File base = WebConfig.projectPath().toFile();
        // 上一级（task6_3 项目根，shared/ 在这里）。
        File parent = base.getParentFile();
        // 用 List 保持优先级顺序。
        List<String> dirs = new ArrayList<>();
        // 环境变量 XU_FFMPEG 允许启动脚本临时指定，优先级最高。
        String env = System.getenv("XU_FFMPEG");
        // 只有非空才纳入候选。
        if (env != null && !env.trim().isEmpty()) {
            // 可能直接指向 ffmpeg.exe，也可能指向目录。
            File envFile = new File(env.trim());
            // 是文件就取它的目录。
            dirs.add(envFile.isFile() ? envFile.getParent() : envFile.getAbsolutePath());
        }
        // 页面手动指定并记住的路径（优先级仅次于环境变量）。
        String memo = rememberedFFmpeg();
        // 记忆路径有效时把它所在目录排到前面（用户明确指定过，就该用它）。
        if (!memo.isEmpty() && new File(memo).getParentFile() != null) {
            // 取 exe 所在目录。
            dirs.add(new File(memo).getParentFile().getAbsolutePath());
        }
        // 随包分发的 ffmpeg 目录（build.ps1 可选地把 shared/ffmpeg/bin 硬链接到这里）。
        dirs.add(new File(base, "ffmpeg").getAbsolutePath());
        // 有些发行版多一层 bin。
        dirs.add(new File(base, "ffmpeg" + File.separator + "bin").getAbsolutePath());
        // 项目根下的 bin（用户直接把三个 exe 丢进来也能用）。
        dirs.add(new File(base, "bin").getAbsolutePath());
        // 共享目录：本项目所有版本共用 shared/ffmpeg/bin 里的 ffmpeg 9.0.2。
        if (parent != null) {
            // 共享 ffmpeg。
            dirs.add(new File(parent, "shared" + File.separator + "ffmpeg" + File.separator + "bin").getAbsolutePath());
            // 项目根下解压出来的 FFmpeg-n9.0.2（有些构建脚本放这里）。
            dirs.add(new File(parent, "FFmpeg-n9.0.2" + File.separator + "bin").getAbsolutePath());
            // 开发态直接放在 javaee-mvc 同级。
            dirs.add(new File(parent, "ffmpeg").getAbsolutePath());
        }
        // 常见安装位置（Windows 上一般存在或直接跳过）。
        dirs.add("C:\\ffmpeg\\bin");
        // Program Files 下的 ffmpeg。
        dirs.add("C:\\Program Files\\ffmpeg\\bin");
        // Linux 常见位置（本版本主要目标 Windows，但保留跨平台能力）。
        dirs.add("/usr/bin");
        // 返回候选列表（去重交给调用方）。
        return dirs;
    }

    /**
     * 在候选目录与系统 PATH 中查找工具，返回绝对路径；找不到返回空串。
     */
    private static String findTool(String name) {
        // 补全后缀后的文件名。
        String file = exe(name);
        // 1) 先按优先级查候选目录，保证随包版本优先。
        for (String dir : candidateDirs()) {
            // 候选路径。
            File f = new File(dir, file);
            // 存在即命中。
            if (f.isFile()) {
                // 返回绝对路径，后续命令行直接可用。
                return f.getAbsolutePath();
            }
        }
        // 2) 再查系统 PATH（用户自己装了 ffmpeg 也能用）。
        String path = System.getenv("PATH");
        // PATH 可能为 null（极端环境）。
        if (path != null) {
            // Windows 用分号分隔，其它平台用冒号。
            String[] parts = path.split(IS_WINDOWS ? ";" : ":");
            // 逐目录查找。
            for (String part : parts) {
                // 空项跳过（PATH 里常见连续分隔符）。
                if (part == null || part.trim().isEmpty()) {
                    // 跳过空目录。
                    continue;
                }
                // 拼出完整路径。
                File f = new File(part.trim(), file);
                // 存在即命中。
                if (f.isFile()) {
                    // 返回绝对路径。
                    return f.getAbsolutePath();
                }
            }
        }
        // 都没找到，返回空串（页面据此提示用户手动指定）。
        return "";
    }

    /**
     * 定位 ffmpeg；空串表示没找到。
     */
    public static String findFFmpeg() {
        // 页面记住的路径优先（用户明确指定过，就应该用它）。
        String memo = rememberedFFmpeg();
        // 记忆路径仍然有效就直接返回。
        if (!memo.isEmpty() && new File(memo).isFile()) {
            // 直接可用。
            return memo;
        }
        // 否则按环境变量 → 随包目录 → PATH 的顺序查找。
        return findTool("ffmpeg");
    }

    /**
     * 读“页面记住的 ffmpeg 路径”，读不到返回空串（结果会缓存）。
     */
    public static synchronized String rememberedFFmpeg() {
        // 第一次访问才读文件，避免每次请求都做 IO。
        if (remembered == null) {
            // 默认空串。
            remembered = "";
            try {
                // 记忆文件存在才读。
                Path f = rememberFile();
                if (Files.isRegularFile(f)) {
                    // 读全文并去空白（路径里不含换行）。
                    String text = Files.readString(f, StandardCharsets.UTF_8).trim();
                    // 文件还在才认为有效，避免用户删了 ffmpeg 后一直找不到。
                    if (!text.isEmpty() && new File(text).isFile()) {
                        // 采用记忆值。
                        remembered = text;
                    }
                }
            } catch (Exception ignored) {
                // 读失败就当作没有记忆，不影响主流程。
            }
        }
        // 返回缓存值。
        return remembered;
    }

    /**
     * 校验并记住用户手动指定的 ffmpeg：必须先能正常执行 `ffmpeg -version`，
     * 否则说明选错了文件（比如选成 ffprobe 或损坏的 exe）。
     *
     * @return true 表示校验通过并已记住
     */
    public static synchronized boolean rememberFFmpeg(String exePath) {
        // 空路径直接失败。
        if (exePath == null || exePath.trim().isEmpty()) {
            // 调用方会提示用户重新输入。
            return false;
        }
        // 统一成绝对路径。
        File f = new File(exePath.trim()).getAbsoluteFile();
        // 不是文件直接失败。
        if (!f.isFile()) {
            // 路径不合法。
            return false;
        }
        // 实测 `-version`：能跑通才算真的可用的 ffmpeg。
        ProcResult res = run(List.of(f.getAbsolutePath(), "-hide_banner", "-version"), 20000);
        // 退出码非 0 说明不能用。
        if (res.code != 0) {
            // 让用户换个文件。
            return false;
        }
        // 记住路径（进程内）。
        remembered = f.getAbsolutePath();
        try {
            // 写进 runtime/ffmpeg-path.txt，重启 Tomcat 后仍有效。
            Files.writeString(rememberFile(), remembered, StandardCharsets.UTF_8);
        } catch (Exception ignored) {
            // 写不进去也不影响本次运行（进程内缓存已生效）。
        }
        // 校验成功。
        return true;
    }

    /**
     * 定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配。
     */
    public static String findFFprobe(String ffmpeg) {
        // 有 ffmpeg 路径时先看同目录。
        if (ffmpeg != null && !ffmpeg.isEmpty()) {
            // 同目录下的 ffprobe。
            File f = new File(new File(ffmpeg).getParentFile(), exe("ffprobe"));
            // 存在就用它。
            if (f.isFile()) {
                // 返回绝对路径。
                return f.getAbsolutePath();
            }
        }
        // 退化为通用查找。
        return findTool("ffprobe");
    }

    /**
     * ffmpeg 版本首行（页面状态栏展示），找不到返回中文提示。
     */
    public static String versionText() {
        // 找 ffmpeg。
        String ffmpeg = findFFmpeg();
        // 没找到就直接说明。
        if (ffmpeg.isEmpty()) {
            // 提示用户手动指定。
            return "未找到 ffmpeg（请把 ffmpeg.exe 放进 javaee-mvc/ffmpeg 或页面手动指定）";
        }
        // 执行 -version。
        ProcResult res = run(List.of(ffmpeg, "-hide_banner", "-version"), 15000);
        // 取第一行内容（形如 "ffmpeg version 9.0.2 ..."）。
        String text = res.stdout() + res.stderr();
        // 按行拆分。
        String[] lines = text.split("\\R");
        // 有内容就取第一行，否则给占位。
        return lines.length > 0 && !lines[0].trim().isEmpty() ? lines[0].trim() : "ffmpeg（版本未知）";
    }

    /**
     * 同步执行命令，返回退出码与输出。stderr 重定向到临时文件，
     * 避免长日志把管道写满导致子进程卡死（原版踩过的坑）。
     */
    public static ProcResult run(List<String> cmd, long timeoutMs) {
        // 预置结果对象，任何分支都能安全返回。
        ProcResult res = new ProcResult();
        // 临时错误日志文件，结束后删除。
        Path errFile = null;
        // 进程句柄，finally 里确保销毁。
        Process proc = null;
        try {
            // 创建唯一的临时文件存放 stderr。
            errFile = Files.createTempFile("xu-run-", ".log");
            // ProcessBuilder 是 Java 启动子进程的标准方式。
            ProcessBuilder pb = new ProcessBuilder(cmd);
            // 错误流直接落盘，杜绝管道塞满导致子进程卡死。
            pb.redirectError(errFile.toFile());
            // 启动进程。
            proc = pb.start();
            // 标准输出通常不大（ffprobe 的 key=value），直接读到底。
            res.out = readAll(proc.getInputStream());
            // 等待退出，超时则强杀，防止请求线程被卡死。
            boolean done = proc.waitFor(Math.max(1000L, timeoutMs), TimeUnit.MILLISECONDS);
            // 超时处理。
            if (!done) {
                // 强杀子进程。
                proc.destroyForcibly();
                // 再等 3 秒回收资源（不理会结果）。
                proc.waitFor(3, TimeUnit.SECONDS);
                // 退出码标记为 -1，调用方按失败处理。
                res.code = -1;
            } else {
                // 正常退出，取真实退出码。
                res.code = proc.exitValue();
            }
            // 读回 stderr 内容用于错误提示。
            res.err = Files.readAllBytes(errFile);
        } catch (Exception e) {
            // 启动失败/被中断：返回 -1 + 异常文本，绝不静默。
            res.code = -1;
            // 把异常信息塞进 err，错误提示里能看到原因。
            res.err = String.valueOf(e.getMessage()).getBytes(StandardCharsets.UTF_8);
            // 进程可能在启动后抛异常，这里补一刀。
            if (proc != null) {
                // 强杀，避免残留进程占着文件。
                proc.destroyForcibly();
            }
        } finally {
            // 清理临时日志。
            if (errFile != null) {
                try {
                    // 删除失败也不影响返回结果。
                    Files.deleteIfExists(errFile);
                } catch (IOException ignored) {
                    // 临时目录清理交给系统。
                }
            }
        }
        // 返回结果。
        return res;
    }

    /**
     * 把输入流读到末尾（小数据量专用）。
     */
    private static byte[] readAll(InputStream in) throws IOException {
        // JDK 9+ 的便捷方法，内部按块扩容。
        return in.readAllBytes();
    }

    /**
     * 读取媒体信息：优先 ffprobe（分两次查询：视频流 + 容器时长/音轨），
     * 失败再用 `ffmpeg -i` 文本兜底。图片同样适用（时长为 0，无音轨）。
     */
    public static MediaInfo probeMedia(String path) {
        // 结果对象。
        MediaInfo info = new MediaInfo();
        // 路径为空直接返回错误，不浪费一次进程启动。
        if (path == null || path.isEmpty()) {
            // 错误信息给页面展示。
            info.error = "媒体路径为空";
            // 直接返回。
            return info;
        }
        // 定位工具。
        String ffmpeg = findFFmpeg();
        // ffprobe 与 ffmpeg 同目录最可靠。
        String ffprobe = findFFprobe(ffmpeg);
        // 有 ffprobe 就走结构化查询。
        if (!ffprobe.isEmpty()) {
            // 第一枪：只查第一条视频流的宽高、时长、旋转信息。
            List<String> vCmd = List.of(ffprobe, "-v", "error", "-select_streams", "v:0",
                    "-show_entries", "stream=width,height,duration:stream_tags=rotate:stream_side_data=rotation",
                    "-of", "default=noprint_wrappers=1", new File(path).getAbsolutePath());
            // 执行，30 秒足够（网络盘可能慢）。
            ProcResult vRes = run(vCmd, 30000);
            // 视频流里声明的时长（format 时长缺失时用它兜底）。
            double streamDuration = 0.0;
            // 旋转角度（手机竖拍视频常见 ±90）。
            int rotation = 0;
            // 是否解析出视频流。
            boolean foundVideo = false;
            // 解析 key=value 行。
            if (vRes.code == 0) {
                // 逐行拆分（\R 同时匹配 \r\n、\n、\r）。
                for (String line : vRes.stdout().split("\\R")) {
                    // 找键值分隔符。
                    int eq = line.indexOf('=');
                    // 没有等号的行（空行等）跳过。
                    if (eq <= 0) {
                        // 继续下一行。
                        continue;
                    }
                    // 键（可能带 TAG: 前缀）。
                    String key = line.substring(0, eq).trim().toLowerCase(Locale.ROOT);
                    // 值。
                    String val = line.substring(eq + 1).trim();
                    // 宽度。
                    if (key.endsWith("width")) {
                        // 解析失败当 0。
                        int w = parseIntSafe(val);
                        // 大于 0 才算有效。
                        if (w > 0) {
                            // 记录宽度。
                            info.width = w;
                            // 有宽高说明这是视频流。
                            foundVideo = true;
                        }
                    } else if (key.endsWith("height")) {
                        // 高度。
                        int h = parseIntSafe(val);
                        // 大于 0 才有效。
                        if (h > 0) {
                            // 记录高度。
                            info.height = h;
                        }
                    } else if (key.endsWith("duration")) {
                        // 视频流时长（可能为空字符串）。
                        double d = parseDoubleSafe(val);
                        // 大于 0 才记录。
                        if (d > 0) {
                            // 存起来待用。
                            streamDuration = d;
                        }
                    } else if (key.endsWith("rotate") || key.endsWith("rotation")) {
                        // 旋转角（side_data 里是 "rotation=-90"）。
                        rotation = (int) Math.round(parseDoubleSafe(val));
                    }
                }
            }
            // 第二枪：容器时长 + 音轨标记（一次调用两类信息）。
            List<String> fCmd = List.of(ffprobe, "-v", "error",
                    "-show_entries", "format=duration:stream=codec_type",
                    "-of", "default=noprint_wrappers=1", new File(path).getAbsolutePath());
            // 执行。
            ProcResult fRes = run(fCmd, 30000);
            // 解析结果。
            if (fRes.code == 0) {
                // 逐行扫描。
                for (String line : fRes.stdout().split("\\R")) {
                    // 音轨标记：只要出现一次 audio 就认为有声音。
                    if (line.startsWith("codec_type=audio")) {
                        // 标记有音频。
                        info.hasAudio = true;
                    } else if (line.startsWith("duration=")) {
                        // 容器时长通常比流时长更准，取较大值。
                        double d = parseDoubleSafe(line.substring("duration=".length()).trim());
                        // 只在更大时覆盖，避免把有效值改小。
                        if (d > info.duration) {
                            // 记录时长。
                            info.duration = d;
                        }
                    }
                }
            }
            // 容器时长缺失时用视频流时长兜底。
            if (info.duration <= 0.0) {
                // 长度为 0 说明未知（图片就是这种情况）。
                info.duration = streamDuration;
            }
            // 旋转 90/270 度时宽高互换（否则字符行数会算反，画面被拉成竖条）。
            if (Math.abs(rotation) % 360 == 90 || Math.abs(rotation) % 360 == 270) {
                // 交换宽高。
                int tmp = info.width;
                // 宽 ← 高。
                info.width = info.height;
                // 高 ← 原宽。
                info.height = tmp;
            }
            // 解析成功就直接返回。
            if (foundVideo && info.width > 0) {
                // 成功路径。
                return info;
            }
            // 解析失败先记原因，后面还有 ffmpeg 兜底。
            info.error = "文件中没有可用的视频流";
        }
        // ffmpeg -i 兜底：只读输入时退出码非 0 是正常现象，能解析出信息才算成功。
        if (!ffmpeg.isEmpty()) {
            // -v info 会把流信息打到 stderr。
            List<String> iCmd = List.of(ffmpeg, "-hide_banner", "-nostdin", "-v", "info", "-i",
                    new File(path).getAbsolutePath());
            // 执行（超时 30 秒）。
            ProcResult res = run(iCmd, 30000);
            // 用文本解析器提取信息。
            MediaInfo parsed = parseFfmpegText(res.stderr() + res.stdout());
            // 拿到分辨率就认为成功。
            if (parsed.width > 0) {
                // 直接返回兜底结果。
                return parsed;
            }
            // 兜底也失败，补一个原因。
            if (parsed.error.isEmpty()) {
                // 统一错误文案。
                parsed.error = "无法解析视频信息";
            }
            // 返回兜底失败信息。
            return parsed;
        }
        // 两个工具都没有。
        info.error = "未找到可用的 ffmpeg / ffprobe";
        // 返回带错误的空信息。
        return info;
    }

    /**
     * 没有 ffprobe 时的兜底：从 `ffmpeg -i` 的文本里解析分辨率、时长、音频、旋转。
     */
    private static MediaInfo parseFfmpegText(String text) {
        // 结果对象。
        MediaInfo info = new MediaInfo();
        // 时长正则：Duration: 00:01:23.45
        java.util.regex.Matcher m = java.util.regex.Pattern
                .compile("Duration:\\s*(\\d+):(\\d{1,2}):(\\d{1,2}(?:[.,]\\d+)?)").matcher(text);
        // 匹配到才计算秒数。
        if (m.find()) {
            // 小时。
            int hh = Integer.parseInt(m.group(1));
            // 分钟。
            int mm = Integer.parseInt(m.group(2));
            // 秒（小数分隔符 ., 都可能，统一换成 .）。
            double ss = Double.parseDouble(m.group(3).replace(',', '.'));
            // 换算成总秒数。
            info.duration = hh * 3600 + mm * 60 + ss;
        }
        // 是否已经找到第一条真正的视频流（跳过封面图）。
        boolean foundVideo = false;
        // 逐行扫描。
        for (String raw : text.split("\\R")) {
            // 去掉行首尾空白。
            String line = raw.trim();
            // 出现 Audio: 就说明有音轨。
            if (line.contains("Audio:")) {
                // 标记有音频。
                info.hasAudio = true;
            }
            // 第一条非封面图的 Video 行才是真正的视频流。
            if (!foundVideo && line.contains("Video:") && !line.contains("attached pic")) {
                // 标记已找到。
                foundVideo = true;
                // 匹配 1920x1080 这类分辨率。
                java.util.regex.Matcher sm = java.util.regex.Pattern
                        .compile("(\\d{2,5})x(\\d{2,5})(?=[\\s,\\[(]|$)").matcher(line);
                // 匹配到就记录。
                if (sm.find()) {
                    // 宽度。
                    info.width = Integer.parseInt(sm.group(1));
                    // 高度。
                    info.height = Integer.parseInt(sm.group(2));
                }
            }
        }
        // 旋转信息：rotation of -90
        java.util.regex.Matcher rot = java.util.regex.Pattern
                .compile("rotation\\s+of\\s+(-?\\d+)").matcher(text);
        // 匹配到就处理。
        if (rot.find()) {
            // 归一化到 0~359。
            int deg = ((Integer.parseInt(rot.group(1)) % 360) + 360) % 360;
            // 90/270 需要交换宽高。
            if (deg == 90 || deg == 270) {
                // 临时变量换宽高。
                int tmp = info.width;
                // 宽高互换。
                info.width = info.height;
                // 高 ← 原宽。
                info.height = tmp;
            }
        }
        // 没找到视频流或宽高无效时补错误原因。
        if (!foundVideo || info.width <= 0 || info.height <= 0) {
            // 页面直接展示这句话。
            info.error = "文件中没有可用的视频流";
        }
        // 返回解析结果。
        return info;
    }

    /**
     * 安全解析 int：失败返回 0，绝不抛异常。
     */
    private static int parseIntSafe(String s) {
        try {
            // 值可能带空格。
            return Integer.parseInt(s.trim());
        } catch (Exception e) {
            // 空串/非法值统一按 0 处理。
            return 0;
        }
    }

    /**
     * 安全解析 double：失败返回 0。
     */
    private static double parseDoubleSafe(String s) {
        try {
            // "N/A" 之类会抛异常，被下面捕获。
            return Double.parseDouble(s.trim());
        } catch (Exception e) {
            // 非法值按 0 处理。
            return 0.0;
        }
    }

    /**
     * 用 1 帧黑画面实测编码器是否真的可用（比查 -encoders 列表可靠）。
     * 显卡驱动不匹配时编码器会出现在列表里但初始化失败，原版正是靠这一步才敢回退 CPU。
     */
    public static boolean probeEncoder(String ffmpeg, String encoder, int width, int height) {
        // 没有 ffmpeg 直接判不可用。
        if (ffmpeg == null || ffmpeg.isEmpty() || encoder == null || encoder.isEmpty()) {
            // false 表示“不能用这个编码器”。
            return false;
        }
        // 至少 2×2，避免奇数尺寸被 yuv420p 拒绝。
        int w = Math.max(2, width);
        // 高度同理。
        int h = Math.max(2, height);
        // 构造实测命令：生成 0.1 秒黑画面编 1 帧，输出到 null 复用器（不落盘）。
        List<String> cmd = List.of(ffmpeg, "-hide_banner", "-nostdin", "-v", "error",
                "-f", "lavfi", "-i", "color=c=black:s=" + w + "x" + h + ":r=1:d=0.1",
                "-frames:v", "1", "-c:v", encoder, "-pix_fmt", "yuv420p", "-f", "null", "-");
        // 退出码 0 才算真的可用，超时 20 秒（显卡初始化可能慢）。
        return run(cmd, 20000).code == 0;
    }

    /**
     * 按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表。
     */
    public static List<String> encoderCandidates(String preference, boolean hevc) {
        // HEVC 用 hevc_ 前缀，H.264 用 h264_ 前缀。
        String prefix = hevc ? "hevc_" : "h264_";
        // CPU 软编码器：H.265 用 libx265，H.264 用 libx264。
        String cpu = hevc ? "libx265" : "libx264";
        // 用户偏好归一化，null/空都当自动。
        String pref = (preference == null || preference.trim().isEmpty())
                ? "auto" : preference.trim().toLowerCase(Locale.ROOT);
        // 用 LinkedHashSet 去重且保持顺序。
        Set<String> out = new LinkedHashSet<>();
        // 非“仅 CPU”时先把显卡编码器排前面。
        if (!"cpu".equals(pref)) {
            // auto 表示三家显卡都试。
            boolean auto = "auto".equals(pref);
            // NVIDIA 硬件编码。
            if (auto || "nvenc".equals(pref)) {
                // 加入候选。
                out.add(prefix + "nvenc");
            }
            // Intel Quick Sync。
            if (auto || "qsv".equals(pref)) {
                // 加入候选。
                out.add(prefix + "qsv");
            }
            // AMD AMF。
            if (auto || "amf".equals(pref)) {
                // 加入候选。
                out.add(prefix + "amf");
            }
        }
        // CPU 软编码永远在最后作为兜底。
        out.add(cpu);
        // 转成 List 返回（保持插入顺序）。
        return new ArrayList<>(out);
    }

    /**
     * 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。
     */
    public static List<String> qualityArgs(String encoder, int quality) {
        // 档位裁剪到 0~2，防止页面传越界值。
        int q = Math.max(0, Math.min(2, quality));
        // libx264/libx265 用 CRF（恒定质量），数值越小画质越好、体积越大。
        if (encoder != null && encoder.startsWith("libx")) {
            // H.265 同画质下 CRF 要比 H.264 高 2~5，这里分别取值。
            int[] crfTable = "libx265".equals(encoder) ? new int[]{20, 26, 30} : new int[]{18, 23, 28};
            // preset medium 在速度与压缩率之间比较平衡。
            return List.of("-preset", "medium", "-crf", String.valueOf(crfTable[q]));
        }
        // 显卡编码器统一用码率，兼容性最好（不同驱动的 CRF 语义不一致）。
        String[] bitrate = {"10M", "6M", "3M"};
        // 返回码率参数。
        return List.of("-b:v", bitrate[q]);
    }

    /**
     * 生成“把任意媒体解成 列×行 RGB24 裸帧”的命令。
     * <p>
     * 抽帧预览、播放会话、静态图片预览都复用同一条命令，保证三处拿到的网格完全一致。
     * 缩放统一用 flags=bilinear（预览要快）；导出用它自己的 lanczos 命令。
     *
     * @param ffmpeg      ffmpeg 绝对路径
     * @param input       输入媒体绝对路径
     * @param columns     字符列数
     * @param rows        字符行数
     * @param fps         目标帧率（图片传 0 表示不加 fps 滤镜，否则唯一一帧会被丢掉）
     * @param seekSeconds 起始位置（秒），<=0 表示从头
     * @param realtime    是否按原速读取（播放用 -re，抽帧不用）
     * @param frames      最多输出帧数（0 表示不限；抽单帧传 1）
     */
    public static List<String> rawGridCommand(String ffmpeg, String input, int columns, int rows,
                                              int fps, double seekSeconds, boolean realtime, int frames) {
        // 用 ArrayList 逐段拼接，便于条件添加参数。
        List<String> cmd = new ArrayList<>();
        // ffmpeg 可执行文件。
        cmd.add(ffmpeg);
        // 少打印 banner。
        cmd.add("-hide_banner");
        // 禁止从 stdin 读命令，避免子进程在后台等按键。
        cmd.add("-nostdin");
        // 只要错误信息。
        cmd.add("-v");
        // error 级别。
        cmd.add("error");
        // 需要定位时把 -ss 放在 -i 之前（快速定位到关键帧，暂停续播足够精确）。
        if (seekSeconds > 0.001) {
            // 参数名。
            cmd.add("-ss");
            // 三位小数，避免浮点误差让 ffmpeg 解析失败。
            cmd.add(String.format(Locale.ROOT, "%.3f", seekSeconds));
        }
        // 播放时按原始速度读，避免瞬间读完整个视频。
        if (realtime) {
            // -re 让 ffmpeg 按时间戳节奏输出。
            cmd.add("-re");
        }
        // 输入文件。
        cmd.add("-i");
        // 绝对路径。
        cmd.add(input);
        // 只要第一条视频流，丢弃音频（音频由浏览器单独播放）。
        cmd.add("-map");
        // 0:v:0 = 第一个输入的第一条视频流。
        cmd.add("0:v:0");
        // 不要音频。
        cmd.add("-an");
        // 缩放到“列×行”；fps <= 0 时不加 fps 滤镜（静态图片只有一个时间戳，
        // 加 fps=1 会让滤镜把唯一一帧丢掉，输出 0 字节）。
        cmd.add("-vf");
        // 双线性缩放（快）；fps > 0 时再按目标帧率重采样（保证帧数与时间轴对齐）。
        cmd.add("scale=" + columns + ":" + rows + ":flags=bilinear"
                + (fps > 0 ? ",fps=" + fps : ""));
        // 只需要固定帧数时加 -frames:v（抽单帧预览）。
        if (frames > 0) {
            // 参数名。
            cmd.add("-frames:v");
            // 帧数值。
            cmd.add(String.valueOf(frames));
        }
        // 输出原始视频。
        cmd.add("-f");
        // rawvideo 复用器。
        cmd.add("rawvideo");
        // 三通道交织。
        cmd.add("-pix_fmt");
        // rgb24，一个像素 3 字节，前端直接解析。
        cmd.add("rgb24");
        // 输出到标准输出管道。
        cmd.add("pipe:1");
        // 返回完整命令。
        return cmd;
    }

    /**
     * 子进程执行结果：退出码 + 标准输出 + 标准错误。
     */
    public static final class ProcResult {
        /**
         * 退出码，-1 表示启动失败或超时。
         */
        public int code = -1;
        /**
         * 标准输出字节。
         */
        public byte[] out = new byte[0];
        /**
         * 标准错误字节。
         */
        public byte[] err = new byte[0];

        /**
         * 把标准输出按 UTF-8 解码成文本（解析 ffprobe 输出用）。
         */
        public String stdout() {
            // ffprobe 的 -of default 输出是纯 ASCII/UTF-8，直接解码即可。
            return new String(out, StandardCharsets.UTF_8);
        }

        /**
         * 把标准错误按 UTF-8 解码成文本（ffmpeg -i 的信息全在 stderr）。
         */
        public String stderr() {
            // 容错解码，坏字节不会抛异常。
            return new String(err, StandardCharsets.UTF_8);
        }
    }
}
