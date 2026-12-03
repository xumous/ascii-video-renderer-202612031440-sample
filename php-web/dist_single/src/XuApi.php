<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 接口路由
 *
 * 所有接口都在 /api/ 下，统一返回 JSON（帧接口和下载接口除外，它们返回二进制）。
 * 路由用最直白的 switch 而不是框架：本项目只有十几个接口，引入框架反而增加部署负担。
 *
 * 安全约定（SPEC 第 10 节）：
 *   * 任何文件路径都必须过 XuPathGuard（白名单 + 拒绝 ..）；
 *   * 任何任务号必须过 safeId（只允许字母数字下划线）；
 *   * 下载只认 output 目录里的纯文件名。
 */
final class XuApi
{
    /** 入口：处理一次 API 请求。 */
    public static function handle(string $path): void
    {
        // 去掉 "/api" 前缀与首尾斜杠，得到如 "player/start" 的路由名。
        $route = trim(substr($path, 4), '/');
        // 统一收口异常：参数类错误一律 400，附中文原因。
        try {
            // 用 switch 分发（这些处理函数都是 void，switch 写法比 match 更不容易踩类型约束）。
            switch ($route) {
                case 'info':
                    // 应用/ffmpeg 信息。
                    self::info();
                    // 结束分发。
                    break;
                case 'probe':
                    // 探测指定媒体。
                    self::probe();
                    // 结束分发。
                    break;
                case 'open':
                    // 打开（上传或本地路径）。
                    self::open();
                    // 结束分发。
                    break;
                case 'player/start':
                    // 开始播放。
                    self::playerStart();
                    // 结束分发。
                    break;
                case 'player/pause':
                    // 暂停。
                    self::playerPause();
                    // 结束分发。
                    break;
                case 'player/stop':
                    // 停止。
                    self::playerStop();
                    // 结束分发。
                    break;
                case 'player/status':
                    // 播放状态。
                    self::playerStatus();
                    // 结束分发。
                    break;
                case 'frame':
                    // 最新帧（二进制）。
                    self::frame();
                    // 结束分发。
                    break;
                case 'audio':
                    // 原声（Range 输出）。
                    self::audio();
                    // 结束分发。
                    break;
                case 'export/start':
                    // 启动导出任务。
                    self::exportStart();
                    // 结束分发。
                    break;
                case 'export/status':
                    // 导出进度。
                    self::exportStatus();
                    // 结束分发。
                    break;
                case 'export/cancel':
                    // 取消导出。
                    self::exportCancel();
                    // 结束分发。
                    break;
                case 'text':
                    // 导出 TXT。
                    self::exportText();
                    // 结束分发。
                    break;
                case 'download':
                    // 下载产物。
                    self::download();
                    // 结束分发。
                    break;
                default:
                    // 其它一律 404，避免暴露内部结构。
                    XuHttp::fail('接口不存在：/' . $route, 404);
                    // 结束分发。
                    break;
            }
        } catch (RuntimeException $e) {
            // 业务异常（参数错、越权、找不到文件）统一 400，信息直接给用户看。
            XuHttp::fail($e->getMessage(), 400);
        }
    }

    /** GET /api/info —— 应用与 ffmpeg 信息，页面初始化时调用。 */
    private static function info(): void
    {
        // 返回静态配置 + ffmpeg 状态。
        XuHttp::json([
            'ok' => true,
            'app' => [
                'name' => XuConfig::APP_NAME,       // 程序名
                'version' => XuConfig::VERSION,        // 版本
                'port' => XuConfig::PORT,           // 监听端口
                'author' => '徐某',                    // 署名
                'php' => PHP_VERSION,              // PHP 版本（显示在状态栏排查环境）
            ],
            'atlas' => [
                'cellW' => XuConfig::CELL_W,        // 字符格宽
                'cellH' => XuConfig::CELL_H,        // 字符格高
                'glyphs' => XuConfig::GLYPH_COUNT,   // 字符数量
                'blobBytes' => 3391,                     // 图集字节数（前端校验用）
            ],
            'defaults' => [
                'columns' => XuConfig::DEFAULT_COLUMNS, // 默认列数
                'fps' => XuConfig::DEFAULT_FPS,     // 默认帧率
                'volume' => XuConfig::DEFAULT_VOLUME,  // 默认音量
            ],
            'limits' => [
                'minColumns' => XuConfig::MIN_COLUMNS,   // 列数下限
                'maxColumns' => XuConfig::MAX_COLUMNS,   // 列数上限
                'minFps' => XuConfig::MIN_FPS,       // 帧率下限
                'maxFps' => XuConfig::MAX_FPS,       // 帧率上限
            ],
            'ffmpeg' => [
                'path' => XuFfmpeg::ffmpeg(),        // ffmpeg 路径（空表示没找到）
                'version' => XuFfmpeg::versionText(),   // 版本首行
            ],
            'roots' => XuConfig::mediaRoots(),        // 允许打开的目录（界面提示用）
        ]);
    }

    /** GET /api/probe —— 探测本地媒体（自检/调试用）。 */
    private static function probe(): void
    {
        // 取参数。
        $in = self::input();
        // 解析并校验路径（白名单）。
        $path = XuPathGuard::resolveMedia(self::str($in, 'path'));
        // 探测。
        $info = XuMediaProbe::probe($path);
        // 探测失败要报错。
        if ((int)$info['width'] <= 0) {
            // 带上探测错误原因。
            XuHttp::fail($info['error'] !== '' ? $info['error'] : '无法解析媒体信息', 400);
            // 结束。
            return;
        }
        // 返回结果（含按默认列数算出的行数，方便前端预估画布尺寸）。
        XuHttp::json([
            'ok' => true,
            'file' => basename($path),
            'media' => [
                'width' => (int)$info['width'],
                'height' => (int)$info['height'],
                'duration' => (float)$info['duration'],
                'hasAudio' => (bool)$info['hasAudio'],
                'isImage' => (bool)$info['isImage'],
                'fps' => (float)$info['fps'],
                'codec' => (string)$info['codec'],
                'format' => (string)$info['format'],
            ],
            'rows' => XuAsciiRenderer::rowCount((int)$info['width'], (int)$info['height'], XuConfig::DEFAULT_COLUMNS),
        ]);
    }

    /** 读请求参数：同时支持 JSON 体和表单体。 */
    private static function input(): array
    {
        // 原始请求体（JSON 提交时用）。
        $raw = file_get_contents('php://input');
        // 解析 JSON。
        $json = is_string($raw) && $raw !== '' ? json_decode($raw, true) : null;
        // JSON 不是数组就退回表单。
        if (!is_array($json)) {
            // 表单参数。
            $json = [];
        }
        // 合并表单与 JSON，JSON 优先（同名时覆盖）。
        return array_merge($_GET, $_POST, $json);
    }

    /** 取字符串参数（去空白）。 */
    private static function str(array $in, string $key, string $default = ''): string
    {
        // 不存在就用默认值。
        if (!isset($in[$key]) || !is_scalar($in[$key])) {
            // 默认值。
            return $default;
        }
        // 转字符串并去空白。
        return trim((string)$in[$key]);
    }

    /** POST /api/open —— 打开媒体：支持上传文件或服务端白名单路径。 */
    private static function open(): void
    {
        // 取参数。
        $in = self::input();
        // 最终可信路径。
        $path = '';
        // 优先处理上传（multipart 表单字段名 file）。
        if (isset($_FILES['file']) && is_array($_FILES['file'])) {
            // 文件数组。
            $file = $_FILES['file'];
            // 上传错误码。
            $err = (int)($file['error'] ?? UPLOAD_ERR_NO_FILE);
            // 非 0 都是失败，给出中文原因。
            if ($err !== UPLOAD_ERR_OK) {
                // 常见错误翻译成用户能看懂的提示。
                $messages = [
                    UPLOAD_ERR_INI_SIZE => '文件超过上传上限（php.ini 的 upload_max_filesize）',
                    UPLOAD_ERR_FORM_SIZE => '文件超过表单上限',
                    UPLOAD_ERR_PARTIAL => '文件只上传了一部分，请重试',
                    UPLOAD_ERR_NO_FILE => '没有收到文件',
                    UPLOAD_ERR_NO_TMP_DIR => '缺少临时目录',
                    UPLOAD_ERR_CANT_WRITE => '写入磁盘失败',
                    UPLOAD_ERR_EXTENSION => '上传被 PHP 扩展中断',
                ];
                // 抛业务异常。
                throw new RuntimeException($messages[$err] ?? ('上传失败（错误码 ' . $err . '）'));
            }
            // 原始文件名。
            $original = XuPathGuard::sanitizeName((string)($file['name'] ?? 'upload.bin'));
            // 扩展名白名单先查一遍，避免把无关文件搬进上传目录。
            $ext = strtolower(pathinfo($original, PATHINFO_EXTENSION));
            // 允许的类型。
            $allow = array_merge(XuConfig::VIDEO_EXT, XuConfig::IMAGE_EXT);
            // 不在白名单就拒绝。
            if (!in_array($ext, $allow, true)) {
                // 明确提示。
                throw new RuntimeException('不支持的文件类型：.' . $ext);
            }
            // 目标路径：上传目录 + 唯一文件名（重名自动加 _1）。
            $target = XuPathGuard::uniquePath(XuConfig::uploadDir() . DIRECTORY_SEPARATOR . $original);
            // 移动上传的临时文件；move_uploaded_file 会校验“确实是上传上来的”。
            if (!@move_uploaded_file((string)$file['tmp_name'], $target)) {
                // 失败提示。
                throw new RuntimeException('保存上传文件失败，请检查 work/uploads 目录权限');
            }
            // 上传后的路径就是媒体路径。
            $path = $target;
        } else {
            // 没有上传：按本地路径打开（需在服务端白名单目录内）。
            $path = XuPathGuard::resolveMedia(self::str($in, 'path'));
        }
        // 探测媒体信息。
        $info = XuMediaProbe::probe($path);
        // 没有有效视频流就报错（图片宽高也走这里）。
        if ((int)$info['width'] <= 0 || (int)$info['height'] <= 0) {
            // 提示具体原因。
            throw new RuntimeException($info['error'] !== '' ? $info['error'] : '无法解析该文件');
        }
        // 登记会话，拿 token。
        $media = XuPlayer::open($path, $info);
        // 返回给前端。
        XuHttp::json([
            'ok' => true,
            'media' => $media,
            // 按默认列数算的行数，前端用来设置画布初始尺寸。
            'rows' => XuAsciiRenderer::rowCount($media['width'], $media['height'], XuConfig::DEFAULT_COLUMNS),
            'ffmpeg' => XuFfmpeg::versionText(),
        ]);
    }

    /** POST /api/player/start —— 开始/继续播放。 */
    private static function playerStart(): void
    {
        // 参数。
        $in = self::input();
        // token。
        $token = XuPathGuard::safeId(self::str($in, 'token'));
        // 列数。
        $columns = self::int($in, 'columns', XuConfig::DEFAULT_COLUMNS, XuConfig::MIN_COLUMNS, XuConfig::MAX_COLUMNS);
        // 帧率。
        $fps = self::int($in, 'fps', XuConfig::DEFAULT_FPS, XuConfig::MIN_FPS, XuConfig::MAX_FPS);
        // 起始位置（暂停续播）。
        $offset = max(0.0, (float)($in['offset'] ?? 0));
        // 取媒体登记信息。
        $media = XuPlayer::media($token);
        // 静态图片不需要 worker，直接渲染一帧。
        if (!empty($media['isImage'])) {
            // 生成单帧。
            $status = XuPlayer::imageFrame($media, $columns);
            // 返回。
            XuHttp::json(['ok' => true, 'status' => $status]);
            // 结束。
            return;
        }
        // 启动后台解码 worker。
        $status = XuPlayer::start($media, $columns, $fps, $offset);
        // 返回初始状态。
        XuHttp::json(['ok' => true, 'status' => $status]);
    }

    /** 取整数参数（自动钳到范围）。 */
    private static function int(array $in, string $key, int $default, int $min, int $max): int
    {
        // 不存在或非数字就用默认值。
        if (!isset($in[$key]) || !is_numeric($in[$key])) {
            // 返回默认值（默认值本身也在合法区间内）。
            return max($min, min($max, $default));
        }
        // 转整数并钳制。
        return max($min, min($max, (int)$in[$key]));
    }

    /** POST /api/player/pause —— 暂停并返回当前位置。 */
    private static function playerPause(): void
    {
        // 参数。
        $in = self::input();
        // token。
        $token = XuPathGuard::safeId(self::str($in, 'token'));
        // 校验会话存在。
        XuPlayer::media($token);
        // 通知 worker 停止并等它写回最终位置。
        $status = XuPlayer::stop($token);
        // 返回。
        XuHttp::json(['ok' => true, 'status' => $status]);
    }

    /** POST /api/player/stop —— 停止（位置归零，画面清空由前端处理）。 */
    private static function playerStop(): void
    {
        // 参数。
        $in = self::input();
        // token。
        $token = XuPathGuard::safeId(self::str($in, 'token'));
        // 校验会话。
        XuPlayer::media($token);
        // 停止 worker。
        $status = XuPlayer::stop($token);
        // 位置归零，前端下次播放从头开始。
        $status['offset'] = 0.0;
        // 写回状态文件，保证后续查询也看到 0。
        XuStore::writeJson(XuPlayer::statusFile($token), $status);
        // 删除帧缓存，避免下一轮轮询拿到旧画面。
        XuStore::remove(XuPlayer::frameFile($token));
        // 返回。
        XuHttp::json(['ok' => true, 'status' => $status]);
    }

    /** GET /api/player/status —— 查询播放状态。 */
    private static function playerStatus(): void
    {
        // 参数。
        $in = self::input();
        // token。
        $token = XuPathGuard::safeId(self::str($in, 'token'));
        // 校验会话。
        XuPlayer::media($token);
        // 读状态。
        $status = XuPlayer::status($token);
        // 没有状态就返回 idle。
        if ($status === null) {
            // 空闲态。
            $status = ['state' => 'idle', 'frames' => 0, 'seq' => 0, 'offset' => 0.0, 'message' => '未播放'];
        }
        // 返回。
        XuHttp::json(['ok' => true, 'status' => $status]);
    }

    /** GET /api/frame —— 拉取最新帧（二进制，差量）。 */
    private static function frame(): void
    {
        // 参数。
        $in = self::input();
        // token。
        $token = XuPathGuard::safeId(self::str($in, 'token'));
        // 已持有的帧序号。
        $since = (int)($in['since'] ?? 0);
        // 校验会话。
        $media = XuPlayer::media($token);
        // 图片：第一次请求或列数变化时按当前列数重新渲染一帧。
        if (!empty($media['isImage'])) {
            // 列数（前端可随时改列数看不同密度）。
            $columns = self::int($in, 'columns', XuConfig::DEFAULT_COLUMNS, XuConfig::MIN_COLUMNS, XuConfig::MAX_COLUMNS);
            // 读已有缓存：没有或者列数不一致都要重画，否则改列数后画面不会变。
            $cached = XuStore::readFrame(XuPlayer::frameFile($token));
            // 判断是否需要重新渲染。
            if ($cached === null || (int)$cached['cols'] !== $columns) {
                // 生成单帧（内部会覆盖帧缓存与状态）。
                XuPlayer::imageFrame($media, $columns);
            }
        }
        // 取新帧。
        $frame = XuPlayer::frame($token, $since);
        // 没有新帧。
        if ($frame === null) {
            // 204，前端立刻进入下一轮。
            XuHttp::noContent();
            // 结束。
            return;
        }
        // 输出二进制帧。
        XuHttp::frameBinary($frame['seq'], $frame['cols'], $frame['rows'], $frame['frames'], $frame['rgb']);
    }

    /** GET /api/audio —— 输出原视频音频流（Range 支持，交给浏览器 <audio> 播）。 */
    private static function audio(): void
    {
        // 参数。
        $in = self::input();
        // token。
        $token = XuPathGuard::safeId(self::str($in, 'token'));
        // 取媒体真实路径。
        $media = XuPlayer::media($token);
        // 图片没有音频。
        if (!empty($media['isImage'])) {
            // 直接 404。
            XuHttp::fail('静态图片没有音频', 404);
            // 结束。
            return;
        }
        // 流式输出（带 Range），浏览器可以拖动进度、按需缓冲。
        XuHttp::streamFile((string)$media['path'], false);
    }

    /** POST /api/export/start —— 启动整段字符视频导出。 */
    private static function exportStart(): void
    {
        // 参数。
        $in = self::input();
        // token。
        $token = XuPathGuard::safeId(self::str($in, 'token'));
        // 取媒体。
        $media = XuPlayer::media($token);
        // 透传导出选项（校验交给 XuExporter）。
        $status = XuExporter::start($media, [
            'columns' => self::int($in, 'columns', XuConfig::DEFAULT_COLUMNS, XuConfig::MIN_COLUMNS, XuConfig::MAX_COLUMNS),
            'fps' => self::int($in, 'fps', XuConfig::DEFAULT_FPS, XuConfig::MIN_FPS, XuConfig::MAX_FPS),
            'encoder' => self::str($in, 'encoder', 'auto'),
            'codec' => self::str($in, 'codec', 'h264'),
            'container' => self::str($in, 'container', 'mp4'),
            'quality' => self::int($in, 'quality', 1, 0, 2),
            'audio' => self::bool($in, 'audio', true),
            'fill' => self::bool($in, 'fill', true),
            'name' => self::str($in, 'name', ''),
        ]);
        // 返回任务信息。
        XuHttp::json(['ok' => true, 'job' => $status]);
    }

    /** 取布尔参数：兼容 true/false、"1"/"0"、"on"/"off"。 */
    private static function bool(array $in, string $key, bool $default): bool
    {
        // 没传就用默认值。
        if (!array_key_exists($key, $in)) {
            // 默认。
            return $default;
        }
        // 取原值。
        $v = $in[$key];
        // 布尔直接返回。
        if (is_bool($v)) {
            // 原样。
            return $v;
        }
        // 数字按 0/非 0。
        if (is_numeric($v)) {
            // 非 0 即真。
            return (int)$v !== 0;
        }
        // 字符串判定。
        return in_array(strtolower((string)$v), ['1', 'true', 'on', 'yes'], true);
    }

    /** GET /api/export/status —— 查询导出进度。 */
    private static function exportStatus(): void
    {
        // 参数。
        $in = self::input();
        // 任务号。
        $id = XuPathGuard::safeId(self::str($in, 'id'));
        // 读状态。
        $status = XuExporter::status($id);
        // 不存在。
        if ($status === null) {
            // 404。
            XuHttp::fail('导出任务不存在或已过期', 404);
            // 结束。
            return;
        }
        // 返回。
        XuHttp::json(['ok' => true, 'job' => $status]);
    }

    /** POST /api/export/cancel —— 取消导出。 */
    private static function exportCancel(): void
    {
        // 参数。
        $in = self::input();
        // 任务号。
        $id = XuPathGuard::safeId(self::str($in, 'id'));
        // 请求取消。
        $status = XuExporter::cancel($id);
        // 返回。
        XuHttp::json(['ok' => true, 'job' => $status]);
    }

    /** POST /api/text —— 把当前画面导出成 TXT 字符画。 */
    private static function exportText(): void
    {
        // 参数。
        $in = self::input();
        // token。
        $token = XuPathGuard::safeId(self::str($in, 'token'));
        // 列数。
        $columns = self::int($in, 'columns', XuConfig::DEFAULT_COLUMNS, XuConfig::MIN_COLUMNS, XuConfig::MAX_COLUMNS);
        // 取媒体。
        $media = XuPlayer::media($token);
        // 导出（同步，几百毫秒内返回）。
        $result = XuExporter::exportText($media, $columns);
        // 返回文件名、下载地址、预览。
        XuHttp::json(['ok' => true, 'text' => $result]);
    }

    /** GET /api/download —— 下载 output 目录里的产物（支持 Range）。 */
    private static function download(): void
    {
        // 参数（文件名只允许纯文件名）。
        $in = self::input();
        // 解析并校验。
        $path = XuPathGuard::resolveOutput(self::str($in, 'file'));
        // 以附件形式流式输出。
        XuHttp::streamFile($path, true);
    }
}
