package com.xumou.ascii;

import android.media.Image;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMuxer;
import android.util.Log;

import java.io.File;
import java.nio.ByteBuffer;

/**
 * 徐某 ASCII 字符视频 · MP4 编码器（MediaCodec H.264 + MediaMuxer）。
 *
 * <p>为什么必须在 Java 侧实现：Qt 6 的 Android 多媒体只提供<b>解码</b>（QMediaPlayer/QVideoSink），
 * 没有暴露 H.264 编码器，也没有封装 MP4 的接口；要导出真正的 MP4 视频，只能调用
 * Android 原生的 {@link MediaCodec} + {@link MediaMuxer}。
 *
 * <p>数据流：
 * <pre>
 *   C++ 渲染字符画 → NV12 byte[] → pushFrame() → MediaCodec 输入缓冲
 *        → drainOutputs() 取 H.264 码流 → MediaMuxer 写入 MP4
 *   源视频音频轨 → MediaExtractor（不解码）→ writeAudioUpTo() → MediaMuxer 原样封装
 * </pre>
 *
 * <p>长视频修复要点：
 * <ul>
 *   <li>帧数用 long 累计，长视频不溢出；</li>
 *   <li>音频不参与“决定结束时间”：视频帧全部写入后编码器才发 EOS，
 *       所以输出长度永远由视频帧数决定，不存在 ffmpeg 的 {@code -shortest} 被音频截断的问题；</li>
 *   <li>调用方（C++ 导出线程）负责帧数校验与临时文件清理，本类只负责编码与封装。</li>
 * </ul>
 */
public final class XuMp4Encoder {
    /**
     * logcat 标签。
     */
    private static final String TAG = "XuMouAscii";
    /**
     * 编码 MIME；H.264(AVC) 是兼容性最好的选择。
     */
    private static final String MIME_VIDEO = "video/avc";
    /**
     * 单次 dequeue 的等待时间（微秒）：20ms 足够，又不会长时间卡住取消操作。
     */
    private static final long DEQUEUE_TIMEOUT_US = 20000L;

    /**
     * H.264 编码器。
     */
    private MediaCodec mCodec;
    /**
     * MP4 封装器。
     */
    private MediaMuxer mMuxer;
    /**
     * 音频采样提取器（不解码，直接复制压缩码流）。
     */
    private MediaExtractor mAudioExtractor;

    /**
     * 编码输出的视频轨道格式（INFO_OUTPUT_FORMAT_CHANGED 时获得）。
     */
    private MediaFormat mVideoFormat;
    /**
     * 编码器使用的颜色格式，决定输入缓冲怎么填。
     */
    private int mColorFormat = MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible;

    /**
     * 视频轨道索引。
     */
    private int mVideoTrack = -1;
    /**
     * 源文件音频轨道索引（MediaExtractor 内）。
     */
    private int mSourceAudioTrack = -1;
    /**
     * 封装器音频轨道索引。
     */
    private int mMuxAudioTrack = -1;
    /**
     * 封装器是否已 start（必须在拿到输出格式后才能 start）。
     */
    private boolean mMuxerStarted;

    /**
     * 编码宽（16 对齐后）。
     */
    private int mWidth;
    /**
     * 编码高（16 对齐后）。
     */
    private int mHeight;
    /**
     * 目标帧率。
     */
    private int mFps;
    /**
     * 已写入封装器的视频帧数（long，长视频安全）。
     */
    private long mFrames;
    /**
     * 最后一帧的时间戳，用于发 EOS 时给一个更大的 pts。
     */
    private long mLastPtsUs;
    /**
     * 音频样本拷贝缓冲（复用，避免每次分配）。
     */
    private ByteBuffer mAudioBuffer;
    /**
     * 音频单帧最大字节数。
     */
    private int mAudioBufferSize = 64 * 1024;
    /**
     * 失败原因；null 表示正常。
     */
    private String mError;
    /**
     * 输出文件路径（取消时用于删除半成品）。
     */
    private String mOutPath;

    /**
     * 构造并初始化编码器。
     *
     * @param outPath   输出 MP4 路径（应为临时文件，成功后由 C++ 改名）
     * @param width     编码宽（C++ 已按 16 对齐）
     * @param height    编码高（C++ 已按 16 对齐）
     * @param fps       输出帧率
     * @param bitrate   目标码率 bit/s
     * @param audioPath 需要复制音频轨的源文件；null 表示不封装音频
     */
    public XuMp4Encoder(String outPath, int width, int height, int fps, int bitrate, String audioPath) {
        // 记住输出路径，cancel() 时要删半成品。
        mOutPath = outPath;
        try {
            // 真正初始化。
            init(width, height, fps, bitrate, audioPath);
        } catch (Throwable t) {
            // 任何失败都记录文本，让 C++ 侧通过 error() 拿到原因。
            mError = "初始化编码器失败：" + t;
            Log.w(TAG, mError);
            // 释放可能已经创建成功的部分资源。
            releaseQuietly();
        }
    }

    /**
     * 初始化 MediaCodec 与 MediaMuxer。
     */
    private void init(int width, int height, int fps, int bitrate, String audioPath) throws Exception {
        // 保存尺寸参数。
        mWidth = width;
        mHeight = height;
        mFps = fps;
        // 取消标志复位。
        mFrames = 0;
        mLastPtsUs = 0;

        // 构造视频格式：H.264，宽高，颜色格式在 createCodec 里按编码器能力选择。
        MediaFormat format = MediaFormat.createVideoFormat(MIME_VIDEO, width, height);
        // 码率：由 C++ 按质量档估算后传入。
        format.setInteger(MediaFormat.KEY_BIT_RATE, bitrate);
        // 帧率：影响编码器的码率分配与关键帧间隔计算。
        format.setInteger(MediaFormat.KEY_FRAME_RATE, fps);
        // 关键帧间隔 1 秒：既方便播放器拖动，也不会让文件太大。
        format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);

        // 创建并配置编码器（内部会尝试多种颜色格式）。
        createCodec(format);

        // 创建 MP4 封装器；MPEG_4 对应 .mp4 容器。
        mMuxer = new MediaMuxer(mOutPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);

        // 有音频源时准备音频轨道（只拿 MediaFormat，不解码）。
        if (audioPath != null && !audioPath.isEmpty()) {
            prepareAudio(audioPath);
        }
    }

    /**
     * 创建 H.264 编码器，并按编码器能力选择颜色格式。
     *
     * <p>优先用 COLOR_FormatYUV420Flexible：可以用 {@link MediaCodec#getInputImage(int)}
     * 拿到带 stride 的 Image，兼容软/硬编码器；不支持时退化为 SemiPlanar（NV12 直接拷）。
     */
    private void createCodec(MediaFormat format) throws Exception {
        // 候选颜色格式，按优先级排列。
        int[] candidates = new int[]{
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Planar
        };
        // 逐个尝试，直到 configure 成功。
        Exception lastError = null;
        for (int candidate : candidates) {
            MediaCodec codec = null;
            try {
                // 设置颜色格式。
                format.setInteger(MediaFormat.KEY_COLOR_FORMAT, candidate);
                // 按 MIME 创建编码器（系统会给出当前设备最优的编码器）。
                codec = MediaCodec.createEncoderByType(MIME_VIDEO);
                // 编码模式配置（第 4 个参数必须是 CONFIGURE_FLAG_ENCODE）。
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                // 启动编码器。
                codec.start();
                // 记下真正生效的颜色格式。
                mColorFormat = candidate;
                // 保存编码器引用。
                mCodec = codec;
                // 成功就结束尝试。
                return;
            } catch (Exception e) {
                // 记录最后一次错误，全部失败时抛出。
                lastError = e;
                // 释放这个未成功的编码器。
                if (codec != null) {
                    try {
                        codec.stop();
                    } catch (Throwable ignored) {
                        // stop 失败无影响。
                    }
                    try {
                        codec.release();
                    } catch (Throwable ignored) {
                        // release 失败无影响。
                    }
                }
            }
        }
        // 三种颜色格式都不支持，说明设备编码器异常。
        throw lastError != null ? lastError : new Exception("没有可用的 H.264 编码器");
    }

    /**
     * 准备音频轨道：从源文件选出第一条音频轨，只记录格式，不解码。
     */
    private void prepareAudio(String audioPath) {
        try {
            // 创建提取器。
            MediaExtractor extractor = new MediaExtractor();
            // 绑定源文件。
            extractor.setDataSource(audioPath);
            // 遍历所有轨道找音频。
            for (int i = 0; i < extractor.getTrackCount(); ++i) {
                // 取轨道格式。
                MediaFormat trackFormat = extractor.getTrackFormat(i);
                // MIME 以 audio/ 开头就是音频轨。
                String mime = trackFormat.getString(MediaFormat.KEY_MIME);
                if (mime != null && mime.startsWith("audio/")) {
                    // 选中这条轨道（后面 readSampleData 才会返回数据）。
                    extractor.selectTrack(i);
                    // 记录索引。
                    mSourceAudioTrack = i;
                    // 单帧最大字节数（部分容器给 -1，这里兜底 64KB）。
                    if (trackFormat.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                        int maxInput = trackFormat.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE);
                        if (maxInput > 0) {
                            mAudioBufferSize = maxInput;
                        }
                    }
                    break;
                }
            }
            // 没找到音频轨：释放提取器，按“无音频”处理（不影响导出视频）。
            if (mSourceAudioTrack < 0) {
                extractor.release();
                return;
            }
            // 分配复用的拷贝缓冲。
            mAudioBuffer = ByteBuffer.allocateDirect(mAudioBufferSize);
            // 保存提取器。
            mAudioExtractor = extractor;
        } catch (Throwable t) {
            // 音频准备失败只降级为“无音频”，不能让整个导出失败。
            Log.w(TAG, "音频轨道准备失败，将导出无声视频：" + t);
            if (mAudioExtractor != null) {
                try {
                    mAudioExtractor.release();
                } catch (Throwable ignored) {
                    // 忽略。
                }
            }
            mAudioExtractor = null;
            mSourceAudioTrack = -1;
            mAudioBuffer = null;
        }
    }

    /**
     * 错误信息。
     *
     * @return null 表示正常
     */
    public String error() {
        return mError;
    }

    /**
     * 送入一帧 NV12 数据。
     *
     * @param nv12  NV12 缓冲（Y 平面 + 交错 UV），长度 = 宽*高*3/2
     * @param ptsUs 显示时间戳（微秒）
     */
    public void pushFrame(byte[] nv12, long ptsUs) {
        // 初始化失败时直接抛出，C++ 侧会当作导出中断处理。
        if (mError != null) {
            throw new IllegalStateException(mError);
        }
        try {
            // 等待一个可写的输入缓冲。
            int inputIndex = mCodec.dequeueInputBuffer(DEQUEUE_TIMEOUT_US);
            // 拿不到缓冲说明编码器处理不过来（超时），必须中断而不是丢帧。
            if (inputIndex < 0) {
                throw new IllegalStateException("编码器输入缓冲超时（dequeueInputBuffer=" + inputIndex + "）");
            }
            // 记录最后一帧时间戳，供发 EOS 使用。
            mLastPtsUs = ptsUs;
            // Flexible 格式：用 Image 接口按 stride 逐行填充，兼容软/硬编码器。
            Image image = mColorFormat == MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible
                    ? mCodec.getInputImage(inputIndex)
                    : null;
            if (image != null) {
                // 按 plane/stride 填 Y 与 UV。
                fillImage(image, nv12);
            } else {
                // SemiPlanar / Planar：直接整块拷贝（Planar 极少走到，尺寸对齐后布局一致）。
                ByteBuffer buffer = mCodec.getInputBuffer(inputIndex);
                if (buffer == null) {
                    throw new IllegalStateException("输入缓冲为空");
                }
                // 清空后写入（buffer 容量 >= nv12 长度）。
                buffer.clear();
                buffer.put(nv12);
            }
            // 交回编码器；size 传 nv12 长度，pts 决定该帧在输出视频里的时间位置。
            mCodec.queueInputBuffer(inputIndex, 0, nv12.length, ptsUs, 0);
            // 取出已编码的码流并写入封装器。
            drainOutputs(false);
            // 顺带写入时间戳不超过“当前帧 + 一帧时长”的音频样本，保持音画大致交错。
            writeAudioUpTo(ptsUs + 1000000L / Math.max(1, mFps));
        } catch (Throwable t) {
            // 记录错误并向 C++ 抛出，触发“导出中断”流程。
            mError = "编码失败：" + t;
            Log.w(TAG, mError);
            throw new IllegalStateException(mError, t);
        }
    }

    /**
     * 把 NV12 数据按 Image 的 plane 布局填进去（处理 rowStride / pixelStride）。
     */
    private void fillImage(Image image, byte[] nv12) {
        // 三个平面：0=Y，1=U(Cb)，2=V(Cr)。
        Image.Plane[] planes = image.getPlanes();
        // 平面不足 3 个说明编码器给的输入缓冲不是标准 YUV420，直接抛错让上层中断。
        if (planes.length < 3) {
            throw new IllegalStateException("编码器输入 Image 平面数异常：" + planes.length);
        }
        // ---- Y 平面 ----
        ByteBuffer yBuffer = planes[0].getBuffer();
        // 行跨度（可能大于宽，硬件编码器常见）。
        int yRowStride = planes[0].getRowStride();
        // 像素跨度（Y 平面一般是 1）。
        int yPixelStride = planes[0].getPixelStride();
        // 逐行逐像素写 Y。
        for (int row = 0; row < mHeight; ++row) {
            // 源行首。
            int src = row * mWidth;
            // 目标行首。
            int dst = row * yRowStride;
            for (int col = 0; col < mWidth; ++col) {
                // 按像素跨度写入，避免行尾 padding 被破坏。
                yBuffer.put(dst + col * yPixelStride, nv12[src + col]);
            }
        }
        // ---- UV 平面 ----
        // NV12 中 UV 平面从 width*height 开始。
        int uvOffset = mWidth * mHeight;
        ByteBuffer uBuffer = planes[1].getBuffer();
        ByteBuffer vBuffer = planes[2].getBuffer();
        int uRowStride = planes[1].getRowStride();
        int uPixelStride = planes[1].getPixelStride();
        int vRowStride = planes[2].getRowStride();
        int vPixelStride = planes[2].getPixelStride();
        // 色度分辨率是亮度的一半。
        int chromaWidth = mWidth / 2;
        int chromaHeight = mHeight / 2;
        for (int row = 0; row < chromaHeight; ++row) {
            for (int col = 0; col < chromaWidth; ++col) {
                // NV12 每 2 字节一组的起点。
                int src = uvOffset + (row * mWidth + col * 2);
                // U 在前，V 在后。
                uBuffer.put(row * uRowStride + col * uPixelStride, nv12[src]);
                vBuffer.put(row * vRowStride + col * vPixelStride, nv12[src + 1]);
            }
        }
    }

    /**
     * 取出编码器输出并写入封装器。
     *
     * @param endOfStream true 表示已发送 EOS，需要一直取到 EOS 标志为止
     */
    private void drainOutputs(boolean endOfStream) {
        // 复用同一个 BufferInfo，避免每次分配。
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        // 循环取出所有可用输出。
        while (true) {
            // endOfStream 时给较长超时，否则 0 表示“有多少取多少”。
            int outputIndex = mCodec.dequeueOutputBuffer(info, endOfStream ? DEQUEUE_TIMEOUT_US : 0);
            if (outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER) {
                // 没有更多数据；EOS 阶段继续等下一轮，非 EOS 阶段直接返回。
                if (!endOfStream) {
                    return;
                }
                continue;
            } else if (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                // 编码器确定了输出格式（含 SPS/PPS），此时才能建轨道并 start 封装器。
                mVideoFormat = mCodec.getOutputFormat();
                startMuxer();
                continue;
            } else if (outputIndex < 0) {
                // INFO_OUTPUT_BUFFERS_CHANGED 已废弃，忽略继续。
                continue;
            }
            // 正常输出缓冲。
            ByteBuffer outputBuffer = mCodec.getOutputBuffer(outputIndex);
            if (outputBuffer != null) {
                // 跳过编解码器配置数据（SPS/PPS），它们由 addTrack 自动处理。
                boolean config = (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
                if (info.size > 0 && !config && mMuxerStarted) {
                    // 定位到有效数据区间。
                    outputBuffer.position(info.offset);
                    outputBuffer.limit(info.offset + info.size);
                    // 写入 MP4 视频轨。
                    mMuxer.writeSampleData(mVideoTrack, outputBuffer, info);
                    // 帧计数（只统计真正写进文件的帧）。
                    ++mFrames;
                }
            }
            // 释放输出缓冲（第二个参数 false 表示不渲染到 Surface）。
            mCodec.releaseOutputBuffer(outputIndex, false);
            // 遇到 EOS 就结束。
            if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                return;
            }
        }
    }

    /**
     * 建立轨道并启动封装器。视频轨道必须等输出格式确定后才能添加。
     */
    private void startMuxer() {
        // 重复调用保护。
        if (mMuxerStarted) {
            return;
        }
        // 添加视频轨道。
        mVideoTrack = mMuxer.addTrack(mVideoFormat);
        // 有音频源时把原音频格式也加一条轨道（压缩码流直接复制，不重新编码）。
        if (mAudioExtractor != null && mSourceAudioTrack >= 0) {
            MediaFormat audioFormat = mAudioExtractor.getTrackFormat(mSourceAudioTrack);
            mMuxAudioTrack = mMuxer.addTrack(audioFormat);
        }
        // 启动封装器；此后再 addTrack 会抛异常。
        mMuxer.start();
        // 标记已启动。
        mMuxerStarted = true;
    }

    /**
     * 把时间戳不超过 limitUs 的音频样本写进封装器。
     *
     * @param limitUs 时间上限（微秒）；Long.MAX_VALUE 表示写完剩余全部
     */
    private void writeAudioUpTo(long limitUs) {
        // 没有音频轨道或封装器未启动时什么都不做。
        if (mAudioExtractor == null || mMuxAudioTrack < 0 || !mMuxerStarted || mAudioBuffer == null) {
            return;
        }
        // 音频样本信息复用对象。
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        while (true) {
            // 当前样本时间戳（微秒）；-1 表示没有更多样本。
            long sampleTime = mAudioExtractor.getSampleTime();
            if (sampleTime < 0) {
                return;
            }
            // 超过上限就留给下一帧继续写（保证音视频交错）。
            if (sampleTime > limitUs) {
                return;
            }
            // 读取一个样本。
            int size = mAudioExtractor.readSampleData(mAudioBuffer, 0);
            if (size < 0) {
                return;
            }
            // 填充 BufferInfo。
            info.offset = 0;
            info.size = size;
            info.presentationTimeUs = sampleTime;
            info.flags = 0;
            // 限定 ByteBuffer 的有效区间。
            mAudioBuffer.position(0);
            mAudioBuffer.limit(size);
            // 写入音频轨。
            mMuxer.writeSampleData(mMuxAudioTrack, mAudioBuffer, info);
            // 移动到下一个样本。
            mAudioExtractor.advance();
        }
    }

    /**
     * 结束编码：发 EOS、冲刷编码器、写完剩余音频、关闭封装器。
     *
     * @return 实际写入 MP4 的视频帧数
     */
    public long finish() {
        // 初始化失败时不能 finish。
        if (mError != null) {
            throw new IllegalStateException(mError);
        }
        try {
            // 发送 EOS：size=0，pts 比最后一帧大一点，flags 置 END_OF_STREAM。
            int inputIndex = mCodec.dequeueInputBuffer(DEQUEUE_TIMEOUT_US);
            if (inputIndex >= 0) {
                mCodec.queueInputBuffer(inputIndex, 0, 0, mLastPtsUs + 1,
                        MediaCodec.BUFFER_FLAG_END_OF_STREAM);
            }
            // 一直取到 EOS，保证所有帧都写进文件。
            drainOutputs(true);
            // 视频写完后把剩余音频样本全部写入（音频比视频短也不会影响视频长度）。
            writeAudioUpTo(Long.MAX_VALUE);
            // 停止封装器（没有写入任何样本时 stop 会抛异常，需要判断）。
            if (mMuxerStarted && mFrames > 0) {
                mMuxer.stop();
            }
            // 释放封装器。
            if (mMuxer != null) {
                mMuxer.release();
                mMuxer = null;
            }
            // 停止并释放编码器。
            if (mCodec != null) {
                mCodec.stop();
                mCodec.release();
                mCodec = null;
            }
            // 释放音频提取器。
            if (mAudioExtractor != null) {
                mAudioExtractor.release();
                mAudioExtractor = null;
            }
            // 返回帧数，供 C++ 侧做 98% 校验。
            return mFrames;
        } catch (Throwable t) {
            // 收尾失败：记录原因并抛出，半成品由 C++ 删除。
            mError = "结束编码失败：" + t;
            Log.w(TAG, mError);
            releaseQuietly();
            throw new IllegalStateException(mError, t);
        }
    }

    /**
     * 取消导出：立即释放所有资源，并删除半成品文件。
     */
    public void cancel() {
        // 释放编码器/封装器（不 stop，直接 release 更稳，避免异常）。
        releaseQuietly();
        // 删除半成品文件（C++ 侧也会删，双保险）。
        try {
            if (mOutPath != null) {
                File file = new File(mOutPath);
                if (file.exists()) {
                    file.delete();
                }
            }
        } catch (Throwable ignored) {
            // 删除失败无影响。
        }
    }

    /**
     * 尽量安静地释放资源：取消/异常路径调用，不能再次抛出。
     */
    private void releaseQuietly() {
        // 释放封装器。
        if (mMuxer != null) {
            try {
                if (mMuxerStarted) {
                    mMuxer.stop();
                }
            } catch (Throwable ignored) {
                // 未写入样本时 stop 必抛，忽略。
            }
            try {
                mMuxer.release();
            } catch (Throwable ignored) {
                // 忽略。
            }
            mMuxer = null;
        }
        // 释放编码器。
        if (mCodec != null) {
            try {
                mCodec.stop();
            } catch (Throwable ignored) {
                // 忽略。
            }
            try {
                mCodec.release();
            } catch (Throwable ignored) {
                // 忽略。
            }
            mCodec = null;
        }
        // 释放音频提取器。
        if (mAudioExtractor != null) {
            try {
                mAudioExtractor.release();
            } catch (Throwable ignored) {
                // 忽略。
            }
            mAudioExtractor = null;
        }
        // 清空标志，避免后续误用。
        mMuxerStarted = false;
        mVideoTrack = -1;
        mMuxAudioTrack = -1;
        mSourceAudioTrack = -1;
    }
}
