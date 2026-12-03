<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 前端页面模板
 *
 * 只做一件事：输出单页 HTML 骨架（控件 + 画布 + 状态栏）。
 * 真正干活的是 assets/app.js（字符画渲染、拉帧、播放控制、导出交互）。
 * 模板只能被 index.php 引入，直接访问 page.php 会被下面的守卫挡掉。
 */

// 直接访问本文件（例如 /page.php）时不允许输出，避免暴露内部模板。
if (!defined('XU_PAGE_INCLUDE')) {
    // 404 更符合“资源不存在”的语义。
    http_response_code(404);
    // 立即结束。
    exit;
}

// 页面标题带署名人。
$title = XuConfig::APP_NAME . ' · PHP 网页版';
?>
<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="utf-8">
    <!-- 移动端/高分屏按物理像素渲染，字符画才清晰 -->
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title><?= htmlspecialchars($title, ENT_QUOTES, 'UTF-8') ?></title>
    <!-- 样式表：黑底、等宽字体、紧凑控制面板，和桌面版观感一致 -->
    <link rel="stylesheet" href="/assets/style.css">
</head>
<body>
<div class="app">
    <!-- 顶部标题栏：程序名 + 版本 + 署名 -->
    <header class="topbar">
        <div class="brand">
            <span class="logo">徐某</span>
            <span class="title">ASCII 视频渲染器</span>
            <span class="tag">PHP 网页版</span>
        </div>
        <div class="server" id="serverInfo">正在读取 ffmpeg 状态…</div>
    </header>

    <main class="main">
        <!-- 左侧：字符画画布（空状态时显示拖放提示） -->
        <section class="stage" id="stage">
            <!-- 画布实际尺寸 = 列数×4 × 行数×8，由 JS 设置 -->
            <canvas id="canvas" width="1200" height="672"></canvas>
            <!-- 空状态提示层，打开文件后隐藏 -->
            <div class="empty" id="emptyTip">
                <p class="big">把视频拖到这里</p>
                <p>或点击右侧“打开文件”；也支持本地白名单目录路径、静态图片</p>
                <p class="hint" id="rootHint"></p>
            </div>
        </section>

        <!-- 右侧：控制面板 -->
        <aside class="panel">
            <div class="group">
                <button class="primary" id="btnOpen">打开文件</button>
                <!-- 文件选择框隐藏，通过按钮触发 -->
                <input type="file" id="fileInput" accept="video/*,image/*,.mkv,.avi,.wmv,.flv,.m4v,.webm" hidden>
                <div class="pathrow">
                    <input type="text" id="pathInput" placeholder="或填服务端路径，如 测试视频图片\xxx.mp4">
                    <button id="btnOpenPath">打开</button>
                </div>
            </div>

            <div class="group">
                <button id="btnPlay" disabled>▶ 播放</button>
                <button id="btnStop" disabled>■ 停止</button>
            </div>

            <div class="group">
                <button id="btnPng" disabled>保存 PNG</button>
                <button id="btnTxt" disabled>导出 TXT</button>
            </div>

            <hr>

            <div class="row">
                <label for="colRange">列数</label>
                <input type="range" id="colRange" min="10" max="800" value="300">
                <input type="number" id="colNum" min="10" max="800" value="300">
            </div>
            <div class="row">
                <label for="fpsNum">帧率</label>
                <input type="number" id="fpsNum" min="1" max="60" value="24">
                <span class="unit">fps</span>
            </div>
            <div class="row">
                <label for="volRange">音量</label>
                <input type="range" id="volRange" min="0" max="100" value="50">
                <span class="unit" id="volText">50</span>
            </div>
            <div class="row checkrow">
                <label><input type="checkbox" id="fillChk" checked> 背景颜色填充</label>
            </div>

            <hr>

            <!-- 视频导出区：参数 + 进度 + 结果下载 -->
            <details class="export" id="exportBox">
                <summary>导出字符视频</summary>
                <div class="row">
                    <label for="encSel">编码</label>
                    <select id="encSel">
                        <option value="h264" selected>H.264</option>
                        <option value="hevc">HEVC (H.265)</option>
                    </select>
                </div>
                <div class="row">
                    <label for="contSel">封装</label>
                    <select id="contSel">
                        <option value="mp4" selected>MP4</option>
                        <option value="mkv">MKV</option>
                    </select>
                </div>
                <div class="row">
                    <label for="gpuSel">加速</label>
                    <select id="gpuSel">
                        <option value="auto" selected>自动（GPU→CPU）</option>
                        <option value="cpu">仅 CPU</option>
                        <option value="nvenc">NVENC</option>
                        <option value="qsv">QSV</option>
                        <option value="amf">AMF</option>
                    </select>
                </div>
                <div class="row">
                    <label for="qualSel">质量</label>
                    <select id="qualSel">
                        <option value="0">高</option>
                        <option value="1" selected>中</option>
                        <option value="2">低</option>
                    </select>
                </div>
                <div class="row checkrow">
                    <label><input type="checkbox" id="audioChk" checked> 保留音频（apad 修补，防截断）</label>
                </div>
                <div class="row checkrow">
                    <label><input type="checkbox" id="exportFillChk" checked> 导出时填充背景</label>
                </div>
                <div class="row">
                    <label for="nameInput">文件名</label>
                    <input type="text" id="nameInput" placeholder="默认 原文件名_ascii">
                </div>
                <div class="progress">
                    <div class="bar" id="expBar"></div>
                </div>
                <div class="expmsg" id="expMsg">未开始</div>
                <div class="group">
                    <button class="primary" id="btnExport" disabled>开始导出</button>
                    <button id="btnCancelExport" disabled>取消</button>
                </div>
                <div class="result" id="expResult"></div>
            </details>

            <hr>

            <!-- 版本说明：内容与桌面版一致 -->
            <details class="about">
                <summary>版本说明</summary>
                <p><b>V6 字符视频·跨平台·视频/TXT导出（PHP 网页版）</b></p>
                <p>播放：本机 ffmpeg 解码，后台进程按 24fps（可调 1~60）把每一帧缩成
                    列×行的网格，再由浏览器用内嵌图集逐格绘制彩色字符画。</p>
                <p>显示：字符格固定 4×8 像素，行数按原视频宽高比换算，画面比例始终不变；
                    列数 10~800（默认 300）。</p>
                <p>导出视频：解码 → PHP 字符渲染 → 编码双管道；自动尝试 NVENC/QSV/AMF，
                    不可用回退 libx264/libx265；支持 H.264/HEVC、MP4/MKV、三档质量、音频、背景填充。</p>
                <p>长视频修复：音频 <code>-af apad</code> 补静音后再 <code>-shortest</code>，
                    由视频帧数决定结尾；帧数不足期望的 98% 或产物时长偏差超过 1.5% 一律判
                    “导出中断”并删除临时文件；成品原子改名，同名自动加 <code>_1</code>，绝不覆盖。</p>
                <p>署名：徐某</p>
            </details>
        </aside>
    </main>

    <!-- 底部状态栏：左提示、右统计（含署名） -->
    <footer class="statusbar">
        <span id="hint">就绪：请打开视频或图片</span>
        <span id="stat">列 × 行 · 字符 4×8 px · 输出 — × — · 徐某</span>
    </footer>
</div>

<!-- 音频元素：播放原视频声音（Range 输出，音量可调） -->
<audio id="audio" preload="auto"></audio>

<!-- 前端逻辑（内嵌图集 + Canvas 渲染 + 接口调用） -->
<script src="/assets/app.js"></script>
</body>
</html>
