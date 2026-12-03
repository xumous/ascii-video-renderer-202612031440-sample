package com.xumou.xuascii.web;

import java.awt.image.BufferedImage;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import javax.imageio.ImageIO;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.FfmpegTools;
import com.xumou.xuascii.MediaInfo;
import com.xumou.xuascii.MediaRegistry;
import com.xumou.xuascii.XuMouAsciiEngine;

/**
 * 字符画 PNG 控制器：{@code GET /frame.png?id=xxx&t=3.5&columns=300&fill=1}
 * 返回服务端渲染的字符画 PNG。
 *
 * <p>为什么还要服务端渲染（前端 Canvas 已经能画）：</p>
 * <ol>
 *   <li>“保存 PNG”需要一张干净的原始分辨率图片，Canvas 的 toDataURL 会受设备像素比影响；</li>
 *   <li>服务端渲染用的是 {@link XuMouAsciiEngine}，这保证 Java 实现与图集完全一致；</li>
 *   <li>验证脚本可以直接 curl 这个接口拿到图片，做像素级对比。</li>
 * </ol>
 *
 * <p>署名：徐某。</p>
 */
public class FrameServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：生成并输出 PNG。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一异常处理。
        try {
            // 媒体 ID。
            String id = param(req, "id", "");
            // 取帧时间点（秒）。
            double t = doubleParam(req, "t", 0);
            // 列数（钳制到 10~800）。
            int columns = XuMouAsciiEngine.clampColumns(intParam(req, "columns", 300));
            // 背景填充开关，默认开（与原版一致）。
            boolean fill = boolParam(req, "fill", true);
            // 媒体记录。
            MediaRegistry.Entry entry = requireMedia(id);
            // 媒体信息。
            MediaInfo info = entry.getInfo();
            // 宽高无效无法渲染。
            if (info.getWidth() <= 0 || info.getHeight() <= 0) {
                // 400 说明请求的媒体不可渲染。
                resp.sendError(HttpServletResponse.SC_BAD_REQUEST, "媒体信息无效：" + info.getError());
                // 结束。
                return;
            }
            // 字符行数，按宽高比换算。
            int rows = info.rowsFor(columns);
            // 渲染引擎单例。
            XuMouAsciiEngine engine = XuMouAsciiEngine.get();
            // 渲染结果。
            BufferedImage img;
            // 图片文件直接解码，视频走 ffmpeg 抽帧。
            if (entry.isVideo()) {
                // 抽一帧 rgb24 原始数据（已缩放到 cols×rows）。
                byte[] raw = FfmpegTools.grabFrame(entry.getPath(), t, columns, rows);
                // 抽帧失败（时间点越界/文件损坏）。
                if (raw.length == 0) {
                    // 500 并给出原因。
                    resp.sendError(HttpServletResponse.SC_INTERNAL_SERVER_ERROR, "抽帧失败（时间点 t=" + t + " 秒）");
                    // 结束。
                    return;
                }
                // 字节流打包成像素数组。
                int[] grid = FfmpegTools.rgbToPixels(raw, columns * rows);
                // 渲染成字符画位图。
                img = engine.renderGrid(grid, columns, rows, fill);
            } else {
                // 图片：用 ImageIO 解码（bmp/png/jpg 等）。
                BufferedImage src = ImageIO.read(entry.getFile());
                // 解码失败。
                if (src == null) {
                    // 415 表示媒体无法解码。
                    resp.sendError(HttpServletResponse.SC_UNSUPPORTED_MEDIA_TYPE, "图片解码失败");
                    // 结束。
                    return;
                }
                // 直接走“缩放 + 渲染”入口，行数由引擎再算一次（与这里一致）。
                img = engine.render(src, columns, fill);
            }
            // 编码成 PNG 字节。
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            // ImageIO 自带 PNG 编码器。
            ImageIO.write(img, "png", bos);
            // 取字节。
            byte[] png = bos.toByteArray();
            // 内容类型。
            resp.setContentType("image/png");
            // 长度。
            resp.setContentLength(png.length);
            // 是否作为附件下载（save=1 时浏览器直接保存）。
            if (boolParam(req, "save", false)) {
                // 文件名用“媒体名_字符画.png”。
                String fileName = entry.getBaseName() + "_ascii.png";
                // 设置下载头（兼容中文名）。
                resp.setHeader("Content-Disposition", contentDisposition(fileName));
            }
            // 写出图片。
            resp.getOutputStream().write(png);
            // 冲刷。
            resp.getOutputStream().flush();
        } catch (SecurityException e) {
            // 越权/ID 无效。
            resp.sendError(HttpServletResponse.SC_FORBIDDEN, e.getMessage());
        } catch (Exception e) {
            // 其它异常交给统一错误页。
            fail(req, resp, e);
        }
    }
}
