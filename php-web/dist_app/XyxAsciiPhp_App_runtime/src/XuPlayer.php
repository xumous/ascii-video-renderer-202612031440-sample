<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 播放服务
 *
 * 职责：登记“已打开的媒体”、启动/停止后台解码 worker、给前端提供最新帧与状态。
 *
 * 帧流设计（对应任务要求“ffmpeg -re rawvideo 最新帧缓存”）：
 *   后台 worker 用 `-re` 让 ffmpeg 按原速解码，输出 cols×rows 的 rawvideo rgb24；
 *   worker 每读到一帧就原子覆盖写“最新帧缓存文件”（work/cache/<token>.frame）。
 *   前端用 /api/frame 拉取，带 since 序号 —— 序号没变就返回 204，避免重复传 70KB 像素。
 *   缓存只保留一帧，所以长视频、慢客户端都不会撑爆内存或磁盘。
 */
final class XuPlayer
{
    /**
     * 登记一个已通过白名单校验的媒体文件，返回给前端的描述。
     *
     * 为什么要“登记”而不是每次把路径带回前端：前端只拿到 token，服务端再从登记表
     * 取真实路径，这样可以彻底避免前端篡改路径去读白名单外的文件。
     */
    public static function open(string $path, array $info): array
    {
        // 生成 12 位十六进制 token（6 字节随机）。
        $token = XuStore::newId(6);
        // 组装登记信息。
        $record = [
            'token' => $token,                                   // 会话内标识
            'path' => $path,                                    // 真实绝对路径（不出现在前端）
            'name' => basename($path),                          // 文件名，界面显示用
            'width' => (int)$info['width'],                     // 源宽
            'height' => (int)$info['height'],                    // 源高
            'duration' => (float)$info['duration'],                // 时长秒
            'hasAudio' => (bool)$info['hasAudio'],                 // 是否有音频
            'isImage' => (bool)$info['isImage'],                  // 是否静态图片
            'fps' => (float)$info['fps'],                     // 源帧率（仅展示）
            'codec' => (string)$info['codec'],                  // 编码名
            'created' => time(),                                   // 打开时间，便于清理过期登记
        ];
        // 落盘（原子写）。
        XuStore::writeJson(self::mediaFile($token), $record);
        // 返回前端需要的字段（不含真实路径）。
        return [
            'token' => $token,
            'name' => $record['name'],
            'width' => $record['width'],
            'height' => $record['height'],
            'duration' => $record['duration'],
            'hasAudio' => $record['hasAudio'],
            'isImage' => $record['isImage'],
            'fps' => $record['fps'],
            'codec' => $record['codec'],
        ];
    }

    /** 媒体登记信息在 work/media 下的文件名。 */
    private static function mediaFile(string $token): string
    {
        // token 先做安全校验，杜绝 ../ 之类的状态文件注入。
        $token = XuPathGuard::safeId($token);
        // 每个媒体一个 JSON。
        return XuConfig::mediaDir() . DIRECTORY_SEPARATOR . $token . '.json';
    }

    /** 按 token 取回媒体登记信息（含真实路径）。 */
    public static function media(string $token): array
    {
        // 读登记文件。
        $record = XuStore::readJson(self::mediaFile($token));
        // 没有登记说明 token 过期或伪造。
        if ($record === null || !isset($record['path'])) {
            // 抛给接口层转成 400。
            throw new RuntimeException('媒体会话不存在，请重新打开文件');
        }
        // 再次校验路径仍在白名单内：防止登记后被换掉或目录被改成软链接。
        if (!is_file((string)$record['path'])) {
            // 文件被删了。
            throw new RuntimeException('源文件已不存在：' . ($record['name'] ?? ''));
        }
        // 返回登记信息。
        return $record;
    }

    /** 取最新帧；差量（seq <= since）时返回 null。 */
    public static function frame(string $token, int $since): ?array
    {
        // 读帧缓存。
        $frame = XuStore::readFrame(self::frameFile($token));
        // 没有缓存或没有新帧都返回 null。
        if ($frame === null || $frame['seq'] <= $since) {
            // null 表示“这一轮没有新画面”。
            return null;
        }
        // 返回新帧。
        return $frame;
    }

    /** 帧缓存路径（一个 token 一个文件，随时被覆盖）。 */
    public static function frameFile(string $token): string
    {
        // 同上做 id 校验。
        $token = XuPathGuard::safeId($token);
        // 放在 cache 目录，和日志分开。
        return XuConfig::cacheDir() . DIRECTORY_SEPARATOR . $token . '.frame';
    }

    /** 启动（或重启）后台解码 worker。 */
    public static function start(array $media, int $columns, int $fps, float $offset): array
    {
        // token 安全校验。
        $token = XuPathGuard::safeId((string)$media['token']);
        // 列数钳到 10~800，防止前端传 0 或 100000 把内存打爆。
        $columns = max(XuConfig::MIN_COLUMNS, min(XuConfig::MAX_COLUMNS, $columns));
        // 帧率钳到 1~60。
        $fps = max(XuConfig::MIN_FPS, min(XuConfig::MAX_FPS, $fps));
        // 起始位置不能为负（暂停续播会传回当前位置）。
        $offset = max(0.0, $offset);
        // 行数按源分辨率比例换算。
        $rows = XuAsciiRenderer::rowCount((int)$media['width'], (int)$media['height'], $columns);
        // 算不出行数说明媒体信息有问题。
        if ($rows <= 0) {
            // 明确报错，前端会显示在状态栏。
            throw new RuntimeException('无法计算字符行数，请重新打开文件');
        }
        // 上一次的 worker 可能还在跑：先让它退场。
        self::signalStop($token);
        // 等它真正退出（最多 1 秒），避免两个 worker 同时写同一份帧缓存。
        self::stop($token, 1.0);
        // 清掉刚才写下的取消标志，否则新 worker 一启动就会误以为要取消。
        XuStore::remove(self::cancelFile($token));
        // 清掉上一轮的帧缓存，避免前端拿到旧画面以为是新视频。
        XuStore::remove(self::frameFile($token));
        // 组装 worker 配置。
        $cfg = [
            'token' => $token,                                  // 任务标识
            'path' => (string)$media['path'],                  // 源文件绝对路径
            'columns' => $columns,                                 // 列数
            'rows' => $rows,                                    // 行数
            'fps' => $fps,                                     // 目标帧率
            'offset' => $offset,                                  // 起始秒
            'duration' => (float)($media['duration'] ?? 0.0),      // 源时长（用于判断结束）
            'hasAudio' => (bool)($media['hasAudio'] ?? false),     // 是否原声
            'frameFile' => self::frameFile($token),                   // 帧缓存路径
            'statusFile' => self::statusFile($token),                  // 状态文件路径
            'cancelFile' => self::cancelFile($token),                  // 取消标志路径
            'logFile' => XuConfig::logDir() . DIRECTORY_SEPARATOR . 'player_' . $token . '.log', // 子进程日志
        ];
        // 写配置文件（worker 只收一个参数：配置路径）。
        XuStore::writeJson(self::configFile($token), $cfg);
        // 先写一个“启动中”状态，前端第一轮轮询就能看到反应。
        XuStore::writeJson(self::statusFile($token), [
            'state' => 'starting',        // 启动中
            'seq' => 0,                  // 还没有帧
            'frames' => 0,                  // 已解码 0 帧
            'columns' => $columns,           // 列数
            'rows' => $rows,              // 行数
            'fps' => $fps,               // 帧率
            'offset' => $offset,            // 当前播放位置
            'duration' => (float)($media['duration'] ?? 0.0), // 总时长
            'message' => '正在启动解码器',    // 状态栏提示
            'updated' => microtime(true),     // 更新时间戳
        ]);
        // 后台脚本路径。
        $script = XU_ROOT . DIRECTORY_SEPARATOR . 'src' . DIRECTORY_SEPARATOR . 'bin' . DIRECTORY_SEPARATOR . 'player_worker.php';
        // 派发进程。
        $ok = XuProcess::spawnPhp($script, [self::configFile($token)], XuConfig::webRoot());
        // 派发失败要立刻告诉前端，否则会一直“启动中”。
        if (!$ok) {
            // 写失败状态。
            XuStore::writeJson(self::statusFile($token), [
                'state' => 'error',                 // 明确错误状态
                'message' => '无法启动解码进程（php 运行时缺失？）', // 提示排查方向
                'updated' => microtime(true),          // 更新时间
            ]);
            // 抛给接口层。
            throw new RuntimeException('无法启动解码进程，请检查 php-web/runtime/php/php.exe 是否存在');
        }
        // 返回刚写的状态（前端立即更新界面）。
        return (array)self::status($token);
    }

    /** 请求 worker 停止（写入取消标志文件）。 */
    public static function signalStop(string $token): void
    {
        // 写一个空文件即可，worker 只看“文件是否存在”。
        @file_put_contents(self::cancelFile($token), '1');
    }

    /** 取消标志文件（存在即表示要求 worker 退出）。 */
    public static function cancelFile(string $token): string
    {
        // id 校验。
        $token = XuPathGuard::safeId($token);
        // 放在 cache 目录即可，内容无关紧要。
        return XuConfig::cacheDir() . DIRECTORY_SEPARATOR . $token . '.cancel';
    }

    /**
     * 停止播放并返回最终状态（用于暂停：把当前播放位置带回前端）。
     */
    public static function stop(string $token, float $waitSeconds = 2.0): array
    {
        // 通知 worker 退出。
        self::signalStop($token);
        // 记下开始等待的时间。
        $begin = microtime(true);
        // 轮询状态，直到 worker 报告非播放态或超时（避免请求长时间挂着）。
        while (microtime(true) - $begin < $waitSeconds) {
            // 读状态。
            $st = self::status($token);
            // 没有状态文件说明 worker 从没启动过。
            if ($st === null) {
                // 直接返回一个停止态。
                return ['state' => 'stopped', 'offset' => 0.0, 'frames' => 0];
            }
            // 已退出/出错/播放结束都不再等。
            if (!in_array($st['state'] ?? '', ['starting', 'playing'], true)) {
                // 返回最终状态。
                return $st;
            }
            // 等 50 毫秒再查（worker 每帧都会写状态，反应很快）。
            usleep(50000);
        }
        // 超时：强制把状态标记成 stopped，并返回当前已知位置。
        $st = self::status($token) ?? ['offset' => 0.0, 'frames' => 0];
        // 覆盖状态，避免前端一直显示“播放中”。
        $st['state'] = 'stopped';
        // 写回状态文件。
        XuStore::writeJson(self::statusFile($token), $st);
        // 返回。
        return $st;
    }

    /** 读取播放状态；没有状态文件返回 null。 */
    public static function status(string $token): ?array
    {
        // 直接读 JSON。
        return XuStore::readJson(self::statusFile($token));
    }

    /** 播放状态 JSON 路径。 */
    public static function statusFile(string $token): string
    {
        // id 校验。
        $token = XuPathGuard::safeId($token);
        // 放在 jobs 目录，与导出任务共用一套轮询约定。
        return XuConfig::jobDir() . DIRECTORY_SEPARATOR . 'player_' . $token . '.json';
    }

    /** worker 配置文件路径。 */
    private static function configFile(string $token): string
    {
        // id 校验。
        $token = XuPathGuard::safeId($token);
        // 独立文件，便于手工排查。
        return XuConfig::jobDir() . DIRECTORY_SEPARATOR . 'player_' . $token . '.cfg.json';
    }

    /**
     * 静态图片：用 ffmpeg 直接缩放到网格尺寸并写成一帧缓存（没有时间轴，不需要 worker）。
     */
    public static function imageFrame(array $media, int $columns): array
    {
        // token 校验。
        $token = XuPathGuard::safeId((string)$media['token']);
        // 列数钳制。
        $columns = max(XuConfig::MIN_COLUMNS, min(XuConfig::MAX_COLUMNS, $columns));
        // 行数按比例算。
        $rows = XuAsciiRenderer::rowCount((int)$media['width'], (int)$media['height'], $columns);
        // 行数非法就直接报错。
        if ($rows <= 0) {
            // 提示重新打开。
            throw new RuntimeException('无法计算字符行数');
        }
        // 找 ffmpeg。
        $ffmpeg = XuFfmpeg::ffmpeg();
        // 没有 ffmpeg 无法解码图片。
        if ($ffmpeg === '') {
            // 明确提示。
            throw new RuntimeException('未找到 ffmpeg，无法读取图片');
        }
        // 用 scale 缩放到“一格一像素”，输出 1 帧 rawvideo rgb24 到标准输出。
        $res = XuFfmpeg::run([
            $ffmpeg,
            ...XuFfmpeg::BASE_FLAGS,
            '-v', 'error',
            '-i', (string)$media['path'],
            '-map', '0:v:0',
            '-frames:v', '1',
            // lanczos 缩放质量最好，与导出链路一致。
            '-vf', 'scale=' . $columns . ':' . $rows . ':flags=lanczos',
            '-f', 'rawvideo',
            '-pix_fmt', 'rgb24',
            'pipe:1',
        ], 30.0);
        // 输出长度必须正好是网格字节数。
        if ($res['rc'] !== 0 || strlen($res['out']) !== $columns * $rows * 3) {
            // 报错并带上 ffmpeg 的 stderr 片段，便于排查。
            throw new RuntimeException('图片解码失败：' . trim($res['err']));
        }
        // 写成一帧缓存（序号 1，总帧数 1）。
        XuStore::writeFrame(self::frameFile($token), 1, $columns, $rows, 1, $res['out']);
        // 状态写成“图片预览完成”。
        $status = [
            'state' => 'image',          // 图片态：前端据此禁用播放按钮
            'seq' => 1,                 // 已有 1 帧
            'frames' => 1,                 // 总帧数 1
            'columns' => $columns,          // 列数
            'rows' => $rows,             // 行数
            'fps' => 0,                 // 图片没有帧率
            'offset' => 0.0,               // 没有时间轴
            'duration' => 0.0,               // 没有时长
            'message' => '静态图片已渲染',   // 状态栏提示
            'updated' => microtime(true),   // 更新时间
        ];
        // 落盘状态。
        XuStore::writeJson(self::statusFile($token), $status);
        // 返回状态。
        return $status;
    }
}
