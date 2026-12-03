package com.xumou.ascii;

import android.content.Context;
import android.graphics.Bitmap;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMetadataRetriever;
import android.media.MediaMuxer;
import android.net.Uri;
import android.util.Log;
import android.view.Surface;

import java.io.File;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.Locale;

/**
 * 徐某字符视频播放/导出器 —— 字符视频导出器（MediaCodec 编码 + MediaMuxer 封装）。
 * <p>
 * 知识点与“长视频修复”的落地方式（对应 SPEC 第 3 节）：
 * 1. 视频：每一步都把字符画渲染成位图，用 EGL 画到编码器的输入 Surface 上，
 * 编码器（H.264）输出压缩帧，MediaMuxer 封装成 MP4。Surface 输入是硬件编码器的标准用法，
 * 比 YUV 输入快得多，也不需要我们自己算 NV12 布局。
 * 2. 音频：不重新编码，直接用另一个 MediaExtractor 读源文件的压缩音频样本，
 * 按时间戳原样写进 MediaMuxer——这样音质无损、CPU 几乎为零。
 * 并且**音频永远不会决定结束**：只写到“最后一帧视频的时间戳”为止，
 * 音频比视频短也不会截断视频（这正是原版 -shortest 的 bug 来源）。
 * 3. 全部帧先写进应用私有缓存目录的临时文件，**成功且校验通过后**才复制进公共 Movies，
 * 避免公共目录出现半成品。
 * 4. 逐帧计数校验：期望帧数 = 源时长 × 帧率，实际写入帧数 < 期望×0.98 就判定“导出中断”，
 * 删除临时文件并抛异常；再叠加一次“产物时长 ≈ 源时长”的二次校验。
 * 5. 文件名冲突自动加 _1/_2（由 MediaStoreHelper 负责），绝不覆盖已有文件。
 * 6. 所有资源（解码器/编码器/EGL/Muxer）都在 finally 里释放，取消导出也不留垃圾。
 */
public final class VideoExporter {

    /**
     * 质量档：低（码率小、文件小）。
     */
    public static final int QUALITY_LOW = 0;
    /**
     * 质量档：中（默认）。
     */
    public static final int QUALITY_MID = 1;
    /**
     * 质量档：高（码率大、画质好）。
     */
    public static final int QUALITY_HIGH = 2;
    /**
     * 日志标签。
     */
    private static final String TAG = "XuMouExport";
    /**
     * 帧数校验容差：实际帧数至少达到期望帧数的 98%（SPEC 强制要求）。
     */
    private static final double FRAME_TOLERANCE = 0.98;

    /**
     * 工具类，禁止实例化。
     */
    private VideoExporter() {
    }

    /**
     * 把整段视频导出成字符画 H.264 MP4。
     *
     * @param ctx      上下文
     * @param src      源视频地址
     * @param info     源媒体信息（时长/尺寸/旋转/音轨）
     * @param columns  字符列数（10~800）
     * @param fps      输出帧率（1~60）
     * @param fill     是否背景填充
     * @param quality  质量档（QUALITY_LOW/MID/HIGH）
     * @param listener 进度与取消回调
     * @return 导出结果（含公共目录 Uri）
     * @throws IOException        编码/写入失败
     * @throws CancelledException 用户取消
     */
    public static Result export(Context ctx, Uri src, MediaInfo info, int columns, int fps,
                                boolean fill, int quality, Listener listener) throws IOException, CancelledException {
        // 列数夹到合法范围，防止外部传入非法值。
        final int cols = XuMouAsciiEngine.clampColumns(columns);
        // 帧率夹到 1~60。
        final int frameRate = Math.max(1, Math.min(60, fps));
        // 字符行数：按源视频显示宽高与字符格比例换算。
        final int rows = XuMouAsciiEngine.rowCount(info.width, info.height, cols);
        // 行数非法说明源尺寸异常，直接失败。
        if (rows <= 0) {
            // 抛出可读错误。
            throw new IOException("源视频尺寸无效，无法计算字符行数");
        }
        // 字符画原始宽度（列数 × 4）。
        final int outW = cols * XuMouAsciiEngine.CELL_W;
        // 字符画原始高度（行数 × 8）。
        final int outH = rows * XuMouAsciiEngine.CELL_H;
        // 期望帧数 = 时长（秒）× 帧率，四舍五入并至少 1 帧。
        final long expected = Math.max(1L, Math.round(info.durationUs / 1000000.0 * frameRate));
        // 通知界面当前阶段。
        listener.onStage("准备编码器：" + cols + " 列 × " + rows + " 行，输出 " + outW + "×" + outH);
        // 选出可用的 H.264 编码器（要求支持 Surface 输入）。
        MediaCodecInfo codecInfo = findAvcEncoder();
        // 找不到编码器就无法导出。
        if (codecInfo == null) {
            // 抛出可读错误。
            throw new IOException("本机没有可用的 H.264 硬件/软件编码器");
        }
        // 取该编码器的能力（对齐要求、最大分辨率），避免配置了它不支持的尺寸。
        MediaCodecInfo.CodecCapabilities caps = codecInfo.getCapabilitiesForType("video/avc");
        // 视频能力对象。
        MediaCodecInfo.VideoCapabilities vc = caps.getVideoCapabilities();
        // 宽度对齐要求（一般是 16 或 2）。
        int wAlign = Math.max(1, vc.getWidthAlignment());
        // 高度对齐要求。
        int hAlign = Math.max(1, vc.getHeightAlignment());
        // 编码器支持的最大宽度。
        int maxW = vc.getSupportedWidths().getUpper();
        // 编码器支持的最大高度。
        int maxH = vc.getSupportedHeights().getUpper();
        // 实际编码宽度：不超过字符画原始宽度，也不超过 1920（控制内存与兼容性）与硬件上限。
        int encW = Math.min(outW, Math.min(1920, maxW));
        // 向下对齐到编码器要求。
        encW = Math.max(wAlign, encW - (encW % wAlign));
        // 编码高度按原比例换算，保证画面不变形。
        int encH = (int) Math.round((double) outH * encW / outW);
        // 向下对齐。
        encH = Math.max(hAlign, encH - (encH % hAlign));
        // 高度也不允许超过硬件上限。
        if (encH > maxH) {
            // 先卡到上限。
            encH = maxH - (maxH % hAlign);
            // 宽度随之等比缩小。
            encW = (int) Math.round((double) outW * encH / outH);
            // 再对齐一次。
            encW = Math.max(wAlign, encW - (encW % wAlign));
        }
        // 通知界面实际编码分辨率（可能因硬件限制小于字符画原始尺寸）。
        listener.onStage("编码器：" + codecInfo.getName() + " · 输出 " + encW + "×" + encH);

        // 临时输出文件：放在应用私有缓存，成功的最后一步才复制到公共目录。
        File tempFile = new File(ctx.getCacheDir(),
                "xu-ascii-" + System.currentTimeMillis() + "-" + (int) (Math.random() * 100000) + ".mp4");
        // 帧读取器（源视频解码）。
        VideoFrameReader reader = null;
        // 编码器。
        MediaCodec encoder = null;
        // EGL 绘制器。
        EglDrawer drawer = null;
        // 封装器。
        MediaMuxer muxer = null;
        // 音频复制器。
        AudioCopier audio = null;
        // 可复用缓冲的帧渲染器（800 列时一帧输出位图约 23 MB，必须复用，否则长视频会 OOM）。
        XuMouAsciiEngine.FrameRenderer renderer = new XuMouAsciiEngine.FrameRenderer();
        // 封装状态（轨道号、已写帧数等）。
        MuxerState state = new MuxerState();
        // 是否已成功完成（决定临时文件是否保留）。
        boolean success = false;
        try {
            // 打开源视频解码器。
            reader = new VideoFrameReader(ctx, src, info);
            // 打开音频复制器（没有音轨时内部会保持 track=-1，静默跳过）。
            audio = new AudioCopier();
            // 尝试打开音频（失败不影响视频导出）。
            boolean withAudio = audio.open(ctx, src);
            // 记录“是否真的带音频”。
            state.withAudio = withAudio;

            // 构造编码格式。
            MediaFormat format = MediaFormat.createVideoFormat("video/avc", encW, encH);
            // 关键：用 Surface 作为编码器输入（硬件编码的标准方式）。
            format.setInteger(MediaFormat.KEY_COLOR_FORMAT,
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            // 码率：按像素数与帧率估算，再夹到合理区间。
            format.setInteger(MediaFormat.KEY_BIT_RATE, calcBitrate(encW, encH, frameRate, quality));
            // 编码器建议帧率：部分硬件编码器限制在 30，这里取较小值更兼容（真实帧率由 PTS 决定）。
            format.setInteger(MediaFormat.KEY_FRAME_RATE, Math.min(frameRate, 30));
            // I 帧间隔 1 秒，方便拖动预览。
            format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);
            // 按编码器名字创建实例（避免 createEncoderByType 选到别的实现）。
            encoder = MediaCodec.createByCodecName(codecInfo.getName());
            // 配置为编码模式（最后一个参数 CONFIGURE_FLAG_ENCODE）。
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            // 启动编码器。
            encoder.start();
            // 取得编码器输入 Surface（我们往上画字符画）。
            Surface inputSurface = encoder.createInputSurface();
            // 建立 EGL 环境并绑定该 Surface。
            drawer = new EglDrawer(inputSurface, encW, encH);
            // 创建封装器（MP4）。
            muxer = new MediaMuxer(tempFile.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);
            // 把封装器交给状态对象。
            state.muxer = muxer;

            // 当前帧解码缓冲：始终保存“最近解出的一帧”。
            Bitmap frameBmp = null;
            // 实际渲染（送进编码器）的帧数。
            long rendered = 0L;
            // 上次上报的百分比，避免同一百分比重复刷新界面。
            int lastPercent = -1;
            // 按目标帧率逐帧推进。
            for (long k = 0; k < expected; k++) {
                // 用户取消：立刻跳出。
                if (listener.isCancelled()) {
                    // 抛出取消异常，finally 会清理临时文件。
                    throw new CancelledException();
                }
                // 该帧对应的源时间戳（微秒）：第 k 帧应显示在 k/fps 秒处。
                long targetUs = k * 1000000L / frameRate;
                // 解码到目标时间（内部顺序解码，超过目标就停）。
                boolean ok = reader.advanceTo(targetUs);
                // 源视频提前结束：跳出循环，让后面的帧数校验判定“导出中断”。
                if (!ok) {
                    // 记录日志，便于排查是哪一段截断。
                    Log.w(TAG, "源视频在 " + targetUs + "us 处提前结束，已渲染 " + rendered + " 帧");
                    // 结束循环。
                    break;
                }
                // 取当前解码帧（复用位图，调用方不能长期持有）。
                frameBmp = reader.getBitmap();
                // 渲染字符画（复用同一套引擎与缓冲，保证与预览逐像素一致）。
                Bitmap ascii = renderer.render(frameBmp, cols, fill);
                // 渲染失败（极端尺寸）跳过该帧，但计数照旧由校验兜底。
                if (ascii == null) {
                    // 继续下一帧。
                    continue;
                }
                // 画到编码器 Surface 上。
                drawer.drawBitmap(ascii);
                // 设置该帧的显示时间戳（纳秒），决定输出视频的帧率与时长。
                drawer.setPresentationTime(targetUs * 1000L);
                // 提交这一帧。
                drawer.swapBuffers();
                // 渲染计数加一。
                rendered++;
                // 把编码器已经产出的数据写进封装器。
                drainEncoder(encoder, state, audio, false);
                // 计算进度百分比。
                int percent = (int) Math.min(100L, rendered * 100L / expected);
                // 百分比变化时才回调，减少 UI 刷新次数。
                if (percent != lastPercent) {
                    // 记录本次百分比。
                    lastPercent = percent;
                    // 上报进度。
                    listener.onProgress(percent, rendered, expected);
                }
            }
            // 通知界面进入收尾阶段。
            listener.onStage("正在收尾编码…");
            // 通知编码器输入结束。
            try {
                // 发送 EOS 信号（Surface 输入用 signalEndOfInputStream）。
                encoder.signalEndOfInputStream();
            } catch (Exception e) {
                // 个别编码器不支持该调用，忽略后继续 drain（可能拿不到 EOS，下面用超时兜底）。
                Log.w(TAG, "signalEndOfInputStream 失败：" + e.getMessage());
            }
            // 把剩余编码数据全部写出。
            drainEncoder(encoder, state, audio, true);
            // 把剩下还没写的音频样本写到“最后一帧视频的时间戳”为止。
            writeAudioUpTo(state, audio, state.lastVideoPtsUs);
            // 停止封装器（写入 MP4 的索引/moov 原子在这里完成）。
            if (state.started) {
                // 停止封装，异常说明文件写入失败。
                muxer.stop();
                // 标记已停止，finally 不再重复调用。
                state.stopped = true;
            }
            // 通知界面开始校验。
            listener.onStage("正在校验帧数与时长…");
            // 第一重校验：实际帧数必须达到期望帧数的 98%。
            if (state.writtenFrames < (long) Math.ceil(expected * FRAME_TOLERANCE)) {
                // 组装错误信息，包含实际/期望帧数，方便用户判断。
                throw new IOException(String.format(Locale.ROOT,
                        "导出中断：实际写入 %d 帧，期望 %d 帧（低于 %.0f%%），已删除半成品",
                        state.writtenFrames, expected, FRAME_TOLERANCE * 100));
            }
            // 第二重校验：产物时长与源时长比对（容差同样 2%）。
            long outDurationMs = probeDurationMs(tempFile);
            // 源时长（毫秒）。
            long srcDurationMs = info.durationUs / 1000L;
            // 只有当两边都有有效值时才比较（个别容器读不出产物时长）。
            if (outDurationMs > 0 && srcDurationMs > 0
                    && outDurationMs < (long) (srcDurationMs * FRAME_TOLERANCE)) {
                // 时长明显偏短，判定导出中断。
                throw new IOException(String.format(Locale.ROOT,
                        "导出中断：产物时长 %d ms，源时长 %d ms，已删除半成品",
                        outDurationMs, srcDurationMs));
            }
            // 通知界面开始复制到公共目录。
            listener.onStage("正在保存到 Movies/徐某字符画…");
            // 生成带参数的文件名（不含扩展名，扩展名由 MediaStoreHelper 补）。
            String baseName = String.format(Locale.ROOT, "xumou-ascii-%dcol-%dfps-%s",
                    cols, frameRate, MediaStoreHelper.timestampPrefix().substring("xumou-ascii-".length()));
            // 复制进公共视频目录（内部会处理重名 _1/_2）。
            Uri outUri = MediaStoreHelper.publishVideo(ctx, tempFile, baseName);
            // 标记成功，finally 才会删除临时文件。
            success = true;
            // 通知进度 100%。
            listener.onProgress(100, state.writtenFrames, expected);
            // 返回结果。
            return new Result(outUri, state.writtenFrames, expected, encW, encH, withAudio);
        } catch (CancelledException e) {
            // 用户取消：清理后原样上抛。
            throw e;
        } catch (IOException e) {
            // IO/校验失败：原样上抛（界面提示原因）。
            throw e;
        } catch (Exception e) {
            // 其它异常（编码器初始化失败等）包装成 IOException。
            throw new IOException("导出失败：" + e.getMessage(), e);
        } finally {
            // 释放 EGL（必须在编码器停止前解绑 Surface）。
            if (drawer != null) {
                // 释放 GL/EGL 资源，失败不影响结果。
                try {
                    drawer.release();
                } catch (Exception ignored) {
                    // 忽略释放异常。
                }
            }
            // 停止并释放编码器。
            if (encoder != null) {
                try {
                    // 停止编码器（会释放输入 Surface）。
                    encoder.stop();
                } catch (Exception ignored) {
                    // 已经异常时 stop 也可能抛，忽略。
                }
                try {
                    // 释放编码器。
                    encoder.release();
                } catch (Exception ignored) {
                    // 忽略。
                }
            }
            // 释放封装器（未 stop 过就先 stop，避免 MP4 索引缺失）。
            if (muxer != null) {
                // 只有开始过且没停过才需要 stop。
                if (state.started && !state.stopped) {
                    try {
                        // 尝试正常收尾。
                        muxer.stop();
                    } catch (Exception ignored) {
                        // 数据不完整时 stop 会失败，忽略（反正要删文件）。
                    }
                }
                try {
                    // 释放封装器。
                    muxer.release();
                } catch (Exception ignored) {
                    // 忽略。
                }
            }
            // 释放音频复制器。
            if (audio != null) {
                // 释放内部 extractor。
                audio.release();
            }
            // 释放帧读取器。
            if (reader != null) {
                // 释放解码器与解封装器。
                reader.release();
            }
            // 释放渲染器占用的缓冲位图（800 列时约 23 MB，必须及时回收）。
            renderer.releaseBuffers();
            // 失败或取消时删除临时文件，绝不留半成品。
            if (!success && tempFile.exists()) {
                // 删除失败也不影响主流程（系统会回收缓存目录）。
                if (!tempFile.delete()) {
                    // 记录日志便于排查。
                    Log.w(TAG, "临时文件删除失败：" + tempFile.getAbsolutePath());
                }
            }
        }
    }

    /**
     * 按分辨率和质量档估算码率（bit/s）。
     */
    private static int calcBitrate(int w, int h, int fps, int quality) {
        // 每像素比特数：低 0.08、中 0.12、高 0.20（经验值，字符画细节多，比普通视频略高）。
        double bpp = (quality == QUALITY_HIGH) ? 0.20 : (quality == QUALITY_LOW ? 0.08 : 0.12);
        // 码率 = 宽 × 高 × 帧率 × 每像素比特。
        double bits = (double) w * h * fps * bpp;
        // 夹到 1Mbps ~ 24Mbps，避免过低糊成一片、过高撑爆存储。
        long value = (long) Math.max(1000000.0, Math.min(24000000.0, bits));
        // 转 int 返回（已在上限内，强转安全）。
        return (int) value;
    }

    /**
     * 找出第一个支持 Surface 输入的 H.264 编码器；找不到返回 null。
     */
    private static MediaCodecInfo findAvcEncoder() {
        // 取系统里所有“常规”编解码器（不含别名）。
        MediaCodecList list = new MediaCodecList(MediaCodecList.REGULAR_CODECS);
        // 遍历全部编码器。
        for (MediaCodecInfo info : list.getCodecInfos()) {
            // 只要编码器（解码器不能用来导出）。
            if (!info.isEncoder()) {
                continue;
            }
            // 逐个检查它支持的 MIME 类型。
            for (String type : info.getSupportedTypes()) {
                // 只关心 H.264。
                if (!type.equalsIgnoreCase("video/avc")) {
                    continue;
                }
                try {
                    // 取能力信息，确认支持 Surface 输入。
                    MediaCodecInfo.CodecCapabilities caps = info.getCapabilitiesForType(type);
                    // 遍历它支持的颜色格式。
                    for (int color : caps.colorFormats) {
                        // COLOR_FormatSurface 表示可以用输入 Surface 编码。
                        if (color == MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface) {
                            // 找到可用编码器。
                            return info;
                        }
                    }
                } catch (Exception ignored) {
                    // 个别编码器能力查询会抛异常，跳过即可。
                }
            }
        }
        // 没有可用编码器。
        return null;
    }

    /**
     * 读取 MP4 时长（毫秒）；读不到返回 0。
     */
    private static long probeDurationMs(File file) {
        // 元数据读取器。
        MediaMetadataRetriever mmr = new MediaMetadataRetriever();
        try {
            // 直接读文件路径。
            mmr.setDataSource(file.getAbsolutePath());
            // 取时长字符串。
            String d = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION);
            // 解析成毫秒，空值按 0 处理。
            return (d == null || d.isEmpty()) ? 0L : Long.parseLong(d.trim());
        } catch (Exception e) {
            // 读不到就返回 0，让上层只用帧数校验。
            return 0L;
        } finally {
            // 释放读取器。
            try {
                mmr.release();
            } catch (Exception ignored) {
                // 忽略。
            }
        }
    }

    /**
     * 把编码器已经产出的压缩帧写进封装器。
     *
     * @param endOfStream true 表示输入已结束，需要一直排空到 EOS
     */
    private static void drainEncoder(MediaCodec encoder, MuxerState state, AudioCopier audio,
                                     boolean endOfStream) throws IOException {
        // 复用 BufferInfo，避免每帧分配。
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        // 收尾模式下的空转计数，防止编码器不回 EOS 时死循环。
        int idle = 0;
        // 循环取输出。
        while (true) {
            // 非收尾模式用 0 超时（有多少取多少，不阻塞渲染）；收尾模式给 10ms 等编码器。
            int idx = encoder.dequeueOutputBuffer(info, endOfStream ? 10000L : 0L);
            // 暂时没有输出。
            if (idx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                // 非收尾模式直接返回，等下一帧再来取。
                if (!endOfStream) {
                    // 返回主循环继续渲染。
                    return;
                }
                // 收尾模式：最多等 300 次（约 3 秒），超时就放弃（后面帧数校验会兜底）。
                if (++idle > 300) {
                    // 记录日志。
                    Log.w(TAG, "等待编码器 EOS 超时");
                    // 放弃等待。
                    return;
                }
                // 继续等待。
                continue;
            }
            // 输出格式确定：这是唯一能拿 addTrack 的时机。
            if (idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                // 还没开始封装时才添加轨道。
                if (!state.started) {
                    // 添加视频轨，返回轨道号。
                    state.videoTrack = state.muxer.addTrack(encoder.getOutputFormat());
                    // 有音频就同时添加音频轨（必须在 start 之前）。
                    if (audio != null && audio.hasFormat()) {
                        // 添加音频轨。
                        state.audioTrack = state.muxer.addTrack(audio.format);
                    }
                    // 启动封装器，之后才能 writeSampleData。
                    state.muxer.start();
                    // 标记已启动。
                    state.started = true;
                    // 刚启动时先把“预读的第一条音频样本”写出去，保证音轨不为空。
                    writeAudioUpTo(state, audio, 0L);
                }
                // 继续取数据。
                continue;
            }
            // 其它负数状态忽略。
            if (idx < 0) {
                // 继续。
                continue;
            }
            // 取出编码后的缓冲。
            ByteBuffer outBuf = encoder.getOutputBuffer(idx);
            // 配置帧（SPS/PPS）已经通过 format 传给了 muxer，这里必须跳过。
            if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                // 清零长度，表示没有真实数据。
                info.size = 0;
            }
            // 有数据且已经开始封装才写。
            if (info.size > 0 && outBuf != null && state.started) {
                // 对齐到有效数据区。
                outBuf.position(info.offset);
                // 设置上限。
                outBuf.limit(info.offset + info.size);
                // 写入视频轨。
                state.muxer.writeSampleData(state.videoTrack, outBuf, info);
                // 写入帧数加一（64 位整数，长视频也不会溢出）。
                state.writtenFrames++;
                // 记录最后一帧的时间戳，音频只写到这个位置。
                state.lastVideoPtsUs = info.presentationTimeUs;
                // 交错写入音频：把时间戳不晚于当前视频帧的音频样本都写出去。
                writeAudioUpTo(state, audio, info.presentationTimeUs);
            }
            // 释放输出缓冲（不渲染到 Surface）。
            encoder.releaseOutputBuffer(idx, false);
            // 收到 EOS 就结束。
            if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                // 退出循环。
                return;
            }
        }
    }

    /**
     * 把音频样本写到指定时间戳为止（音频永远跟随视频，绝不反过来截断视频）。
     */
    private static void writeAudioUpTo(MuxerState state, AudioCopier audio, long limitUs) {
        // 没有音频/没加音轨/还没开始封装时什么都不做。
        if (audio == null || !audio.hasFormat() || state.audioTrack < 0 || !state.started) {
            // 直接返回。
            return;
        }
        // 逐条写出。
        while (audio.hasSample()) {
            // 样本时间戳超过上限就停（留到后面帧再写）。
            if (audio.ptsUs > limitUs) {
                // 停止本次写入。
                return;
            }
            // 组装 BufferInfo：偏移 0、长度取样本大小、时间戳与标志沿用源样本。
            MediaCodec.BufferInfo ai = new MediaCodec.BufferInfo();
            // 设置有效数据区。
            ai.set(0, audio.size, audio.ptsUs, audio.flags);
            // 写入音频轨；Muxer 会按时间戳排序。
            state.muxer.writeSampleData(state.audioTrack, audio.buffer, ai);
            // 读下一条样本（内部已 advance）。
            audio.readNext();
        }
    }

    /**
     * 导出进度与取消回调。
     */
    public interface Listener {
        /**
         * 进度回调（0~100，已渲染帧数，期望帧数）。
         */
        void onProgress(int percent, long rendered, long expected);

        /**
         * 阶段说明（例如“正在编码第 3 秒”“正在校验产物”）。
         */
        void onStage(String stage);

        /**
         * 是否已被用户取消；返回 true 时导出器会立刻清理并退出。
         */
        boolean isCancelled();
    }

    /**
     * 用户取消导出时抛出，界面据此提示“已取消”而不是“失败”。
     */
    public static final class CancelledException extends Exception {
        /**
         * 固定文案，界面直接展示。
         */
        public CancelledException() {
            // 调用父类构造器保存消息。
            super("导出已取消");
        }
    }

    /**
     * 导出结果。
     */
    public static final class Result {
        /**
         * 公共目录里的最终文件 Uri。
         */
        public final Uri uri;
        /**
         * 实际写入的帧数。
         */
        public final long frames;
        /**
         * 期望帧数（源时长 × 帧率）。
         */
        public final long expected;
        /**
         * 编码输出宽（可能因硬件上限小于字符画原始宽度）。
         */
        public final int outW;
        /**
         * 编码输出高。
         */
        public final int outH;
        /**
         * 是否包含音轨。
         */
        public final boolean withAudio;

        /**
         * 简单构造器，字段只读。
         */
        Result(Uri uri, long frames, long expected, int outW, int outH, boolean withAudio) {
            // 保存 Uri。
            this.uri = uri;
            // 保存实际帧数。
            this.frames = frames;
            // 保存期望帧数。
            this.expected = expected;
            // 保存输出宽。
            this.outW = outW;
            // 保存输出高。
            this.outH = outH;
            // 保存是否带音频。
            this.withAudio = withAudio;
        }
    }

    /**
     * 封装状态容器（避免大量参数在方法间传递）。
     */
    private static final class MuxerState {
        /**
         * 封装器。
         */
        MediaMuxer muxer;
        /**
         * 视频轨号。
         */
        int videoTrack = -1;
        /**
         * 音频轨号。
         */
        int audioTrack = -1;
        /**
         * 是否已 start。
         */
        boolean started;
        /**
         * 是否已 stop。
         */
        boolean stopped;
        /**
         * 实际写入的视频帧数（64 位，长视频安全）。
         */
        long writtenFrames;
        /**
         * 最后一帧视频的时间戳（微秒）。
         */
        long lastVideoPtsUs;
        /**
         * 是否带音频。
         */
        boolean withAudio;
    }

    /**
     * 音频复制器：读源文件压缩音频样本，原样写进 muxer（不重编码，无损且几乎不耗 CPU）。
     */
    private static final class AudioCopier {
        /**
         * 解封装器。
         */
        MediaExtractor extractor;
        /**
         * 音频轨格式。
         */
        MediaFormat format;
        /**
         * 复用的样本缓冲（1MB 足够放下任意一帧压缩音频）。
         */
        ByteBuffer buffer = ByteBuffer.allocateDirect(1024 * 1024);
        /**
         * 当前样本时间戳（微秒）。
         */
        long ptsUs;
        /**
         * 当前样本标志（关键帧等）。
         */
        int flags;
        /**
         * 当前样本字节数。
         */
        int size;
        /**
         * 是否还有可用样本。
         */
        boolean hasSample;

        /**
         * 打开源文件的音频轨。
         *
         * @return true = 找到并成功预读第一条样本；false = 没有音频轨（静默导出纯视频）
         */
        boolean open(Context ctx, Uri uri) {
            try {
                // 新建解封装器。
                extractor = new MediaExtractor();
                // 打开数据源。
                extractor.setDataSource(ctx, uri, null);
                // 找第一条音频轨。
                for (int i = 0; i < extractor.getTrackCount(); i++) {
                    // 轨道格式。
                    MediaFormat f = extractor.getTrackFormat(i);
                    // 轨道 MIME。
                    String mime = f.getString(MediaFormat.KEY_MIME);
                    // 只要音频轨。
                    if (mime != null && mime.startsWith("audio/")) {
                        // 记录格式。
                        format = f;
                        // 选中轨道。
                        extractor.selectTrack(i);
                        // 预读第一条样本：保证 muxer 里音轨一定有数据，stop() 才不会报错。
                        readNext();
                        // 找到就结束。
                        return true;
                    }
                }
            } catch (Exception e) {
                // 打不开音频就当纯视频导出，不阻断流程。
                Log.w(TAG, "音频轨打开失败：" + e.getMessage());
            }
            // 没有可用音频。
            return false;
        }

        /**
         * 是否有有效音频格式。
         */
        boolean hasFormat() {
            // 格式存在即表示可以加音轨。
            return format != null;
        }

        /**
         * 是否还有样本待写。
         */
        boolean hasSample() {
            // 由 readNext 维护。
            return hasSample;
        }

        /**
         * 读下一条样本到 buffer；读不到时 hasSample 置 false。
         */
        void readNext() {
            // 没有解封装器就没样本。
            if (extractor == null) {
                // 标记无样本。
                hasSample = false;
                // 返回。
                return;
            }
            // 清空缓冲，避免残留数据干扰。
            buffer.clear();
            // 读一条样本。
            int n = extractor.readSampleData(buffer, 0);
            // 读不到（-1）表示音频结束。
            if (n < 0) {
                // 标记无样本。
                hasSample = false;
                // 大小清零。
                size = 0;
                // 返回。
                return;
            }
            // 记录大小。
            size = n;
            // 记录时间戳。
            ptsUs = extractor.getSampleTime();
            // 记录标志（同步帧信息）。
            flags = extractor.getSampleFlags();
            // 标记有样本。
            hasSample = true;
            // 解封装器前进到下一个样本。
            extractor.advance();
        }

        /**
         * 释放解封装器。
         */
        void release() {
            // 判空释放。
            if (extractor != null) {
                // 释放文件句柄。
                try {
                    extractor.release();
                } catch (Exception ignored) {
                    // 忽略。
                }
                // 置空引用。
                extractor = null;
            }
        }
    }
}
