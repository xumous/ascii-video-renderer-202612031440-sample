<%--
  canvas_panel.jsp —— 字符画画布片段。
  职责：输出 <video>/<img>（隐藏，负责解码与出声）+ 一个 <canvas>（可见，字符画）。
  为什么视频要隐藏而不是直接显示：本程序的输出是字符画，原视频只用于取像素与播放声音；
  隐藏用 CSS 的 display:none 即可，浏览器仍会正常解码（前提是不要设 visibility）。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%
    /* 媒体记录。 */
    MediaRegistry.Entry canvasEntry = (MediaRegistry.Entry) request.getAttribute("entry");
    /* 上下文路径，用于拼媒体流地址。 */
    String canvasCtx = request.getContextPath();
    /* 是否是图片。 */
    Boolean isImg = (Boolean) request.getAttribute("isImage");
    /* 空值保护。 */
    boolean imageMode = isImg != null && isImg.booleanValue();
    /* 媒体流地址：/media?id=xxx（支持 Range，便于拖动进度）。 */
    String mediaUrl = canvasEntry == null ? "" : canvasCtx + "/media?id=" + canvasEntry.getId();
%>
<section class="card">
    <h2>字符画画面</h2>
    <div class="canvas-wrap">
        <% if (imageMode) { %>
        <%-- 图片模式：<img> 自带 naturalWidth/naturalHeight，和 drawImage 完全兼容。
             隐藏由 CSS 的 #srcVideo 规则负责（移出视口而非 display:none）。 --%>
        <img id="srcVideo" src="<%= mediaUrl %>" alt="源图片">
        <% } else %>
        <%-- 视频模式：preload=auto 让浏览器尽早拿到元数据；playsinline 兼容移动端。 --%>
        <video id="srcVideo" src="<%= mediaUrl %>" preload="auto" playsinline></video>
        <% } %>
        <%-- 输出画布：宽高由脚本按“列数×4 / 行数×8”设置，CSS 负责等比放大。 --%>
        <canvas id="asciiCanvas" width="1200" height="600"></canvas>
    </div>
    <div class="hint" style="margin-top:8px">
        画面由浏览器本地逐格绘制：先把视频缩到“列×行”的小图，再用内嵌图集把每个像素替换成
        对应的 ASCII 字符蒙版，颜色按“保色相缩放”计算。算法与服务端导出完全相同。
    </div>
</section>
