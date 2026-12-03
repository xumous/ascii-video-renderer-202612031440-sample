<%--
  toolbar.jsp —— 播放页顶部工具栏片段。
  职责：给出播放/暂停/停止三个主按钮与当前文件名，保持与桌面版一致的布局习惯。
  控制器→视图：数据来自 PlayerServlet 放入的 entry / isImage 属性。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%
    /* 当前媒体记录（可能为 null）。 */
    MediaRegistry.Entry barEntry = (MediaRegistry.Entry) request.getAttribute("entry");
    /* 是否是图片（图片没有播放控制）。 */
    Boolean barIsImage = (Boolean) request.getAttribute("isImage");
    /* 空值保护。 */
    boolean imgMode = barIsImage != null && barIsImage.booleanValue();
    /* 上下文路径。 */
    String barCtx = request.getContextPath();
%>
<section class="card">
    <div class="row" style="margin-bottom:0">
        <%-- 播放按钮：空格键也可以触发。 --%>
        <button id="btnPlay" class="primary" <%= imgMode ? "disabled" : "" %>>▶ 播放（空格）</button>
        <%-- 暂停按钮：保留当前画面与位置。 --%>
        <button id="btnPause" disabled>⏸ 暂停</button>
        <%-- 停止按钮：回到开头并清空画面。 --%>
        <button id="btnStop" <%= imgMode ? "disabled" : "" %>>■ 停止（Esc）</button>
        <span style="flex:1"></span>
        <%-- 当前文件名，长名字自动截断提示。 --%>
        <span class="mono" title="<%= barEntry == null ? "" : barEntry.getPath() %>">
            <%= barEntry == null ? "（无媒体）" : barEntry.getName() %>
        </span>
    </div>
</section>
