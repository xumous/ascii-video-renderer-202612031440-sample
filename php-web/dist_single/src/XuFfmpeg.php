<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— ffmpeg 定位与命令执行
 *
 * 设计要点（对应 SPEC 第 1 节第 11 条）：
 *   * 按“环境变量 → 程序目录 → 项目 shared → 常见安装目录 → PATH”的顺序找 ffmpeg/ffprobe，
 *     保证随程序分发的二进制优先，其次是系统安装；
 *   * 探测类命令用带超时的 proc_open 执行，避免一个坏文件把单线程内置服务器卡死；
 *   * 编码器“能不能用”必须实测（1 帧黑画面真编码一遍），只看 -encoders 列表会被驱动坑。
 */
final class XuFfmpeg
{
    /** 探测类命令的公共参数：不打印横幅、不从标准输入读命令。 */
    public const BASE_FLAGS = ['-hide_banner', '-nostdin'];
    /** 找到的 ffmpeg 绝对路径缓存（null 表示还没找过）。 */
    private static ?string $ffmpeg = null;
    /** 找到的 ffprobe 绝对路径缓存。 */
    private static ?string $ffprobe = null;

    /** 定位 ffprobe；优先与 ffmpeg 同目录，保证版本匹配。 */
    public static function ffprobe(): string
    {
        // 已缓存直接返回。
        if (self::$ffprobe === null) {
            // 先拿 ffmpeg 路径，按同目录找。
            $ff = self::ffmpeg();
            // 同目录下的 ffprobe 最可信。
            if ($ff !== '' && strpbrk($ff, "\\/") !== false) {
                // 拼出同目录 ffprobe 路径。
                $sibling = dirname($ff) . DIRECTORY_SEPARATOR . 'ffprobe' . self::exeSuffix();
                // 存在就直接用。
                if (is_file($sibling)) {
                    // 归一化并缓存。
                    self::$ffprobe = realpath($sibling) ?: $sibling;
                    // 直接返回，跳过后面的查找。
                    return self::$ffprobe;
                }
            }
            // 同目录没有就按通用规则找。
            self::$ffprobe = self::findTool('ffprobe');
        }
        // 返回缓存结果。
        return self::$ffprobe;
    }

    /** 定位 ffmpeg（结果缓存，避免每个请求都遍历目录）。 */
    public static function ffmpeg(): string
    {
        // 第一次调用才真正查找。
        if (self::$ffmpeg === null) {
            // 查找并缓存。
            self::$ffmpeg = self::findTool('ffmpeg');
        }
        // 返回缓存结果（可能是空串）。
        return self::$ffmpeg;
    }

    /** 在候选目录和 PATH 中查找工具，返回绝对路径（找不到返回空串）。 */
    private static function findTool(string $name): string
    {
        // 补上平台后缀。
        $file = $name . self::exeSuffix();
        // 逐个候选目录试。
        foreach (self::candidateDirs() as $dir) {
            // 拼出完整路径。
            $path = rtrim($dir, "\\/") . DIRECTORY_SEPARATOR . $file;
            // 命中就立即返回绝对路径。
            if (is_file($path)) {
                // realpath 归一化，后续做白名单/去重都方便。
                return realpath($path) ?: $path;
            }
        }
        // 最后交给 PATH：直接返回裸名字，proc_open 时会由系统解析。
        // 为什么要“试探”而不是直接返回：没装的机器上要能明确报告“未找到 ffmpeg”。
        $probe = self::run([$name, '-version'], 8.0);
        // 退出码 0 且输出里有版本字样，才认为 PATH 里真的存在。
        if ($probe['rc'] === 0 && stripos($probe['out'] . $probe['err'], 'version') !== false) {
            // 裸名字也能执行，返回它即可。
            return $name;
        }
        // 彻底没找到。
        return '';
    }

    /** 可执行文件后缀：Windows 需要 .exe，其它平台为空。 */
    private static function exeSuffix(): string
    {
        // PHP_OS_FAMILY 是 PHP 8 提供的清晰判断，比 PHP_OS 字符串可靠。
        return PHP_OS_FAMILY === 'Windows' ? '.exe' : '';
    }

    /** 按优先级列出可能存放 ffmpeg 的目录。 */
    private static function candidateDirs(): array
    {
        // php-web 根目录。
        $web = XuConfig::webRoot();
        // 项目根目录（php-web 的上一级）。
        $proj = XuConfig::projectRoot();
        // 先写默认候选，顺序就是优先级。
        $dirs = [
            $web . DIRECTORY_SEPARATOR . 'ffmpeg',                       // 随 php-web 分发的 ffmpeg
            $web . DIRECTORY_SEPARATOR . 'ffmpeg' . DIRECTORY_SEPARATOR . 'bin', // 多一层 bin 的发行版
            $proj . DIRECTORY_SEPARATOR . 'shared' . DIRECTORY_SEPARATOR . 'ffmpeg', // 全平台共用的 ffmpeg
            $proj . DIRECTORY_SEPARATOR . 'shared' . DIRECTORY_SEPARATOR . 'ffmpeg' . DIRECTORY_SEPARATOR . 'bin',
            $proj . DIRECTORY_SEPARATOR . 'ffmpeg',                      // 项目根下的 ffmpeg
            $web,                                                        // php-web 根（有的人直接把 exe 拷进来）
            $web . DIRECTORY_SEPARATOR . 'bin',
        ];
        // 环境变量优先级最高，便于批处理临时指定一套。
        $env = getenv('XU_FFMPEG');
        // 只有非空才处理。
        if (is_string($env) && $env !== '') {
            // 指向文件时取其目录，指向目录时直接用。
            $dirs = array_merge([is_file($env) ? dirname($env) : $env], $dirs);
        }
        // Windows 常见安装位置；Linux 上这些目录不存在，is_file 会自动跳过。
        $dirs[] = 'C:' . DIRECTORY_SEPARATOR . 'ffmpeg' . DIRECTORY_SEPARATOR . 'bin';
        // 64 位程序默认安装位置。
        $dirs[] = 'C:' . DIRECTORY_SEPARATOR . 'Program Files' . DIRECTORY_SEPARATOR . 'ffmpeg' . DIRECTORY_SEPARATOR . 'bin';
        // Linux/macOS 常见位置。
        $dirs[] = '/usr/bin';
        // 用户自编译安装位置。
        $dirs[] = '/usr/local/bin';
        // 返回候选目录列表。
        return $dirs;
    }

    /**
     * 同步执行命令并返回 ['rc'=>退出码, 'out'=>stdout, 'err'=>stderr]。
     *
     * 为什么不用 exec()：exec 无法设超时，遇到坏文件/坏网络路径会把内置服务器永久卡住；
     * 这里用 proc_open + stream_select 边读边等，超时就杀进程，保证接口一定能返回。
     */
    public static function run(array $args, float $timeout = 30.0): array
    {
        // 组装命令行。
        $cmd = self::buildCommand($args);
        // 三个管道：stdin 关闭（ffmpeg 不需要交互），stdout/stderr 收回来。
        $spec = [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']];
        // proc_open 失败（命令不存在等）直接返回失败，不抛异常。
        $proc = @proc_open($cmd, $spec, $pipes);
        // 资源无效说明启动失败。
        if (!is_resource($proc)) {
            // 空输出 + -1 退出码，调用方按失败处理。
            return ['rc' => -1, 'out' => '', 'err' => '无法启动进程：' . $args[0]];
        }
        // 立刻关掉 stdin，防止 ffmpeg 等输入而挂住。
        fclose($pipes[0]);
        // stdout 非阻塞，才能同时读两个管道而不互相卡死。
        stream_set_blocking($pipes[1], false);
        // stderr 同样非阻塞。
        stream_set_blocking($pipes[2], false);
        // 输出缓冲。
        $out = '';
        // 错误缓冲。
        $err = '';
        // 截止时间（秒），到点强杀。
        $deadline = microtime(true) + $timeout;
        // 退出码默认 -1。
        $rc = -1;
        // 主循环：读数据 + 检查是否结束。
        while (true) {
            // 取进程状态（注意 exitcode 只在第一次 running=false 时有效）。
            $status = proc_get_status($proc);
            // 等两个管道中任意一个有数据，最多等 0.2 秒。
            $read = [$pipes[1], $pipes[2]];
            // stream_select 需要引用变量占位，传 null 更省事，但老版本要求变量。
            $write = null;
            // 异常管道我们用不到。
            $except = null;
            // select 返回可读流数量；0 表示超时。
            $ready = @stream_select($read, $write, $except, 0, 200000);
            // 有可读流就全部读干净。
            if ($ready > 0) {
                // 逐个流读取。
                foreach ($read as $stream) {
                    // 一次读 64KB，循环直到读空。
                    while (($chunk = fread($stream, 65536)) !== false && $chunk !== '') {
                        // stdout 归入 out。
                        if ($stream === $pipes[1]) {
                            // 追加标准输出。
                            $out .= $chunk;
                        } else {
                            // 追加错误输出（ffmpeg -i 的信息其实都在 stderr）。
                            $err .= $chunk;
                        }
                    }
                }
            }
            // 进程结束：把残留数据读完再取退出码。
            if (!$status['running']) {
                // 收尾读 stdout。
                $out .= (string)stream_get_contents($pipes[1]);
                // 收尾读 stderr。
                $err .= (string)stream_get_contents($pipes[2]);
                // 退出码取第一次拿到的值。
                $rc = (int)$status['exitcode'];
                // 结束循环。
                break;
            }
            // 超时保护：杀掉进程，返回 -1。
            if (microtime(true) > $deadline) {
                // 强杀，避免僵尸进程。
                @proc_terminate($proc, 9);
                // 记录一条便于排查的信息。
                $err .= "\n[超时] 命令执行超过 {$timeout} 秒已终止";
                // 结束循环。
                break;
            }
        }
        // 关闭管道。
        fclose($pipes[1]);
        // 关闭错误管道。
        fclose($pipes[2]);
        // 回收进程句柄。
        @proc_close($proc);
        // 返回统一结构。
        return ['rc' => $rc, 'out' => $out, 'err' => $err];
    }

    /** 把参数数组拼成一条命令行字符串（Windows 下由 cmd.exe 解析）。 */
    public static function buildCommand(array $args): string
    {
        // 每个参数单独转义，避免中文路径、空格、括号把命令拆坏。
        $parts = [];
        // 逐个转义。
        foreach ($args as $a) {
            // escapeshellarg 在 Windows 上用双引号包裹并处理内部引号。
            $parts[] = escapeshellarg((string)$a);
        }
        // 用空格连接成完整命令。
        return implode(' ', $parts);
    }

    /** 用 1 帧黑画面实测编码器是否真的可用（比查 -encoders 列表可靠）。 */
    public static function probeEncoder(string $encoder, int $width, int $height): bool
    {
        // 拿到 ffmpeg 路径。
        $ff = self::ffmpeg();
        // 没 ffmpeg 直接判不可用。
        if ($ff === '') {
            // 返回 false，调用方会回退 CPU 编码器。
            return false;
        }
        // 造 0.1 秒黑画面，编码 1 帧到 null 输出，只要能跑通就说明编码器可用。
        $res = self::run([
            $ff,
            ...self::BASE_FLAGS,
            '-v', 'error',
            // lavfi 虚拟输入：分辨率至少 2×2（编码器有最小尺寸要求）。
            '-f', 'lavfi', '-i', 'color=c=black:s=' . max(2, $width) . 'x' . max(2, $height) . ':r=1:d=0.1',
            // 只编 1 帧就够验证初始化。
            '-frames:v', '1',
            // 指定编码器。
            '-c:v', $encoder,
            // yuv420p 是兼容性最好的像素格式。
            '-pix_fmt', 'yuv420p',
            // 输出到 null 封装，不落盘。
            '-f', 'null', '-',
        ], 15.0);
        // 退出码 0 才算可用。
        return $res['rc'] === 0;
    }

    /** 按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表。 */
    public static function encoderCandidates(string $prefer, bool $hevc): array
    {
        // HEVC 的编码器前缀/CPU 名称与 H.264 不同。
        $prefix = $hevc ? 'hevc_' : 'h264_';
        // CPU 编码器：H.265 用 libx265，H.264 用 libx264。
        $cpu = $hevc ? 'libx265' : 'libx264';
        // 归一化用户偏好。
        $prefer = strtolower(trim($prefer));
        // 空值按 auto 处理。
        if ($prefer === '') {
            // 自动选择。
            $prefer = 'auto';
        }
        // 候选队列。
        $out = [];
        // 明确指定 cpu 时跳过所有显卡编码器。
        if ($prefer !== 'cpu') {
            // auto 或显式 nvenc 时加入 NVENC。
            if ($prefer === 'auto' || $prefer === 'nvenc') {
                // NVIDIA 硬编码。
                $out[] = $prefix . 'nvenc';
            }
            // auto 或显式 qsv 时加入 Intel QSV。
            if ($prefer === 'auto' || $prefer === 'qsv') {
                // Intel 硬编码。
                $out[] = $prefix . 'qsv';
            }
            // auto 或显式 amf 时加入 AMD AMF。
            if ($prefer === 'auto' || $prefer === 'amf') {
                // AMD 硬编码。
                $out[] = $prefix . 'amf';
            }
        }
        // CPU 编码器永远是最后的兜底。
        $out[] = $cpu;
        // 去重但保持顺序（array_unique 会保留第一个出现的键）。
        return array_values(array_unique($out));
    }

    /** 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。 */
    public static function qualityArgs(string $encoder, int $quality): array
    {
        // 质量档位钳到 0~2。
        $quality = max(0, min(2, $quality));
        // libx264/libx265 用 CRF 恒定质量。
        if (str_starts_with($encoder, 'libx')) {
            // H.265 同画质下 CRF 要比 H.264 高 2~5，所以用两套表。
            $table = str_contains($encoder, '265') ? XuConfig::CRF_H265 : XuConfig::CRF_H264;
            // preset medium 是速度/体积的平衡点。
            return ['-preset', 'medium', '-crf', (string)$table[$quality]];
        }
        // 显卡编码器统一用码率，兼容性最好（不同驱动对 CRF 支持不一致）。
        return ['-b:v', XuConfig::GPU_BITRATE[$quality]];
    }

    /** 返回 ffmpeg 版本号（用于页面显示“ffmpeg 状态”）。 */
    public static function versionText(): string
    {
        // 定位 ffmpeg。
        $ff = self::ffmpeg();
        // 没找到就明确写“未找到”，前端会红字提示。
        if ($ff === '') {
            // 固定文案，避免前端再判断空串。
            return '未找到 ffmpeg';
        }
        // 跑一次 -version 取第一行。
        $res = self::run([$ff, '-version'], 8.0);
        // 按行拆分。
        $lines = preg_split('/\r?\n/', trim($res['out']));
        // 取第一行（形如 "ffmpeg version 7.1 ..."）。
        $first = $lines[0] ?? '';
        // 没解析到就退化为路径。
        return $first !== '' ? $first : $ff;
    }
}
