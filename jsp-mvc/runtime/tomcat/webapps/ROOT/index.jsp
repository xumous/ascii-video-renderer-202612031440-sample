<%--
  index.jsp —— 首页视图（MVC 的 V）。
  职责：把“上传入口 / 本地路径入口 / 最近打开 / 运行环境”组合成一页。
  控制器：com.xumou.xuascii.web.IndexServlet（映射到上下文根 "/"）。
  结构上只是把若干片段 include 进来，真正的 HTML 细节都在片段里，方便复用。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.XuMouAsciiEngine" %>
<%
    /* 页面标题（header 片段会用到）。 */
    request.setAttribute("pageTitle", "首页");
%>
<jsp:include page="/WEB-INF/views/header.jsp"/>

<%
    /* 表单错误提示：OpenServlet 校验失败时会放进 formError。 */
    Object formError = request.getAttribute("formError");
    /* 是否有错误。 */
    boolean hasError = formError != null && String.valueOf(formError).length() > 0;
%>
<% if (hasError) { %>
<%-- 错误条：红底提示，直接给出被拒绝的原因（例如路径不在白名单）。 --%>
<div class="error-bar">打开失败：<%= formError %>
</div>
<% } %>

<section class="card">
    <h2>徐某 ASCII 字符视频渲染器 · 网页版</h2>
    <div>
        打开视频后，浏览器把每一帧实时转成彩色字符画；字符列数 10~800（默认 300），
        字符格固定 4×8 像素，画面比例始终不变。支持播放/暂停/停止、音量、背景填充，
        可保存当前画面为 PNG、导出 TXT 字符画，也能导出整段字符视频
        （H.264/HEVC、MP4/MKV、GPU 加速自动回退 CPU、进度与取消）。
    </div>
    <div class="hint" style="margin-top:8px">
        长视频修复：导出时音频用 <code>apad</code> 补静音再 <code>-shortest</code>，
        由视频帧数决定收尾；结束后做帧数与时长双重校验，残缺文件绝不报“已完成”，
        同名文件自动追加 <code>_1</code>，绝不覆盖。
    </div>
</section>

<%-- 上传入口。 --%>
<jsp:include page="/WEB-INF/views/form_upload.jsp"/>
<%-- 本地路径入口。 --%>
<jsp:include page="/WEB-INF/views/form_open.jsp"/>
<%-- 最近打开列表。 --%>
<jsp:include page="/WEB-INF/views/recent_list.jsp"/>
<%-- 运行环境信息。 --%>
<jsp:include page="/WEB-INF/views/env_info.jsp"/>

<jsp:include page="/WEB-INF/views/footer.jsp"/>
