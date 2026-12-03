package com.xumou.xuascii.web;

import java.awt.image.BufferedImage;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import javax.imageio.ImageIO;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.FfmpegTools;
import com.xumou.xuascii.MediaInfo;
import com.xumou.xuascii.MediaRegistry;
import com.xumou.xuascii.XuMouAsciiEngine;

/**
 * 字符画 TXT 控制器：{@code GET /api/text?id=xxx&t=2&columns=120}，直接把 TXT 内容返回。
 *
 * <p>两种模式：</p>
 * <ul>
 *   <li>默认 {@code inline=1}：{@code text/plain; charset=UTF-8}，浏览器可预览、脚本可读；</li>
 *   <li>{@code save=1}：加 {@code Content-Disposition: attachment}，点击即下载成文件。</li>
 * </ul>
 *
 * <p>署名：徐某。</p>
 */
public class TextServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：输出字符画文本。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理。
        try {
            // 媒体 ID。
            String id = param(req, "id", "");
            // 取帧时间点。
            double t = doubleParam(req, "t", 0);
            // 列数（钳制）。
            int columns = XuMouAsciiEngine.clampColumns(intParam(req, "columns", 300));
            // 取媒体记录。
            MediaRegistry.Entry entry = requireMedia(id);
            // 媒体信息。
            MediaInfo info = entry.getInfo();
            // 宽高无效就无法生成文本。
            if (info.getWidth() <= 0 || info.getHeight() <= 0) {
                // 400 提示。
                resp.sendError(HttpServletResponse.SC_BAD_REQUEST, "媒体信息无效：" + info.getError());
                // 结束。
                return;
            }
            // 字符行数。
            int rows = info.rowsFor(columns);
            // 渲染引擎。
            XuMouAsciiEngine engine = XuMouAsciiEngine.get();
            // 文本结果。
            String text;
            // 视频走抽帧，图片直接解码。
            if (entry.isVideo()) {
                // 抽帧（已缩放到 cols×rows）。
                byte[] raw = FfmpegTools.grabFrame(entry.getPath(), t, columns, rows);
                // 抽帧失败提示。
                if (raw.length == 0) {
                    // 500 + 原因。
                    resp.sendError(HttpServletResponse.SC_INTERNAL_SERVER_ERROR, "抽帧失败（t=" + t + " 秒）");
                    // 结束。
                    return;
                }
                // 打包像素。
                int[] grid = FfmpegTools.rgbToPixels(raw, columns * rows);
                // 网格直接转文本（不再二次缩放，避免比例错乱）。
                text = engine.textArtGrid(grid, columns, rows);
            } else {
                // 图片解码。
                BufferedImage src = ImageIO.read(entry.getFile());
                // 解码失败。
                if (src == null) {
                    // 415 提示。
                    resp.sendError(HttpServletResponse.SC_UNSUPPORTED_MEDIA_TYPE, "图片解码失败");
                    // 结束。
                    return;
                }
                // 图片直接转文本。
                text = engine.textArt(src, columns);
            }
            // 文本必须显式 UTF-8：字符画里的空格与符号虽然都是 ASCII，
            // 但统一声明编码可以避免某些客户端的默认 latin-1 误判。
            byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
            // 内容类型。
            resp.setContentType("text/plain; charset=UTF-8");
            // 长度。
            resp.setContentLength(bytes.length);
            // 需要下载时加附件头。
            if (boolParam(req, "save", false)) {
                // 文件名：媒体名_字符画.txt。
                String fileName = entry.getBaseName() + "_ascii.txt";
                // 设置下载头。
                resp.setHeader("Content-Disposition", contentDisposition(fileName));
            }
            // 输出文本。
            resp.getOutputStream().write(bytes);
            // 冲刷。
            resp.getOutputStream().flush();
        } catch (SecurityException e) {
            // 越权。
            resp.sendError(HttpServletResponse.SC_FORBIDDEN, e.getMessage());
        } catch (Exception e) {
            // 其它异常。
            fail(req, resp, e);
        }
    }
}
