package xu.web;

import java.io.IOException;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.nio.file.Path;

import javax.servlet.ServletException;
import javax.servlet.http.HttpServlet;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

/**
 * 媒体文件流（映射 /media），只服务白名单目录内的媒体，支持 HTTP Range。
 * <p>
 * 为什么需要它：网页版的“原视频声音”交给浏览器 <audio> 播放，
 * 浏览器必须能对媒体文件做分段请求（Range）才能拖动进度/边下边播。
 * 这里实现最小可用的 Range 支持：
 * - 无 Range：200 + 完整文件；
 * - 有 Range：206 + Content-Range + 指定区间；
 * - 路径一律经 {@link MediaLibrary#resolve(String)} 校验，杜绝读取任意文件。
 */
public final class MediaServlet extends HttpServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 把文件 [start, end] 区间写到输出流（8KB 缓冲，长视频不占内存）。
     */
    private static void stream(Path file, long start, long end, OutputStream out) throws IOException {
        // RandomAccessFile 支持随机定位，正是 Range 需要的。
        try (RandomAccessFile raf = new RandomAccessFile(file.toFile(), "r")) {
            // 定位到起点。
            raf.seek(start);
            // 剩余字节数。
            long remaining = end - start + 1;
            // 缓冲。
            byte[] buf = new byte[8192];
            // 循环读。
            while (remaining > 0) {
                // 本次最多读缓冲大小与剩余字节的较小值。
                int toRead = (int) Math.min(buf.length, remaining);
                // 读。
                int n = raf.read(buf, 0, toRead);
                // EOF（文件被截断）就结束。
                if (n <= 0) {
                    // 跳出。
                    break;
                }
                // 写出。
                out.write(buf, 0, n);
                // 扣减剩余。
                remaining -= n;
            }
            // 刷新到客户端。
            out.flush();
        }
    }

    /**
     * GET：输出媒体字节。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        try {
            // 白名单解析（越界、非媒体、不存在都会抛 IllegalArgumentException）。
            Path file = MediaLibrary.resolve(req.getParameter("path"));
            // 文件长度。
            long length;
            try {
                // 取大小。
                length = java.nio.file.Files.size(file);
            } catch (IOException e) {
                // 读不到大小按不存在处理。
                resp.sendError(HttpServletResponse.SC_NOT_FOUND, "无法读取文件");
                // 结束。
                return;
            }
            // 文件名为空或长度为 0 时无法提供 Range。
            if (length <= 0) {
                // 404 更合适。
                resp.sendError(HttpServletResponse.SC_NOT_FOUND, "文件为空");
                // 结束。
                return;
            }
            // MIME 类型：Servlet 容器按扩展名识别 mp4/mkv/mp3 等。
            String mime = getServletContext().getMimeType(file.getFileName().toString());
            // 识别不出来时给通用二进制流。
            resp.setContentType(mime == null ? "application/octet-stream" : mime);
            // 告诉浏览器支持分段请求。
            resp.setHeader("Accept-Ranges", "bytes");
            // 媒体内容允许缓存（同一路径内容不变）。
            resp.setHeader("Cache-Control", "private, max-age=60");
            // 解析 Range 头。
            String range = req.getHeader("Range");
            // 无 Range：直接整个文件。
            if (range == null || !range.startsWith("bytes=")) {
                // 200 + 完整长度。
                resp.setStatus(HttpServletResponse.SC_OK);
                // 声明长度。
                resp.setContentLengthLong(length);
                // 输出文件。
                stream(file, 0, length - 1, resp.getOutputStream());
                // 结束。
                return;
            }
            // 只支持单区间（多区间浏览器很少用，且实现复杂）。
            String spec = range.substring("bytes=".length()).split(",")[0].trim();
            // 起点。
            long start;
            // 终点。
            long end;
            // 分隔符位置。
            int dash = spec.indexOf('-');
            // 格式非法时退回整个文件。
            if (dash < 0) {
                // 200 + 完整文件。
                resp.setStatus(HttpServletResponse.SC_OK);
                // 长度。
                resp.setContentLengthLong(length);
                // 输出。
                stream(file, 0, length - 1, resp.getOutputStream());
                // 结束。
                return;
            }
            // 起点文本。
            String startText = spec.substring(0, dash).trim();
            // 终点文本。
            String endText = spec.substring(dash + 1).trim();
            try {
                // "bytes=-500" 表示最后 500 字节。
                if (startText.isEmpty()) {
                    // 后缀长度。
                    long suffix = Long.parseLong(endText);
                    // 起点不能小于 0。
                    start = Math.max(0, length - suffix);
                    // 一直读到文件末尾。
                    end = length - 1;
                } else {
                    // 显式起点。
                    start = Long.parseLong(startText);
                    // 终点缺省表示到文件末尾。
                    end = endText.isEmpty() ? length - 1 : Long.parseLong(endText);
                }
            } catch (NumberFormatException e) {
                // 数字解析失败按非法请求处理。
                resp.sendError(HttpServletResponse.SC_REQUESTED_RANGE_NOT_SATISFIABLE);
                // 结束。
                return;
            }
            // 越界/起止颠倒的 Range 一律 416（HTTP 规范要求）。
            if (start < 0 || start >= length || end < start) {
                // 416 告诉浏览器重新发完整请求。
                resp.setHeader("Content-Range", "bytes */" + length);
                // 发送错误。
                resp.sendError(HttpServletResponse.SC_REQUESTED_RANGE_NOT_SATISFIABLE);
                // 结束。
                return;
            }
            // 终点不能超过文件末尾。
            end = Math.min(end, length - 1);
            // 本次输出字节数。
            long count = end - start + 1;
            // 206 部分内容。
            resp.setStatus(HttpServletResponse.SC_PARTIAL_CONTENT);
            // 声明区间。
            resp.setHeader("Content-Range", "bytes " + start + "-" + end + "/" + length);
            // 声明长度。
            resp.setContentLengthLong(count);
            // 输出该区间。
            stream(file, start, end, resp.getOutputStream());
        } catch (IllegalArgumentException e) {
            // 白名单/路径错误统一 403，避免泄露文件是否存在。
            resp.sendError(HttpServletResponse.SC_FORBIDDEN, e.getMessage());
        }
    }
}
