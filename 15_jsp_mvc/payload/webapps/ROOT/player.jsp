<%-- 徐某 ASCII 视频工坊 · JSP 版媒体信息页：服务端探测并展示 --%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<jsp:useBean id="media" class="xyx.web.PageBean" scope="request"/>
<jsp:setProperty name="media" property="path" param="path"/>
<%@ include file="header.jsp" %>
<main class="layout" style="grid-template-columns:1fr">
    <section class="stage">
        <div class="dropzone" style="min-height:320px;display:block;padding:24px">
            <h2 style="margin:0 0 12px">媒体信息（服务端 JSP 渲染）</h2>
            <p>文件：<b><%= media.getBaseName().isEmpty() ? "未指定" : media.getBaseName() %>
            </b></p>
            <p>路径：<code><%= media.getPath() %>
            </code></p>
            <p>分辨率：<b><%= media.getWidth() %> × <%= media.getHeight() %>
            </b></p>
            <p>时长：<b><%= String.format(java.util.Locale.ROOT, "%.2f", media.getDuration()) %> 秒</b></p>
            <p>音频：<b><%= media.isAudio() ? "有" : "无" %>
            </b></p>
            <p>FFmpeg：<b><%= media.getFfmpeg().isEmpty() ? "未找到" : "就绪" %>
            </b></p>
            <p style="color:#8894a2"><%= media.getError().isEmpty() ? "读取成功" : media.getError() %>
            </p>
            <p><a class="badge" href="index.jsp">返回播放器</a></p>
        </div>
    </section>
</main>
<%@ include file="footer.jsp" %>
