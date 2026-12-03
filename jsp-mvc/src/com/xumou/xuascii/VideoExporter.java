package com.xumou.xuascii;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.UUID;

/**
 * 字符视频导出器（核心业务类）：解码 → 逐帧渲染 → 编码，流式管道，长视频不截断。
 *
 * <p>与 Python 版 {@code xu_ffmpeg.export_video} 完全等价的 Java 实现，包含 SPEC 第 3 节
 * 要求的全部长视频修复：</p>
 * <ol>
 *   <li>音频 {@code -af apad} + {@code -shortest}：让<b>视频</b>长度决定输出长度，
 *       而不是被较短的音轨截断（这就是原版“视频被砍掉一半”的根因）；</li>
 *   <li>逐帧计数（long），解码结束后校验 {@code 帧数 ≥ 期望×0.98}，否则报“导出中断”；</li>
 *   <li>先写临时文件，成功后用 ATOMIC_MOVE 改名；目标同名自动加 {@code _1/_2…}，绝不覆盖；</li>
 *   <li>完成后用 ffprobe 二次校验时长（容差 1.5%），不一致同样判失败并删残缺文件；</li>
 *   <li>写管道形成背压、捕获 BrokenPipe；任何异常立即杀掉两个子进程并清理临时文件；</li>
 *   <li>取消导出：置标记 + 强杀子进程 + 删临时文件，不留下半成品。</li>
 * </ol>
 *
 * <p>署名：徐某。</p>
 */
public final class VideoExporter {

    /**
     * 工具类不允许实例化。
     */
    private VideoExporter() {
        // 空实现。
    }

    /**
     * 执行一次导出（同步方法，由线程池调用）。
     *
     * @param cfg 导出参数（输入已校验为白名单内的文件）
     * @param job 任务对象，用于上报进度与接收取消信号
     * @throws ExportException    导出失败（含“导出中断”“时长异常”）
     * @throws CancelledException 用户取消
     */
    public static void export(ExportConfig cfg, ExportJob job) throws ExportException, CancelledException {
        // ---- 1. 参数与前置校验 ----
        // 输入路径必须非空。
        if (cfg == null || cfg.getInputPath() == null || cfg.getInputPath().isEmpty()) {
            // 明确提示。
            throw new ExportException("输入视频路径为空");
        }
        // 输入文件必须真实存在（防止前端伪造 id 对应的路径）。
        File input = new File(cfg.getInputPath());
        // 存在性校验。
        if (!input.isFile()) {
            // 提示路径。
            throw new ExportException("输入视频不存在：" + cfg.getInputPath());
        }
        // 定位 ffmpeg。
        String ffmpeg = FfmpegTools.findFfmpeg();
        // 没有 ffmpeg 直接失败（页面上有定位说明）。
        if (ffmpeg == null) {
            // 提示文案包含解决办法。
            throw new ExportException("未找到 ffmpeg，无法导出视频（请放到项目 ffmpeg/bin 或设置 XU_FFMPEG）");
        }
        // 探测源视频信息：宽高比例决定字符行数。
        MediaInfo info = MediaProbe.probe(cfg.getInputPath());
        // 宽高非法说明不是可用的视频/图片。
        if (info.getWidth() <= 0 || info.getHeight() <= 0) {
            // 带上底层错误说明。
            throw new ExportException("无法读取视频信息：" + (info.getError().isEmpty() ? "未知原因" : info.getError()));
        }
        // ---- 2. 计算输出布局 ----
        // 列数钳制到 10~800。
        int columns = XuMouAsciiEngine.clampColumns(cfg.getColumns());
        // 行数按宽高比换算，保证画面比例不变。
        int rows = XuMouAsciiEngine.rowCount(info.getWidth(), info.getHeight(), columns);
        // 输出像素宽 = 列数 × 4。
        int outW = columns * XuMouAsciiEngine.CELL_W;
        // 输出像素高 = 行数 × 8。
        int outH = rows * XuMouAsciiEngine.CELL_H;
        // 帧率钳制到 1~60。
        int fps = Math.max(1, Math.min(60, cfg.getFps()));
        // 期望帧数：时长 × 帧率；时长未知时为 0，此时跳过比例校验。
        long expected = info.getDuration() > 0 ? Math.round(info.getDuration() * fps) : 0L;
        // 注册到任务对象，前端进度条据此显示分母。
        job.setExpected(expected);
        // 每帧原始网格字节数 = 列数 × 行数 × 3 通道。
        int frameBytes = columns * rows * 3;
        // 源文件有音轨且用户勾选才保留音频。
        boolean withAudio = cfg.isIncludeAudio() && info.isHasAudio();
        // 输出扩展名：mkv 或 mp4。
        String ext = cfg.getExtension();
        // 输出目录固定为项目的 output/（下载接口只允许读这里）。
        File outDir = Config.get().getOutputDir();
        // 目录必须存在（Config 启动时已 mkdirs，这里再兜底一次）。
        if (!outDir.isDirectory() && !outDir.mkdirs()) {
            // 建不出目录就没法导出。
            throw new ExportException("输出目录不可用：" + outDir.getAbsolutePath());
        }
        // 用户给的文件名做安全清洗；为空时用“源文件名 + _ascii”。
        String wantName = PathGuard.sanitizeFileName(cfg.getOutputName());
        // 未提供文件名则用默认规则。
        if (wantName.isEmpty()) {
            // 源文件名去掉扩展名。
            String base = input.getName();
            // 找最后一个点。
            int dot = base.lastIndexOf('.');
            // 有扩展名就截断。
            if (dot > 0) {
                // 只留主体。
                base = base.substring(0, dot);
            }
            // 默认名带 _ascii 后缀，符合原版习惯。
            wantName = base + "_ascii." + ext;
        }
        // 强制扩展名与封装格式一致（用户写 .mp4 但选了 MKV 时自动纠正）。
        if (!wantName.toLowerCase(Locale.ROOT).endsWith("." + ext)) {
            // 去掉旧扩展名。
            int dot = wantName.lastIndexOf('.');
            // 有扩展名就截掉。
            if (dot > 0) {
                // 截断主体。
                wantName = wantName.substring(0, dot);
            }
            // 补上正确扩展名。
            wantName = wantName + "." + ext;
        }
        // 目标绝对路径（尚未去重，最终落盘前会加 _1）。
        File target = new File(outDir, wantName);
        // 临时文件：与目标同目录（保证最后改名是同一磁盘的原子操作），名字带随机码防止并发冲突。
        File temp = new File(outDir, "." + stripExt(wantName) + "-ascii-" + UUID.randomUUID().toString().substring(0, 8) + "." + ext);
        // 日志目录：导出几小时，子进程 stderr 必须落盘而不是留在内存里。
        File logDir = Config.get().getLogDir();
        // 解码日志文件。
        File decLog = new File(logDir, "xu-decode-" + UUID.randomUUID().toString().substring(0, 8) + ".log");
        // 编码日志文件。
        File encLog = new File(logDir, "xu-encode-" + UUID.randomUUID().toString().substring(0, 8) + ".log");
        // 状态：进入导出流程。
        job.setState(ExportJob.RUNNING);
        // 记录参数摘要，页面展示。
        job.setMessage("准备导出：" + cfg.summary());

        // ---- 3. 编码器候选循环（GPU 失败自动回退 CPU）----
        // 失败原因累积，最后一起报给用户。
        List<String> failures = new ArrayList<>();
        // 依次尝试每个候选编码器。
        for (String encoder : FfmpegTools.encoderCandidates(cfg.getEncoder(), cfg.isHevc())) {
            // 每轮开始先检查取消。
            if (job.isCancelRequested()) {
                // 抛取消异常，由上层负责清理。
                throw new CancelledException();
            }
            // 上报“正在检测编码器”。
            job.setMessage("正在检测编码器 " + encoder + "（GPU 不可用将自动回退 CPU）");
            // 实测编码器可用性（真编 1 帧，比查列表可靠）。
            if (!FfmpegTools.probeEncoder(encoder, outW, outH)) {
                // 记录原因，继续尝试下一个。
                failures.add(encoder + " 不可用");
                // 下一轮。
                continue;
            }
            // 组装解码命令：把源视频按 fps 缩放成 cols×rows 的原始 RGB 流。
            List<String> decCmd = buildDecoderCommand(ffmpeg, input.getAbsolutePath(), columns, rows, fps);
            // 组装编码命令：从 stdin 读原始帧，音频来自第二个输入。
            List<String> encCmd = buildEncoderCommand(ffmpeg, encoder, cfg, input.getAbsolutePath(),
                    columns, rows, outW, outH, fps, withAudio, temp.getAbsolutePath());
            // 两个进程的引用。
            Process dec = null;
            // 编码进程引用。
            Process enc = null;
            // 已写帧数（64 位，长视频也不会溢出）。
            long frames = 0L;
            // 上次上报进度的时间（毫秒），控制上报频率避免刷爆状态。
            long lastReport = 0L;
            // try/finally 保证任何路径都会回收子进程。
            try {
                // 上报使用的编码器。
                job.setMessage("使用 " + encoder + " 导出");
                // 解码进程：stdout 走管道给本程序，stderr 写日志文件。
                ProcessBuilder pbDec = new ProcessBuilder(decCmd);
                // stderr 重定向到日志文件（append=false，覆盖旧内容）。
                pbDec.redirectError(ProcessBuilder.Redirect.to(decLog));
                // 启动解码进程（命令里已带 -nostdin，ffmpeg 不会读标准输入，无需再重定向）。
                dec = pbDec.start();
                // 编码进程：stdin 走管道接收帧，stderr 写日志文件。
                ProcessBuilder pbEnc = new ProcessBuilder(encCmd);
                // stderr 落盘。
                pbEnc.redirectError(ProcessBuilder.Redirect.to(encLog));
                // 输出流丢弃（编码结果写文件，stdout 无用）。
                pbEnc.redirectOutput(ProcessBuilder.Redirect.DISCARD);
                // 启动编码进程。
                enc = pbEnc.start();
                // 注册到任务对象，取消时可以直接强杀。
                job.setDecoderProcess(dec);
                // 注册编码进程。
                job.setEncoderProcess(enc);
                // 取解码输出流。
                InputStream frameIn = dec.getInputStream();
                // 取编码输入流。
                OutputStream frameOut = enc.getOutputStream();
                // 单帧缓冲区复用一个数组，避免每帧分配 1.6MB 造成 GC 压力。
                byte[] buf = new byte[frameBytes];
                // 渲染引擎单例。
                XuMouAsciiEngine engine = XuMouAsciiEngine.get();
                // 循环读帧，直到解码器 EOF。
                while (true) {
                    // 每帧检查取消标记（响应延迟不超过一帧解码时间）。
                    if (job.isCancelRequested()) {
                        // 抛取消异常，finally 里会杀掉子进程。
                        throw new CancelledException();
                    }
                    // 读满一帧；返回值小于 frameBytes 说明解码结束或数据不完整。
                    int got = readFully(frameIn, buf);
                    // 凑不满一帧就是 EOF。
                    if (got < frameBytes) {
                        // 退出循环，进入校验阶段。
                        break;
                    }
                    // 编码器提前退出（例如磁盘满、参数不支持）要立刻发现，不能继续傻写。
                    if (!enc.isAlive()) {
                        // 带上日志末尾，方便定位。
                        throw new ExportException("编码器提前退出：" + tail(encLog));
                    }
                    // 把 RGB 字节打包成像素数组（rgb24 → 0xRRGGBB）。
                    int[] grid = FfmpegTools.rgbToPixels(buf, columns * rows);
                    // 渲染成字符画原始 RGB 字节（与预览/PNG 完全同一套算法）。
                    byte[] art = engine.renderGridRgb(grid, columns, rows, cfg.isFillBackground());
                    // 渲染失败（参数异常）直接中止，避免写出黑帧。
                    if (art.length == 0) {
                        // 明确报错。
                        throw new ExportException("渲染失败：网格尺寸异常");
                    }
                    // 写管道；write 阻塞形成背压，编码器消费多少我们写多少。
                    try {
                        // 写一帧。
                        frameOut.write(art);
                        // 每 8 帧 flush 一次：太频繁会拖慢，太少会让编码器饿死。
                        if ((frames & 7L) == 0L) {
                            // 刷新缓冲。
                            frameOut.flush();
                        }
                    } catch (IOException e) {
                        // 管道断开（编码器死了）——不能当成正常结束，必须报错。
                        throw new ExportException("写入编码器失败：" + tail(encLog));
                    }
                    // 帧计数加一（long，长视频安全）。
                    frames++;
                    // 每 400 毫秒更新一次进度，避免高频写 volatile 字段。
                    long now = System.currentTimeMillis();
                    // 时间判断。
                    if (now - lastReport > 400) {
                        // 记录本次上报时间。
                        lastReport = now;
                        // 更新帧数。
                        job.setFrames(frames);
                        // 更新提示文字。
                        job.setMessage("正在渲染第 " + frames + " / " + (expected > 0 ? expected : "?") + " 帧");
                    }
                }
                // ---- 4. 三重校验：解码退出码 + 帧数 + 编码退出码 ----
                // 取消时解码进程被强杀，读管道会立刻 EOF；这里必须先判取消，否则会误报“解码失败”。
                if (job.isCancelRequested()) {
                    // 交给统一的取消处理（删临时文件、抛 CancelledException）。
                    throw new CancelledException();
                }
                // 等待解码进程结束并取退出码。
                int decCode = dec.waitFor();
                // 取消同样会让退出码非 0，判错之前再确认一次。
                if (job.isCancelRequested()) {
                    // 抛取消异常。
                    throw new CancelledException();
                }
                // 退出码非 0 说明解码过程中出错（解码器崩溃/文件损坏）。
                if (decCode != 0) {
                    // 带上日志末尾。
                    throw new ExportException("视频解码失败（退出码 " + decCode + "）：" + tail(decLog));
                }
                // 帧数校验：长视频截断的核心防线（SPEC 第 3 节第 3 条）。
                if (expected > 0 && frames < expected * 0.98) {
                    // 先把真实帧数写回任务，页面才能显示“只得到 N 帧”。
                    job.setFrames(frames);
                    // 这句“导出中断”会原样显示给用户，绝不谎报完成。
                    throw new ExportException("导出中断：只得到 " + frames + " 帧，期望约 " + expected
                            + " 帧（视频未导出完整，已删除残缺文件）");
                }
                // 一帧都没写出来，说明输入根本没有视频帧。
                if (frames <= 0) {
                    // 明确报错。
                    throw new ExportException("解码器没有输出任何视频帧");
                }
                // 关闭编码器 stdin：告诉 ffmpeg“输入结束，开始收尾写索引”。
                try {
                    // 关闭管道。
                    frameOut.close();
                } catch (IOException ignored) {
                    // 关闭失败不影响结果判定（真正结果看退出码与文件）。
                }
                // 等编码器结束，最多 30 分钟（超长视频收尾可能需要几分钟）。
                boolean encDone = enc.waitFor(30, java.util.concurrent.TimeUnit.MINUTES);
                // 超时说明编码器卡死，直接判失败。
                if (!encDone) {
                    // 杀掉后报错。
                    enc.destroyForcibly();
                    // 明确提示。
                    throw new ExportException("编码器收尾超时（30 分钟），已终止");
                }
                // 取编码器退出码。
                int encCode = enc.exitValue();
                // 非 0 说明编码失败。
                if (encCode != 0) {
                    // 带上日志。
                    throw new ExportException("视频编码失败（退出码 " + encCode + "）：" + tail(encLog));
                }
                // 临时文件必须存在且不是空壳。
                if (!temp.isFile() || temp.length() < 1024) {
                    // 明确报错。
                    throw new ExportException("编码器没有生成有效的输出文件");
                }
                // ---- 5. 二次探测时长校验（SPEC 第 3 节第 4 条）----
                // 产物时长。
                double produced = MediaProbe.probeDuration(temp.getAbsolutePath());
                // 期望时长 = 已写帧数 / 帧率。
                double want = frames / (double) fps;
                // 容差取 max(0.5 秒, 1.5%)：太小的视频 0.5 秒绝对容差更合理。
                double tolerance = Math.max(0.5, want * 0.015);
                // 时长明显不符说明封装/编码异常，文件残缺。
                if (produced > 0 && Math.abs(produced - want) > tolerance) {
                    // 报错文案包含两个数值，便于用户判断。
                    throw new ExportException(String.format(Locale.ROOT,
                            "导出结果时长异常：%.2f 秒，应为 %.2f 秒（已删除残缺文件）", produced, want));
                }
                // ---- 6. 原子改名 + 同名自动加序号（绝不覆盖）----
                // 找一个不冲突的目标文件名（存在则 _1、_2…）。
                File finalTarget = uniquePath(target);
                // ATOMIC_MOVE：同目录改名是原子操作，不会出现“改到一半”的半个文件。
                atomicMove(temp.toPath(), finalTarget.toPath());
                // 记录输出路径供下载接口使用。
                job.setOutputPath(finalTarget.getAbsolutePath());
                // 记录实际编码器（可能不是用户选的那个）。
                job.setEncoder(encoder);
                // 帧数写回任务对象。
                job.setFrames(frames);
                // 状态置为完成——只有走到这一步才允许“已完成”。
                job.setState(ExportJob.DONE);
                // 完成提示带文件名与帧数。
                job.setMessage("导出完成：" + finalTarget.getName() + "（" + frames + " 帧）");
                // 成功路径：清理日志（失败时保留，便于排查）。
                deleteQuietly(decLog);
                // 清理编码日志。
                deleteQuietly(encLog);
                // 结束方法。
                return;
            } catch (CancelledException e) {
                // 用户取消：杀掉两个进程、删临时文件，然后原样抛出。
                killQuietly(dec);
                // 杀编码进程。
                killQuietly(enc);
                // 删除临时文件（不留下半成品）。
                deleteQuietly(temp);
                // 清理日志。
                deleteQuietly(decLog);
                // 清理日志。
                deleteQuietly(encLog);
                // 抛出取消异常。
                throw e;
            } catch (ExportException e) {
                // 取消引起的“失败”（子进程被强杀、写管道断开）不算真正的失败，先转成取消。
                if (job.isCancelRequested()) {
                    // 清理临时文件与日志后抛取消异常。
                    deleteQuietly(temp);
                    // 清理解码日志。
                    deleteQuietly(decLog);
                    // 清理编码日志。
                    deleteQuietly(encLog);
                    // 抛出取消。
                    throw new CancelledException();
                }
                // 失败：先清理子进程与临时文件。
                killQuietly(dec);
                // 杀编码进程。
                killQuietly(enc);
                // 删临时文件（关键：残缺文件绝不能留在输出目录）。
                deleteQuietly(temp);
                // 记录失败原因。
                failures.add(encoder + " 失败：" + e.getMessage());
                // “导出中断/时长异常”属于内容层面的错误，换编码器也没用，直接抛给用户。
                if (e.getMessage() != null && (e.getMessage().contains("导出中断") || e.getMessage().contains("时长异常"))) {
                    // 清理日志后抛出真实原因。
                    deleteQuietly(decLog);
                    // 清理编码日志。
                    deleteQuietly(encLog);
                    // 抛出。
                    throw e;
                }
                // 其它错误（编码器不可用等）继续尝试下一个候选。
            } catch (InterruptedException e) {
                // 线程被中断（容器关闭）：恢复中断标记并按失败处理。
                Thread.currentThread().interrupt();
                // 清理。
                killQuietly(dec);
                // 杀编码进程。
                killQuietly(enc);
                // 删临时文件。
                deleteQuietly(temp);
                // 转成导出异常。
                throw new ExportException("导出被中断：" + e.getMessage());
            } catch (IOException e) {
                // 进程启动失败等 IO 问题。
                killQuietly(dec);
                // 杀编码进程。
                killQuietly(enc);
                // 删临时文件。
                deleteQuietly(temp);
                // 记录原因。
                failures.add(encoder + " 失败：IO 异常 " + e.getMessage());
            } finally {
                // 无论成功失败都回收子进程（防止句柄泄漏）。
                killQuietly(dec);
                // 杀编码进程。
                killQuietly(enc);
                // 清空任务里的进程引用，避免取消按钮杀掉已结束的进程。
                job.setDecoderProcess(null);
                // 清空编码进程引用。
                job.setEncoderProcess(null);
            }
        }
        // 所有候选编码器都试遍了。
        deleteQuietly(decLog);
        // 清理编码日志。
        deleteQuietly(encLog);
        // 抛出汇总错误。
        throw new ExportException("所有编码器均失败：\n" + String.join("\n", failures));
    }

    /**
     * 组装解码命令：输入 → 缩放 → 指定帧率 → 原始 RGB24 输出到标准输出。
     */
    private static List<String> buildDecoderCommand(String ffmpeg, String input, int columns, int rows, int fps) {
        // 用 List 存参数，ProcessBuilder 会正确转义空格与中文路径。
        List<String> args = new ArrayList<>();
        // 只输出错误日志，减少日志体积。
        args.add("-v");
        // 日志级别。
        args.add("error");
        // 输入文件。
        args.add("-i");
        // 绝对路径，避免工作目录不同导致找不到文件。
        args.add(input);
        // 只取第一条视频流。
        args.add("-map");
        // 流选择：0:v:0 表示第一个输入的第一条视频流。
        args.add("0:v:0");
        // 丢弃音频（音频单独由编码器处理）。
        args.add("-an");
        // 视频滤镜：lanczos 缩放 + 固定帧率。
        args.add("-vf");
        // scale 用 lanczos（与原版“平滑缩放”一致），fps 决定每秒输出帧数。
        args.add("scale=" + columns + ":" + rows + ":flags=lanczos,fps=" + fps);
        // 输出格式：原始视频。
        args.add("-f");
        // 原始格式。
        args.add("rawvideo");
        // 像素格式：每像素 3 字节 R、G、B。
        args.add("-pix_fmt");
        // rgb24。
        args.add("rgb24");
        // 输出到标准输出（管道）。
        args.add("pipe:1");
        // 拼接通用参数（-hide_banner -nostdin）。
        return FfmpegTools.withBase(ffmpeg, args);
    }

    /**
     * 组装编码命令：从标准输入读原始帧，音频取自源视频（apad + shortest 修复截断）。
     */
    private static List<String> buildEncoderCommand(String ffmpeg, String encoder, ExportConfig cfg,
                                                    String input, int columns, int rows, int outW, int outH,
                                                    int fps, boolean withAudio, String tempPath) {
        // 参数列表。
        List<String> args = new ArrayList<>();
        // 日志只留错误。
        args.add("-v");
        // 级别。
        args.add("error");
        // -y：允许覆盖同名文件。注意这里的“同名”是随机临时文件名，最终输出名另有去重逻辑。
        args.add("-y");
        // 输入格式：原始视频。
        args.add("-f");
        // 原始格式。
        args.add("rawvideo");
        // 像素格式必须与解码器输出一致。
        args.add("-pix_fmt");
        // rgb24。
        args.add("rgb24");
        // 输入分辨率 = 输出分辨率（渲染后的字符画像素尺寸）。
        args.add("-s");
        // 宽x高。
        args.add(outW + "x" + outH);
        // 输入帧率。
        args.add("-r");
        // 帧率值。
        args.add(String.valueOf(fps));
        // 从标准输入读取。
        args.add("-i");
        // 管道输入。
        args.add("pipe:0");
        // 有音频时把源视频作为第二个输入。
        if (withAudio) {
            // 第二个输入就是源视频本身（只取它的音轨）。
            args.add("-i");
            // 源文件绝对路径。
            args.add(input);
            // 映射：第一路输入的图像 + 第二路输入的音频（? 表示音频可以不存在而不报错）。
            args.add("-map");
            // 视频流来自管道。
            args.add("0:v:0");
            // 音频流来自源文件。
            args.add("-map");
            // 1:a:0? 中的问号允许没有音轨。
            args.add("1:a:0?");
            // 音频编码器：AAC 兼容性最好。
            args.add("-c:a");
            // 192k 码率音质足够。
            args.add("aac");
            // 码率。
            args.add("-b:a");
            // 具体值。
            args.add("192k");
            // 关键修复 1：apad 无限补静音，让音轨永远不短于视频。
            args.add("-af");
            // apad 滤镜：音频结束后继续输出静音。
            args.add("apad");
            // 关键修复 2：-shortest 在“最短的输入”结束时收尾；因为音频被 apad 拉长，
            // 真正的短边一定是视频管道，从而由视频帧数决定输出时长，不被音轨截断。
            args.add("-shortest");
        } else {
            // 无音频时只映射视频，避免把封面图等当成输入。
            args.add("-map");
            // 只映射管道视频。
            args.add("0:v:0");
        }
        // 视频编码器。
        args.add("-c:v");
        // 具体编码器（libx264 / h264_nvenc …）。
        args.add(encoder);
        // 质量参数：CPU 用 CRF，显卡用码率。
        args.addAll(FfmpegTools.qualityArgs(encoder, cfg.getQuality()));
        // 像素格式：yuv420p 兼容所有播放器（4:2:0 色度抽样）。
        args.add("-pix_fmt");
        // 值。
        args.add("yuv420p");
        // HEVC + MP4 时加 hvc1 标签，让 QuickTime/Safari 更兼容。
        if (cfg.isHevc() && !cfg.isMatroska()) {
            // 标签参数。
            args.add("-tag:v");
            // hvc1 是 Apple 生态推荐的 HEVC 标签。
            args.add("hvc1");
        }
        // MP4 时把索引放到文件头（faststart），浏览器可以边下边播。
        if (!cfg.isMatroska()) {
            // movflags。
            args.add("-movflags");
            // +faststart。
            args.add("+faststart");
        }
        // 指定封装格式，避免依赖扩展名推断。
        args.add("-f");
        // matroska 或 mp4。
        args.add(cfg.isMatroska() ? "matroska" : "mp4");
        // 输出到临时文件。
        args.add(tempPath);
        // 拼接通用参数。
        return FfmpegTools.withBase(ffmpeg, args);
    }

    /**
     * 读满缓冲区：read 可能只返回一部分，必须循环直到凑满或 EOF。
     */
    private static int readFully(InputStream in, byte[] buf) throws IOException {
        // 已读字节数。
        int filled = 0;
        // 循环读。
        while (filled < buf.length) {
            // 一次最多读到剩余空间。
            int n = in.read(buf, filled, buf.length - filled);
            // -1 表示 EOF。
            if (n < 0) {
                // 退出循环，返回实际读到的字节数。
                break;
            }
            // 累加。
            filled += n;
        }
        // 返回实际长度（小于 buf.length 即 EOF/不完整帧）。
        return filled;
    }

    /**
     * 找到不冲突的目标路径：存在则追加 _1、_2…，绝不覆盖已有文件。
     */
    private static File uniquePath(File want) {
        // 不存在就直接用。
        if (!want.exists()) {
            return want;
        }
        // 拆出主体与扩展名。
        String name = want.getName();
        // 最后一个点。
        int dot = name.lastIndexOf('.');
        // 主体。
        String base = dot > 0 ? name.substring(0, dot) : name;
        // 扩展名（含点）。
        String ext = dot > 0 ? name.substring(dot) : "";
        // 从 1 开始试。
        for (int i = 1; i < 10000; i++) {
            // 候选文件。
            File cand = new File(want.getParentFile(), base + "_" + i + ext);
            // 不存在即采用。
            if (!cand.exists()) {
                return cand;
            }
        }
        // 极端情况用时间戳兜底，保证绝不覆盖。
        return new File(want.getParentFile(), base + "_" + System.currentTimeMillis() + ext);
    }

    /**
     * 原子改名：优先 ATOMIC_MOVE，文件系统不支持时退回普通移动（仍然不覆盖）。
     */
    private static void atomicMove(Path from, Path to) throws ExportException {
        // 先尝试原子移动。
        try {
            // ATOMIC_MOVE 在同一分区内是原子操作，不会出现半个文件。
            Files.move(from, to, StandardCopyOption.ATOMIC_MOVE);
            // 成功返回。
            return;
        } catch (IOException e) {
            // 某些文件系统（如部分网络盘/FAT32）不支持 ATOMIC_MOVE，退回普通移动。
            try {
                // 不带 REPLACE_EXISTING：目标已存在会抛 FileAlreadyExistsException，天然防覆盖。
                Files.move(from, to);
                // 成功返回。
                return;
            } catch (IOException e2) {
                // 两次都失败：抛业务异常（同时保留临时文件，便于人工恢复）。
                throw new ExportException("输出文件改名失败：" + e2.getMessage());
            }
        }
    }

    /**
     * 去掉扩展名，用于生成临时文件名（.名字-ascii-随机码.ext）。
     */
    private static String stripExt(String name) {
        // 找最后一个点。
        int dot = name.lastIndexOf('.');
        // 有点就截断，否则原样返回。
        return dot > 0 ? name.substring(0, dot) : name;
    }

    /**
     * 安全杀进程：已经结束的进程不必处理，避免抛 IllegalThreadStateException。
     */
    private static void killQuietly(Process p) {
        // null 直接返回。
        if (p == null) {
            return;
        }
        // 只在存活时操作。
        if (p.isAlive()) {
            // destroyForcibly：强制终止（ffmpeg 对 SIGTERM 有时响应慢，强杀更干脆）。
            p.destroyForcibly();
            // 等它真正退出，避免句柄泄漏。
            try {
                // 最多等 5 秒。
                p.waitFor(5, java.util.concurrent.TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                // 恢复中断标记。
                Thread.currentThread().interrupt();
            }
        }
    }

    /**
     * 删除文件，任何异常都吞掉（清理失败不应掩盖真正的错误）。
     *
     * <p>为什么要重试：Windows 上刚被强杀的 ffmpeg 进程可能还持有文件句柄，
     * 立刻 delete() 会返回 false 并留下一个 0 字节的临时文件——这正是原版
     * “导出失败后目录里堆满 .xxx-ascii-*.mp4”的原因。这里最多重试 2 秒。</p>
     */
    private static void deleteQuietly(File f) {
        // null 跳过。
        if (f == null) {
            return;
        }
        // 最多尝试 20 次，每次间隔 100ms（合计 2 秒），足够等句柄释放。
        for (int i = 0; i < 20; i++) {
            // 已经不存在说明目标达成。
            if (!f.exists()) {
                return;
            }
            // 尝试删除，成功就返回。
            if (f.delete()) {
                return;
            }
            // 休眠等待文件句柄释放；被中断则直接结束重试。
            try {
                Thread.sleep(100L);
            } catch (InterruptedException e) {
                // 恢复中断标记，避免吞掉中断信号。
                Thread.currentThread().interrupt();
                // 结束重试。
                return;
            }
        }
    }

    /**
     * 读取日志末尾一段作为错误详情，避免把几十 MB 日志塞进页面。
     */
    private static String tail(File log) {
        // 文件不存在说明没日志可看。
        if (log == null || !log.isFile()) {
            return "无详细信息";
        }
        // 用 try-with-resources 读文件。
        try {
            // 读全部字节（单个导出日志通常只有几 KB 到几 MB）。
            byte[] all = Files.readAllBytes(log.toPath());
            // 只取最后 400 字节。
            int from = Math.max(0, all.length - 400);
            // 解码成文本并去空白。
            String s = new String(all, from, all.length - from, java.nio.charset.StandardCharsets.UTF_8).trim();
            // 空日志给占位说明。
            return s.isEmpty() ? "无详细信息" : s;
        } catch (IOException e) {
            // 读失败给占位说明。
            return "无详细信息";
        }
    }

    /**
     * Windows 用 NUL 设备作为空输入，其它平台用 /dev/null。
     */
    private static boolean isWindowsNull() {
        // 复用工具类的平台判断，避免两处不一致。
        return FfmpegTools.IS_WINDOWS;
    }

    /**
     * 导出失败异常：消息会原样展示给用户，所以文案必须能直接看懂。
     */
    public static class ExportException extends Exception {
        /**
         * 序列化版本号。
         */
        private static final long serialVersionUID = 1L;

        /**
         * 构造：只带消息。
         */
        public ExportException(String message) {
            // 交给父类保存消息。
            super(message);
        }
    }

    /**
     * 用户取消导出（与失败区分，取消不应弹“失败”提示）。
     */
    public static class CancelledException extends Exception {
        /**
         * 序列化版本号。
         */
        private static final long serialVersionUID = 1L;

        /**
         * 构造：固定文案。
         */
        public CancelledException() {
            // 直接给出“已取消”，前端据此显示中性提示。
            super("已取消导出");
        }
    }
}
