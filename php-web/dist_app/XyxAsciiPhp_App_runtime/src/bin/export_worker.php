<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 后台导出 worker（核心）
 *
 * 这是 SPEC 第 3 节“长视频截断 bug”的强制修复实现，每个修复点都在下面标了编号：
 *
 *   修复 1：音频用 `-af apad` 补静音后再 `-shortest`，输出长度由“视频帧数”决定，
 *           绝不允许较短的音轨把视频截断（原版就是被这一条坑的）。
 *   修复 2：所有帧先写同目录的临时文件 `.名字-ascii-随机码.ext`，全部校验通过后才原子改名；
 *           目标已存在则自动加 `_1`、`_2`…，绝不覆盖（修复“同名覆盖”问题）。
 *   修复 3：逐帧 64 位计数；解码结束后校验“实际帧数 ≥ 期望帧数×0.98”且解码器退出码为 0，
 *           不满足就删临时文件并报“导出中断”，绝不报“已完成”。
 *   修复 4：完成后用 ffprobe/ffmpeg 读产物时长，与“帧数/帧率”比对（容差 1.5%，最少 0.5 秒），
 *           不一致同样判失败并删除残缺文件。
 *   修复 5：写入编码器 stdin 走阻塞写 + BrokenPipe 捕获；任何异常立刻终止两个子进程并清理。
 *   修复 6：逐帧流式处理，内存里永远只有一帧，长视频也不会膨胀。
 *   修复 7：取消导出时终止子进程、删临时文件，只报“已取消”，不留半成品。
 *
 * 双管道结构（与 Python 版完全一致）：
 *   ffmpeg(解码, rawvideo 网格) --stdout--> PHP 逐帧字符渲染 --stdin--> ffmpeg(编码, H.264/HEVC)
 */

// 加载引导。
require dirname(__DIR__) . DIRECTORY_SEPARATOR . 'bootstrap.php';

// 参数检查。
if (!isset($argv[1])) {
    // 打印用法并退出。
    fwrite(STDERR, "用法：php export_worker.php <配置.json>\n");
    // 参数错误退出码。
    exit(2);
}

// 读配置。
$cfg = XuStore::readJson((string)$argv[1]);
// 配置缺失无法继续。
if ($cfg === null) {
    // 记录错误。
    fwrite(STDERR, "导出配置读取失败\n");
    // 退出。
    exit(3);
}

// 逐项取出配置并做类型收敛，避免把奇怪值拼进 ffmpeg 命令行。
$id = (string)$cfg['id'];                                        // 任务号
$input = (string)$cfg['input'];                                  // 源文件
$outputDir = (string)$cfg['outputDir'];                          // 输出目录
$outputBase = (string)$cfg['outputBase'];                        // 输出主名
$columns = (int)$cfg['columns'];                                 // 列数
$rows = (int)$cfg['rows'];                                       // 行数
$fps = (int)$cfg['fps'];                                         // 帧率
$expected = (int)$cfg['expected'];                               // 期望帧数
$encoderPref = (string)$cfg['encoderPref'];                      // GPU 偏好
$hevc = (bool)$cfg['hevc'];                                      // 是否 H.265
$matroska = (bool)$cfg['matroska'];                              // 是否 MKV
$quality = (int)$cfg['quality'];                                 // 质量档
$withAudio = (bool)$cfg['audio'];                                // 是否保留音频
$fill = (bool)$cfg['fill'];                                      // 是否填充背景
$statusFile = (string)$cfg['statusFile'];                        // 状态文件
$cancelFile = (string)$cfg['cancelFile'];                        // 取消标志
$logPrefix = (string)$cfg['logPrefix'];                          // 日志前缀

// 输出扩展名。
$ext = $matroska ? 'mkv' : 'mp4';
// 输出像素尺寸：列×4、行×8（字符格固定 4×8）。
$width = $columns * XuConfig::CELL_W;
$height = $rows * XuConfig::CELL_H;
// 每帧解码后的字节数。
$frameBytes = $columns * $rows * 3;
// Windows 的空设备名（丢弃输出用）。
$nul = PHP_OS_FAMILY === 'Windows' ? 'NUL' : '/dev/null';

// 状态写入工具：统一补 id 与时间戳，减少重复代码。
$writeStatus = static function (array $fields) use ($statusFile, $id, $expected, $columns, $rows, $fps): void {
    // 基础字段。
    $base = [
        'id' => $id,                     // 任务号
        'expected' => $expected,               // 期望帧数
        'columns' => $columns,                // 列数
        'rows' => $rows,                   // 行数
        'width' => $columns * XuConfig::CELL_W, // 输出宽
        'height' => $rows * XuConfig::CELL_H,    // 输出高
        'fps' => $fps,                    // 帧率
        'updated' => microtime(true),         // 更新时间
    ];
    // 合并并落盘（原子写，前端不会读到半截 JSON）。
    XuStore::writeJson($statusFile, array_merge($base, $fields));
};

// 读日志尾部，作为错误详情展示给用户。
$logTail = static function (string $file, int $limit = 400): string {
    // 不存在就返回固定文案。
    if (!is_file($file)) {
        // 没日志说明进程根本没起来。
        return '无详细信息';
    }
    // 读整个文件（日志限制了 -v error，通常很小）。
    $raw = @file_get_contents($file);
    // 读失败。
    if (!is_string($raw)) {
        // 兜底文案。
        return '无详细信息';
    }
    // 取末尾一段并去掉空白。
    $tail = trim(substr($raw, -$limit));
    // 空内容也给固定文案。
    return $tail !== '' ? $tail : '无详细信息';
};

// 找 ffmpeg。
$ffmpeg = XuFfmpeg::ffmpeg();
// 缺 ffmpeg 直接失败（这是部署问题，不是参数问题）。
if ($ffmpeg === '') {
    // 写错误状态。
    $writeStatus(['state' => 'error', 'frames' => 0, 'percent' => 0.0, 'message' => '未找到 ffmpeg，无法导出视频']);
    // 退出。
    exit(4);
}

// 源文件必须存在。
if (!is_file($input)) {
    // 写错误状态。
    $writeStatus(['state' => 'error', 'frames' => 0, 'percent' => 0.0, 'message' => '源文件不存在：' . basename($input)]);
    // 退出。
    exit(5);
}

// 探测源信息（worker 自己再探一次，不信任前端传来的任何数值）。
$info = XuMediaProbe::probe($input);
// 没有可用视频流就没法导出。
if ((int)$info['width'] <= 0 || (int)$info['height'] <= 0) {
    // 写错误状态（带探测错误原因）。
    $writeStatus(['state' => 'error', 'frames' => 0, 'percent' => 0.0, 'message' => '无法读取视频信息：' . $info['error']]);
    // 退出。
    exit(6);
}
// 期望帧数为 0（时长未知）时，用刚探测到的时长补算一次。
if ($expected <= 0 && (float)$info['duration'] > 0) {
    // 时长 × 帧率，四舍五入。
    $expected = (int)round((float)$info['duration'] * $fps);
}
// 源视频真的有音轨、且用户要求保留，才加音频参数。
$withAudio = $withAudio && (bool)$info['hasAudio'];

// 临时文件：与目标同目录，保证最后 rename 是“同一磁盘”的原子操作。
$tempPath = $outputDir . DIRECTORY_SEPARATOR . '.' . $outputBase . '-ascii-' . XuStore::newId(4) . '.' . $ext;
// 解码/编码日志文件（长视频几小时，绝不能接管道，否则塞满缓冲区双方互锁）。
$decLog = $logPrefix . '-decode.log';
$encLog = $logPrefix . '-encode.log';
// 产物目标基名（不含序号）。
$targetBase = $outputDir . DIRECTORY_SEPARATOR . $outputBase;

// 清理临时文件的工具（失败不抛，清理不能掩盖真实错误）。
$cleanup = static function () use ($tempPath, $decLog, $encLog): void {
    // 临时产物可能还被刚被杀掉的 ffmpeg 短暂占用，重试若干次直到真的删掉。
    for ($i = 0; $i < 20; $i++) {
        // 已经不存在就结束。
        if (!is_file($tempPath)) {
            // 退出重试。
            break;
        }
        // 尝试删除。
        @unlink($tempPath);
        // 删成功立即结束。
        if (!is_file($tempPath)) {
            // 完成。
            break;
        }
        // 等 100 毫秒再试（给操作系统释放句柄的时间）。
        usleep(100000);
    }
    // 删解码日志（保留会越积越多）。
    XuStore::remove($decLog);
    // 删编码日志。
    XuStore::remove($encLog);
};

// 终止子进程的工具（先温和后强杀，避免留下孤儿 ffmpeg）。
$kill = static function ($proc): void {
    // 句柄无效直接返回。
    if (!is_resource($proc)) {
        // 没事可做。
        return;
    }
    // 查一次状态。
    $st = @proc_get_status($proc);
    // 还在跑才需要杀。
    if (is_array($st) && $st['running']) {
        // 先温和终止。
        @proc_terminate($proc);
        // 给它 300 毫秒收尾。
        usleep(300000);
        // 再查。
        $st = @proc_get_status($proc);
        // 还在就强杀（9 = SIGKILL，Windows 上等价于 TerminateProcess）。
        if (is_array($st) && $st['running']) {
            // 强杀。
            @proc_terminate($proc, 9);
        }
    }
};

// 等待进程结束并返回退出码（超时返回 -2，被杀返回 -1）。
$waitExit = static function ($proc, float $timeout = 1800.0): int {
    // 开始时间。
    $begin = microtime(true);
    // 轮询。
    while (microtime(true) - $begin < $timeout) {
        // 取状态。
        $st = @proc_get_status($proc);
        // 句柄失效视为异常。
        if (!is_array($st)) {
            // -1 表示未知。
            return -1;
        }
        // 第一次发现不在运行时的 exitcode 才是真实值。
        if (!$st['running']) {
            // 返回退出码。
            return (int)$st['exitcode'];
        }
        // 20 毫秒轮询一次，足够灵敏又不吃 CPU。
        usleep(20000);
    }
    // 超时。
    return -2;
};

// 阻塞读满 $need 字节；EOF 返回 null，取消返回 false。
$readExact = static function ($stream, int $need, string $cancelFile): string|false|null {
    // 结果缓冲。
    $buf = '';
    // 循环直到读满。
    while (strlen($buf) < $need) {
        // 用户取消：立即返回 false 让上层收尾。
        if (is_file($cancelFile)) {
            // false 表示“被取消”。
            return false;
        }
        // 阻塞读剩余部分（管道模式下会一直等到有数据或 EOF）。
        $chunk = fread($stream, $need - strlen($buf));
        // 读到数据就追加。
        if (is_string($chunk) && $chunk !== '') {
            // 追加缓冲。
            $buf .= $chunk;
            // 继续读。
            continue;
        }
        // 空读：到文件末尾就是 EOF。
        if (feof($stream)) {
            // null 表示“没有更多帧”。
            return null;
        }
        // 管道暂时没数据（极少见），让出 1 毫秒再试。
        usleep(1000);
    }
    // 返回完整一帧。
    return $buf;
};

// 把数据完整写入编码器 stdin；失败（BrokenPipe/磁盘满）返回 false。
$writeAll = static function ($stream, string $data): bool {
    // 总长度。
    $len = strlen($data);
    // 已写偏移。
    $off = 0;
    // 循环写。
    while ($off < $len) {
        // 一次最多写 256KB，避免单次系统调用过大。
        $n = @fwrite($stream, substr($data, $off, 262144));
        // 写失败或写不动：编码器已经死了（BrokenPipe）。
        if ($n === false || $n === 0) {
            // false 表示失败。
            return false;
        }
        // 累计偏移。
        $off += $n;
    }
    // 全部写完。
    return true;
};

// 终止并“真正等待”两个子进程退出，再回收句柄。
// 为什么单独抽出来：Windows 上只有进程句柄关闭后，输出文件的句柄才会释放，
// 否则紧接着的 unlink 一定失败，临时文件就会残留。
$reap = static function ($a, $b) use ($kill, $waitExit): void {
    // 先温和/强制终止两个进程。
    $kill($a);
    // 编码进程同样处理。
    $kill($b);
    // 等待解码进程退出（最多 5 秒），再回收句柄。
    if (is_resource($a)) {
        // 等它退出。
        $waitExit($a, 5.0);
        // 回收。
        @proc_close($a);
    }
    // 编码进程同理。
    if (is_resource($b)) {
        // 等待。
        $waitExit($b, 5.0);
        // 回收。
        @proc_close($b);
    }
};

// 编码器候选列表：GPU 优先，CPU 兜底。
$candidates = XuFfmpeg::encoderCandidates($encoderPref, $hevc);
// 记录每个编码器的失败原因，最后一起报给用户。
$failures = [];

// 逐个尝试编码器。
foreach ($candidates as $encoder) {
    // 用户已经取消：直接收尾。
    if (is_file($cancelFile)) {
        // 清理并写取消状态。
        $cleanup();
        // 取消标志留不留都行，这里删掉避免影响后续任务（id 唯一，删了更干净）。
        XuStore::remove($cancelFile);
        // 写取消状态。
        $writeStatus(['state' => 'cancelled', 'frames' => 0, 'percent' => 0.0, 'message' => '已取消导出']);
        // 正常退出。
        exit(0);
    }
    // 先告诉前端正在测编码器。
    $writeStatus(['state' => 'running', 'frames' => 0, 'percent' => 0.0, 'encoder' => $encoder, 'message' => '正在检测编码器 ' . $encoder . '（GPU 不可用会自动回退 CPU）']);
    // 实测编码器是否真能用（1 帧黑画面）。
    if (!XuFfmpeg::probeEncoder($encoder, $width, $height)) {
        // 记下失败原因，换下一个。
        $failures[] = $encoder . ' 不可用';
        // 继续下一个候选。
        continue;
    }

    // 解码进程参数：把源视频按 fps 缩放到“列×行”网格，输出原始 RGB。
    $decoderArgs = [
        $ffmpeg,
        ...XuFfmpeg::BASE_FLAGS,                                     // 不打印横幅、不读 stdin
        '-v', 'error',                                                // 只输出错误
        '-i', $input,                                                 // 源文件
        '-map', '0:v:0',                                              // 第一条视频流
        '-an',                                                        // 解码端不要音频（音频由编码端直接从源文件读）
        '-vf', 'scale=' . $columns . ':' . $rows . ':flags=lanczos,fps=' . $fps, // 缩放 + 帧率重采样
        '-f', 'rawvideo',                                             // 原始帧
        '-pix_fmt', 'rgb24',                                          // 三通道
        'pipe:1',                                                     // 标准输出给 PHP
    ];
    // 编码进程参数：从 stdin 读 PHP 渲染后的原始帧。
    $encoderArgs = [
        $ffmpeg,
        '-hide_banner',                                               // 不打印版本横幅
        '-nostdin',                                                   // 不从控制台读命令
        '-v', 'error',                                                // 只输出错误
        '-y',                                                         // 临时文件覆盖（随机名，实际不会撞）
        '-f', 'rawvideo',                                             // 输入格式：原始帧
        '-pix_fmt', 'rgb24',                                          // 三通道
        '-s', $width . 'x' . $height,                                 // 输入尺寸
        '-r', (string)$fps,                                          // 输入帧率
        '-i', 'pipe:0',                                               // 从 PHP 读
    ];
    // 有音频时加第二个输入（源文件），并按修复 1 处理音频长度。
    if ($withAudio) {
        // 第二个输入是源文件。
        $encoderArgs[] = '-i';
        // 源文件路径。
        $encoderArgs[] = $input;
        // 映射：视频来自管道(0:v:0)，音频来自源文件(1:a:0?，没有就自动跳过)。
        $encoderArgs[] = '-map';
        // 显式写视频映射。
        $encoderArgs[] = '0:v:0';
        // 音频映射。
        $encoderArgs[] = '-map';
        // 问号表示“存在才映射”，避免没音轨时报错。
        $encoderArgs[] = '1:a:0?';
        // 音频编码 AAC。
        $encoderArgs[] = '-c:a';
        // 192k 码率，音质与体积平衡。
        $encoderArgs[] = 'aac';
        // 指定码率参数。
        $encoderArgs[] = '-b:a';
        // 码率值。
        $encoderArgs[] = '192k';
        // ★修复 1：apad 无限补静音，音频永远不会比视频短 → 后面 -shortest 由视频决定结尾。
        $encoderArgs[] = '-af';
        // 补静音滤镜。
        $encoderArgs[] = 'apad';
        // -shortest：以“较短的那一路”结束；因为音频被 apad 续命，实际由视频流结束。
        $encoderArgs[] = '-shortest';
    } else {
        // 没有音频时只映射视频流，避免把封面图之类的当成输入。
        $encoderArgs[] = '-map';
        // 视频流。
        $encoderArgs[] = '0:v:0';
    }
    // 指定编码器。
    $encoderArgs[] = '-c:v';
    // 编码器名（如 libx264 / h264_nvenc）。
    $encoderArgs[] = $encoder;
    // 质量参数（CRF 或码率）。
    foreach (XuFfmpeg::qualityArgs($encoder, $quality) as $q) {
        // 追加一个质量参数。
        $encoderArgs[] = $q;
    }
    // yuv420p 兼容性最好，浏览器/播放器都能放。
    $encoderArgs[] = '-pix_fmt';
    // 像素格式值。
    $encoderArgs[] = 'yuv420p';
    // HEVC + MP4 时打 hvc1 标签，QuickTime/Safari 更兼容。
    if ($hevc && !$matroska) {
        // 标签参数。
        $encoderArgs[] = '-tag:v';
        // 标签值。
        $encoderArgs[] = 'hvc1';
    }
    // MP4 需要把索引放到文件头，边下边播更友好。
    if (!$matroska) {
        // faststart 参数。
        $encoderArgs[] = '-movflags';
        // 值。
        $encoderArgs[] = '+faststart';
    }
    // 输出封装格式。
    $encoderArgs[] = '-f';
    // mkv 或 mp4。
    $encoderArgs[] = $matroska ? 'matroska' : 'mp4';
    // 输出到临时文件（★修复 2：绝不直接写目标文件）。
    $encoderArgs[] = $tempPath;

    // 两个进程句柄置空，方便 finally 里兜底清理。
    $decoder = null;
    // 编码进程句柄。
    $encoderProc = null;
    // 已写帧数（PHP int 在 64 位平台就是 64 位，满足修复 6 的计数要求）。
    $frames = 0;
    // 上次写状态的时间。
    $lastReport = 0.0;
    // 本次尝试是否“已经明确是截断/时长异常”——这类错误不再换编码器重试。
    $fatal = false;
    // 错误信息。
    $errorMsg = '';
    // 开始时间（用于日志）。
    $startedAt = microtime(true);

    try {
        // 打开解码进程：stdout 走管道，stderr 落文件。
        $decoder = @proc_open(
            XuFfmpeg::buildCommand($decoderArgs),
            [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['file', $decLog, 'a']],
            $dpipes
        );
        // 启动失败要明确报错。
        if (!is_resource($decoder)) {
            // 抛出可读异常。
            throw new RuntimeException('无法启动解码进程');
        }
        // 立即关掉解码器 stdin。
        fclose($dpipes[0]);
        // 打开编码进程：stdin 走管道，stdout 丢弃，stderr 落文件。
        $encoderProc = @proc_open(
            XuFfmpeg::buildCommand($encoderArgs),
            [0 => ['pipe', 'r'], 1 => ['file', $nul, 'w'], 2 => ['file', $encLog, 'a']],
            $epipes
        );
        // 启动失败同样明确报错。
        if (!is_resource($encoderProc)) {
            // 抛异常。
            throw new RuntimeException('无法启动编码进程 ' . $encoder);
        }
        // 告知前端开始正式导出。
        $writeStatus(['state' => 'running', 'frames' => 0, 'percent' => 0.0, 'encoder' => $encoder, 'message' => '正在用 ' . $encoder . ' 渲染并编码']);

        // 主循环：读一帧 → 渲染 → 写一帧。
        while (true) {
            // 读满一帧网格数据；false=取消，null=EOF。
            $raw = $readExact($dpipes[1], $frameBytes, $cancelFile);
            // 用户取消。
            if ($raw === false) {
                // 抛一个专用异常，外层按“已取消”处理。
                throw new RuntimeException('__CANCELLED__');
            }
            // 没有更多帧：正常结束解码。
            if ($raw === null) {
                // 跳出循环。
                break;
            }
            // 编码器如果提前死了，继续写只会一直 BrokenPipe，这里提前报错更快。
            $est = @proc_get_status($encoderProc);
            // 状态无效或已退出。
            if (!is_array($est) || !$est['running']) {
                // 抛出错误并带上日志尾部。
                throw new RuntimeException('编码器提前退出：' . $logTail($encLog));
            }
            // 逐帧渲染字符画（PHP 纯计算，内存只留这一帧，符合修复 6）。
            $art = XuAsciiRenderer::renderGrid($raw, $columns, $rows, $fill);
            // 渲染失败说明尺寸对不上，必须中断（否则会产出花屏）。
            if ($art === '') {
                // 抛错。
                throw new RuntimeException('字符画渲染失败：网格尺寸与列行数不一致');
            }
            // 阻塞写入编码器 stdin，形成背压（编码器慢就自动等它，不会内存暴涨）。
            if (!$writeAll($epipes[0], $art)) {
                // ★修复 5：写入失败（BrokenPipe/管道关闭）= 编码器挂了。
                throw new RuntimeException('写入编码器失败：' . $logTail($encLog));
            }
            // 帧数 +1（64 位整型）。
            $frames++;
            // 进度上报（每 8 帧或每 0.3 秒一次，避免频繁写盘）。
            $now = microtime(true);
            // 时间或帧数到一个节拍。
            if ($frames % 8 === 0 || $now - $lastReport >= 0.3) {
                // 记住本次上报时间。
                $lastReport = $now;
                // 百分比：期望帧数未知时给 -1，前端显示“?”。
                $percent = $expected > 0 ? min(100.0, $frames * 100.0 / $expected) : 0.0;
                // 写状态。
                $writeStatus([
                    'state' => 'running',                                     // 导出中
                    'frames' => $frames,                                        // 已写帧数
                    'percent' => round($percent, 2),                             // 百分比
                    'encoder' => $encoder,                                       // 当前编码器
                    'message' => '正在渲染第 ' . $frames . ' / ' . ($expected > 0 ? $expected : '?') . ' 帧', // 文案
                    'position' => $info['duration'] > 0 ? round($frames / $fps, 2) : 0, // 已处理到源视频第几秒
                ]);
            }
        }

        // 解码结束：先确认解码器正常退出（★修复 3 的前半）。
        $decRc = $waitExit($decoder, 60.0);
        // 非 0 说明解码失败（文件损坏/中途被杀），绝不能当成功。
        if ($decRc !== 0) {
            // 抛错并带上 ffmpeg 的错误。
            throw new RuntimeException('视频解码失败（退出码 ' . $decRc . '）：' . $logTail($decLog));
        }
        // ★修复 3：帧数校验——长视频截断的核心防线。
        if ($expected > 0 && $frames < $expected * 0.98) {
            // 明确写“导出中断”，让用户一眼看出不是完整结果。
            throw new RuntimeException('导出中断：只得到 ' . $frames . ' 帧，期望约 ' . $expected . ' 帧（视频未导出完整）');
        }
        // 一帧都没有同样是失败。
        if ($frames <= 0) {
            // 抛错。
            throw new RuntimeException('解码器没有输出任何视频帧');
        }
        // 关闭编码器 stdin，通知 ffmpeg 输入结束并冲洗收尾。
        @fclose($epipes[0]);
        // 等待编码器结束（长视频可能很慢，给 30 分钟）。
        $encRc = $waitExit($encoderProc, 1800.0);
        // 非 0 说明编码失败。
        if ($encRc !== 0) {
            // 抛错。
            throw new RuntimeException('视频编码失败（退出码 ' . $encRc . '）：' . $logTail($encLog));
        }
        // 产物必须存在且不是个空壳。
        if (!is_file($tempPath) || filesize($tempPath) < 1024) {
            // 抛错。
            throw new RuntimeException('编码器没有生成有效的输出文件');
        }
        // ★修复 4：二次探测产物时长，与“写入帧数 / 帧率”比对。
        $produced = XuMediaProbe::durationOf($tempPath);
        // 理论时长。
        $want = $frames / (float)$fps;
        // 容差：至少 0.5 秒，否则 1.5%（与 Python 版一致）。
        $tolerance = max(0.5, $want * 0.015);
        // 时长明显不符：说明封装/编码过程丢了内容，判失败。
        if ($produced > 0 && abs($produced - $want) > $tolerance) {
            // 抛错（带具体数字，便于用户判断）。
            throw new RuntimeException('导出结果时长异常：' . number_format($produced, 2) . 's，应为 ' . number_format($want, 2) . 's（文件不完整）');
        }
        // ★修复 2：目标同名自动加序号，绝不覆盖。
        $target = XuPathGuard::uniquePath($targetBase . '.' . $ext);
        // 原子改名：同一磁盘内 rename 要么成功、要么完全没发生。
        if (!@rename($tempPath, $target)) {
            // 改名失败（目标被占用等）。
            throw new RuntimeException('导出文件改名失败，请检查 output 目录权限');
        }
        // 产物文件名。
        $outName = basename($target);
        // 写完成状态（含下载地址）。
        $writeStatus([
            'state' => 'done',                                    // 完成
            'frames' => $frames,                                    // 总帧数
            'percent' => 100.0,                                      // 100%
            'encoder' => $encoder,                                   // 实际编码器
            'output' => $outName,                                   // 文件名
            'url' => '/api/download?file=' . rawurlencode($outName), // 下载地址
            'size' => filesize($target),                          // 文件大小
            'duration' => $produced,                                  // 产物时长（校验通过）
            'message' => '导出完成，共 ' . $frames . ' 帧（' . number_format($produced, 2) . 's）', // 文案
        ]);
        // 清理日志（临时产物已经改名，不用删）。
        XuStore::remove($decLog);
        // 删编码日志。
        XuStore::remove($encLog);
        // 退出成功。
        exit(0);
    } catch (Throwable $e) {
        // ★修复 5/7：先让两个子进程真正“死透”再删文件。
        // 为什么必须等：Windows 上 ffmpeg 还持有输出文件的句柄时 unlink 会失败，
        // 直接删会留下半成品临时文件（这正是原版“残缺文件被当成结果”的温床）。
        $reap($decoder, $encoderProc);
        // 关闭可能还开着的管道（已关闭会警告，用 @ 抑制）。
        if (isset($dpipes[1]) && is_resource($dpipes[1])) {
            // 关闭解码 stdout。
            @fclose($dpipes[1]);
        }
        // 关闭编码 stdin。
        if (isset($epipes[0]) && is_resource($epipes[0])) {
            // 关闭。
            @fclose($epipes[0]);
        }
        // 删临时文件（★修复 2/7：失败绝不留半成品，内部带重试）。
        $cleanup();
        // 所有尝试都失败时，错误信息里带上 ffmpeg 的细节。
        $msg = $e->getMessage();

        // 用户取消：写 cancelled 状态并退出，不算失败。
        if ($msg === '__CANCELLED__' || is_file($cancelFile)) {
            // 清掉取消标志，避免影响同 id 的重试（理论上 id 唯一）。
            XuStore::remove($cancelFile);
            // 写取消状态。
            $writeStatus(['state' => 'cancelled', 'frames' => 0, 'percent' => 0.0, 'message' => '已取消导出', 'encoder' => $encoder]);
            // 正常退出。
            exit(0);
        }
        // “导出中断/时长异常”是最终结论，换编码器也没用，直接失败。
        $fatal = str_contains($msg, '导出中断') || str_contains($msg, '时长异常');
        // 记录本次失败原因。
        $failures[] = $encoder . ' 失败：' . $msg;
        // 致命错误立刻收尾，不再尝试其它编码器（避免浪费几小时）。
        if ($fatal) {
            // 写错误状态（message 里保留“导出中断”字样）。
            $writeStatus([
                'state' => 'error',        // 失败
                'frames' => $frames,        // 已写帧数（便于用户判断截断点）
                'percent' => $expected > 0 ? round(min(100.0, $frames * 100.0 / $expected), 2) : 0.0, // 进度
                'encoder' => $encoder,       // 编码器
                'message' => $msg,           // 具体原因
            ]);
            // 退出码 8 表示导出不完整。
            exit(8);
        }
        // 非致命（例如该显卡编码器初始化失败）：继续试下一个候选。
        continue;
    } finally {
        // 无论成功失败都确保子进程不残留（成功路径上进程已自己退出，这里只是兜底）。
        $kill($decoder);
        // 编码进程同样兜底。
        $kill($encoderProc);
        // 回收解码句柄。
        if (is_resource($decoder)) {
            // 关闭。
            @proc_close($decoder);
        }
        // 回收编码句柄。
        if (is_resource($encoderProc)) {
            // 关闭。
            @proc_close($encoderProc);
        }
        // 记录本次尝试耗时（写进日志文件，便于排查慢编码器）。
        @file_put_contents(
            XuConfig::logDir() . DIRECTORY_SEPARATOR . 'export_' . $id . '.history.log',
            date('Y-m-d H:i:s') . ' encoder=' . $encoder . ' frames=' . $frames . ' 用时=' . round(microtime(true) - $startedAt, 1) . "s\n",
            FILE_APPEND
        );
    }
}

// 所有编码器都失败：把每个候选的原因拼给用户。
$writeStatus([
    'state' => 'error',                    // 失败
    'frames' => 0,                          // 没有可用帧
    'percent' => 0.0,                        // 进度 0
    'message' => '所有编码器均失败：' . implode('；', $failures), // 详细原因
]);
// 清理临时文件（虽然每个分支都已清过，这里兜底一次）。
$cleanup();
// 退出码 9 表示全部候选失败。
exit(9);
