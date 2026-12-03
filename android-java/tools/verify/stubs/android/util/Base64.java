package android.util;

/**
 * 仅用于“跨语言一致性校验”的桩类：把 Android 的 Base64 换成 JDK 自带实现，
 * 让 XuMouAsciiEngine 能在普通 JVM 上跑起来（不参与 APK 构建）。
 */
public final class Base64 {
    /**
     * 与 Android 常量同名，值为 0。
     */
    public static final int DEFAULT = 0;

    /**
     * 解码：忽略换行/空白，使用 MIME 解码器。
     */
    public static byte[] decode(String s, int flags) {
        // JDK 的 MIME 解码器能正确忽略换行。
        return java.util.Base64.getMimeDecoder().decode(s);
    }
}
