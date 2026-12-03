<%--
  export_progress.jsp —— 导出进度片段。
  职责：显示进度条、百分比、帧数、状态徽标、编码器/耗时/输出名、错误信息、下载与取消按钮。
  数据来源：控制器放入的 job（ExportJob），可能为 null（还没开始导出）。
  更新方式：export.js 每 800ms 轮询 /api/export/status 后刷新这些元素的文本/宽度。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.ExportJob" %>
<%
    /* 当前任务（可能为空）。 */
    ExportJob pgJob = (ExportJob) request.getAttribute("job");
    /* 上下文路径。 */
    String pgCtx = request.getContextPath();
%>
<section class="card">
    <h2>导出进度</h2>
    <% if (pgJob == null) { %>
    <%-- 还没有提交任务：提示用户填好参数后点“开始导出”。 --%>
    <div class="hint">尚未提交导出任务。填好上面的参数，点“开始导出”即可。</div>
    <% } else { %>
    <div class="row">
        <span class="badge <%= pgJob.getState() %>" id="jobState"><%= pgJob.getStateText() %></span>
        <span class="hint" id="jobMeta">
            编码器：<%= pgJob.getEncoder().isEmpty() ? "-" : pgJob.getEncoder() %>
            · 耗时：<%= Math.round(pgJob.getElapsedSeconds() * 10) / 10.0 %> 秒
            · 输出：<%= pgJob.getOutputPath().isEmpty() ? "-" : new java.io.File(pgJob.getOutputPath()).getName() %>
        </span>
    </div>
    <%-- 进度条：宽度由脚本按 percent 设置。 --%>
    <div class="progress">
        <div id="progressBar" style="width:<%= pgJob.getPercent() %>%"></div>
    </div>
    <div class="row" style="margin-bottom:4px">
        <%-- 百分比。 --%>
        <span class="value" id="progressPercent"><%= pgJob.getPercent() %>%</span>
        <%-- 帧数。 --%>
        <span class="hint" id="progressFrames"><%= pgJob.getFrames() %> / <%= pgJob.getExpected() %> 帧</span>
        <span style="flex:1"></span>
        <%-- 取消按钮：导出中可点，结束后脚本会禁用。 --%>
        <button class="danger" id="btnCancel" <%= pgJob.isFinished() ? "disabled" : "" %>>取消导出</button>
        <%-- 下载按钮：只有成功才有链接，否则隐藏。 --%>
        <a class="btn primary" id="downloadLink" style="<%= pgJob.isDone() ? "" : "display:none" %>"
           href="<%= pgCtx %>/download?job=<%= pgJob.getId() %>">下载字符视频</a>
    </div>
    <%-- 状态说明（“正在渲染第 N 帧”）。 --%>
    <div class="hint" id="progressMessage"><%= pgJob.getMessage() %>
    </div>
    <%-- 错误信息：失败时显示（“导出中断”“时长异常”会出现在这里）。 --%>
    <div class="error-bar" id="jobError"
         style="<%= pgJob.getError().isEmpty() ? "display:none" : "" %>"><%= pgJob.getError() %>
    </div>
    <%-- 参数回显：便于确认本次导出用了什么设置。 --%>
    <div class="hint mono" style="margin-top:6px">参数：<%= pgJob.getConfig().summary() %>
    </div>
    <% } %>
</section>
<%-- 只有确实有任务时才加载轮询脚本。 --%>
<% if (pgJob != null) { %>
<script src="<%= pgCtx %>/js/export.js"></script>
<script>
    // 启动轮询：800ms 一次，任务结束自动停止。
    XuExport.init('<%= pgJob.getId() %>', '<%= pgCtx %>');
</script>
<% } %>
