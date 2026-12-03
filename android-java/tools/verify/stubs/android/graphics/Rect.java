package android.graphics;

/**
 * 仅用于“跨语言一致性校验”的桩类：矩形（只需 set 方法）。
 */
public class Rect {
    /**
     * 左边界。
     */
    public int left;
    /**
     * 上边界。
     */
    public int top;
    /**
     * 右边界。
     */
    public int right;
    /**
     * 下边界。
     */
    public int bottom;

    /**
     * 设置四个边界。
     */
    public void set(int l, int t, int r, int b) {
        left = l;
        top = t;
        right = r;
        bottom = b;
    }
}
