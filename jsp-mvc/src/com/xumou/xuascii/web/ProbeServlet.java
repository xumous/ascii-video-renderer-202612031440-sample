package com.xumou.xuascii.web;

import java.io.IOException;
import java.util.Map;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.FfmpegTools;
import com.xumou.xuascii.Json;
import com.xumou.xuascii.MediaInfo;
import com.xumou.xuascii.MediaProbe;
import com.xumou.xuascii.MediaRegistry;
import com.xumou.xuascii.XuMouAsciiEngine;

/**
 * 探测接口控制器：{@code GET /api/probe?id=xxx} 或 {@code ?path=...}，返回 JSON 媒体信息。
 *
 * <p>这是验证脚本要 curl 的接口之一，所以：
 * <ul>
 *   <li>成功时返回 200 + {@code {"ok":true,...}}，包含宽高、时长、行数、输出尺寸；</li>
 *   <li>失败时返回 4xx/500 + {@code {"ok":false,"error":"..."}}，绝不返回 HTML，
 *       否则调用方没法用 jq 解析。</li>
 * </ul>
 *
 * <p>署名：徐某。</p>
 */
public class ProbeServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：返回 JSON。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 整个流程用 try/catch 包住，保证异常也输出 JSON。
        try {
            // 媒体 ID（优先）。
            String id = param(req, "id", "");
            // 直接路径（次选，方便命令行探测任意白名单文件）。
            String path = param(req, "path", "");
            // 列数参数，默认 300。
            int columns = XuMouAsciiEngine.clampColumns(intParam(req, "columns", 300));
            // 媒体信息对象。
            MediaInfo info;
            // 实际文件路径（用于回显）。
            String realPath;
            // 有 ID 就按 ID 查（已缓存的探测结果，快）。
            if (!id.isEmpty()) {
                // 取记录，找不到抛安全异常。
                MediaRegistry.Entry entry = requireMedia(id);
                // 用登记的探测结果。
                info = entry.getInfo();
                // 回显真实路径。
                realPath = entry.getPath();
            } else if (!path.isEmpty()) {
                // 直接路径：先过白名单（相对路径按项目根解析）。
                String resolved = path;
                // 判断绝对路径。
                boolean absolute = path.matches("^[A-Za-z]:[\\\\/].*") || path.startsWith("/") || path.startsWith("\\\\");
                // 相对路径拼项目根。
                if (!absolute) {
                    // 拼接绝对路径。
                    resolved = new java.io.File(com.xumou.xuascii.Config.get().getProjectRoot(), path).getAbsolutePath();
                }
                // 校验并登记（顺带缓存探测结果）。
                MediaRegistry.Entry entry = MediaRegistry.get().registerPath(resolved);
                // 使用探测结果。
                info = entry.getInfo();
                // 回显路径。
                realPath = entry.getPath();
            } else {
                // 两个参数都没有，属于调用方错误。
                jsonError(resp, 400, "缺少参数 id 或 path");
                // 结束。
                return;
            }
            // 计算字符行数。
            int rows = info.rowsFor(columns);
            // 组装返回体。
            Map<String, Object> out = Json.obj(
                    "ok", info.getWidth() > 0 && info.getHeight() > 0,
                    "error", info.getError(),
                    "path", realPath,
                    "width", info.getWidth(),
                    "height", info.getHeight(),
                    "duration", Math.round(info.getDuration() * 1000.0) / 1000.0,
                    "durationText", info.getDurationText(),
                    "hasAudio", info.isHasAudio(),
                    "columns", columns,
                    "rows", rows,
                    "cellW", XuMouAsciiEngine.CELL_W,
                    "cellH", XuMouAsciiEngine.CELL_H,
                    "outWidth", columns * XuMouAsciiEngine.CELL_W,
                    "outHeight", rows * XuMouAsciiEngine.CELL_H,
                    "ffmpeg", FfmpegTools.findFfmpeg(),
                    "ffprobe", FfmpegTools.findFfprobe());
            // 探测失败用 422（语义：请求本身合法但文件不可用），便于脚本区分。
            if (info.getWidth() <= 0 || info.getHeight() <= 0) {
                // 状态码。
                resp.setStatus(422);
            }
            // 输出 JSON。
            json(resp, out);
        } catch (SecurityException e) {
            // 白名单/ID 问题 → 403。
            jsonError(resp, 403, e.getMessage());
        } catch (Exception e) {
            // 其它异常 → 500，并把原因带出去。
            jsonError(resp, 500, "探测失败：" + e.getMessage());
        }
    }

    /**
     * 处理 POST：与 GET 等价（方便表单调试）。
     */
    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 复用 GET 逻辑。
        doGet(req, resp);
    }
}
