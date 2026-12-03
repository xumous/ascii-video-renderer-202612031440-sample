package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.MediaProbe;
import com.xumou.xuascii.XuMouAtlas;
import com.xumou.xuascii.XuMouAsciiEngine;

/**
 * 关于页控制器：展示版本说明、图集信息、ffmpeg 路径与算法要点。
 *
 * <p>“关于”在原版是弹窗，网页版做成独立页面（{@code /about}），
 * 这样可以被收藏、被截图，也方便验证脚本检查版本号。</p>
 *
 * <p>署名：徐某。</p>
 */
public class AboutServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：渲染关于页。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 公共数据。
        common(req);
        // 版本名。
        req.setAttribute("versionName", XuMouAsciiEngine.styleName());
        // 版本详情（多行文本）。
        req.setAttribute("versionDetail", XuMouAsciiEngine.styleDetail());
        // 图集字符顺序，关于页会展示 95 个字符（从淡到浓）。
        req.setAttribute("atlasOrder", XuMouAtlas.get().orderString());
        // 图集字节数（校验用：必须是 3391）。
        req.setAttribute("atlasBytes", XuMouAtlas.MASK_BYTES + XuMouAtlas.GLYPH_COUNT + 256);
        // ffmpeg 状态。
        req.setAttribute("ffmpegStatus", com.xumou.xuascii.FfmpegTools.ffmpegStatus());
        // ffmpeg / ffprobe 路径明细。
        req.setAttribute("toolStatus", MediaProbe.toolStatus());
        // Java 版本（排查环境问题很有用）。
        req.setAttribute("javaVersion", System.getProperty("java.version"));
        // 容器版本（Tomcat）。
        req.setAttribute("serverInfo", getServletContext().getServerInfo());
        // 转发到视图。
        forward(req, resp, "/about.jsp");
    }
}
