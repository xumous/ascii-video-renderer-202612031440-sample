package android.graphics;

/**
 * 仅用于“跨语言一致性校验”的桩类：画布（一致性校验只走像素算法，不需要真正绘制）。
 */
public class Canvas {
    /**
     * 绑定一张位图。
     */
    public Canvas(Bitmap bitmap) {
    }

    /**
     * 绘制位图（占位实现，校验路径不会用到）。
     */
    public void drawBitmap(Bitmap bitmap, Rect src, Rect dst, Paint paint) {
    }
}
