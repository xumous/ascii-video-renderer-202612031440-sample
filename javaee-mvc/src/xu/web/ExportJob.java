package xu.web;

import java.io.File;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * 一次字符视频导出任务（在后台线程执行，页面通过轮询进度接口观察）。
 * <p>
 * 为什么要做成“任务”：一次导出可能几十分钟，HTTP 请求不可能一直挂着；
 * 这里把 {@link VideoExporter#export} 放到独立线程，进度、结果、错误都写进本对象的
 * volatile 字段，页面每 0.5 秒取一次，既能显示进度也能随时取消。
 */
public final class ExportJob {

    /**
     * 任务编号（UUID 十六进制），页面后续查询/取消/下载都用它。
     */
    public final String id;
    /**
     * 导出参数（页面提交的完整配置）。
     */
    public final VideoExporter.Config config;
    /**
     * 创建时间，用于清理过期任务。
     */
    public final long createdAt = System.currentTimeMillis();
    /**
     * 取消标志：页面点“取消”后置 true，导出器每帧都会检查。
     */
    private final AtomicBoolean cancel = new AtomicBoolean(false);

    /**
     * 当前状态（volatile：后台线程写、HTTP 线程读）。
     */
    private volatile Status status = Status.RUNNING;
    /**
     * 已写入帧数。
     */
    private volatile long current = 0L;
    /**
     * 期望帧数（0 表示源时长未知）。
     */
    private volatile long total = 0L;
    /**
     * 当前阶段的中文提示。
     */
    private volatile String message = "已提交导出任务";
    /**
     * 实际使用的编码器（完成后填充）。
     */
    private volatile String encoder = "";
    /**
     * 真正落盘的文件（可能因重名而带 _1 后缀）。
     */
    private volatile File target = null;
    /**
     * 失败原因（状态为 ERROR 时展示）。
     */
    private volatile String error = "";

    /**
     * 私有构造：统一由 {@link ExportManager#submit} 创建并启动。
     */
    ExportJob(String id, VideoExporter.Config config) {
        // 保存任务编号。
        this.id = id;
        // 保存导出配置（后续页面展示源/输出信息也用它）。
        this.config = config;
    }

    /**
     * 启动后台线程执行导出。
     */
    void start() {
        // 线程名带任务号，Tomcat 线程转储里一眼能认出是哪次导出。
        Thread t = new Thread(this::run, "xu-export-" + id);
        // 守护线程：Tomcat 停止时不会因为导出线程而挂住。
        t.setDaemon(true);
        // 启动。
        t.start();
    }

    /**
     * 后台线程主体：调用导出器，把结果翻译成任务状态。
     */
    private void run() {
        try {
            // 执行导出；进度回调直接写入本对象字段。
            VideoExporter.Result result = VideoExporter.export(config,
                    (cur, tot, msg) -> {
                        // 已写帧数。
                        this.current = cur;
                        // 期望帧数（0 时保留 0，页面显示“?”）。
                        this.total = tot;
                        // 阶段提示。
                        this.message = msg;
                    }, cancel);
            // 保存编码器名。
            this.encoder = result.encoder;
            // 保存最终文件。
            this.target = result.target;
            // 帧数以真实写入数为准（进度条走满）。
            this.current = result.frames;
            // 期望帧数同步成实际帧数，避免页面显示 99%。
            this.total = result.frames;
            // 完成提示带上真实文件名（重名时会带 _1）。
            this.message = "导出完成：" + result.target.getName() + "，共 " + result.frames
                    + " 帧，编码器 " + result.encoder;
            // 标记成功。
            this.status = Status.DONE;
        } catch (VideoExporter.CancelledException ce) {
            // 用户取消：临时文件已被导出器删除，这里只更新状态。
            this.status = Status.CANCELLED;
            // 提示文案与桌面版一致。
            this.message = "已取消导出（临时文件已清理）";
        } catch (VideoExporter.ExportException ee) {
            // 导出失败（含长视频截断校验）：保留真实原因，绝不谎报完成。
            this.status = Status.ERROR;
            // 错误信息给页面展示。
            this.error = ee.getMessage() == null ? "导出失败" : ee.getMessage();
            // 状态栏也显示原因摘要。
            this.message = "导出失败：" + this.error;
        } catch (Throwable t) {
            // 任何未预期异常（OOM、磁盘 IO）也要落到 ERROR，不能静默。
            this.status = Status.ERROR;
            // 记下异常类型与消息，便于排查。
            this.error = t.getClass().getSimpleName() + "：" + t.getMessage();
            // 状态提示。
            this.message = "导出异常：" + this.error;
        }
    }

    /**
     * 请求取消（幂等）。
     */
    public void cancel() {
        // 置取消标志，导出器会在 0.4 秒内响应。
        cancel.set(true);
    }

    /**
     * 是否已被请求取消。
     */
    public boolean cancelRequested() {
        // 页面可据此显示“正在取消…”。
        return cancel.get();
    }

    /**
     * 当前状态。
     */
    public Status status() {
        // 直接读 volatile 字段。
        return status;
    }

    /**
     * 已写帧数。
     */
    public long current() {
        // 直接读。
        return current;
    }

    /**
     * 期望帧数。
     */
    public long total() {
        // 直接读。
        return total;
    }

    /**
     * 阶段提示。
     */
    public String message() {
        // 直接读。
        return message;
    }

    /**
     * 实际编码器。
     */
    public String encoder() {
        // 直接读。
        return encoder;
    }

    /**
     * 最终文件（未完成时为 null）。
     */
    public File target() {
        // 直接读。
        return target;
    }

    /**
     * 错误原因。
     */
    public String error() {
        // 直接读。
        return error;
    }

    /**
     * 任务状态。
     */
    public enum Status {
        /**
         * 正在导出。
         */
        RUNNING,
        /**
         * 导出成功。
         */
        DONE,
        /**
         * 导出失败（含“导出中断”“时长异常”等长视频校验失败）。
         */
        ERROR,
        /**
         * 用户取消。
         */
        CANCELLED
    }
}
