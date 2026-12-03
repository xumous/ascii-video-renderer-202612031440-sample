package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.FfmpegTools;
import com.xumou.xuascii.MediaProbe;
import com.xumou.xuascii.MediaRegistry;

/**
 * 首页控制器：映射 "/"，代表 MVC 里的 C（控制器），视图是 {@code /index.jsp}。
 *
 * <p>首页负责三件事：</p>
 * <ol>
 *   <li>展示“上传视频 / 本地路径打开”两个入口；</li>
 *   <li>展示最近打开的媒体列表（点一下就能跳到播放页）；</li>
 *   <li>展示 ffmpeg 探测状态，缺失时直接告诉用户怎么放。</li>
 * </ol>
 *
 * <p>署名：徐某。</p>
 */
public class IndexServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：渲染首页。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 公共数据（版本、目录、列数范围）。
        common(req);
        // 最近打开的媒体，视图里循环渲染成卡片。
        req.setAttribute("recent", MediaRegistry.get().recent());
        // ffmpeg 状态文本（含路径与版本），首页底部提示用。
        req.setAttribute("ffmpegStatus", FfmpegTools.ffmpegStatus());
        // ffprobe 状态（缺失时提示会用 ffmpeg -i 兜底）。
        req.setAttribute("ffprobeLine", MediaProbe.toolStatus().get(1));
        // 把默认列数传给滑块，保证前后端默认值一致。
        req.setAttribute("defaultColumns", 300);
        // 把默认帧率传给滑块。
        req.setAttribute("defaultFps", 24);
        // 转发到视图（地址栏仍是 /）。
        forward(req, resp, "/index.jsp");
    }

    /**
     * 处理 POST：首页表单没有 POST 语义，统一转到 GET。
     */
    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 303 让浏览器用 GET 重新请求，避免刷新时重复提交。
        resp.sendRedirect(req.getContextPath() + "/");
    }
}
