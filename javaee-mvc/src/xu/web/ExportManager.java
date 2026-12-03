package xu.web;

import java.util.ArrayList;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;

/**
 * 导出任务管理器：创建任务、按编号查询、取消、应用停止时统一收尾。
 * <p>
 * 用 ConcurrentHashMap 保存任务：HTTP 线程可能并发查询/取消/提交，
 * 用普通 HashMap 需要额外同步，反而更容易写错。
 * 任务只在内存里，Tomcat 重启后自然清空（导出结果文件仍在 output 目录）。
 */
public final class ExportManager {

    /**
     * 任务表：编号 → 任务。
     */
    private static final Map<String, ExportJob> JOBS = new ConcurrentHashMap<>();

    /**
     * 同时在跑的任务上限：单用户本地工具，限制 3 个足够，避免把机器压死。
     */
    private static final int MAX_RUNNING = 3;

    /**
     * 工具类不需要实例。
     */
    private ExportManager() {
    }

    /**
     * 提交一次导出任务。
     *
     * @param cfg 导出参数（输出路径必须已在 output 目录内，由调用方保证）
     * @return 新建的任务
     * @throws IllegalStateException 同时运行的任务过多
     */
    public static ExportJob submit(VideoExporter.Config cfg) {
        // 先清理过期任务（完成超过 2 小时或总数过多的），避免内存无限增长。
        cleanupOld();
        // 统计正在运行的任务数。
        int running = 0;
        // 遍历所有任务。
        for (ExportJob job : JOBS.values()) {
            // 状态还是 RUNNING 就计数。
            if (job.status() == ExportJob.Status.RUNNING) {
                // 计数 +1。
                running++;
            }
        }
        // 超过上限就拒绝，提示用户先等前面的任务。
        if (running >= MAX_RUNNING) {
            // 由 Servlet 转成中文 JSON 错误。
            throw new IllegalStateException("已有 " + running + " 个导出任务在运行，请稍后再试");
        }
        // 生成任务编号：去掉 UUID 里的横线，长度可控且不会重复。
        String id = UUID.randomUUID().toString().replace("-", "");
        // 创建任务对象。
        ExportJob job = new ExportJob(id, cfg);
        // 先放进表里，再启动线程（避免“线程已经跑完但页面查不到”）。
        JOBS.put(id, job);
        // 启动后台导出。
        job.start();
        // 返回任务供页面拿编号。
        return job;
    }

    /**
     * 按编号取任务，找不到返回 null。
     */
    public static ExportJob get(String id) {
        // 空编号直接返回 null。
        if (id == null || id.isEmpty()) {
            // 调用方转成“任务不存在”。
            return null;
        }
        // 从表里查。
        return JOBS.get(id);
    }

    /**
     * 取消指定任务；返回是否找到。
     */
    public static boolean cancel(String id) {
        // 查任务。
        ExportJob job = get(id);
        // 没找到直接返回 false。
        if (job == null) {
            // 页面提示任务已过期。
            return false;
        }
        // 置取消标志。
        job.cancel();
        // 表示已受理。
        return true;
    }

    /**
     * 任务列表（调试用，按创建时间倒序）。
     */
    public static List<ExportJob> list() {
        // 复制一份避免遍历时被并发修改。
        List<ExportJob> all = new ArrayList<>(JOBS.values());
        // 新任务排前面。
        all.sort((a, b) -> Long.compare(b.createdAt, a.createdAt));
        // 返回。
        return all;
    }

    /**
     * 应用停止时取消所有仍在运行的任务（避免残留 ffmpeg 子进程）。
     */
    public static void cancelAll() {
        // 逐个请求取消。
        for (ExportJob job : JOBS.values()) {
            // 只对运行中的任务发取消。
            if (job.status() == ExportJob.Status.RUNNING) {
                // 置取消标志（导出器会在下一帧检查）。
                job.cancel();
            }
        }
    }

    /**
     * 清理过期任务：完成/失败/取消超过 2 小时的从表里移除（文件仍在磁盘上）。
     */
    private static void cleanupOld() {
        // 当前时间。
        long now = System.currentTimeMillis();
        // 用迭代器删除，避免 ConcurrentModificationException。
        Iterator<Map.Entry<String, ExportJob>> it = JOBS.entrySet().iterator();
        // 遍历所有任务。
        while (it.hasNext()) {
            // 当前条目。
            Map.Entry<String, ExportJob> e = it.next();
            // 任务对象。
            ExportJob job = e.getValue();
            // 运行中的任务绝不清理。
            if (job.status() == ExportJob.Status.RUNNING) {
                // 继续下一个。
                continue;
            }
            // 超过 2 小时就移除。
            if (now - job.createdAt > 2L * 3600L * 1000L) {
                // 从表里删掉。
                it.remove();
            }
        }
    }
}
