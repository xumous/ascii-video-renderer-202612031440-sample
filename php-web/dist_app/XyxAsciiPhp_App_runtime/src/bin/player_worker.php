<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 后台解码 worker
 *
 * 由 XuProcess::spawnPhp 以独立进程启动，命令行参数只有一个：配置文件路径。
 * 工作流程：
 *   1) `ffmpeg -ss <offset> -re -i <视频> -vf scale=列:行,fps=帧率 -f rawvideo -pix_fmt rgb24 pipe:1`
 *      —— -re 让 ffmpeg 按原始速度输出，这样前端能“跟着视频时间”看到字符画；
 *   2) 每凑满一帧（列×行×3 字节）就原子覆盖写“最新帧缓存”，旧帧自动丢弃（丢帧不排队）；
 *   3) 每 0.2 秒更新一次状态 JSON（含已解码帧数、换算出的播放位置）；
 *   4) 看到取消标志文件存在就退出，并把当前播放位置写进状态（暂停续播靠它）。
 *
 * 为什么不做音频：浏览器负责播放原声（/api/audio 走 Range 输出原文件），
 * PHP 端再解一份音频纯属浪费，而且容易与浏览器音画不同步。
 */

// 加载引导文件（自动加载、目录保证、异常处理）。
require dirname(__DIR__) . DIRECTORY_SEPARATOR . 'bootstrap.php';

// 没有参数说明被手工误运行，直接退出。
if (!isset($argv[1])) {
    // 退出码 2 表示参数错误。
    fwrite(STDERR, "用法：php player_worker.php <配置.json>\n");
    // 结束进程。
    exit(2);
}

// 读配置。
$cfg = XuStore::readJson((string)$argv[1]);
// 配置读不到就没法工作。
if ($cfg === null) {
    // 记录错误并退出。
    fwrite(STDERR, "配置读取失败：{$argv[1]}\n");
    // 结束进程。
    exit(3);
}

// 取出关键参数并做类型收敛，避免外部传入奇怪类型导致 ffmpeg 参数被污染。
$token = XuPathGuard::safeId((string)$cfg['token']);           // 任务标识
$path = (string)$cfg['path'];                                   // 源文件绝对路径
$columns = (int)$cfg['columns'];                                // 列数
$rows = (int)$cfg['rows'];                                      // 行数
$fps = (int)$cfg['fps'];                                        // 目标帧率
$startOffset = (float)$cfg['offset'];                           // 起始秒（暂停续播）
$duration = (float)($cfg['duration'] ?? 0.0);                   // 源时长
$frameFile = (string)$cfg['frameFile'];                         // 帧缓存路径
$statusFile = (string)$cfg['statusFile'];                       // 状态文件路径
$cancelFile = (string)$cfg['cancelFile'];                       // 取消标志路径
$logFile = (string)($cfg['logFile'] ?? (XuConfig::logDir() . DIRECTORY_SEPARATOR . 'player.log')); // ffmpeg 日志

// 写状态的小工具：统一补上 token/时间戳，避免每处都重复写。
$writeStatus = static function (array $fields) use ($statusFile, $token, $columns, $rows, $fps, $duration, $startOffset): void {
    // 基础字段。
    $base = [
        'token' => $token,               // 哪个媒体会话
        'columns' => $columns,             // 列数
        'rows' => $rows,                // 行数
        'fps' => $fps,                 // 帧率
        'duration' => $duration,            // 总时长
        'updated' => microtime(true),      // 更新时间（前端判断是否卡死）
    ];
    // 覆盖上本次要写的字段。
    XuStore::writeJson($statusFile, array_merge($base, $fields));
};

// 找 ffmpeg。
$ffmpeg = XuFfmpeg::ffmpeg();
// 没 ffmpeg 直接写错误状态退出。
if ($ffmpeg === '') {
    // 状态里给出可操作的提示。
    $writeStatus(['state' => 'error', 'message' => '未找到 ffmpeg，无法解码视频', 'offset' => $startOffset, 'frames' => 0, 'seq' => 0]);
    // 退出码 4 表示环境缺失。
    exit(4);
}

// 每帧字节数：列×行×3 通道。
$frameBytes = $columns * $rows * 3;
// 参数显然不对就退出（正常流程不会发生）。
if ($frameBytes <= 0) {
    // 写错误状态。
    $writeStatus(['state' => 'error', 'message' => '字符网格尺寸非法', 'offset' => $startOffset, 'frames' => 0, 'seq' => 0]);
    // 退出。
    exit(5);
}

// 组装解码命令。
$args = [
    $ffmpeg,
    ...XuFfmpeg::BASE_FLAGS,                                     // 不打印横幅、不读 stdin
    '-v', 'error',                                                // 只输出错误，减少日志体积
    '-ss', number_format($startOffset, 3, '.', ''),               // 放在 -i 前是快速定位（关键帧级）
    '-re',                                                        // 按原始速度读，前端才有“实时播放”的感觉
    '-i', $path,                                                  // 输入文件
    '-map', '0:v:0',                                              // 只要第一条视频流
    '-an',                                                        // 不要音频（原声由浏览器播放）
    '-vf', 'scale=' . $columns . ':' . $rows . ':flags=bilinear,fps=' . $fps, // 缩放到网格并按帧率重采样
    '-f', 'rawvideo',                                             // 原始帧输出
    '-pix_fmt', 'rgb24',                                          // 与 PHP 渲染器约定的三通道格式
    'pipe:1',                                                     // 输出到标准输出
];
// 打开进程：stdout 走管道读帧，stderr 直接落文件（避免管道塞满导致 ffmpeg 卡死）。
$descriptors = [
    0 => ['pipe', 'r'],                    // stdin：立刻关掉
    1 => ['pipe', 'w'],                    // stdout：读原始帧
    2 => ['file', $logFile, 'a'],          // stderr：追加写日志
];
// 启动 ffmpeg。
$proc = @proc_open(XuFfmpeg::buildCommand($args), $descriptors, $pipes);
// 启动失败要可诊断。
if (!is_resource($proc)) {
    // 写状态。
    $writeStatus(['state' => 'error', 'message' => '无法启动 ffmpeg 解码进程', 'offset' => $startOffset, 'frames' => 0, 'seq' => 0]);
    // 退出。
    exit(6);
}
// 关闭 stdin，ffmpeg 不会等待输入。
fclose($pipes[0]);
// stdout 设为非阻塞：这样可以在“读不到数据”的间隙检查取消标志。
stream_set_blocking($pipes[1], false);

// 已解码帧数（决定播放位置）。
$frames = 0;
// 帧序号（前端差量拉取用）。
$seq = 0;
// 读取缓冲（可能一次读到半帧，需要拼）。
$buffer = '';
// 上次写状态的时间，控制写盘频率（0.2 秒一次够前端显示）。
$lastStatus = 0.0;
// 初始状态：播放中。
$writeStatus(['state' => 'playing', 'message' => '正在播放', 'offset' => $startOffset, 'frames' => 0, 'seq' => 0]);

// 主循环。
while (true) {
    // 取消标志存在：用户点了暂停/停止/切视频。
    if (is_file($cancelFile)) {
        // 跳出循环走收尾。
        break;
    }
    // 非阻塞读 256KB；-re 模式下通常只有一帧到几帧。
    $chunk = fread($pipes[1], 262144);
    // 读到数据就拼进缓冲。
    if (is_string($chunk) && $chunk !== '') {
        // 追加。
        $buffer .= $chunk;
    } else {
        // 没有数据：检查 ffmpeg 是否已经退出。
        $status = proc_get_status($proc);
        // 进程已结束且缓冲里没有整帧，说明真的到头了。
        if (!$status['running'] && strlen($buffer) < $frameBytes) {
            // 退出主循环。
            break;
        }
        // 让出 5 毫秒 CPU，避免空转。
        usleep(5000);
    }
    // 缓冲里只要够一帧就处理，可能一次处理多帧（丢旧帧，只留最新）。
    while (strlen($buffer) >= $frameBytes) {
        // 切出一帧。
        $frame = substr($buffer, 0, $frameBytes);
        // 剩余缓冲。
        $buffer = substr($buffer, $frameBytes);
        // 帧数 +1。
        $frames++;
        // 序号 +1。
        $seq++;
        // 原子覆盖写最新帧缓存。
        XuStore::writeFrame($frameFile, $seq, $columns, $rows, $frames, $frame);
        // 控制状态写盘频率：首帧必写，之后每 0.2 秒写一次。
        $now = microtime(true);
        // 时间到就写。
        if ($now - $lastStatus >= 0.2) {
            // 记录本次写盘时间。
            $lastStatus = $now;
            // 播放位置 = 起始偏移 + 已解码帧数 / 帧率。
            $writeStatus([
                'state' => 'playing',                                  // 播放中
                'message' => '正在播放',                                  // 状态栏文案
                'offset' => $startOffset + $frames / max(1, $fps),       // 当前秒数
                'frames' => $frames,                                     // 已解码帧数
                'seq' => $seq,                                        // 最新帧序号
            ]);
        }
        // 取消标志可能在处理这一批帧时出现，及时退出。
        if (is_file($cancelFile)) {
            // 直接跳出两层循环（用 2 表示跳出 while + 内层 uh… PHP 的 break 2 正好两层）。
            break 2;
        }
    }
}

// 收尾：先把剩下的整帧也处理掉（暂停时尽量不丢最后一帧）。
while (strlen($buffer) >= $frameBytes) {
    // 切出一帧。
    $frame = substr($buffer, 0, $frameBytes);
    // 更新缓冲。
    $buffer = substr($buffer, $frameBytes);
    // 计数。
    $frames++;
    // 序号。
    $seq++;
    // 写缓存。
    XuStore::writeFrame($frameFile, $seq, $columns, $rows, $frames, $frame);
}

// 关闭读管道。
@fclose($pipes[1]);
// 若 ffmpeg 还活着就强制终止（用户取消时常见）。
$st = proc_get_status($proc);
// 还在运行就杀。
if ($st['running']) {
    // 先温和终止。
    @proc_terminate($proc);
    // 等 200 毫秒。
    usleep(200000);
    // 还没退出就强杀。
    $st = proc_get_status($proc);
    // 判断。
    if ($st['running']) {
        // 9 号信号在 Windows 上等价于强杀。
        @proc_terminate($proc, 9);
    }
}
// 回收进程句柄（不会等待，因为上面已经 terminated/结束了）。
@proc_close($proc);

// 取出退出码（proc_get_status 里最后一次的 exitcode）。
$exitCode = (int)($st['exitcode'] ?? 0);
// 播放位置：起始点 + 已解码帧数 / 帧率。
$position = $startOffset + $frames / max(1, $fps);
// 是否因为取消而退出。
$cancelled = is_file($cancelFile);
// 清掉取消标志，避免下一次启动立刻被误判为取消。
XuStore::remove($cancelFile);

// 根据退出原因写最终状态。
if ($cancelled) {
    // 用户主动暂停/停止：保留当前位置，前端暂停后可以从这里续播。
    $writeStatus([
        'state' => 'stopped',                        // 已停止（可续播）
        'message' => '已停止',                          // 状态栏文案
        'offset' => $position,                        // 停下来的位置
        'frames' => $frames,                          // 累计帧数
        'seq' => $seq,                             // 最后帧序号
    ]);
    // 正常退出。
    exit(0);
}
// ffmpeg 退出码非 0 且一帧都没解出来：真正的错误。
if ($exitCode !== 0 && $frames === 0) {
    // 读日志尾部作为错误详情。
    $tail = '';
    // 日志可能很大，只取最后 400 字节。
    if (is_file($logFile)) {
        // 读文件末尾。
        $raw = @file_get_contents($logFile);
        // 截取尾部。
        $tail = is_string($raw) ? trim(substr($raw, -400)) : '';
    }
    // 写错误状态。
    $writeStatus([
        'state' => 'error',                          // 明确失败
        'message' => '解码失败：' . ($tail !== '' ? $tail : '请检查 ffmpeg 与源文件'), // 详情
        'offset' => $position,                        // 位置
        'frames' => $frames,                          // 帧数
        'seq' => $seq,                             // 序号
    ]);
    // 退出码 7 表示解码失败。
    exit(7);
}
// 正常播放到结尾。
$writeStatus([
    'state' => 'ended',                              // 播放结束（前端可循环或停在最后一帧）
    'message' => '播放结束',                            // 文案
    'offset' => $position,                            // 结束位置
    'frames' => $frames,                              // 总帧数
    'seq' => $seq,                                 // 最后序号
]);
// 正常结束。
exit(0);
