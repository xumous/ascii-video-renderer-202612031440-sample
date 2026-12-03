package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.MediaRegistry;

/**
 * 打开本地路径控制器：用户在输入框里填项目内的媒体路径（例如
 * {@code 测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4}），由本控制器校验后打开。
 *
 * <p>为什么要单独一个入口：网页版无法直接读客户端本地文件，但本项目是“本机运行的自用工具”，
 * 允许服务端直接打开项目目录内的文件，省去上传几十 GB 视频的时间。
 * 所有路径都要经过 {@link com.xumou.xuascii.PathGuard} 的白名单校验。</p>
 *
 * <p>署名：徐某。</p>
 */
public class OpenServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 POST：校验路径 → 登记 → 跳播放页。
     */
    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 取用户输入的路径；兼容参数名 path 与 file。
        String path = param(req, "path", param(req, "file", ""));
        // 空路径说明用户没填。
        if (path.isEmpty()) {
            // 转发回首页并给出提示，而不是让用户面对一个空白错误页。
            common(req);
            // 提示文案。
            req.setAttribute("formError", "请填写视频路径（可填写项目内的相对路径）");
            // 首页需要的数据也要补上，否则 JSP 渲染会缺字段。
            req.setAttribute("recent", MediaRegistry.get().recent());
            // ffmpeg 状态。
            req.setAttribute("ffmpegStatus", com.xumou.xuascii.FfmpegTools.ffmpegStatus());
            // 默认列数。
            req.setAttribute("defaultColumns", 300);
            // 默认帧率。
            req.setAttribute("defaultFps", 24);
            // 回到首页表单。
            forward(req, resp, "/index.jsp");
            // 结束。
            return;
        }
        // 相对路径按项目根目录解析（页面上的提示就是这么写的）。
        String resolved = path;
        // 判断是否绝对路径：Windows 盘符或 Unix 斜杠开头。
        boolean absolute = path.matches("^[A-Za-z]:[\\\\/].*") || path.startsWith("/") || path.startsWith("\\\\");
        // 相对路径拼到项目根目录下。
        if (!absolute) {
            // 用 File 拼接能正确处理分隔符。
            resolved = new java.io.File(com.xumou.xuascii.Config.get().getProjectRoot(), path).getAbsolutePath();
        }
        // 统一错误处理：白名单拦截等异常由 fail() 转成错误页。
        try {
            // 校验 + 登记（PathGuard 会拒绝越权路径与非媒体文件）。
            MediaRegistry.Entry entry = MediaRegistry.get().registerPath(resolved);
            // 跳转到播放页。
            resp.sendRedirect(req.getContextPath() + "/player?id=" + entry.getId());
        } catch (SecurityException e) {
            // 路径非法：回到首页并显示原因（比 403 页面更友好）。
            common(req);
            // 错误提示。
            req.setAttribute("formError", e.getMessage());
            // 最近列表。
            req.setAttribute("recent", MediaRegistry.get().recent());
            // ffmpeg 状态。
            req.setAttribute("ffmpegStatus", com.xumou.xuascii.FfmpegTools.ffmpegStatus());
            // 默认列数。
            req.setAttribute("defaultColumns", 300);
            // 默认帧率。
            req.setAttribute("defaultFps", 24);
            // 回首页。
            forward(req, resp, "/index.jsp");
        }
    }

    /**
     * 处理 GET：直接打开也允许（方便 curl 与书签），转成 POST 语义处理。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 复用 POST 逻辑。
        doPost(req, resp);
    }
}
