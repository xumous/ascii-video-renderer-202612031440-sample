package xyx.core;

// 徐某 ASCII 视频工坊 · Java 核心引擎
// 负责：FFmpeg 定位、媒体探测、字符画渲染、文本导出、健壮的字符视频导出。
// 与 Python / Node / C# 版本共用同一套 48 级梯度与 4x8 字符格算法。

import java.awt.image.BufferedImage; // 位图
import java.io.*; // 流与文件
import java.nio.charset.StandardCharsets; // UTF-8
import java.nio.file.*; // 路径
import java.util.*; // 集合
import java.util.concurrent.CancellationException; // 取消
import java.util.concurrent.atomic.AtomicBoolean; // 取消标志
import java.util.regex.*; // 正则
import javax.imageio.ImageIO; // 保存 PNG

/**
 * 徐某 ASCII 引擎（Java 版）。
 */
public final class XuEngine { // 核心类
    public static final int CELL_W = 4, CELL_H = 8; // 字符格
    public static final int MIN_COLS = 10, MAX_COLS = 800; // 列数
    public static final int MIN_FPS = 1, MAX_FPS = 60; // 帧率

    private XuEngine() {
    } // 工具类不实例化

    /**
     * 程序目录：由启动脚本通过 -Dxyx.home 指定，缺省为当前目录。
     */
    public static Path appDir() { // 程序目录
        String h = System.getProperty("xyx.home", ""); // 启动参数
        if (!h.isEmpty()) return Paths.get(h).toAbsolutePath().normalize(); // 显式指定
        try { // 从 jar 自身位置推断
            Path p = Paths.get(XuEngine.class.getProtectionDomain().getCodeSource().getLocation().toURI()); // jar/classes 位置
            if (Files.isRegularFile(p)) p = p.getParent(); // jar 的上一级
            return p.toAbsolutePath().normalize(); // 规范化
        } catch (Exception e) {
            return Paths.get(".").toAbsolutePath().normalize();
        } // 兜底
    }

    /**
     * 内置工具释放目录（SFX 解压后的运行时目录）。
     */
    public static Path runtimeDir() { // 运行时目录
        Path p = appDir().resolve("XyxAscii_java_runtime"); // 唯一名
        try {
            Files.createDirectories(p);
        } catch (IOException e) { /* 忽略 */ } // 建目录
        return p; // 返回
    }

    /**
     * 定位 ffmpeg：环境变量 → 运行时目录 → 程序目录 → 常见目录 → PATH。
     */
    public static String findFfmpeg() { // 查找
        String env = System.getenv("XYX_FFMPEG"); // 环境变量
        if (env != null && Files.isRegularFile(Paths.get(env))) return env; // 有效
        String exe = isWindows() ? "ffmpeg.exe" : "ffmpeg"; // 平台名
        List<Path> cands = new ArrayList<>(); // 候选
        cands.add(runtimeDir().resolve(exe)); // 运行时
        cands.add(appDir().resolve(exe)); // 同级
        cands.add(appDir().resolve("ffmpeg").resolve("bin").resolve(exe)); // 绿色包
        if (isWindows()) cands.add(Paths.get("C:/ffmpeg/bin/ffmpeg.exe")); // 常见
        for (Path p : cands) if (Files.isRegularFile(p)) return p.toString(); // 命中
        String path = System.getenv("PATH"); // PATH
        if (path != null) for (String d : path.split(File.pathSeparator)) { // 遍历
            Path p = Paths.get(d.trim()).resolve(exe); // 候选
            if (Files.isRegularFile(p)) return p.toString(); // 命中
        }
        return ""; // 未找到
    }

    /**
     * 查找同目录或 PATH 中的工具。
     */
    public static String findTool(String name) { // 查找
        String exe = isWindows() ? name + ".exe" : name; // 平台名
        String ff = findFfmpeg(); // ffmpeg
        if (!ff.isEmpty()) { // 同目录
            Path p = Paths.get(ff).getParent().resolve(exe); // 候选
            if (Files.isRegularFile(p)) return p.toString(); // 命中
        }
        String path = System.getenv("PATH"); // PATH
        if (path != null) for (String d : path.split(File.pathSeparator)) { // 遍历
            Path p = Paths.get(d.trim()).resolve(exe); // 候选
            if (Files.isRegularFile(p)) return p.toString(); // 命中
        }
        return ""; // 没有
    }

    private static boolean isWindows() {
        return System.getProperty("os.name", "").toLowerCase().contains("win");
    } // 平台

    /**
     * 运行进程并收集输出。
     */
    private static String[] run(String exe, List<String> args, int timeoutMs) { // 运行
        try { // 捕获
            ProcessBuilder pb = new ProcessBuilder(); // 构建器
            pb.command(new ArrayList<String>() {{
                add(exe);
                addAll(args);
            }}); // 命令（双括号初始化）
            pb.redirectErrorStream(true); // 合并输出
            Process p = pb.start(); // 启动
            ByteArrayOutputStream bos = new ByteArrayOutputStream(); // 缓冲
            Thread t = new Thread(() -> {
                try {
                    p.getInputStream().transferTo(bos);
                } catch (IOException e) {
                }
            }); // 读线程
            t.start(); // 启动
            boolean done = p.waitFor(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS); // 等待
            if (!done) p.destroyForcibly(); // 超时强杀
            t.join(2000); // 等读完
            return new String[]{done ? String.valueOf(p.exitValue()) : "-1", bos.toString(StandardCharsets.UTF_8)}; // 返回
        } catch (Exception e) {
            return new String[]{"-1", e.getMessage()};
        } // 失败
    }

    /**
     * 探测媒体：统一解析 ffmpeg -i 文本（兼容只有 ffmpeg 的机器）。
     */
    public static MediaInfo probe(String file) { // 探测
        MediaInfo info = new MediaInfo(); // 结果
        String ff = findFfmpeg(); // ffmpeg
        if (ff.isEmpty()) {
            info.error = "未找到 ffmpeg";
            return info;
        } // 无工具
        String[] r = run(ff, Arrays.asList("-hide_banner", "-nostdin", "-i", file), 25000); // 只读
        String text = r[1]; // 输出
        Matcher dm = Pattern.compile("Duration:\\s*(\\d+):(\\d{1,2}):(\\d{1,2}(?:[.,]\\d+)?)").matcher(text); // 时长
        if (dm.find())
            info.duration = Integer.parseInt(dm.group(1)) * 3600 + Integer.parseInt(dm.group(2)) * 60 + Double.parseDouble(dm.group(3).replace(',', '.')); // 秒
        info.hasAudio = text.contains("Audio:"); // 音频
        for (String line : text.split("\\R")) { // 找视频流
            if (line.contains("Video:") && !line.contains("attached pic")) { // 跳过封面
                Matcher sm = Pattern.compile("(\\d{2,5})x(\\d{2,5})(?=[\\s,\\[(]|$)").matcher(line); // 分辨率
                if (sm.find()) {
                    info.width = Integer.parseInt(sm.group(1));
                    info.height = Integer.parseInt(sm.group(2));
                    break;
                } // 记录
            }
        }
        Matcher rm = Pattern.compile("rotation\\s+of\\s+(-?\\d+(?:\\.\\d+)?)\\s+degrees").matcher(text); // 旋转
        if (rm.find() && Math.abs(Math.round(Double.parseDouble(rm.group(1)))) % 180 != 0) {
            int t = info.width;
            info.width = info.height;
            info.height = t;
        } // 交换
        if (info.width <= 0) info.error = "文件中没有可用的视频流"; // 失败
        return info; // 返回
    }

    /**
     * 按比例算字符行数。
     */
    public static int cellRows(int w, int h, int cols) { // 行数
        w = Math.max(1, w);
        h = Math.max(1, h); // 防零
        cols = Math.max(MIN_COLS, Math.min(MAX_COLS, cols)); // 夹紧
        return Math.max(1, (int) Math.round(cols * (double) h * CELL_W / (w * (double) CELL_H))); // 公式
    }

    /**
     * 颜色缩放：保持色相调到目标亮度。
     */
    private static int[] scale(int r, int g, int b, double ty) { // 颜色
        double y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0; // 亮度
        if (y < 1e-6) return new int[]{0, 0, 0}; // 纯黑
        double s = ty / y, rr = r * s, gg = g * s, bb = b * s; // 缩放
        double peak = Math.max(rr, Math.max(gg, bb)); // 峰值
        if (peak > 255) {
            double k = 255.0 / peak;
            rr *= k;
            gg *= k;
            bb *= k;
        } // 压回
        return new int[]{clamp((int) Math.round(rr)), clamp((int) Math.round(gg)), clamp((int) Math.round(bb))}; // 取整
    }

    private static int clamp(int v) {
        return Math.max(0, Math.min(255, v));
    } // 夹紧

    /**
     * 渲染网格为字符画位图。
     */
    public static BufferedImage render(byte[] rgb, int cols, int rows, boolean fill) { // 渲染
        int W = cols * CELL_W, H = rows * CELL_H; // 尺寸
        BufferedImage img = new BufferedImage(W, H, BufferedImage.TYPE_INT_RGB); // 位图
        int[] px = new int[W * H]; // 像素
        for (int cy = 0; cy < rows; cy++) { // 逐格行
            for (int cx = 0; cx < cols; cx++) { // 逐格列
                int si = (cy * cols + cx) * 3; // 源下标
                int r = rgb[si] & 255, g = rgb[si + 1] & 255, b = rgb[si + 2] & 255; // 源色
                double y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0; // 亮度
                int gi = XuFont.LUT[clamp((int) Math.round(y * 255))]; // 梯度
                double cov = XuFont.COVER[gi]; // 覆盖率
                double fgY = Math.min(1.0, y + 0.26); // 前景亮度
                int[] fg = scale(r, g, b, fgY); // 前景色
                int[] bg = new int[]{0, 0, 0}; // 背景
                if (fill) {
                    double bgY = Math.max(0, Math.min(1, (y - cov * fgY) / Math.max(1e-6, 1 - cov)));
                    bg = scale(r, g, b, bgY);
                } // 反推
                int base = gi * 32; // 字形起点
                for (int py = 0; py < CELL_H; py++) { // 格内行
                    int off = (cy * CELL_H + py) * W + cx * CELL_W; // 目标行
                    for (int pxi = 0; pxi < CELL_W; pxi++) { // 格内列
                        double a = XuFont.GLYPHS[base + py * CELL_W + pxi] / 255.0; // 透明度
                        int rr = (int) Math.round(bg[0] + (fg[0] - bg[0]) * a); // R
                        int gg = (int) Math.round(bg[1] + (fg[1] - bg[1]) * a); // G
                        int bb = (int) Math.round(bg[2] + (fg[2] - bg[2]) * a); // B
                        px[off + pxi] = (rr << 16) | (gg << 8) | bb; // 合成
                    }
                }
            }
        }
        img.setRGB(0, 0, W, H, px, 0, W); // 写入
        return img; // 返回
    }

    /**
     * 文本字符画。
     */
    public static String textArt(byte[] rgb, int cols, int rows) { // 文本
        StringBuilder sb = new StringBuilder((cols + 1) * rows); // 缓冲
        for (int y = 0; y < rows; y++) { // 行
            for (int x = 0; x < cols; x++) { // 列
                int i = (y * cols + x) * 3; // 下标
                int lum = clamp((int) Math.round(0.2126 * (rgb[i] & 255) + 0.7152 * (rgb[i + 1] & 255) + 0.0722 * (rgb[i + 2] & 255))); // 亮度
                sb.append(XuFont.RAMP.charAt(XuFont.LUT[lum])); // 字符
            }
            sb.append('\n'); // 换行
        }
        return sb.toString(); // 返回
    }

    /**
     * 解码一帧。
     */
    public static byte[] decodeFrame(String file, int cols, int rows, double seek) throws IOException { // 单帧
        String ff = findFfmpeg(); // ffmpeg
        if (ff.isEmpty()) throw new IOException("未找到 ffmpeg"); // 必须
        List<String> args = new ArrayList<>(Arrays.asList("-hide_banner", "-nostdin", "-v", "error")); // 基础
        if (seek > 0) {
            args.add("-ss");
            args.add(String.format(Locale.ROOT, "%.3f", seek));
        } // 跳转
        args.addAll(Arrays.asList("-i", file, "-map", "0:v:0", "-frames:v", "1", "-vf", "scale=" + cols + ":" + rows + ":flags=lanczos", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")); // 一帧
        ProcessBuilder pb = new ProcessBuilder(); // 构建器
        pb.command(new ArrayList<String>() {{
            add(ff);
            addAll(args);
        }}); // 命令
        pb.redirectError(ProcessBuilder.Redirect.DISCARD); // 丢弃错误
        Process p = pb.start(); // 启动
        int need = cols * rows * 3; // 需要字节
        byte[] buf = new byte[need]; // 缓冲
        try (InputStream in = p.getInputStream()) {
            int off = 0;
            while (off < need) {
                int n = in.read(buf, off, need - off);
                if (n <= 0) break;
                off += n;
            }
        } // 读满
        p.destroy(); // 结束
        return buf; // 返回
    }

    /**
     * 不覆盖已有文件的输出路径。
     */
    public static String uniqueOutput(String path) { // 唯一名
        Path p = Paths.get(path); // 路径
        if (!Files.exists(p)) return path; // 不存在
        String name = p.getFileName().toString(); // 文件名
        int dot = name.lastIndexOf('.'); // 扩展名位置
        String stem = dot > 0 ? name.substring(0, dot) : name; // 主名
        String ext = dot > 0 ? name.substring(dot) : ""; // 扩展
        for (int i = 1; i < 10000; i++) {
            Path c = p.resolveSibling(stem + " (" + i + ")" + ext);
            if (!Files.exists(c)) return c.toString();
        } // 找空位
        return p.resolveSibling(stem + "-" + System.currentTimeMillis() + ext).toString(); // 兜底
    }

    /**
     * 质量参数。
     */
    private static void addQuality(List<String> args, String enc, int q) { // 质量
        q = Math.max(0, Math.min(2, q)); // 夹紧
        if (enc.startsWith("libx")) {
            int crf = enc.equals("libx265") ? new int[]{20, 26, 30}[q] : new int[]{18, 23, 28}[q];
            args.addAll(Arrays.asList("-preset", "medium", "-crf", String.valueOf(crf)));
            return;
        } // 软编码
        if (enc.equals("mpeg4")) {
            args.addAll(Arrays.asList("-q:v", new String[]{"2", "4", "6"}[q]));
            return;
        } // 原生
        args.addAll(Arrays.asList("-b:v", new String[]{"10M", "6M", "3M"}[q])); // 硬件
    }

    /**
     * 编码器候选。
     */
    public static List<String> encoderCandidates(String pref, boolean hevc) { // 候选
        pref = pref == null ? "auto" : pref.toLowerCase(Locale.ROOT); // 归一化
        String p = hevc ? "hevc_" : "h264_"; // 前缀
        LinkedHashSet<String> set = new LinkedHashSet<>(); // 去重有序
        if (!pref.equals("cpu")) {
            if (pref.equals("auto") || pref.equals("nvenc")) set.add(p + "nvenc");
            if (pref.equals("auto") || pref.equals("qsv")) set.add(p + "qsv");
            if (pref.equals("auto") || pref.equals("amf")) set.add(p + "amf");
        } // 硬件
        set.add(hevc ? "libx265" : "libx264"); // 软编码
        set.add("mpeg4"); // 兜底
        return new ArrayList<>(set); // 返回
    }

    /**
     * 探测编码器。
     */
    private static boolean probeEncoder(String ff, String enc, int w, int h) { // 探测
        String size = Math.max(2, w) + "x" + Math.max(2, h); // 尺寸
        String[] r = run(ff, Arrays.asList("-hide_banner", "-v", "error", "-f", "lavfi", "-i", "color=c=black:s=" + size + ":r=1:d=0.1", "-frames:v", "1", "-c:v", enc, "-pix_fmt", "yuv420p", "-f", "null", "-"), 15000); // 一帧
        return "0".equals(r[0]); // 结果
    }

    /**
     * 读取日志尾部。
     */
    private static String tail(Path p, int n) { // 日志
        try {
            String s = Files.readString(p, StandardCharsets.UTF_8).trim();
            return s.length() > n ? s.substring(s.length() - n) : s;
        } catch (Exception e) {
            return "";
        } // 尾部
    }

    /**
     * 导出字符视频（修复版）。
     */
    public static Object[] export(Config cfg, Progress progress, AtomicBoolean cancel) { // 导出
        if (progress == null) progress = (a, b, c) -> {
        }; // 默认
        String ff = cfg.ffmpeg.isEmpty() ? findFfmpeg() : cfg.ffmpeg; // ffmpeg
        if (ff.isEmpty()) return new Object[]{false, "未找到 ffmpeg", 0}; // 没工具
        if (!Files.isRegularFile(Paths.get(cfg.input)))
            return new Object[]{false, "输入视频不存在：" + cfg.input, 0}; // 源缺失
        MediaInfo info = probe(cfg.input); // 探测
        if (info.width <= 0) return new Object[]{false, "无法读取视频信息：" + info.error, 0}; // 失败
        int cols = Math.max(MIN_COLS, Math.min(MAX_COLS, cfg.columns)); // 列
        int rows = cellRows(info.width, info.height, cols); // 行
        int W = cols * CELL_W, H = rows * CELL_H; // 尺寸
        int fps = Math.max(MIN_FPS, Math.min(MAX_FPS, cfg.fps)); // 帧率
        int frameBytes = cols * rows * 3; // 帧字节
        int expected = info.duration > 0 ? (int) Math.round(info.duration * fps) : 0; // 期望
        String target = uniqueOutput(cfg.output); // 不覆盖
        String ext = cfg.mkv ? ".mkv" : ".mp4"; // 扩展
        Path tpath = Paths.get(target); // 目标
        Path temp = tpath.resolveSibling("." + stripExt(tpath.getFileName().toString()) + "-ascii-" + Long.toHexString(System.nanoTime()) + ext); // 临时
        Path decLog, encLog; // 日志文件
        try {
            decLog = Files.createTempFile("xyx-dec", ".log");
            encLog = Files.createTempFile("xyx-enc", ".log");
        } // 创建
        catch (IOException e) {
            return new Object[]{false, "无法创建日志文件：" + e.getMessage(), 0};
        } // 失败
        boolean withAudio = cfg.audio && info.hasAudio; // 音频
        List<String> failures = new ArrayList<>(); // 失败
        for (String enc : encoderCandidates(cfg.encoder, cfg.hevc)) { // 尝试
            if (cancel.get()) return new Object[]{false, "已取消导出", 0}; // 取消
            progress.report(0, Math.max(1, expected), "正在检测编码器 " + enc); // 提示
            if (!probeEncoder(ff, enc, W, H)) {
                failures.add(enc + " 不可用");
                continue;
            } // 不可用
            progress.report(0, Math.max(1, expected), "使用 " + enc + " 导出（" + cols + " 列 × " + rows + " 行）"); // 提示
            List<String> decArgs = new ArrayList<>(Arrays.asList("-hide_banner", "-nostdin", "-v", "error", "-i", cfg.input, "-map", "0:v:0", "-an", "-vf", "scale=" + cols + ":" + rows + ":flags=lanczos,fps=" + fps, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")); // 解码
            List<String> encArgs = new ArrayList<>(Arrays.asList("-hide_banner", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", W + "x" + H, "-r", String.valueOf(fps), "-i", "pipe:0")); // 编码
            if (withAudio)
                encArgs.addAll(Arrays.asList("-i", cfg.input, "-map", "0:v:0", "-map", "1:a:0?", "-c:a", "aac", "-b:a", "192k", "-af", "apad", "-shortest")); // 关键修复：apad
            else encArgs.addAll(Arrays.asList("-map", "0:v:0")); // 无音频
            encArgs.addAll(Arrays.asList("-c:v", enc));
            addQuality(encArgs, enc, cfg.quality); // 编码器
            encArgs.addAll(Arrays.asList("-pix_fmt", "yuv420p")); // 像素格式
            if (cfg.hevc && !cfg.mkv) encArgs.addAll(Arrays.asList("-tag:v", "hvc1")); // 标签
            if (!cfg.mkv) encArgs.addAll(Arrays.asList("-movflags", "+faststart")); // 快启
            encArgs.addAll(Arrays.asList("-f", cfg.mkv ? "matroska" : "mp4", temp.toString())); // 输出
            Process dec = null, encp = null; // 进程
            try { // 全流程
                ProcessBuilder pbd = new ProcessBuilder();
                pbd.command(new ArrayList<String>() {{
                    add(ff);
                    addAll(decArgs);
                }});
                pbd.redirectError(decLog.toFile());
                pbd.redirectOutput(ProcessBuilder.Redirect.PIPE); // 解码
                ProcessBuilder pbe = new ProcessBuilder();
                pbe.command(new ArrayList<String>() {{
                    add(ff);
                    addAll(encArgs);
                }});
                pbe.redirectError(encLog.toFile()); // 编码
                dec = pbd.start();
                encp = pbe.start(); // 启动
                InputStream in = dec.getInputStream();
                OutputStream out = encp.getOutputStream(); // 流
                byte[] frame = new byte[frameBytes]; // 帧
                int frames = 0;
                long last = 0; // 计数
                while (true) { // 逐帧
                    if (cancel.get()) throw new CancellationException(); // 取消
                    int got = 0; // 已读
                    while (got < frameBytes) {
                        int n = in.read(frame, got, frameBytes - got);
                        if (n <= 0) break;
                        got += n;
                    } // 读满
                    if (got < frameBytes) break; // 结束
                    BufferedImage art = render(frame, cols, rows, cfg.fill); // 渲染
                    int[] px = art.getRGB(0, 0, W, H, null, 0, W); // 取像素
                    byte[] line = new byte[W * 3]; // RGB 行
                    for (int yy = 0; yy < H; yy++) { // 逐行
                        for (int xx = 0; xx < W; xx++) {
                            int v = px[yy * W + xx];
                            line[xx * 3] = (byte) (v >> 16);
                            line[xx * 3 + 1] = (byte) (v >> 8);
                            line[xx * 3 + 2] = (byte) v;
                        } // 转 RGB
                        out.write(line); // 写
                    }
                    frames++; // 计数
                    long now = System.currentTimeMillis(); // 当前
                    if (now - last > 400) {
                        progress.report(frames, Math.max(1, expected == 0 ? frames : expected), "正在渲染第 " + frames + " 帧");
                        last = now;
                    } // 进度
                }
                out.close(); // 结束
                dec.waitFor(); // 等解码
                if (dec.exitValue() != 0) throw new IOException("视频解码失败：" + tail(decLog, 400)); // 失败
                long waitMs = Math.max(120000, Math.min(7200000, (long) (frames / (double) Math.max(1, fps) * 6000 + 60000))); // 预算
                if (!encp.waitFor(waitMs, java.util.concurrent.TimeUnit.MILLISECONDS))
                    throw new IOException("等待编码器完成超时"); // 超时
                if (encp.exitValue() != 0) throw new IOException("视频编码失败：" + tail(encLog, 400)); // 失败
                if (!Files.exists(temp) || Files.size(temp) < 1024)
                    throw new IOException("编码器没有生成有效文件"); // 无效
                if (expected > 0 && frames < expected * 0.98)
                    throw new IOException("画面只导出了 " + frames + "/" + expected + " 帧，已中止，避免假报完成"); // 关键校验
                Files.move(temp, Paths.get(target), StandardCopyOption.REPLACE_EXISTING); // 改名（目标已保证不存在）
                progress.report(Math.max(frames, expected), Math.max(frames, expected), "导出完成，共 " + frames + " 帧"); // 完成
                return new Object[]{true, "导出成功：" + target + "（" + enc + "，" + frames + " 帧）", frames}; // 成功
            } catch (Exception e) { // 失败
                failures.add(enc + " 失败：" + e.getMessage()); // 记录
                if (dec != null) dec.destroyForcibly(); // 清理
                if (encp != null) encp.destroyForcibly(); // 清理
                try {
                    Files.deleteIfExists(temp);
                } catch (IOException x) {
                } // 删半成品
                if (cancel.get()) return new Object[]{false, "已取消导出", 0}; // 取消
            } finally { // 收尾
                try {
                    Files.deleteIfExists(decLog);
                } catch (IOException x) {
                } // 删日志
                try {
                    Files.deleteIfExists(encLog);
                } catch (IOException x) {
                } // 删日志
            }
        }
        return new Object[]{false, "所有编码器均失败：\n" + String.join("\n", failures), 0}; // 全失败
    }

    private static String stripExt(String name) {
        int i = name.lastIndexOf('.');
        return i > 0 ? name.substring(0, i) : name;
    } // 去扩展名

    /**
     * 保存 PNG。
     */
    public static void savePng(BufferedImage img, String path) throws IOException {
        ImageIO.write(img, "png", new File(path));
    } // 保存

    /**
     * 进度回调。
     */
    public interface Progress {
        void report(int current, int total, String message);
    } // 函数式接口

    /**
     * 视频元信息。
     */
    public static final class MediaInfo { // 元信息
        public int width, height; // 尺寸
        public double duration; // 时长
        public boolean hasAudio; // 音频
        public String error = ""; // 错误
    }

    /**
     * 导出参数。
     */
    public static final class Config { // 配置
        public String input = "", output = "", ffmpeg = ""; // 路径
        public int columns = 300, fps = 24, quality = 1; // 参数
        public String encoder = "auto"; // 编码器
        public boolean hevc, mkv, audio = true, fill = true; // 开关
    }
}
