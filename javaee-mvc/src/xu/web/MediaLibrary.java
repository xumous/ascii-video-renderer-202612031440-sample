package xu.web;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/**
 * 媒体白名单与文件访问控制（网页版的安全边界）。
 * <p>
 * 为什么必须有：浏览器可以把任意字符串当“本地路径”提交给服务端，
 * 如果直接把用户输入的路径交给 ffmpeg，就等于把整台机器的文件读权限交给了网页
 * （路径穿越 ../..、读取 C:\Windows\... 等）。这里的策略是：
 * 1. 只允许项目目录（javaee-mvc 的上两级，即 task6_3 项目根）下的文件；
 * 2. 只允许媒体扩展名（视频 + 图片）；
 * 3. 用 toRealPath() 解析软链接/相对路径后再做前缀比较，杜绝 ../ 绕过；
 * 4. 输出目录固定为 javaee-mvc/output，下载接口只允许取这个目录里的文件。
 */
public final class MediaLibrary {

    /**
     * 允许的视频扩展名（与原版 task6_3 的支持范围一致）。
     */
    private static final Set<String> VIDEO_EXT = new LinkedHashSet<>(List.of(
            "mp4", "avi", "mkv", "mov", "wmv", "flv", "webm", "m4v", "mpg", "mpeg", "ts"));

    /**
     * 允许的图片扩展名（静态图也能转字符画预览）。
     */
    private static final Set<String> IMAGE_EXT = new LinkedHashSet<>(List.of(
            "bmp", "png", "jpg", "jpeg", "gif", "webp"));

    /**
     * 工具类不需要实例。
     */
    private MediaLibrary() {
    }

    /**
     * 允许访问的根目录列表：项目根（含 测试视频图片）、上传目录、输出目录。
     */
    public static List<Path> allowedRoots() {
        // 用 List 保持顺序，报错信息里展示更直观。
        List<Path> roots = new ArrayList<>();
        // 项目根：javaee-mvc（上传/输出/自带素材都在这里）。
        roots.add(WebConfig.projectPath());
        // 上传目录（其实在项目根内，单独列出是为了语义清晰）。
        roots.add(WebConfig.uploadDir());
        // 输出目录（导出产物需要能回放/下载）。
        roots.add(WebConfig.outputDir());
        // 共享示例素材目录：<task6_3 根>/测试视频图片。
        // 这是 SPEC 指定的验证素材位置，单独作为白名单根，避免把整个上级目录都放开。
        Path testMedia = testMediaDir();
        // 目录存在才加入（部署到别的机器上可能没有这份素材）。
        if (testMedia != null && Files.isDirectory(testMedia)) {
            // 加入白名单。
            roots.add(testMedia);
        }
        // 返回白名单。
        return roots;
    }

    /**
     * 任务根目录（javaee-mvc 的上一级，即 task6_3 工程根），可能为 null。
     */
    public static Path taskRoot() {
        // projectDir 一定存在，取它的父目录即可。
        return WebConfig.projectPath().getParent();
    }

    /**
     * 共享示例素材目录：<task6_3 根>/测试视频图片；不存在时返回 null。
     */
    public static Path testMediaDir() {
        // 取任务根。
        Path parent = taskRoot();
        // 没有上级目录（极端部署）时返回 null。
        if (parent == null) {
            // 调用方需要判空。
            return null;
        }
        // 拼接素材目录。
        return parent.resolve("测试视频图片");
    }

    /**
     * 取扩展名（小写，不含点）；没有扩展名返回空串。
     */
    public static String extensionOf(String name) {
        // 空文件名没有扩展名。
        if (name == null) {
            // 返回空串，调用方按“不支持”处理。
            return "";
        }
        // 找最后一个点。
        int dot = name.lastIndexOf('.');
        // 点在开头（.gitignore）或不存在时视为无扩展名。
        if (dot <= 0 || dot == name.length() - 1) {
            // 无扩展名。
            return "";
        }
        // 统一小写再比较，兼容 .MP4 / .Mp4。
        return name.substring(dot + 1).toLowerCase(Locale.ROOT);
    }

    /**
     * 是否是允许的视频文件（按扩展名判断）。
     */
    public static boolean isVideo(String name) {
        // 查视频扩展名集合。
        return VIDEO_EXT.contains(extensionOf(name));
    }

    /**
     * 是否是允许的图片文件（按扩展名判断）。
     */
    public static boolean isImage(String name) {
        // 查图片扩展名集合。
        return IMAGE_EXT.contains(extensionOf(name));
    }

    /**
     * 是否是允许的媒体文件（视频或图片）。
     */
    public static boolean isMedia(String name) {
        // 只要满足其一即可。
        return isVideo(name) || isImage(name);
    }

    /**
     * 把用户提交的路径解析成受信任的绝对路径。
     *
     * @param raw 用户输入（可以是绝对路径，也可以是相对项目根的路径）
     * @return 已解析符号链接的真实路径
     * @throws IllegalArgumentException 路径为空、不存在、越界或扩展名不允许
     */
    public static Path resolve(String raw) {
        // 空路径直接拒绝，避免把 "/" 之类丢给 ffmpeg。
        if (raw == null || raw.trim().isEmpty()) {
            // 中文错误信息直接展示给前端。
            throw new IllegalArgumentException("路径为空");
        }
        // 去掉首尾空白，防止复制粘贴带空格。
        String text = raw.trim();
        // 解析成 Path；非法字符（例如 NUL）由 Paths.get 抛出异常。
        Path p;
        try {
            // Paths.get 对 Windows 盘符 / 反斜杠都能正确处理。
            p = Paths.get(text);
        } catch (Exception e) {
            // 统一转成可读中文错误。
            throw new IllegalArgumentException("路径格式非法：" + text);
        }
        // 相对路径先按项目根解析（前端列表里 javaee-mvc 内的文件用的就是这种形式）。
        if (!p.isAbsolute()) {
            // 候选一：项目根下的相对路径。
            Path underProject = WebConfig.projectPath().resolve(p).normalize();
            // 候选二：任务根下的相对路径（例如 "测试视频图片/xxx.mp4"）。
            Path underTaskRoot = taskRoot() == null ? null : taskRoot().resolve(p).normalize();
            // 优先采用真实存在的那个候选，避免“文件明明在却被判为不存在”。
            if (Files.exists(underProject)) {
                // 命中项目根。
                p = underProject;
            } else if (underTaskRoot != null && Files.exists(underTaskRoot)) {
                // 命中任务根（共享素材）。
                p = underTaskRoot;
            } else {
                // 都不存在时保留项目根候选，让下面的错误提示更贴近用户输入。
                p = underProject;
            }
        }
        // 规范化，去掉 "." 与 ".."（但此时还没解析软链接）。
        p = p.normalize();
        // 必须存在，否则 ffmpeg 只会报一堆看不懂的错误。
        if (!Files.exists(p)) {
            // 提示用户先上传或填对路径。
            throw new IllegalArgumentException("文件不存在：" + text);
        }
        // 必须是普通文件，目录不能当视频播。
        if (!Files.isRegularFile(p)) {
            // 明确拒绝目录。
            throw new IllegalArgumentException("不是文件（可能是目录）：" + text);
        }
        // 解析成真实路径：软链接会被展开，这是防路径穿越的关键一步。
        Path real;
        try {
            // toRealPath 同时会做一次存在性校验。
            real = p.toRealPath();
        } catch (IOException e) {
            // 读取失败（权限、文件被删）按不存在处理。
            throw new IllegalArgumentException("无法访问文件：" + text);
        }
        // 逐个白名单根比较前缀。
        boolean inside = false;
        // 遍历所有允许的根。
        for (Path root : allowedRoots()) {
            try {
                // 根目录也解析成真实路径，避免 Windows 8.3 短名/软链接导致前缀不匹配。
                Path realRoot = root.toRealPath();
                // startsWith 是按路径分段比较，不会出现 "C:\abc" 匹配 "C:\abcdef" 的错误。
                if (real.startsWith(realRoot)) {
                    // 命中白名单。
                    inside = true;
                    // 无需继续比较。
                    break;
                }
            } catch (IOException ignored) {
                // 某个根不存在（比如 output 尚未创建）时跳过即可。
            }
        }
        // 不在白名单内一律拒绝，前端会显示中文原因。
        if (!inside) {
            // 提示允许范围，便于用户把文件放进项目目录。
            throw new IllegalArgumentException("拒绝访问：只允许项目目录、uploads、output 内的媒体文件");
        }
        // 扩展名必须属于视频或图片，防止借 ffmpeg 读取任意文本/配置文件。
        if (!isMedia(real.getFileName().toString())) {
            // 明确告诉用户支持哪些类型。
            throw new IllegalArgumentException("不支持的文件类型：" + extensionOf(real.getFileName().toString())
                    + "（仅支持视频 " + String.join("/", VIDEO_EXT) + " 与图片 " + String.join("/", IMAGE_EXT) + "）");
        }
        // 通过所有检查，返回真实路径。
        return real;
    }

    /**
     * 把下载请求的文件名限制在 output 目录内（导出产物下载专用）。
     *
     * @param name 文件名或相对路径
     * @return output 目录下的真实路径
     */
    public static Path resolveInOutput(String name) {
        // 空文件名拒绝。
        if (name == null || name.trim().isEmpty()) {
            // 前端传参缺失。
            throw new IllegalArgumentException("缺少文件名");
        }
        // 只取文件名部分，直接抹掉任何目录成分（../ 在这里就被消灭了）。
        String base = Paths.get(name.trim()).getFileName().toString();
        // 拼到 output 目录。
        Path p = WebConfig.outputDir().resolve(base).normalize();
        // 必须存在。
        if (!Files.isRegularFile(p)) {
            // 文件可能已被清理。
            throw new IllegalArgumentException("文件不存在：" + base);
        }
        // 解析真实路径后再确认确实在 output 内（防御软链接指向外部）。
        try {
            // 真实路径。
            Path real = p.toRealPath();
            // 前缀检查。
            if (!real.startsWith(WebConfig.outputDir().toRealPath())) {
                // 越界拒绝。
                throw new IllegalArgumentException("拒绝访问：下载只允许 output 目录");
            }
            // 返回真实路径。
            return real;
        } catch (IOException e) {
            // IO 异常按不存在处理。
            throw new IllegalArgumentException("无法访问文件：" + base);
        }
    }

    /**
     * 列出可选的媒体文件（首页“媒体列表”下拉框用）。
     * 只扫项目根、测试视频图片、uploads、output 四个目录的第一层，
     * 不递归整个项目——否则会把各版本的 dist 目录都扫一遍，又慢又乱。
     */
    public static List<Path> listMedia() {
        // 结果去重（uploads/output 都在项目根下，可能被扫到两次）。
        Set<Path> found = new LinkedHashSet<>();
        // 依次扫描四个位置。
        List<Path> dirs = new ArrayList<>();
        // 项目根。
        dirs.add(WebConfig.projectPath());
        // 测试素材目录（原版自带的示例视频/图片，位于 task6_3 根目录下）。
        Path testMedia = testMediaDir();
        // 存在才扫描。
        if (testMedia != null) {
            // 加入扫描列表。
            dirs.add(testMedia);
        }
        // 上传目录。
        dirs.add(WebConfig.uploadDir());
        // 输出目录。
        dirs.add(WebConfig.outputDir());
        // 逐个目录列举。
        for (Path dir : dirs) {
            // 目录不存在就跳过（例如刚部署还没有 output）。
            if (!Files.isDirectory(dir)) {
                // 继续下一个。
                continue;
            }
            try {
                // 只取第一层文件，用 try-with-resources 确保句柄释放。
                try (var stream = Files.list(dir)) {
                    // 过滤出媒体文件并按名字排序，前端下拉框顺序稳定。
                    stream.filter(Files::isRegularFile)
                            .filter(f -> isMedia(f.getFileName().toString()))
                            .sorted(Comparator.comparing(f -> f.getFileName().toString()))
                            .forEach(found::add);
                }
            } catch (IOException ignored) {
                // 某个目录无权限时忽略即可，不影响其它目录。
            }
        }
        // 返回列表（LinkedHashSet 保持插入顺序且去重）。
        return new ArrayList<>(found);
    }

    /**
     * 生成前端用的相对路径：在项目根内的路径给相对路径（好看、可移植），
     * 项目根外的（理论上不会有）给绝对路径。
     */
    public static String displayPath(Path p) {
        // 规范化绝对路径。
        Path abs = p.toAbsolutePath().normalize();
        // 项目根。
        Path root = WebConfig.projectPath();
        // 在项目根内就转相对路径，前端列表里显示 "uploads/xxx.mp4" 更清楚。
        if (abs.startsWith(root)) {
            // 用 / 分隔（浏览器/HTTP 习惯），Windows 反斜杠换成正斜杠。
            return root.relativize(abs).toString().replace('\\', '/');
        }
        // 共享素材在任务根下：转成 "测试视频图片/xxx.mp4" 这种相对路径，便于直接提交。
        Path taskRoot = taskRoot();
        // 任务根存在且路径在其内。
        if (taskRoot != null && abs.startsWith(taskRoot)) {
            // 相对任务根输出。
            return taskRoot.relativize(abs).toString().replace('\\', '/');
        }
        // 不在白名单根内就返回绝对路径（正常情况下走不到这里）。
        return abs.toString().replace('\\', '/');
    }
}
