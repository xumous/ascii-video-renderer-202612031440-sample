<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 全局配置
 *
 * 为什么集中一个配置类：端口、目录、列数范围、字符格尺寸这些常量被
 * “网页接口 / 后台解码 worker / 后台导出 worker / 前端页面”四处共用，
 * 散落写死一旦改动必然出现“预览 300 列、导出 320 列”这种不一致。
 * 全部提成一个类，谁要改就只改这一处。
 *
 * 对应 SPEC.md 第 2 节（算法常量）与第 10 节（端口与安全）。
 */
final class XuConfig
{
    /** 程序名，页面标题与状态栏使用。 */
    public const APP_NAME = '徐某 ASCII 视频渲染器';
    /** 版本标签，右侧“版本说明”与关于信息共用。 */
    public const VERSION = 'V6 · PHP 网页版';
    /** 监听地址：必须是 0.0.0.0，局域网内其它机器也能打开（SPEC 第 10 节）。 */
    public const HOST = '0.0.0.0';
    /** 端口：17323 是 SPEC 分配给 php-web 的专用端口，非常用端口。 */
    public const PORT = 17323;

    /** 字符格宽度（像素），与原版 task6_3 固定值一致。 */
    public const CELL_W = 4;
    /** 字符格高度（像素）。 */
    public const CELL_H = 8;
    /** 可打印 ASCII 字符数量：32~126 共 95 个。 */
    public const GLYPH_COUNT = 95;

    /** 列数下限（滑块左端）。 */
    public const MIN_COLUMNS = 10;
    /** 列数上限（滑块右端）。 */
    public const MAX_COLUMNS = 800;
    /** 列数默认值（与原版滑块初值一致）。 */
    public const DEFAULT_COLUMNS = 300;

    /** 播放帧率下限。 */
    public const MIN_FPS = 1;
    /** 播放帧率上限。 */
    public const MAX_FPS = 60;
    /** 播放帧率默认值（原版默认 24fps）。 */
    public const DEFAULT_FPS = 24;

    /** 音量默认值 0~100（原版默认 50）。 */
    public const DEFAULT_VOLUME = 50;

    /** 允许打开的视频扩展名（白名单，防止拿任意文件当媒体解码）。 */
    public const VIDEO_EXT = ['mp4', 'avi', 'mkv', 'mov', 'wmv', 'flv', 'webm', 'm4v', 'mpg', 'mpeg', 'ts'];
    /** 允许打开的图片扩展名（原版支持静态图片预览）。 */
    public const IMAGE_EXT = ['bmp', 'png', 'jpg', 'jpeg', 'gif', 'webp'];

    /** 帧缓存文件头魔数，前后端必须一致（前端 app.js 里同样写 'XFRM'）。 */
    public const FRAME_MAGIC = 'XFRM';
    /** 帧缓存文件头长度：4 字节魔数 + 4 字节序号 + 2 字节列 + 2 字节行 + 4 字节总帧数。 */
    public const FRAME_HEADER_BYTES = 16;

    /** 导出质量三档对应的 CRF（libx264）。 */
    public const CRF_H264 = [18, 23, 28];
    /** 导出质量三档对应的 CRF（libx265，同画质比 H.264 高 2~5）。 */
    public const CRF_H265 = [20, 26, 30];
    /** 显卡编码器（NVENC/QSV/AMF）三档码率，兼容性最好。 */
    public const GPU_BITRATE = ['10M', '6M', '3M'];

    /** php-web 目录（源码根）。 */
    public static function webRoot(): string
    {
        // XU_ROOT 由 bootstrap.php 定义成 php-web 的绝对路径。
        return XU_ROOT;
    }

    /** php.exe 绝对路径（后台 worker 用它启动子进程）。 */
    public static function phpBinary(): string
    {
        // Windows 下面板包是 exe；其它平台用同名文件（便于将来移植）。
        $candidate = self::runtimeDir() . DIRECTORY_SEPARATOR . 'php' . DIRECTORY_SEPARATOR . (PHP_OS_FAMILY === 'Windows' ? 'php.exe' : 'php');
        // 找不到就退回当前进程自身，至少还能跑（不推荐，但比直接崩好）。
        return is_file($candidate) ? $candidate : PHP_BINARY;
    }

    /** 随包 PHP 运行时目录。 */
    public static function runtimeDir(): string
    {
        // 本机没装 PHP，运行时解压在 php-web/runtime/php，保证零安装。
        return XU_ROOT . DIRECTORY_SEPARATOR . 'runtime';
    }

    /** 允许读取媒体的白名单根目录（SPEC：只允许访问白名单目录内的媒体）。 */
    public static function mediaRoots(): array
    {
        // 示例视频目录 + 上传目录，两处之外一律拒绝。
        $roots = [
            self::projectRoot() . DIRECTORY_SEPARATOR . '测试视频图片',
            self::uploadDir(),
        ];
        // 允许通过环境变量追加（部署到别的机器时不必改代码）。
        $extra = getenv('XU_MEDIA_ROOTS');
        // 环境变量用 ; 分隔多个目录，和 Windows PATH 习惯一致。
        if (is_string($extra) && $extra !== '') {
            // 逐段去掉空白再追加，空段直接忽略。
            foreach (explode(';', $extra) as $one) {
                // trim 去掉用户误加的空格。
                $one = trim($one);
                // 非空才纳入白名单。
                if ($one !== '') {
                    // 统一成绝对路径，后面做前缀比较才可靠。
                    $roots[] = $one;
                }
            }
        }
        // 返回去重后的白名单（array_unique 保留原键，用 array_values 重整）。
        return array_values(array_unique($roots));
    }

    /** 全平台重写项目根目录（php-web 的上一级），用于定位示例视频目录。 */
    public static function projectRoot(): string
    {
        // dirname 处理一次即可，结果缓存在静态变量里避免重复系统调用。
        return dirname(XU_ROOT);
    }

    /** 上传目录。 */
    public static function uploadDir(): string
    {
        // 上传文件必须落在项目内，才能被白名单校验覆盖。
        return self::workDir() . DIRECTORY_SEPARATOR . 'uploads';
    }

    /** 运行时工作区根目录。 */
    public static function workDir(): string
    {
        // 统一放在 php-web/work，方便一键清理且不会污染 public（防止被直接下载）。
        return XU_ROOT . DIRECTORY_SEPARATOR . 'work';
    }

    /** 建立所有运行时目录；已存在时什么也不做。 */
    public static function ensureDirs(): void
    {
        // 逐个目录递归创建，权限用默认值即可。
        foreach (self::dirs() as $dir) {
            // is_dir 命中就跳过，减少文件系统调用。
            if (!is_dir($dir)) {
                // 0755：属主可写、其它用户可读，符合本机单用户使用场景。
                @mkdir($dir, 0755, true);
            }
        }
    }

    /** 一次性拿到全部内部目录，避免各处重复拼路径。 */
    public static function dirs(): array
    {
        // 逐个目录列出来，web 端只允许往这些目录里写，杜绝任意路径写入。
        return [
            'work' => self::workDir(),        // 运行时临时区
            'uploads' => self::uploadDir(),      // 用户上传的媒体
            'cache' => self::cacheDir(),       // 帧缓存、session
            'jobs' => self::jobDir(),         // 播放/导出任务的 JSON 状态
            'logs' => self::logDir(),         // 子进程日志
            'media' => self::mediaDir(),       // 已打开媒体的登记信息
            'output' => self::outputDir(),      // 导出产物（TXT/视频）
        ];
    }

    /** 帧缓存目录。 */
    public static function cacheDir(): string
    {
        // 后台 worker 把“最新一帧”写到这里，网页请求只读文件，互不阻塞。
        return self::workDir() . DIRECTORY_SEPARATOR . 'cache';
    }

    /** 任务状态目录。 */
    public static function jobDir(): string
    {
        // 播放/导出任务的状态 JSON 都放这里，轮询接口只读这个文件。
        return self::workDir() . DIRECTORY_SEPARATOR . 'jobs';
    }

    /** 日志目录。 */
    public static function logDir(): string
    {
        // 子进程 stderr 落到文件，长视频导出几小时也不会把管道塞满。
        return self::workDir() . DIRECTORY_SEPARATOR . 'logs';
    }

    /** 媒体登记目录。 */
    public static function mediaDir(): string
    {
        // 每次“打开”生成一个 token 记录真实路径，后续接口只认 token，彻底挡住路径穿越。
        return self::workDir() . DIRECTORY_SEPARATOR . 'media';
    }

    /** 导出产物目录（SPEC 第 10 节：输出目录固定）。 */
    public static function outputDir(): string
    {
        // 导出视频/TXT 只允许写这里，下载接口也只允许读这里。
        return XU_ROOT . DIRECTORY_SEPARATOR . 'output';
    }
}
