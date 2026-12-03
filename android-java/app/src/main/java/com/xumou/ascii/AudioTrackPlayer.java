package com.xumou.ascii;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.media.MediaCodec;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.net.Uri;
import android.util.Log;

import java.io.IOException;
import java.nio.ByteBuffer;

/**
 * 徐某字符视频播放/导出器 —— 音频播放器（MediaExtractor + MediaCodec + AudioTrack）。
 * <p>
 * 知识点：
 * 1. 音频解码链路：MediaExtractor 读压缩音频样本 → MediaCodec 解成 PCM → AudioTrack 送声卡。
 * 2. AudioTrack 的 write(..., WRITE_BLOCKING) 会一直阻塞到数据被消费，天然实现“背压”，
 * 所以解码线程不需要自己算时间，按声卡节奏走就与原视频同步。
 * 3. 暂停：先置 paused 标志，再调用 AudioTrack.pause()；正在阻塞的 write 会在恢复后继续，
 * 因此不会丢采样，也不会出现“暂停后画面走了声音还在播”的问题。
 * 4. 音量：AudioTrack.setVolume(0~1) 直接作用于这条音轨，不影响系统音量。
 * 5. 音频格式（采样率/声道数）以解码器输出的 MediaFormat 为准，不要用容器里的值，
 * 因为部分重编码文件会在解码时才确定真正参数。
 */
public final class AudioTrackPlayer {

    /**
     * 日志标签。
     */
    private static final String TAG = "XuMouAudio";
    /**
     * 解码等待超时（微秒）。
     */
    private static final long TIMEOUT_US = 10000L;

    /**
     * 上下文，用于打开 content:// 数据源。
     */
    private final Context context;
    /**
     * 音频来源。
     */
    private final Uri uri;
    /**
     * 音量（0~1），可随时修改，立即生效。
     */
    private volatile float volume;
    /**
     * 是否正在运行（false 时线程退出并释放资源）。
     */
    private volatile boolean running;
    /**
     * 是否暂停。
     */
    private volatile boolean paused;
    /**
     * 工作线程。
     */
    private Thread thread;
    /**
     * 当前 AudioTrack（用于实时调音量/暂停）。
     */
    private volatile AudioTrack track;

    /**
     * 构造播放器。
     *
     * @param context 上下文
     * @param uri     音频/视频来源（视频文件里取第一条音轨）
     * @param volume  初始音量 0~1
     */
    public AudioTrackPlayer(Context context, Uri uri, float volume) {
        // 保存上下文。
        this.context = context;
        // 保存来源。
        this.uri = uri;
        // 夹一下音量，防止外部传入越界值。
        this.volume = Math.max(0f, Math.min(1f, volume));
    }

    /**
     * 启动后台解码播放线程。
     */
    public void start() {
        // 已经在跑就不重复启动（避免两条线程抢同一个文件）。
        if (thread != null) {
            // 直接返回。
            return;
        }
        // 置运行标志。
        running = true;
        // 新建后台线程，命名为 XuMouAudio，方便 logcat/调试器识别。
        thread = new Thread(this::runLoop, "XuMouAudio");
        // 启动线程。
        thread.start();
    }

    /**
     * 设置暂停/继续。
     */
    public void setPaused(boolean value) {
        // 记录标志，工作线程会读取。
        this.paused = value;
        // 取当前音轨（可能还没创建）。
        AudioTrack t = track;
        // 音轨存在时同步暂停/恢复，保证声音立刻停/立刻响。
        if (t != null) {
            try {
                // 暂停时调用 pause，恢复时调用 play。
                if (value) {
                    // 暂停播放（缓冲区数据保留）。
                    t.pause();
                } else {
                    // 继续播放。
                    t.play();
                }
            } catch (Exception e) {
                // 个别机型在音轨已释放时会抛异常，忽略即可。
                Log.w(TAG, "AudioTrack 状态切换失败：" + e.getMessage());
            }
        }
    }

    /**
     * 实时设置音量（0~1），滑块拖动时调用。
     */
    public void setVolume(float value) {
        // 夹到合法范围。
        this.volume = Math.max(0f, Math.min(1f, value));
        // 音轨已创建时立即生效。
        AudioTrack t = track;
        // 判空后设置。
        if (t != null) {
            try {
                // 直接改这条音轨的音量。
                t.setVolume(this.volume);
            } catch (Exception e) {
                // 释放竞态下可能抛异常，忽略。
                Log.w(TAG, "设置音量失败：" + e.getMessage());
            }
        }
    }

    /**
     * 停止并释放资源（可重复调用）。
     */
    public void release() {
        // 通知线程退出。
        running = false;
        // 取线程引用。
        Thread t = thread;
        // 线程存在就等它结束（最多 1.5 秒，避免界面卡死）。
        if (t != null) {
            try {
                // 唤醒可能在 pause 中睡眠的线程。
                t.interrupt();
                // 等待退出。
                t.join(1500);
            } catch (InterruptedException e) {
                // 当前线程被中断，恢复中断标志即可。
                Thread.currentThread().interrupt();
            }
            // 置空引用。
            thread = null;
        }
        // 线程内部会在 finally 里释放音轨；这里再兜底释放一次（幂等）。
        releaseTrack();
    }

    /**
     * 释放 AudioTrack（幂等，线程退出与外部调用都可能触发）。
     */
    private void releaseTrack() {
        // 取引用。
        AudioTrack t = track;
        // 先置空，防止重复释放。
        track = null;
        // 判空。
        if (t == null) {
            // 已经释放过。
            return;
        }
        try {
            // 停止播放。
            t.stop();
        } catch (Exception ignored) {
            // 未播放/已停止时 stop 会抛异常，忽略。
        }
        try {
            // 释放底层资源。
            t.release();
        } catch (Exception ignored) {
            // 释放失败也就泄漏一个音轨，不致命。
        }
    }

    /**
     * 工作线程主循环：解封装 → 解码 → 写 AudioTrack，直到结尾或被打断。
     */
    private void runLoop() {
        // 解封装器。
        MediaExtractor extractor = null;
        // 解码器。
        MediaCodec codec = null;
        try {
            // 新建解封装器。
            extractor = new MediaExtractor();
            // 打开数据源（content:// 需要 ContentResolver）。
            extractor.setDataSource(context, uri, null);
            // 选中的音频轨下标。
            int audioTrack = -1;
            // 轨道格式。
            MediaFormat format = null;
            // 遍历轨道找第一条音频轨。
            for (int i = 0; i < extractor.getTrackCount(); i++) {
                // 取轨道格式。
                MediaFormat f = extractor.getTrackFormat(i);
                // 取 MIME。
                String mime = f.getString(MediaFormat.KEY_MIME);
                // 只要音频轨。
                if (mime != null && mime.startsWith("audio/")) {
                    // 记录下标。
                    audioTrack = i;
                    // 记录格式。
                    format = f;
                    // 选中该轨。
                    extractor.selectTrack(i);
                    // 找到就退出。
                    break;
                }
            }
            // 没有音轨：直接安静退出（视频照常播放，只是没有声音）。
            if (audioTrack < 0 || format == null) {
                // 记录日志，便于排查“为什么没声音”。
                Log.i(TAG, "源文件没有音频轨，跳过音频播放");
                // 结束线程。
                return;
            }
            // 用轨道 MIME 创建解码器。
            codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME));
            // 配置为 ByteBuffer 输出（我们要 PCM 自己写 AudioTrack）。
            codec.configure(format, null, null, 0);
            // 启动解码器。
            codec.start();
            // 输入是否喂完。
            boolean inputDone = false;
            // 输出是否结束。
            boolean outputDone = false;
            // 复用的输出信息对象，避免每帧分配。
            MediaCodec.BufferInfo bufferInfo = new MediaCodec.BufferInfo();
            // 主循环。
            while (running && !outputDone) {
                // 暂停时睡一会儿，不喂数据也不写音轨（write 会阻塞，所以必须在写之前判断）。
                if (paused) {
                    // 短暂睡眠，降低 CPU 占用。
                    Thread.sleep(20L);
                    // 回到循环开头继续检查。
                    continue;
                }
                // 喂输入。
                if (!inputDone) {
                    // 取输入缓冲。
                    int inIdx = codec.dequeueInputBuffer(TIMEOUT_US);
                    // 拿到缓冲就写数据。
                    if (inIdx >= 0) {
                        // 取缓冲视图。
                        ByteBuffer inBuf = codec.getInputBuffer(inIdx);
                        // 读一个压缩样本。
                        int size = (inBuf == null) ? -1 : extractor.readSampleData(inBuf, 0);
                        // 读不到说明输入结束。
                        if (size < 0) {
                            // 喂 EOS。
                            codec.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                            // 标记输入结束。
                            inputDone = true;
                        } else {
                            // 取时间戳。
                            long pts = extractor.getSampleTime();
                            // 交给解码器。
                            codec.queueInputBuffer(inIdx, 0, size, pts, 0);
                            // 前进到下一个样本。
                            extractor.advance();
                        }
                    }
                }
                // 取解码输出。
                int outIdx = codec.dequeueOutputBuffer(bufferInfo, TIMEOUT_US);
                // 输出格式确定（第一次出声音前必有），据此创建 AudioTrack。
                if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    // 用解码器给的格式建音轨（采样率/声道才是真实值）。
                    createTrack(codec.getOutputFormat());
                    // 继续取数据。
                    continue;
                }
                // 暂时没有数据。
                if (outIdx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                    // 继续尝试。
                    continue;
                }
                // 其它负数状态（输出缓冲变化）忽略。
                if (outIdx < 0) {
                    // 继续。
                    continue;
                }
                // 有 PCM 数据就写进音轨。
                if (bufferInfo.size > 0) {
                    // 取输出缓冲。
                    ByteBuffer outBuf = codec.getOutputBuffer(outIdx);
                    // 缓冲可能为 null（极端情况），跳过。
                    if (outBuf != null) {
                        // 把位置/上限对齐到有效数据区（BufferInfo 的 offset/size）。
                        outBuf.position(bufferInfo.offset);
                        // 上限 = 偏移 + 长度。
                        outBuf.limit(bufferInfo.offset + bufferInfo.size);
                        // 取当前音轨。
                        AudioTrack t = track;
                        // 音轨存在才写。
                        if (t != null) {
                            // 阻塞写入：AudioTrack 消费完才返回，天然对齐实时速度。
                            t.write(outBuf, bufferInfo.size, AudioTrack.WRITE_BLOCKING);
                        }
                    }
                }
                // 记录 EOS 标志。
                outputDone = (bufferInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                // 释放输出缓冲。
                codec.releaseOutputBuffer(outIdx, false);
            }
        } catch (InterruptedException e) {
            // 被打断（release 调用），正常退出。
            Thread.currentThread().interrupt();
        } catch (IOException e) {
            // 打不开文件：记录日志，界面会提示“无声音”，不影响画面。
            Log.w(TAG, "音频打开失败：" + e.getMessage());
        } catch (Exception e) {
            // 解码异常（个别编码不支持）：记录日志后安静退出。
            Log.w(TAG, "音频播放异常：" + e.getMessage());
        } finally {
            // 先释放音轨。
            releaseTrack();
            // 再停解码器。
            if (codec != null) {
                try {
                    // 停止解码器。
                    codec.stop();
                } catch (Exception ignored) {
                    // 忽略。
                }
                try {
                    // 释放解码器。
                    codec.release();
                } catch (Exception ignored) {
                    // 忽略。
                }
            }
            // 最后释放解封装器。
            if (extractor != null) {
                try {
                    // 释放文件句柄。
                    extractor.release();
                } catch (Exception ignored) {
                    // 忽略。
                }
            }
            // 置运行标志，通知外部线程已结束。
            running = false;
        }
    }

    /**
     * 按解码器输出格式创建 AudioTrack，并把音量设为当前值。
     */
    private void createTrack(MediaFormat format) {
        // 采样率（Hz）。
        int sampleRate = format.containsKey(MediaFormat.KEY_SAMPLE_RATE)
                ? format.getInteger(MediaFormat.KEY_SAMPLE_RATE) : 44100;
        // 声道数。
        int channels = format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)
                ? format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) : 2;
        // PCM 编码：API 24+ 才有 pcm-encoding，缺省是 16 位小端。
        int pcmEncoding = AudioFormat.ENCODING_PCM_16BIT;
        // 读解码器实际输出编码（少数设备会输出 float PCM）。
        if (format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
            // 覆盖默认值。
            pcmEncoding = format.getInteger(MediaFormat.KEY_PCM_ENCODING);
        }
        // 单声道用 MONO，其余按立体声处理（常见只有 1/2 声道）。
        int channelMask = (channels == 1) ? AudioFormat.CHANNEL_OUT_MONO : AudioFormat.CHANNEL_OUT_STEREO;
        // 最小缓冲字节数，交给系统算。
        int minBuf = AudioTrack.getMinBufferSize(sampleRate, channelMask, pcmEncoding);
        // 防御：算不出来时给一个保守值（1 秒的 16 位立体声）。
        if (minBuf <= 0) {
            // 44100×2 声道×2 字节。
            minBuf = 44100 * 2 * 2;
        }
        // 旧音轨先释放，避免两条音轨同时出声。
        releaseTrack();
        // 用 Builder 创建音轨（API 23+ 推荐写法，参数语义清晰）。
        AudioTrack t = new AudioTrack.Builder()
                // 音频属性：媒体用途，音量受媒体音量控制。
                .setAudioAttributes(new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                        .build())
                // 输出格式：采样率 + 声道 + 编码。
                .setAudioFormat(new AudioFormat.Builder()
                        .setEncoding(pcmEncoding)
                        .setSampleRate(sampleRate)
                        .setChannelMask(channelMask)
                        .build())
                // 缓冲大小取最小值×2，兼顾延迟与流畅（太小会卡顿，太大音画不同步）。
                .setBufferSizeInBytes(minBuf * 2)
                // 流模式：边解边播。
                .setTransferMode(AudioTrack.MODE_STREAM)
                // 构建。
                .build();
        // 设置初始音量。
        t.setVolume(volume);
        // 开始播放（数据由工作线程不断写入）。
        t.play();
        // 保存引用，供外部调节音量/暂停。
        track = t;
        // 记录日志，排查“没声音”时有用。
        Log.i(TAG, "AudioTrack 已创建：" + sampleRate + "Hz " + channels + "ch enc=" + pcmEncoding);
    }
}
