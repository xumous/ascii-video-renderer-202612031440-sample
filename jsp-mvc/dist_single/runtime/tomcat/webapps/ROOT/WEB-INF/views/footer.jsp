<%--
  footer.jsp —— 公共页脚片段。
  职责：关闭 <main>、输出署名与版权行、关闭 body/html。
  与 header.jsp 成对使用，保证每个页面结构完整。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
</main>
<footer class="bottom">
    <%-- 署名与版本：所有页面底部统一显示，符合 SPEC 的署名规范。 --%>
    <div>徐某 ASCII 字符视频渲染器 · JSP + Servlet MVC 网页版 · 字符格 4×8 px · 图集 95 字符</div>
    <div style="margin-top:6px">
        <%-- 提示：网页版依赖本机 ffmpeg 完成抽帧与编码。 --%>
        渲染算法与 python-tk / qt-cpp / c-win32 等版本共用同一份图集，逐像素一致
    </div>
</footer>
</body>
</html>
