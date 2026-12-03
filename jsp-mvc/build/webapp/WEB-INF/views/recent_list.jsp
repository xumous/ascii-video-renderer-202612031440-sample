<%--
  recent_list.jsp —— 最近打开的媒体列表片段。
  职责：把 MediaRegistry.recent() 的结果渲染成表格，点击即可回到播放页。
  数据来源：控制器放进 request 的 "recent" 属性（List<MediaRegistry.Entry>）。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="java.util.List" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%
    /* 取控制器给的列表，可能为 null（页面被直接访问时）。 */
    @SuppressWarnings("unchecked")
    List<MediaRegistry.Entry> recentList = (List<MediaRegistry.Entry>) request.getAttribute("recent");
    /* 上下文路径。 */
    String recCtx = request.getContextPath();
%>
<section class="card">
    <h2>最近打开</h2>
    <% if (recentList == null || recentList.isEmpty()) { %>
    <%-- 空状态：给出明确引导，而不是一张空表。 --%>
    <div class="hint">还没有打开过任何视频。可以上传文件，或填写上面的路径后点“打开”。</div>
    <% } else { %>
    <table>
        <thead>
        <tr>
            <th style="width:38%">文件</th>
            <th style="width:12%">分辨率</th>
            <th style="width:10%">时长</th>
            <th style="width:10%">音轨</th>
            <th style="width:30%">操作</th>
        </tr>
        </thead>
        <tbody>
        <%
            /* 逐条渲染：最多 10 条，由 MediaRegistry.recent() 控制。 */
            for (MediaRegistry.Entry e : recentList) {
        %>
        <tr>
            <%-- 文件名：只显示名字，完整路径放在 title 提示里。 --%>
            <td title="<%= e.getPath() %>"><%= e.getName() %>
            </td>
            <%-- 分辨率：宽×高。 --%>
            <td><%= e.getInfo().getSizeText() %>
            </td>
            <%-- 时长：mm:ss 或“未知”。 --%>
            <td><%= e.getInfo().getDurationText() %>
            </td>
            <%-- 音轨有无。 --%>
            <td><%= e.getInfo().isHasAudio() ? "有" : "无" %>
            </td>
            <td>
                <%-- 播放页链接。 --%>
                <a class="btn" href="<%= recCtx %>/player?id=<%= e.getId() %>">播放</a>
                <%-- 导出页链接。 --%>
                <a class="btn" href="<%= recCtx %>/export?id=<%= e.getId() %>">导出</a>
            </td>
        </tr>
        <% } %>
        </tbody>
    </table>
    <% } %>
</section>
