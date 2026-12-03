<%--
  about.jsp —— 关于页视图（对应桌面版的“关于”对话框）。
  控制器：com.xumou.xuascii.web.AboutServlet（GET /about）。
  内容：版本说明、渲染算法要点、图集信息、运行环境、署名。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="java.util.List" %>
<%@ page import="com.xumou.xuascii.XuMouAsciiEngine" %>
<%
    /* 页面标题。 */
    request.setAttribute("pageTitle", "关于");
    /* 各属性（可能为空）。 */
    Object aboutDetail = request.getAttribute("versionDetail");
    /* 图集字符顺序。 */
    Object aboutOrder = request.getAttribute("atlasOrder");
    /* 图集字节数。 */
    Object aboutBytes = request.getAttribute("atlasBytes");
    /* Java 版本。 */
    Object aboutJava = request.getAttribute("javaVersion");
    /* 容器版本。 */
    Object aboutServer = request.getAttribute("serverInfo");
    /* 工具路径明细。 */
    @SuppressWarnings("unchecked")
    List<String> aboutTools = (List<String>) request.getAttribute("toolStatus");
%>
<jsp:include page="/WEB-INF/views/header.jsp"/>

<section class="card">
    <h2>关于 · <%= XuMouAsciiEngine.styleName() %>
    </h2>
    <%-- white-space:pre-line 保留版本说明里的换行，避免挤成一坨。 --%>
    <div style="white-space:pre-line"><%= aboutDetail == null ? XuMouAsciiEngine.styleDetail() : aboutDetail %>
    </div>
</section>

<section class="card">
    <h2>渲染算法（与所有平台版本逐像素一致）</h2>
    <ol>
        <li><b>图集</b>：可打印 ASCII 32~126 共 95 个字符，等宽粗体，6 倍超采样绘制后
            LANCZOS 缩到 4×8；alpha 均值即墨量 coverage，按墨量升序排序。
        </li>
        <li><b>亮度</b>：<code>luma = (0.2126R + 0.7152G + 0.0722B) / 255</code>（Rec.709）。</li>
        <li><b>查表</b>：<code>target = min(luma*255, 255)</code>，取 coverage ≤ target 的最后一个字符。</li>
        <li><b>行数</b>：<code>rows = round(cols * srcH * 4 / (srcW * 8))</code>，至少 1 行，保证比例不变。</li>
        <li><b>前景</b>：<code>wantFg = min(1, luma + 0.26)</code>，按色相缩放得到 fg。</li>
        <li><b>背景</b>：填充开启时 <code>bgY = clamp((luma - cov*wantFg)/(1-cov), 0, 1)</code>，否则纯黑。</li>
        <li><b>合成</b>：<code>pixel = bg + (fg - bg) * maskAlpha</code>，输出不透明 RGB。</li>
    </ol>
    <div class="hint">
        图集顺序（从最淡到最浓）：<span class="mono"><%= aboutOrder == null ? "-" : aboutOrder %></span>
    </div>
    <div class="hint">图集 blob 大小：<%= aboutBytes == null ? "-" : aboutBytes %> 字节（95×32 蒙版 + 95 字符 + 256
        查找表）。
    </div>
</section>

<section class="card">
    <h2>运行环境</h2>
    <table>
        <tbody>
        <tr>
            <th style="width:18%">Java</th>
            <%-- JVM 版本，排查“JDK 太老”问题时很关键。 --%>
            <td class="mono"><%= aboutJava == null ? System.getProperty("java.version") : aboutJava %>
            </td>
        </tr>
        <tr>
            <th>容器</th>
            <%-- Tomcat 版本。 --%>
            <td class="mono"><%= aboutServer == null ? getServletContext().getServerInfo() : aboutServer %>
            </td>
        </tr>
        <%
            /* 逐行输出 ffmpeg / ffprobe 路径。 */
            if (aboutTools != null) {
                /* 遍历工具状态。 */
                for (String line : aboutTools) {
        %>
        <tr>
            <th>工具</th>
            <td class="mono"><%= line %>
            </td>
        </tr>
        <% }
        }
        %>
        <tr>
            <th>项目根目录</th>
            <%-- 项目根目录，便于定位 output/ 与 uploads/。 --%>
            <td class="mono"><%= request.getAttribute("projectRoot") %>
            </td>
        </tr>
        </tbody>
    </table>
</section>

<section class="card">
    <h2>技术栈与目录</h2>
    <div>
        JSP + Servlet MVC：Servlet/Filter 做控制器，JSP 做视图，JavaBean + DAO 封装
        <code>MediaProbe</code>（探测）、<code>XuMouAsciiEngine</code>（渲染）、
        <code>VideoExporter</code>（导出）。部署形态为 WAR，监听 <code>0.0.0.0:17324</code>。
    </div>
</section>

<jsp:include page="/WEB-INF/views/footer.jsp"/>
