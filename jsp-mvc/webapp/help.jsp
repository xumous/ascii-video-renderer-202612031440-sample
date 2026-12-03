<%--
  help.jsp —— 帮助页视图。
  控制器：com.xumou.xuascii.web.HelpServlet（GET /help）。
  内容：使用步骤、快捷键、常见问题（ffmpeg 缺失、长视频校验、同名不覆盖、Tomcat 部署）。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="java.util.List" %>
<%@ page import="com.xumou.xuascii.XuMouAsciiEngine" %>
<%
    /* 页面标题。 */
    request.setAttribute("pageTitle", "帮助");
    /* 工具状态明细。 */
    @SuppressWarnings("unchecked")
    List<String> helpTools = (List<String>) request.getAttribute("toolStatus");
%>
<jsp:include page="/WEB-INF/views/header.jsp"/>

<section class="card">
    <h2>使用步骤</h2>
    <ol>
        <li>首页上传视频/图片，或填写项目内路径（例如 <code>测试视频图片\世界更大~1.mp4</code>）后点“打开”。</li>
        <li>播放页点“▶ 播放”（或按空格）开始，画面实时变成彩色字符画，声音同步输出。</li>
        <li>拖动“列数”滑块（10~800）改变清晰度；拖动“帧率”改变刷新率；拖动“音量”控制声音。</li>
        <li>需要纯黑底效果就取消“背景填充”；需要整块字符块效果就勾上。</li>
        <li>“保存 PNG”“导出 TXT”导出当前画面；“导出视频…”进入参数页导出整段字符视频。</li>
    </ol>
</section>

<section class="card">
    <h2>快捷键</h2>
    <table>
        <tbody>
        <tr>
            <th style="width:24%">空格</th>
            <td>播放 / 暂停</td>
        </tr>
        <tr>
            <th>Esc</th>
            <td>停止（回到开头并清屏）</td>
        </tr>
        <tr>
            <th>滑块方向键</th>
            <td>聚焦滑块后可用左右键微调列数 / 帧率 / 音量</td>
        </tr>
        </tbody>
    </table>
</section>

<section class="card">
    <h2>常见问题</h2>

    <h3>1. 提示“未找到 ffmpeg”</h3>
    <div>
        网页版靠本机 ffmpeg 完成抽帧与编码。请把 ffmpeg/ffprobe 放到
        <code>&lt;项目&gt;\ffmpeg\bin\</code>（或本仓库的 <code>shared\ffmpeg\bin\</code>），
        或设置环境变量 <code>XU_FFMPEG</code> 指向 ffmpeg.exe。当前探测结果：
        <div class="mono" style="margin-top:6px">
            <%
                /* 逐行显示 ffmpeg/ffprobe 路径，便于用户确认识别到的是哪一个。 */
                if (helpTools != null) {
                    /* 遍历输出。 */
                    for (String line : helpTools) {
                        out.print(line + "<br>");
                    }
                }
            %>
        </div>
    </div>

    <h3>2. 导出提示“导出中断：只得到 N 帧”</h3>
    <div>
        这是长视频修复的保护机制：解码出的帧数少于“时长×帧率”的 98% 就判定不完整，
        程序会删除临时文件并明确报错，而不是像旧版本那样把半个文件当成结果。
        常见原因是磁盘空间不足、源文件损坏，或 GPU 编码器中途失败（可改用“仅 CPU”重试）。
    </div>

    <h3>3. 导出结果时长与源视频不一致（少量偏差）</h3>
    <div>
        音频用 <code>-af apad</code> + <code>-shortest</code>，输出长度由<b>视频帧数</b>决定；
        完成后会用 ffprobe 二次校验时长，容差 1.5%（且至少 0.5 秒），超出即判失败并删除文件。
    </div>

    <h3>4. 同名文件会不会被覆盖？</h3>
    <div>
        不会。导出先写同目录下的隐藏临时文件（<code>.名字-ascii-随机码.ext</code>），
        校验通过后再原子改名；目标已存在时自动追加 <code>_1</code>、<code>_2</code>…
    </div>

    <h3>5. 为什么视频画面是空白的？</h3>
    <div>
        浏览器对视频编码支持有限：MKV/HEVC/AVI 等格式可能无法在 <code>&lt;video&gt;</code> 里解码。
        播放页依赖浏览器解码，<b>导出不受影响</b>（导出由 ffmpeg 完成）。
        需要预览这类格式时，建议先用 ffmpeg 转成 H.264 的 MP4。
    </div>

    <h3>6. 服务端口与部署</h3>
    <div>
        本版本监听 <code>0.0.0.0:17324</code>。用 <code>build.ps1</code> 编译打包，
        <code>start.ps1</code> 启动内嵌的 Tomcat 9；产物是 <code>dist/xu-ascii.war</code>，
        也可以直接丢进任意 Tomcat 9 的 <code>webapps</code>。
    </div>
</section>

<section class="card">
    <h2>版本说明</h2>
    <div style="white-space:pre-line"><%= XuMouAsciiEngine.styleDetail() %>
    </div>
</section>

<jsp:include page="/WEB-INF/views/footer.jsp"/>
