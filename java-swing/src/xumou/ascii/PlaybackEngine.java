package xumou.ascii;

import java.io.File;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.TimeUnit;

/**
 * 实时播放引擎（Java 版）：ffmpeg 解码视频帧 + ffplay 播放原声。
 * <p>
 * 为什么不用 Java 自带播放器：各种 GUI 的多媒体后端格式支持参差不齐，
 * 统一走随包 ffmpeg 才能保证任何 Windows 机器上行为一致，也天然复用了发行包里的二进制。
 * <p>
 * 线程模型：
 * * 解码在独立线程里跑，只保留“最新一帧”，界面渲染跟不上就自动丢帧（实时优先）；
 * * 界面线程用定时器取快照，比较序号决定要不要重绘，避免重复渲染；
 * * stop() 会杀掉 ffmpeg / ffplay 两个子进程，管道关闭后读线程自然退出。
 */
public final class PlaybackEngine {

    /**
     * 保护 latest/seq/frames 的锁。
     */
    private final Object lock = new Object();
    /**
     * 当前视频路径（空串表示没有打开视频）。
     */
    private String path = "";
    /**
     * 字符列数，改变后需要重启解码进程（缩放发生在 ffmpeg 侧）。
     */
    private int columns = 300;
    /**
     * 字符画帧率（1~60）。
     */
    private int fps = 24;
    /**
     * 音量 0~100（ffplay 的音量参数，改动后下次启动生效）。
     */
    private int volume = 50;
    /**
     * 媒体信息。
     */
    private MediaInfo info = new MediaInfo();
    /**
     * 解码进程。
     */
    private volatile Process decoder = null;
    /**
     * 音频进程（ffplay）。
     */
    private volatile Process audio = null;
    /**
     * 读取线程。
     */
    private Thread reader = null;
    /**
     * 停止标志：置位后读线程退出。
     */
    private volatile boolean stopFlag = true;
    /**
     * 最新一帧（列×行 RGB24），null 表示还没解出帧。
     */
    private byte[] latest = null;
    /**
     * 最新帧序号。
     */
    private long seq = 0L;
    /**
     * 已解码帧数（用于换算播放位置）。
     */
    private long frames = 0L;
    /**
     * 本轮播放的起始偏移秒数（暂停续播用）。
     */
    private double startOffset = 0.0;
    /**
     * 本轮网格行数（由列数与源分辨率算出）。
     */
    private int gridRows = 0;
    /**
     * 是否正在播放（读线程运行中）。
     */
    private volatile boolean playing = false;
    /**
     * 播放会话号：每次 start 自增，旧读线程据此判断自己是否已被淘汰（避免误清 playing）。
     */
    private volatile long session = 0L;

    /**
     * 安全终止子进程：destroy → 等 1 秒 → destroyForcibly。
     */
    private static void killProcess(Process proc) {
        // 空引用直接返回。
        if (proc == null) {
            // 无需处理。
            return;
        }
        try {
            // 还活着才需要处理。
            if (proc.isAlive()) {
                // 先温和终止。
                proc.destroy();
                // 最多等 1 秒。
                if (!proc.waitFor(1, TimeUnit.SECONDS)) {
                    // 强杀。
                    proc.destroyForcibly();
                    // 再等 2 秒回收。
                    proc.waitFor(2, TimeUnit.SECONDS);
                }
            }
        } catch (InterruptedException ie) {
            // 恢复中断标记。
            Thread.currentThread().interrupt();
        } catch (Exception ignored) {
            // 杀进程失败不影响界面。
        }
    }

    /**
     * 取得媒体信息（供导出对话框复用，避免重复探测）。
     */
    public MediaInfo getInfo() {
        // 直接返回引用，MediaInfo 是只读用途。
        return info;
    }

    /**
     * 当前视频路径。
     */
    public String getPath() {
        // 空串表示没有打开视频。
        return path;
    }

    /**
     * 当前列数。
     */
    public int getColumns() {
        // 返回列数。
        return columns;
    }

    /**
     * 设置列数（播放中需要调用 restart 才会生效）。
     */
    public void setColumns(int value) {
        // 裁剪到滑块范围。
        this.columns = Math.max(XuMouAsciiEngine.MIN_COLUMNS, Math.min(XuMouAsciiEngine.MAX_COLUMNS, value));
    }

    /**
     * 当前帧率。
     */
    public int getFps() {
        // 返回帧率。
        return fps;
    }

    /**
     * 设置帧率（1~60）。
     */
    public void setFps(int value) {
        // 裁剪到合法范围。
        this.fps = Math.max(1, Math.min(60, value));
    }

    /**
     * 设置音量（0~100），下次播放生效。
     */
    public void setVolume(int value) {
        // 裁剪到合法范围。
        this.volume = Math.max(0, Math.min(100, value));
    }

    /**
     * 是否正在播放。
     */
    public boolean isPlaying() {
        // volatile 读，界面线程可见。
        return playing;
    }

    /**
     * 本轮解码网格的行数（列数由 getColumns 给出，行数由源视频比例算出）。
     */
    public int getRows() {
        // 直接返回本轮计算好的行数，界面渲染与导出都不需要再算一次。
        return gridRows;
    }

    /**
     * 当前播放位置（秒）：起始偏移 + 已解码帧数/帧率。
     */
    public double position() {
        // 读帧数需要加锁保证一致性。
        synchronized (lock) {
            // 起始偏移 + 已解码帧数换算成秒，就是当前播放位置。
            return startOffset + frames / (double) Math.max(1, fps);
        }
    }

    /**
     * 打开视频并读取媒体信息（不自动播放）。
     *
     * @return 媒体信息；width<=0 表示打开失败
     */
    public MediaInfo open(String filePath, int col, int rate, int vol) {
        // 先释放上一个视频的所有资源。
        close();
        // 记录路径。
        this.path = filePath == null ? "" : filePath;
        // 列数裁剪。
        setColumns(col);
        // 帧率裁剪。
        setFps(rate);
        // 音量裁剪。
        setVolume(vol);
        // 探测媒体信息（分辨率、时长、音轨）。
        this.info = FFmpegTools.probeMedia(this.path);
        // 返回给界面展示/判断。
        return info;
    }

    /**
     * 关闭当前视频（等同 stop + 清空状态）。
     */
    public void close() {
        // 停止播放。
        stop();
        // 清空路径。
        path = "";
        // 重置媒体信息。
        info = new MediaInfo();
        // 清空最新帧。
        synchronized (lock) {
            // 丢弃残留帧，避免下次打开时先闪一下旧画面。
            latest = null;
            // 序号归零。
            seq = 0L;
            // 帧数归零。
            frames = 0L;
        }
        // 偏移归零。
        startOffset = 0.0;
    }

    /**
     * 从 offset 秒开始播放（暂停后续播也走这里）。
     *
     * @return true 表示解码进程已成功启动
     */
    public boolean start(double offset) {
        // 没有路径或媒体信息无效时直接失败。
        if (path.isEmpty() || !info.isValid()) {
            // 界面据此提示“无法播放”。
            return false;
        }
        // 先停掉上一轮（避免两个解码器同时读同一个文件）。
        stop();
        // 清空残留帧与计数。
        synchronized (lock) {
            // 丢弃旧帧。
            latest = null;
            // 序号归零，界面会认为“有新帧”从而重绘首帧。
            seq = 0L;
            // 帧数归零（位置从 offset 重新算）。
            frames = 0L;
        }
        // 记录起点（负值按 0 处理）。
        startOffset = Math.max(0.0, offset);
        // 清停止标志，读线程据此循环。
        stopFlag = false;
        // 定位 ffmpeg。
        String ffmpeg = FFmpegTools.findFFmpeg();
        // 没有 ffmpeg 无法解码。
        if (ffmpeg.isEmpty()) {
            // 恢复停止标志，避免半启动状态。
            stopFlag = true;
            // 返回失败。
            return false;
        }
        // 计算本次播放的网格行数。
        gridRows = XuMouAsciiEngine.rowCount(info.width, info.height, columns,
                XuMouAsciiEngine.CELL_W, XuMouAsciiEngine.CELL_H);
        // 行数非法说明尺寸异常。
        if (gridRows <= 0) {
            // 恢复停止标志。
            stopFlag = true;
            // 返回失败。
            return false;
        }
        // 解码命令：
        //   -ss 放在 -i 前是快速定位（关键帧级），对“暂停续播”足够；
        //   -re 让 ffmpeg 按原始速度读，避免瞬间读完整个视频（内存/CPU 都会炸）；
        //   scale+fps 把帧直接缩成“列×行”，Java 端只做字符渲染，不做缩放。
        List<String> cmd = new ArrayList<>();
        // ffmpeg 可执行文件。
        cmd.add(ffmpeg);
        // 少打印 banner。
        cmd.add("-hide_banner");
        // 禁止读键盘（后台进程绝不能等输入）。
        cmd.add("-nostdin");
        // 只要错误。
        cmd.add("-v");
        // 错误级别。
        cmd.add("error");
        // 起点（秒，保留 3 位小数）。
        cmd.add("-ss");
        // 起点值。
        cmd.add(String.format(java.util.Locale.ROOT, "%.3f", startOffset));
        // 实时速率读取。
        cmd.add("-re");
        // 输入文件。
        cmd.add("-i");
        // 源视频绝对路径。
        cmd.add(new File(path).getAbsolutePath());
        // 只取第一条视频流。
        cmd.add("-map");
        // 流选择。
        cmd.add("0:v:0");
        // 播放不需要音频（音频交给 ffplay）。
        cmd.add("-an");
        // 缩放到网格尺寸并按目标帧率输出。
        cmd.add("-vf");
        // 双线性缩放 + fps 滤镜。
        cmd.add("scale=" + columns + ":" + gridRows + ":flags=bilinear,fps=" + fps);
        // 裸帧输出。
        cmd.add("-f");
        // 原始视频格式。
        cmd.add("rawvideo");
        // RGB24 像素格式。
        cmd.add("-pix_fmt");
        // 像素格式值。
        cmd.add("rgb24");
        // 输出到标准输出管道。
        cmd.add("pipe:1");
        try {
            // 启动解码进程；stderr 直接丢弃（错误详细程度对播放没意义）。
            ProcessBuilder pb = new ProcessBuilder(cmd);
            // 错误流丢弃，避免管道塞满。
            pb.redirectError(ProcessBuilder.Redirect.DISCARD);
            // 启动。
            decoder = pb.start();
        } catch (Exception e) {
            // 启动失败恢复状态。
            decoder = null;
            // 停止标志复原。
            stopFlag = true;
            // 返回失败。
            return false;
        }
        // 源视频有音轨才启动 ffplay 播声音。
        if (info.hasAudio) {
            // 定位 ffplay（与 ffmpeg 同目录）。
            String ffplay = FFmpegTools.findFFplay(ffmpeg);
            // 找到才播。
            if (!ffplay.isEmpty()) {
                try {
                    // 启动 ffplay：-nodisp 只要声音（不弹窗口），-autoexit 放完自动退。
                    ProcessBuilder ab = new ProcessBuilder(List.of(ffplay, "-nodisp", "-autoexit",
                            "-loglevel", "error", "-ss", String.format(java.util.Locale.ROOT, "%.3f", startOffset),
                            "-volume", String.valueOf(volume), new File(path).getAbsolutePath()));
                    // 丢弃输出，避免管道阻塞。
                    ab.redirectOutput(ProcessBuilder.Redirect.DISCARD);
                    // 丢弃错误。
                    ab.redirectError(ProcessBuilder.Redirect.DISCARD);
                    // 启动音频进程。
                    audio = ab.start();
                } catch (Exception ignored) {
                    // 音频失败不影响画面播放，静默降级。
                    audio = null;
                }
            }
        }
        // 标记为播放中（读线程启动前设置，界面定时器据此工作）。
        playing = true;
        // 本轮的解码进程与网格尺寸在这里定稿，避免播放中改列数时读线程与管道对不齐。
        final Process dec = decoder;
        // 本轮列数快照。
        final int cols = columns;
        // 本轮行数快照。
        final int rows = gridRows;
        // 会话号自增：旧线程看到会话号变了就会自行收尾，不会再把 playing 置 false。
        final long mySession = ++session;
        // 创建读帧线程（daemon，主窗口关闭时不会阻挡 JVM 退出）。
        reader = new Thread(() -> readLoop(dec, cols, rows, mySession), "xu-decode-reader");
        // 设为守护线程。
        reader.setDaemon(true);
        // 启动读线程。
        reader.start();
        // 启动成功。
        return true;
    }

    /**
     * 读帧线程：把 ffmpeg 的裸帧读进内存，只保留最新一帧（实时优先，丢旧帧）。
     */
    private void readLoop(Process proc, int cols, int rows, long mySession) {
        // 本轮的帧字节数（列×行×3），用入参快照而不是可变的成员变量。
        int frameBytes = cols * rows * 3;
        // 进程或尺寸异常直接退出。
        if (proc == null || frameBytes <= 0) {
            // 只有当前会话才能改播放状态。
            if (mySession == session) {
                // 清播放标记。
                playing = false;
            }
            // 结束线程。
            return;
        }
        // 拿解码器输出流。
        InputStream in = proc.getInputStream();
        try {
            // 循环读帧，直到停止、被新会话取代或 EOF。
            while (!stopFlag && mySession == session) {
                // 分配一帧缓冲：这里必须每帧新分配，因为要把旧帧交给界面渲染。
                byte[] buf = new byte[frameBytes];
                // readNBytes 阻塞到凑满一帧或 EOF。
                int got = in.readNBytes(buf, 0, frameBytes);
                // 不足一帧说明视频结束或进程被杀。
                if (got < frameBytes) {
                    // 退出循环。
                    break;
                }
                // 加锁更新最新帧与计数。
                synchronized (lock) {
                    // 用刚读到的缓冲作为最新帧（旧帧由 GC 回收）。
                    latest = buf;
                    // 序号自增，界面据此判断有新帧。
                    seq++;
                    // 帧数自增（用于换算播放位置）。
                    frames++;
                }
            }
        } catch (Exception ignored) {
            // 进程被杀时读管道会抛异常，属于正常停止路径，静默处理。
        } finally {
            // 只有“当前会话”的线程才有权把播放状态置为停止（旧线程不能干扰新一轮播放）。
            if (mySession == session) {
                // 线程结束即视为停止播放。
                playing = false;
            }
        }
    }

    /**
     * 取最新帧快照；没有新帧时 seq 不变，界面可跳过渲染。
     */
    public Snapshot latest() {
        // 加锁保证读到的 grid 与 seq 是同一时刻的快照。
        synchronized (lock) {
            // 还没解出帧就返回 null（界面保持原样）。
            return latest == null ? null : new Snapshot(latest, seq);
        }
    }

    /**
     * 暂停播放并返回当前位置（秒），供“继续播放”使用。
     */
    public double pause() {
        // 先记位置（stop 会清掉帧数）。
        double pos = position();
        // 停掉进程。
        stop();
        // 返回位置。
        return pos;
    }

    /**
     * 停止播放并回收所有子进程。
     */
    public void stop() {
        // 置停止标志，读线程尽快退出。
        stopFlag = true;
        // 取解码进程并清引用（避免重复 kill）。
        Process d = decoder;
        // 置空引用。
        decoder = null;
        // 杀掉解码进程（关管道会让读线程解除阻塞）。
        killProcess(d);
        // 取音频进程。
        Process a = audio;
        // 置空引用。
        audio = null;
        // 杀掉音频进程。
        killProcess(a);
        // 读线程自己会因管道关闭而退出，这里不 join，避免界面卡顿。
        reader = null;
        // 更新播放状态。
        playing = false;
    }

    /**
     * 一帧快照：RGB24 网格数据 + 递增序号（界面用它判断是否有新帧）。
     */
    public static final class Snapshot {
        /**
         * “列×行”RGB24 数据（渲染字符画用）。
         */
        public final byte[] grid;
        /**
         * 序号，单调递增；没变化说明没有新帧。
         */
        public final long seq;

        /**
         * 构造快照。
         */
        Snapshot(byte[] grid, long seq) {
            // 保存像素数据。
            this.grid = grid;
            // 保存序号。
            this.seq = seq;
        }
    }
}
