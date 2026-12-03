package xu.web;

import javax.servlet.ServletContextEvent;
import javax.servlet.ServletContextListener;

/**
 * 应用生命周期监听器：启动时准备目录并打印状态，停止时清理子进程。
 * <p>
 * 为什么需要：Tomcat 里如果不显式收尾，正在播放的 ffmpeg / 正在导出的 ffmpeg
 * 会在 reload 之后变成孤儿进程，占着文件句柄导致后续导出失败。
 * 这里在 contextDestroyed 里统一停播放会话、取消导出任务。
 */
public final class AppListener implements ServletContextListener {

    /**
     * 应用启动：创建 output/uploads 目录，打印 ffmpeg 与项目根，便于部署自检。
     */
    @Override
    public void contextInitialized(ServletContextEvent sce) {
        try {
            // 触发目录创建（output/uploads/runtime）。
            String out = WebConfig.outputDir().toString();
            // 上传目录。
            String up = WebConfig.uploadDir().toString();
            // 打印到 catalina.out，部署验证时可直接看到。
            sce.getServletContext().log("[徐某 ASCII] 项目根：" + WebConfig.projectDir());
            // 输出目录。
            sce.getServletContext().log("[徐某 ASCII] 输出目录：" + out);
            // 上传目录。
            sce.getServletContext().log("[徐某 ASCII] 上传目录：" + up);
            // ffmpeg 状态。
            sce.getServletContext().log("[徐某 ASCII] " + FFmpegTools.versionText());
        } catch (Exception e) {
            // 初始化失败不阻止应用启动，但要把原因写进日志。
            sce.getServletContext().log("[徐某 ASCII] 初始化警告：" + e.getMessage(), e);
        }
    }

    /**
     * 应用停止：停播放、取消导出，避免留下 ffmpeg 子进程。
     */
    @Override
    public void contextDestroyed(ServletContextEvent sce) {
        try {
            // 取消所有仍在运行的导出（导出器会在下一帧杀掉子进程并删临时文件）。
            ExportManager.cancelAll();
            // 关闭播放会话（杀掉解码进程）。
            PlaybackSession.get().close();
            // 记录一条日志，确认收尾执行过。
            sce.getServletContext().log("[徐某 ASCII] 已停止播放会话并取消导出任务");
        } catch (Exception e) {
            // 收尾失败只记录，不影响 Tomcat 停止。
            sce.getServletContext().log("[徐某 ASCII] 停止时清理失败：" + e.getMessage(), e);
        }
    }
}
