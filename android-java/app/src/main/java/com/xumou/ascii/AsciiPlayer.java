package com.xumou.ascii;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.SystemClock;
import android.util.Log;

import java.io.IOException;
import java.io.InputStream;

/**
 * 徐某字符视频播放/导出器 —— 播放控制器（把“解码 + 渲染 + 音频”串起来）。
 * <p>
 * 知识点：
 * 1. 播放线程自己按时间戳（PTS）控制节奏：targetWall = 起始墙钟 + 帧 PTS，
 * 早于目标就 sleep。比起“每帧 sleep(1000/fps)”更准确，因为解码耗时不固定。
 * 2. 双缓冲位图：UI 线程可能正在绘制上一帧，若直接覆盖同一张 Bitmap 会出现撕裂，
 * 所以准备两张位图轮流用（渲染进 A 时界面画 B）。
 * 3. 渲染与解码都在后台线程完成，主线程只收到“渲染好的位图”并 invalidate，
 * 这样 24fps 也不会丢帧（主线程不需要做任何像素运算）。
 * 4. 变更列数/填充开关时不需要重开文件：下一帧自然按新参数渲染。
 * 5. 静态图片走 openImage：只渲染一次，但会保留原图，改列数时立即重渲。
 */
public final class AsciiPlayer {

    /**
     * 日志标签。
     */
    private static final String TAG = "XuMouPlayer";
    /**
     * 上下文。
     */
    private final Context context;
    /**
     * 回调监听。
     */
    private final Listener listener;
    /**
     * 双缓冲位图，避免 UI 绘制与后台渲染互相踩踏。
     */
    private final Bitmap[] buffers = new Bitmap[2];
    /**
     * 当前媒体地址。
     */
    private Uri sourceUri;
    /**
     * 当前媒体信息。
     */
    private MediaInfo mediaInfo;
    /**
     * 当前源是不是视频（false = 静态图片）。
     */
    private volatile boolean isVideo;
    /**
     * 静态图片的原图（改列数时重渲染用）。
     */
    private Bitmap imageSource;

    /**
     * 播放线程。
     */
    private Thread playThread;
    /**
     * 是否处于运行状态（false 时线程退出）。
     */
    private volatile boolean running;
    /**
     * 是否暂停。
     */
    private volatile boolean paused;

    /**
     * 字符列数（10~800，默认 300）。
     */
    private volatile int columns = 300;
    /**
     * 目标帧率（1~60，默认 24）。
     */
    private volatile int fps = 24;
    /**
     * 是否背景颜色填充（默认开）。
     */
    private volatile boolean fillBackground = true;
    /**
     * 是否循环播放。
     */
    private volatile boolean loop;
    /**
     * 音量 0~1（默认 0.5，对应原版音量 50）。
     */
    private volatile float volume = 0.5f;

    /**
     * 视频帧读取器。
     */
    private VideoFrameReader reader;
    /**
     * 音频播放器。
     */
    private AudioTrackPlayer audio;
    /**
     * 当前可用的缓冲下标（渲染时取反）。
     */
    private int bufferIndex;
    /**
     * 最近一帧的网格像素（导出 TXT 用，避免重新解码）。
     */
    private int[] lastGrid;
    /**
     * 最近一帧的列数。
     */
    private int lastCols;
    /**
     * 最近一帧的行数。
     */
    private int lastRows;

    /**
     * 构造播放器。
     */
    public AsciiPlayer(Context context, Listener listener) {
        // 保存上下文。
        this.context = context.getApplicationContext();
        // 保存回调。
        this.listener = listener;
    }

    /**
     * 当前列数。
     */
    public int getColumns() {
        // 直接返回。
        return columns;
    }

    /**
     * 设置列数（会自动夹到 10~800，并在静态图片模式下立即重渲）。
     */
    public void setColumns(int value) {
        // 夹到合法范围后保存。
        this.columns = XuMouAsciiEngine.clampColumns(value);
        // 静态图片：立刻按新列数重绘，用户拖动滑块能实时看到变化。
        if (!isVideo && imageSource != null) {
            // 重渲染（在调用线程执行，图片渲染通常 <100ms）。
            renderStill();
        }
    }

    /**
     * 当前帧率。
     */
    public int getFps() {
        // 直接返回。
        return fps;
    }

    /**
     * 设置帧率（1~60）。
     */
    public void setFps(int value) {
        // 夹到 1~60。
        this.fps = Math.max(1, Math.min(60, value));
    }

    /**
     * 设置是否背景填充。
     */
    public void setFillBackground(boolean value) {
        // 保存开关。
        this.fillBackground = value;
        // 静态图片立刻重绘。
        if (!isVideo && imageSource != null) {
            // 重渲染。
            renderStill();
        }
    }

    /**
     * 设置是否循环播放。
     */
    public void setLoop(boolean value) {
        // 保存开关，播放线程每轮结束时会读。
        this.loop = value;
    }

    /**
     * 设置音量（0~100，对应滑块数值）。
     */
    public void setVolume(int percent) {
        // 百分比转 0~1 并夹紧。
        this.volume = Math.max(0, Math.min(100, percent)) / 100f;
        // 音频播放器存在时立即生效。
        AudioTrackPlayer a = audio;
        // 判空后设置。
        if (a != null) {
            // 实时调音量。
            a.setVolume(this.volume);
        }
    }

    /**
     * 是否已打开媒体。
     */
    public boolean hasMedia() {
        // 有源地址就说明打开了。
        return sourceUri != null;
    }

    /**
     * 当前媒体信息（可能为 null）。
     */
    public MediaInfo getMediaInfo() {
        // 直接返回。
        return mediaInfo;
    }

    /**
     * 当前是否为视频。
     */
    public boolean isVideo() {
        // 直接返回。
        return isVideo;
    }

    /**
     * 最近一帧网格的列数（TXT 导出用）。
     */
    public int getLastCols() {
        // 直接返回。
        return lastCols;
    }

    /**
     * 最近一帧网格的行数（TXT 导出用）。
     */
    public int getLastRows() {
        // 直接返回。
        return lastRows;
    }

    /**
     * 最近一帧网格像素（TXT 导出用；可能为 null）。
     */
    public int[] getLastGrid() {
        // 直接返回引用，调用方只读。
        return lastGrid;
    }

    /**
     * 打开视频并立即开始播放。
     *
     * @param uri 视频地址
     * @throws IOException 读取/解码器创建失败
     */
    public void openVideo(Uri uri) throws IOException {
        // 先停掉上一个媒体，避免两路解码同时跑。
        stopInternal(true);
        // 读取媒体信息（时长、尺寸、旋转、音轨）。
        mediaInfo = MediaInfo.probe(context, uri);
        // 保存地址。
        sourceUri = uri;
        // 标记这是视频。
        isVideo = true;
        // 清掉图片源，避免误重绘。
        imageSource = null;
        // 清掉上一帧网格。
        lastGrid = null;
        // 通知界面“正在开始播放”。
        listener.onState("正在播放：" + mediaInfo.width + "×" + mediaInfo.height
                + " · " + String.format(java.util.Locale.ROOT, "%.1f", mediaInfo.durationSeconds()) + " 秒");
        // 启动播放线程。
        startThread();
    }

    /**
     * 打开静态图片并渲染一帧字符画。
     *
     * @param uri 图片地址
     * @throws IOException 图片无法解码
     */
    public void openImage(Uri uri) throws IOException {
        // 先停掉视频播放。
        stopInternal(true);
        // 保存地址。
        sourceUri = uri;
        // 标记不是视频。
        isVideo = false;
        // 清掉媒体信息（图片没有时长/音轨）。
        mediaInfo = null;
        // 解码图片（大图会按需降采样，防止 OOM）。
        Bitmap bmp = decodeBitmap(uri);
        // 解码失败抛异常，界面提示。
        if (bmp == null) {
            // 抛出可读错误。
            throw new IOException("无法解码该图片（可能不是图片文件）");
        }
        // 保存原图，供改列数时重渲染。
        imageSource = bmp;
        // 立刻渲染第一帧。
        renderStill();
        // 通知界面状态。
        listener.onState("图片字符画：" + bmp.getWidth() + "×" + bmp.getHeight() + " · 徐某");
    }

    /**
     * 开始/继续播放。
     */
    public void play() {
        // 静态图片没有“播放”概念，直接返回。
        if (!isVideo || sourceUri == null) {
            // 无操作。
            return;
        }
        // 已经是运行状态：只需取消暂停。
        if (running) {
            // 取消暂停标志。
            paused = false;
            // 音频同步恢复。
            AudioTrackPlayer a = audio;
            // 判空后恢复。
            if (a != null) {
                // 继续出声。
                a.setPaused(false);
            }
            // 通知界面。
            listener.onState("继续播放");
            // 结束。
            return;
        }
        // 全新开始播放。
        startThread();
    }

    /**
     * 暂停播放。
     */
    public void pause() {
        // 非运行状态无需处理。
        if (!running) {
            // 无操作。
            return;
        }
        // 置暂停标志，播放线程会在循环里等待。
        paused = true;
        // 音频同步暂停。
        AudioTrackPlayer a = audio;
        // 判空后暂停。
        if (a != null) {
            // 暂停出声（阻塞中的 write 会挂起，不丢采样）。
            a.setPaused(true);
        }
        // 通知界面。
        listener.onState("已暂停");
    }

    /**
     * 停止播放并清空画面。
     */
    public void stop() {
        // 停止内部线程与资源。
        stopInternal(true);
        // 清空最近一帧网格。
        lastGrid = null;
        // 通知界面“已停止”。
        listener.onState("已停止");
        // 让画布回到空状态提示。
        listener.onAsciiFrame(null, 0, 0);
    }

    /**
     * 兼容旧名：外部回收资源时调用（等价于 stop 但不改变提示文字）。
     */
    public void release() {
        // 停止并释放全部资源。
        stopInternal(false);
    }

    /**
     * 内部停止：可选是否清空画面。
     */
    private void stopInternal(boolean clearImage) {
        // 通知播放线程退出。
        running = false;
        // 复位暂停标志，避免下次打开时卡在暂停。
        paused = false;
        // 先停音频（它会阻塞在 write，先停能加快线程退出）。
        AudioTrackPlayer a = audio;
        // 置空引用。
        audio = null;
        // 判空后释放。
        if (a != null) {
            // 释放音轨与解码器。
            a.release();
        }
        // 取播放线程。
        Thread t = playThread;
        // 置空引用。
        playThread = null;
        // 线程存在就等它退出。
        if (t != null) {
            try {
                // 中断睡眠。
                t.interrupt();
                // 最多等 2 秒，超时也不阻塞界面。
                t.join(2000);
            } catch (InterruptedException e) {
                // 恢复中断标志。
                Thread.currentThread().interrupt();
            }
        }
        // 释放帧读取器（线程退出后才能真正释放，避免并发使用）。
        VideoFrameReader r = reader;
        // 置空引用。
        reader = null;
        // 判空释放。
        if (r != null) {
            // 释放解码器与解封装器。
            r.release();
        }
        // 需要清空画面时回收图片源。
        if (clearImage && imageSource != null) {
            // 回收原图，释放内存。
            imageSource.recycle();
            // 置空引用。
            imageSource = null;
        }
    }

    /**
     * 启动播放线程。
     */
    private void startThread() {
        // 复位运行标志。
        running = true;
        // 复位暂停标志：从“停止”状态点播放时应该立刻播。
        paused = false;
        // 新建线程。
        playThread = new Thread(this::runPlayback, "XuMouPlay");
        // 启动。
        playThread.start();
    }

    /**
     * 播放线程主循环。
     */
    private void runPlayback() {
        // 当前媒体信息（线程内使用局部变量，避免并发修改）。
        final MediaInfo info = mediaInfo;
        // 没有信息就无法播放。
        if (info == null || sourceUri == null) {
            // 通知错误并退出。
            listener.onError("没有可播放的媒体");
            // 复位状态。
            running = false;
            // 结束。
            return;
        }
        try {
            // 上一轮的解码器如果还在（例如自然播完后重新点“播放”），先释放，避免句柄泄漏。
            VideoFrameReader stale = reader;
            // 判空后释放。
            if (stale != null) {
                // 释放解码器与解封装器（release 是幂等的）。
                stale.release();
            }
            // 新建帧读取器（构造时即打开解码器）。
            reader = new VideoFrameReader(context, sourceUri, info);
            // 起始墙钟时间（微秒），-1 表示尚未确定。
            long wallBaseUs = -1L;
            // 音频是否已启动（等第一帧解出来再启动，音画更同步）。
            boolean audioStarted = false;
            // 主循环。
            while (running) {
                // 暂停时睡眠等待，不做解码（省电且避免缓冲占满）。
                if (paused) {
                    // 睡眠 20ms 后回到循环开头。
                    Thread.sleep(20L);
                    // 继续下一次判断。
                    continue;
                }
                // 取当前帧读取器（可能被 stop 置空）。
                VideoFrameReader r = reader;
                // 为空说明已被外部停止。
                if (r == null) {
                    // 退出循环。
                    break;
                }
                // 解下一帧；false 表示到结尾。
                if (!r.decodeNext()) {
                    // 循环播放：重启解码器并从 0 开始计时。
                    if (loop) {
                        // 重启解码（内部会重新打开文件）。
                        r.restart();
                        // 重新计时，否则下一轮会因为“已经过了很久”而疯狂快进。
                        wallBaseUs = -1L;
                        // 音频也要从头播。
                        AudioTrackPlayer a = audio;
                        // 判空后重启音频（先释放再重开最简单可靠）。
                        if (a != null) {
                            // 释放旧音轨。
                            a.release();
                        }
                        // 新建音频播放器。
                        AudioTrackPlayer na = new AudioTrackPlayer(context, sourceUri, volume);
                        // 保存引用。
                        audio = na;
                        // 启动。
                        na.start();
                        // 如果当前处于暂停态，让新音轨也暂停。
                        if (paused) {
                            // 同步暂停状态。
                            na.setPaused(true);
                        }
                        // 继续下一轮。
                        continue;
                    }
                    // 不循环：播放结束，退出循环。
                    break;
                }
                // 当前帧时间戳（微秒）。
                long ptsUs = r.getPtsUs();
                // 第一次拿到帧时确定起始墙钟：让“帧 0”对应“现在”。
                if (wallBaseUs < 0L) {
                    // 用单调时钟（不受系统时间调整影响）。
                    wallBaseUs = SystemClock.elapsedRealtimeNanos() / 1000L - ptsUs;
                }
                // 首帧解出后再启动音频，减少音画不同步。
                if (!audioStarted && info.hasAudio) {
                    // 标记已启动，避免重复创建。
                    audioStarted = true;
                    // 新建音频播放器。
                    AudioTrackPlayer a = new AudioTrackPlayer(context, sourceUri, volume);
                    // 保存引用。
                    audio = a;
                    // 启动解码播放。
                    a.start();
                }
                // 按帧率节流：目标显示时间 = 起始墙钟 + 帧时间戳。
                long targetUs = wallBaseUs + ptsUs;
                // 循环等待到目标时间（期间响应暂停/停止，最多每 10ms 检查一次）。
                while (running && !paused) {
                    // 当前墙钟（微秒）。
                    long nowUs = SystemClock.elapsedRealtimeNanos() / 1000L;
                    // 还差多少微秒。
                    long remain = targetUs - nowUs;
                    // 到了或超过就跳出等待。
                    if (remain <= 0L) {
                        // 停止等待。
                        break;
                    }
                    // 剩余时间超过 5ms 就睡 5ms，避免忙等耗电。
                    Thread.sleep(remain > 5000L ? 5L : Math.max(1L, remain / 1000L));
                }
                // 等待期间可能被暂停或停止，重新判断。
                if (!running || paused) {
                    // 回到循环开头处理状态。
                    continue;
                }
                // 渲染字符画（后台线程完成全部像素运算）。
                Bitmap ascii = renderFrameToBitmap(r.getBitmap());
                // 渲染失败（极端尺寸）就跳过这一帧。
                if (ascii == null) {
                    // 继续下一帧。
                    continue;
                }
                // 回调给界面（Activity 会切到主线程）。
                listener.onAsciiFrame(ascii, lastCols, lastRows);
            }
            // 正常播完：通知界面。
            if (running) {
                // 播完（非用户停止）时给出提示。
                listener.onState("播放结束 · 徐某");
            }
        } catch (InterruptedException e) {
            // 被 stop/release 打断，正常退出。
            Thread.currentThread().interrupt();
        } catch (IOException e) {
            // 打开/解码失败。
            listener.onError("视频解码失败：" + e.getMessage());
        } catch (Exception e) {
            // 其它运行时异常（少数机型解码器异常），统一提示，避免应用崩溃。
            Log.e(TAG, "播放异常", e);
            // 提示错误。
            listener.onError("播放异常：" + e.getMessage());
        } finally {
            // 线程退出时复位状态。
            running = false;
        }
    }

    /**
     * 静态图片模式：按当前参数渲染一帧并回调。
     */
    private void renderStill() {
        // 没有原图就什么都不做。
        Bitmap src = imageSource;
        // 判空。
        if (src == null || src.isRecycled()) {
            // 无操作。
            return;
        }
        // 渲染成字符画位图。
        Bitmap ascii = renderFrameToBitmap(src);
        // 渲染成功才回调。
        if (ascii != null) {
            // 通知界面刷新。
            listener.onAsciiFrame(ascii, lastCols, lastRows);
        }
    }

    /**
     * 把一帧原始位图渲染成字符画位图（使用双缓冲，避免与 UI 线程抢同一张 Bitmap）。
     *
     * @return 渲染好的位图；参数非法时返回 null
     */
    private Bitmap renderFrameToBitmap(Bitmap frame) {
        // 空帧直接失败。
        if (frame == null || frame.getWidth() <= 0 || frame.getHeight() <= 0) {
            // null 表示渲染失败。
            return null;
        }
        // 取当前列数（可能正在被滑块修改）。
        int cols = columns;
        // 按字符格宽高比换算行数。
        int rows = XuMouAsciiEngine.rowCount(frame.getWidth(), frame.getHeight(), cols);
        // 行数非法直接失败。
        if (rows <= 0) {
            // null 表示渲染失败。
            return null;
        }
        // 平滑缩放到“一格一像素”的网格。
        Bitmap small = Bitmap.createScaledBitmap(frame, cols, rows, true);
        // 网格像素缓冲。
        int[] grid = new int[cols * rows];
        // 一次拷出全部像素。
        small.getPixels(grid, 0, cols, 0, 0, cols, rows);
        // 临时位图回收（若返回的是原图引用则不回收）。
        if (small != frame) {
            // 释放临时位图。
            small.recycle();
        }
        // 记录网格，供 TXT 导出使用（与 PNG 完全同源）。
        lastGrid = grid;
        // 记录列数。
        lastCols = cols;
        // 记录行数。
        lastRows = rows;
        // 渲染成 ARGB 像素数组。
        int[] out = XuMouAsciiEngine.renderGrid(grid, cols, rows, fillBackground);
        // 渲染失败则返回 null。
        if (out.length == 0) {
            // null 表示失败。
            return null;
        }
        // 输出尺寸。
        int outW = cols * XuMouAsciiEngine.CELL_W;
        // 输出高度。
        int outH = rows * XuMouAsciiEngine.CELL_H;
        // 取一张可复用的位图（双缓冲）。
        Bitmap target = obtainBuffer(outW, outH);
        // 把像素写进位图（复用位图，避免每帧分配几 MB）。
        target.setPixels(out, 0, outW, 0, 0, outW, outH);
        // 返回渲染结果。
        return target;
    }

    /**
     * 双缓冲取图：尺寸变化时重建，轮流返回两张位图之一。
     */
    private Bitmap obtainBuffer(int w, int h) {
        // 取当前下标的位图。
        Bitmap b = buffers[bufferIndex];
        // 尺寸不符或已被回收就重建。
        if (b == null || b.isRecycled() || b.getWidth() != w || b.getHeight() != h) {
            // 旧图先回收。
            if (b != null && !b.isRecycled()) {
                // 释放旧位图。
                b.recycle();
            }
            // 新建可写位图（setPixels 要求可变）。
            b = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
            // 存回缓冲槽。
            buffers[bufferIndex] = b;
        }
        // 下次用另一张，保证界面正在画的那张不会被立刻覆盖。
        bufferIndex ^= 1;
        // 返回本次使用的位图。
        return b;
    }

    /**
     * 解码图片为位图；超大图按 2 的幂降采样，防止内存溢出。
     */
    private Bitmap decodeBitmap(Uri uri) {
        try {
            // 第一遍只读尺寸，不分配像素内存。
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            // 只解析边界信息。
            bounds.inJustDecodeBounds = true;
            // 打开输入流。
            try (InputStream in = context.getContentResolver().openInputStream(uri)) {
                // 空流说明文件不可读。
                if (in == null) {
                    // 返回 null 由上层提示。
                    return null;
                }
                // 解析尺寸。
                BitmapFactory.decodeStream(in, null, bounds);
            }
            // 宽高都无效说明不是图片。
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
                // 返回 null。
                return null;
            }
            // 计算降采样倍数：长边超过 1920 就开始降，避免 8000×6000 的图把内存吃光。
            int sample = 1;
            // 循环翻倍，直到长边降到 1920 以内。
            while (Math.max(bounds.outWidth, bounds.outHeight) / sample > 1920) {
                // 采样倍数翻倍（Android 只支持 2 的幂）。
                sample *= 2;
            }
            // 第二遍真正解码。
            BitmapFactory.Options opts = new BitmapFactory.Options();
            // 设置采样倍数。
            opts.inSampleSize = sample;
            // 解码成 ARGB_8888，保证后面取像素颜色准确。
            opts.inPreferredConfig = Bitmap.Config.ARGB_8888;
            // 再开一次流（流不能复用）。
            try (InputStream in2 = context.getContentResolver().openInputStream(uri)) {
                // 空流返回 null。
                if (in2 == null) {
                    // 无法读取。
                    return null;
                }
                // 真正解码。
                return BitmapFactory.decodeStream(in2, null, opts);
            }
        } catch (Exception e) {
            // 任何异常都按“无法解码”处理，界面提示即可。
            Log.w(TAG, "图片解码失败：" + e.getMessage());
            // 返回 null。
            return null;
        }
    }

    /**
     * 回调接口：由 Activity 实现，负责把结果切回主线程。
     */
    public interface Listener {
        /**
         * 渲染好一帧字符画（bmp 由播放器持有，回调方只读）。
         */
        void onAsciiFrame(Bitmap bmp, int cols, int rows);

        /**
         * 状态文字变化（正在播放/已暂停/已停止/出错等）。
         */
        void onState(String state);

        /**
         * 出错提示。
         */
        void onError(String message);
    }
}
