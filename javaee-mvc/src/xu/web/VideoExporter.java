package xu.web;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * 徐某字符视频导出器（Java EE 网页版）：解码进程 → 服务端渲染 → 编码进程 的流式管道。
 * <p>
 * 为什么必须这样写（对应 SPEC 第 3 节“长视频被截断”的强制修复）：
 * 1. 音频用 -af apad（无限补静音）再配 -shortest，让输出长度由“视频帧”决定，
 * 而不是由较短的音轨决定 —— 这是原版长视频被砍断的直接原因；
 * 2. 全部帧写进同目录临时文件，成功后才原子改名；目标同名自动追加 _1/_2…，绝不覆盖；
 * 3. 逐帧计数（long，64 位），解码结束后校验“实际帧数 ≥ 期望帧数×0.98”，
 * 不足就删临时文件并报“导出中断”，绝不报告“已完成”；
 * 4. 导出完再用 ffprobe 读一次产物时长，与 帧数/帧率 比对（容差 1.5% 或 0.5 秒）；
 * 5. 逐帧流式处理，不缓存整段视频，长视频也不会把 Tomcat 内存撑爆；
 * 6. 只在 stdin 阻塞写入形成背压，捕获管道断开；异常立即杀掉两个子进程并清理临时文件；
 * 取消导出同样走“杀进程 + 删临时文件”，绝不留下半成品。
 * <p>
 * 与桌面版唯一的差别：进度通过回调写进 ExportJob，由 HTTP 轮询读取；取消用 AtomicBoolean。
 */
public final class VideoExporter {

    /**
     * 工具类不需要实例。
     */
    private VideoExporter() {
    }

    /**
     * 执行导出。成功返回结果；失败抛 ExportException；用户取消抛 CancelledException。
     */
    public static Result export(Config cfg, Progress progress, AtomicBoolean cancel)
            throws ExportException, CancelledException {
        // 参数基本校验：输入必须是真实存在的文件。
        if (cfg == null || cfg.inputPath == null || cfg.inputPath.isEmpty()
                || !new File(cfg.inputPath).isFile()) {
            // 提示用户重新选择输入。
            throw new ExportException("输入视频不存在：" + (cfg == null ? "" : cfg.inputPath));
        }
        // 输出路径不能为空。
        if (cfg.outputPath == null || cfg.outputPath.trim().isEmpty()) {
            // 空路径无法导出。
            throw new ExportException("输出文件路径为空");
        }
        // 输入文件对象（绝对路径）。
        File inFile = new File(cfg.inputPath).getAbsoluteFile();
        // 输出文件对象（绝对路径）。
        File outAbs = new File(cfg.outputPath.trim()).getAbsoluteFile();
        // 输出不能覆盖输入本身（否则会把源视频写坏）。
        if (inFile.equals(outAbs)) {
            // 明确提示换名字。
            throw new ExportException("输出文件不能与原视频相同");
        }
        // 定位 ffmpeg。
        String ffmpeg = FFmpegTools.findFFmpeg();
        // 没有 ffmpeg 无法编码。
        if (ffmpeg.isEmpty()) {
            // 提示页面手动指定路径。
            throw new ExportException("未找到 ffmpeg，无法导出视频");
        }
        // 读源视频信息（分辨率、时长、是否有音轨）。
        MediaInfo info = FFmpegTools.probeMedia(cfg.inputPath);
        // 读不到分辨率就没法算字符行数。
        if (!info.isValid()) {
            // 把内部错误原因带给用户。
            throw new ExportException("无法读取视频信息：" + info.error);
        }
        // 列数裁剪到合法范围，避免 0 列或超大列。
        int columns = Math.max(XuMouAsciiEngine.MIN_COLUMNS,
                Math.min(XuMouAsciiEngine.MAX_COLUMNS, cfg.columns));
        // 行数按 4×8 字符格换算，保持画面比例。
        int rows = XuMouAsciiEngine.rowCount(info.width, info.height, columns,
                XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H);
        // 字符画位图宽度。
        int width = columns * XuMouAsciiEngine.CELL_W;
        // 字符画位图高度。
        int height = rows * XuMouAsciiEngine.CELL_H;
        // 帧率至少 1。
        int fps = Math.max(1, cfg.fps);
        // 期望帧数 = 时长 × 帧率；时长未知时为 0，跳过比例校验。
        long expected = info.duration > 0 ? Math.round(info.duration * fps) : 0L;
        // 每帧原始字节数（解码器给的是“列×行”RGB24）。
        int frameBytes = columns * rows * 3;
        // 只有源文件真的有音轨、且用户勾选时才保留音频。
        boolean withAudio = cfg.includeAudio && info.hasAudio;
        // 输出目录（必须已存在，不自动创建，避免路径写错时在意外位置生成文件）。
        File outDir = outAbs.getParentFile();
        // 目录不存在直接报错。
        if (outDir == null || !outDir.isDirectory()) {
            // 提示先建目录。
            throw new ExportException("输出目录不存在：" + outDir);
        }
        // 封装扩展名。
        String ext = cfg.matroska ? "mkv" : "mp4";
        // 目标文件名（含扩展名），用于生成临时文件名。
        String baseName = outAbs.getName();
        // 找到最后一个点，去掉扩展名。
        int dot = baseName.lastIndexOf('.');
        // 有点且不在开头才截断。
        if (dot > 0) {
            // 只保留主文件名。
            baseName = baseName.substring(0, dot);
        }
        // 随机码：纳秒时间戳 + 进程号，几乎不可能重复，避免并发导出互相覆盖。
        String token = Long.toHexString(System.nanoTime()) + Long.toHexString(ProcessHandle.current().pid());
        // 临时文件与目标同目录：保证最后改名是同盘原子操作（跨盘 rename 会退化成复制）。
        File temp = new File(outDir, "." + baseName + "-ascii-" + token + "." + ext);
        // 解码日志放系统临时目录，出错时能看 ffmpeg 的原始报错。
        File decLog = new File(System.getProperty("java.io.tmpdir", "."), "xu-decode-" + token + ".log");
        // 编码日志同理。
        File encLog = new File(System.getProperty("java.io.tmpdir", "."), "xu-encode-" + token + ".log");
        // 解码命令只准备一次：把源视频按目标 fps 缩到“列×行”，输出 RGB24 裸帧。
        List<String> decoderCmd = List.of(ffmpeg, "-hide_banner", "-nostdin", "-v", "error",
                "-i", inFile.getAbsolutePath(),
                "-map", "0:v:0", "-an",
                "-vf", "scale=" + columns + ":" + rows + ":flags=lanczos,fps=" + fps,
                "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1");
        // 失败原因收集：所有编码器都挂掉时一次性告诉用户。
        List<String> failures = new ArrayList<>();
        // 按“显卡优先、CPU 兜底”的顺序逐个尝试。
        for (String encoder : FFmpegTools.encoderCandidates(cfg.encoderPreference, cfg.hevc)) {
            // 每个编码器开始前检查一次取消。
            if (cancel != null && cancel.get()) {
                // 取消就抛专门的异常，页面提示“已取消”。
                throw new CancelledException();
            }
            // 告诉用户正在检测哪个编码器。
            progress.report(0, Math.max(1L, expected), "正在检测编码器 " + encoder + "（GPU 失败自动回退 CPU）");
            // 实测编码器是否可用，不可用就换下一个。
            if (!FFmpegTools.probeEncoder(ffmpeg, encoder, width, height)) {
                // 记录不可用原因。
                failures.add(encoder + " 不可用");
                // 尝试下一个候选。
                continue;
            }
            // 本轮的解码进程（用于异常清理）。
            Process decoder = null;
            // 本轮的编码进程。
            Process encoderProc = null;
            // 已写帧数，64 位。
            long frames = 0L;
            try {
                // 提示开始导出。
                progress.report(0, Math.max(1L, expected), "使用 " + encoder + " 导出");
                // 启动解码进程，stderr 落盘（长视频几小时，接管道会塞满卡死）。
                ProcessBuilder decPb = new ProcessBuilder(decoderCmd);
                // 错误流写入日志文件。
                decPb.redirectError(decLog);
                // 启动。
                decoder = decPb.start();
                // 启动编码进程。
                ProcessBuilder encPb = new ProcessBuilder(encoderCommand(ffmpeg, cfg, encoder, width, height,
                        fps, withAudio, inFile, temp));
                // 编码器自己的标准输出没用，直接丢弃，防止占内存。
                encPb.redirectOutput(ProcessBuilder.Redirect.DISCARD);
                // 错误流写日志。
                encPb.redirectError(encLog);
                // 启动。
                encoderProc = encPb.start();
                // 解码器标准输出 = 裸帧流。
                InputStream decOut = decoder.getInputStream();
                // 编码器标准输入 = 我们写字符画帧的入口（阻塞写形成背压）。
                OutputStream encIn = encoderProc.getOutputStream();
                // 复用的单帧缓冲，避免每帧 new 一次（长视频会产生百万级分配）。
                byte[] buf = new byte[frameBytes];
                // 上次上报进度的时间戳，用于节流（0.4 秒一次）。
                long lastReport = 0L;
                // 主循环：读一帧 → 渲染 → 写一帧。
                while (true) {
                    // 每帧都检查取消，保证页面点“取消”能立刻响应。
                    if (cancel != null && cancel.get()) {
                        // 抛异常统一走清理逻辑。
                        throw new CancelledException();
                    }
                    // readNBytes 会一直阻塞，直到凑满一帧或解码器 EOF（返回更少字节）。
                    int got = decOut.readNBytes(buf, 0, frameBytes);
                    // 不足一帧说明解码结束（或管道断开），退出主循环。
                    if (got < frameBytes) {
                        // 跳出循环，进入收尾校验。
                        break;
                    }
                    // 编码器先退出通常意味着参数错/磁盘满，必须立刻报错而不是继续白跑。
                    if (!encoderProc.isAlive()) {
                        // 带上日志尾部，用户能看懂。
                        throw new ExportException("编码器提前退出：" + tail(encLog));
                    }
                    // 把“列×行”网格渲染成字符画位图（RGB24）。
                    byte[] art = XuMouAsciiEngine.renderGrid(buf, columns, rows, cfg.fillBackground);
                    // 渲染失败（尺寸异常）说明上游算错，直接报错更利于排查。
                    if (art.length == 0) {
                        // 绝不写入 0 字节造成编码器卡死。
                        throw new ExportException("字符画渲染失败（网格尺寸异常）");
                    }
                    try {
                        // 阻塞写入：管道满时自动等待编码器消费，形成背压。
                        encIn.write(art);
                        // 每 8 帧刷新一次，兼顾吞吐与进度实时性。
                        if ((frames & 7L) == 0L) {
                            // 刷新缓冲。
                            encIn.flush();
                        }
                    } catch (IOException e) {
                        // BrokenPipe 等写入失败：编码器已经死了，带上日志尾部报错。
                        throw new ExportException("写入编码器失败：" + tail(encLog));
                    }
                    // 帧数自增（64 位，几百万帧也不会溢出）。
                    frames++;
                    // 取当前时间用于进度节流。
                    long now = System.currentTimeMillis();
                    // 每 0.4 秒上报一次，避免把页面轮询压垮。
                    if (now - lastReport > 400L) {
                        // 记录上报时刻。
                        lastReport = now;
                        // 上报已写帧数 / 期望帧数。
                        progress.report(frames, Math.max(1L, expected),
                                "正在渲染第 " + frames + " / " + (expected > 0 ? expected : "?") + " 帧");
                    }
                }
                // 1) 解码器必须正常退出，非 0 说明解码失败（坏帧、磁盘问题等）。
                int decRc = decoder.waitFor();
                // 非 0 立即报错，绝不把残缺结果当成功。
                if (decRc != 0) {
                    // 带上解码日志尾部。
                    throw new ExportException("视频解码失败：" + tail(decLog));
                }
                // 2) 帧数校验：长视频被截断的核心防线。
                if (expected > 0 && frames < (long) (expected * 0.98)) {
                    // 明确告诉用户“没导完”，而不是“已完成”。
                    throw new ExportException("导出中断：只得到 " + frames + " 帧，期望约 " + expected
                            + " 帧（视频未导出完整）");
                }
                // 一帧都没有说明解码器根本没输出。
                if (frames <= 0) {
                    // 报错而不是生成 0 字节文件。
                    throw new ExportException("解码器没有输出任何视频帧");
                }
                // 3) 关闭编码器 stdin，通知它没有更多帧了，触发冲洗收尾（写 mp4 索引）。
                try {
                    // 关闭输入流。
                    encIn.close();
                } catch (IOException ignored) {
                    // 已经断开就无需处理，下面的 waitFor 会给结论。
                }
                // 等待编码器收尾，长视频最多等 30 分钟。
                boolean finished = encoderProc.waitFor(1800, TimeUnit.SECONDS);
                // 超时说明编码器卡死。
                if (!finished) {
                    // 报错并交给清理逻辑。
                    throw new ExportException("视频编码超时（30 分钟未完成）");
                }
                // 编码器退出码非 0 视为失败。
                if (encoderProc.exitValue() != 0) {
                    // 带上编码日志尾部。
                    throw new ExportException("视频编码失败：" + tail(encLog));
                }
                // 产物不存在或小得离谱，说明没真正写出来。
                if (!temp.isFile() || temp.length() < 1024L) {
                    // 报错，绝不提示“已完成”。
                    throw new ExportException("编码器没有生成有效的输出文件");
                }
                // 4) 二次探测产物时长，与“帧数/帧率”比对（容差 max(0.5 秒, 1.5%)）。
                MediaInfo produced = FFmpegTools.probeMedia(temp.getAbsolutePath());
                // 应有时长。
                double want = frames / (double) fps;
                // 允差：至少 0.5 秒，长视频按 1.5% 放宽，避免关键帧对齐造成误报。
                double tolerance = Math.max(0.5, want * 0.015);
                // 时长明显不符说明封装层丢了数据，判失败。
                if (produced.duration > 0 && Math.abs(produced.duration - want) > tolerance) {
                    // 带上两个数值便于定位。
                    throw new ExportException(String.format(Locale.ROOT,
                            "导出结果时长异常：%.2f 秒，应为 %.2f 秒", produced.duration, want));
                }
                // 5) 目标重名时自动加 _1/_2…（绝不覆盖已有文件）。
                File target = uniqueOutput(outAbs);
                // 原子改名：成功后临时文件消失，用户目录里只出现最终文件。
                moveAtomically(temp, target);
                // 成功后清理日志。
                cleanupFiles(decLog, encLog);
                // 上报完成（total 用实际帧数，进度条走满）。
                progress.report(frames, Math.max(1L, frames), "导出完成，共 " + frames + " 帧");
                // 返回编码器、实际帧数与真正落盘路径。
                return new Result(encoder, frames, target);
            } catch (CancelledException ce) {
                // 取消：杀掉两个子进程、删临时文件，不留半成品。
                kill(decoder);
                // 编码器也要杀。
                kill(encoderProc);
                // 清理临时文件与日志。
                cleanupFiles(temp, decLog, encLog);
                // 把取消继续抛给页面。
                throw ce;
            } catch (ExportException ee) {
                // 失败：同样要杀掉进程、删临时文件。
                kill(decoder);
                // 编码器也要杀。
                kill(encoderProc);
                // 清理残留。
                cleanupFiles(temp, decLog, encLog);
                // 记录失败原因。
                failures.add(encoder + " 失败：" + ee.getMessage());
                // “导出中断/时长异常”说明是内容完整性问题，换编码器也没用，直接抛给用户。
                String msg = String.valueOf(ee.getMessage());
                // 判定是否为不可重试的错误。
                if (msg.contains("导出中断") || msg.contains("时长异常")) {
                    // 直接抛出，保留真实原因。
                    throw ee;
                }
            } catch (IOException ioe) {
                // IO 异常（磁盘满、管道断开）按本轮失败处理。
                kill(decoder);
                // 编码器也要杀。
                kill(encoderProc);
                // 清理残留。
                cleanupFiles(temp, decLog, encLog);
                // 记录原因。
                failures.add(encoder + " 异常：" + ioe.getMessage());
            } catch (InterruptedException ie) {
                // 线程被中断视为取消，补充中断标记后抛取消。
                Thread.currentThread().interrupt();
                // 杀掉进程。
                kill(decoder);
                // 编码器也要杀。
                kill(encoderProc);
                // 清理残留。
                cleanupFiles(temp, decLog, encLog);
                // 抛取消。
                throw new CancelledException();
            } finally {
                // 无论成功失败都确保子进程被回收（成功路径下 waitFor 已完成，这里是幂等的）。
                kill(decoder);
                // 编码器同理。
                kill(encoderProc);
            }
        }
        // 走到这里说明所有候选编码器都失败。
        cleanupFiles(temp, decLog, encLog);
        // 把所有失败原因拼起来一次性给用户。
        throw new ExportException("所有编码器均失败：\n" + String.join("\n", failures));
    }

    /**
     * 组装编码器命令行（顺序与原版完全一致，保证参数语义相同）。
     */
    private static List<String> encoderCommand(String ffmpeg, Config cfg, String encoder, int width, int height,
                                               int fps, boolean withAudio, File inFile, File temp) {
        // 用 ArrayList 逐段拼接，便于条件添加。
        List<String> cmd = new ArrayList<>();
        // ffmpeg 可执行文件。
        cmd.add(ffmpeg);
        // 少打印 banner。
        cmd.add("-hide_banner");
        // 禁止从 stdin 读命令。
        cmd.add("-nostdin");
        // 只要错误信息。
        cmd.add("-v");
        // 错误级别。
        cmd.add("error");
        // 临时文件允许覆盖（文件名带随机码，实际不会重名）。
        cmd.add("-y");
        // 第一路输入：来自 stdin 的裸视频帧。
        cmd.add("-f");
        // 原始像素格式。
        cmd.add("rawvideo");
        // RGB24 三通道交织。
        cmd.add("-pix_fmt");
        // 像素格式值。
        cmd.add("rgb24");
        // 帧尺寸 = 字符画位图尺寸。
        cmd.add("-s");
        // 宽×高。
        cmd.add(width + "x" + height);
        // 输入帧率。
        cmd.add("-r");
        // 帧率值。
        cmd.add(String.valueOf(fps));
        // 输入来自管道。
        cmd.add("-i");
        // 标准输入。
        cmd.add("pipe:0");
        // 需要音频时再挂第二路输入（原视频）。
        if (withAudio) {
            // 第二个输入：原视频（取音轨）。
            cmd.add("-i");
            // 源视频绝对路径。
            cmd.add(inFile.getAbsolutePath());
            // 视频取第一路（管道里的字符画帧）。
            cmd.add("-map");
            // 0:v:0 表示第一个输入的视频流。
            cmd.add("0:v:0");
            // 音频取第二路；结尾的 ? 表示没有音轨时不报错（可选流）。
            cmd.add("-map");
            // 1:a:0? 允许缺省：源视频没声音时不会让 ffmpeg 失败。
            cmd.add("1:a:0?");
            // AAC 音频编码。
            cmd.add("-c:a");
            // 编码器名。
            cmd.add("aac");
            // 音频码率。
            cmd.add("-b:a");
            // 192kbps 足够清晰。
            cmd.add("192k");
            // apad：音频不够长就无限补静音，避免短音轨把视频截断。
            cmd.add("-af");
            // 补静音滤镜。
            cmd.add("apad");
            // -shortest：配合 apad 后“最短”的其实是视频，输出长度由视频帧决定。
            cmd.add("-shortest");
        } else {
            // 没有音频时只映射视频流，避免把封面图等误当输入。
            cmd.add("-map");
            // 第一个输入的第一条视频流。
            cmd.add("0:v:0");
        }
        // 视频编码器。
        cmd.add("-c:v");
        // 编码器名（libx264 / h264_nvenc …）。
        cmd.add(encoder);
        // 质量参数：CPU 用 CRF、显卡用码率。
        cmd.addAll(FFmpegTools.qualityArgs(encoder, cfg.quality));
        // 统一 yuv420p，保证任何播放器都能解。
        cmd.add("-pix_fmt");
        // 像素格式值。
        cmd.add("yuv420p");
        // HEVC 在 MP4 里打 hvc1 标签，QuickTime/Safari 才认。
        if (cfg.hevc && !cfg.matroska) {
            // 标签参数。
            cmd.add("-tag:v");
            // hvc1 标签。
            cmd.add("hvc1");
        }
        // MP4 把索引放文件头，浏览器可边下边播。
        if (!cfg.matroska) {
            // 参数名。
            cmd.add("-movflags");
            // faststart。
            cmd.add("+faststart");
        }
        // 封装格式。
        cmd.add("-f");
        // matroska 或 mp4。
        cmd.add(cfg.matroska ? "matroska" : "mp4");
        // 输出到临时文件（成功后原子改名）。
        cmd.add(temp.getAbsolutePath());
        // 返回完整命令。
        return cmd;
    }

    /**
     * 目标已存在时自动追加 _1/_2…，绝不覆盖已有文件（修复原版同名覆盖问题）。
     */
    public static File uniqueOutput(File target) {
        // 不存在就直接用原路径。
        if (!target.exists()) {
            // 原样返回。
            return target;
        }
        // 目录与文件名分开处理。
        File dir = target.getParentFile();
        // 文件名。
        String name = target.getName();
        // 找扩展名的位置。
        int dot = name.lastIndexOf('.');
        // 主名（无扩展名）。
        String base = dot > 0 ? name.substring(0, dot) : name;
        // 扩展名（含点）。
        String ext = dot > 0 ? name.substring(dot) : "";
        // 从 1 开始试，最多 9999，足够覆盖任何真实场景。
        for (int i = 1; i < 10000; i++) {
            // 候选文件名。
            File cand = new File(dir, base + "_" + i + ext);
            // 找到不存在的就用。
            if (!cand.exists()) {
                // 返回候选路径。
                return cand;
            }
        }
        // 极端情况用时间戳兜底，几乎不可能走到。
        return new File(dir, base + "_" + System.currentTimeMillis() + ext);
    }

    /**
     * 原子改名：优先 ATOMIC_MOVE，个别文件系统不支持时退化为普通移动。
     */
    private static void moveAtomically(File from, File to) throws ExportException {
        try {
            // 同盘原子改名，成功即“要么没有、要么完整”。
            Files.move(from.toPath(), to.toPath(), StandardCopyOption.ATOMIC_MOVE);
        } catch (Exception first) {
            try {
                // 退化为普通移动（例如目标分区不支持原子改名）。
                Files.move(from.toPath(), to.toPath());
            } catch (Exception second) {
                // 两种方式都失败，抛中文错误给页面。
                throw new ExportException("无法保存输出文件：" + to.getAbsolutePath()
                        + "（" + second.getMessage() + "）");
            }
        }
    }

    /**
     * 安全终止子进程：先 destroy，1 秒内没退就 destroyForcibly，并等句柄真正释放。
     */
    private static void kill(Process proc) {
        // 空引用直接返回。
        if (proc == null) {
            // 无需处理。
            return;
        }
        try {
            // 还活着才需要杀，避免对已退出进程做多余等待。
            if (proc.isAlive()) {
                // 先温和终止（让 ffmpeg 自己收尾）。
                proc.destroy();
                // 最多等 1 秒。
                if (!proc.waitFor(1, TimeUnit.SECONDS)) {
                    // 还没退就强杀。
                    proc.destroyForcibly();
                    // 最多等 5 秒：Windows 上 TerminateProcess 是异步的，
                    // 必须等进程对象真正结束，文件句柄才会释放，否则临时文件删不掉。
                    if (!proc.waitFor(5, TimeUnit.SECONDS)) {
                        // 极端情况下再补一刀，并再等 2 秒。
                        proc.destroyForcibly();
                        // 回收。
                        proc.waitFor(2, TimeUnit.SECONDS);
                    }
                }
            }
        } catch (InterruptedException ie) {
            // 被杀线程的中断标记要恢复。
            Thread.currentThread().interrupt();
        } catch (Exception ignored) {
            // 杀进程失败不应掩盖真正的导出错误。
        }
    }

    /**
     * 删除临时文件/日志，任何异常都吞掉（清理失败不应该盖掉真正的错误）。
     * <p>
     * Windows 上进程刚被强杀时文件句柄可能还没释放，直接删会失败并留下半成品，
     * 所以这里做“最多重试 20 次、每次 150ms”的退避删除——取消导出后绝不留残缺文件。
     */
    private static void cleanupFiles(File... files) {
        // 逐个删除。
        for (File f : files) {
            // 空引用跳过。
            if (f == null) {
                // 继续下一个。
                continue;
            }
            // 最多尝试 20 次（约 3 秒），足够等系统释放句柄。
            for (int attempt = 0; attempt < 20; attempt++) {
                try {
                    // deleteIfExists 返回 true 表示已删除。
                    if (Files.deleteIfExists(f.toPath())) {
                        // 删掉就处理下一个文件。
                        break;
                    }
                    // 返回 false 说明文件本来就不存在（已删干净），也结束重试。
                    if (!f.exists()) {
                        // 目标达成。
                        break;
                    }
                } catch (Exception ignored) {
                    // 文件被占用时继续重试。
                }
                try {
                    // 短暂等待，给操作系统释放文件句柄的时间。
                    Thread.sleep(150L);
                } catch (InterruptedException ie) {
                    // 恢复中断标记并停止重试，避免取消流程被卡住。
                    Thread.currentThread().interrupt();
                    // 退出重试循环。
                    break;
                }
            }
        }
    }

    /**
     * 读取日志末尾一段（最多 400 字节）作为错误详情。
     */
    private static String tail(File log) {
        // 日志不存在说明还没写。
        if (log == null || !log.isFile()) {
            // 统一返回“无详细信息”。
            return "无详细信息";
        }
        try (RandomAccessFile raf = new RandomAccessFile(log, "r")) {
            // 文件长度。
            long len = raf.length();
            // 最多看最后 400 字节。
            long start = Math.max(0L, len - 400L);
            // 定位到读取起点。
            raf.seek(start);
            // 按剩余长度读（长视频日志可能很大，绝不整文件读入）。
            byte[] buf = new byte[(int) (len - start)];
            // 读满。
            raf.readFully(buf);
            // 解码成文本并去掉首尾空白。
            String text = new String(buf, StandardCharsets.UTF_8).trim();
            // 空日志给个占位。
            return text.isEmpty() ? "无详细信息" : text;
        } catch (Exception e) {
            // 读取失败不影响主流程。
            return "无详细信息";
        }
    }

    /**
     * 导出进度回调：current/total 单位是帧，message 是给用户看的中文提示。
     */
    public interface Progress {
        /**
         * 报告一次进度（在导出线程被调用，实现方需自行保证可见性）。
         */
        void report(long current, long total, String message);
    }

    /**
     * 导出失败（含长视频截断校验失败），message 直接展示给用户。
     */
    public static final class ExportException extends Exception {
        /**
         * 序列化版本号，Java 序列化规范要求。
         */
        private static final long serialVersionUID = 1L;

        /**
         * 用中文原因构造异常。
         */
        public ExportException(String message) {
            // 交给父类保存消息。
            super(message);
        }
    }

    /**
     * 用户主动取消导出。
     */
    public static final class CancelledException extends Exception {
        /**
         * 序列化版本号。
         */
        private static final long serialVersionUID = 1L;
    }

    /**
     * 导出成功的结果：用了哪个编码器、一共写了多少帧、最终落盘路径（可能加了 _1 后缀）。
     */
    public static final class Result {
        /**
         * 实际使用的编码器名（如 libx264 / h264_nvenc）。
         */
        public final String encoder;
        /**
         * 实际写入的帧数（64 位，长视频不溢出）。
         */
        public final long frames;
        /**
         * 真正保存的文件（同名时已自动加 _1/_2…，因此可能与用户输入的路径不同）。
         */
        public final File target;

        /**
         * 构造结果对象。
         */
        Result(String encoder, long frames, File target) {
            // 保存编码器名。
            this.encoder = encoder;
            // 保存帧数。
            this.frames = frames;
            // 保存最终文件路径，页面提示用它才准确。
            this.target = target;
        }
    }

    /**
     * 导出参数，字段与原版 AsciiExportConfig 一一对应。
     */
    public static final class Config {
        /**
         * 输入视频路径。
         */
        public String inputPath = "";
        /**
         * 用户期望的输出路径（真正落盘时会自动避免重名）。
         */
        public String outputPath = "";
        /**
         * 字符列数（10~800）。
         */
        public int columns = 300;
        /**
         * 输出帧率（1~60）。
         */
        public int fps = 24;
        /**
         * 编码器偏好：auto / cpu / nvenc / qsv / amf。
         */
        public String encoderPreference = "auto";
        /**
         * true = HEVC(H.265)，false = H.264。
         */
        public boolean hevc = false;
        /**
         * 质量档位 0=高质量、1=标准、2=小体积。
         */
        public int quality = 1;
        /**
         * 是否做背景颜色填充。
         */
        public boolean fillBackground = true;
        /**
         * true = MKV 封装，false = MP4。
         */
        public boolean matroska = false;
        /**
         * 是否保留原视频声音（源文件没有音轨时自动忽略）。
         */
        public boolean includeAudio = true;
    }
}
