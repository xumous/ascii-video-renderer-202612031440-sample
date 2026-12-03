package com.xumou.xuascii;

import java.io.File;
import java.io.IOException;
import java.util.Locale;

/**
 * 路径安全守卫：把“用户传进来的路径字符串”变成“可信的绝对文件”，或明确拒绝。
 *
 * <p>网页版必须防的两类攻击：</p>
 * <ol>
 *   <li>路径穿越：{@code /media?path=../../../../etc/passwd}、{@code ..\..\windows\win.ini}；</li>
 *   <li>任意文件读取：即使没有 ..，也不能让用户读到项目根以外的任意文件。</li>
 * </ol>
 *
 * <p>对策：先用 {@link File#getCanonicalPath()} 消掉所有相对片段与符号链接，
 * 再判断结果是否落在白名单目录内（逐段比较，避免 {@code /data/app2} 被 {@code /data/app} 前缀命中），
 * 最后校验扩展名是否在媒体白名单里。三道关都通过才返回文件。</p>
 *
 * <p>署名：徐某。</p>
 */
public final class PathGuard {

    /**
     * 允许读取的视频扩展名（小写，含点）。
     */
    private static final String[] VIDEO_EXT = {
            ".mp4", ".avi", ".mkv", ".mov", ".wmv", ".flv", ".webm", ".m4v", ".ts", ".mpg", ".mpeg", ".3gp", ".rmvb"
    };
    /**
     * 允许读取的图片扩展名。
     */
    private static final String[] IMAGE_EXT = {
            ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp"
    };

    /**
     * 工具类不允许实例化。
     */
    private PathGuard() {
        // 空实现。
    }

    /**
     * 取小写扩展名（含点）；没有扩展名返回空串。
     */
    public static String extension(String name) {
        // null 保护。
        if (name == null) {
            return "";
        }
        // 最后一个点之后就是扩展名。
        int dot = name.lastIndexOf('.');
        // 没有点或点在末尾都视为无扩展名。
        if (dot < 0 || dot == name.length() - 1) {
            return "";
        }
        // 统一小写，避免 .MP4 被漏判。
        return name.substring(dot).toLowerCase(Locale.ROOT);
    }

    /**
     * 是否是允许的视频扩展名。
     */
    public static boolean isVideoName(String name) {
        // 取扩展名。
        String ext = extension(name);
        // 逐个比对。
        for (String e : VIDEO_EXT) {
            // 命中即真。
            if (e.equals(ext)) {
                return true;
            }
        }
        // 都不匹配。
        return false;
    }

    /**
     * 是否是允许的图片扩展名。
     */
    public static boolean isImageName(String name) {
        // 取扩展名。
        String ext = extension(name);
        // 逐个比对。
        for (String e : IMAGE_EXT) {
            // 命中即真。
            if (e.equals(ext)) {
                return true;
            }
        }
        // 都不匹配。
        return false;
    }

    /**
     * 是否是可处理的媒体（视频或图片）。
     */
    public static boolean isMediaName(String name) {
        // 二者之一即可。
        return isVideoName(name) || isImageName(name);
    }

    /**
     * 判断 target 是否位于 root 之内（含 root 本身）。
     *
     * <p>为什么用“路径段”比较而不是 startsWith：{@code /data/app2/x} 会被
     * {@code /data/app} 的字符串前缀误判为真，这里是经典的越权漏洞来源。</p>
     */
    private static boolean isInside(File root, File target) {
        // 规范化 root，异常时当作不在内部。
        String r;
        // 规范化 target。
        String t;
        // 统一转成规范路径字符串。
        try {
            // 根目录规范路径。
            r = root.getCanonicalPath();
            // 目标规范路径。
            t = target.getCanonicalPath();
        } catch (IOException e) {
            // 规范化失败（权限不足等）一律拒绝。
            return false;
        }
        // 完全相同也算在内部（例如指向目录本身）。
        if (t.equals(r)) {
            return true;
        }
        // 根目录末尾补分隔符，形成 "C:\data\app\" 形式。
        String prefix = r.endsWith(File.separator) ? r : r + File.separator;
        // 忽略大小写比较：Windows 文件系统不区分大小写。
        return t.regionMatches(true, 0, prefix, 0, prefix.length());
    }

    /**
     * 把任意输入路径解析成规范 File；失败返回 null。
     */
    public static File canonical(String path) {
        // null/空直接失败。
        if (path == null || path.trim().isEmpty()) {
            return null;
        }
        // 去掉首尾空白与包裹的双引号（用户从资源管理器复制路径常带引号）。
        String clean = path.trim();
        // 去引号。
        if (clean.startsWith("\"") && clean.endsWith("\"") && clean.length() > 1) {
            // 截掉两端。
            clean = clean.substring(1, clean.length() - 1).trim();
        }
        // 构造并规范化。
        try {
            // getCanonicalFile 会消掉 .. 与符号链接。
            return new File(clean).getCanonicalFile();
        } catch (IOException e) {
            // 规范化失败返回 null。
            return null;
        }
    }

    /**
     * 校验并返回可读的媒体文件。
     *
     * @throws SecurityException 路径非法、越权或扩展名不在白名单
     */
    public static File resolveMedia(String path) {
        // 规范化路径。
        File f = canonical(path);
        // 规范化失败说明路径非法。
        if (f == null) {
            // 抛出带原因的异常，控制器统一转成 400 页面。
            throw new SecurityException("路径非法");
        }
        // 比对白名单：只要落在任一允许目录里即可。
        boolean allowed = false;
        // 遍历配置里的白名单根目录。
        for (File root : Config.get().getAllowDirs()) {
            // 命中一个就够。
            if (isInside(root, f)) {
                // 标记通过。
                allowed = true;
                // 结束循环。
                break;
            }
        }
        // 不在任何白名单目录内 → 拒绝。
        if (!allowed) {
            // 提示文案明确指出白名单限制。
            throw new SecurityException("路径不在白名单目录内：" + f.getAbsolutePath());
        }
        // 必须存在且是普通文件（目录不能当媒体处理）。
        if (!f.isFile()) {
            // 明确提示。
            throw new SecurityException("文件不存在：" + f.getAbsolutePath());
        }
        // 扩展名必须是媒体，防止读取 .java/.properties 等源码或配置。
        if (!isMediaName(f.getName())) {
            // 提示支持的格式。
            throw new SecurityException("不支持的文件类型（仅视频/图片）：" + f.getName());
        }
        // 全部通过，返回可信文件。
        return f;
    }

    /**
     * 校验输出文件名：只允许纯文件名，不允许任何路径分隔符，防止写到 output 之外。
     *
     * @return 清洗后的文件名（去掉非法字符），空串表示非法
     */
    public static String sanitizeFileName(String name) {
        // null → 空串。
        if (name == null) {
            return "";
        }
        // 取最后一段，无论用户传的是路径还是名字。
        String base = name.replace('\\', '/');
        // 取最后一个 / 之后的部分。
        int slash = base.lastIndexOf('/');
        // 有斜杠就截断。
        if (slash >= 0) {
            // 截取文件名部分。
            base = base.substring(slash + 1);
        }
        // 去掉 Windows 非法字符，统一成下划线。
        base = base.replaceAll("[\\\\/:*?\"<>|\\r\\n\\t]", "_").trim();
        // 上限 120 字符，避免文件名过长导致创建失败（Windows 路径 260 限制）。
        if (base.length() > 120) {
            // 保留扩展名，截断主体。
            String ext = extension(base);
            // 主体截断。
            base = base.substring(0, 120 - ext.length()) + ext;
        }
        // 返回清洗结果。
        return base;
    }

    /**
     * 判断给定文件是否位于输出目录内（下载接口只允许读这里）。
     */
    public static boolean isInOutputDir(File f) {
        // 委托给路径段比较，防止 ../ 逃逸。
        return f != null && isInside(Config.get().getOutputDir(), f);
    }
}
