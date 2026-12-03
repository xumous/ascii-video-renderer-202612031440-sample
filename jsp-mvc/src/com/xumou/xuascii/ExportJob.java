package com.xumou.xuascii;

/**
 * 导出任务 JavaBean：保存一次导出的实时状态，供 JSP 渲染与前端轮询接口读取。
 *
 * <p>为什么需要它：长视频导出可能持续几十分钟，HTTP 请求不可能一直挂着。
 * 所以“POST 启动导出 → 立刻返回 jobId → 前端定时轮询状态”是唯一可行的方案。
 * 任务对象里所有会变化的字段都用 volatile 修饰，保证后台线程写入对 Servlet 线程立即可见。</p>
 *
 * <p>生命周期：QUEUED（排队）→ RUNNING（导出中）→ DONE / FAILED / CANCELLED。</p>
 *
 * <p>署名：徐某。</p>
 */
public class ExportJob {

    /**
     * 任务状态：排队等待线程池调度。
     */
    public static final String QUEUED = "QUEUED";
    /**
     * 任务状态：正在导出。
     */
    public static final String RUNNING = "RUNNING";
    /**
     * 任务状态：成功完成（只有帧数/时长双重校验都通过才会进这个状态）。
     */
    public static final String DONE = "DONE";
    /**
     * 任务状态：失败（含“导出中断”这种长视频截断判定）。
     */
    public static final String FAILED = "FAILED";
    /**
     * 任务状态：用户取消。
     */
    public static final String CANCELLED = "CANCELLED";

    /**
     * 任务 ID（UUID 片段），前端轮询时带上它。
     */
    private final String id;
    /**
     * 导出参数快照，便于状态页展示“用了什么参数”。
     */
    private final ExportConfig config;
    /**
     * 创建时间（毫秒时间戳）。
     */
    private final long createdAt;

    /**
     * 当前状态；volatile 保证可见性。
     */
    private volatile String state = QUEUED;
    /**
     * 状态说明文字（“正在渲染第 1234 帧”等）。
     */
    private volatile String message = "排队中";
    /**
     * 已写入编码器的帧数；用 long 是因为长视频帧数可能超过 int 范围（10 小时 60fps ≈ 216 万帧，int 够用但统一用 long 更稳妥）。
     */
    private volatile long frames = 0L;
    /**
     * 期望帧数（时长 × 帧率），0 表示时长未知无法校验。
     */
    private volatile long expected = 0L;
    /**
     * 实际使用的编码器（自动回退后可能不是用户选择的那一个）。
     */
    private volatile String encoder = "";
    /**
     * 输出文件绝对路径（仅 DONE 状态有意义）。
     */
    private volatile String outputPath = "";
    /**
     * 失败原因（仅 FAILED 状态有意义）。
     */
    private volatile String error = "";
    /**
     * 开始时间（毫秒），用于计算耗时。
     */
    private volatile long startedAt = 0L;
    /**
     * 结束时间（毫秒）。
     */
    private volatile long finishedAt = 0L;
    /**
     * 取消标记：前端点“取消”时置 true，导出线程每帧检查。
     */
    private volatile boolean cancelRequested = false;
    /**
     * 解码进程引用，取消时可以直接强杀（避免在阻塞读上等太久）。
     */
    private volatile Process decoderProcess;
    /**
     * 编码进程引用，同样用于取消。
     */
    private volatile Process encoderProcess;

    /**
     * 构造：id 与参数一旦确定就不再变化。
     */
    public ExportJob(String id, ExportConfig config) {
        // 保存任务 ID。
        this.id = id;
        // 保存参数快照（Bean 由控制器创建，之后不再被修改）。
        this.config = config;
        // 记录创建时间。
        this.createdAt = System.currentTimeMillis();
    }

    /**
     * 任务 ID。
     */
    public String getId() {
        // 返回不可变字段。
        return id;
    }

    /**
     * 参数快照。
     */
    public ExportConfig getConfig() {
        // 返回参数对象。
        return config;
    }

    /**
     * 创建时间。
     */
    public long getCreatedAt() {
        // 返回时间戳。
        return createdAt;
    }

    /**
     * 当前状态。
     */
    public String getState() {
        // 读取 volatile 字段。
        return state;
    }

    /**
     * 设置状态；进入 RUNNING 时自动记录开始时间，进入终态时记录结束时间。
     */
    public void setState(String state) {
        // 赋值。
        this.state = state;
        // 记录开始时间。
        if (RUNNING.equals(state)) {
            // 只在第一次进入 RUNNING 时记录。
            this.startedAt = System.currentTimeMillis();
        }
        // 终态记录结束时间。
        if (DONE.equals(state) || FAILED.equals(state) || CANCELLED.equals(state)) {
            // 记录完成时间。
            this.finishedAt = System.currentTimeMillis();
        }
    }

    /**
     * 状态说明文字。
     */
    public String getMessage() {
        // 读取字段。
        return message;
    }

    /**
     * 更新状态说明文字（导出线程高频调用，必须是纯赋值）。
     */
    public void setMessage(String message) {
        // 简单赋值，volatile 保证可见。
        this.message = message == null ? "" : message;
    }

    /**
     * 已写帧数。
     */
    public long getFrames() {
        // 读取字段。
        return frames;
    }

    /**
     * 更新已写帧数。
     */
    public void setFrames(long frames) {
        // 赋值。
        this.frames = frames;
    }

    /**
     * 期望帧数。
     */
    public long getExpected() {
        // 读取字段。
        return expected;
    }

    /**
     * 更新期望帧数。
     */
    public void setExpected(long expected) {
        // 赋值。
        this.expected = expected;
    }

    /**
     * 使用的编码器。
     */
    public String getEncoder() {
        // 读取字段。
        return encoder;
    }

    /**
     * 记录实际使用的编码器。
     */
    public void setEncoder(String encoder) {
        // 赋值。
        this.encoder = encoder == null ? "" : encoder;
    }

    /**
     * 输出文件路径。
     */
    public String getOutputPath() {
        // 读取字段。
        return outputPath;
    }

    /**
     * 记录输出文件路径。
     */
    public void setOutputPath(String outputPath) {
        // 赋值。
        this.outputPath = outputPath == null ? "" : outputPath;
    }

    /**
     * 失败原因。
     */
    public String getError() {
        // 读取字段。
        return error;
    }

    /**
     * 记录失败原因。
     */
    public void setError(String error) {
        // 赋值。
        this.error = error == null ? "" : error;
    }

    /**
     * 开始时间。
     */
    public long getStartedAt() {
        // 读取字段。
        return startedAt;
    }

    /**
     * 结束时间。
     */
    public long getFinishedAt() {
        // 读取字段。
        return finishedAt;
    }

    /**
     * 是否已结束（任何终态）。
     */
    public boolean isFinished() {
        // 三种终态之一即结束。
        String s = state;
        // 用 equals 判断而不是 switch，避免 null。
        return DONE.equals(s) || FAILED.equals(s) || CANCELLED.equals(s);
    }

    /**
     * 是否成功。
     */
    public boolean isDone() {
        // 只有 DONE 算成功（残缺文件绝不会进这个状态）。
        return DONE.equals(state);
    }

    /**
     * 请求取消：置标记并立刻强杀两个子进程，让阻塞读尽快返回。
     */
    public void requestCancel() {
        // 置取消标记，导出循环下一帧就会检查到。
        this.cancelRequested = true;
        // 取解码进程（可能为 null）。
        Process d = this.decoderProcess;
        // 非空则强杀。
        if (d != null) {
            // destroyForcibly 不等待，立即发信号。
            d.destroyForcibly();
        }
        // 取编码进程。
        Process e = this.encoderProcess;
        // 非空则强杀。
        if (e != null) {
            // 同上。
            e.destroyForcibly();
        }
        // 状态提示。
        setMessage("正在取消…");
    }

    /**
     * 是否已被请求取消。
     */
    public boolean isCancelRequested() {
        // 读取 volatile 标记。
        return cancelRequested;
    }

    /**
     * 注册解码进程，便于取消时强杀。
     */
    public void setDecoderProcess(Process p) {
        // 赋值 volatile 字段。
        this.decoderProcess = p;
    }

    /**
     * 注册编码进程。
     */
    public void setEncoderProcess(Process p) {
        // 赋值 volatile 字段。
        this.encoderProcess = p;
    }

    /**
     * 进度百分比（0~100）：期望帧数未知时按已写帧数封顶 99，避免进度条卡住。
     */
    public int getPercent() {
        // 已经完成的任务直接 100。
        if (isDone()) {
            return 100;
        }
        // 期望帧数未知时无法算比例。
        if (expected <= 0) {
            // 用“已写帧数”做非常粗的估计：每 100 帧 1%，最多 99%。
            return (int) Math.min(99, frames / 100);
        }
        // 正常比例计算。
        long p = frames * 100L / expected;
        // 裁剪到 0~100（导出可能因为 fps 换算多写一两帧）。
        return (int) Math.max(0, Math.min(100, p));
    }

    /**
     * 耗时（秒）：已结束用 finishedAt，未结束用当前时间。
     */
    public double getElapsedSeconds() {
        // 起点未知说明还没开始。
        if (startedAt <= 0) {
            return 0;
        }
        // 结束时间，未结束时用 now。
        long end = finishedAt > 0 ? finishedAt : System.currentTimeMillis();
        // 换算成秒并保留一位小数由页面处理。
        return (end - startedAt) / 1000.0;
    }

    /**
     * 状态中文名，页面直接展示。
     */
    public String getStateText() {
        // 逐个状态映射。
        String s = state;
        // 排队。
        if (QUEUED.equals(s)) {
            return "排队中";
        }
        // 导出中。
        if (RUNNING.equals(s)) {
            return "导出中";
        }
        // 完成。
        if (DONE.equals(s)) {
            return "已完成";
        }
        // 取消。
        if (CANCELLED.equals(s)) {
            return "已取消";
        }
        // 其余都是失败。
        return "失败";
    }
}
