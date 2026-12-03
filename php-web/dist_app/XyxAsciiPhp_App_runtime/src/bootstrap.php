<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 启动引导
 *
 * 所有入口（public/index.php、src/bin/*_worker.php）都先 require 本文件，
 * 作用是：定义根路径常量 → 注册类自动加载 → 建目录 → 统一异常处理。
 * 这样后台 CLI worker 和网页请求走的是完全相同的代码，不会出现两套逻辑。
 */

// XU_ROOT = php-web 目录的绝对路径；dirname(__DIR__) 是因为本文件在 php-web/src 下。
define('XU_ROOT', dirname(__DIR__));

// 注册 PSR-4 风格的简化自动加载：类名即文件名（XuAtlas → src/XuAtlas.php）。
spl_autoload_register(static function (string $class): void {
    // 只接管本项目自己的类，别去碰 PHP 内置类或第三方类。
    if (strncmp($class, 'Xu', 2) !== 0) {
        // 不是 Xu 开头的直接返回，让其它加载器接手。
        return;
    }
    // 类文件路径：src/<类名>.php，和类名一一对应，改类名就要改文件名。
    $file = __DIR__ . DIRECTORY_SEPARATOR . $class . '.php';
    // 存在才加载，避免 include 一个不存在的路径产生警告。
    if (is_file($file)) {
        // require_once 保证同一个类不会被重复定义。
        require_once $file;
    }
});

// 建目录要在加载配置之后：XuConfig::ensureDirs 依赖 XU_ROOT。
XuConfig::ensureDirs();

// 统一把 PHP 警告升级成异常：管道写失败、文件被占用这类问题必须能中断导出，
// 否则就会出现原版那种“截断了还报完成”的假成功。
set_error_handler(static function (int $severity, string $message, string $file = '', int $line = 0): bool {
    // 被 @ 抑制的错误（error_reporting() 为 0）按调用者意愿忽略。
    if (!(error_reporting() & $severity)) {
        // 返回 true 表示“已处理”，PHP 不再走默认处理。
        return true;
    }
    // 把警告/通知抛成异常，调用方用 try/catch 就能统一收口。
    throw new ErrorException($message, 0, $severity, $file, $line);
});

// 未捕获异常统一转换：网页请求返回 JSON 错误，CLI worker 写状态文件后退出。
set_exception_handler(static function (Throwable $e): void {
    // 先落日志，排查线上问题全靠这份日志。
    error_log('[xu-web] ' . get_class($e) . ': ' . $e->getMessage() . ' @ ' . $e->getFile() . ':' . $e->getLine());
    // 只在网页 SAPI 下输出 JSON，CLI 模式下 stderr 已经进日志了。
    if (PHP_SAPI !== 'cli') {
        // 已经输出过响应头就不能再改，做个防护。
        if (!headers_sent()) {
            // 500 表示服务端处理失败。
            http_response_code(500);
            // 统一 JSON 结构，前端好判断。
            header('Content-Type: application/json; charset=utf-8');
        }
        // 返回错误信息（不含堆栈，避免泄露本机路径细节给局域网友好用户）。
        echo json_encode(['ok' => false, 'error' => $e->getMessage()], JSON_UNESCAPED_UNICODE);
    }
});
