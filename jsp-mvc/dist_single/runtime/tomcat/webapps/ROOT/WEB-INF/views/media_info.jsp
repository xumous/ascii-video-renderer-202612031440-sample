<%--
  media_info.jsp —— 媒体信息片段（播放页、导出页共用）。
  职责：展示分辨率、时长、音轨、当前列数对应的字符行列与输出像素尺寸。
  数据来源：entry（MediaRegistry.Entry）与 columns（当前列数）。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%@ page import="com.xumou.xuascii.MediaInfo" %>
<%
    /* 媒体记录。 */
    MediaRegistry.Entry infoEntry = (MediaRegistry.Entry) request.getAttribute("entry");
    /* 当前列数（播放页/导出页都会放，取不到默认 300）。 */
    Object colsAttr = request.getAttribute("columns");
    /* 转成整数。 */
    int infoCols = colsAttr == null ? 300 : Integer.parseInt(String.valueOf(colsAttr));
    /* 媒体信息对象。 */
    MediaInfo info = infoEntry == null ? null : infoEntry.getInfo();
    /* 字符行数：只有拿到有效信息才计算。 */
    int infoRows = info == null ? 0 : info.rowsFor(infoCols);
%>
<section class="card">
    <h2>媒体信息</h2>
    <% if (info == null) { %>
    <%-- 没有数据时给提示，避免表格空白。 --%>
    <div class="hint">尚未打开媒体文件。</div>
    <% } else { %>
    <table>
        <tbody>
        <tr>
            <th style="width:16%">文件</th>
            <%-- 完整路径放在 title 里，正文只显示名字。 --%>
            <td class="mono" title="<%= infoEntry.getPath() %>"><%= infoEntry.getName() %>
            </td>
        </tr>
        <tr>
            <th>分辨率</th>
            <td><%= info.getSizeText() %>（源像素）</td>
        </tr>
        <tr>
            <th>时长</th>
            <td><%= info.getDurationText() %>（<%= String.format(java.util.Locale.ROOT, "%.2f", info.getDuration()) %>
                秒）
            </td>
        </tr>
        <tr>
            <th>音轨</th>
            <td><%= info.isHasAudio() ? "有（导出时可保留）" : "无" %>
            </td>
        </tr>
        <tr>
            <th>字符阵列</th>
            <%-- 列×行，与状态栏一致。 --%>
            <td><%= infoCols %> 列 × <%= infoRows %> 行 · 字符格 4×8 px</td>
        </tr>
        <tr>
            <th>输出尺寸</th>
            <%-- 字符画位图尺寸：列×4、行×8。 --%>
            <td><%= infoCols * 4 %> × <%= infoRows * 8 %> 像素</td>
        </tr>
        <% if (info.getError() != null && !info.getError().isEmpty()) { %>
        <tr>
            <th>探测告警</th>
            <%-- 探测失败/部分失败时把原因显示出来。 --%>
            <td style="color:#ffc9c9"><%= info.getError() %>
            </td>
        </tr>
        <% } %>
        </tbody>
    </table>
    <% } %>
</section>
