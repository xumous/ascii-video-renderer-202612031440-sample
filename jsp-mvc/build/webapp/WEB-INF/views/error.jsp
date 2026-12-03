<%--
  error.jsp —— 统一错误视图。
  由 BaseServlet.fail() 转发过来，也用 web.xml 的 error-page 兜底（404/500）。
  职责：显示错误标题、原因、堆栈（仅非安全异常）、返回首页链接。
  注意：视图只负责展示，不吞异常——异常已经由控制器写进容器日志。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" isErrorPage="true" %>
<%
    /* 页面标题。 */
    request.setAttribute("pageTitle", "出错了");
    /* 控制器设置的标题。 */
    Object errTitle = request.getAttribute("errorTitle");
    /* 控制器设置的消息。 */
    Object errMessage = request.getAttribute("errorMessage");
    /* 容器 error-page 传进来的异常（javax.servlet.error.exception）。 */
    Throwable pageException = (Throwable) request.getAttribute("javax.servlet.error.exception");
    /* 容器传进来的状态码。 */
    Object statusAttr = request.getAttribute("javax.servlet.error.status_code");
    /* 消息兜底优先级：控制器属性 > 异常消息 > 状态码描述。 */
    String msgText;
    /* 逐个判断。 */
    if (errMessage != null) {
        /* 控制器给的消息最准确。 */
        msgText = String.valueOf(errMessage);
    } else if (pageException != null) {
        /* 异常消息。 */
        msgText = pageException.getMessage() == null ? pageException.toString() : pageException.getMessage();
    } else if (statusAttr != null) {
        /* 状态码。 */
        msgText = "HTTP " + statusAttr;
    } else {
        /* 都没有时给通用文案。 */
        msgText = "未知错误";
    }
    /* 标题。 */
    String titleText = errTitle == null ? "请求处理失败" : String.valueOf(errTitle);
    /* 堆栈文本（可能为空）。 */
    Object stackAttr = request.getAttribute("errorStack");
    /* 上下文路径。 */
    String errCtx = request.getContextPath();
%>
<jsp:include page="/WEB-INF/views/header.jsp"/>

<section class="card">
    <h2><%= titleText %>
    </h2>
    <%-- 错误原因：红条醒目展示。 --%>
    <div class="error-bar"><%= msgText %>
    </div>
    <div class="hint">
        常见原因：媒体 ID 已过期（Tomcat 重启后内存映射清空）、文件不在白名单目录内、
        或 ffmpeg 缺失导致探测/导出失败。
    </div>
    <div class="row" style="margin-top:12px">
        <%-- 返回首页重新打开媒体。 --%>
        <a class="btn primary" href="<%= errCtx %>/">返回首页</a>
        <%-- 帮助页：常见问题。 --%>
        <a class="btn" href="<%= errCtx %>/help">查看帮助</a>
    </div>
</section>

<% if (stackAttr != null && String.valueOf(stackAttr).length() > 0) { %>
<section class="card">
    <h2>技术细节（仅本机调试可见）</h2>
    <%-- 堆栈用 pre 保留换行；只显示前 20 层，由 BaseServlet 控制。 --%>
    <pre class="text"><%= stackAttr %></pre>
</section>
<% } %>

<jsp:include page="/WEB-INF/views/footer.jsp"/>
