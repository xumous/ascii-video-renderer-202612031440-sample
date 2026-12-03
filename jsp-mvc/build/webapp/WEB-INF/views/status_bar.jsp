<%--
  status_bar.jsp —— 底部状态栏片段。
  职责：左边显示操作提示（就绪/播放中/已暂停…），右边显示“列×行 · 字符 4×8 px ·
        输出 W×H · 徐某”，与桌面版状态栏信息一致。
  内容由 player.js 动态填充（statusText / statusSize / statusTick）。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%@ page import="com.xumou.xuascii.XuMouAsciiEngine" %>
<%
    /* 媒体记录。 */
    MediaRegistry.Entry stEntry = (MediaRegistry.Entry) request.getAttribute("entry");
    /* 当前列数。 */
    Object stCols = request.getAttribute("columns");
    /* 列数转整数。 */
    int stColsVal = stCols == null ? 300 : Integer.parseInt(String.valueOf(stCols));
    /* 行数：由媒体信息换算。 */
    int stRows = stEntry == null ? 0 : stEntry.getInfo().rowsFor(stColsVal);
%>
<div class="status">
    <%-- 左侧：操作提示，脚本会持续更新。 --%>
    <span id="statusText">就绪</span>
    <%-- 右侧：尺寸信息，脚本在画布尺寸变化时更新（这里给初始值，避免闪烁）。 --%>
    <span id="statusSize"><%= stColsVal %>×<%= stRows %> · 字符 <%= XuMouAsciiEngine.CELL_W %>×<%= XuMouAsciiEngine.CELL_H %> px · 输出 <%= stColsVal * XuMouAsciiEngine.CELL_W %>×<%= stRows * XuMouAsciiEngine.CELL_H %> · 徐某</span>
    <%-- 渲染帧数统计（最右侧，方便观察性能）。 --%>
    <span id="statusTick">已渲染 0 帧</span>
</div>
