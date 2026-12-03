<?php
declare(strict_types=1);

/**
 * 徐某 ASCII 视频渲染器 · PHP 网页版 —— 路径安全守卫
 *
 * 为什么必须有这一层：网页版把“本地文件路径”交给了浏览器，如果不校验，任何能访问
 * 17323 端口的人都能读 `C:\Windows\System32\...`。SPEC 第 10 节要求“只允许访问白名单
 * 目录内的媒体，禁止路径穿越”，所以这里做三件事：
 *   1) 先做字面量检查（空字节、.. 段、非法扩展名）；
 *   2) 再用 realpath 解析出真实路径（软链接/短路径都会被展开）；
 *   3) 最后做“前缀 + 分隔符”比较，确认真实路径确实落在白名单目录里。
 */
final class XuPathGuard
{
    /**
     * 把用户给的文件路径解析成受信任的绝对路径。
     *
     * @throws RuntimeException 路径非法/越权/文件不存在/扩展名不在白名单
     */
    public static function resolveMedia(string $raw, bool $allowUploadOnly = false): string
    {
        // 空路径直接拒绝。
        if (trim($raw) === '') {
            // 中文错误提示直接给前端展示。
            throw new RuntimeException('请先选择文件或填写媒体路径');
        }
        // 空字节是经典的截断攻击手法，直接拒绝。
        if (str_contains($raw, "\0")) {
            // 非法路径。
            throw new RuntimeException('路径包含非法字符');
        }
        // 规范化分隔符与引号。
        $path = self::normalize($raw);
        // 逐个路径段检查 ..，从字面上就挡住穿越（realpath 之后还会再查一次）。
        foreach (preg_split('#[\\\\/]#', $path) as $seg) {
            // 出现 .. 段说明想跳出目录。
            if ($seg === '..') {
                // 直接拒绝。
                throw new RuntimeException('路径不允许包含 “..”，已拒绝访问');
            }
        }
        // 相对路径按项目根解析，用户写“测试视频图片\xxx.mp4”就能直接命中示例视频。
        if (!preg_match('#^[a-zA-Z]:[\\\\/]#', $path) && !str_starts_with($path, DIRECTORY_SEPARATOR)) {
            // 拼成项目根下的相对路径。
            $path = XuConfig::projectRoot() . DIRECTORY_SEPARATOR . ltrim($path, DIRECTORY_SEPARATOR);
        }
        // realpath 展开短路径/软链接/相对段，得到唯一真身。
        $real = realpath($path);
        // 不存在或不是普通文件都拒绝。
        if ($real === false || !is_file($real)) {
            // 文件不存在。
            throw new RuntimeException('文件不存在：' . $raw);
        }
        // 扩展名白名单：视频 + 图片，其它一律不许打开（防止拿 php 源码当媒体）。
        $ext = strtolower(pathinfo($real, PATHINFO_EXTENSION));
        // 合并两份白名单。
        $allowed = array_merge(XuConfig::VIDEO_EXT, XuConfig::IMAGE_EXT);
        // 不在白名单里就拒绝。
        if (!in_array($ext, $allowed, true)) {
            // 提示支持的类型。
            throw new RuntimeException('不支持的文件类型：.' . $ext);
        }
        // 白名单根目录。
        $roots = XuConfig::mediaRoots();
        // 只允许上传目录（上传接口内部用不到，但保留开关便于收紧策略）。
        if ($allowUploadOnly) {
            // 只保留上传目录。
            $roots = [XuConfig::uploadDir()];
        }
        // 越权检查：真实路径必须在白名单目录里。
        if (!self::insideRoots($real, $roots)) {
            // 明确告知允许的目录，方便用户把文件放对位置。
            throw new RuntimeException('该路径不在允许的媒体目录内：' . implode('；', $roots));
        }
        // 返回可信的绝对路径。
        return $real;
    }

    /** 统一路径分隔符并去掉首尾空白/引号（用户经常从资源管理器复制带引号的路径）。 */
    public static function normalize(string $path): string
    {
        // 去掉首尾空白和双引号。
        $path = trim($path, " \t\n\r\0\x0B\"'");
        // 正斜杠统一成系统分隔符，Windows 上两者都认，但统一后前缀比较才可靠。
        $path = str_replace(['/', '\\'], DIRECTORY_SEPARATOR, $path);
        // 处理“//”重复分隔符（UNC 路径开头的 \\ 要保留，所以只压缩中间部分）。
        $path = preg_replace('#([^:])[' . preg_quote(DIRECTORY_SEPARATOR, '#') . ']{2,}#', '$1' . DIRECTORY_SEPARATOR, $path) ?? $path;
        // 返回规范化结果。
        return $path;
    }

    /** 判断真实路径是否位于某个白名单根目录内。 */
    public static function insideRoots(string $realPath, array $roots): bool
    {
        // 统一分隔符。
        $realPath = str_replace(['/', '\\'], DIRECTORY_SEPARATOR, $realPath);
        // 比较用的小写副本（Windows 不区分大小写）。
        $cmpPath = self::isCaseInsensitive() ? strtolower($realPath) : $realPath;
        // 逐个白名单根比较。
        foreach ($roots as $root) {
            // 根目录也要解析真实路径，root 本身不存在时用字面量。
            $realRoot = realpath($root);
            // realpath 失败（目录还不存在）就跳过这个根。
            if ($realRoot === false) {
                // 下一个。
                continue;
            }
            // 统一分隔符并去掉末尾分隔符，避免出现双斜杠。
            $realRoot = rtrim(str_replace(['/', '\\'], DIRECTORY_SEPARATOR, $realRoot), DIRECTORY_SEPARATOR);
            // 比较用小写副本。
            $cmpRoot = self::isCaseInsensitive() ? strtolower($realRoot) : $realRoot;
            // 必须“等于根”或“以 根+分隔符 开头”，否则 C:\abc 会误匹配 C:\abc2。
            if ($cmpPath === $cmpRoot || str_starts_with($cmpPath, $cmpRoot . DIRECTORY_SEPARATOR)) {
                // 命中白名单。
                return true;
            }
        }
        // 所有根都不匹配。
        return false;
    }

    /** Windows 路径比较不区分大小写，其它平台区分。 */
    private static function isCaseInsensitive(): bool
    {
        // PHP_OS_FAMILY 在 Windows 上是 'Windows'。
        return PHP_OS_FAMILY === 'Windows';
    }

    /** 把上传文件名清洗成安全文件名（去掉目录、控制字符、Windows 非法字符）。 */
    public static function sanitizeName(string $name): string
    {
        // 去掉客户端可能带上的目录部分（浏览器一般只给文件名，但 IE 会给全路径）。
        $name = basename(str_replace('\\', '/', $name));
        // 去掉空字节与控制字符。
        $name = preg_replace('/[\x00-\x1F\x7F]/u', '', $name) ?? $name;
        // Windows 文件名非法字符替换成下划线。
        $name = preg_replace('/[<>:"|?*]/u', '_', $name) ?? $name;
        // 全是点的名字（. / ..）不合法，直接给默认名。
        if ($name === '' || trim($name, '. ') === '') {
            // 默认名带时间戳，避免冲突。
            $name = 'media_' . date('Ymd_His');
        }
        // 限制长度，避免超过文件系统上限（保留扩展名）。
        if (strlen($name) > 120) {
            // 拆扩展名再截断主名。
            $ext = pathinfo($name, PATHINFO_EXTENSION);
            // 主名截到 100 字节。
            $base = mb_strcut($name, 0, 100, 'UTF-8');
            // 重新拼回。
            $name = $base . ($ext !== '' ? '.' . $ext : '');
        }
        // 返回清洗后的文件名。
        return $name;
    }

    /** 目标已存在时自动追加 _1/_2…，绝不覆盖已有文件（修复同名覆盖 bug）。 */
    public static function uniquePath(string $path): string
    {
        // 不存在就直接用原名。
        if (!file_exists($path)) {
            // 原名可用。
            return $path;
        }
        // 拆主名与扩展名。
        $info = pathinfo($path);
        // 目录部分（pathinfo 的 dirname 一定存在）。
        $dir = $info['dirname'];
        // 主名。
        $base = $info['filename'];
        // 扩展名（可能为空）。
        $ext = isset($info['extension']) && $info['extension'] !== '' ? '.' . $info['extension'] : '';
        // 最多试 9999 个序号，足够覆盖任何人工操作。
        for ($i = 1; $i < 10000; $i++) {
            // 候选名：主名_序号.扩展名。
            $candidate = $dir . DIRECTORY_SEPARATOR . $base . '_' . $i . $ext;
            // 找到空位就返回。
            if (!file_exists($candidate)) {
                // 返回可用路径。
                return $candidate;
            }
        }
        // 极端情况用时间戳兜底，保证不覆盖。
        return $dir . DIRECTORY_SEPARATOR . $base . '_' . time() . $ext;
    }

    /** 把下载接口的“文件名”参数解析成 output 目录内的真实文件。 */
    public static function resolveOutput(string $name): string
    {
        // 只接受纯文件名，任何目录成分都拒绝（下载接口不需要子目录）。
        $name = basename(str_replace('\\', '/', trim($name)));
        // 空名或含 .. 直接拒绝。
        if ($name === '' || str_contains($name, '..') || str_contains($name, "\0")) {
            // 非法下载参数。
            throw new RuntimeException('下载文件名非法');
        }
        // 拼到固定输出目录。
        $path = XuConfig::outputDir() . DIRECTORY_SEPARATOR . $name;
        // realpath 校验真实位置。
        $real = realpath($path);
        // 必须存在且确实是 output 目录内的文件。
        if ($real === false || !is_file($real) || !self::insideRoots($real, [XuConfig::outputDir()])) {
            // 找不到或越权。
            throw new RuntimeException('文件不存在：' . $name);
        }
        // 返回可信路径。
        return $real;
    }

    /** 校验任务 id（用于避免 ../ 之类的状态文件路径注入）。 */
    public static function safeId(string $id): string
    {
        // 只允许 32 位以内的字母数字下划线（token 生成规则与之匹配）。
        if (preg_match('/^[A-Za-z0-9_]{1,40}$/', $id) !== 1) {
            // 不合法直接拒绝。
            throw new RuntimeException('任务标识非法');
        }
        // 返回原 id（已确认安全）。
        return $id;
    }
}
