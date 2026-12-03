<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 状态/帧缓存读写
 *
 * 为什么需要这一层：PHP 内置服务器是单进程单线程的，网页请求不能“一边解码一边返回”，
 * 于是把耗时的解码/编码放到后台 CLI 进程，状态用 JSON 文件、最新帧用二进制文件在
 * 两个进程之间传递。这里所有写入都用“临时文件 + 原子改名”，保证读的一方永远看不到
 * 写了一半的内容（长视频导出几小时，这点尤其重要）。
 */
final class XuStore
{
    /** 读 JSON 状态文件；不存在/损坏返回 null（调用方按“任务不存在”处理）。 */
    public static function readJson(string $file): ?array
    {
        // 文件不在就没得读。
        if (!is_file($file)) {
            // null 表示“没有这个任务”。
            return null;
        }
        // 一次读完（状态文件很小）。
        $raw = @file_get_contents($file);
        // 读失败按不存在处理。
        if ($raw === false || $raw === '') {
            // 可能正好被改名替换，返回 null 让前端下一次轮询再取。
            return null;
        }
        // 解析 JSON。
        $data = json_decode($raw, true);
        // 不是数组说明写坏了（极少见），同样返回 null。
        return is_array($data) ? $data : null;
    }

    /** 原子写 JSON：先写 .tmp 再改名，避免读到半截文件。 */
    public static function writeJson(string $file, array $data): void
    {
        // 保证目录存在（worker 可能在第一次写入时才发现目录被清掉了）。
        $dir = dirname($file);
        // 目录不存在就建。
        if (!is_dir($dir)) {
            // 递归创建，失败时下面写文件会报错，这里不额外处理。
            @mkdir($dir, 0755, true);
        }
        // 编码成 JSON：不转义中文和斜杠，方便人直接看状态文件。
        $json = json_encode($data, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
        // 编码失败（理论上不会）就写个最小对象，避免静默失败。
        if ($json === false) {
            // 兜底内容。
            $json = '{"ok":false,"error":"状态序列化失败"}';
        }
        // 临时文件名带进程号，避免两个 worker 同时写同名临时文件。
        $tmp = $file . '.tmp' . getmypid();
        // 写入临时文件。
        $ok = @file_put_contents($tmp, $json, LOCK_EX);
        // 写成功才改名。
        if ($ok !== false) {
            // Windows 上目标被占用时 rename 会失败，重试几次。
            for ($i = 0; $i < 5; $i++) {
                // 尝试原子替换。
                if (@rename($tmp, $file)) {
                    // 成功即可返回。
                    return;
                }
                // 等 10 毫秒再试（读方只是瞬间打开文件）。
                usleep(10000);
            }
        }
        // 兜底：直接覆盖写（极端情况下宁可偶尔读到半截，也不能丢状态）。
        @file_put_contents($file, $json, LOCK_EX);
        // 清掉临时文件。
        @unlink($tmp);
    }

    /** 读最新帧缓存；没有或格式不符返回 null。 */
    public static function readFrame(string $file): ?array
    {
        // 不存在直接返回 null（前端据此显示“等待首帧”）。
        if (!is_file($file)) {
            // 没有帧。
            return null;
        }
        // 读整个文件：16 字节头 + cols*rows*3 字节像素，最大约 800×450×3≈1MB，能接受。
        $raw = @file_get_contents($file);
        // 读失败按没有帧处理。
        if ($raw === false || strlen($raw) < XuConfig::FRAME_HEADER_BYTES) {
            // 可能是刚被替换，下一次轮询再取。
            return null;
        }
        // 解析 16 字节头：4 字节魔数 + 4 字节序号 + 2 字节列 + 2 字节行 + 4 字节总帧数。
        $head = unpack('a4magic/Vseq/vcols/vrows/Vframes', substr($raw, 0, XuConfig::FRAME_HEADER_BYTES));
        // 魔数不对说明不是帧文件（或格式升级了），直接忽略。
        if (!is_array($head) || $head['magic'] !== XuConfig::FRAME_MAGIC) {
            // 按无效帧处理。
            return null;
        }
        // 像素数据。
        $rgb = substr($raw, XuConfig::FRAME_HEADER_BYTES);
        // 长度必须与列×行×3 完全一致，否则说明读到半截，丢弃这次。
        if (strlen($rgb) !== $head['cols'] * $head['rows'] * 3) {
            // 尺寸不符。
            return null;
        }
        // 返回解析结果。
        return [
            'seq' => (int)$head['seq'],      // 帧序号（前端用来判断“有没有新帧”）
            'cols' => (int)$head['cols'],     // 列数
            'rows' => (int)$head['rows'],     // 行数
            'frames' => (int)$head['frames'],   // 已解码总帧数（换算播放位置）
            'rgb' => $rgb,                    // 原始 RGB 网格像素
        ];
    }

    /** 原子写最新帧缓存（后台解码 worker 调用）。 */
    public static function writeFrame(string $file, int $seq, int $cols, int $rows, int $frames, string $rgb): void
    {
        // 打包 16 字节头；格式必须与 readFrame 的 unpack 完全对应。
        $bin = pack('a4VvvV', XuConfig::FRAME_MAGIC, $seq, $cols, $rows, $frames) . $rgb;
        // 临时文件带进程号，避免与另一个播放任务的 worker 撞名。
        $tmp = $file . '.tmp' . getmypid();
        // 写临时文件（写失败说明磁盘满，交给上层异常处理）。
        if (@file_put_contents($tmp, $bin) === false) {
            // 写失败直接抛异常，worker 会终止并记录原因。
            throw new RuntimeException('帧缓存写入失败：' . $file);
        }
        // 原子改名替换旧帧；被读方短暂占用时重试。
        for ($i = 0; $i < 5; $i++) {
            // 改名成功就结束。
            if (@rename($tmp, $file)) {
                // 完成。
                return;
            }
            // 等 5 毫秒再试。
            usleep(5000);
        }
        // 重试仍失败：删临时文件，跳过这一帧（丢一帧比阻塞整个播放进程好）。
        @unlink($tmp);
    }

    /** 删除文件，失败不报错（清理临时文件不该掩盖真正的错误）。 */
    public static function remove(string $file): void
    {
        // 存在才删。
        if (is_file($file)) {
            // 加 @ 抑制“文件被占用”的告警。
            @unlink($file);
        }
    }

    /** 生成 16 位十六进制随机 id（用于 token / 导出任务号）。 */
    public static function newId(int $bytes = 8): string
    {
        // random_bytes 是密码学安全随机源，避免被猜出任务号。
        return bin2hex(random_bytes($bytes));
    }
}
