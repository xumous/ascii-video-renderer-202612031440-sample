package xu.web;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;

/**
 * 运行时目录配置：项目根、输出目录、上传目录、运行目录。
 * <p>
 * 为什么需要它：网页版跑在 Tomcat 里，进程的“当前目录”是 Tomcat 的 bin 目录，
 * 不能像桌面版那样用相对路径找 ffmpeg 或写输出文件。这里统一以 catalina.base
 * （= javaee-mvc/runtime/tomcat）为锚点向上回溯到项目根，所有路径都基于项目根计算，
 * 既保证“只能访问白名单目录”，也保证输出固定落在 javaee-mvc/output。
 */
public final class WebConfig {

    /**
     * 项目根目录缓存，避免每次请求都做一次文件系统探测。
     */
    private static String cachedProjectDir = null;

    /**
     * 工具类不需要实例。
     */
    private WebConfig() {
    }

    /**
     * 项目根目录（javaee-mvc/）。
     */
    public static synchronized String projectDir() {
        // 命中缓存直接返回（首页、上传、导出会频繁调用）。
        if (cachedProjectDir != null) {
            // 返回上次算好的路径。
            return cachedProjectDir;
        }
        // 1) 允许启动脚本用系统属性显式指定，最可靠（start.ps1 会传 -Dxu.project.dir）。
        String prop = System.getProperty("xu.project.dir", "").trim();
        // 指定了且确实是目录就用它。
        if (!prop.isEmpty()) {
            // 规范化成绝对路径再缓存。
            cachedProjectDir = Paths.get(prop).toAbsolutePath().normalize().toString();
            // 直接返回。
            return cachedProjectDir;
        }
        // 2) 从 catalina.base 向上回溯：.../javaee-mvc/runtime/tomcat → javaee-mvc。
        Path start;
        // catalina.base 由 Tomcat 启动脚本注入。
        String base = System.getProperty("catalina.base", "").trim();
        // 有 catalina.base 就从它开始，否则从当前工作目录开始。
        start = base.isEmpty() ? Paths.get(".") : Paths.get(base);
        // 统一成绝对路径，避免相对路径比较出错。
        start = start.toAbsolutePath().normalize();
        // 逐级向上找“含有 src/xu/web 的目录”，那就是项目根。
        Path p = start;
        // 最多向上找 8 级，防止异常情况下死循环。
        for (int i = 0; i < 8 && p != null; i++) {
            // 同时存在源码目录与运行目录才算项目根（避免误判 Tomcat 自带的 webapps）。
            if (Files.isDirectory(p.resolve("src").resolve("xu").resolve("web"))
                    && Files.isDirectory(p.resolve("web").resolve("templates"))) {
                // 找到项目根。
                cachedProjectDir = p.toString();
                // 返回结果。
                return cachedProjectDir;
            }
            // 继续向上一级。
            p = p.getParent();
        }
        // 3) 都没找到就退化为当前工作目录（至少不会 NPE），并打印警告便于排查。
        cachedProjectDir = start.toString();
        // 输出到 Tomcat 日志（catalina.out），部署路径异常时能第一时间发现。
        System.err.println("[xu] 未能定位项目根目录，退化使用：" + cachedProjectDir);
        // 返回兜底值。
        return cachedProjectDir;
    }

    /**
     * 项目根目录的 Path 形式。
     */
    public static Path projectPath() {
        // 统一由字符串版本转换，保证只有一处回溯逻辑。
        return Paths.get(projectDir());
    }

    /**
     * 输出目录（javaee-mvc/output），不存在时自动创建。
     */
    public static Path outputDir() {
        // 固定目录，符合 SPEC “输出目录固定在项目 output/”的要求。
        return ensureDir(projectPath().resolve("output"));
    }

    /**
     * 上传目录（javaee-mvc/uploads），网页上传的媒体都存在这里，天然在项目白名单内。
     */
    public static Path uploadDir() {
        // 上传文件也进白名单，后续 probe/播放/导出都能直接引用。
        return ensureDir(projectPath().resolve("uploads"));
    }

    /**
     * 运行目录（javaee-mvc/runtime），存放 ffmpeg 路径记忆文件等。
     */
    public static Path runtimeDir() {
        // 运行期配置放 runtime，避免污染项目根。
        return ensureDir(projectPath().resolve("runtime"));
    }

    /**
     * 确保目录存在；创建失败抛 IOException（由调用方转成中文错误提示）。
     */
    private static Path ensureDir(Path dir) {
        try {
            // createDirectories 是幂等的：已存在不会抛异常。
            Files.createDirectories(dir);
        } catch (IOException e) {
            // 磁盘只读/权限不足时只能报错，否则后续写文件会莫名其妙失败。
            throw new IllegalStateException("无法创建目录：" + dir + "（" + e.getMessage() + "）", e);
        }
        // 返回目录本身，便于链式调用。
        return dir;
    }
}
