<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 前台入口（front controller）
 *
 * 所有请求都从这里进入（public/router.php 会把非静态文件转发过来）：
 *   * /api/*  → XuApi::handle 走 JSON / 二进制接口；
 *   * 其它    → 输出单页应用 page.php。
 *
 * 为什么用 front controller：内置服务器的路由能力只有“文件存在就直接给”，
 * 有了这一层才能同时服务静态资源、接口和页面。
 */

// 加载引导（自动加载 + 目录保证 + 异常处理）。
require dirname(__DIR__) . DIRECTORY_SEPARATOR . 'src' . DIRECTORY_SEPARATOR . 'bootstrap.php';

// 关闭输出缓冲，帧/音频流式输出才不会被攒在内存里再一次性发出。
while (ob_get_level() > 0) {
    // 逐层关闭（start.ps1 里没有开启，但外部可能通过 php.ini 打开）。
    ob_end_clean();
}

// 取请求路径（不含查询串）。
$path = parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH);
// 解析失败按根路径处理。
if (!is_string($path) || $path === '') {
    // 兜底成 "/"。
    $path = '/';
}

// 接口请求：交给 XuApi 统一分发（返回值自己写响应头）。
if (str_starts_with($path, '/api/')) {
    // 接口不缓存，且允许跨域（本机调试时前端可能从别的端口访问）。
    header('Cache-Control: no-store');
    // 分发。
    XuApi::handle($path);
    // 结束请求。
    exit;
}

// 浏览器自动请求的图标，直接给 204，省得日志里全是 404。
if ($path === '/favicon.ico') {
    // 无内容。
    http_response_code(204);
    // 结束。
    exit;
}

// 只把根路径当单页应用入口，其它路径一律 404（避免暴露内部文件）。
if ($path !== '/' && $path !== '/index.php') {
    // 404 状态。
    http_response_code(404);
    // 简单文本提示。
    header('Content-Type: text/plain; charset=utf-8');
    // 输出。
    echo '404 Not Found';
    // 结束。
    exit;
}

// 标记“模板被正常引入”，page.php 用这个常量防止被直接访问。
define('XU_PAGE_INCLUDE', true);
// 页面不缓存，改代码后刷新即可看到效果。
header('Cache-Control: no-store');
// 内容类型。
header('Content-Type: text/html; charset=utf-8');
// 输出页面模板。
require __DIR__ . DIRECTORY_SEPARATOR . 'page.php';
