<%-- 徐某 ASCII 视频工坊 · JSP 版帮助页 --%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ include file="header.jsp" %>
<main class="layout" style="grid-template-columns:1fr">
    <section class="stage">
        <div class="dropzone" style="min-height:320px;display:block;padding:24px">
            <h2 style="margin:0 0 12px">使用帮助</h2>
            <ol>
                <li>把视频拖入窗口，或输入本机路径后点“载入路径”。</li>
                <li>拖动列数 / 帧率滑块，右侧设置导出参数。</li>
                <li>点击播放，字符画会以 4×8 字符格实时渲染。</li>
                <li>导出完成后，文件位于源视频同目录。</li>
            </ol>
            <p>本版本为 JSP MVC：index.jsp / player.jsp / export.jsp / help.jsp / header.jsp / footer.jsp。</p>
            <p><a class="badge" href="index.jsp">返回播放器</a></p>
        </div>
    </section>
</main>
<%@ include file="footer.jsp" %>
