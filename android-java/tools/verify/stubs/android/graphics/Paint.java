package android.graphics;

/**
 * 仅用于“跨语言一致性校验”的桩类：画笔（只需要过滤位图的标志位）。
 */
public class Paint {
    /**
     * 双线性过滤位图的标志（与 Android 常量值一致）。
     */
    public static final int FILTER_BITMAP_FLAG = 0x0002;

    /**
     * 构造器：接受标志位。
     */
    public Paint(int flags) {
    }

    /**
     * 默认构造器。
     */
    public Paint() {
    }
}
