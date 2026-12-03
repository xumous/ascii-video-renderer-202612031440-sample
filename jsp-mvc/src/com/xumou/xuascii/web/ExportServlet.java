package com.xumou.xuascii.web;

import java.io.File;
import java.io.IOException;
import java.util.List;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.ExportConfig;
import com.xumou.xuascii.ExportJob;
import com.xumou.xuascii.ExportService;
import com.xumou.xuascii.FfmpegTools;
import com.xumou.xuascii.MediaRegistry;

/**
 * 导出控制器：GET 显示参数表单与任务进度，POST 提交导出任务。
 *
 * <p>MVC 视角：这个 Servlet 是“导出”这条用例的入口，
 * 真正的业务在 {@link com.xumou.xuascii.VideoExporter}，
 * 状态保存在 {@link ExportService}，视图是 {@code /export.jsp}。</p>
 *
 * <p>点击“开始导出”后的流程：</p>
 * <pre>
 * POST /export → 建 ExportConfig → ExportService.submit()（后台线程跑 ffmpeg）
 *              → 303 重定向到 GET /export?job=xxx
 * 前端每 500ms 轮询 GET /api/export/status?job=xxx 更新进度条
 * 完成后 GET /download?job=xxx 下载（同名自动 _1，不覆盖）
 * </pre>
 *
 * <p>署名：徐某。</p>
 */
public class ExportServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：渲染导出页（含参数表单、任务进度、最近任务列表）。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理。
        try {
            // 公共数据。
            common(req);
            // 媒体 ID（从播放页“导出视频”按钮带过来）。
            String id = param(req, "id", "");
            // 任务 ID（提交后重定向带来的）。
            String jobId = param(req, "job", "");
            // 媒体记录先置空。
            MediaRegistry.Entry entry = null;
            // 有 ID 就查记录。
            if (!id.isEmpty()) {
                // 查表，找不到会抛安全异常。
                entry = requireMedia(id);
            }
            // 任务对象先置空。
            ExportJob job = null;
            // 有任务 ID 就查任务。
            if (!jobId.isEmpty()) {
                // 查任务。
                job = ExportService.get().get(jobId);
                // 任务存在但缺媒体记录时，从任务参数里反查（刷新页面场景）。
                if (job != null && entry == null) {
                    // 用输入路径登记（已存在则复用旧记录）。
                    entry = MediaRegistry.get().register(new File(job.getConfig().getInputPath()));
                }
            }
            // 两者都缺：没有可导出的媒体，回首页。
            if (entry == null) {
                // 重定向首页。
                resp.sendRedirect(req.getContextPath() + "/");
                // 结束。
                return;
            }
            // 媒体记录。
            req.setAttribute("entry", entry);
            // 任务（可能为 null）。
            req.setAttribute("job", job);
            // 默认导出参数：列数沿用查询参数或 300。
            req.setAttribute("columns", intParam(req, "columns", 300));
            // 帧率默认 24。
            req.setAttribute("fps", intParam(req, "fps", 24));
            // 默认输出文件名：源名 + _ascii.mp4。
            req.setAttribute("defaultName", entry.getBaseName() + "_ascii.mp4");
            // ffmpeg 状态文本。
            req.setAttribute("ffmpegStatus", FfmpegTools.ffmpegStatus());
            // 支持的编码器候选（auto 时全部列出，便于用户知道会尝试哪些）。
            req.setAttribute("encoders", FfmpegTools.encoderCandidates("auto", false));
            // 最近任务列表。
            req.setAttribute("jobs", ExportService.get().recent());
            // 转发到导出视图。
            forward(req, resp, "/export.jsp");
        } catch (Exception e) {
            // 任何异常转错误页。
            fail(req, resp, e);
        }
    }

    /**
     * 处理 POST：提交导出任务。
     */
    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理。
        try {
            // 媒体 ID。
            String id = param(req, "id", "");
            // 查媒体记录（路径从服务端取，绝不信任前端传的路径）。
            MediaRegistry.Entry entry = requireMedia(id);
            // 新建导出参数对象。
            ExportConfig cfg = new ExportConfig();
            // 输入路径：白名单里登记过的绝对路径。
            cfg.setInputPath(entry.getPath());
            // 输出文件名（只允许文件名，目录固定 output/）。
            cfg.setOutputName(param(req, "name", entry.getBaseName() + "_ascii"));
            // 列数（setter 内部会钳制到 10~800）。
            cfg.setColumns(intParam(req, "columns", 300));
            // 帧率（setter 内部会钳制到 1~60）。
            cfg.setFps(intParam(req, "fps", 24));
            // 编码器偏好：auto/cpu/nvenc/qsv/amf（setter 内部白名单校验）。
            cfg.setEncoder(param(req, "encoder", "auto"));
            // 编码格式：codec=hevc 表示 H.265，其余 H.264。
            cfg.setHevc("hevc".equalsIgnoreCase(param(req, "codec", "h264")));
            // 质量档位 0~2。
            cfg.setQuality(intParam(req, "quality", 1));
            // 封装格式：container=mkv 表示 MKV。
            cfg.setMatroska("mkv".equalsIgnoreCase(param(req, "container", "mp4")));
            // 是否保留音频：复选框未勾选时不传该参数，所以默认值必须是 false。
            cfg.setIncludeAudio(boolParam(req, "audio", false));
            // 是否背景填充：默认 true，未传时保持开。
            cfg.setFillBackground(boolParam(req, "fill", true));
            // 提交到后台线程池，立刻返回任务对象。
            ExportJob job = ExportService.get().submit(cfg);
            // 303 重定向到导出页并带上任务 ID，刷新页面不会重复提交。
            resp.setStatus(HttpServletResponse.SC_SEE_OTHER);
            // 目标 URL。
            resp.setHeader("Location", req.getContextPath() + "/export?id=" + entry.getId() + "&job=" + job.getId());
        } catch (SecurityException e) {
            // 越权/ID 无效。
            fail(req, resp, e);
        } catch (Exception e) {
            // 其它异常。
            fail(req, resp, e);
        }
    }
}
