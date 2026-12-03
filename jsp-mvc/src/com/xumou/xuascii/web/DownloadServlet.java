package com.xumou.xuascii.web;

import java.io.File;
import java.io.IOException;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.ExportJob;
import com.xumou.xuascii.PathGuard;

/**
 * 下载控制器：{@code GET /download?job=xxx}，把导出产物发给浏览器。
 *
 * <p>安全要点（两个都必须做）：</p>
 * <ol>
 *   <li>文件路径只能来自任务对象，不接受请求参数里的路径；</li>
 *   <li>再用 {@link PathGuard#isInOutputDir(File)} 确认文件确实在 {@code output/} 内，
 *       防止任务对象被篡改后读取任意文件。</li>
 * </ol>
 *
 * <p>署名：徐某。</p>
 */
public class DownloadServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：输出文件。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理。
        try {
            // 任务 ID。
            String jobId = param(req, "job", "");
            // 取任务。
            ExportJob job = requireJob(jobId);
            // 没完成就没有产物可下载（UI 上不该出现按钮，这里再兜一层）。
            if (!job.isDone() || job.getOutputPath().isEmpty()) {
                // 409 表示“当前状态无法提供资源”。
                resp.sendError(HttpServletResponse.SC_CONFLICT, "任务尚未成功完成，没有可下载的文件");
                // 结束。
                return;
            }
            // 产物文件。
            File f = new File(job.getOutputPath());
            // 必须在输出目录内（二次校验）。
            if (!PathGuard.isInOutputDir(f)) {
                // 403 拒绝。
                resp.sendError(HttpServletResponse.SC_FORBIDDEN, "文件不在输出目录内");
                // 结束。
                return;
            }
            // 文件必须存在。
            if (!f.isFile()) {
                // 404 提示（可能被手工删除）。
                resp.sendError(HttpServletResponse.SC_NOT_FOUND, "输出文件已被删除");
                // 结束。
                return;
            }
            // 内容类型按扩展名给（mp4/mkv）。
            String type = f.getName().toLowerCase().endsWith(".mkv") ? "video/x-matroska" : "video/mp4";
            // 设置类型。
            resp.setContentType(type);
            // 长度（浏览器可显示下载进度）。
            resp.setContentLengthLong(f.length());
            // 文件名：优先用产物实际文件名，保证与磁盘一致（含 _1 序号）。
            String fileName = f.getName();
            // 编码成 RFC 5987 形式，中文名也能正确保存。
            String enc = URLEncoder.encode(fileName, StandardCharsets.UTF_8).replace("+", "%20");
            // 设置下载头。
            resp.setHeader("Content-Disposition", "attachment; filename=\"" + f.getName() + "\"; filename*=UTF-8''" + enc);
            // 流式输出（大文件不能一次读进内存）。
            try (java.io.InputStream in = new java.io.FileInputStream(f)) {
                // 64KB 缓冲适合大文件。
                byte[] buf = new byte[65536];
                // 读到的字节数。
                int n;
                // 循环复制。
                while ((n = in.read(buf)) > 0) {
                    // 写出。
                    resp.getOutputStream().write(buf, 0, n);
                }
            }
            // 冲刷。
            resp.getOutputStream().flush();
        } catch (SecurityException e) {
            // 任务不存在/越权。
            resp.sendError(HttpServletResponse.SC_FORBIDDEN, e.getMessage());
        } catch (Exception e) {
            // 其它异常。
            fail(req, resp, e);
        }
    }
}
