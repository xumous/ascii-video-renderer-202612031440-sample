// 徐某 ASCII 视频工坊 · JavaEE 版控制器（Servlet）
// 一个 Servlet 承担 REST 接口：探测、帧流、单帧、文本、音频、上传、导出任务。
// 视图由 HomeServlet 渲染模板；模型为 AppInfo/MediaInfo；控制器即本类，符合 MVC。
package xyx.web;

import xyx.core.XuEngine;

import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import javax.imageio.ImageIO;

import jakarta.servlet.*;
import jakarta.servlet.http.*;

import java.awt.image.BufferedImage;

/**
 * 接口控制器。
 */
public class ApiServlet extends HttpServlet {
    public static final Map<String, Job> JOBS = new ConcurrentHashMap<>(); // 任务表

    static String esc(String s) {
        return s == null ? "" : s.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n").replace("\r", "");
    } // 转义

    static void json(HttpServletResponse resp, int code, String body) throws IOException { // 输出 JSON
        resp.setStatus(code); // 状态
        resp.setContentType("application/json; charset=utf-8"); // 类型
        resp.setHeader("Cache-Control", "no-store"); // 不缓存
        resp.getWriter().write(body); // 写入
    }

    static String q(HttpServletRequest req, String name, String def) { // 取参数
        String v = req.getParameter(name); // 读取
        return v == null || v.isEmpty() ? def : v; // 默认
    }

    static String stripExt(String n) {
        int i = n.lastIndexOf('.');
        return i > 0 ? n.substring(0, i) : n;
    } // 去扩展

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException { // GET
        String p = req.getPathInfo() == null ? "" : req.getPathInfo(); // 路径
        try { // 统一异常
            if (p.equals("/health")) { // 健康检查
                json(resp, 200, "{\"ok\":true,\"version\":\"1.0\",\"sign\":\"徐某\",\"ffmpeg\":\"" + esc(XuEngine.findFfmpeg()) + "\"}"); // 返回
            } else if (p.equals("/probe")) { // 探测
                XuEngine.MediaInfo i = XuEngine.probe(q(req, "path", "")); // 读取
                json(resp, 200, "{\"width\":" + i.width + ",\"height\":" + i.height + ",\"duration\":" + i.duration + ",\"hasAudio\":" + i.hasAudio + ",\"error\":\"" + esc(i.error) + "\"}"); // 返回
            } else if (p.equals("/stream")) { // 帧流
                stream(req, resp); // 处理
            } else if (p.equals("/frame")) { // 单帧
                frame(req, resp); // 处理
            } else if (p.equals("/text")) { // 文本
                text(req, resp); // 处理
            } else if (p.equals("/audio")) { // 音频
                audio(req, resp); // 处理
            } else if (p.startsWith("/export/")) { // 任务状态
                Job j = JOBS.get(p.substring(8)); // 取任务
                if (j == null) json(resp, 404, "{\"error\":\"任务不存在\"}");
                else json(resp, 200, j.toJson()); // 返回
            } else { // 未知
                json(resp, 404, "{\"error\":\"未知接口\"}"); // 404
            }
        } catch (Exception e) {
            json(resp, 500, "{\"error\":\"" + esc(String.valueOf(e.getMessage())) + "\"}");
        } // 失败
    }

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws IOException { // POST
        String p = req.getPathInfo() == null ? "" : req.getPathInfo(); // 路径
        try { // 统一异常
            if (p.equals("/upload")) { // 上传
                String name = q(req, "name", "video.mp4").replaceAll("[\\\\/:*?\"<>|]", "_"); // 清洗
                Path dir = Paths.get(System.getProperty("xyx.uploads", System.getProperty("catalina.base") + "/uploads")); // 目录
                Files.createDirectories(dir); // 建目录
                Path dest = dir.resolve(System.currentTimeMillis() + "-" + name); // 目标
                try (InputStream in = req.getInputStream()) {
                    Files.copy(in, dest, StandardCopyOption.REPLACE_EXISTING);
                } // 落盘
                json(resp, 200, "{\"path\":\"" + esc(dest.toString().replace("\\", "/")) + "\",\"name\":\"" + esc(name) + "\"}"); // 返回
            } else if (p.equals("/export")) { // 导出
                String id = Long.toString(System.nanoTime(), 36); // 任务 id
                Job job = new Job();
                JOBS.put(id, job); // 登记
                XuEngine.Config cfg = new XuEngine.Config(); // 配置
                cfg.input = q(req, "path", ""); // 输入
                cfg.output = q(req, "output", ""); // 输出
                if (cfg.output.isEmpty()) { // 默认输出
                    File f = new File(cfg.input); // 源
                    cfg.output = new File(f.getParent(), stripExt(f.getName()) + "_ascii.mp4").getAbsolutePath(); // 同目录
                }
                cfg.columns = Integer.parseInt(q(req, "cols", "300")); // 列
                cfg.fps = Integer.parseInt(q(req, "fps", "24")); // 帧率
                cfg.encoder = q(req, "encoder", "auto"); // 编码器
                cfg.hevc = "1".equals(q(req, "hevc", "0")); // HEVC
                cfg.quality = Integer.parseInt(q(req, "quality", "1")); // 质量
                cfg.fill = !"0".equals(q(req, "fill", "1")); // 背景
                cfg.mkv = "1".equals(q(req, "mkv", "0")); // 封装
                cfg.audio = !"0".equals(q(req, "audio", "1")); // 音频
                cfg.ffmpeg = XuEngine.findFfmpeg(); // 工具
                if (cfg.ffmpeg.isEmpty()) {
                    job.done = true;
                    job.ok = false;
                    job.message = "未找到 ffmpeg";
                    json(resp, 500, job.toJson());
                    return;
                } // 无工具
                new Thread(() -> { // 后台导出
                    Object[] r = XuEngine.export(cfg, (cur, total, msg) -> {
                        job.progress = cur;
                        job.total = total;
                        job.message = msg;
                    }, job.cancel); // 执行
                    job.done = true;
                    job.ok = (Boolean) r[0];
                    job.message = (String) r[1];
                    job.frames = (Integer) r[2]; // 结果
                    if (job.ok) {
                        int a = job.message.indexOf("：");
                        int b = job.message.indexOf("（");
                        job.output = a >= 0 && b > a ? job.message.substring(a + 1, b) : cfg.output;
                    } // 解析输出
                }, "xyx-export").start(); // 启动
                json(resp, 200, "{\"id\":\"" + id + "\",\"output\":\"" + esc(cfg.output) + "\"}"); // 立即返回
            } else if (p.startsWith("/cancel/")) { // 取消
                Job j = JOBS.get(p.substring(8));
                if (j != null) j.cancel.set(true); // 置位
                json(resp, 200, "{\"ok\":true}"); // 返回
            } else { // 未知
                json(resp, 404, "{\"error\":\"未知接口\"}"); // 404
            }
        } catch (Exception e) {
            json(resp, 500, "{\"error\":\"" + esc(String.valueOf(e.getMessage())) + "\"}");
        } // 失败
    }

    /**
     * 帧流：4 字节大端长度 + PNG。
     */
    void stream(HttpServletRequest req, HttpServletResponse resp) throws IOException { // 帧流
        String file = q(req, "path", ""); // 文件
        if (!new File(file).isFile()) {
            json(resp, 400, "{\"error\":\"文件不存在\"}");
            return;
        } // 校验
        int cols = Math.max(XuEngine.MIN_COLS, Math.min(XuEngine.MAX_COLS, Integer.parseInt(q(req, "cols", "300")))); // 列
        int fps = Math.max(XuEngine.MIN_FPS, Math.min(XuEngine.MAX_FPS, Integer.parseInt(q(req, "fps", "24")))); // 帧率
        boolean fill = !"0".equals(q(req, "fill", "1")); // 背景
        double t = Double.parseDouble(q(req, "t", "0")); // 起点
        XuEngine.MediaInfo info = XuEngine.probe(file); // 探测
        if (info.width <= 0) {
            json(resp, 400, "{\"error\":\"无法读取视频\"}");
            return;
        } // 失败
        int rows = XuEngine.cellRows(info.width, info.height, cols); // 行
        resp.setContentType("application/octet-stream"); // 二进制
        resp.setHeader("Cache-Control", "no-store"); // 不缓存
        resp.setHeader("X-Rows", String.valueOf(rows)); // 行数
        resp.setHeader("X-Duration", String.valueOf(info.duration)); // 时长
        String ff = XuEngine.findFfmpeg(); // 工具
        List<String> args = new ArrayList<>(Arrays.asList("-hide_banner", "-nostdin", "-v", "error", "-re")); // 基础
        if (t > 0) {
            args.add("-ss");
            args.add(String.format(Locale.ROOT, "%.3f", t));
        } // 跳转
        args.addAll(Arrays.asList("-i", file, "-map", "0:v:0", "-an", "-vf", "scale=" + cols + ":" + rows + ":flags=bilinear,fps=" + fps, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")); // 解码
        ProcessBuilder pb = new ProcessBuilder();
        pb.command(args);
        pb.command().add(0, ff);
        pb.redirectError(ProcessBuilder.Redirect.DISCARD); // 构建
        Process proc = pb.start(); // 启动
        int need = cols * rows * 3; // 帧字节
        byte[] buf = new byte[need]; // 缓冲
        try (InputStream in = proc.getInputStream(); ServletOutputStream out = resp.getOutputStream()) { // 流
            while (true) { // 逐帧
                int got = 0; // 已读
                while (got < need) {
                    int n = in.read(buf, got, need - got);
                    if (n <= 0) break;
                    got += n;
                } // 读满
                if (got < need) break; // 结束
                BufferedImage art = XuEngine.render(buf, cols, rows, fill); // 渲染
                ByteArrayOutputStream png = new ByteArrayOutputStream(); // PNG 缓冲
                ImageIO.write(art, "png", png); // 编码
                byte[] data = png.toByteArray(); // 数据
                out.write(new byte[]{(byte) (data.length >>> 24), (byte) (data.length >>> 16), (byte) (data.length >>> 8), (byte) data.length}); // 长度头
                out.write(data); // 数据
                out.flush(); // 立即发送
            }
        } catch (Exception e) { /* 客户端断开 */ } finally {
            proc.destroyForcibly();
        } // 清理
    }

    /**
     * 单帧 PNG。
     */
    void frame(HttpServletRequest req, HttpServletResponse resp) throws IOException { // 单帧
        String file = q(req, "path", ""); // 文件
        int cols = Math.max(XuEngine.MIN_COLS, Math.min(XuEngine.MAX_COLS, Integer.parseInt(q(req, "cols", "300")))); // 列
        boolean fill = !"0".equals(q(req, "fill", "1")); // 背景
        double t = Double.parseDouble(q(req, "t", "0")); // 时间
        try { // 生成
            XuEngine.MediaInfo info = XuEngine.probe(file); // 探测
            int rows = XuEngine.cellRows(info.width, info.height, cols); // 行
            byte[] rgb = XuEngine.decodeFrame(file, cols, rows, t); // 解码
            BufferedImage art = XuEngine.render(rgb, cols, rows, fill); // 渲染
            resp.setContentType("image/png"); // 类型
            ImageIO.write(art, "png", resp.getOutputStream()); // 输出
        } catch (Exception e) {
            json(resp, 500, "{\"error\":\"" + esc(String.valueOf(e.getMessage())) + "\"}");
        } // 失败
    }

    /**
     * 文本字符画。
     */
    void text(HttpServletRequest req, HttpServletResponse resp) throws IOException { // 文本
        String file = q(req, "path", ""); // 文件
        int cols = Math.max(XuEngine.MIN_COLS, Math.min(XuEngine.MAX_COLS, Integer.parseInt(q(req, "cols", "300")))); // 列
        double t = Double.parseDouble(q(req, "t", "0")); // 时间
        try { // 生成
            XuEngine.MediaInfo info = XuEngine.probe(file); // 探测
            int rows = XuEngine.cellRows(info.width, info.height, cols); // 行
            byte[] rgb = XuEngine.decodeFrame(file, cols, rows, t); // 解码
            resp.setContentType("text/plain; charset=utf-8"); // 类型
            resp.getWriter().write(XuEngine.textArt(rgb, cols, rows)); // 输出
        } catch (Exception e) {
            json(resp, 500, "{\"error\":\"" + esc(String.valueOf(e.getMessage())) + "\"}");
        } // 失败
    }

    /**
     * 音频流（支持 Range）。
     */
    void audio(HttpServletRequest req, HttpServletResponse resp) throws IOException { // 音频
        File f = new File(q(req, "path", "")); // 文件
        if (!f.isFile()) {
            json(resp, 404, "{\"error\":\"文件不存在\"}");
            return;
        } // 校验
        long len = f.length(); // 长度
        String range = req.getHeader("Range"); // 范围
        long start = 0, end = len - 1; // 默认
        if (range != null && range.startsWith("bytes=")) { // 解析
            String[] parts = range.substring(6).split("-"); // 拆分
            if (!parts[0].isEmpty()) start = Long.parseLong(parts[0]); // 起点
            if (parts.length > 1 && !parts[1].isEmpty()) end = Long.parseLong(parts[1]); // 终点
        }
        end = Math.min(end, len - 1); // 夹紧
        long count = end - start + 1; // 数量
        resp.setContentType("application/octet-stream"); // 类型
        resp.setHeader("Accept-Ranges", "bytes"); // 支持范围
        if (range != null) {
            resp.setStatus(206);
            resp.setHeader("Content-Range", "bytes " + start + "-" + end + "/" + len);
        } // 206
        resp.setContentLengthLong(count); // 长度
        try (RandomAccessFile raf = new RandomAccessFile(f, "r"); OutputStream out = resp.getOutputStream()) { // 读
            raf.seek(start); // 定位
            byte[] buf = new byte[65536];
            long left = count; // 缓冲
            while (left > 0) {
                int n = raf.read(buf, 0, (int) Math.min(buf.length, left));
                if (n <= 0) break;
                out.write(buf, 0, n);
                left -= n;
            } // 拷贝
        }
    }

    /**
     * 导出任务：进度、结果、取消标志。
     */
    public static class Job {
        public final java.util.concurrent.atomic.AtomicBoolean cancel = new java.util.concurrent.atomic.AtomicBoolean(false); // 取消
        public volatile int progress, total = 1; // 进度
        public volatile String message = "准备导出"; // 文本
        public volatile boolean done, ok; // 状态
        public volatile int frames; // 帧数
        public volatile String output = ""; // 输出

        public String toJson() { // 序列化
            return "{\"progress\":" + progress + ",\"total\":" + total + ",\"message\":\"" + esc(message) + "\",\"done\":" + done + ",\"ok\":" + ok + ",\"frames\":" + frames + ",\"output\":\"" + esc(output) + "\"}"; // JSON
        }
    }
}
