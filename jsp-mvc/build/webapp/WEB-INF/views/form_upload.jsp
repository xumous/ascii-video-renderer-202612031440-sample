<%--
  form_upload.jsp —— 上传表单片段（首页左侧卡片）。
  职责：POST multipart 到 /upload，把视频/图片保存到项目 uploads/ 目录再跳播放页。
  为什么用 multipart：浏览器无法把本地文件路径交给服务器（安全限制），只能上传字节流。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%
    /* 上下文路径，用于表单 action。 */
    String upCtx = request.getContextPath();
%>
<section class="card">
    <h2>1. 上传视频 / 图片</h2>
    <%-- enctype 必须是 multipart/form-data，否则容器不会当成文件上传解析。 --%>
    <form method="post" action="<%= upCtx %>/upload" enctype="multipart/form-data">
        <div class="row">
            <label for="media">选择文件</label>
            <%-- accept 只是给文件选择器一个过滤器，服务端仍会再校验扩展名。 --%>
            <input type="file" id="media" name="media" accept="video/*,image/*">
            <%-- 提交按钮：上传大文件时浏览器会显示自己的进度条。 --%>
            <button type="submit" class="primary">上传并打开</button>
        </div>
        <div class="hint">
            支持 mp4 / avi / mkv / mov / wmv / flv / webm / m4v 与 bmp / png / jpg / gif / webp；
            单文件上限 4GB，保存到项目 <code>uploads/</code> 目录。
        </div>
    </form>
</section>
