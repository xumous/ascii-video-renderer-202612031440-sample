package com.xumou.ascii;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Rect;
import android.util.AttributeSet;
import android.view.View;

/**
 * 徐某字符画画布（自定义 View）。
 * <p>
 * 知识点：
 * 1. 为什么自己写 View 而不用 ImageView：需要“等比最大填充 + 居中 + 最近邻放大”，
 * ImageView 的 fitCenter 默认会做双线性过滤，把 4×8 的字符格糊成一团；这里用
 * Paint.setFilterBitmap(false)，保持字符边缘锐利（像素风）。
 * 2. onDraw 里不做任何解码/渲染，只做一次 drawBitmap，保证 24fps 刷新不卡 UI 线程。
 * 3. 位图由后台渲染线程产出后通过 setAsciiBitmap 切进来，主线程只负责绘制，天然线程安全。
 */
public final class AsciiView extends View {

    /**
     * 缩放绘制用的画笔：关闭过滤，保持字符像素锐利。
     */
    private final Paint paint = new Paint(Paint.FILTER_BITMAP_FLAG);
    /**
     * 空状态提示文字用的画笔。
     */
    private final Paint hintPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    /**
     * 临时矩形，避免 onDraw 每帧分配对象（GC 抖动会让 24fps 播放掉帧）。
     */
    private final Rect dstRect = new Rect();
    /**
     * 当前要显示的字符画位图；null 表示还没打开任何媒体，此时显示提示文字。
     */
    private Bitmap asciiBitmap;
    /**
     * 空状态提示文案（由 Activity 设置，默认给一句通用提示）。
     */
    private String hintText = "点击“打开视频/打开图片”开始\n字符格 4×8 px · 列数 10~800 · 徐某";

    /**
     * 代码里 new AsciiView(context) 时走的构造器。
     */
    public AsciiView(Context context) {
        // 交给三参构造器统一初始化，避免逻辑重复。
        this(context, null);
    }

    /**
     * XML 布局里声明该 View 时走的构造器（布局文件用的就是这一条）。
     */
    public AsciiView(Context context, AttributeSet attrs) {
        // 继续交给四参构造器。
        super(context, attrs);
        // 画笔关闭位图过滤：字符画的每个像素都要清晰可见。
        paint.setFilterBitmap(false);
        // 关闭抗锯齿（对位图无影响，但能省一点计算）。
        paint.setAntiAlias(false);
        // 提示文字：浅灰色、居中、略大字号。
        hintPaint.setColor(Color.parseColor("#FFB0BEC5"));
        hintPaint.setTextSize(14f * getResources().getDisplayMetrics().scaledDensity);
        // 文字居中对齐，多行时用 Align.CENTER 让每行都居中。
        hintPaint.setTextAlign(Paint.Align.CENTER);
        // 自带黑色背景，画布区域始终是黑的，符合字符画设计。
        setBackgroundColor(Color.BLACK);
    }

    /**
     * 设置空状态提示文字（例如“正在解码…”“无法读取该文件”）。
     */
    public void setHintText(String text) {
        // 简单判空，避免 setText(null) 导致绘制时 NPE。
        this.hintText = (text == null) ? "" : text;
        // 文字变了要立刻刷新，否则要等到下一帧才显示。
        invalidate();
    }

    /**
     * 当前位图尺寸的字符串描述，状态栏显示“输出 W×H”用。
     */
    public String describeSize() {
        // 没有位图时返回占位符，调用方据此显示“无图像”。
        if (asciiBitmap == null) {
            // 用短横线表示暂无输出。
            return "无图像";
        }
        // 位图宽高就是字符画的输出像素尺寸（列数×4、行数×8）。
        return asciiBitmap.getWidth() + "×" + asciiBitmap.getHeight();
    }

    /**
     * 取当前位图（保存 PNG 时直接复用，不必重新渲染）。
     */
    public Bitmap getAsciiBitmap() {
        // 直接返回引用，调用方只读不写。
        return asciiBitmap;
    }

    /**
     * 设置要显示的字符画位图。
     * 传 null 表示清空（停止播放/关闭文件），界面会回到提示文字状态。
     */
    public void setAsciiBitmap(Bitmap bitmap) {
        // 旧位图如果不再被引用，这里不主动 recycle：正在绘制的帧可能还在用，
        // 交给 GC 回收更安全（Android 8+ 的 Bitmap 像素在 native 堆，GC 能及时释放）。
        this.asciiBitmap = bitmap;
        // 请求重绘：invalidate 会在下一个 vsync 把 onDraw 排进渲染队列。
        invalidate();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        // 先让父类画背景（黑色）。
        super.onDraw(canvas);
        // 取当前 View 的可用区域。
        int vw = getWidth();
        // 高度同理。
        int vh = getHeight();
        // 没有位图：居中显示提示文字（多行按 \n 拆开逐行画）。
        if (asciiBitmap == null || asciiBitmap.isRecycled()) {
            // 按行拆分提示文字。
            String[] lines = hintText.split("\n");
            // 行高 = 字号 × 1.4，留出行间距。
            float lineHeight = hintPaint.getTextSize() * 1.4f;
            // 整段文字的总高度，用来垂直居中。
            float total = lines.length * lineHeight;
            // 第一行的基线 y 坐标（文字以基线定位，所以要减掉半行高）。
            float y = vh / 2f - total / 2f + lineHeight;
            // 逐行绘制。
            for (String line : lines) {
                // x 取水平中心，与 Align.CENTER 配合实现居中。
                canvas.drawText(line, vw / 2f, y, hintPaint);
                // 下移一行。
                y += lineHeight;
            }
            // 空画布不需要再画位图，直接返回。
            return;
        }
        // 位图原始宽高。
        int bw = asciiBitmap.getWidth();
        // 位图原始高度。
        int bh = asciiBitmap.getHeight();
        // 防御：极端情况下位图被回收，直接返回避免崩溃。
        if (bw <= 0 || bh <= 0) {
            // 什么都不画。
            return;
        }
        // 等比缩放系数：取宽、高两个方向的较小值，保证整幅图都能放进 View。
        float scale = Math.min((float) vw / bw, (float) vh / bh);
        // 缩放后的绘制宽（至少 1 像素，避免取整成 0 后什么都不显示）。
        int dw = Math.max(1, Math.round(bw * scale));
        // 缩放后的绘制高。
        int dh = Math.max(1, Math.round(bh * scale));
        // 水平居中：左右各留一半余量。
        int left = (vw - dw) / 2;
        // 垂直居中：上下各留一半余量。
        int top = (vh - dh) / 2;
        // 设置目标矩形（复用成员变量，避免每帧新建）。
        dstRect.set(left, top, left + dw, top + dh);
        // 一次性把位图缩放到目标矩形；filter=false 保证字符像素边界锐利。
        canvas.drawBitmap(asciiBitmap, null, dstRect, paint);
    }
}
