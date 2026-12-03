<%--
  env_info.jsp —— 环境信息片段（ffmpeg 路径、ffprobe、项目目录）。
  职责：让用户一眼看到“程序找到的是哪个 ffmpeg”，避免用到系统里错误的版本。
  数据来源：控制器放入的 ffmpegStatus / ffprobeLine / projectRoot / outputDir 属性。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%
    /* 各属性可能为 null（页面被直接访问时）。 */
    Object ffStatus = request.getAttribute("ffmpegStatus");
    Object ffprobeLine = request.getAttribute("ffprobeLine");
    Object rootAttr = request.getAttribute("projectRoot");
    Object outAttr = request.getAttribute("outputDir");
%>
<section class="card">
    <h2>运行环境</h2>
    <table>
        <tbody>
        <tr>
            <th style="width:16%">ffmpeg</th>
            <%-- 取不到就提示未初始化。 --%>
            <td class="mono"><%= ffStatus == null ? "未初始化（请通过控制器访问）" : ffStatus %>
            </td>
        </tr>
        <tr>
            <th>ffprobe</th>
            <td class="mono"><%= ffprobeLine == null ? "未初始化" : ffprobeLine %>
            </td>
        </tr>
        <tr>
            <th>项目根目录</th>
            <td class="mono"><%= rootAttr == null ? "-" : rootAttr %>
            </td>
        </tr>
        <tr>
            <th>输出目录</th>
            <td class="mono"><%= outAttr == null ? "-" : outAttr %>
            </td>
        </tr>
        </tbody>
    </table>
</section>
