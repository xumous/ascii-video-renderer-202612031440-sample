<%--
  job_table.jsp —— 任务列表片段（导出页与任务页共用）。
  职责：列出最近 20 个导出任务：状态、文件名、帧数、耗时、下载链接。
  数据来源：控制器放入的 "jobs" 属性（List<ExportJob>）。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="java.io.File" %>
<%@ page import="java.util.List" %>
<%@ page import="com.xumou.xuascii.ExportJob" %>
<%
    /* 取任务列表。 */
    @SuppressWarnings("unchecked")
    List<ExportJob> jobList = (List<ExportJob>) request.getAttribute("jobs");
    /* 上下文路径。 */
    String jtCtx = request.getContextPath();
%>
<section class="card">
    <h2>最近的导出任务</h2>
    <% if (jobList == null || jobList.isEmpty()) { %>
    <%-- 空状态。 --%>
    <div class="hint">还没有导出任务。</div>
    <% } else { %>
    <table>
        <thead>
        <tr>
            <th style="width:10%">状态</th>
            <th style="width:30%">输出文件</th>
            <th style="width:10%">帧数</th>
            <th style="width:10%">耗时</th>
            <th style="width:12%">编码器</th>
            <th style="width:28%">操作</th>
        </tr>
        </thead>
        <tbody>
        <%
            /* 逐条渲染。 */
            for (ExportJob j : jobList) {
                /* 输出文件名（可能为空）。 */
                String outName = j.getOutputPath().isEmpty() ? "-" : new File(j.getOutputPath()).getName();
        %>
        <tr>
            <%-- 状态徽标：颜色由 CSS 按类名区分。 --%>
            <td><span class="badge <%= j.getState() %>"><%= j.getStateText() %></span></td>
            <%-- 输出文件名 + 参数摘要。 --%>
            <td>
                <div class="mono"><%= outName %>
                </div>
                <div class="hint"><%= j.getConfig().summary() %>
                </div>
            </td>
            <%-- 帧数 / 期望帧数。 --%>
            <td><%= j.getFrames() %><%= j.getExpected() > 0 ? " / " + j.getExpected() : "" %>
            </td>
            <%-- 耗时（秒，保留一位小数）。 --%>
            <td><%= Math.round(j.getElapsedSeconds() * 10) / 10.0 %> s</td>
            <%-- 实际编码器。 --%>
            <td class="mono"><%= j.getEncoder().isEmpty() ? "-" : j.getEncoder() %>
            </td>
            <td>
                <% if (j.isDone()) { %>
                <%-- 成功：给下载链接。 --%>
                <a class="btn primary" href="<%= jtCtx %>/download?job=<%= j.getId() %>">下载</a>
                <% } else if (!j.isFinished()) { %>
                <%-- 进行中：跳到导出页看实时进度。 --%>
                <a class="btn" href="<%= jtCtx %>/export?job=<%= j.getId() %>">查看进度</a>
                <% } else { %>
                <%-- 失败/取消：显示错误摘要（截断到 60 字，避免撑破表格）。 --%>
                <span class="hint" title="<%= j.getError() %>"><%
                    String errText = j.getError();
                    if (errText.length() > 60) {
                        errText = errText.substring(0, 60) + "…";
                    }
                    out.print(errText.isEmpty() ? "-" : errText);
                %></span>
                <% } %>
            </td>
        </tr>
        <% } %>
        </tbody>
    </table>
    <% } %>
    <div class="hint" style="margin-top:8px">
        任务状态保存在内存中，Tomcat 重启后列表会清空（已导出的文件仍然在输出目录里）。
    </div>
</section>
