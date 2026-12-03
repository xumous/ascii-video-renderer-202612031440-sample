<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 导出服务（视频 / TXT）
 *
 * 网页版不能像桌面版那样在一个线程里跑完导出并把进度打到对话框上（PHP 内置服务器
 * 单进程，轮询接口会被自己的导出请求堵死），所以拆成三步：
 *   1) /api/export/start   ：校验参数、写配置、派发后台导出 worker，立刻返回任务号；
 *   2) /api/export/status  ：读 worker 写的状态 JSON，前端每 300ms 轮询一次；
 *   3) /api/export/cancel  ：写取消标志文件，worker 下一帧就会收尾并删除临时文件。
 *
 * 长视频修复的实现在 worker 里（帧数校验、apad+shortest、时长复核、原子改名），
 * 本文件只负责“开局”和“查状态”。
 */
final class XuExporter
{
    /**
     * 启动导出任务。
     *
     * @param array $media 媒体登记信息（含 path/token/width/height/duration/hasAudio）
     * @param array $opt 前端提交的导出参数
     * @return array 初始状态（含 id）
     */
    public static function start(array $media, array $opt): array
    {
        // 图片没有时间轴，不能导出视频（TXT 导出走另一个接口）。
        if (!empty($media['isImage'])) {
            // 明确拒绝。
            throw new RuntimeException('静态图片不能导出视频，请使用“导出 TXT”或“保存 PNG”');
        }
        // 列数钳制。
        $columns = max(XuConfig::MIN_COLUMNS, min(XuConfig::MAX_COLUMNS, (int)($opt['columns'] ?? XuConfig::DEFAULT_COLUMNS)));
        // 帧率钳制。
        $fps = max(XuConfig::MIN_FPS, min(XuConfig::MAX_FPS, (int)($opt['fps'] ?? XuConfig::DEFAULT_FPS)));
        // 编码器偏好白名单，防止把奇怪字符串拼进命令行。
        $encoder = strtolower((string)($opt['encoder'] ?? 'auto'));
        // 不在白名单就按 auto。
        if (!in_array($encoder, ['auto', 'cpu', 'nvenc', 'qsv', 'amf'], true)) {
            // 默认自动。
            $encoder = 'auto';
        }
        // 编码格式：h264 / hevc。
        $codec = strtolower((string)($opt['codec'] ?? 'h264'));
        // 只认 hevc，其它都当 h264。
        $hevc = ($codec === 'hevc' || $codec === 'h265');
        // 封装格式：mp4 / mkv。
        $container = strtolower((string)($opt['container'] ?? 'mp4'));
        // 只认 mkv，其它都当 mp4。
        $matroska = ($container === 'mkv');
        // 质量档位钳到 0~2。
        $quality = max(0, min(2, (int)($opt['quality'] ?? 1)));
        // 是否保留音频：源有音频且用户勾选。
        $includeAudio = (bool)($opt['audio'] ?? true);
        // 是否填充背景。
        $fill = (bool)($opt['fill'] ?? true);
        // 行数按源分辨率换算。
        $rows = XuAsciiRenderer::rowCount((int)$media['width'], (int)$media['height'], $columns);
        // 算不出行数说明媒体信息异常。
        if ($rows <= 0) {
            // 报错。
            throw new RuntimeException('无法计算字符行数，请重新打开文件');
        }
        // 期望帧数 = 时长 × 帧率（时长未知时为 0，worker 会跳过比例校验）。
        $expected = (float)$media['duration'] > 0 ? (int)round((float)$media['duration'] * $fps) : 0;
        // 任务号：12 位十六进制，足够避免碰撞。
        $id = XuStore::newId(6);
        // 默认输出主名：源文件名去掉扩展名 + _ascii。
        $defaultBase = pathinfo((string)$media['name'], PATHINFO_FILENAME) . '_ascii';
        // 允许前端自定义主名，但必须清洗（不允许目录成分）。
        $rawName = trim((string)($opt['name'] ?? ''));
        // 用户没填就先用默认主名，填了才做文件名清洗（清洗函数对空串会返回占位名）。
        $base = $rawName !== '' ? XuPathGuard::sanitizeName($rawName) : $defaultBase;
        // 前端没填就用默认名。
        if (trim($base) === '') {
            // 使用默认主名。
            $base = $defaultBase;
        }
        // 去掉用户可能带进来的扩展名，扩展名由封装格式决定。
        $base = preg_replace('/\.(mp4|mkv|txt)$/i', '', $base) ?? $base;
        // 组装 worker 配置。
        $cfg = [
            'id' => $id,                                            // 任务号
            'input' => (string)$media['path'],                         // 源文件
            'outputDir' => XuConfig::outputDir(),                           // 输出目录（固定）
            'outputBase' => $base,                                           // 输出主名（不含扩展名）
            'columns' => $columns,                                        // 列数
            'rows' => $rows,                                           // 行数
            'fps' => $fps,                                            // 帧率
            'expected' => $expected,                                       // 期望帧数
            'duration' => (float)$media['duration'],                      // 源时长
            'encoderPref' => $encoder,                                        // GPU 偏好
            'hevc' => $hevc,                                           // 是否 H.265
            'matroska' => $matroska,                                       // 是否 MKV
            'quality' => $quality,                                        // 质量档
            'audio' => $includeAudio,                                   // 是否保留音频
            'fill' => $fill,                                           // 是否填充背景
            'statusFile' => self::statusFile($id),                           // 状态文件路径
            'cancelFile' => self::cancelFile($id),                           // 取消标志路径
            'logPrefix' => XuConfig::logDir() . DIRECTORY_SEPARATOR . 'export_' . $id, // 日志前缀
        ];
        // 写配置。
        XuStore::writeJson(self::configFile($id), $cfg);
        // 清掉可能残留的取消标志（id 是新的，理论上不会有）。
        XuStore::remove(self::cancelFile($id));
        // 初始状态：排队中。
        $status = [
            'id' => $id,                              // 任务号
            'state' => 'starting',                        // 启动中
            'frames' => 0,                                 // 已写帧数
            'expected' => $expected,                         // 期望帧数
            'percent' => 0.0,                               // 进度百分比
            'message' => '正在准备导出…',                    // 状态栏文案
            'columns' => $columns,                          // 列数
            'rows' => $rows,                             // 行数
            'width' => $columns * XuConfig::CELL_W,       // 输出宽
            'height' => $rows * XuConfig::CELL_H,          // 输出高
            'fps' => $fps,                              // 帧率
            'encoder' => '',                                // 实际使用的编码器（worker 填）
            'output' => '',                                // 产物文件名（完成后填）
            'url' => '',                                // 下载地址（完成后填）
            'updated' => microtime(true),                   // 更新时间
        ];
        // 落盘初始状态，前端第一轮轮询就能拿到 expected。
        XuStore::writeJson(self::statusFile($id), $status);
        // 后台脚本。
        $script = XU_ROOT . DIRECTORY_SEPARATOR . 'src' . DIRECTORY_SEPARATOR . 'bin' . DIRECTORY_SEPARATOR . 'export_worker.php';
        // 派发 worker。
        $ok = XuProcess::spawnPhp($script, [self::configFile($id)], XuConfig::webRoot());
        // 派发失败要立即反馈。
        if (!$ok) {
            // 更新状态为错误。
            $status['state'] = 'error';
            // 提示排查运行时。
            $status['message'] = '无法启动导出进程（php 运行时缺失？）';
            // 覆盖状态文件。
            XuStore::writeJson(self::statusFile($id), $status);
            // 抛给接口层。
            throw new RuntimeException('无法启动导出进程');
        }
        // 返回初始状态。
        return $status;
    }

    /** 导出任务状态文件。 */
    private static function statusFile(string $id): string
    {
        // id 先做安全校验。
        $id = XuPathGuard::safeId($id);
        // 每个任务一个 JSON。
        return XuConfig::jobDir() . DIRECTORY_SEPARATOR . 'export_' . $id . '.json';
    }

    /** 导出取消标志。 */
    private static function cancelFile(string $id): string
    {
        // id 校验。
        $id = XuPathGuard::safeId($id);
        // 存在即取消。
        return XuConfig::cacheDir() . DIRECTORY_SEPARATOR . 'export_' . $id . '.cancel';
    }

    /** 导出任务配置文件。 */
    private static function configFile(string $id): string
    {
        // id 校验。
        $id = XuPathGuard::safeId($id);
        // worker 启动时读它。
        return XuConfig::jobDir() . DIRECTORY_SEPARATOR . 'export_' . $id . '.cfg.json';
    }

    /** 请求取消导出。 */
    public static function cancel(string $id): array
    {
        // 写取消标志，worker 在下一帧检查到就会收尾。
        @file_put_contents(self::cancelFile($id), '1');
        // 返回当前状态（前端继续轮询，等 worker 写 cancelled）。
        $st = self::status($id);
        // 状态不存在说明任务号错误。
        if ($st === null) {
            // 报错。
            throw new RuntimeException('导出任务不存在');
        }
        // 没结束时先给个“正在取消”的提示。
        if (in_array($st['state'], ['starting', 'running'], true)) {
            // 覆盖提示文案。
            $st['message'] = '正在取消，等待编码器收尾…';
        }
        // 返回。
        return $st;
    }

    /** 读任务状态；不存在返回 null。 */
    public static function status(string $id): ?array
    {
        // 直接读 JSON。
        return XuStore::readJson(self::statusFile($id));
    }

    /**
     * 导出当前帧为 TXT 字符画（同步执行，几百毫秒内完成）。
     *
     * @param array $media 媒体登记信息
     * @param int $columns 列数
     * @return array 含文件名、下载地址、预览文本
     */
    public static function exportText(array $media, int $columns): array
    {
        // 列数钳制。
        $columns = max(XuConfig::MIN_COLUMNS, min(XuConfig::MAX_COLUMNS, $columns));
        // 行数换算。
        $rows = XuAsciiRenderer::rowCount((int)$media['width'], (int)$media['height'], $columns);
        // 行数非法直接报错。
        if ($rows <= 0) {
            // 提示重新打开。
            throw new RuntimeException('无法计算字符行数');
        }
        // 取当前帧（可能来自播放缓存，也可能是图片那一帧）。
        $frame = XuStore::readFrame(XuPlayer::frameFile((string)$media['token']));
        // 还没有任何画面时，用 ffmpeg 现抽第一帧，保证“打开后立即导出”也能用。
        if ($frame === null) {
            // 图片走专门的单帧渲染。
            if (!empty($media['isImage'])) {
                // 生成单帧缓存。
                XuPlayer::imageFrame($media, $columns);
                // 重新读取。
                $frame = XuStore::readFrame(XuPlayer::frameFile((string)$media['token']));
            } else {
                // 视频：抽第 0 秒的一帧到临时文件再读。
                $frame = self::firstFrameGrid($media, $columns, $rows);
            }
        }
        // 仍然没有帧就报错。
        if ($frame === null) {
            // 明确提示。
            throw new RuntimeException('还没有可导出的画面，请先播放或打开图片');
        }
        // 帧的列行可能与本次请求不同（例如播放时用 300 列，导出时改成 200 列），
        // 这时要用 ffmpeg 重新按新列数抽一帧，保证 TXT 与请求参数一致。
        if ((int)$frame['cols'] !== $columns || (int)$frame['rows'] !== $rows) {
            // 重新抽帧。
            $frame = self::firstFrameGrid($media, $columns, $rows);
            // 还不行就只能报错。
            if ($frame === null) {
                // 提示。
                throw new RuntimeException('无法按指定列数重新采样画面');
            }
        }
        // 生成 TXT 文本。
        $text = XuAsciiRenderer::textGrid($frame['rgb'], $columns, $rows);
        // 渲染失败（尺寸不符）要报错。
        if ($text === '') {
            // 提示。
            throw new RuntimeException('字符画渲染失败');
        }
        // 输出文件名：源文件名 + _ascii.txt，重名自动加序号。
        $base = pathinfo((string)$media['name'], PATHINFO_FILENAME) . '_ascii';
        // 目标路径（原子写 + 唯一名）。
        $target = XuPathGuard::uniquePath(XuConfig::outputDir() . DIRECTORY_SEPARATOR . $base . '.txt');
        // 临时文件放同目录，保证 rename 是同一磁盘的原子操作。
        $tmp = dirname($target) . DIRECTORY_SEPARATOR . '.' . basename($target) . '.' . XuStore::newId(4) . '.tmp';
        // 写临时文件。
        if (@file_put_contents($tmp, $text) === false) {
            // 写失败提示磁盘/权限问题。
            throw new RuntimeException('TXT 写入失败，请检查 output 目录权限');
        }
        // 原子改名。
        if (!@rename($tmp, $target)) {
            // 改名失败要清掉临时文件。
            XuStore::remove($tmp);
            // 报错。
            throw new RuntimeException('TXT 保存失败');
        }
        // 返回文件名、下载地址与预览（预览截断到 4000 字符，避免前端渲染过慢）。
        return [
            'file' => basename($target),                          // 文件名
            'url' => '/api/download?file=' . rawurlencode(basename($target)), // 下载地址
            'columns' => $columns,                                    // 列数
            'rows' => $rows,                                       // 行数
            'bytes' => strlen($text),                               // 字节数
            'preview' => mb_substr($text, 0, 4000, 'UTF-8'),           // 预览片段
        ];
    }

    /** 用 ffmpeg 抽一帧并缩放成网格（TXT 导出用），失败返回 null。 */
    private static function firstFrameGrid(array $media, int $columns, int $rows): ?array
    {
        // 找 ffmpeg。
        $ffmpeg = XuFfmpeg::ffmpeg();
        // 没有就返回 null。
        if ($ffmpeg === '') {
            // 无法抽帧。
            return null;
        }
        // 抽第 0 秒、缩放到网格、输出 rawvideo。
        $res = XuFfmpeg::run([
            $ffmpeg,
            ...XuFfmpeg::BASE_FLAGS,
            '-v', 'error',
            '-ss', '0',                                              // 从开头取
            '-i', (string)$media['path'],                           // 源文件
            '-map', '0:v:0',                                         // 第一条视频流
            '-frames:v', '1',                                        // 只要一帧
            '-vf', 'scale=' . $columns . ':' . $rows . ':flags=lanczos', // 缩放到网格
            '-f', 'rawvideo',                                        // 原始帧
            '-pix_fmt', 'rgb24',                                     // 三通道
            'pipe:1',                                                // 标准输出
        ], 30.0);
        // 长度必须正好一帧。
        if ($res['rc'] !== 0 || strlen($res['out']) !== $columns * $rows * 3) {
            // 抽帧失败。
            return null;
        }
        // 组装成与 readFrame 相同结构，方便上层统一处理。
        return ['seq' => 0, 'cols' => $columns, 'rows' => $rows, 'frames' => 1, 'rgb' => $res['out']];
    }
}
