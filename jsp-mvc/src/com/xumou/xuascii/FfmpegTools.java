package com.xumou.xuascii;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.concurrent.TimeUnit;

/**
 * ffmpeg 工具层（底层命令封装）：定位可执行文件、执行命令、探测编码器、生成质量参数、抽单帧。
 *
 * <p>设计要点：</p>
 * <ul>
 *   <li>定位顺序与 Python 版一致：配置/环境变量 → 随包 ffmpeg/bin → 常见安装目录 → PATH；</li>
 *   <li>所有子进程都不读标准输入（{@code -nostdin}），避免 ffmpeg 在后台等待按键；</li>
 *   <li>stdout/stderr 分开读，且用独立线程排空 stderr，防止管道写满导致进程卡死
 *       （长视频导出几小时，日志量很大，这是原版踩过的坑）。</li>
 * </ul>
 *
 * <p>署名：徐某。</p>
 */
public final class FfmpegTools {

    /**
     * Windows 下隐藏子进程黑框；其它平台为 0（Java 中该常量仅对 Windows 生效）。
     */
    public static final boolean IS_WINDOWS = System.getProperty("os.name", "").toLowerCase().contains("win");
    /**
     * 通用参数：隐藏 banner，禁止从标准输入读命令。
     */
    private static final String[] BASE_FLAGS = {"-hide_banner", "-nostdin"};

    /**
     * 工具类不允许实例化。
     */
    private FfmpegTools() {
        // 空实现。
    }

    /**
     * 给可执行文件名补全 Windows 后缀；Linux 下原样返回。
     */
    public static String exeName(String name) {
        // Windows 需要 .exe 后缀。
        return IS_WINDOWS ? name + ".exe" : name;
    }

    /**
     * 在指定目录里找可执行文件，找到返回绝对路径，否则返回 null。
     */
    private static String findIn(File dir, String name) {
        // 目录为空/不存在直接返回 null。
        if (dir == null) {
            return null;
        }
        // 目标文件。
        File f = new File(dir, exeName(name));
        // 必须是普通文件（可执行位在 Windows 上不可靠，这里只判断存在）。
        return f.isFile() ? f.getAbsolutePath() : null;
    }

    /**
     * 按优先级列出 ffmpeg 候选目录（与 Python 版 _candidate_dirs 对齐）。
     */
    private static List<File> candidateDirs() {
        // 结果列表，顺序即优先级。
        List<File> dirs = new ArrayList<>();
        // 1) 配置/环境变量指定的目录（Config 已解析 XU_FFMPEG）。
        File cfgDir = Config.get().getFfmpegDir();
        // 非空优先。
        if (cfgDir != null) {
            dirs.add(cfgDir);
        }
        // 2) 环境变量 XU_FFMPEG 直接指向 exe 文件的情况。
        String env = System.getenv("XU_FFMPEG");
        // 非空则解析成目录。
        if (env != null && !env.trim().isEmpty()) {
            // 去掉可能的引号（Windows 环境变量常写成 "C:\ffmpeg\ffmpeg.exe"）。
            File f = new File(env.trim().replace("\"", ""));
            // 是文件取父目录，是目录直接用。
            dirs.add(f.isFile() ? f.getParentFile() : f);
        }
        // 3) 项目内随包目录：<root>/ffmpeg/bin 与 <root>/ffmpeg。
        File root = Config.get().getProjectRoot();
        // 两级都试，兼容不同发行结构。
        dirs.add(new File(root, "ffmpeg/bin"));
        // 另一种结构。
        dirs.add(new File(root, "ffmpeg"));
        // 4) 本仓库本机自带的 ffmpeg（shared/ffmpeg/bin）。
        dirs.add(new File(root, "shared/ffmpeg/bin"));
        // 5) 常见安装位置。
        dirs.add(new File("C:/ffmpeg/bin"));
        // 程序目录同级的 bin。
        dirs.add(new File(root, "bin"));
        // Linux 常见位置。
        dirs.add(new File("/usr/bin"));
        // Linux 常见位置。
        dirs.add(new File("/usr/local/bin"));
        // 返回候选列表。
        return dirs;
    }

    /**
     * 定位 ffmpeg；找不到返回 null，页面会提示“未找到 ffmpeg”。
     */
    public static String findFfmpeg() {
        // 逐个候选目录查找。
        for (File d : candidateDirs()) {
            // 找到即返回。
            String p = findIn(d, "ffmpeg");
            // 非空说明找到。
            if (p != null) {
                return p;
            }
        }
        // 最后查 PATH：把 PATH 拆成目录逐个试（避免依赖外部 which 命令）。
        return findInPath("ffmpeg");
    }

    /**
     * 定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配。
     */
    public static String findFfprobe() {
        // 先找到 ffmpeg。
        String ffmpeg = findFfmpeg();
        // 同目录优先。
        if (ffmpeg != null) {
            // 取父目录。
            String p = findIn(new File(ffmpeg).getParentFile(), "ffprobe");
            // 找到就返回。
            if (p != null) {
                return p;
            }
        }
        // 再走候选目录与 PATH。
        for (File d : candidateDirs()) {
            // 尝试查找。
            String p = findIn(d, "ffprobe");
            // 命中返回。
            if (p != null) {
                return p;
            }
        }
        // PATH 兜底。
        return findInPath("ffprobe");
    }

    /**
     * 在 PATH 里查找可执行文件。
     */
    private static String findInPath(String name) {
        // PATH 可能为 null（极简容器）。
        String path = System.getenv("PATH");
        // 没有 PATH 就没法找。
        if (path == null) {
            return null;
        }
        // Windows 用分号分隔，其它平台用冒号。
        String sep = IS_WINDOWS ? ";" : ":";
        // 逐目录查找。
        for (String part : path.split(java.util.regex.Pattern.quote(sep))) {
            // 空段（例如 PATH 里连续的 ;）跳过。
            if (part.trim().isEmpty()) {
                continue;
            }
            // 尝试命中。
            String p = findIn(new File(part.trim()), name);
            // 命中即返回。
            if (p != null) {
                return p;
            }
        }
        // 全部未命中。
        return null;
    }

    /**
     * 把基础参数与用户参数拼成完整命令行。
     */
    public static List<String> withBase(String exe, String... args) {
        // 新建列表，第一个元素是可执行文件路径。
        List<String> cmd = new ArrayList<>();
        // 加入可执行文件。
        cmd.add(exe);
        // 加入通用参数。
        for (String f : BASE_FLAGS) {
            cmd.add(f);
        }
        // 加入调用方的参数。
        for (String a : args) {
            cmd.add(a);
        }
        // 返回命令行。
        return cmd;
    }

    /**
     * 把基础参数与 List 形式参数拼接（导出流程参数较多，用 List 更方便）。
     */
    public static List<String> withBase(String exe, List<String> args) {
        // 先拼基础部分。
        List<String> cmd = new ArrayList<>();
        // 可执行文件。
        cmd.add(exe);
        // 通用参数。
        for (String f : BASE_FLAGS) {
            cmd.add(f);
        }
        // 追加业务参数。
        cmd.addAll(args);
        // 返回。
        return cmd;
    }

    /**
     * 执行命令并等待结束（带超时）。stdout 由当前线程读取，stderr 由后台守护线程排空，
     * 两个方向同时消费，避免任何一侧管道写满造成死锁。
     */
    public static Result run(List<String> cmd, long timeoutMs) {
        // 记录开始时间，用于计算剩余超时。
        long start = System.currentTimeMillis();
        // 进程对象先声明为 null，便于 finally 清理。
        Process proc = null;
        try {
            // ProcessBuilder 接收 List，能正确处理带空格/中文的路径（无需手工加引号）。
            ProcessBuilder pb = new ProcessBuilder(cmd);
            // 不需要合并错误流：ffprobe 的 JSON 必须干净。
            pb.redirectErrorStream(false);
            // 启动进程。
            proc = pb.start();
            // 关闭标准输入：相当于 -nostdin，防止 ffmpeg 等待键盘输入卡死。
            try {
                proc.getOutputStream().close();
            } catch (IOException ignored) {
                // 关闭失败不影响主流程。
            }
            // 后台线程排空 stderr，避免管道缓冲（约 64KB）写满后子进程阻塞。
            final Process p0 = proc;
            // 用数组承接线程结果（lambda 不能捕获非 final 局部变量）。
            final ByteArrayOutputStream errBuf = new ByteArrayOutputStream();
            // 守护线程：进程退出后自然结束，不会阻止 JVM 关闭。
            Thread errThread = new Thread(() -> {
                // try-with-resources 保证流关闭。
                try (InputStream es = p0.getErrorStream()) {
                    // 8KB 缓冲足够。
                    byte[] buf = new byte[8192];
                    // 读到 EOF。
                    int n;
                    // 循环读取。
                    while ((n = es.read(buf)) > 0) {
                        // 同步写入（这里是单线程写，安全）。
                        errBuf.write(buf, 0, n);
                    }
                } catch (IOException ignored) {
                    // 进程被强杀时读流会抛异常，忽略即可。
                }
            });
            // 标记守护线程。
            errThread.setDaemon(true);
            // 启动排空线程。
            errThread.start();
            // 当前线程读 stdout。
            ByteArrayOutputStream outBuf = new ByteArrayOutputStream();
            // 同样用 8KB 缓冲。
            try (InputStream is = proc.getInputStream()) {
                // 读取缓冲。
                byte[] buf = new byte[8192];
                // 每次读到的字节数。
                int n;
                // 循环到 EOF。
                while ((n = is.read(buf)) > 0) {
                    // 累加输出。
                    outBuf.write(buf, 0, n);
                }
            }
            // 等待进程结束，返回值表示是否在超时前退出。
            boolean done = proc.waitFor(Math.max(1000, timeoutMs - (System.currentTimeMillis() - start)), TimeUnit.MILLISECONDS);
            // 超时则强杀，并按失败处理。
            if (!done) {
                // 强制终止。
                proc.destroyForcibly();
                // 等它真正退出，避免僵尸进程。
                proc.waitFor(2, TimeUnit.SECONDS);
                // 返回 -1 表示超时。
                return new Result(-1, outBuf.toByteArray(), "命令超时：" + String.join(" ", cmd));
            }
            // 等排空线程把剩余 stderr 读完（最多 2 秒）。
            errThread.join(2000);
            // 返回退出码与输出。
            return new Result(proc.exitValue(), outBuf.toByteArray(), new String(errBuf.toByteArray(), StandardCharsets.UTF_8));
        } catch (IOException e) {
            // 可执行文件不存在/无权限等。
            return new Result(-1, new byte[0], "执行失败：" + e.getMessage());
        } catch (InterruptedException e) {
            // 线程被中断（例如容器关闭），恢复中断标记并按失败返回。
            Thread.currentThread().interrupt();
            // 尽量杀掉子进程。
            if (proc != null) {
                proc.destroyForcibly();
            }
            // 返回失败。
            return new Result(-1, new byte[0], "执行被中断");
        }
    }

    /**
     * 实测编码器是否真的可用：用 1 帧黑画面真正编码一次。
     *
     * <p>为什么必须实测：显卡驱动/硬件不匹配时，编码器虽然出现在 {@code -encoders} 列表里，
     * 初始化仍会失败；只有真编一次才敢自动回退 CPU。</p>
     */
    public static boolean probeEncoder(String encoder, int width, int height) {
        // 找不到 ffmpeg 就谈不上可用。
        String ffmpeg = findFfmpeg();
        // 未找到返回 false。
        if (ffmpeg == null) {
            return false;
        }
        // 宽高至少 2 像素，避免 yuv420p 因奇数尺寸报错。
        int w = Math.max(2, width & ~1);
        // 高度同理。
        int h = Math.max(2, height & ~1);
        // 用 lavfi 造 0.1 秒黑画面，编码 1 帧到 null 输出。
        List<String> cmd = withBase(ffmpeg, "-v", "error", "-f", "lavfi", "-i",
                "color=c=black:s=" + w + "x" + h + ":r=1:d=0.1",
                "-frames:v", "1", "-c:v", encoder, "-pix_fmt", "yuv420p", "-f", "null", "-");
        // 15 秒超时：显卡编码器初始化通常 1 秒内完成。
        Result r = run(cmd, 15000);
        // 退出码 0 才算可用。
        return r.ok();
    }

    /**
     * 按“用户偏好 → 显卡 → CPU”顺序给出编码器候选列表。
     *
     * @param pref auto/cpu/nvenc/qsv/amf
     * @param hevc true 选 HEVC，false 选 H.264
     */
    public static List<String> encoderCandidates(String pref, boolean hevc) {
        // 前缀：HEVC 是 hevc_，H.264 是 h264_。
        String prefix = hevc ? "hevc_" : "h264_";
        // CPU 兜底编码器（libx265/libx264 是 ffmpeg 内置的软件编码器，兼容性最好）。
        String cpu = hevc ? "libx265" : "libx264";
        // 归一化偏好值。
        String p = pref == null ? "auto" : pref.trim().toLowerCase();
        // 用 LinkedHashSet 天然去重并保序。
        LinkedHashSet<String> set = new LinkedHashSet<>();
        // 只要不是强制 CPU，就按显卡顺序尝试。
        if (!"cpu".equals(p)) {
            // 自动模式尝试全部三家显卡。
            boolean auto = "auto".equals(p);
            // NVIDIA 硬件编码。
            if (auto || "nvenc".equals(p)) {
                set.add(prefix + "nvenc");
            }
            // Intel QuickSync。
            if (auto || "qsv".equals(p)) {
                set.add(prefix + "qsv");
            }
            // AMD AMF。
            if (auto || "amf".equals(p)) {
                set.add(prefix + "amf");
            }
        }
        // CPU 永远在最后兜底。
        set.add(cpu);
        // 转成 List 返回。
        return new ArrayList<>(set);
    }

    /**
     * 把 0/1/2 三档质量翻译成 CRF（CPU 编码器）或码率（显卡编码器）。
     */
    public static List<String> qualityArgs(String encoder, int quality) {
        // 质量钳制到 0~2。
        int q = Math.max(0, Math.min(2, quality));
        // 结果参数。
        List<String> args = new ArrayList<>();
        // libx264/libx265 用固定质量 CRF（数值越小越好）。
        if (encoder.startsWith("libx")) {
            // CRF 表：H.265 同画质下 CRF 比 H.264 高 2~5，所以分开取值。
            int[] crfTable = "libx265".equals(encoder) ? new int[]{20, 26, 30} : new int[]{18, 23, 28};
            // preset medium 兼顾速度与压缩率。
            args.add("-preset");
            // 中等预设。
            args.add("medium");
            // CRF 是“恒定质量”模式：数值越小画质越高、文件越大。
            args.add("-crf");
            // 取值。
            args.add(String.valueOf(crfTable[q]));
        } else {
            // 显卡编码器统一用码率，兼容性最好（不同厂家 CRF 行为不一致）。
            args.add("-b:v");
            // 三档码率。
            args.add(new String[]{"10M", "6M", "3M"}[q]);
        }
        // 返回参数列表。
        return args;
    }

    /**
     * 抽取一帧并直接缩放到“列×行”的 RGB24 原始数据（每像素 3 字节）。
     *
     * <p>预览/保存 PNG/导出 TXT 都走这里：让 ffmpeg 完成解码与缩放，
     * Java 只做字符画渲染，避免自己实现解码器。</p>
     *
     * @param input   源媒体绝对路径
     * @param seconds 取帧时间点（秒）
     * @param columns 目标宽（字符列数）
     * @param rows    目标高（字符行数）
     * @return 长度 columns*rows*3 的字节数组；失败返回空数组
     */
    public static byte[] grabFrame(String input, double seconds, int columns, int rows) {
        // 找不到 ffmpeg 就无法抽帧。
        String ffmpeg = findFfmpeg();
        // 未找到返回空。
        if (ffmpeg == null) {
            return new byte[0];
        }
        // 参数校验：宽高必须为正。
        if (columns <= 0 || rows <= 0) {
            return new byte[0];
        }
        // -ss 放在 -i 之前是快速定位（跳到最近关键帧），对预览足够精确。
        List<String> cmd = withBase(ffmpeg, "-v", "error",
                "-ss", String.format(java.util.Locale.ROOT, "%.3f", Math.max(0, seconds)),
                "-i", input,
                "-map", "0:v:0", "-an",
                "-frames:v", "1",
                "-vf", "scale=" + columns + ":" + rows + ":flags=lanczos",
                "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1");
        // 单帧抽取给 60 秒超时：4K 视频 seek 可能稍慢。
        Result r = run(cmd, 60000);
        // 期望字节数。
        int need = columns * rows * 3;
        // 输出长度不足说明抽帧失败。
        if (!r.ok() || r.out.length < need) {
            return new byte[0];
        }
        // 只取第一帧所需字节（-frames:v 1 一般正好，稳妥起见截断）。
        byte[] frame = new byte[need];
        // 拷贝。
        System.arraycopy(r.out, 0, frame, 0, need);
        // 返回原始 RGB。
        return frame;
    }

    /**
     * 把 RGB24 原始字节转换成 0xRRGGBB 的 int 数组，供渲染引擎使用。
     */
    public static int[] rgbToPixels(byte[] raw, int count) {
        // 结果数组。
        int[] px = new int[count];
        // 逐像素打包。
        for (int i = 0; i < count; i++) {
            // 三个字节分别是 R、G、B；& 0xFF 转无符号。
            int r = raw[i * 3] & 0xFF;
            int g = raw[i * 3 + 1] & 0xFF;
            int b = raw[i * 3 + 2] & 0xFF;
            // 打包成 0xRRGGBB，与 BufferedImage.getRGB 的格式一致。
            px[i] = (r << 16) | (g << 8) | b;
        }
        // 返回打包结果。
        return px;
    }

    /**
     * 供页面展示的 ffmpeg 状态文本（版本号 + 路径）。
     */
    public static String ffmpegStatus() {
        // 定位 ffmpeg。
        String ffmpeg = findFfmpeg();
        // 未找到给出明确提示，引导用户放置 ffmpeg。
        if (ffmpeg == null) {
            return "未找到 ffmpeg（请把 ffmpeg 放到项目 ffmpeg/bin 或设置 XU_FFMPEG）";
        }
        // 取版本首行（-version 的第一次行包含版本号）。
        Result r = run(withBase(ffmpeg, "-version"), 10000);
        // 解析首行。
        String firstLine = r.err.isEmpty() ? "" : r.err;
        // 有些构建把版本打到 stderr，有些打到 stdout，这里兜底取 stdout。
        if (firstLine.isEmpty()) {
            firstLine = new String(r.out, StandardCharsets.UTF_8);
        }
        // 只保留第一行，避免页面上刷一大段编译信息。
        int nl = firstLine.indexOf('\n');
        // 截断。
        String ver = nl > 0 ? firstLine.substring(0, nl) : firstLine;
        // 组合路径与版本。
        return ver.trim() + "  |  " + ffmpeg;
    }

    /**
     * 一次命令执行的结果：退出码 + 标准输出 + 标准错误。
     */
    public static final class Result {
        /**
         * 进程退出码；-1 表示启动失败或超时被强杀。
         */
        public final int code;
        /**
         * 标准输出字节（可能有二进制，例如 rawvideo）。
         */
        public final byte[] out;
        /**
         * 标准错误文本（已按 UTF-8 解码）。
         */
        public final String err;

        /**
         * 简单构造：三个字段一次给全。
         */
        Result(int code, byte[] out, String err) {
            // 赋值。
            this.code = code;
            // 赋值（null 归一成空数组，避免调用方判空）。
            this.out = out == null ? new byte[0] : out;
            // 赋值（null 归一成空串）。
            this.err = err == null ? "" : err;
        }

        /**
         * 是否成功（退出码 0 才叫成功）。
         */
        public boolean ok() {
            // 直接比较退出码。
            return code == 0;
        }
    }
}
