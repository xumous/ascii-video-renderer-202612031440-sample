<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 内置服务器路由脚本
 *
 * 启动命令：php.exe -S 0.0.0.0:17323 -t public public/router.php
 *
 * 作用（PHP 内置服务器的约定）：
 *   * 脚本 `return false` → 服务器自己去处理这个 URL（静态文件直出，最快）；
 *   * 否则继续执行 → 我们把它交给 index.php 统一分发。
 * 这样 /assets/app.js 由服务器直接读文件返回，而 /api/frame 会走 PHP 逻辑。
 */

// 取请求路径部分（去掉 ?query）。
$uri = parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH);
// 解析失败按根路径处理。
if (!is_string($uri) || $uri === '') {
    // 默认根路径。
    $uri = '/';
}

// 只允许访问 public 目录下的真实文件，且必须以 /assets/ 开头（page.php/index.php 不允许直出）。
if ($uri !== '/' && str_starts_with($uri, '/assets/')) {
    // 拼出磁盘路径（去掉查询串，禁止 ..）。
    $file = __DIR__ . str_replace('/', DIRECTORY_SEPARATOR, $uri);
    // 真实路径必须仍在本目录内，杜绝 /assets/../../src/bootstrap.php 之类的穿越。
    $real = realpath($file);
    // 目录本身。
    $base = realpath(__DIR__);
    // 命中文件且没跳出 public 目录，就交给内置服务器直出。
    if ($real !== false && is_file($real) && $base !== false && str_starts_with($real, $base . DIRECTORY_SEPARATOR)) {
        // 返回 false：内置服务器按静态文件处理（自动带 Content-Type 与缓存头）。
        return false;
    }
}

// 其它请求（页面、接口、404）都交给前台入口。
require __DIR__ . DIRECTORY_SEPARATOR . 'index.php';
