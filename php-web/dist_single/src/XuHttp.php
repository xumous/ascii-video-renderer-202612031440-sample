<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— HTTP 输出工具
 *
 * 三件事：
 *   1) 统一 JSON 响应（前端只认 {ok:true,...} / {ok:false,error:...}）；
 *   2) 二进制帧输出（直接吐原始 RGB，比 base64 省 33% 体积）；
 *   3) 带 Range 的文件输出（浏览器 <audio> 播放原声、下载导出视频都要它）。
 *
 * Range 为什么必须自己实现：PHP 内置服务器不会帮你做断点续传，浏览器播放音视频
 * 一定会先发 `Range: bytes=0-`，不返回 206 就可能导致 <audio> 无法播放/无法拖动。
 */
final class XuHttp
{
    /** 输出二进制帧（16 字节头 + RGB 像素）。 */
    public static function frameBinary(int $seq, int $cols, int $rows, int $frames, string $rgb): void
    {
        // 二进制流，不需要字符集。
        header('Content-Type: application/octet-stream');
        // 帧内容每帧都不同，禁止缓存。
        header('Cache-Control: no-store');
        // 长度必须给，浏览器才知道一次读完。
        header('Content-Length: ' . (XuConfig::FRAME_HEADER_BYTES + strlen($rgb)));
        // 头格式必须与前端 app.js 的 DataView 解析一致：'XFRM' + u32 seq + u16 cols + u16 rows + u32 frames。
        echo pack('a4VvvV', XuConfig::FRAME_MAGIC, $seq, $cols, $rows, $frames);
        // 直接输出原始像素。
        echo $rgb;
    }

    /** 204 表示“没有新内容”（前端据此快速进入下一轮轮询）。 */
    public static function noContent(): void
    {
        // 无内容状态码。
        http_response_code(204);
        // 204 不允许有响应体，这里清掉可能存在的输出缓冲。
        while (ob_get_level() > 0) {
            // 逐层清空。
            ob_end_clean();
        }
    }

    /**
     * 输出文件，支持 HTTP Range（206 断点续传）。
     *
     * @param string $path 已通过白名单校验的绝对路径
     * @param bool $asAttachment 是否作为附件下载（加 Content-Disposition）
     */
    public static function streamFile(string $path, bool $asAttachment = false): void
    {
        // 文件必须存在。
        if (!is_file($path)) {
            // 404。
            self::fail('文件不存在', 404);
            // 结束。
            return;
        }
        // 文件大小。
        $size = (int)filesize($path);
        // 默认整段输出。
        $start = 0;
        // 结束字节（含）。
        $end = $size - 1;
        // 是否部分内容。
        $partial = false;
        // 取请求头里的 Range。
        $range = $_SERVER['HTTP_RANGE'] ?? '';
        // 形如 bytes=0-1023 或 bytes=1024-。
        if (is_string($range) && preg_match('/bytes=(\d*)-(\d*)/', $range, $m) === 1) {
            // 起点缺省为 0。
            $start = ($m[1] === '') ? 0 : (int)$m[1];
            // 终点缺省为文件末尾。
            $end = ($m[2] === '') ? $size - 1 : (int)$m[2];
            // 请求从末尾倒数的范围（bytes=-1024）暂不支持，按整段返回即可。
            if ($m[1] === '' && $m[2] !== '') {
                // 从末尾取 N 字节。
                $start = max(0, $size - (int)$m[2]);
                // 到文件末尾。
                $end = $size - 1;
            }
            // 越界修正。
            if ($start > $end || $start >= $size) {
                // 416 表示范围不可满足，浏览器会重新发起整段请求。
                http_response_code(416);
                // 告知真实大小。
                header('Content-Range: bytes */' . $size);
                // 结束。
                return;
            }
            // 终点不能超过文件末尾。
            $end = min($end, $size - 1);
            // 标记为部分内容。
            $partial = true;
        }
        // 设置状态码。
        http_response_code($partial ? 206 : 200);
        // 告诉浏览器支持断点续传。
        header('Accept-Ranges: bytes');
        // MIME 类型。
        header('Content-Type: ' . self::mimeOf($path));
        // 声明本次输出的字节数（必须准确，否则 audio 会一直等待）。
        header('Content-Length: ' . ($end - $start + 1));
        // 部分内容必须带 Content-Range。
        if ($partial) {
            // 标准格式：bytes 起-止/总长。
            header('Content-Range: bytes ' . $start . '-' . $end . '/' . $size);
        }
        // 附件下载：文件名用 RFC5987 编码，中文名也不会乱码。
        if ($asAttachment) {
            // 纯 ASCII 兜底名。
            $fallback = preg_replace('/[^\x20-\x7E]/', '_', basename($path)) ?? 'download';
            // 输出 Content-Disposition。
            header('Content-Disposition: attachment; filename="' . $fallback . '"; filename*=UTF-8\'\'' . rawurlencode(basename($path)));
        }
        // 关掉输出缓冲，避免大文件先把内存写满。
        while (ob_get_level() > 0) {
            // 逐层关闭。
            ob_end_clean();
        }
        // 打开文件。
        $fp = @fopen($path, 'rb');
        // 打不开就 500。
        if ($fp === false) {
            // 无法读取。
            self::fail('文件读取失败', 500);
            // 结束。
            return;
        }
        // 定位到起点（Range 续传的关键）。
        fseek($fp, $start);
        // 剩余字节数。
        $remain = $end - $start + 1;
        // 分块输出，64KB 一块，既省内存又不会让浏览器等太久。
        while ($remain > 0 && !feof($fp)) {
            // 本次读取长度。
            $chunk = fread($fp, min(65536, $remain));
            // 读不到就结束（文件被截断等异常）。
            if ($chunk === false || $chunk === '') {
                // 跳出。
                break;
            }
            // 输出。
            echo $chunk;
            // 累计剩余。
            $remain -= strlen($chunk);
            // 立刻冲刷到浏览器，视频才能“边下边播”。
            flush();
        }
        // 关闭文件句柄。
        fclose($fp);
        // 结束。
        return;
    }

    /** 输出失败 JSON。 */
    public static function fail(string $message, int $code = 400): void
    {
        // 统一失败结构。
        self::json(['ok' => false, 'error' => $message], $code);
    }

    /** 输出 JSON 并结束请求。 */
    public static function json(array $data, int $code = 200): void
    {
        // 状态码（必须在输出内容之前设置）。
        http_response_code($code);
        // 明确 JSON + UTF-8，前端不用猜。
        header('Content-Type: application/json; charset=utf-8');
        // 接口结果随时在变，禁止任何缓存。
        header('Cache-Control: no-store, no-cache, must-revalidate');
        // 输出 JSON；中文不转义，便于人直接看接口返回。
        echo json_encode($data, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
        // 结束请求（避免后面还有输出）。
        return;
    }

    /** 按扩展名给出 MIME 类型。 */
    public static function mimeOf(string $path): string
    {
        // 取小写扩展名。
        $ext = strtolower(pathinfo($path, PATHINFO_EXTENSION));
        // 常用类型映射表。
        $map = [
            'mp4' => 'video/mp4',
            'm4v' => 'video/mp4',
            'mkv' => 'video/x-matroska',
            'webm' => 'video/webm',
            'mov' => 'video/quicktime',
            'avi' => 'video/x-msvideo',
            'wmv' => 'video/x-ms-wmv',
            'flv' => 'video/x-flv',
            'mpg' => 'video/mpeg',
            'mpeg' => 'video/mpeg',
            'ts' => 'video/mp2t',
            'txt' => 'text/plain; charset=utf-8',
            'png' => 'image/png',
            'jpg' => 'image/jpeg',
            'jpeg' => 'image/jpeg',
            'gif' => 'image/gif',
            'bmp' => 'image/bmp',
            'webp' => 'image/webp',
        ];
        // 表里有就用表里的，没有按二进制流处理。
        return $map[$ext] ?? 'application/octet-stream';
    }
}
