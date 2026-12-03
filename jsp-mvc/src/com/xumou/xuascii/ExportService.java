package com.xumou.xuascii;

import java.io.File;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadFactory;

/**
 * 导出任务管理服务（相当于 Service 层）：提交任务、线程池执行、查询状态、取消。
 *
 * <p>为什么必须异步：一段两小时的视频导出要几十分钟，HTTP 请求不可能一直挂着；
 * 所以 POST 只负责“登记任务并立刻返回 jobId”，真正的导出跑在后台线程，
 * 前端每 500ms 轮询一次 {@code /api/export/status} 拿进度。</p>
 *
 * <p>线程池大小固定在 2：ffmpeg 本身已经很吃 CPU/GPU，同时跑太多导出只会互相拖慢。</p>
 *
 * <p>署名：徐某。</p>
 */
public final class ExportService {

    /**
     * 单例引用。
     */
    private static final ExportService INSTANCE = new ExportService();

    /**
     * 任务表：jobId → 任务对象；ConcurrentHashMap 支持多线程并发读写。
     */
    private final Map<String, ExportJob> jobs = new ConcurrentHashMap<>();

    /**
     * 后台线程池：固定 2 个线程，守护线程模式（Tomcat 关闭时不会挂住 JVM）。
     */
    private final ExecutorService pool;

    /**
     * 私有构造：初始化线程池。
     */
    private ExportService() {
        // 自定义 ThreadFactory：给线程起可读名字，并设为守护线程。
        ThreadFactory tf = r -> {
            // 新建线程。
            Thread t = new Thread(r, "xu-export-worker");
            // 守护线程：不阻止 JVM 退出（否则 Tomcat 停止时会卡住）。
            t.setDaemon(true);
            // 返回线程。
            return t;
        };
        // 固定 2 个线程的线程池。
        this.pool = Executors.newFixedThreadPool(2, tf);
    }

    /**
     * 取单例。
     */
    public static ExportService get() {
        // 静态常量直接返回。
        return INSTANCE;
    }

    /**
     * 提交一个导出任务，立刻返回任务对象（状态为 QUEUED）。
     */
    public ExportJob submit(ExportConfig cfg) {
        // 生成 12 位任务 ID；UUID 截断即可，冲突概率可忽略。
        String id = UUID.randomUUID().toString().replace("-", "").substring(0, 12);
        // 创建任务对象。
        ExportJob job = new ExportJob(id, cfg);
        // 登记到任务表，下载与轮询都靠它找。
        jobs.put(id, job);
        // 提交到线程池执行。
        pool.submit(() -> {
            // 后台线程里跑完整导出流程。
            try {
                // 执行导出（内部含编码器回退、帧数与时长校验）。
                VideoExporter.export(cfg, job);
            } catch (VideoExporter.CancelledException e) {
                // 用户取消：状态置为 CANCELLED，不当作失败。
                job.setState(ExportJob.CANCELLED);
                // 提示文案。
                job.setMessage("已取消导出（临时文件已删除）");
            } catch (VideoExporter.ExportException e) {
                // 业务失败：把真实原因写进任务，页面原样展示。
                job.setState(ExportJob.FAILED);
                // 保存错误。
                job.setError(e.getMessage() == null ? "未知错误" : e.getMessage());
                // 状态说明也写一份，便于状态栏显示。
                job.setMessage("导出失败");
            } catch (Throwable e) {
                // 兜底：任何未预料异常都不能让任务永远停在 RUNNING。
                job.setState(ExportJob.FAILED);
                // 记录异常类型与消息。
                job.setError("内部错误：" + e.getClass().getSimpleName() + " " + e.getMessage());
                // 状态说明。
                job.setMessage("导出失败（内部错误）");
            }
        });
        // 返回任务（前端拿 id 去轮询）。
        return job;
    }

    /**
     * 按 ID 取任务；不存在返回 null。
     */
    public ExportJob get(String id) {
        // 空 ID 直接 null，避免无意义查表。
        if (id == null || id.isEmpty()) {
            return null;
        }
        // 查表。
        return jobs.get(id);
    }

    /**
     * 请求取消任务；返回 false 表示任务不存在或已结束。
     */
    public boolean cancel(String id) {
        // 取任务。
        ExportJob job = get(id);
        // 找不到或已结束都不能取消。
        if (job == null || job.isFinished()) {
            return false;
        }
        // 置取消标记并强杀子进程。
        job.requestCancel();
        // 立即把状态改成取消中（真正的收尾由后台线程完成）。
        job.setMessage("正在取消…");
        // 返回成功。
        return true;
    }

    /**
     * 最近的任务列表（按创建时间倒序），用于导出页的任务面板。
     */
    public List<ExportJob> recent() {
        // 复制一份避免并发修改异常。
        List<ExportJob> list = new ArrayList<>(jobs.values());
        // 按创建时间倒序：最新任务排最前，符合用户预期。
        list.sort(Comparator.comparingLong(ExportJob::getCreatedAt).reversed());
        // 只返回最近 20 条，避免页面无限增长。
        return list.size() > 20 ? new ArrayList<>(list.subList(0, 20)) : list;
    }

    /**
     * 清理已完成且超过 1 小时的任务，防止长期运行内存里堆积任务对象。
     */
    public void cleanup() {
        // 当前时间。
        long now = System.currentTimeMillis();
        // 遍历所有任务。
        for (Map.Entry<String, ExportJob> e : jobs.entrySet()) {
            // 只处理已结束的任务。
            if (e.getValue().isFinished()) {
                // 计算结束时间（用创建时间兜底）。
                long end = e.getValue().getFinishedAt() > 0 ? e.getValue().getFinishedAt() : e.getValue().getCreatedAt();
                // 超过 1 小时就移除。
                if (now - end > 3600_000L) {
                    // 从表里删除。
                    jobs.remove(e.getKey());
                }
            }
        }
    }

    /**
     * 删除任务对应的输出文件（用户在任务面板点“删除”时调用）。
     */
    public boolean deleteOutput(String id) {
        // 取任务。
        ExportJob job = get(id);
        // 没有任务或没有产物都不能删。
        if (job == null || job.getOutputPath().isEmpty()) {
            return false;
        }
        // 校验文件确实在输出目录内（防止伪造任务 ID 删除任意文件）。
        File f = new File(job.getOutputPath());
        // 不在输出目录就拒绝。
        if (!PathGuard.isInOutputDir(f)) {
            return false;
        }
        // 删除文件并把任务从表里移除。
        boolean ok = f.delete();
        // 删除成功则清理任务对象。
        if (ok) {
            // 移除任务。
            jobs.remove(id);
        }
        // 返回结果。
        return ok;
    }
}
