package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.FfmpegTools;
import com.xumou.xuascii.MediaRegistry;

/**
 * 播放页控制器：把媒体信息交给 {@code /player.jsp}，由视图负责画 Canvas 与控件。
 *
 * <p>控制器只做“取数据 + 计算派生值”，不碰任何像素运算：
 * 渲染算法在 {@code XuMouAsciiEngine}，前端 Canvas 用同一份图集再算一遍，
 * 这样“浏览器里看到的”和“服务端导出的”才会一致。</p>
 *
 * <p>署名：徐某。</p>
 */
public class PlayerServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：渲染播放页。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理：ID 无效时走 403 错误页。
        try {
            // 取媒体 ID。
            String id = param(req, "id", "");
            // 查记录（找不到会抛 SecurityException）。
            MediaRegistry.Entry entry = requireMedia(id);
            // 公共数据。
            common(req);
            // 媒体记录，视图里用 ${entry.name} 等取值。
            req.setAttribute("entry", entry);
            // 默认列数：页面滑块初值。
            int columns = intParam(req, "columns", 300);
            // 钳制到 10~800。
            columns = Math.max(10, Math.min(800, columns));
            // 传给视图。
            req.setAttribute("columns", columns);
            // 默认帧率。
            int fps = intParam(req, "fps", 24);
            // 钳制到 1~60。
            fps = Math.max(1, Math.min(60, fps));
            // 传给视图。
            req.setAttribute("fps", fps);
            // 默认音量 50（与原版一致）。
            req.setAttribute("volume", intParam(req, "volume", 50));
            // 默认开启背景填充（与原版一致）。
            req.setAttribute("fill", boolParam(req, "fill", true));
            // 按列数算出的字符行数，状态栏与画布高度都要用。
            req.setAttribute("rows", entry.getInfo().rowsFor(columns));
            // 输出位图尺寸（列×4、行×8），状态栏显示。
            req.setAttribute("outWidth", columns * 4);
            // 输出高度。
            req.setAttribute("outHeight", entry.getInfo().rowsFor(columns) * 8);
            // ffmpeg 状态（播放不依赖 ffmpeg，但导出要用，页面上提示）。
            req.setAttribute("ffmpegStatus", FfmpegTools.ffmpegStatus());
            // 是否是图片（图片没有时长与播放控制，视图据此隐藏按钮）。
            req.setAttribute("isImage", !entry.isVideo());
            // 转发到播放视图。
            forward(req, resp, "/player.jsp");
        } catch (Exception e) {
            // 任何异常都转成错误页，避免 Tomcat 直接吐堆栈。
            fail(req, resp, e);
        }
    }
}
