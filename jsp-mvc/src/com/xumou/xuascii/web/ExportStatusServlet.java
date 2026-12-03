package com.xumou.xuascii.web;

import java.io.File;
import java.io.IOException;
import java.util.Map;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.ExportJob;
import com.xumou.xuascii.ExportService;
import com.xumou.xuascii.Json;

/**
 * 导出进度接口：{@code GET /api/export/status?job=xxx}，返回 JSON 状态。
 *
 * <p>返回字段：state / stateText / frames / expected / percent / message / encoder /
 * output / outputName / sizeBytes / error / elapsed。前端每 500ms 轮询一次，
 * 用来更新进度条、按钮可用状态和结果链接。</p>
 *
 * <p>署名：徐某。</p>
 */
public class ExportStatusServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：返回 JSON。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理，保证任何情况下都返回 JSON。
        try {
            // 任务 ID。
            String jobId = param(req, "job", "");
            // 取任务（不存在抛安全异常）。
            ExportJob job = requireJob(jobId);
            // 输出文件对象（可能为空串）。
            String out = job.getOutputPath();
            // 产物大小（字节）。
            long size = 0;
            // 产物文件名。
            String outName = "";
            // 有产物路径才去取文件信息。
            if (!out.isEmpty()) {
                // 构造文件对象。
                File f = new File(out);
                // 存在才取大小与名字（任务刚完成时可能刚好在改名）。
                if (f.isFile()) {
                    // 大小。
                    size = f.length();
                    // 名字。
                    outName = f.getName();
                }
            }
            // 组装 JSON。
            Map<String, Object> data = Json.obj(
                    "ok", true,
                    "job", job.getId(),
                    "state", job.getState(),
                    "stateText", job.getStateText(),
                    "message", job.getMessage(),
                    "frames", job.getFrames(),
                    "expected", job.getExpected(),
                    "percent", job.getPercent(),
                    "encoder", job.getEncoder(),
                    "outputName", outName,
                    "sizeBytes", size,
                    "error", job.getError(),
                    "finished", job.isFinished(),
                    "done", job.isDone(),
                    "elapsed", Math.round(job.getElapsedSeconds() * 10.0) / 10.0,
                    "config", Json.obj(
                            "columns", job.getConfig().getColumns(),
                            "fps", job.getConfig().getFps(),
                            "codec", job.getConfig().getCodecName(),
                            "quality", job.getConfig().getQualityName(),
                            "container", job.getConfig().getExtension(),
                            "audio", job.getConfig().isIncludeAudio(),
                            "fill", job.getConfig().isFillBackground()));
            // 完成的任务带上下载链接（相对上下文路径）。
            if (job.isDone() && !outName.isEmpty()) {
                // 下载地址。
                data.put("downloadUrl", req.getContextPath() + "/download?job=" + job.getId());
            }
            // 输出 JSON。
            json(resp, data);
        } catch (SecurityException e) {
            // 任务不存在 → 404。
            jsonError(resp, 404, e.getMessage());
        } catch (Exception e) {
            // 其它异常 → 500。
            jsonError(resp, 500, "查询失败：" + e.getMessage());
        }
    }

    /**
     * 处理 POST：与 GET 等价。
     */
    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 复用 GET。
        doGet(req, resp);
    }
}
