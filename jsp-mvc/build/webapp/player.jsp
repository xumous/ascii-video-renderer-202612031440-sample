<%--
  player.jsp —— 播放页视图。
  控制器：com.xumou.xuascii.web.PlayerServlet（映射 /player）。
  结构：工具栏 → 媒体信息 → 画布 → 控制面板 → 状态栏 → 脚本初始化。
  脚本加载顺序很重要：
    1. /atlas.js       由 AtlasServlet 动态输出图集（base64 + 字符顺序）；
    2. /js/xu-ascii.js 解码图集 + 逐格渲染算法；
    3. /js/player.js   播放控制与主循环；
    4. 行内脚本调用 XuPlayer.init(...) 并绑定“保存 PNG / 导出 TXT”。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%@ page import="com.xumou.xuascii.XuMouAsciiEngine" %>
<%
    /* 媒体记录（空值保护：直接访问 player.jsp 时不会有数据）。 */
    MediaRegistry.Entry pEntry = (MediaRegistry.Entry) request.getAttribute("entry");
    /* 是否是图片。 */
    Boolean pImg = (Boolean) request.getAttribute("isImage");
    /* 布尔拆箱。 */
    boolean pImageMode = pImg != null && pImg.booleanValue();
    /* 列数（默认 300）。 */
    Object pCols = request.getAttribute("columns");
    /* 帧率（默认 24）。 */
    Object pFps = request.getAttribute("fps");
    /* 音量（默认 50）。 */
    Object pVol = request.getAttribute("volume");
    /* 填充（默认开）。 */
    Object pFill = request.getAttribute("fill");
    /* 转成具体值。 */
    int pColsVal = pCols == null ? 300 : Integer.parseInt(String.valueOf(pCols));
    /* 帧率值。 */
    int pFpsVal = pFps == null ? 24 : Integer.parseInt(String.valueOf(pFps));
    /* 音量值。 */
    int pVolVal = pVol == null ? 50 : Integer.parseInt(String.valueOf(pVol));
    /* 填充布尔。 */
    boolean pFillVal = pFill == null || Boolean.parseBoolean(String.valueOf(pFill));
    /* 上下文路径。 */
    String pCtx = request.getContextPath();
    /* 媒体 ID（空串表示没有打开媒体）。 */
    String pId = pEntry == null ? "" : pEntry.getId();
    /* 页面标题用文件名。 */
    request.setAttribute("pageTitle", pEntry == null ? "播放" : pEntry.getName());
%>
<jsp:include page="/WEB-INF/views/header.jsp"/>

<% if (pEntry == null) { %>
<%-- 没有媒体数据：给出明确引导而不是空白页。 --%>
<div class="error-bar">没有指定要播放的媒体，请先从首页打开视频。</div>
<p><a class="btn primary" href="<%= pCtx %>/">返回首页</a></p>
<% } else { %>

<%-- 顶部工具栏（播放/暂停/停止）。 --%>
<jsp:include page="/WEB-INF/views/toolbar.jsp"/>

<%-- 媒体信息表。 --%>
<jsp:include page="/WEB-INF/views/media_info.jsp"/>

<%-- 画布区域（隐藏的 video/img + 可见的 canvas）。 --%>
<jsp:include page="/WEB-INF/views/canvas_panel.jsp"/>

<%-- 控制面板（列数/帧率/音量/填充/保存/导出）。 --%>
<jsp:include page="/WEB-INF/views/control_panel.jsp"/>

<%-- 底部状态栏（列×行 · 字符 4×8 px · 输出 W×H · 徐某）。 --%>
<jsp:include page="/WEB-INF/views/status_bar.jsp"/>

<%-- 图集数据：由 AtlasServlet 动态生成 JS（与 Java 常量同一份 base64）。 --%>
<script src="<%= pCtx %>/atlas.js"></script>
<%-- 前端渲染引擎（解码图集 + 逐格绘制）。 --%>
<script src="<%= pCtx %>/js/xu-ascii.js"></script>
<%-- 播放控制与主循环。 --%>
<script src="<%= pCtx %>/js/player.js"></script>
<script>
    // 初始化播放器：把服务端算好的默认值交给脚本，避免前后端默认值不一致。
    XuPlayer.init({
        id: '<%= pId %>',
        ctx: '<%= pCtx %>',
        isImage: <%= pImageMode %>,
        columns: <%= pColsVal %>,
        fps: <%= pFpsVal %>,
        volume: <%= pVolVal %>,
        fill: <%= pFillVal %>
    });

    // “保存 PNG”：请求服务端渲染当前时间点的字符画（原始分辨率，算法与服务端导出一致）。
    document.getElementById('btnSavePng').addEventListener('click', function () {
        // save=1 让浏览器按附件下载。
        window.location.href = XuPlayer.apiUrl('/frame.png', '&fill=' + (XuPlayer.state.fill ? 1 : 0) + '&save=1');
    });

    // “导出 TXT”：同样是服务端渲染，保证 TXT 与 PNG 构图一致。
    document.getElementById('btnSaveTxt').addEventListener('click', function () {
        window.location.href = XuPlayer.apiUrl('/api/text', '&save=1');
    });
</script>
<% } %>

<jsp:include page="/WEB-INF/views/footer.jsp"/>
