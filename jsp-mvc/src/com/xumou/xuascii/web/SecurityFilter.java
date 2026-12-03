package com.xumou.xuascii.web;

import java.io.IOException;
import java.util.Locale;
import javax.servlet.Filter;
import javax.servlet.FilterChain;
import javax.servlet.FilterConfig;
import javax.servlet.ServletException;
import javax.servlet.ServletRequest;
import javax.servlet.ServletResponse;
import javax.servlet.http.HttpServletRequest;
import javax.servlet.http.HttpServletResponse;

/**
 * 安全过滤器：在最外层拦掉明显的攻击请求（路径穿越、危险扩展名、非常规方法）。
 *
 * <p>为什么还需要它：{@link com.xumou.xuascii.PathGuard} 只保护“我们主动解析的路径”，
 * 而 Tomcat 的默认静态资源 Servlet 会直接处理 {@code /WEB-INF/../} 之类的 URI。
 * 在过滤器里做一次黑名单式拦截，可以把“读源码文件”“读配置文件”这类尝试挡在容器前面。</p>
 *
 * <p>拦截规则：</p>
 * <ol>
 *   <li>URI 或查询串里出现 {@code ../}、{@code ..\\}、{@code %2e%2e} → 403；</li>
 *   <li>URI 以 .java/.class/.properties/.xml/.jsp(非视图)/.git 结尾 → 403；</li>
 *   <li>允许的方法只有 GET/POST/HEAD/OPTIONS，其它（PUT/DELETE/TRACE）→ 405。</li>
 * </ol>
 *
 * <p>注意：JSP 视图本身是由容器编译执行的，用户直接访问 {@code /index.jsp} 是允许的；
 * 但 {@code /WEB-INF/} 下的视图容器自己就会拒绝，这里不重复处理。</p>
 *
 * <p>署名：徐某。</p>
 */
public class SecurityFilter implements Filter {

    /**
     * 初始化：无参数。
     */
    @Override
    public void init(FilterConfig filterConfig) {
        // 空实现。
    }

    /**
     * 过滤主体：检查通过才放行。
     */
    @Override
    public void doFilter(ServletRequest request, ServletResponse response, FilterChain chain)
            throws IOException, ServletException {
        // 本项目只处理 HTTP，非 HTTP 请求（极少见）直接放行。
        if (!(request instanceof HttpServletRequest) || !(response instanceof HttpServletResponse)) {
            // 放行。
            chain.doFilter(request, response);
            // 结束。
            return;
        }
        // 转成 HTTP 类型以便取 URI/方法。
        HttpServletRequest req = (HttpServletRequest) request;
        // 响应对象。
        HttpServletResponse resp = (HttpServletResponse) response;
        // 请求方法，统一大写比较。
        String method = req.getMethod().toUpperCase(Locale.ROOT);
        // 只允许四种安全方法。
        if (!"GET".equals(method) && !"POST".equals(method) && !"HEAD".equals(method) && !"OPTIONS".equals(method)) {
            // 405 = 方法不允许。
            resp.sendError(HttpServletResponse.SC_METHOD_NOT_ALLOWED, "不支持的请求方法：" + method);
            // 结束。
            return;
        }
        // 原始 URI（未解码、未规范化，正好用来识别编码绕过）。
        String uri = req.getRequestURI();
        // 小写化便于比较。
        String lower = uri == null ? "" : uri.toLowerCase(Locale.ROOT);
        // 查询串也可能藏路径（例如 /media?path=../../etc/passwd）。
        String query = req.getQueryString();
        // 空安全处理。
        String q = query == null ? "" : query.toLowerCase(Locale.ROOT);
        // 路径穿越特征：../、..\、URL 编码形式、双重编码形式。
        boolean traversal = lower.contains("../") || lower.contains("..\\") || q.contains("../")
                || q.contains("..\\") || lower.contains("%2e%2e") || q.contains("%2e%2e")
                || lower.contains("%252e") || q.contains("%252e");
        // 命中穿越特征 → 403。
        if (traversal) {
            // 记录日志（便于发现扫描行为）。
            req.getServletContext().log("拦截疑似路径穿越请求：" + uri + "?" + query);
            // 返回 403。
            resp.sendError(HttpServletResponse.SC_FORBIDDEN, "非法路径");
            // 结束。
            return;
        }
        // 危险扩展名黑名单：源码、配置、版本库文件一律不允许通过静态资源读走。
        String[] blocked = {".java", ".class", ".properties", ".xml", ".git", ".ps1", ".bat", ".md"};
        // 逐个比对 URI。
        for (String ext : blocked) {
            // 命中即拒绝。
            if (lower.endsWith(ext)) {
                // 403。
                resp.sendError(HttpServletResponse.SC_FORBIDDEN, "禁止访问该类型文件");
                // 结束。
                return;
            }
        }
        // 全部通过，放行到 Servlet / JSP。
        chain.doFilter(request, response);
    }

    /**
     * 销毁：无需清理。
     */
    @Override
    public void destroy() {
        // 空实现。
    }
}
