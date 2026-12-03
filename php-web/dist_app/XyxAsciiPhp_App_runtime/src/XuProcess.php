<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 后台进程启动器
 *
 * 为什么需要后台进程：PHP 内置服务器一个进程只处理一个请求，如果“解码视频”或“导出视频”
 * 直接在请求里做，进度轮询接口永远排不上队（自己把自己锁死）。所以真正的重活交给
 * php.exe CLI 运行 src/bin/*_worker.php，网页只负责读写状态文件。
 *
 * 为什么用 popen('start ...") 而不是 proc_open：
 *   proc_open 的进程句柄在请求结束时会被 PHP 回收，而回收会调用 proc_close 从而
 *   “等待子进程结束”，等于把长任务又同步等了回来。`start /B` 由 cmd.exe 派生后立刻返回，
 *   PHP 这边 pclose 不会等待真正的 worker，才真正做到“后台”。
 */
final class XuProcess
{
    /**
     * 启动一个脱离当前请求的后台 PHP 进程。
     *
     * @param string $script 脚本绝对路径（src/bin/*_worker.php）
     * @param array $args 传给脚本的参数（配置 JSON 路径等）
     * @param string $workDir 工作目录（保证相对路径解析一致）
     * @return bool 是否成功派发
     */
    public static function spawnPhp(string $script, array $args, string $workDir): bool
    {
        // 用随包运行时里的 php.exe，保证版本与网页端一致。
        $php = XuConfig::phpBinary();
        // 先拼好“php + 脚本 + 参数”的转义片段。
        $parts = [escapeshellarg($php), escapeshellarg($script)];
        // 逐个追加参数（配置路径都是绝对路径且可能含中文，必须转义）。
        foreach ($args as $a) {
            // 统一转成字符串再转义。
            $parts[] = escapeshellarg((string)$a);
        }
        // Windows 用 start /B 派生，立即返回。
        if (PHP_OS_FAMILY === 'Windows') {
            // /B 不新开窗口；/D 指定工作目录；开头的 "" 是窗口标题占位（start 的语法要求）。
            $cmd = 'start "" /B /D ' . escapeshellarg($workDir) . ' ' . implode(' ', $parts);
            // popen 走 cmd.exe，start 会立刻退出，所以 pclose 不会阻塞。
            $handle = @popen($cmd, 'r');
            // 启动失败（极少见）返回 false，由调用方报错。
            if ($handle === false) {
                // 报告失败。
                return false;
            }
            // 立即关闭句柄；worker 已经在独立进程里继续跑。
            pclose($handle);
            // 派发成功。
            return true;
        }
        // 类 Unix：nohup + 后台符号，标准输出丢弃（worker 自己会写日志文件）。
        $cmd = 'nohup ' . implode(' ', $parts) . ' > /dev/null 2>&1 &';
        // 同样用 popen 派发。
        $handle = @popen($cmd, 'r');
        // 失败返回 false。
        if ($handle === false) {
            // 报告失败。
            return false;
        }
        // 关闭句柄，让 shell 自行回收。
        pclose($handle);
        // 派发成功。
        return true;
    }
}
