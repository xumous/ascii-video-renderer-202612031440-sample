package xu.web;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.util.List;
import java.util.concurrent.TimeUnit;

/**
 * 网页版实时播放会话：服务端用 ffmpeg 按原速解码，浏览器轮询取“最新一帧网格”。
 * <p>
 * 为什么不用“每帧调一次 ffmpeg”：一次进程启动 + 1080p 缩放要几百毫秒，
 * 24fps 根本追不上。这里的做法与桌面版 PlaybackEngine 相同：
 * 1. 起一个 ffmpeg 进程（-re 按原速读、缩到 列×行、rgb24 裸帧）；
 * 2. 后台线程不停读帧，只保留“最新一帧”（前端渲染慢时自动丢帧，不积压内存）；
 * 3. HTTP 请求只取最新帧的字节数组引用（数组生成后不再修改，无需加锁复制）；
 * 4. 暂停 = 杀掉解码进程并返回当前时间点，恢复时用 -ss 从该点继续；
 * 5. 声音由浏览器 <audio> 播放源文件，服务端只负责画面（音量也由前端控制）。
 * <p>
 * 全局只保留一个会话：本程序是单用户本地工具，多会话反而会抢 ffmpeg 资源。
 */
public final class PlaybackSession {

    /**
     * 全局唯一会话（Tomcat 里所有请求共享）。
     */
    private static final PlaybackSession INSTANCE = new PlaybackSession();
    /**
     * 当前媒体绝对路径，空串表示还没打开。
     */
    private String inputPath = "";
    /**
     * 当前列数（10~800）。
     */
    private int columns = 300;
    /**
     * 当前帧率（1~60）。
     */
    private int fps = 24;
    /**
     * 当前行数（由源分辨率与列数算出）。
     */
    private int rows = 0;
    /**
     * 媒体信息。
     */
    private MediaInfo info = new MediaInfo();
    /**
     * ffmpeg 解码进程。
     */
    private Process decoder = null;
    /**
     * 读取线程。
     */
    private Thread reader = null;
    /**
     * 停止标志（读取线程看到就退出）。
     */
    private volatile boolean stopRequested = false;
    /**
     * 最新一帧网格。
     */
    private volatile byte[] latest = null;
    /**
     * 帧序号。
     */
    private volatile long seq = 0L;
    /**
     * 已解码帧数，64 位。
     */
    private volatile long frames = 0L;
    /**
     * 本次播放的起始偏移（秒），暂停续播用。
     */
    private double startOffset = 0.0;
    /**
     * 是否正在播放。
     */
    private volatile boolean playing = false;
    /**
     * 音量（0~100）：服务端只记录，实际由浏览器 <audio> 生效。
     */
    private int volume = 50;

    /**
     * 私有构造：只能通过 {@link #get()} 取单例。
     */
    private PlaybackSession() {
    }

    /**
     * 取全局会话。
     */
    public static PlaybackSession get() {
        // 返回单例，避免每次请求都新建（那样会不停起 ffmpeg）。
        return INSTANCE;
    }

    /**
     * 打开媒体并探测信息（不自动播放）。
     */
    public synchronized MediaInfo open(String path, int columns, int fps) {
        // 先停掉上一轮播放，避免两个 ffmpeg 同时读文件。
        stopInternal();
        // 记录路径。
        this.inputPath = path == null ? "" : path;
        // 列数裁剪到合法范围。
        this.columns = Math.max(XuMouAsciiEngine.MIN_COLUMNS,
                Math.min(XuMouAsciiEngine.MAX_COLUMNS, columns));
        // 帧率限制 1~60，与原版滑块一致。
        this.fps = Math.max(1, Math.min(60, fps));
        // 探测媒体信息（宽高、时长、是否有音轨）。
        this.info = FFmpegTools.probeMedia(this.inputPath);
        // 按宽高比算字符行数。
        this.rows = info.isValid() ? XuMouAsciiEngine.rowCount(info.width, info.height, this.columns) : 0;
        // 清空上一轮的帧。
        this.latest = null;
        // 序号归零。
        this.seq = 0L;
        // 累计帧数归零。
        this.frames = 0L;
        // 起始偏移归零。
        this.startOffset = 0.0;
        // 返回信息给调用方（前端展示分辨率/时长/音轨）。
        return info;
    }

    /**
     * 当前媒体路径。
     */
    public synchronized String path() {
        // 直接返回字段（空串表示未打开）。
        return inputPath;
    }

    /**
     * 当前列数。
     */
    public synchronized int columns() {
        // 供状态查询使用。
        return columns;
    }

    /**
     * 当前帧率。
     */
    public synchronized int fps() {
        // 供状态查询使用。
        return fps;
    }

    /**
     * 当前行数。
     */
    public synchronized int rows() {
        // 供状态查询使用。
        return rows;
    }

    /**
     * 媒体信息。
     */
    public synchronized MediaInfo info() {
        // 返回引用即可（探测后不再修改）。
        return info;
    }

    /**
     * 设置音量（0~100），只记录，实际音量由浏览器控制。
     */
    public synchronized void setVolume(int volume) {
        // 裁剪到合法范围。
        this.volume = Math.max(0, Math.min(100, volume));
    }

    /**
     * 当前音量。
     */
    public synchronized int volume() {
        // 返回记录值。
        return volume;
    }

    /**
     * 是否正在播放。
     */
    public boolean isPlaying() {
        // volatile 字段直接读，无需加锁。
        return playing;
    }

    /**
     * 当前播放位置（秒）：起始偏移 + 已解码帧数 / 帧率。
     */
    public synchronized double position() {
        // 帧率为 0 时用 1 兜底，避免除零。
        return startOffset + frames / (double) Math.max(1, fps);
    }

    /**
     * 从指定位开始播放。
     *
     * @return true 表示成功启动解码进程
     */
    public synchronized boolean start(double offset) {
        // 没有媒体或分辨率非法时无法播放。
        if (inputPath.isEmpty() || !info.isValid() || rows <= 0) {
            // 前端据此提示“请先打开视频”。
            return false;
        }
        // 找 ffmpeg，找不到就没法解码。
        String ffmpeg = FFmpegTools.findFFmpeg();
        // 空串表示未安装/未定位。
        if (ffmpeg.isEmpty()) {
            // 播放失败，前端提示去指定 ffmpeg 路径。
            return false;
        }
        // 先停掉旧进程（重复点“播放”不会叠加解码）。
        stopInternal();
        // 清空上一轮残留帧。
        this.latest = null;
        // 序号归零。
        this.seq = 0L;
        // 累计帧数归零。
        this.frames = 0L;
        // 记录起始偏移（负数按 0 处理）。
        this.startOffset = Math.max(0.0, offset);
        // 清除停止标志。
        this.stopRequested = false;
        // 构造解码命令：-re 按原速、缩到列×行、rgb24 输出到管道。
        List<String> cmd = FFmpegTools.rawGridCommand(ffmpeg, inputPath, columns, rows, fps,
                startOffset, true, 0);
        try {
            // 启动 ffmpeg；stderr 直接丢弃（-v error，正常播放不该有输出）。
            ProcessBuilder pb = new ProcessBuilder(cmd);
            // 错误流丢弃，避免管道塞满阻塞解码。
            pb.redirectError(ProcessBuilder.Redirect.DISCARD);
            // 启动进程。
            decoder = pb.start();
        } catch (IOException e) {
            // 启动失败（文件被占/权限）按播放失败处理。
            decoder = null;
            // 恢复未播放状态。
            playing = false;
            // 返回失败。
            return false;
        }
        // 标记正在播放（读取线程也会在 EOF 时清掉）。
        playing = true;
        // 启动读取线程：持续读帧、只保留最新一帧。
        reader = new Thread(this::readLoop, "xu-ascii-playback");
        // 设为守护线程，Tomcat 停止时不会被卡住。
        reader.setDaemon(true);
        // 启动线程。
        reader.start();
        // 启动成功。
        return true;
    }

    /**
     * 读取线程：把 ffmpeg 的裸帧读成网格，只保留最新一帧。
     */
    private void readLoop() {
        // 本地快照，避免循环中反复读同步字段（停止时字段会被改）。
        int cols;
        // 行数。
        int rws;
        // 进程引用。
        Process proc;
        // 同步取一份一致的参数。
        synchronized (this) {
            // 列数。
            cols = columns;
            // 行数。
            rws = rows;
            // 进程。
            proc = decoder;
        }
        // 参数异常或进程没起来就直接结束。
        if (proc == null || cols <= 0 || rws <= 0) {
            // 标记不在播放。
            playing = false;
            // 退出线程。
            return;
        }
        // 每帧字节数。
        int frameBytes = cols * rws * 3;
        // 读缓冲。
        byte[] buf = new byte[frameBytes];
        // 取标准输出流。
        InputStream in = proc.getInputStream();
        // 循环读帧，直到停止标志或 EOF。
        while (!stopRequested) {
            try {
                // readNBytes 会一直阻塞到凑满一帧或 EOF。
                int got = in.readNBytes(buf, 0, frameBytes);
                // 不足一帧说明解码结束或进程被杀。
                if (got < frameBytes) {
                    // 退出循环。
                    break;
                }
                // 复制成新数组：HTTP 线程拿到引用后不会被后续帧覆盖。
                byte[] frame = new byte[frameBytes];
                // 拷贝本帧数据。
                System.arraycopy(buf, 0, frame, 0, frameBytes);
                // 发布最新帧（volatile 写，前端下一次轮询即可看到）。
                latest = frame;
                // 序号自增。
                seq++;
                // 累计帧数自增（用于换算播放位置）。
                frames++;
            } catch (IOException e) {
                // 进程被杀时读管道会抛异常，正常结束路径，退出循环。
                break;
            }
        }
        // 走到这里说明播放结束（自然结束或被停止）。
        playing = false;
    }

    /**
     * 取最新一帧快照；没有帧时 grid 为 null。
     */
    public synchronized Frame frame() {
        // 原样返回网格引用（数组不可变，安全共享）。
        return new Frame(latest, seq, frames, columns, rows);
    }

    /**
     * 暂停：杀掉解码进程并返回当前位置。
     *
     * @return 当前播放位置（秒），恢复时作为 -ss 参数
     */
    public synchronized double pause() {
        // 先算位置（此时 frames 还没被清空）。
        double pos = position();
        // 停掉解码进程，但保留最新一帧，前端画面不会闪成黑屏。
        stopInternal();
        // 返回位置。
        return pos;
    }

    /**
     * 停止：杀掉解码进程并把播放位置归零（前端再点播放就是从头开始）。
     */
    public synchronized void stop() {
        // 停进程。
        stopInternal();
        // 累计帧数归零。
        frames = 0L;
        // 起始偏移归零。
        startOffset = 0.0;
        // 清掉画面，前端显示空状态。
        latest = null;
        // 序号归零，防止前端把旧帧当成新帧。
        seq = 0L;
    }

    /**
     * 停止并清理（关闭媒体时用）：除了停播放，还把路径与信息清空。
     */
    public synchronized void close() {
        // 停播放。
        stop();
        // 清空路径。
        inputPath = "";
        // 清空媒体信息。
        info = new MediaInfo();
        // 行数归零。
        rows = 0;
    }

    /**
     * 内部停止：置停止标志、销毁进程、等读取线程退出。调用方必须持有 this 锁。
     */
    private void stopInternal() {
        // 置停止标志，读取线程看到后退出循环。
        stopRequested = true;
        // 本地引用，避免下面的 null 赋值影响判断。
        Process proc = decoder;
        // 进程存在就销毁（正常播放时 ffmpeg 一直等到 EOF，必须主动杀）。
        if (proc != null) {
            try {
                // 先温和结束（让 ffmpeg 释放文件句柄）。
                proc.destroy();
                // 最多等 1 秒。
                if (!proc.waitFor(1, TimeUnit.SECONDS)) {
                    // 还不退就强杀。
                    proc.destroyForcibly();
                    // 再等 1 秒回收。
                    proc.waitFor(1, TimeUnit.SECONDS);
                }
            } catch (InterruptedException ie) {
                // 恢复中断标记。
                Thread.currentThread().interrupt();
            } catch (Exception ignored) {
                // 杀进程失败不影响后续流程。
            }
        }
        // 清掉引用。
        decoder = null;
        // 取读取线程引用。
        Thread t = reader;
        // 清掉引用。
        reader = null;
        // 等待读取线程退出（最多 1 秒，避免请求线程被拖住）。
        if (t != null && t != Thread.currentThread()) {
            try {
                // join 带超时，最坏 1 秒后继续。
                t.join(1000L);
            } catch (InterruptedException ie) {
                // 恢复中断标记。
                Thread.currentThread().interrupt();
            }
        }
        // 标记未播放。
        playing = false;
    }

    /**
     * 供调试/日志使用的简短描述。
     */
    @Override
    public synchronized String toString() {
        // 形式：路径 + 列×行 + 位置。
        return new File(inputPath).getName() + " " + columns + "x" + rows
                + " @ " + String.format(java.util.Locale.ROOT, "%.2fs", position())
                + (playing ? " playing" : " idle");
    }

    /**
     * 一帧快照：网格字节 + 序号 + 已解码帧数 + 当前列行数。
     */
    public static final class Frame {
        /**
         * 最新一帧的 RGB24 网格（长度 = columns×rows×3），null 表示还没解出帧。
         */
        public final byte[] grid;
        /**
         * 帧序号（每解一帧 +1，前端据此判断是否有新帧）。
         */
        public final long seq;
        /**
         * 已解码帧数（用于换算播放位置）。
         */
        public final long frames;
        /**
         * 当前列数。
         */
        public final int columns;
        /**
         * 当前行数。
         */
        public final int rows;

        /**
         * 构造快照。
         */
        Frame(byte[] grid, long seq, long frames, int columns, int rows) {
            // 保存网格引用（数组不会再被修改，可安全共享）。
            this.grid = grid;
            // 保存序号。
            this.seq = seq;
            // 保存累计帧数。
            this.frames = frames;
            // 保存列数。
            this.columns = columns;
            // 保存行数。
            this.rows = rows;
        }
    }
}
