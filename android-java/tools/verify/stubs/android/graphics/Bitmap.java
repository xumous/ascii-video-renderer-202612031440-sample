package android.graphics;

/**
 * 仅用于“跨语言一致性校验”的桩类：只保留 XuMouAsciiEngine 在 JVM 上需要解析到的签名，
 * 实际渲染路径（renderGrid / textOfGrid）完全不触碰位图，所以这些方法只需占位。
 */
public class Bitmap {

    /**
     * 缩放（占位，校验不使用）。
     */
    public static Bitmap createScaledBitmap(Bitmap src, int w, int h, boolean filter) {
        return src;
    }

    /**
     * 由像素数组创建位图（占位）。
     */
    public static Bitmap createBitmap(int[] colors, int w, int h, Config config) {
        return new Bitmap();
    }

    /**
     * 按宽高创建空位图（占位）。
     */
    public static Bitmap createBitmap(int w, int h, Config config) {
        return new Bitmap();
    }

    /**
     * 写像素（占位）。
     */
    public void setPixels(int[] pixels, int offset, int stride, int x, int y, int w, int h) {
    }

    /**
     * 宽度（占位）。
     */
    public int getWidth() {
        return 0;
    }

    /**
     * 高度（占位）。
     */
    public int getHeight() {
        return 0;
    }

    /**
     * 取像素（占位）。
     */
    public void getPixels(int[] out, int offset, int stride, int x, int y, int w, int h) {
    }

    /**
     * 回收（占位）。
     */
    public void recycle() {
    }

    /**
     * 是否已回收（占位）。
     */
    public boolean isRecycled() {
        return false;
    }

    /**
     * 位图配置枚举（占位）。
     */
    public enum Config {ARGB_8888}
}
