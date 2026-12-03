package com.xumou.xuascii.web;

import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.util.Locale;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.MediaRegistry;

/**
 * 媒体流控制器：把白名单内的视频/图片以 HTTP 方式提供给浏览器 {@code <video>} / {@code <img>}。
 *
 * <p>必须支持 HTTP Range（206 Partial Content），否则：
 * <ul>
 *   <li>Safari/iOS 直接拒绝播放（它强制要求 Range）；</li>
 *   <li>Chrome 拖动进度条会重新下载整个文件；</li>
 *   <li>“停止 → 从头播放”也会卡住。</li>
 * </ul>
 * 所以这里手写 Range 解析：{@code bytes=start-end}，用 {@link RandomAccessFile} 跳到起点读。
 *
 * <p>署名：徐某。</p>
 */
public class MediaServlet extends BaseServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 处理 GET：输出媒体字节流。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 统一错误处理（ID 无效 → 403 页面）。
        try {
            // 取媒体 ID。
            String id = param(req, "id", "");
            // 查记录。
            MediaRegistry.Entry entry = requireMedia(id);
            // 媒体文件。
            File f = entry.getFile();
            // 文件必须存在。
            if (!f.isFile()) {
                // 抛出明确原因。
                throw new SecurityException("媒体文件不存在：" + f.getName());
            }
            // 总字节数。
            long length = f.length();
            // 设置内容类型（按扩展名推断，浏览器据此选择解码器）。
            resp.setContentType(contentType(f.getName()));
            // 声明支持 Range，浏览器看到这个头才会发范围请求。
            resp.setHeader("Accept-Ranges", "bytes");
            // 禁止缓存，避免长视频占满浏览器磁盘缓存。
            resp.setHeader("Cache-Control", "no-store");
            // 取 Range 请求头。
            String range = req.getHeader("Range");
            // 解析范围；null 表示整文件。
            long[] span = parseRange(range, length);
            // 没有 Range 或格式非法：按整文件返回 200。
            if (span == null) {
                // 声明长度。
                resp.setContentLengthLong(length);
                // 200 完整响应。
                resp.setStatus(HttpServletResponse.SC_OK);
                // 从 0 读到末尾。
                copyRange(f, 0, length, resp);
                // 结束。
                return;
            }
            // 起点。
            long start = span[0];
            // 终点（含）。
            long end = span[1];
            // 长度 = 终点 - 起点 + 1。
            long len = end - start + 1;
            // 206 表示“部分内容”。
            resp.setStatus(HttpServletResponse.SC_PARTIAL_CONTENT);
            // Content-Range 头：bytes 起点-终点/总长。
            resp.setHeader("Content-Range", "bytes " + start + "-" + end + "/" + length);
            // 本次响应长度。
            resp.setContentLengthLong(len);
            // 输出该范围字节。
            copyRange(f, start, len, resp);
        } catch (SecurityException e) {
            // 拒绝访问：403 错误页。
            resp.sendError(HttpServletResponse.SC_FORBIDDEN, e.getMessage());
        } catch (Exception e) {
            // 其它异常：500 错误页。
            fail(req, resp, e);
        }
    }

    /**
     * 处理 HEAD：只返回头部，浏览器/下载工具探测大小时会用到。
     */
    @Override
    protected void doHead(HttpServletRequest req, HttpServletResponse resp) throws ServletException, IOException {
        // 复用 GET 的头部逻辑不方便（GET 会写 body），这里单独处理。
        try {
            // 取记录。
            MediaRegistry.Entry entry = requireMedia(param(req, "id", ""));
            // 文件长度。
            long length = entry.getFile().length();
            // 类型。
            resp.setContentType(contentType(entry.getFile().getName()));
            // 长度。
            resp.setContentLengthLong(length);
            // 支持 Range。
            resp.setHeader("Accept-Ranges", "bytes");
        } catch (Exception e) {
            // 出错直接给 403。
            resp.setStatus(HttpServletResponse.SC_FORBIDDEN);
        }
    }

    /**
     * 解析 Range 头，返回 [start, end]；返回 null 表示需要整文件响应。
     */
    private long[] parseRange(String header, long length) {
        // 没有 Range 头或长度非法都返回 null。
        if (header == null || !header.startsWith("bytes=") || length <= 0) {
            return null;
        }
        // 取 "bytes=" 之后的部分。
        String spec = header.substring(6).trim();
        // 只处理单区间（多区间浏览器几乎不用）。
        int comma = spec.indexOf(',');
        // 多个区间时只取第一个。
        if (comma > 0) {
            spec = spec.substring(0, comma).trim();
        }
        // 按 - 切分。
        int dash = spec.indexOf('-');
        // 格式错误返回 null（当整文件处理）。
        if (dash < 0) {
            return null;
        }
        // 起点文本。
        String sStr = spec.substring(0, dash).trim();
        // 终点文本。
        String eStr = spec.substring(dash + 1).trim();
        // 解析结果。
        long start;
        // 解析结果。
        long end;
        try {
            // 空起点表示“最后 N 字节”（bytes=-500）。
            if (sStr.isEmpty()) {
                // N 字节。
                long n = Long.parseLong(eStr);
                // 起点 = 总长 - N（不能小于 0）。
                start = Math.max(0, length - n);
                // 终点就是末尾。
                end = length - 1;
            } else {
                // 正常起点。
                start = Long.parseLong(sStr);
                // 空终点表示“从 start 到文件末尾”。
                end = eStr.isEmpty() ? length - 1 : Long.parseLong(eStr);
            }
        } catch (NumberFormatException e) {
            // 数字非法，按整文件处理。
            return null;
        }
        // 起点越界。
        if (start < 0 || start >= length) {
            return null;
        }
        // 终点越界时截断。
        end = Math.min(end, length - 1);
        // 终点小于起点属于非法范围。
        if (end < start) {
            return null;
        }
        // 返回范围。
        return new long[]{start, end};
    }

    /**
     * 从文件的 offset 处读 length 字节写到响应（用 seek 实现随机访问）。
     */
    private void copyRange(File f, long offset, long length, HttpServletResponse resp) throws IOException {
        // "r" 表示只读随机访问文件。
        try (RandomAccessFile raf = new RandomAccessFile(f, "r")) {
            // 跳到起点（长视频必须 seek，不能顺序读完再丢）。
            raf.seek(offset);
            // 输出流。
            java.io.OutputStream out = resp.getOutputStream();
            // 32KB 缓冲：视频码流较大，缓冲太小会增加系统调用次数。
            byte[] buf = new byte[32768];
            // 剩余字节数。
            long remaining = length;
            // 边读边写。
            while (remaining > 0) {
                // 本次最多读 min(缓冲, 剩余)。
                int want = (int) Math.min(buf.length, remaining);
                // 读。
                int n = raf.read(buf, 0, want);
                // EOF 提前结束（文件被外部截断）。
                if (n <= 0) {
                    // 退出。
                    break;
                }
                // 写。
                out.write(buf, 0, n);
                // 扣减剩余。
                remaining -= n;
            }
            // 冲刷。
            out.flush();
        }
    }

    /**
     * 按扩展名给出 MIME 类型；浏览器靠它选解码器。
     */
    private String contentType(String name) {
        // 小写便于比较。
        String n = name.toLowerCase(Locale.ROOT);
        // 视频类型映射。
        if (n.endsWith(".mp4") || n.endsWith(".m4v")) {
            return "video/mp4";
        }
        // WebM。
        if (n.endsWith(".webm")) {
            return "video/webm";
        }
        // Matroska（Chrome 支持部分编码）。
        if (n.endsWith(".mkv")) {
            return "video/x-matroska";
        }
        // QuickTime。
        if (n.endsWith(".mov")) {
            return "video/quicktime";
        }
        // AVI。
        if (n.endsWith(".avi")) {
            return "video/x-msvideo";
        }
        // 图片类型。
        if (n.endsWith(".png")) {
            return "image/png";
        }
        // JPEG。
        if (n.endsWith(".jpg") || n.endsWith(".jpeg")) {
            return "image/jpeg";
        }
        // BMP。
        if (n.endsWith(".bmp")) {
            return "image/bmp";
        }
        // GIF。
        if (n.endsWith(".gif")) {
            return "image/gif";
        }
        // WEBP。
        if (n.endsWith(".webp")) {
            return "image/webp";
        }
        // 兜底：二进制流，浏览器会当下载处理。
        return "application/octet-stream";
    }
}
