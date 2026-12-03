<%--
  form_open.jsp —— 本地路径表单片段（首页右侧卡片）。
  职责：POST 到 /open，把“项目内的相对路径或绝对路径”交给 OpenServlet 校验后打开。
  为什么要这个入口：本机自用场景下视频往往几十 GB，上传太慢；
  服务端直接读项目目录内的文件更快，但必须经过 PathGuard 白名单校验，防止越权读文件。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%
    /* 上下文路径。 */
    String openCtx = request.getContextPath();
    /* 默认示例路径：本仓库自带一个测试视频，直接给用户填好更省事。 */
    String samplePath = "测试视频图片\\世界很温柔—《龙族》上杉绘梨衣~1.mp4";
%>
<section class="card">
    <h2>2. 打开项目内文件（无需上传）</h2>
    <form method="post" action="<%= openCtx %>/open">
        <div class="row">
            <label for="path">文件路径</label>
            <%-- 宽输入框：路径可能很长，用 monospace 字体便于核对。 --%>
            <input class="path" type="text" id="path" name="path"
                   placeholder="相对项目根目录，例如 <%= samplePath %>"
                   value="<%= samplePath %>">
            <%-- 提交后由 OpenServlet 校验并跳转。 --%>
            <button type="submit" class="primary">打开</button>
        </div>
        <div class="hint">
            允许的目录：项目根目录、<code>uploads/</code>、<code>output/</code>、<code>shared/</code>
            （可在 <code>WEB-INF/xu-config.properties</code> 的 <code>allow.dirs</code> 中追加）。
            相对路径按项目根目录解析，绝对路径必须落在白名单内。
        </div>
    </form>
</section>
