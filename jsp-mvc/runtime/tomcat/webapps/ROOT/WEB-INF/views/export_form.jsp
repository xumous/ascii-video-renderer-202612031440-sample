<%--
  export_form.jsp —— 导出参数表单片段。
  职责：提交 POST /export，参数与原版“导出对话框”完全对应：
        输出文件名、编码格式（H.264/HEVC）、封装（MP4/MKV）、帧率、列数、
        质量三档、GPU 加速、保留音频、背景填充。
  为什么参数名与 ExportConfig 字段同名：ExportServlet 里一一对应 setXxx，便于核对。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.MediaRegistry" %>
<%@ page import="com.xumou.xuascii.MediaInfo" %>
<%
    /* 媒体记录。 */
    MediaRegistry.Entry fEntry = (MediaRegistry.Entry) request.getAttribute("entry");
    /* 上下文路径。 */
    String fCtx = request.getContextPath();
    /* 媒体信息（用于显示“源信息”）。 */
    MediaInfo fInfo = fEntry == null ? null : fEntry.getInfo();
    /* 默认列数。 */
    Object fCols = request.getAttribute("columns");
    /* 默认帧率。 */
    Object fFps = request.getAttribute("fps");
    /* 默认输出文件名。 */
    Object fName = request.getAttribute("defaultName");
    /* 具体值：先给默认 300，解析成功再覆盖。 */
    int fColsVal = 300;
    /* 逐个判断，避免把非法字符串直接丢给 parseInt 抛异常。 */
    if (fCols != null) {
        /* 尝试解析。 */
        try {
            /* 正常解析。 */
            fColsVal = Integer.parseInt(String.valueOf(fCols));
        } catch (NumberFormatException e) {
            /* 说明：URL 被手工改动时可能传非数字，这里静默退回默认值。 */
            fColsVal = 300;
        }
    }
    /* 帧率值。 */
    int fFpsVal = fFps == null ? 24 : Integer.parseInt(String.valueOf(fFps));
%>
<%
    /* 计算默认行数与输出尺寸，供“输出信息”一行展示。 */
    int fRows = (fInfo == null || fEntry == null) ? 0 : fEntry.getInfo().rowsFor(fColsVal);
%>
<section class="card">
    <h2>导出字符视频 · 参数</h2>
    <% if (fEntry == null) { %>
    <div class="hint">请先从首页打开一个视频，再进入导出页。</div>
    <% } else { %>
    <%-- 源与输出信息（对应桌面版导出对话框上方的“源/输出信息”）。 --%>
    <table style="margin-bottom:12px">
        <tbody>
        <tr>
            <th style="width:16%">源视频</th>
            <td class="mono"><%= fEntry.getName() %> · <%= fInfo.getSizeText() %> · <%= fInfo.getDurationText() %>
                · <%= fInfo.isHasAudio() ? "有音轨" : "无音轨" %>
            </td>
        </tr>
        <tr>
            <th>输出画面</th>
            <td><%= fColsVal %> 列 × <%= fRows %> 行 → <%= fColsVal * 4 %> × <%= fRows * 8 %> 像素（字符格 4×8）</td>
        </tr>
        <tr>
            <th>输出目录</th>
            <%-- 输出目录固定，下载接口只允许读这里。 --%>
            <td class="mono"><%= request.getAttribute("outputDir") %>
            </td>
        </tr>
        </tbody>
    </table>

    <form method="post" action="<%= fCtx %>/export">
        <%-- 媒体 ID：服务端据此取真实路径，前端无法伪造路径。 --%>
        <input type="hidden" name="id" value="<%= fEntry.getId() %>">
        <div class="row">
            <label for="name">输出文件名</label>
            <%-- 只填文件名，扩展名会按封装格式自动纠正；同名自动加 _1 不覆盖。 --%>
            <input class="path" type="text" id="name" name="name"
                   value="<%= fName == null ? fEntry.getBaseName() + "_ascii.mp4" : fName %>">
        </div>
        <div class="row">
            <label for="codec">编码格式</label>
            <%-- H.264 兼容性最好；HEVC 体积更小。 --%>
            <select id="codec" name="codec">
                <option value="h264">H.264 / AVC</option>
                <option value="hevc">H.265 / HEVC</option>
            </select>
            <%-- 封装格式。 --%>
            <label for="container" style="min-width:70px">封装</label>
            <select id="container" name="container">
                <option value="mp4">MP4（浏览器友好）</option>
                <option value="mkv">MKV（无损封装）</option>
            </select>
            <%-- 质量三档。 --%>
            <label for="quality" style="min-width:70px">质量</label>
            <select id="quality" name="quality">
                <option value="0">高（CRF 18/20）</option>
                <option value="1" selected>中（CRF 23/26）</option>
                <option value="2">低（CRF 28/30）</option>
            </select>
        </div>
        <div class="row">
            <label for="columnsE">列数</label>
            <%-- 列数 10~800。 --%>
            <input type="number" id="columnsE" name="columns" min="10" max="800" value="<%= fColsVal %>">
            <%-- 帧率 1~60。 --%>
            <label for="fpsE" style="min-width:70px">帧率</label>
            <input type="number" id="fpsE" name="fps" min="1" max="60" value="<%= fFpsVal %>">
            <%-- GPU 加速选择。 --%>
            <label for="encoder" style="min-width:80px">GPU 加速</label>
            <select id="encoder" name="encoder">
                <option value="auto" selected>自动（NVENC→QSV→AMF→CPU）</option>
                <option value="cpu">仅 CPU（libx264/libx265）</option>
                <option value="nvenc">NVIDIA NVENC</option>
                <option value="qsv">Intel QuickSync</option>
                <option value="amf">AMD AMF</option>
            </select>
        </div>
        <div class="row">
            <label>保留音频</label>
            <%-- 勾选后 ffmpeg 会用 apad + shortest，让视频长度决定输出长度。 --%>
            <input type="checkbox" id="audio" name="audio" value="1"
                <%= fInfo != null && fInfo.isHasAudio() ? "checked" : "" %>>
            <span class="hint">源视频无音轨时自动忽略</span>
            <%-- 背景填充。 --%>
            <label for="fill" style="min-width:80px">背景填充</label>
            <input type="checkbox" id="fill" name="fill" value="1" checked>
        </div>
        <div class="row" style="margin-top:12px">
            <%-- 主按钮：提交任务，后台线程池立刻开始导出。 --%>
            <button type="submit" class="primary">开始导出</button>
            <%-- 返回播放页。 --%>
            <a class="btn" href="<%= fCtx %>/player?id=<%= fEntry.getId() %>">返回播放</a>
        </div>
        <div class="hint">
            编码器会先用 1 帧黑画面实测，显卡不可用自动回退 CPU；导出过程逐帧写入临时文件，
            成功后原子改名；结束后校验帧数（≥期望 98%）与时长（容差 1.5%），
            任何一项不满足都会判定“导出中断”并删除残缺文件。
        </div>
    </form>
    <% } %>
</section>
