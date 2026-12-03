<%--
  not_found.jsp —— 404 视图（web.xml 里配置 error-page 404 指向本页）。
  职责：给用户一个“地址写错了”的友好提示，并提供返回入口，而不是 Tomcat 默认的英文页。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" isErrorPage="true" %>
<%
    /* 页面标题。 */
    request.setAttribute("pageTitle", "页面不存在");
    /* 用户访问的原始 URI，方便自查。 */
    Object missingUri = request.getAttribute("javax.servlet.error.request_uri");
    /* 上下文路径。 */
    String nfCtx = request.getContextPath();
%>
<jsp:include page="/WEB-INF/views/header.jsp"/>

<section class="card">
    <h2>404 · 页面不存在</h2>
    <div class="error-bar">
        找不到地址：<span class="mono"><%= missingUri == null ? "(未知)" : missingUri %></span>
    </div>
    <div class="hint">
        可用的入口：<code>/</code> 首页、<code>/player?id=…</code> 播放、<code>/export?id=…</code> 导出、
        <code>/jobs</code> 任务列表、<code>/about</code> 关于、<code>/help</code> 帮助、
        <code>/api/probe?id=…</code> 探测接口。
    </div>
    <div class="row" style="margin-top:12px">
        <a class="btn primary" href="<%= nfCtx %>/">返回首页</a>
        <a class="btn" href="<%= nfCtx %>/jobs">导出任务</a>
    </div>
</section>

<jsp:include page="/WEB-INF/views/footer.jsp"/>
