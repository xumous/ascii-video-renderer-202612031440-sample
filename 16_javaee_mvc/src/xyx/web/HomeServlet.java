// 徐某 ASCII 视频工坊 · JavaEE 版首页控制器（MVC 的 C 与 V 入口）
// 模型：AppInfo；视图：WEB-INF/views/index.html 模板；控制器：本 Servlet。
package xyx.web;

import java.io.*;
import java.nio.charset.StandardCharsets;

import jakarta.servlet.*;
import jakarta.servlet.http.*;

/**
 * 首页。
 */
public class HomeServlet extends HttpServlet {
    static String readTemplate(ServletContext ctx, String path) throws IOException { // 读模板
        try (InputStream in = ctx.getResourceAsStream(path)) { // 打开
            if (in == null) return "<h1>模板缺失</h1>"; // 缺失
            ByteArrayOutputStream bos = new ByteArrayOutputStream(); // 缓冲
            byte[] buf = new byte[8192];
            int n; // 缓冲
            while ((n = in.read(buf)) > 0) bos.write(buf, 0, n); // 读
            return bos.toString(StandardCharsets.UTF_8.name()); // 转字符串
        }
    }

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException, ServletException { // GET
        AppInfo model = new AppInfo(); // 模型
        req.setAttribute("app", model); // 放入请求
        String html = readTemplate(req.getServletContext(), "/WEB-INF/views/index.html"); // 读取视图模板
        html = html.replace("${title}", model.title).replace("${sign}", model.sign).replace("${version}", model.version); // 渲染
        resp.setContentType("text/html; charset=utf-8"); // 类型
        resp.getWriter().write(html); // 输出
    }

    /**
     * 模型：应用信息。
     */
    public static class AppInfo {
        public final String title = "徐某 ASCII 视频工坊 · JavaEE 版"; // 标题
        public final String sign = "徐某 · 249050433"; // 署名
        public final String version = "1.0"; // 版本
    }
}
