package com.xumou.xuascii.web;

import java.io.File;
import java.io.IOException;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import javax.servlet.RequestDispatcher;
import javax.servlet.ServletException;
import javax.servlet.http.HttpServlet;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

import com.xumou.xuascii.Config;
import com.xumou.xuascii.ExportJob;
import com.xumou.xuascii.ExportService;
import com.xumou.xuascii.Json;
import com.xumou.xuascii.MediaRegistry;
import com.xumou.xuascii.XuMouAsciiEngine;

/**
 * 控制器基类：集中处理“参数解析、JSON 响应、视图转发、错误页”这些每个 Servlet 都要做的事。
 *
 * <p>MVC 里控制器只做三件事：<b>取参数</b>、<b>调用 Service/DAO</b>、<b>选择视图</b>。
 * 把公共部分收进基类，子类就只剩业务逻辑，代码量能少一半。</p>
 *
 * <p>知识点：{@code HttpServlet} 是 Servlet 规范提供的基类，Tomcat 负责单实例多线程调用，
 * 因此 Servlet 里<b>不能</b>放可变实例字段（所有请求共享同一个 Servlet 对象）。</p>
 *
 * <p>署名：徐某。</p>
 */
public abstract class BaseServlet extends HttpServlet {

    /**
     * 序列化版本号（HttpServlet 实现了 Serializable）。
     */
    private static final long serialVersionUID = 20261202L;

    /**
     * 取字符串参数；缺失或空白时返回默认值。
     */
    protected String param(HttpServletRequest req, String name, String def) {
        // getParameter 可能返回 null。
        String v = req.getParameter(name);
        // 空白（含全空格）一律当缺失处理，避免前端传空框时把默认值覆盖成空。
        if (v == null || v.trim().isEmpty()) {
            // 返回默认值。
            return def;
        }
        // 去掉首尾空白后返回。
        return v.trim();
    }

    /**
     * 取整数参数：解析失败时返回默认值，绝不抛异常打断页面。
     */
    protected int intParam(HttpServletRequest req, String name, int def) {
        // 先取字符串。
        String v = param(req, name, null);
        // 缺失用默认值。
        if (v == null) {
            return def;
        }
        // 解析失败也要容错（用户可能手改 URL）。
        try {
            // 标准十进制解析。
            return Integer.parseInt(v);
        } catch (NumberFormatException e) {
            // 返回默认值。
            return def;
        }
    }

    /**
     * 取 double 参数（时间点、时长等）。
     */
    protected double doubleParam(HttpServletRequest req, String name, double def) {
        // 取字符串。
        String v = param(req, name, null);
        // 缺失返回默认值。
        if (v == null) {
            return def;
        }
        // 容错解析。
        try {
            // 解析。
            return Double.parseDouble(v);
        } catch (NumberFormatException e) {
            // 失败用默认值。
            return def;
        }
    }

    /**
     * 取布尔参数：1/true/on/yes 都算真，其余算假。
     */
    protected boolean boolParam(HttpServletRequest req, String name, boolean def) {
        // 取字符串。
        String v = param(req, name, null);
        // 缺失时用默认值（注意：复选框“未勾选”时会传 "0"，这里必须区分缺失与空）。
        if (v == null) {
            return def;
        }
        // 统一小写比较。
        String s = v.toLowerCase();
        // 四种真值写法。
        return "1".equals(s) || "true".equals(s) || "on".equals(s) || "yes".equals(s);
    }

    /**
     * 直接输出 JSON；前端 fetch 的接口统一走这里。
     */
    protected void json(HttpServletResponse resp, Map<String, Object> data) throws IOException {
        // 内容类型必须带 charset，否则中文会乱码。
        resp.setContentType("application/json; charset=UTF-8");
        // 禁止缓存：进度接口每次都要最新值。
        resp.setHeader("Cache-Control", "no-store");
        // 序列化并写出。
        resp.getWriter().write(Json.value(data));
    }

    /**
     * 输出 JSON 错误对象；HTTP 状态码用 400/500 便于前端区分。
     */
    protected void jsonError(HttpServletResponse resp, int status, String message) throws IOException {
        // 设置状态码。
        resp.setStatus(status);
        // 统一结构的错误体。
        json(resp, Json.obj("ok", false, "error", message));
    }

    /**
     * 转发到 JSP 视图（控制器不直接写 HTML，保持 MVC 分层）。
     */
    protected void forward(HttpServletRequest req, HttpServletResponse resp, String jsp)
            throws ServletException, IOException {
        // 取转发器；路径以 / 开头表示相对 Web 应用根。
        RequestDispatcher rd = req.getRequestDispatcher(jsp);
        // 转发（URL 不变，浏览器地址栏保持控制器地址）。
        rd.forward(req, resp);
    }

    /**
     * 把公共数据塞进 request：版本名、列数范围、ffmpeg 状态等，所有页面都要用。
     */
    protected void common(HttpServletRequest req) {
        // 版本名，页面标题用。
        req.setAttribute("versionName", XuMouAsciiEngine.styleName());
        // 版本详情，关于页用。
        req.setAttribute("versionDetail", XuMouAsciiEngine.styleDetail());
        // 字符格尺寸。
        req.setAttribute("cellW", XuMouAsciiEngine.CELL_W);
        // 字符格高度。
        req.setAttribute("cellH", XuMouAsciiEngine.CELL_H);
        // 列数下限。
        req.setAttribute("minColumns", XuMouAsciiEngine.MIN_COLUMNS);
        // 列数上限。
        req.setAttribute("maxColumns", XuMouAsciiEngine.MAX_COLUMNS);
        // 项目根目录（页面上显示“输出目录在这里”）。
        req.setAttribute("projectRoot", Config.get().getProjectRoot().getAbsolutePath());
        // 输出目录。
        req.setAttribute("outputDir", Config.get().getOutputDir().getAbsolutePath());
        // 站点上下文路径，JSP 里拼链接用。
        req.setAttribute("ctx", req.getContextPath());
    }

    /**
     * 统一错误处理：把异常转成错误页，而不是让 Tomcat 吐一大段堆栈给用户。
     *
     * <p>特别注意：{@code SecurityException}（白名单拦截）用 403，其余用 500，
     * 这样前端与 curl 都能从状态码立刻看出是“被拒绝”还是“服务器出错”。</p>
     */
    protected void fail(HttpServletRequest req, HttpServletResponse resp, Throwable e)
            throws ServletException, IOException {
        // 安全异常：路径越权。
        boolean security = e instanceof SecurityException;
        // 记录日志（Tomcat 的 logs/localhost.*.log），方便运维排查。
        log("请求处理失败：" + req.getRequestURI() + " → " + e, e);
        // 响应状态码。
        resp.setStatus(security ? HttpServletResponse.SC_FORBIDDEN : HttpServletResponse.SC_INTERNAL_SERVER_ERROR);
        // 公共数据。
        common(req);
        // 错误标题。
        req.setAttribute("errorTitle", security ? "拒绝访问（安全白名单）" : "服务器内部错误");
        // 错误详情：安全异常只给消息（不含堆栈，避免泄漏内部结构）。
        req.setAttribute("errorMessage", e.getMessage() == null ? e.toString() : e.getMessage());
        // 是否显示堆栈（只在非安全异常时显示，便于本机调试）。
        req.setAttribute("errorStack", security ? "" : stack(e));
        // 转发到错误页。
        forward(req, resp, "/WEB-INF/views/error.jsp");
    }

    /**
     * 把异常堆栈转成文本，最多 20 层，避免页面被刷爆。
     */
    private String stack(Throwable e) {
        // 用 StringBuilder 拼接。
        StringBuilder sb = new StringBuilder();
        // 当前异常。
        Throwable t = e;
        // 层数计数。
        int depth = 0;
        // 逐层展开 cause。
        while (t != null && depth < 20) {
            // 异常类型与消息。
            sb.append(t.getClass().getName()).append(": ").append(t.getMessage()).append('\n');
            // 前 12 行栈帧足够定位。
            StackTraceElement[] st = t.getStackTrace();
            // 限制行数。
            for (int i = 0; i < Math.min(12, st.length); i++) {
                // 每条栈帧一行。
                sb.append("    at ").append(st[i]).append('\n');
            }
            // 进入下一层 cause。
            t = t.getCause();
            // 层数递增。
            depth++;
        }
        // 返回文本。
        return sb.toString();
    }

    /**
     * 按 ID 取媒体记录，取不到直接抛安全异常（控制器里统一由 fail() 转 403 页面）。
     */
    protected MediaRegistry.Entry requireMedia(String id) {
        // 查表。
        MediaRegistry.Entry e = MediaRegistry.get().find(id);
        // 没有记录说明 ID 伪造或已过期。
        if (e == null) {
            // 抛出明确原因。
            throw new SecurityException("媒体 ID 无效或已过期（请重新打开视频）");
        }
        // 返回记录。
        return e;
    }

    /**
     * 按 ID 取导出任务。
     */
    protected ExportJob requireJob(String id) {
        // 查表。
        ExportJob job = ExportService.get().get(id);
        // 没有任务直接拒绝。
        if (job == null) {
            // 抛出原因。
            throw new SecurityException("导出任务不存在或已过期");
        }
        // 返回任务。
        return job;
    }

    /**
     * 生成 Content-Disposition 头，兼容中文文件名（RFC 5987 的 filename* 形式）。
     */
    protected String contentDisposition(String fileName) {
        // 先做 UTF-8 百分号编码。
        String enc = URLEncoder.encode(fileName, StandardCharsets.UTF_8).replace("+", "%20");
        // 同时给普通 filename（ASCII 退化）与 filename*（标准写法）。
        return "attachment; filename=\"" + asciiFallback(fileName) + "\"; filename*=UTF-8''" + enc;
    }

    /**
     * 把中文文件名退化成纯 ASCII，供老浏览器使用。
     */
    private String asciiFallback(String name) {
        // 逐个字符判断，非 ASCII 一律换成下划线。
        StringBuilder sb = new StringBuilder();
        // 遍历字符。
        for (int i = 0; i < name.length(); i++) {
            // 取字符。
            char c = name.charAt(i);
            // ASCII 范围保留。
            if (c < 128 && c != '"' && c != '\\') {
                // 追加原字符。
                sb.append(c);
            } else {
                // 替换成下划线。
                sb.append('_');
            }
        }
        // 空名字兜底。
        return sb.length() == 0 ? "download.bin" : sb.toString();
    }

    /**
     * 把 File 写到响应的公共逻辑（下载、PNG 输出都用）。
     */
    protected void writeFile(HttpServletResponse resp, File f, String contentType) throws IOException {
        // 设置类型。
        resp.setContentType(contentType);
        // 长度已知，浏览器能显示进度。
        resp.setContentLengthLong(f.length());
        // 用 try-with-resources 复制字节流。
        try (java.io.InputStream in = new java.io.FileInputStream(f)) {
            // 8KB 缓冲。
            byte[] buf = new byte[8192];
            // 读到的字节数。
            int n;
            // 循环复制。
            while ((n = in.read(buf)) > 0) {
                // 写出。
                resp.getOutputStream().write(buf, 0, n);
            }
        }
        // 冲刷缓冲区。
        resp.getOutputStream().flush();
    }
}
