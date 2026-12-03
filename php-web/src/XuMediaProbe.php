<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 媒体探测
 *
 * 两条路径（对应 SPEC 第 1 节第 11 条）：
 *   1) 有 ffprobe 时读 JSON，字段齐全、解析稳定；
 *   2) 没有 ffprobe（或 JSON 解析失败）时用 `ffmpeg -i` 的文本输出兜底，
 *      只读输入时 ffmpeg 退出码非 0 是正常现象，能否解析出分辨率才是判据。
 *
 * 额外处理：手机竖拍视频带 rotate=90/270，必须交换宽高，否则字符画比例会错。
 */
final class XuMediaProbe
{
    /** Rec.709 无关，这里是媒体探测结果的数据结构约定（用关联数组，便于 json_encode）。 */
    public const EMPTY_INFO = [
        'width' => 0,      // 视频宽（已按旋转角交换）
        'height' => 0,      // 视频高
        'duration' => 0.0,    // 时长秒；0 表示未知（图片、流式输入）
        'hasAudio' => false,  // 是否含音频流
        'isImage' => false,  // 是否是静态图片
        'fps' => 0.0,    // 源视频平均帧率（仅用于界面显示）
        'codec' => '',     // 视频编码名，如 h264
        'format' => '',     // 容器格式，如 mov,mp4,m4a,3gp,3g2,mj2
        'error' => '',     // 非空表示探测失败原因
    ];

    /** 只读取时长（用于导出后的产物校验）。 */
    public static function durationOf(string $path): float
    {
        // 复用 probe，取 duration 字段。
        $info = self::probe($path);
        // 返回秒数（失败为 0）。
        return (float)$info['duration'];
    }

    /**
     * 读取媒体信息。
     *
     * @param string $path 已通过白名单校验的绝对路径
     * @return array 见 EMPTY_INFO
     */
    public static function probe(string $path): array
    {
        // 文件不存在直接返回错误，避免 ffprobe 报一堆难懂的错。
        if (!is_file($path)) {
            // 复制一份空信息防止常量被改。
            $info = self::EMPTY_INFO;
            // 明确错误文案。
            $info['error'] = '文件不存在：' . $path;
            // 直接返回。
            return $info;
        }
        // 图片扩展名先标记，后面 ffprobe 结果会覆盖。
        $preIsImage = self::isImagePath($path);
        // 找 ffprobe。
        $ffprobe = XuFfmpeg::ffprobe();
        // 有 ffprobe 时优先走 JSON。
        if ($ffprobe !== '') {
            // -show_format -show_streams 一次性拿全，输出 JSON。
            $res = XuFfmpeg::run([
                $ffprobe,
                '-v', 'error',
                '-print_format', 'json',
                '-show_format',
                '-show_streams',
                $path,
            ], 30.0);
            // 退出码 0 且有输出才尝试解析。
            if ($res['rc'] === 0 && $res['out'] !== '') {
                // 解析 JSON（失败返回 null）。
                $data = json_decode($res['out'], true);
                // 解析成功且结构正确。
                if (is_array($data)) {
                    // 以空信息为底稿。
                    $info = self::EMPTY_INFO;
                    // 容器格式名。
                    $info['format'] = (string)($data['format']['format_name'] ?? '');
                    // format.duration 通常最准，优先使用。
                    $info['duration'] = (float)($data['format']['duration'] ?? 0);
                    // 是否已找到第一条视频流。
                    $found = false;
                    // 旋转角度（从 tags 或 side_data 取）。
                    $rotation = 0;
                    // 遍历所有流。
                    foreach (($data['streams'] ?? []) as $s) {
                        // 流类型。
                        $type = $s['codec_type'] ?? '';
                        // 音频流：只关心“有没有”。
                        if ($type === 'audio') {
                            // 标记有音频。
                            $info['hasAudio'] = true;
                            // 继续看下一个流。
                            continue;
                        }
                        // 只要第一条视频流（封面 attached_pic 在 mp3 里也会出现，用 disposition 排除）。
                        if ($type !== 'video' || $found) {
                            // 不是视频或者已找到，跳过。
                            continue;
                        }
                        // 封面图标记：disposition.attached_pic = 1。
                        if ((int)($s['disposition']['attached_pic'] ?? 0) === 1) {
                            // 跳过封面，继续找真正的视频流。
                            continue;
                        }
                        // 找到了。
                        $found = true;
                        // 宽。
                        $info['width'] = (int)($s['width'] ?? 0);
                        // 高。
                        $info['height'] = (int)($s['height'] ?? 0);
                        // 编码名。
                        $info['codec'] = (string)($s['codec_name'] ?? '');
                        // 流级时长兜底（某些容器只有流级时长）。
                        if ($info['duration'] <= 0) {
                            // 用流时长。
                            $info['duration'] = (float)($s['duration'] ?? 0);
                        }
                        // 平均帧率形如 "24/1"，解析成浮点。
                        $rate = (string)($s['avg_frame_rate'] ?? '');
                        // 含斜杠才解析，避免除零。
                        if ($rate !== '' && str_contains($rate, '/')) {
                            // 拆分子分母。
                            [$num, $den] = explode('/', $rate, 2);
                            // 分母非 0 才算有效。
                            if ((float)$den > 0) {
                                // 计算帧率。
                                $info['fps'] = (float)$num / (float)$den;
                            }
                        }
                        // 老式 rotate 标签。
                        if (isset($s['tags']['rotate'])) {
                            // 转整数。
                            $rotation = (int)((float)$s['tags']['rotate']);
                        }
                        // 新式 side_data rotation（度，通常为负）。
                        foreach (($s['side_data_list'] ?? []) as $sd) {
                            // 有 rotation 字段就覆盖。
                            if (isset($sd['rotation'])) {
                                // 四舍五入取整。
                                $rotation = (int)round((float)$sd['rotation']);
                            }
                        }
                        // 图片流（png/mjpeg/bmp/webp）没有帧率概念，标记出来。
                        if (in_array($info['codec'], ['png', 'mjpeg', 'bmp', 'webp', 'gif'], true)) {
                            // 标记为图片。
                            $info['isImage'] = true;
                        }
                    }
                    // 旋转 90/270 度必须交换宽高。
                    $deg = (($rotation % 360) + 360) % 360;
                    // 判断是否竖直方向旋转。
                    if ($deg === 90 || $deg === 270) {
                        // 交换宽高。
                        [$info['width'], $info['height']] = [$info['height'], $info['width']];
                    }
                    // 容器格式名里带 image2 / png_pipe 之类的也是图片。
                    if (str_contains($info['format'], 'image2') || str_contains($info['format'], '_pipe')) {
                        // 标记图片。
                        $info['isImage'] = true;
                    }
                    // 扩展名说它是图片时以扩展名为准（覆盖上面可能的不一致）。
                    if ($preIsImage) {
                        // 强制标记图片。
                        $info['isImage'] = true;
                    }
                    // 拿到有效宽高就算成功。
                    if ($found && $info['width'] > 0 && $info['height'] > 0) {
                        // 图片时长记为 0，界面显示“静态图片”。
                        if ($info['isImage']) {
                            // 0 表示没有时间轴。
                            $info['duration'] = 0.0;
                        }
                        // 返回结果。
                        return $info;
                    }
                }
            }
        }
        // ffmpeg -i 兜底：只读输入时退出码非 0 属于正常现象。
        $ffmpeg = XuFfmpeg::ffmpeg();
        // 有 ffmpeg 才能兜底。
        if ($ffmpeg !== '') {
            // -v info 是为了让版本/流信息完整打印到 stderr。
            $res = XuFfmpeg::run([$ffmpeg, ...XuFfmpeg::BASE_FLAGS, '-v', 'info', '-i', $path], 30.0);
            // stderr 里才是媒体信息。
            $info = self::parseFfmpegInfo($res['err'] . $res['out'], $path);
            // 解析出宽高就算成功。
            if ($info['width'] > 0 && $info['height'] > 0) {
                // 图片时长统一记 0。
                if ($info['isImage']) {
                    // 静态图片没有时间轴。
                    $info['duration'] = 0.0;
                }
                // 返回。
                return $info;
            }
            // 已经带有错误信息就直接返回。
            if ($info['error'] === '') {
                // 补齐兜底错误文案。
                $info['error'] = '无法解析视频信息';
            }
            // 返回失败结果。
            return $info;
        }
        // 连 ffmpeg 都没有：这是部署问题，前端要提示用户放好 ffmpeg。
        $info = self::EMPTY_INFO;
        // 明确的部署提示。
        $info['error'] = '未找到可用的 ffmpeg / ffprobe，请把 ffmpeg 放到 php-web/ffmpeg 或加入 PATH';
        // 返回。
        return $info;
    }

    /** 从扩展名判断是否图片（图片没有时长，播放逻辑要区别对待）。 */
    public static function isImagePath(string $path): bool
    {
        // 取小写扩展名。
        $ext = strtolower(pathinfo($path, PATHINFO_EXTENSION));
        // 在图片白名单里就是图片。
        return in_array($ext, XuConfig::IMAGE_EXT, true);
    }

    /** 没有 ffprobe 时的兜底：从 `ffmpeg -i` 的文本里解析分辨率、时长、音频。 */
    private static function parseFfmpegInfo(string $text, string $path): array
    {
        // 以“空信息”为底稿，解析到哪项填哪项。
        $info = self::EMPTY_INFO;
        // 图片按扩展名先标出来（图片的 Duration 常常是 N/A）。
        $info['isImage'] = self::isImagePath($path);
        // 时长：取 "Duration: 00:00:04.00" 那一行。
        if (preg_match('/Duration:\s*(\d+:\d{1,2}:\d{1,2}(?:[.,]\d+)?)/', $text, $m) === 1) {
            // 转成秒。
            $info['duration'] = self::parseTimecode($m[1]);
        }
        // 是否找到第一条真正的视频流（要跳过 attached pic 封面图）。
        $videoFound = false;
        // 逐行扫描。
        foreach (preg_split('/\r?\n/', $text) as $line) {
            // 去掉首尾空白，方便判断。
            $line = trim($line);
            // 任意一行含 Audio: 就认为有音轨（封面图场景之外的误判概率极低）。
            if (str_contains($line, 'Audio:')) {
                // 标记有音频。
                $info['hasAudio'] = true;
            }
            // 还没找到视频流，且这一行是视频流描述。
            if (!$videoFound && str_contains($line, 'Video:') && !str_contains($line, 'attached pic')) {
                // 标记已找到。
                $videoFound = true;
                // 形如 "1920x1080 [SAR 1:1 DAR 16:9]" 或 "1920x1080, 30 fps"。
                if (preg_match('/(\d{2,5})x(\d{2,5})(?=[\s,\[\(]|$)/', $line, $sm) === 1) {
                    // 宽。
                    $info['width'] = (int)$sm[1];
                    // 高。
                    $info['height'] = (int)$sm[2];
                }
                // 顺带取编码名（Video: h264 ...）。
                if (preg_match('/Video:\s*([a-zA-Z0-9_]+)/', $line, $cm) === 1) {
                    // 记录编码。
                    $info['codec'] = strtolower($cm[1]);
                }
                // 顺带取源帧率（"30 fps" 或 "29.97 fps"）。
                if (preg_match('/([\d.]+)\s*fps/', $line, $fm) === 1) {
                    // 转成浮点。
                    $info['fps'] = (float)$fm[1];
                }
            }
        }
        // 旋转信息可能出现在 Side data 或 metadata 里，形如 "rotation of -90"。
        if (preg_match('/rotation\s+of\s+(-?\d+)/', $text, $rm) === 1) {
            // 取模 360 归一化。
            $deg = ((int)$rm[1]) % 360;
            // 竖拍视频 90/270 度要交换宽高，否则比例全错。
            if ($deg === 90 || $deg === 270 || $deg === -90 || $deg === -270) {
                // 交换宽高。
                [$info['width'], $info['height']] = [$info['height'], $info['width']];
            }
        }
        // 没找到视频流或宽高非法，给出明确错误。
        if (!$videoFound || $info['width'] <= 0 || $info['height'] <= 0) {
            // 图片有时不会有 Video: 行（例如 image2 以外的封装），这里再兜一次。
            if ($info['isImage'] && preg_match('/(\d{2,5})x(\d{2,5})/', $text, $im) === 1) {
                // 直接用文本里第一个 WxH。
                $info['width'] = (int)$im[1];
                // 高。
                $info['height'] = (int)$im[2];
            } else {
                // 真正的失败原因。
                $info['error'] = '文件中没有可用的视频流';
            }
        }
        // 返回探测结果。
        return $info;
    }

    /** 把 "00:01:23.45" 形式的时间戳解析成秒；失败返回 0。 */
    private static function parseTimecode(string $text): float
    {
        // 时:分:秒(.毫秒)，分钟允许 1~2 位，秒允许带小数。
        if (preg_match('/(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)/', $text, $m) !== 1) {
            // 解析不到就返回 0，调用方按“未知时长”处理。
            return 0.0;
        }
        // 按 3600/60/1 加权求和；逗号小数点是某些本地化版本的写法。
        return (int)$m[1] * 3600 + (int)$m[2] * 60 + (float)str_replace(',', '.', $m[3]);
    }
}
