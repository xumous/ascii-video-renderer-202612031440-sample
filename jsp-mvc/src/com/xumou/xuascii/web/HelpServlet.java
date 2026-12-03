package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.MediaProbe;
import com.xumou.xuascii.XuMouAsciiEngine;

/**
 * 帮助页控制器：使用说明、快捷键、常见问题（ffmpeg 缺失、长视频校验、同名不覆盖）。
 *
 * <p>网页版没有桌面版那种弹窗式帮助，所以把“关于”和“帮助”拆成两页：
 * 关于讲版本与算法，帮助讲怎么用、出错怎么办。</p>
 *
 * <p>署名：徐某。</p>
 */
public class HelpServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：渲染帮助页。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 公共数据。
        common(req);
        // 版本详情，帮助页也会复述一遍关键能力。
        req.setAttribute("versionDetail", XuMouAsciiEngine.styleDetail());
        // ffmpeg / ffprobe 状态（帮助页“常见问题”第一项就要用到）。
        req.setAttribute("toolStatus", MediaProbe.toolStatus());
        // ffmpeg 状态一行摘要。
        req.setAttribute("ffmpegStatus", com.xumou.xuascii.FfmpegTools.ffmpegStatus());
        // 默认列数，帮助里提到范围。
        req.setAttribute("defaultColumns", 300);
        // 转发到视图。
        forward(req, resp, "/help.jsp");
    }
}
