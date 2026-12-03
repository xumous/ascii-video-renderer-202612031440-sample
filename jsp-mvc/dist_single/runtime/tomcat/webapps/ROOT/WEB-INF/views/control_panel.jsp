<%--
  control_panel.jsp —— 右侧控制面板片段。
  职责：列数滑块（10~800，默认 300）、帧率（1~60）、音量（0~100）、背景填充开关、
        保存 PNG、导出 TXT、导出视频入口。
  与桌面版一致的控件顺序：先播放类，再参数类，最后导出类。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%
    /* 媒体记录（导出链接需要 id）。 */
    MediaRegistry.Entry ctlEntry = (MediaRegistry.Entry) request.getAttribute("entry");
    /* 上下文路径。 */
    String ctlCtx = request.getContextPath();
    /* 当前列数（默认 300）。 */
    Object cCols = request.getAttribute("columns");
    /* 当前帧率（默认 24）。 */
    Object cFps = request.getAttribute("fps");
    /* 当前音量（默认 50）。 */
    Object cVol = request.getAttribute("volume");
    /* 背景填充开关（默认开）。 */
    Object cFill = request.getAttribute("fill");
    /* 各值转成数字/布尔，空值给默认。 */
    int valCols = cCols == null ? 300 : Integer.parseInt(String.valueOf(cCols));
    /* 帧率。 */
    int valFps = cFps == null ? 24 : Integer.parseInt(String.valueOf(cFps));
    /* 音量。 */
    int valVol = cVol == null ? 50 : Integer.parseInt(String.valueOf(cVol));
    /* 填充。 */
    boolean valFill = cFill == null || Boolean.parseBoolean(String.valueOf(cFill));
%>
<section class="card">
    <h2>参数与控制</h2>
    <div class="row">
        <label for="columns">列数</label>
        <%-- 滑块范围与后端 clampColumns 的 10~800 完全一致。 --%>
        <input type="range" id="columns" name="columns" min="10" max="800" step="1" value="<%= valCols %>">
        <%-- 数值显示，由脚本实时更新。 --%>
        <span class="value" id="columnsValue"><%= valCols %></span>
    </div>
    <div class="row">
        <label for="fps">帧率</label>
        <%-- 帧率 1~60，默认 24（与原版一致）。 --%>
        <input type="range" id="fps" name="fps" min="1" max="60" step="1" value="<%= valFps %>">
        <span class="value" id="fpsValue"><%= valFps %></span>
    </div>
    <div class="row">
        <label for="volume">音量</label>
        <%-- 音量 0~100，映射到 video.volume 的 0~1。 --%>
        <input type="range" id="volume" name="volume" min="0" max="100" step="1" value="<%= valVol %>">
        <span class="value" id="volumeValue"><%= valVol %></span>
    </div>
    <div class="row">
        <label for="fill">背景填充</label>
        <%-- 勾选=每个字符格用同色暗光补齐底色；不勾=纯黑底只显示彩色笔画。 --%>
        <input type="checkbox" id="fill" <%= valFill ? "checked" : "" %>>
        <span class="hint">开：字符格带同色暗底；关：纯黑底只显示笔画</span>
    </div>
    <div class="row" style="margin-top:14px">
        <%-- 保存 PNG：走服务端 /frame.png，保证是原始分辨率、算法一致。 --%>
        <button id="btnSavePng">保存 PNG</button>
        <%-- 导出 TXT：走服务端 /api/text，返回 text/plain 附件。 --%>
        <button id="btnSaveTxt">导出 TXT</button>
        <%-- 导出视频：跳到导出参数页。 --%>
        <a class="btn primary"
           href="<%= ctlCtx %>/export?id=<%= ctlEntry == null ? "" : ctlEntry.getId() %>&columns=<%= valCols %>&fps=<%= valFps %>">导出视频…</a>
    </div>
    <div class="row">
        <label>当前行数</label>
        <%-- 行数由脚本按宽高比算出后更新。 --%>
        <span class="value" id="rowsValue">-</span>
    </div>
    <div class="hint">
        提示：阴影/深色画面在“背景填充=关”时最干净；需要整幅字符块效果时把填充打开。
        列数越大越清晰，但渲染越慢（800 列时单帧约 25 万个字符格）。
    </div>
</section>
