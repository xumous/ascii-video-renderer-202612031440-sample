package com.xumou.ascii;

import android.content.ContentResolver;
import android.content.Context;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMetadataRetriever;
import android.net.Uri;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.lang.reflect.Method;

/**
 * 徐某 ASCII 字符视频 · Java 侧桥接类。
 *
 * <p>职责只有两件事：
 * <ol>
 *   <li>{@link #probe(String)}：用 MediaMetadataRetriever 读出宽高/时长/是否有音频/旋转角，
 *       以“宽|高|毫秒|有音频(0/1)|旋转度”一行字符串返回给 C++，避免 C++ 侧再拼 JNI 结构体。</li>
 *   <li>{@link #materialize(String, String, String)}：Android 文档选择器返回的是
 *       content:// URI，MediaExtractor / MediaMetadataRetriever 虽然能直接读，但后续
 *       导出、探测都要反复用同一个文件，还会被系统随时收回权限；所以这里用
 *       ContentResolver 把它复制到应用缓存目录，得到稳定的真实路径。</li>
 * </ol>
 *
 * <p>为什么用反射拿 Context：本类由 Qt 的 native 代码通过 JNI 调用，没有 Activity 引用；
 * ActivityThread.currentApplication() 是进程内拿到 Application 的标准反射技巧，
 * 不需要把 Java 对象指针从 QtActivity 一路传下来。
 */
public final class XuBridge {
    /**
     * logcat 标签，方便 adb logcat -s XuMouAscii 过滤。
     */
    private static final String TAG = "XuMouAscii";

    /**
     * 工具类不允许实例化。
     */
    private XuBridge() {
    }

    /**
     * 取当前进程的 Application 作为 Context。
     *
     * @return Application 实例；反射失败时返回 null
     */
    private static Context appContext() {
        try {
            // ActivityThread 是 Android 框架里的“主类”，currentApplication() 是公开静态方法。
            Class<?> activityThread = Class.forName("android.app.ActivityThread");
            // 取静态方法 currentApplication。
            Method currentApplication = activityThread.getMethod("currentApplication");
            // 静态方法传 null 实例即可。
            return (Context) currentApplication.invoke(null);
        } catch (Throwable t) {
            // 失败不抛异常：让上层用错误字符串处理，避免 JNI 层收到未捕获异常。
            Log.w(TAG, "无法获取 Context: " + t);
            return null;
        }
    }

    /**
     * 探测媒体信息。
     *
     * @param path 真实文件路径（content:// 请先调 {@link #materialize}）
     * @return 成功返回 "宽|高|时长毫秒|是否有音频(0/1)|旋转度"；失败返回一段错误描述
     */
    public static String probe(String path) {
        // MediaMetadataRetriever 的 Native 资源很贵，用完必须 release。
        MediaMetadataRetriever retriever = new MediaMetadataRetriever();
        try {
            // 设置数据源；文件不存在/格式不支持会在这里抛异常。
            retriever.setDataSource(path);
            // 视频编码宽度（未旋转）。
            String width = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH);
            // 视频编码高度（未旋转）。
            String height = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT);
            // 时长（毫秒），部分容器给的是 -1。
            String duration = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION);
            // 是否有音频轨；没有该键说明没有音频。
            String hasAudio = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO);
            // 旋转元数据（竖拍视频常见 90/270）。
            String rotation = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION);
            // 宽高缺失说明不是视频（可能是纯音频/无法识别）。
            if (width == null || height == null) {
                return "无法识别视频轨道（文件可能不是视频）";
            }
            // 组装成一行，字段顺序必须与 C++ 侧解析顺序一致。
            return width + "|" + height + "|" + (duration == null ? "0" : duration) + "|"
                    + (hasAudio == null ? "0" : "1") + "|" + (rotation == null ? "0" : rotation);
        } catch (Throwable t) {
            // 任何异常都转成文本返回，C++ 侧按“字段不足”判失败并显示原因。
            Log.w(TAG, "probe 失败: " + t);
            return "读取媒体信息失败：" + t;
        } finally {
            // 无论成功失败都要释放 Native 资源。
            try {
                retriever.release();
            } catch (Throwable ignored) {
                // release 失败无所谓，忽略。
            }
        }
    }

    /**
     * 把 content:// URI 复制成真实文件，返回绝对路径。
     *
     * @param uri      文档选择器给的 content:// 地址
     * @param cacheDir 目标目录（Qt 侧传入 QStandardPaths::CacheLocation）
     * @param name     建议文件名（可能没有扩展名）
     * @return 复制后的绝对路径；失败返回 null
     */
    public static String materialize(String uri, String cacheDir, String name) {
        // 没有 Context 就没法用 ContentResolver，直接失败。
        Context context = appContext();
        // Context 为空说明反射失败（极少数定制系统）。
        if (context == null) {
            return null;
        }
        // 目标文件对象。
        FileOutputStream output = null;
        // 输入流对象。
        InputStream input = null;
        try {
            // 解析 URI。
            Uri parsed = Uri.parse(uri);
            // 内容解析器。
            ContentResolver resolver = context.getContentResolver();
            // 根据 MIME 猜扩展名：C++ 侧靠扩展名区分“视频/图片”，所以这一步很重要。
            String extension = extensionFromMime(resolver.getType(parsed));
            // 清理文件名里的非法字符，避免创建失败。
            String safeName = name.replaceAll("[\\\\/:*?\"<>|]", "_");
            // 没有扩展名时补上从 MIME 推出的扩展名。
            if (!safeName.toLowerCase().endsWith(extension) && !extension.isEmpty()) {
                safeName = safeName + extension;
            }
            // 加时间戳前缀避免同名文件互相覆盖（同一 URI 反复打开也不会冲突）。
            File target = new File(cacheDir, System.currentTimeMillis() + "_" + safeName);
            // 确保目录存在。
            File parent = target.getParentFile();
            if (parent != null && !parent.exists()) {
                // mkdirs 失败会导致后面 openInputStream 之后写文件失败，这里忽略返回值交给 IO 报错。
                parent.mkdirs();
            }
            // 打开内容流。
            input = resolver.openInputStream(parsed);
            // 打不开说明权限被收回或文件被删除。
            if (input == null) {
                return null;
            }
            // 打开输出文件。
            output = new FileOutputStream(target);
            // 32KB 缓冲，复制大视频时足够快。
            byte[] buffer = new byte[32 * 1024];
            // 循环读写直到 EOF。
            int read;
            while ((read = input.read(buffer)) > 0) {
                // 写入目标文件。
                output.write(buffer, 0, read);
            }
            // 刷盘，保证 C++ 侧立刻能读到完整内容。
            output.flush();
            // 返回绝对路径。
            return target.getAbsolutePath();
        } catch (Throwable t) {
            // 复制失败：记录日志并返回 null，由 C++ 弹窗提示。
            Log.w(TAG, "materialize 失败: " + t);
            return null;
        } finally {
            // 关闭输出流。
            if (output != null) {
                try {
                    output.close();
                } catch (Throwable ignored) {
                    // 关闭失败无影响。
                }
            }
            // 关闭输入流。
            if (input != null) {
                try {
                    input.close();
                } catch (Throwable ignored) {
                    // 关闭失败无影响。
                }
            }
        }
    }

    /**
     * 把 MIME 类型映射成文件扩展名。
     *
     * @param mime ContentResolver 返回的类型，例如 video/mp4
     * @return 带点的扩展名，例如 ".mp4"；无法判断时返回空串
     */
    private static String extensionFromMime(String mime) {
        // 类型为空时无法判断。
        if (mime == null) {
            return "";
        }
        // 取 "/" 后面的子类型。
        String sub = mime.contains("/") ? mime.substring(mime.indexOf('/') + 1) : mime;
        // 常见类型直接映射。
        if (sub.startsWith("mp4")) {
            return ".mp4";
        } else if (sub.startsWith("quicktime")) {
            return ".mov";
        } else if (sub.startsWith("matroska")) {
            return ".mkv";
        } else if (sub.startsWith("webm")) {
            return ".webm";
        } else if (sub.startsWith("x-msvideo") || sub.startsWith("avi")) {
            return ".avi";
        } else if (sub.startsWith("3gpp")) {
            return ".3gp";
        } else if (sub.startsWith("jpeg")) {
            return ".jpg";
        } else if (sub.startsWith("png")) {
            return ".png";
        } else if (sub.startsWith("bmp") || sub.startsWith("x-ms-bmp")) {
            return ".bmp";
        } else if (sub.startsWith("gif")) {
            return ".gif";
        } else if (sub.startsWith("webp")) {
            return ".webp";
        }
        // 其它类型补一个通用扩展名，至少让 C++ 侧能识别为“非图片”。
        return mime.startsWith("video/") ? ".mp4" : "";
    }
}
