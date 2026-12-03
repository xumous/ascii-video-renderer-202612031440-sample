package com.xumou.xuascii.web;

import java.io.IOException;
import javax.servlet.Filter;
import javax.servlet.FilterChain;
import javax.servlet.FilterConfig;
import javax.servlet.ServletException;
import javax.servlet.ServletRequest;
import javax.servlet.ServletResponse;

/**
 * 编码过滤器：把所有请求与响应的字符集统一成 UTF-8。
 *
 * <p>为什么必须放在最前面：{@code request.getParameter()} 的编码由容器在
 * <b>第一次读取参数前</b>决定，一旦读过再 setCharacterEncoding 就无效了。
 * 因此必须在任何 Servlet 取参数之前设置，过滤器链的第一位正好合适。</p>
 *
 * <p>知识点：Tomcat 8 以后 URI 默认按 UTF-8 解码，但请求体（表单 POST）
 * 仍默认 ISO-8859-1，所以这一句不能省。</p>
 *
 * <p>署名：徐某。</p>
 */
public class EncodingFilter implements Filter {

    /**
     * 初始化：本过滤器不需要参数。
     */
    @Override
    public void init(FilterConfig filterConfig) {
        // 空实现：没有可配置项。
    }

    /**
     * 过滤主体：设置编码后放行。
     */
    @Override
    public void doFilter(ServletRequest request, ServletResponse response, FilterChain chain)
            throws IOException, ServletException {
        // 请求体按 UTF-8 解析（中文文件名、中文提示都靠它）。
        request.setCharacterEncoding("UTF-8");
        // 响应默认按 UTF-8 输出；JSON/HTML 的 Content-Type 里还会再显式声明一次。
        response.setCharacterEncoding("UTF-8");
        // 交给下一个过滤器或目标 Servlet。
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
