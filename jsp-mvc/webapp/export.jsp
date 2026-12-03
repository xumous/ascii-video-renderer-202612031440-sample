<%--
  export.jsp —— 导出页视图。
  控制器：com.xumou.xuascii.web.ExportServlet（GET /export）。
  结构：媒体信息 → 导出参数表单 → 进度（含轮询脚本）→ 最近任务表。
  提交后控制器 303 跳到 /export?id=..&job=..，所以本页既承担“填参数”也承担“看进度”。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%
    /* 媒体记录（可能为空：直接访问 /export 且没带 id 时控制器会重定向，这里再兜一层）。 */
    MediaRegistry.Entry eEntry = (MediaRegistry.Entry) request.getAttribute("entry");
    /* 上下文路径。 */
    String eCtx = request.getContextPath();
    /* 页面标题。 */
    request.setAttribute("pageTitle", "导出字符视频");
%>
<jsp:include page="/WEB-INF/views/header.jsp"/>

<% if (eEntry == null) { %>
<div class="error-bar">请先从首页打开一个视频，再进入导出页。</div>
<p><a class="btn primary" href="<%= eCtx %>/">返回首页</a></p>
<% } else { %>

<%-- 媒体信息（分辨率/时长/音轨/字符阵列）。 --%>
<jsp:include page="/WEB-INF/views/media_info.jsp"/>

<%-- 导出参数表单。 --%>
<jsp:include page="/WEB-INF/views/export_form.jsp"/>

<%-- 进度与取消/下载（内部会自动加载 export.js 轮询）。 --%>
<jsp:include page="/WEB-INF/views/export_progress.jsp"/>

<%-- 最近任务列表。 --%>
<jsp:include page="/WEB-INF/views/job_table.jsp"/>

<%-- 环境信息：ffmpeg 路径很关键，放在底部便于排查。 --%>
<jsp:include page="/WEB-INF/views/env_info.jsp"/>

<% } %>

<jsp:include page="/WEB-INF/views/footer.jsp"/>
