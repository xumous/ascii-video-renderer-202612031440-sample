package com.xumou.xuascii;

import java.awt.Graphics2D;
import java.awt.RenderingHints;
import java.awt.image.BufferedImage;
import java.io.File;
import java.io.IOException;
import javax.imageio.ImageIO;

/**
 * 徐某 ASCII 字符画渲染引擎（Java 版）。
 *
 * <p>本类逐行照抄 {@code python-tk/src/xu_ascii.py} 的算法：同一份图集、同一个亮度公式、
 * 同一套前景/背景色推导，保证 Java 网页版与服务端导出的像素与 Python/Qt/C# 版一致。</p>
 *
 * <p>核心公式（与原版 Xyx 一致）：</p>
 * <ul>
 *   <li>亮度 luma = (0.2126R + 0.7152G + 0.0722B) / 255（Rec.709）；</li>
 *   <li>查表 target = min(luma255, 255) → 字符序号（图集里按墨量升序）；</li>
 *   <li>前景 wantFg = min(1, luma + 0.26)，保持色相缩放；</li>
 *   <li>背景（开启填充时）bgY = clamp((luma - cov*wantFg) / (1-cov), 0, 1)；</li>
 *   <li>像素 = bg + (fg - bg) * 蒙版alpha，四舍五入后输出不透明 RGB。</li>
 * </ul>
 *
 * <p>性能考虑：300 列 × 169 行 ≈ 5 万个字符格，每格 32 个像素；用基本类型数组、
 * 避免装箱、把图集数组与方法内局部变量绑定，单帧耗时在 Java 里只有几毫秒。</p>
 *
 * <p>署名：徐某。</p>
 */
public final class XuMouAsciiEngine {

    /**
     * 字符格宽，与图集定义保持一致。
     */
    public static final int CELL_W = XuMouAtlas.CELL_W;
    /**
     * 字符格高。
     */
    public static final int CELL_H = XuMouAtlas.CELL_H;
    /**
     * 列数下限，对应原版滑块最小值 10。
     */
    public static final int MIN_COLUMNS = 10;
    /**
     * 列数上限，对应原版滑块最大值 800。
     */
    public static final int MAX_COLUMNS = 800;
    /**
     * Rec.709 红色权重；写成 double 常量避免每帧重复计算浮点字面量。
     */
    private static final double W_R = 0.2126;
    /**
     * Rec.709 绿色权重（人眼最敏感，权重最大）。
     */
    private static final double W_G = 0.7152;
    /**
     * Rec.709 蓝色权重。
     */
    private static final double W_B = 0.0722;
    /**
     * 前景提亮量：原版 wantFg = luma + 0.26，让笔画比底色亮一点更清楚。
     */
    private static final double FG_BOOST = 0.26;

    /**
     * 单例：引擎无状态（图集只读），可被多个 Servlet 线程并发复用。
     */
    private static final XuMouAsciiEngine INSTANCE = new XuMouAsciiEngine();

    /**
     * 图集解码器，构造时取一次引用，内层循环不再走 getter。
     */
    private final XuMouAtlas atlas = XuMouAtlas.get();

    /**
     * 私有构造：单例模式。
     */
    private XuMouAsciiEngine() {
        // 什么也不做：图集在 XuMouAtlas 类加载时已解码完毕，这里只持有引用。
    }

    /**
     * 取全局唯一引擎实例。
     */
    public static XuMouAsciiEngine get() {
        // 返回静态常量，线程安全且零开销。
        return INSTANCE;
    }

    /**
     * 版本名，页面标题与“关于”页共用，改一处即可全局生效。
     */
    public static String styleName() {
        // 与 Python 版 style_name() 保持一致，便于跨版本核对。
        return "V6 字符视频·跨平台·视频/TXT导出（JSP MVC 版）";
    }

    /**
     * 版本说明文字，展示在“关于”页和导出页底部。
     */
    public static String styleDetail() {
        // 用 \n 分行，JSP 端用 white-space:pre-line 保留换行。
        return "播放：浏览器 <video> 解码原视频，前端 Canvas 逐格绘制彩色字符画，声音同步输出。\n"
                + "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n"
                + "显示：字符画按原比例最大程度填满画布；列数可在 10~800 之间调整，字符格固定 4×8 像素，画面比例不变。\n"
                + "导出视频：服务端 ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，不可用时回退 libx264 / libx265；"
                + "支持编码格式、封装格式、帧率、列数、质量、音频、背景填充。\n"
                + "导出文本：把当前画面导出为 TXT 字符画（服务端用同一套算法渲染）。\n"
                + "长视频修复：音频补静音（apad）后再 -shortest，由视频帧数决定收尾；帧数与时长双重校验，"
                + "残缺文件绝不报告“已完成”，同名文件也绝不覆盖。";
    }

    /**
     * 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
     *
     * <p>公式：rows = round(cols * srcH * cellW / (srcW * cellH))，最少 1 行。
     * 例：1920×1080、300 列、4×8 格 → 300*1080*4/(1920*8) ≈ 84 行。</p>
     */
    public static int rowCount(int srcW, int srcH, int columns) {
        // 参数非法（含 0）时返回 0，调用方据此显示“无图像”，避免除零异常。
        if (srcW <= 0 || srcH <= 0 || columns <= 0) {
            // 0 是“无法计算”的约定值。
            return 0;
        }
        // 用 double 计算：整数除法会丢掉小数，导致行数偏差。
        double v = (double) columns * (double) srcH * (double) CELL_W / ((double) srcW * (double) CELL_H);
        // Math.rint 是“四舍五入到偶数”，与 Python round() 的舍入模式一致，跨语言逐像素可比。
        int rows = (int) Math.rint(v);
        // 最少 1 行：极端窄画面也不能渲染成 0 行空图。
        return Math.max(1, rows);
    }

    /**
     * 把列数钳制到 10~800，防止外部传入 0 或超大值拖垮内存。
     */
    public static int clampColumns(int columns) {
        // 先取下限再取上限，顺序不能反（否则负数会被夹成 800）。
        return Math.max(MIN_COLUMNS, Math.min(MAX_COLUMNS, columns));
    }

    /**
     * 计算 0~255 的整数亮度（查表下标）。对应 Python 的 _luma255：
     * rint(0.2126R + 0.7152G + 0.0722B) 后裁到 0~255。
     */
    private static int luma255(int r, int g, int b) {
        // 加权求和；系数用 double，避免 float 精度累积误差。
        double v = r * W_R + g * W_G + b * W_B;
        // rint 的半偶舍入与 numpy.rint 一致；强转 int 时数值已在 0~255 附近。
        int i = (int) Math.rint(v);
        // 裁剪，防止浮点误差越界造成数组下标异常。
        return i < 0 ? 0 : (i > 255 ? 255 : i);
    }

    /**
     * 计算 0~1 的浮点亮度，对应 Python 的 _luma（用于颜色缩放与背景反解）。
     */
    private static double luma01(int r, int g, int b) {
        // 先加权求和再除以 255，与原版 luminance(QColor) 完全一致。
        return (r * W_R + g * W_G + b * W_B) / 255.0;
    }

    /**
     * 保持色相把颜色缩放到指定亮度；峰值超过 255 时等比压回，避免某个通道先溢出造成偏色。
     * 对应 Python 的 _scale_color / 原版 Xyx::scaledColor。
     *
     * @return 长度为 3 的 double 数组（R、G、B，范围 0~255）
     */
    private static double[] scaleColor(int r, int g, int b, double yTarget, double y) {
        // 结果数组在栈上分配，JIT 会做逃逸分析消除分配开销（每格一次，不能省）。
        double[] out = new double[3];
        // 原色全黑（亮度≈0）时无法按比例缩放，直接返回黑色，与 Python 的 y<1e-6 分支一致。
        if (y < 1e-6) {
            // out 初始就是 0，无需赋值。
            return out;
        }
        // 缩放系数：目标亮度 / 当前亮度；色相保持不变（三通道同乘一个系数）。
        double scale = yTarget / y;
        // 逐通道缩放。
        out[0] = r * scale;
        out[1] = g * scale;
        out[2] = b * scale;
        // 找出最大通道值，判断是否过曝。
        double peak = Math.max(out[0], Math.max(out[1], out[2]));
        // 超过 255 时整体压回，保证颜色比例不变（只压峰值通道会导致偏色）。
        if (peak > 255.0) {
            // 255/peak 是一个 0~1 的压缩系数。
            double k = 255.0 / peak;
            // 三通道同乘，色相与饱和关系保持。
            out[0] *= k;
            out[1] *= k;
            out[2] *= k;
        }
        // 返回值不做裁剪：调用方在最终像素计算时统一四舍五入并裁剪，减少一次遍历。
        return out;
    }

    /**
     * 把浮点结果裁到 0~255 的整数范围；独立方法便于 JIT 内联。
     */
    private static int clamp255(int v) {
        // 小于 0 归零。
        if (v < 0) {
            return 0;
        }
        // 大于 255 归 255。
        if (v > 255) {
            return 255;
        }
        // 正常范围原样返回。
        return v;
    }

    /**
     * 双线性缩放：把任意图像缩到 width×height。
     *
     * <p>为什么用 Graphics2D：JDK 自带，无需第三方图像库；设置 BILINEAR + QUALITY
     * 后相当于 PIL 的 Image.BILINEAR，局部平均效果能保住画面结构。</p>
     */
    public static BufferedImage resizeBilinear(BufferedImage src, int width, int height) {
        // 目标图像用 TYPE_INT_RGB：无 alpha 通道，后续取像素更简单。
        BufferedImage dst = new BufferedImage(Math.max(1, width), Math.max(1, height), BufferedImage.TYPE_INT_RGB);
        // 取画笔；用完必须 dispose，否则会泄漏本地图形资源。
        Graphics2D g2 = dst.createGraphics();
        try {
            // 双线性插值：速度与质量平衡，预览/导出每帧都要调用。
            g2.setRenderingHint(RenderingHints.KEY_INTERPOLATION, RenderingHints.VALUE_INTERPOLATION_BILINEAR);
            // 打开平滑，避免缩放后出现锯齿块。
            g2.setRenderingHint(RenderingHints.KEY_RENDERING, RenderingHints.VALUE_RENDER_QUALITY);
            // 关闭抖动，否则会往纯色里加点状噪声，影响亮度判定。
            g2.setRenderingHint(RenderingHints.KEY_DITHERING, RenderingHints.VALUE_DITHER_DISABLE);
            // 实际绘制：源图整幅映射到目标矩形。
            g2.drawImage(src, 0, 0, dst.getWidth(), dst.getHeight(), null);
        } finally {
            // 释放画笔资源。
            g2.dispose();
        }
        // 返回缩放结果。
        return dst;
    }

    /**
     * 渲染结果的输出尺寸：宽度 = 列数×4，高度 = 行数×8；供页面显示状态栏信息。
     */
    public static int[] outputSize(int columns, int rows) {
        // 返回新数组，避免调用方修改内部状态（本方法无状态，只是语法便利）。
        return new int[]{columns * CELL_W, rows * CELL_H};
    }

    /**
     * 保存 PNG/JPEG：按扩展名决定编码格式，失败返回 false（调用方提示用户）。
     */
    public static boolean saveImage(BufferedImage img, File file) {
        // 空图不保存，避免产生 0 字节文件。
        if (img == null || file == null) {
            // false = 失败。
            return false;
        }
        try {
            // 从扩展名推断格式；没有扩展名时默认 png。
            String name = file.getName().toLowerCase();
            // 依次匹配常见格式，默认 png。
            String format = name.endsWith(".jpg") || name.endsWith(".jpeg") ? "jpg" : "png";
            // ImageIO.write 返回 false 表示没有对应编码器。
            return ImageIO.write(img, format, file);
        } catch (IOException e) {
            // 磁盘满、无权限等统一当作失败，不向上抛（页面只需要一个布尔结果）。
            return false;
        }
    }

    /**
     * 把“列数×行数”的小网格渲染成 (rows*8, cols*4) 的字符画图像。
     *
     * <p>这是预览、PNG 保存、视频导出共用的唯一渲染入口：输入是已经缩放到网格尺寸的
     * 打包 RGB 像素数组，输出是可直接显示的 BufferedImage。</p>
     *
     * @param grid     长度 cols*rows 的像素数组，每个 int 为 0xRRGGBB
     * @param columns  字符列数
     * @param rows     字符行数
     * @param fillBack 是否用同色暗光补齐字符格底色（原版“背景颜色填充”开关）
     */
    public BufferedImage renderGrid(int[] grid, int columns, int rows, boolean fillBack) {
        // 尺寸校验：网格必须正好是 columns×rows，否则说明上游算错，返回 1×1 黑图避免 NPE。
        if (grid == null || columns <= 0 || rows <= 0 || grid.length < columns * rows) {
            // 1×1 黑图是最小的合法图像，调用方可以正常编码成 PNG。
            return new BufferedImage(1, 1, BufferedImage.TYPE_INT_RGB);
        }
        // 先在 int[] 里算完整幅画面（导出视频时也复用这段，保证两边像素一致）。
        int[] out = renderGridPixels(grid, columns, rows, fillBack);
        // 输出图像宽高：每列 4 像素、每行 8 像素，与原版一致。
        int outW = columns * CELL_W;
        // 输出高度：每行 8 像素。
        int outH = rows * CELL_H;
        // 新建 RGB 图像（不带 alpha，输出始终不透明）。
        BufferedImage img = new BufferedImage(outW, outH, BufferedImage.TYPE_INT_RGB);
        // 整块写入像素：一次调用完成，内部走批量拷贝。
        img.setRGB(0, 0, outW, outH, out, 0, outW);
        // 返回可直接编码/显示的图像。
        return img;
    }

    /**
     * 把渲染结果直接输出成 RGB24 原始字节（每像素 3 字节），供编码管道使用。
     *
     * <p>为什么需要它：导出视频时每帧要写进 ffmpeg 的 stdin，直接产出 rgb24 字节可以
     * 省掉“BufferedImage → 再取像素”的一次完整遍历，长视频（数十万帧）下很可观。</p>
     */
    public byte[] renderGridRgb(int[] grid, int columns, int rows, boolean fillBack) {
        // 参数非法时返回空数组，调用方据此中止导出而不是写坏文件。
        if (grid == null || columns <= 0 || rows <= 0 || grid.length < columns * rows) {
            // 空数组 = 失败。
            return new byte[0];
        }
        // 先按统一算法算出打包像素。
        int[] px = renderGridPixels(grid, columns, rows, fillBack);
        // 目标字节数组：像素数 × 3 通道。
        byte[] rgb = new byte[px.length * 3];
        // 逐像素拆包成 R、G、B 三个字节。
        for (int i = 0; i < px.length; i++) {
            // 取打包像素。
            int v = px[i];
            // R 通道落到第 i*3 字节（byte 强转自动截断低 8 位）。
            rgb[i * 3] = (byte) ((v >> 16) & 0xFF);
            // G 通道。
            rgb[i * 3 + 1] = (byte) ((v >> 8) & 0xFF);
            // B 通道。
            rgb[i * 3 + 2] = (byte) (v & 0xFF);
        }
        // 返回原始 RGB 流。
        return rgb;
    }

    /**
     * 渲染核心：把网格算成 0xRRGGBB 的像素数组，宽度 = 列数×4，高度 = 行数×8。
     *
     * <p>PNG 保存、TXT 导出、视频导出都调用本方法，从而保证“哪个入口看到的字符画都一样”。</p>
     */
    public int[] renderGridPixels(int[] grid, int columns, int rows, boolean fillBack) {
        // 尺寸校验：网格必须正好是 columns×rows，否则返回空数组由调用方处理。
        if (grid == null || columns <= 0 || rows <= 0 || grid.length < columns * rows) {
            // 空数组表示无法渲染。
            return new int[0];
        }
        // 输出图像宽高：每列 4 像素、每行 8 像素，与原版一致。
        int outW = columns * CELL_W;
        // 输出像素总数。
        int outH = rows * CELL_H;
        // 一次性分配输出像素数组，后面整块交给 setRGB 或直接转字节。
        int[] out = new int[outW * outH];
        // 把图集的两个只读数组提到局部变量：内层循环里访问字段会多一次解引用。
        XuMouAtlas at = this.atlas;
        // 输出数组的写指针（按行优先递增，避免每像素算坐标）。
        int o = 0;
        // 外层循环：逐字符行。
        for (int gy = 0; gy < rows; gy++) {
            // 内层循环：逐字符列。
            for (int gx = 0; gx < columns; gx++) {
                // 取出该格对应的源像素（网格与字符格一一对应）。
                int px = grid[gy * columns + gx];
                // 分离三通道：位运算比除法快，且打包格式是 0xRRGGBB。
                int r = (px >> 16) & 0xFF;
                int g = (px >> 8) & 0xFF;
                int b = px & 0xFF;
                // 整数亮度 → 查表得到字符序号，与 Python 完全相同的两步。
                int idx = at.lookupIndex(luma255(r, g, b));
                // 浮点亮度，用于前景/背景亮度推导。
                double luma = luma01(r, g, b);
                // 前景目标亮度：原版 wantFg = min(1, luma + 0.26)。
                double wantFg = Math.min(1.0, luma + FG_BOOST);
                // 前景色：保持色相缩放到 wantFg（用 double[3] 承载）。
                double[] fg = scaleColor(r, g, b, wantFg, luma);
                // 背景色先声明，下面按开关赋值。
                double bgR = 0, bgG = 0, bgB = 0;
                // 勾选“背景颜色填充”时，按“平均亮度 = cov*fg + (1-cov)*bg”反解背景亮度。
                if (fillBack) {
                    // 该字符的墨量覆盖率（0~1）。
                    double cov = at.coverage(idx);
                    // 分母 (1-cov) 可能为 0（纯墨块字符），用 1e-6 兜底避免除零。
                    double denom = Math.max(1e-6, 1.0 - cov);
                    // 反解出的背景亮度。
                    double bgY = (luma - cov * wantFg) / denom;
                    // 裁剪到 0~1，避免负色/过曝。
                    bgY = bgY < 0 ? 0 : (bgY > 1 ? 1 : bgY);
                    // 背景色同样保持色相，让底色和笔画色调一致。
                    double[] bg = scaleColor(r, g, b, bgY, luma);
                    // 取出三通道备用。
                    bgR = bg[0];
                    bgG = bg[1];
                    bgB = bg[2];
                }
                // 取该字符的 32 像素蒙版（0~1 alpha）。
                float[] mask = at.mask(idx);
                // 前景与背景的差值：内层按 alpha 线性插值 out = bg + (fg-bg)*a。
                double dR = fg[0] - bgR;
                double dG = fg[1] - bgG;
                double dB = fg[2] - bgB;
                // 逐像素填充 4×8=32 个像素（行优先，与图集布局一致）。
                for (int py = 0; py < CELL_H; py++) {
                    // 每行起点：输出图像的 (gy*8+py) 行、gx*4 列。
                    int rowStart = (gy * CELL_H + py) * outW + gx * CELL_W;
                    // 该行内 4 个像素的蒙版下标起点。
                    int mBase = py * CELL_W;
                    for (int pxi = 0; pxi < CELL_W; pxi++) {
                        // 蒙版 alpha；图集已归一化，直接参与插值。
                        double a = mask[mBase + pxi];
                        // 三通道线性插值。
                        double rr = bgR + dR * a;
                        double gg = bgG + dG * a;
                        double bb = bgB + dB * a;
                        // rint 半偶舍入 + 裁剪，与 Python 的 np.rint + clip 一致。
                        int ri = clamp255((int) Math.rint(rr));
                        int gi = clamp255((int) Math.rint(gg));
                        int bi = clamp255((int) Math.rint(bb));
                        // 打包成 0xRRGGBB 写入输出数组。
                        out[rowStart + pxi] = (ri << 16) | (gi << 8) | bi;
                    }
                }
                // 写指针偏移其实未被使用（用 rowStart 计算），这里保留自增以便阅读。
                o += CELL_W;
            }
        }
        // 返回渲染好的像素数组（调用方决定是转 BufferedImage 还是转字节流）。
        return out;
    }

    /**
     * 把任意尺寸的 RGB 帧渲染成字符画：先平滑缩放到“一格一像素”的网格，再走 renderGrid。
     * 对应 Python 的 render(frame_rgb, columns)。
     */
    public BufferedImage render(BufferedImage frame, int columns, boolean fillBack) {
        // 空帧保护：没有图像时返回 1×1 黑图，调用方据尺寸判断失败。
        if (frame == null) {
            // 最小合法图像。
            return new BufferedImage(1, 1, BufferedImage.TYPE_INT_RGB);
        }
        // 列数钳制，防止界面传来非法值。
        int cols = clampColumns(columns);
        // 源尺寸。
        int sw = frame.getWidth();
        int sh = frame.getHeight();
        // 计算字符行数；为 0 说明源尺寸非法。
        int rows = rowCount(sw, sh, cols);
        // 行数为 0 时无法渲染，返回黑图。
        if (rows <= 0) {
            // 同样返回 1×1 方便编码。
            return new BufferedImage(1, 1, BufferedImage.TYPE_INT_RGB);
        }
        // 第一步：平滑缩放到 cols×rows（等价于 Qt 的 SmoothTransformation / PIL 的 BILINEAR）。
        BufferedImage small = resizeBilinear(frame, cols, rows);
        // 第二步：把缩放结果打包成 int[] 网格（TYPE_INT_RGB 的 getRGB 就是 0xRRGGBB）。
        int[] grid = small.getRGB(0, 0, cols, rows, null, 0, cols);
        // 第三步：交回统一渲染入口，保证与导出视频的像素完全一致。
        return renderGrid(grid, cols, rows, fillBack);
    }

    /**
     * 把已经是“列×行”的网格直接转成 TXT 字符画；对应 Python 的 text_art_grid。
     */
    public String textArtGrid(int[] grid, int columns, int rows) {
        // 尺寸校验：上游必须给出准确列行数，否则返回空串让界面提示失败。
        if (grid == null || columns <= 0 || rows <= 0 || grid.length < columns * rows) {
            // 空串是“无内容”的约定。
            return "";
        }
        // 字符顺序表，按序号取字符。
        char[] order = this.atlas.order();
        // 用 StringBuilder 预分配容量：每行 cols 个字符 + 换行，避免多次扩容。
        StringBuilder sb = new StringBuilder((columns + 1) * rows);
        // 逐字符行拼接。
        for (int y = 0; y < rows; y++) {
            // 行内逐字符列。
            for (int x = 0; x < columns; x++) {
                // 取该格像素并拆通道。
                int px = grid[y * columns + x];
                int r = (px >> 16) & 0xFF;
                int g = (px >> 8) & 0xFF;
                int b = px & 0xFF;
                // 查表取字符序号，再映射成字符。
                sb.append(order[this.atlas.lookupIndex(luma255(r, g, b))]);
            }
            // 每行结尾补换行，方便文本编辑器与下游工具按行读取。
            sb.append('\n');
        }
        // 转字符串返回（TXT 导出直接写这个内容）。
        return sb.toString();
    }

    /**
     * 把任意图像直接转成 TXT 字符画：先缩到网格再查表，对应 Python 的 text_art。
     */
    public String textArt(BufferedImage frame, int columns) {
        // 空帧返回空串。
        if (frame == null) {
            // 空串表示无内容。
            return "";
        }
        // 列数钳制，保证 TXT 与 PNG 构图一致。
        int cols = clampColumns(columns);
        // 源尺寸。
        int sw = frame.getWidth();
        int sh = frame.getHeight();
        // 字符行数。
        int rows = rowCount(sw, sh, cols);
        // 行数非法时返回空串。
        if (rows <= 0) {
            // 空串表示失败。
            return "";
        }
        // 缩放到网格尺寸。
        BufferedImage small = resizeBilinear(frame, cols, rows);
        // 取出打包像素数组。
        int[] grid = small.getRGB(0, 0, cols, rows, null, 0, cols);
        // 复用网格版实现，避免重复一套查表逻辑。
        return textArtGrid(grid, cols, rows);
    }
}
