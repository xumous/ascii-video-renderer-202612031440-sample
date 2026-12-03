<%--
  header.jsp —— 公共头部视图片段（被各页面用 <jsp:include> 引入）。
  职责：输出 <html><head> 与顶部导航，统一字符集、样式表、站点标题。
  为什么单独拆出来：4 个页面都要这段，重复写容易出现 charset 不一致导致中文乱码。
  署名：徐某。
--%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="com.xumou.xuascii.XuMouAsciiEngine" %>
<%
    /* 上下文路径：应用部署成 ROOT 时为空串，部署成 /xu-ascii 时是 "/xu-ascii"。 */
    String ctxPath = request.getContextPath();
    /* 页面标题：各页面可先设置 pageTitle 属性，没有就用版本名。 */
    Object titleAttr = request.getAttribute("pageTitle");
    /* 标题最终文本。 */
    String pageTitleText = titleAttr == null ? XuMouAsciiEngine.styleName() : String.valueOf(titleAttr);
%>
<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="UTF-8">
    <%-- 移动端/窄屏自适应：不写这一行浏览器会按 980px 虚拟宽度渲染。 --%>
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title><%= pageTitleText %> · 徐某 ASCII 字符视频（JSP MVC）</title>
    <%-- 统一样式表（深色主题、等宽字体、卡片布局）。 --%>
    <link rel="stylesheet" href="<%= ctxPath %>/css/xu.css">
    <%-- 站点图标复用根目录 App.ico（若未部署则浏览器静默 404，不影响功能）。 --%>
    <link rel="icon" href="<%= ctxPath %>/favicon.ico">
</head>
<body>
<header class="top">
    <h1>徐某 ASCII 字符视频 <span class="brand">JSP + Servlet MVC</span></h1>
    <nav>
        <%-- 首页：上传/打开入口。 --%>
        <a href="<%= ctxPath %>/">首页</a>
        <%-- 任务列表：查看导出进度与下载。 --%>
        <a href="<%= ctxPath %>/jobs">导出任务</a>
        <%-- 帮助：常见问题。 --%>
        <a href="<%= ctxPath %>/help">帮助</a>
        <%-- 关于：版本与算法说明。 --%>
        <a href="<%= ctxPath %>/about">关于</a>
    </nav>
</header>
<main>
