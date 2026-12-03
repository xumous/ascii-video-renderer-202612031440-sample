<%-- 徐某 ASCII 视频工坊 · JSP 版导出说明页 --%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ include file="header.jsp" %>
<main class="layout" style="grid-template-columns:1fr">
    <section class="stage">
        <div class="dropzone" style="min-height:320px;display:block;padding:24px">
            <h2 style="margin:0 0 12px">导出字符视频</h2>
            <p>在播放器右侧设置列数、帧率、编码器与封装后，点击“导出字符视频”即可。</p>
            <p>服务端使用 FFmpeg 解码 → 字符渲染 → FFmpeg 编码，长视频会校验帧数，同名输出自动改名。</p>
            <p>接口：<code>POST /api/export</code>，进度：<code>GET /api/export/{id}</code>。</p>
            <p><a class="badge" href="index.jsp">返回播放器</a></p>
        </div>
    </section>
</main>
<%@ include file="footer.jsp" %>
