<%-- 徐某 ASCII 视频工坊 · JSP 版公共页头（MVC 的 View 片段） --%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<jsp:useBean id="app" class="xyx.web.PageBean" scope="request"/>
<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="utf-8"/>
    <meta name="viewport" content="width=device-width, initial-scale=1"/>
    <title><%= app.getTitle() %>
    </title>
    <link rel="stylesheet" href="style.css"/>
    <link rel="icon" href="App.png"/>
</head>
<body>
<header class="topbar">
    <div class="brand">
        <span class="logo">徐</span>
        <div><h1><%= app.getTitle() %>
        </h1>
            <p>视频 / 图片 → 彩色字符画 · JSP MVC</p></div>
    </div>
    <div class="top-actions">
        <span class="badge" id="ffmpegBadge">检测 FFmpeg…</span>
        <span class="badge ghost"><%= app.getSign() %></span>
    </div>
</header>
