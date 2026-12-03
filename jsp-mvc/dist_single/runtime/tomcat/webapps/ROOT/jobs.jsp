<%--
  jobs.jsp —— 导出任务列表页。
  控制器：com.xumou.xuascii.web.JobsServlet（GET /jobs）。
  职责：集中展示最近 20 个导出任务，支持下载与查看进度，页面本身不含业务逻辑。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%
    /* 页面标题。 */
    request.setAttribute("pageTitle", "导出任务");
    /* 上下文路径。 */
    String jobsCtx = request.getContextPath();
%>
<jsp:include page="/WEB-INF/views/header.jsp"/>

<section class="card">
    <h2>导出任务总览</h2>
    <div>
        这里列出本次 Tomcat 运行期间提交过的导出任务。任务结束后可以在这里直接下载产物；
        文件名同名时导出器会自动追加 <code>_1</code>、<code>_2</code>…，绝不会覆盖旧文件。
    </div>
</section>

<%-- 任务表格（复用导出页的片段，保证两处显示一致）。 --%>
<jsp:include page="/WEB-INF/views/job_table.jsp"/>

<p><a class="btn" href="<%= jobsCtx %>/">返回首页</a></p>

<jsp:include page="/WEB-INF/views/footer.jsp"/>
