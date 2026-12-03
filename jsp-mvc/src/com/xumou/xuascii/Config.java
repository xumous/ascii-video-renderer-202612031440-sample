package com.xumou.xuascii;

import java.io.File;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.Reader;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Properties;

/**
 * 全局配置（DAO 里的“环境”部分）：项目根目录、ffmpeg 目录、上传/输出目录、只读白名单目录。
 *
 * <p>为什么需要它：网页版跑在 Tomcat 里，进程的 user.dir 是 Tomcat 的 bin 目录，
 * 不是我们的项目目录；如果直接用相对路径会找不到视频和输出目录。所以启动时按
 * “系统属性 → 环境变量 → WEB-INF/xu-config.properties → Web 应用真实路径推算”四级顺序
 * 定位项目根目录，并把结果缓存下来（单例）。</p>
 *
 * <p>知识点：ServletContext#getRealPath 返回的路径在 WAR 解压部署时可用，
 * 但打包成 .war 直接运行时可能为 null，所以必须准备 fallback。</p>
 *
 * <p>署名：徐某。</p>
 */
public final class Config {

    /**
     * 系统属性名：start.ps1 用 -Dxu.project.root=... 传入，优先级最高。
     */
    public static final String PROP_ROOT = "xu.project.root";
    /**
     * 环境变量名：容器不是由 start.ps1 启动时的备选方案。
     */
    public static final String ENV_ROOT = "XU_PROJECT_ROOT";
    /**
     * 配置文件路径（相对 Web 应用根）：build.ps1 生成，部署到任何容器都能读到绝对路径。
     */
    public static final String CONFIG_FILE = "/WEB-INF/xu-config.properties";
    /**
     * 单例；第一次 getInstance 时根据 webRoot 解析路径。
     */
    private static volatile Config instance;
    /**
     * 项目根目录的绝对路径（不可变，进程生命周期内有效）。
     */
    private final File projectRoot;
    /**
     * ffmpeg 可执行文件所在目录；可能为空串表示“交给 PATH 查找”。
     */
    private final File ffmpegDir;
    /**
     * 上传文件保存目录（读写）。
     */
    private final File uploadDir;
    /**
     * 导出产物目录（读写，下载只允许这里面的文件）。
     */
    private final File outputDir;
    /**
     * 只读白名单根目录列表：探测/播放只允许访问这些目录里的媒体。
     */
    private final List<File> allowDirs;

    /**
     * 私有构造：只由 init() 调用。
     */
    private Config(File projectRoot, File ffmpegDir, File uploadDir, File outputDir, List<File> allowDirs) {
        // 项目根目录。
        this.projectRoot = projectRoot;
        // ffmpeg 目录。
        this.ffmpegDir = ffmpegDir;
        // 上传目录。
        this.uploadDir = uploadDir;
        // 输出目录。
        this.outputDir = outputDir;
        // 白名单目录（不可变副本，防止外部修改）。
        this.allowDirs = allowDirs;
    }

    /**
     * 读取系统属性，空串视为未设置。
     */
    private static String sysProp(String key) {
        // System.getProperty 可能返回 null。
        String v = System.getProperty(key);
        // trim 后为空的也当没设置，便于调用方统一判断。
        return v == null || v.trim().isEmpty() ? null : v.trim();
    }

    /**
     * 读取环境变量，空串视为未设置。
     */
    private static String env(String key) {
        // System.getenv 可能返回 null。
        String v = System.getenv(key);
        // 同样做空串归一。
        return v == null || v.trim().isEmpty() ? null : v.trim();
    }

    /**
     * 初始化配置（由 ServletContextListener 在应用启动时调用一次）。
     *
     * @param webRoot     Web 应用根目录的真实路径，可能为 null（WAR 未解压时）
     * @param classLoader 用于读取 /WEB-INF/xu-config.properties 的类加载器
     */
    public static synchronized void init(String webRoot, ClassLoader classLoader) {
        // 已经初始化过就直接返回，避免重复解析（多线程安全由 synchronized 保证）。
        if (instance != null) {
            return;
        }
        // 优先级 1：系统属性。
        String rootProp = sysProp(PROP_ROOT);
        // 优先级 2：环境变量。
        String rootEnv = env(ENV_ROOT);
        // 优先级 3：配置文件里的 project.root（build.ps1 写入绝对路径）。
        String rootFile = null;
        // 优先级 4：从 Web 应用真实路径往上推算（exploded 部署时可用）。
        String rootGuess = null;
        // 读取 WEB-INF/xu-config.properties（存在才读，缺失不报错）。
        Properties props = new Properties();
        // 配置文件里的白名单目录字符串（逗号分隔）。
        String allowProp = null;
        // 配置文件里的 ffmpeg 目录。
        String ffmpegProp = null;
        // 配置文件里的上传目录。
        String uploadProp = null;
        // 配置文件里的输出目录。
        String outputProp = null;
        // 用 try-with-resources 保证流关闭；两个来源都试一遍。
        // 来源 A：classpath 根（把 properties 放进 WEB-INF/classes 时可用）；
        // 来源 B：<webRoot>/WEB-INF/xu-config.properties（build.ps1 的标准产物，最常见）。
        InputStream cfgIn = classLoader == null ? null : classLoader.getResourceAsStream("xu-config.properties");
        // 来源 A 没有时尝试来源 B。
        if (cfgIn == null && webRoot != null) {
            // 拼 WEB-INF 下的配置路径。
            File cfgFile = new File(webRoot, "WEB-INF/xu-config.properties");
            // 存在才打开。
            if (cfgFile.isFile()) {
                // FileInputStream 构造器会抛 FileNotFoundException，必须单独兜住。
                try {
                    // 打开文件流。
                    cfgIn = new java.io.FileInputStream(cfgFile);
                } catch (Exception e) {
                    // 打开失败就当没有配置，退回默认路径推算。
                    cfgIn = null;
                }
            }
        }
        try (InputStream in = cfgIn) {
            // 只有确实拿到流时才解析，避免 NPE。
            if (in != null) {
                // 显式用 UTF-8 读取，防止中文路径在 Windows 默认 GBK 下乱码。
                Reader reader = new InputStreamReader(in, StandardCharsets.UTF_8);
                // Properties.load 支持 = 与 : 两种分隔符。
                props.load(reader);
                // 逐项取出，缺省为 null。
                rootFile = props.getProperty("project.root");
                // ffmpeg 目录。
                ffmpegProp = props.getProperty("ffmpeg.dir");
                // 上传目录。
                uploadProp = props.getProperty("upload.dir");
                // 输出目录。
                outputProp = props.getProperty("output.dir");
                // 白名单目录（逗号分隔的绝对路径）。
                allowProp = props.getProperty("allow.dirs");
            }
        } catch (Exception e) {
            // 配置文件损坏不应让应用起不来，退回后续兜底逻辑。
            rootFile = null;
        }
        // 若 webRoot 可用，按“webapp/WEB-INF → 项目根”的层级关系尝试上溯。
        if (webRoot != null) {
            // 当前目录 = Web 应用根；逐级上溯最多 6 层，找含 SPEC.md 的目录当项目根。
            File cur = new File(webRoot).getAbsoluteFile();
            // 循环上溯：Tomcat 部署结构通常是 <project>/jsp-mvc/build/webapp 或 webapps/ROOT。
            for (int i = 0; i < 8 && cur != null; i++) {
                // 判断是否项目根：存在 SPEC.md 或 shared 目录。
                if (new File(cur, "SPEC.md").isFile() || new File(cur, "shared").isDirectory()) {
                    // 命中即作为推算结果。
                    rootGuess = cur.getAbsolutePath();
                    // 找到就跳出。
                    break;
                }
                // 继续往上一级。
                cur = cur.getParentFile();
            }
        }
        // 依次选择：系统属性 > 环境变量 > 配置文件 > 路径推算 > 当前工作目录。
        String rootPath = rootProp != null ? rootProp
                : (rootEnv != null ? rootEnv
                : (rootFile != null && !rootFile.trim().isEmpty() ? rootFile
                : (rootGuess != null ? rootGuess : new File(".").getAbsolutePath())));
        // 归一化成规范化的绝对路径（消掉 .. 与符号链接）。
        File root = canonical(new File(rootPath));
        // ffmpeg 目录：配置项优先，否则用 <root>/shared/ffmpeg/bin（本机随包目录）。
        File ffmpegDir = null;
        // 先看配置或环境变量 XU_FFMPEG。
        String ffmpegPath = ffmpegProp != null ? ffmpegProp.trim() : env("XU_FFMPEG");
        // 非空则解析。
        if (ffmpegPath != null && !ffmpegPath.isEmpty()) {
            // 允许指到目录，也允许直接指到 ffmpeg.exe。
            File f = new File(ffmpegPath);
            // 是文件时取它的父目录。
            ffmpegDir = f.isFile() ? f.getParentFile() : f;
        } else {
            // 默认候选一：<root>/ffmpeg/bin（正式随包分发目录）。
            File bundled = new File(root, "ffmpeg/bin");
            // 默认候选二：<root>/shared/ffmpeg/bin（本仓库本机自带的 ffmpeg）。
            File shared = new File(root, "shared/ffmpeg/bin");
            // 依次判断存在性。
            ffmpegDir = bundled.isDirectory() ? bundled : (shared.isDirectory() ? shared : null);
        }
        // 上传目录：配置项优先，否则 <root>/uploads。
        File uploadDir = uploadProp != null && !uploadProp.trim().isEmpty()
                ? new File(uploadProp.trim()) : new File(root, "uploads");
        // 输出目录：配置项优先，否则 <root>/output（对外下载只认这个目录）。
        File outputDir = outputProp != null && !outputProp.trim().isEmpty()
                ? new File(outputProp.trim()) : new File(root, "output");
        // 创建目录（已存在则忽略）；
        uploadDir.mkdirs();
        // 输出目录同样确保存在。
        outputDir.mkdirs();
        // 组装白名单：配置项（逗号分隔）+ 默认几个媒体目录。
        List<File> allow = new ArrayList<>();
        // 配置项优先加入。
        if (allowProp != null && !allowProp.trim().isEmpty()) {
            // 按逗号切分，允许 Windows 路径里的反斜杠。
            for (String part : allowProp.split("[,;]")) {
                // 去掉空白后判断。
                String p = part.trim();
                // 非空才加入。
                if (!p.isEmpty()) {
                    // 转成规范化绝对路径。
                    allow.add(canonical(new File(p)));
                }
            }
        }
        // 默认白名单：项目根（含 测试视频图片）、上传目录、输出目录、shared 目录。
        allow.add(root);
        // 上传目录：网页上传的媒体要能回放。
        allow.add(canonical(uploadDir));
        // 输出目录：允许把导出产物再次作为输入（例如二次处理）。
        allow.add(canonical(outputDir));
        // shared 目录：图集与共享素材。
        File sharedDir = new File(root, "shared");
        // 存在才加入，减少无意义条目。
        if (sharedDir.isDirectory()) {
            allow.add(canonical(sharedDir));
        }
        // 构造单例并发布（volatile + synchronized 保证可见性）。
        instance = new Config(root, ffmpegDir, canonical(uploadDir), canonical(outputDir), allow);
    }

    /**
     * 规范化路径：消掉 ..、统一分隔符；失败时退回绝对路径。
     */
    private static File canonical(File f) {
        // getCanonicalFile 会解析符号链接与相对片段，抛 IOException 时退回 getAbsoluteFile。
        try {
            return f.getCanonicalFile();
        } catch (Exception e) {
            // 兜底：至少保证是绝对路径。
            return f.getAbsoluteFile();
        }
    }

    /**
     * 取单例；若尚未初始化则退化成“当前工作目录”，保证任何调用点都不会 NPE。
     */
    public static Config get() {
        // 双重检查：先读 volatile，未初始化时再走同步块。
        Config c = instance;
        // 未初始化时用懒加载兜底（容器未触发 Listener 的极端情况）。
        if (c == null) {
            synchronized (Config.class) {
                // 二次检查，避免并发重复初始化。
                if (instance == null) {
                    // 用当前工作目录做最后兜底，并传 null 类加载器（不读配置文件）。
                    init(null, Config.class.getClassLoader());
                }
                // 取回实例。
                c = instance;
            }
        }
        // 返回实例。
        return c;
    }

    /**
     * 项目根目录。
     */
    public File getProjectRoot() {
        // 返回不可变引用。
        return projectRoot;
    }

    /**
     * ffmpeg 目录；返回 null 表示没有随包目录，需要走 PATH 查找。
     */
    public File getFfmpegDir() {
        // 直接返回字段。
        return ffmpegDir;
    }

    /**
     * 上传目录。
     */
    public File getUploadDir() {
        // 返回上传目录。
        return uploadDir;
    }

    /**
     * 输出目录（导出产物都放这里，下载接口只允许读它）。
     */
    public File getOutputDir() {
        // 返回输出目录。
        return outputDir;
    }

    /**
     * 只读白名单目录列表（防御性拷贝，防止调用方改动内部状态）。
     */
    public List<File> getAllowDirs() {
        // new ArrayList 复制一份，元素是 File（不可变）无需深拷贝。
        return new ArrayList<>(allowDirs);
    }

    /**
     * 日志目录（导出子进程的 stderr 输出），放在 <root>/logs 便于排查长视频问题。
     */
    public File getLogDir() {
        // 目标目录。
        File dir = new File(projectRoot, "logs");
        // 不存在则创建（mkdirs 失败时上层写入会报错，由导出流程捕获）。
        dir.mkdirs();
        // 返回。
        return dir;
    }
}
