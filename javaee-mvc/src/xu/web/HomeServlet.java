package xu.web;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import javax.servlet.ServletException;
import javax.servlet.http.HttpServlet;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

/**
 * 首页控制器：读取 web/templates/index.html，用 {@link TemplateEngine} 填充变量后输出。
 * <p>
 * 为什么不用 JSP：本版本的要求是“Servlet + 模板渲染，全项目禁止 .jsp”；
 * 模板只是普通 HTML 文件，用 ${...} 占位，Servlet 负责注入数据，
 * 结构与 MVC 一致，但不依赖 JSP 容器特性（也不需要 JspServlet）。
 */
public final class HomeServlet extends HttpServlet {

    /**
     * 序列化版本号。
     */
    private static final long serialVersionUID = 1L;

    /**
     * 模板在 webapp 内的路径（部署后是 <context>/templates/index.html）。
     */
    private static final String TEMPLATE = "/templates/index.html";

    /**
     * 首页 GET：渲染主界面。
     */
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        // 响应类型与字符集（模板里有中文，必须显式声明 UTF-8）。
        resp.setContentType("text/html;charset=UTF-8");
        // 首页不缓存，改模板/改配置后刷新即可生效。
        resp.setHeader("Cache-Control", "no-store");
        try {
            // 从 webapp 资源里读模板（打成 WAR 后同样有效）。
            String template = readTemplate();
            // 组装渲染数据。
            Map<String, Object> model = buildModel();
            // 渲染。
            String html = TemplateEngine.render(template, model);
            // 输出。
            resp.getWriter().write(html);
        } catch (Exception e) {
            // 模板缺失/渲染异常时返回 500 与可读原因，而不是空白页。
            resp.setStatus(HttpServletResponse.SC_INTERNAL_SERVER_ERROR);
            // 简单文本，方便排错（此处不依赖模板）。
            resp.getWriter().write("首页渲染失败：" + e.getClass().getSimpleName() + " " + e.getMessage());
        }
    }

    /**
     * 读取模板文本（UTF-8）。
     */
    private String readTemplate() throws IOException {
        // getResourceAsStream 以 webapp 根为基准。
        try (InputStream in = getServletContext().getResourceAsStream(TEMPLATE)) {
            // 模板不存在说明打包漏了 templates 目录。
            if (in == null) {
                // 抛出带路径的异常，便于定位。
                throw new IOException("模板不存在：" + TEMPLATE + "（请检查 web/templates 是否已复制到部署目录）");
            }
            // JDK 9+ 的 readAllBytes，模板只有几十 KB。
            return new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    /**
     * 组装首页需要的变量。
     */
    private Map<String, Object> buildModel() {
        // 用 HashMap 存变量，键名与模板 ${...} 一一对应。
        Map<String, Object> model = new HashMap<>();
        // 页面标题（含署名）。
        model.put("title", "徐某 ASCII 字符视频渲染器 · Java EE Servlet 版");
        // 版本名。
        model.put("version", XuMouAsciiEngine.styleName());
        // 版本说明（多行文本，模板用 white-space:pre-line 展示）。
        model.put("detail", XuMouAsciiEngine.styleDetail());
        // 图集 base64：直接内嵌进页面，前端 Canvas 逐格绘制时用，无需再发一个请求。
        model.put("atlasBase64", AtlasData.BASE64);
        // ffmpeg 绝对路径（找不到时为空串）。
        String ffmpeg = FFmpegTools.findFFmpeg();
        // 是否可用，模板据此显示红/绿提示。
        model.put("ffmpegOk", !ffmpeg.isEmpty());
        // 路径本身。
        model.put("ffmpegPath", ffmpeg);
        // 版本首行。
        model.put("ffmpegVersion", FFmpegTools.versionText());
        // 项目根（页面底部展示，方便用户知道白名单范围）。
        model.put("projectDir", WebConfig.projectDir());
        // 输出目录。
        model.put("outputDir", WebConfig.outputDir().toString());
        // 默认列数 300、帧率 24、音量 50，与原版一致。
        model.put("defaultColumns", XuMouAsciiEngine.MIN_COLUMNS + 290);
        // 默认帧率。
        model.put("defaultFps", 24);
        // 默认音量。
        model.put("defaultVolume", 50);
        // 列数范围。
        model.put("minColumns", XuMouAsciiEngine.MIN_COLUMNS);
        // 列数上限。
        model.put("maxColumns", XuMouAsciiEngine.MAX_COLUMNS);
        // 媒体下拉框选项：服务端直接拼好 HTML，模板用 :raw 输出。
        model.put("mediaOptions", buildOptions());
        // 返回。
        return model;
    }

    /**
     * 拼下拉框选项：只列项目白名单内的媒体文件，值用相对路径。
     */
    private String buildOptions() {
        // 用 StringBuilder 拼 HTML。
        StringBuilder sb = new StringBuilder();
        // 取媒体列表。
        List<Path> files = MediaLibrary.listMedia();
        // 一个都没有时给一个禁用提示项。
        if (files.isEmpty()) {
            // 提示用户先上传。
            sb.append("<option value=\"\">（项目目录内暂无媒体文件，请上传或填本地路径）</option>");
            // 直接返回。
            return sb.toString();
        }
        // 逐文件生成 option。
        for (Path f : files) {
            // 相对路径（提交给后端的就是它，后端会按项目根解析）。
            String rel = MediaLibrary.displayPath(f);
            // 文件名。
            String name = f.getFileName().toString();
            // 图片加前缀便于区分。
            String label = (MediaLibrary.isImage(name) ? "[图] " : "[视] ") + rel;
            // 转义后拼进 HTML（文件名可能含 & < >）。
            sb.append("<option value=\"").append(TemplateEngine.escapeHtml(rel)).append("\">")
                    .append(TemplateEngine.escapeHtml(label))
                    .append("</option>");
        }
        // 返回完整选项串。
        return sb.toString();
    }
}
