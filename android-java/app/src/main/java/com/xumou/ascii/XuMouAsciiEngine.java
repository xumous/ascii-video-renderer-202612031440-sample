package com.xumou.ascii;

import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Rect;
import android.util.Base64;

/**
 * 徐某 ASCII 字符画渲染引擎（Android Java 版）。
 * <p>
 * 知识点与设计动机：
 * 1. 图集（atlas）：95 个可打印 ASCII（32~126）等宽粗体字符，每个字符预先栅格化成 4×8 的
 * 8 位 alpha 蒙版，共 95×32 = 3040 字节；随后 95 字节字符顺序表、256 字节亮度查找表。
 * 数据来自 AtlasData.BASE64，与 Qt / Python / C# / Java Swing 各版本完全一致，
 * 所以各平台渲染出的字符画在视觉上一致。
 * 2. 亮度（luma）：原版用 Qt 的 QColor::luminance()，即 Rec.709 权重
 * Y = 0.2126R + 0.7152G + 0.0722B，这里照抄同一公式。
 * 3. 墨量（coverage）：蒙版 alpha 的平均值（0~1），表示“这个字符有多少墨水”。
 * 图集按 coverage 升序排列，查表即“越亮的地方用越浓的字符”。
 * 4. 颜色：前景色把原色按目标亮度等比缩放（保持色相）；背景色由
 * “平均亮度 = 墨量×前景 + (1-墨量)×背景”反解，使 4×8 的字符格远看仍保持原图色调。
 * 5. 像素格式：Android 位图用 int 存 0xAARRGGBB，本引擎内部全部用 int[] 运算，
 * 比逐像素调 Bitmap.setPixel 快两个数量级（一帧 80 万像素时差距非常明显）。
 * <p>
 * 线程安全：全部方法都是无状态的静态方法（图集在类加载时初始化一次），
 * 播放线程、导出线程、界面线程可以同时调用。
 */
public final class XuMouAsciiEngine {

    /**
     * 字符格宽度（像素），与原版固定值一致：每列 4 像素。
     */
    public static final int CELL_W = 4;
    /**
     * 字符格高度（像素），与原版固定值一致：每行 8 像素。
     */
    public static final int CELL_H = 8;
    /**
     * 列数下限（滑块最小 10 列）。
     */
    public static final int MIN_COLUMNS = 10;
    /**
     * 列数上限（滑块最大 800 列）。
     */
    public static final int MAX_COLUMNS = 800;
    /**
     * 可打印 ASCII 字符个数：32~126 共 95 个。
     */
    public static final int GLYPH_COUNT = 95;
    /**
     * 图集总字节数：95×32 蒙版 + 95 字符顺序 + 256 查找表 = 3391，用于校验数据完整性。
     */
    private static final int ATLAS_BYTES = GLYPH_COUNT * CELL_W * CELL_H + GLYPH_COUNT + 256;

    /**
     * 每个字符的 4×8 alpha 蒙版（0~255），下标 = 字符序号。
     */
    private static final byte[][] MASKS = new byte[GLYPH_COUNT][CELL_W * CELL_H];
    /**
     * 排序后的字符表：下标 = 字符序号，值是真实 ASCII 字符（按墨量升序）。
     */
    private static final char[] ORDER = new char[GLYPH_COUNT];
    /**
     * 亮度查找表：下标 = 0~255 整数亮度，值 = 该亮度应使用的字符序号。
     */
    private static final int[] LOOKUP = new int[256];
    /**
     * 每个字符的墨量（0~1），用于反解背景亮度。
     */
    private static final float[] COVERAGE = new float[GLYPH_COUNT];
    /**
     * alpha 归一化表：下标 = 蒙版字节（0~255），值 = 该值 / 255 的 float 结果。
     * 预先算好可以省掉每个像素一次除法（一帧 80 万像素，省下的时间很可观），
     * 且结果与 Python 版 mask/255.0 逐位相同。
     */
    private static final float[] ALPHA_F = new float[256];

    /**
     * Rec.709 红通道权重（人眼对红中等敏感）。
     */
    private static final float R_WEIGHT = 0.2126f;
    /**
     * Rec.709 绿通道权重（人眼最敏感，权重最大）。
     */
    private static final float G_WEIGHT = 0.7152f;
    /**
     * Rec.709 蓝通道权重（最不敏感）。
     */
    private static final float B_WEIGHT = 0.0722f;

    // 静态初始化：解码图集、填充蒙版/字符表/查找表/墨量/alpha 表，整个进程只执行一次。
    static {
        // 把 base64 文本还原成 3391 字节的原始图集（与所有语言版本同一份数据）。
        byte[] raw = Base64.decode(AtlasData.BASE64, Base64.DEFAULT);
        // 长度不符说明数据被改动过，直接抛错，避免“悄悄渲染出错位的字符”。
        if (raw.length != ATLAS_BYTES) {
            // 用异常终止类加载，让错误在第一时间暴露。
            throw new IllegalStateException("图集数据长度错误：" + raw.length + "，应为 " + ATLAS_BYTES);
        }
        // 蒙版区总字节数，也是字符顺序表的起始偏移。
        int maskBytes = GLYPH_COUNT * CELL_W * CELL_H;
        // 逐字符解析 4×8 蒙版，并累加 alpha 求墨量。
        for (int g = 0; g < GLYPH_COUNT; g++) {
            // 该字符 32 个像素的 alpha 总和，用来算平均值（墨量）。
            int sum = 0;
            // 每个字符占 32 字节，按像素顺序（从上到下、从左到右）排列。
            for (int i = 0; i < CELL_W * CELL_H; i++) {
                // 取出无符号 alpha（Java 的 byte 有符号，必须 & 0xFF）。
                byte v = raw[g * CELL_W * CELL_H + i];
                // 存进蒙版数组，渲染时按字符序号直接取整块蒙版。
                MASKS[g][i] = v;
                // 累加 alpha 用于计算墨量。
                sum += v & 0xFF;
            }
            // 墨量 = 平均 alpha / 255，范围 0~1，与图集生成时的排序依据完全一致。
            COVERAGE[g] = sum / 255.0f / (CELL_W * CELL_H);
        }
        // 解析 95 字节的字符顺序表：这是按墨量升序排好的真实 ASCII 字符。
        for (int g = 0; g < GLYPH_COUNT; g++) {
            // 直接按 ASCII 编码存成 char，导出 TXT 时逐格拼接即可。
            ORDER[g] = (char) (raw[maskBytes + g] & 0xFF);
        }
        // 解析 256 字节亮度查找表：亮度 0~255 直接映射到字符序号，省掉运行时二分搜索。
        for (int i = 0; i < 256; i++) {
            // 表里的值就是字符序号（0~94），& 0xFF 保证无符号。
            LOOKUP[i] = raw[maskBytes + GLYPH_COUNT + i] & 0xFF;
        }
        // 说明：字符格插值采用“浮点比例 + rint 取整”，不预生成定点 alpha 表，
        // 这样才能与 Python 版 np.rint 的结果逐像素对齐（固定点移位会带来 ±1 的舍入差）。
        // 这里预生成的是“除以 255 之后”的浮点比例表，既不损失精度又能省掉每像素一次除法。
        for (int a = 0; a < 256; a++) {
            // 与 Python 的 masks = uint8 / 255.0 完全一致。
            ALPHA_F[a] = a / 255.0f;
        }
    }

    /**
     * 工具类不需要实例，私有化构造器防止误用。
     */
    private XuMouAsciiEngine() {
    }

    /**
     * 版本名，标题栏与“关于”对话框共用，改一处全局生效。
     */
    public static String styleName() {
        // 与原版一致的版本标识，便于对照。
        return "V6 字符视频·Android Java·视频/TXT导出";
    }

    /**
     * 版本说明文字：介绍播放、显示、导出与长视频修复，和原版一一对应。
     */
    public static String styleDetail() {
        // 用换行拼接多段说明，关于对话框里多行显示。
        return "播放：MediaCodec 硬件解码，逐帧转换为彩色字符画，原视频声音同步输出。\n"
                + "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n"
                + "显示：字符图像按原比例最大程度填满画布；列数用滑块调整（10~800），"
                + "字符格固定 4×8 像素，画面比例不变。\n"
                + "导出视频：MediaCodec 硬件编码 H.264（Surface 输入）+ MediaMuxer 封装 MP4，"
                + "并把源视频音轨原样复制进去；支持帧率、列数、质量、背景填充。\n"
                + "导出文本：可把当前画面导出为 TXT 字符画。\n"
                + "长视频修复：按帧计数校验，实际写入帧数 < 期望帧数×0.98 时判定“导出中断”"
                + "并删除半成品；文件名冲突自动追加 _1/_2，绝不覆盖。\n"
                + "作者：徐某。";
    }

    /**
     * 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
     * 公式：rows = round(cols × srcH × cellW / (srcW × cellH))，最少 1 行。
     */
    public static int rowCount(int srcW, int srcH, int columns) {
        // 源尺寸或列数非法时返回 0，调用方据此显示“无图像”，避免除零崩溃。
        if (srcW <= 0 || srcH <= 0 || columns <= 0) {
            // 0 表示“算不出来”，与渲染空结果的约定保持一致。
            return 0;
        }
        // 用 double 计算后四舍五入：Math.round(double) 就是“四舍五入到最近整数”。
        long rows = Math.round(columns * (double) srcH * CELL_W / ((double) srcW * CELL_H));
        // 最少 1 行，避免极小图算出 0 行导致输出空图。
        return (int) Math.max(1L, rows);
    }

    /**
     * 输出位图宽度 = 列数 × 4 像素（字符格宽）。
     */
    public static int outWidth(int columns) {
        // 简单乘法，单独封装便于和 outHeight 成对使用。
        return columns * CELL_W;
    }

    /**
     * 输出位图高度 = 行数 × 8 像素（字符格高）。
     */
    public static int outHeight(int rows) {
        // 简单乘法，单独封装便于阅读。
        return rows * CELL_H;
    }

    /**
     * 把列数夹到 10~800 之间，防止外部传入 0 或超大值拖垮内存。
     */
    public static int clampColumns(int columns) {
        // 先夹下界再夹上界，顺序不影响结果。
        return Math.max(MIN_COLUMNS, Math.min(MAX_COLUMNS, columns));
    }

    /**
     * 把一帧任意尺寸的位图渲染成字符画位图。
     *
     * @param frame   源帧（任意尺寸、任意像素格式，内部会转成 ARGB_8888 取像素）
     * @param columns 字符列数（自动夹到 10~800）
     * @param fill    是否开启“背景颜色填充”（false = 纯黑底只显示彩色笔画）
     * @return 字符画位图（ARGB_8888，尺寸 = columns×4 宽、rows×8 高）；失败返回 null
     */
    public static Bitmap renderFrame(Bitmap frame, int columns, boolean fill) {
        // 空帧直接返回 null，调用方保持界面不变。
        if (frame == null || frame.getWidth() <= 0 || frame.getHeight() <= 0) {
            // null 表示渲染失败。
            return null;
        }
        // 列数夹到合法范围。
        int cols = clampColumns(columns);
        // 按字符格宽高比换算行数。
        int rows = rowCount(frame.getWidth(), frame.getHeight(), cols);
        // 行数为 0 说明源尺寸非法，直接失败。
        if (rows <= 0) {
            // null 表示渲染失败。
            return null;
        }
        // 平滑缩放（双线性）到“一格一像素”的小网格，与 Python 版 Pillow BILINEAR 等价。
        Bitmap small = Bitmap.createScaledBitmap(frame, cols, rows, true);
        // 取出小网格的像素（ARGB 打包）。
        int[] grid = new int[cols * rows];
        // getPixels 一次拷出全部像素，比逐点 getPixel 快得多。
        small.getPixels(grid, 0, cols, 0, 0, cols, rows);
        // 缩放出来的临时位图要回收（它只用于取像素）；如果 createScaledBitmap 因尺寸相同
        // 直接返回了原图引用，则不能回收，否则会把调用方的帧删掉。
        if (small != frame) {
            // 回收临时位图，及时释放 native 内存。
            small.recycle();
        }
        // 走统一的网格渲染，保证预览/静态图/视频导出的颜色逻辑完全一致。
        int[] out = renderGrid(grid, cols, rows, fill);
        // 空结果表示渲染失败。
        if (out == null || out.length == 0) {
            // null 表示渲染失败。
            return null;
        }
        // 把 int[] 包成位图（不复制像素，直接引用该数组）。
        return Bitmap.createBitmap(out, cols * CELL_W, rows * CELL_H, Bitmap.Config.ARGB_8888);
    }

    /**
     * 把“列数×行数”的 ARGB 小网格渲染成字符画像素数组。
     *
     * @param grid ARGB 小网格，长度 = cols×rows
     * @param cols 字符列数
     * @param rows 字符行数
     * @param fill 是否填充背景
     * @return 输出像素数组（ARGB，全部不透明），长度 = cols*4 × rows*8；参数非法返回空数组
     */
    public static int[] renderGrid(int[] grid, int cols, int rows, boolean fill) {
        // 不复用缓冲的版本：内部新建数组，适合一次性渲染（静态图片、自检）。
        return renderGrid(grid, cols, rows, fill, null);
    }

    /**
     * 带缓冲复用的网格渲染（导出长视频时每帧都会调用，必须避免大数组反复分配）。
     *
     * @param reuse 可复用的输出数组；为 null 或长度不足时内部新建
     * @return 输出像素数组（可能就是 reuse 本身）
     */
    public static int[] renderGrid(int[] grid, int cols, int rows, boolean fill, int[] reuse) {
        // 空输入或尺寸非法时返回空数组，调用方用 length 判断即可。
        if (grid == null || cols <= 0 || rows <= 0 || grid.length < cols * rows) {
            // 空数组代替 null，调用方少写判空分支。
            return (reuse != null && reuse.length == 0) ? reuse : new int[0];
        }
        // 输出位图宽度：列数 × 4 像素。
        final int outW = cols * CELL_W;
        // 输出位图高度：行数 × 8 像素。
        final int outH = rows * CELL_H;
        // 输出像素缓冲：长度不够就新建，够就直接复用（导出时每帧省下几 MB 分配）。
        int[] out = (reuse != null && reuse.length >= outW * outH) ? reuse : new int[outW * outH];
        // 网格读取游标（每格 1 个 int），按行优先顺序前进。
        int p = 0;
        // 逐字符行扫描。
        for (int gy = 0; gy < rows; gy++) {
            // 当前字符行在输出位图中的第一行像素下标（行首像素序号）。
            int rowBase = gy * CELL_H * outW;
            // 逐字符列扫描。
            for (int gx = 0; gx < cols; gx++) {
                // 取该格的 ARGB 像素。
                int argb = grid[p];
                // 游标前进到下一格。
                p++;
                // 拆出红色分量（0~255）。
                int r = (argb >> 16) & 0xFF;
                // 拆出绿色分量。
                int g = (argb >> 8) & 0xFF;
                // 拆出蓝色分量。
                int b = argb & 0xFF;
                // 浮点亮度 0~1：与 Qt QColor::luminance() 一致的 Rec.709 加权平均。
                float y = (R_WEIGHT * r + G_WEIGHT * g + B_WEIGHT * b) / 255.0f;
                // 整数亮度：查表用。用 Math.rint（四舍六入五成双）而不是 Math.round，
                // 才能与 Python 版 np.rint 的取整规则完全一致，避免查找表档位差一级。
                int luma255 = (int) Math.rint(R_WEIGHT * r + G_WEIGHT * g + B_WEIGHT * b);
                // 下界裁剪，防止浮点误差算出 -1 造成数组下标越界。
                if (luma255 < 0) {
                    // 亮度不可能小于 0，这里只是防御。
                    luma255 = 0;
                } else if (luma255 > 255) {
                    // 上界裁剪同理，保证查表安全。
                    luma255 = 255;
                }
                // 查表得到该格使用的字符序号（coverage ≤ target 的最后一个字符）。
                int glyph = LOOKUP[luma255];
                // 前景亮度：原版 wantFg = min(1, luma + 0.26)，让笔画比底色更亮、更清楚。
                // 全程 float32 精度，与 numpy 的 float32 运算逐位对应。
                float wantFg = Math.min(1.0f, y + 0.26f);
                // 前景色：保持色相按亮度缩放，结果打包成 0xRRGGBB 的三通道值。
                int fg = scaleColor(r, g, b, y, wantFg);
                // 背景色先按“纯黑”初始化，勾选填充时再覆盖。
                int bg = 0;
                // 勾选“背景颜色填充”：用墨量反解背景亮度，让远看仍是原图颜色。
                if (fill) {
                    // 该字符的墨量（0~1），越大表示笔画越密、能盖住的亮度越多。
                    float cov = COVERAGE[glyph];
                    // 分母 1-cov，做下限保护防除零（cov 理论最大 1）。
                    float denom = 1.0f - cov;
                    // 墨量接近 1 时背景亮度已无意义，用极小值兜底避免 Inf/NaN。
                    if (denom < 1e-6f) {
                        // 极小正数即可，结果会被后面的裁剪吸收。
                        denom = 1e-6f;
                    }
                    // 由“平均亮度 = cov×前景亮度 + (1-cov)×背景亮度”反解背景亮度。
                    float bgY = (y - cov * wantFg) / denom;
                    // 下界裁剪，避免负亮度（负数无法表示颜色）。
                    if (bgY < 0f) {
                        // 亮度不能小于 0。
                        bgY = 0f;
                    } else if (bgY > 1f) {
                        // 亮度不能大于 1，超过会过曝。
                        bgY = 1f;
                    }
                    // 背景色同样保持色相，只是亮度不同。
                    bg = scaleColor(r, g, b, y, bgY);
                }
                // 拆出前景色的三个通道，后面按蒙版插值要用整数运算。
                int fgR = (fg >> 16) & 0xFF;
                // 前景绿通道。
                int fgG = (fg >> 8) & 0xFF;
                // 前景蓝通道。
                int fgB = fg & 0xFF;
                // 拆出背景色的红通道（未勾选填充时是 0）。
                int bgR = (bg >> 16) & 0xFF;
                // 背景绿通道。
                int bgG = (bg >> 8) & 0xFF;
                // 背景蓝通道。
                int bgB = bg & 0xFF;
                // 取出该字符整块 4×8 蒙版，避免内层循环反复访问二维数组。
                byte[] mask = MASKS[glyph];
                // 前景与背景的差值（浮点），在内层循环外算一次即可，
                // 省掉每个像素两次整数减法与类型转换。
                float dr = fgR - bgR;
                // 绿通道差值。
                float dg = fgG - bgG;
                // 蓝通道差值。
                float db = fgB - bgB;
                // 该格左上角像素在输出数组中的序号。
                int cellBase = rowBase + gx * CELL_W;
                // 逐像素行（字符格的 8 行）。
                for (int my = 0; my < CELL_H; my++) {
                    // 该像素行在输出数组中的起始下标。
                    int o = cellBase + my * outW;
                    // 蒙版行偏移：第 my 行第 0 个像素。
                    int mrow = my * CELL_W;
                    // 逐像素列（字符格的 4 列）。
                    for (int mx = 0; mx < CELL_W; mx++) {
                        // 蒙版 alpha 归一化成 0~1 的浮点比例（查表，免除法；与 Python 的 mask/255.0 一致）。
                        float a = ALPHA_F[mask[mrow + mx] & 0xFF];
                        // 红通道：背景色与前景色按 alpha 线性插值，取整方式与 numpy.rint 相同。
                        int rr = clamp255(bgR + dr * a);
                        // 绿通道同样插值。
                        int gg = clamp255(bgG + dg * a);
                        // 蓝通道同样插值。
                        int bb = clamp255(bgB + db * a);
                        // 拼成不透明 ARGB（0xFF 开头）写入输出。
                        out[o] = 0xFF000000 | (rr << 16) | (gg << 8) | bb;
                        // 前进到下一个像素。
                        o++;
                    }
                }
            }
        }
        // 返回不透明 ARGB 像素数组。
        return out;
    }

    /**
     * 把已经是“列×行”的网格转成纯文本字符画（每格一个 ASCII 字符，逐行换行）。
     * 播放帧与导出帧都走这里，避免二次缩放破坏构图。
     */
    public static String textOfGrid(int[] grid, int cols, int rows) {
        // 尺寸校验，避免越界读。
        if (grid == null || cols <= 0 || rows <= 0 || grid.length < cols * rows) {
            // 空串表示无法生成。
            return "";
        }
        // StringBuilder 预估容量：每格 1 字符 + 每行 1 个换行。
        StringBuilder sb = new StringBuilder(cols * rows + rows);
        // 网格读取游标。
        int p = 0;
        // 逐行扫描。
        for (int y = 0; y < rows; y++) {
            // 逐列扫描。
            for (int x = 0; x < cols; x++) {
                // 取该格的 ARGB 像素。
                int argb = grid[p];
                // 游标前进到下一格。
                p++;
                // 拆出红、绿、蓝，算整数亮度（与渲染时用的是同一套公式，保证 TXT 与 PNG 一致）。
                int luma255 = (int) Math.rint(R_WEIGHT * ((argb >> 16) & 0xFF)
                        + G_WEIGHT * ((argb >> 8) & 0xFF)
                        + B_WEIGHT * (argb & 0xFF));
                // 裁剪上下界，保证查找表下标合法。
                if (luma255 < 0) {
                    // 下界保护。
                    luma255 = 0;
                } else if (luma255 > 255) {
                    // 上界保护。
                    luma255 = 255;
                }
                // 查表得到字符序号，再换成真实字符追加。
                sb.append(ORDER[LOOKUP[luma255]]);
            }
            // 每行结束加换行，形成标准文本字符画。
            sb.append('\n');
        }
        // 返回完整文本。
        return sb.toString();
    }

    /**
     * 把位图缩成“列×行”网格并直接生成 TXT（静态图片导出走这条）。
     */
    public static String textOfFrame(Bitmap frame, int columns) {
        // 空帧返回空串，导出时提示失败。
        if (frame == null || frame.getWidth() <= 0 || frame.getHeight() <= 0) {
            // 空串表示没有内容。
            return "";
        }
        // 列数夹到合法范围，保证 TXT 与 PNG 构图一致。
        int cols = clampColumns(columns);
        // 计算字符行数。
        int rows = rowCount(frame.getWidth(), frame.getHeight(), cols);
        // 行数非法直接返回空串。
        if (rows <= 0) {
            // 空串表示失败。
            return "";
        }
        // 平滑缩放到网格尺寸。
        Bitmap small = Bitmap.createScaledBitmap(frame, cols, rows, true);
        // 取出网格像素。
        int[] grid = new int[cols * rows];
        // 一次拷出全部像素。
        small.getPixels(grid, 0, cols, 0, 0, cols, rows);
        // 临时位图要回收（若返回的是原图引用则不能回收）。
        if (small != frame) {
            // 释放临时位图。
            small.recycle();
        }
        // 走统一的网格文本生成。
        return textOfGrid(grid, cols, rows);
    }

    /**
     * 保持色相把颜色缩放到指定亮度：三通道同乘一个系数；若峰值超过 255 再等比压回，
     * 避免某个通道先溢出导致偏色（对应原版 Xyx::scaledColor）。
     */
    private static int scaleColor(int r, int g, int b, float y, float yTarget) {
        // 原始亮度为 0（纯黑）时任何缩放都没有意义，直接返回黑色。
        if (y < 1e-6f) {
            // 黑色在打包格式里就是 0。
            return 0;
        }
        // 缩放系数 = 目标亮度 / 当前亮度，三通道共享，因此色相不变。
        // 全程用 float（与 numpy 的 float32 一致），避免 double 引入额外的舍入差异。
        float s = yTarget / y;
        // 红色缩放结果。
        float fr = r * s;
        // 绿色缩放结果。
        float fg = g * s;
        // 蓝色缩放结果。
        float fb = b * s;
        // 取三通道最大值（两次 Math.max，避免分配数组）。
        float peak = Math.max(fr, Math.max(fg, fb));
        // 峰值超过 255 说明要溢出，必须整体压回，否则会被裁剪成偏色。
        if (peak > 255f) {
            // 压回系数：让最大通道正好等于 255。
            float k = 255f / peak;
            // 红通道一起压。
            fr *= k;
            // 绿通道一起压。
            fg *= k;
            // 蓝通道一起压。
            fb *= k;
        }
        // 打包成 0xRRGGBB，方便用移位拆解。
        // 注意：Python 版这里用的是 np.clip(out,0,255).astype(np.uint8)，即“截断取整”
        // （直接把小数部分丢掉）而不是四舍五入，所以这里必须同样截断，否则每个通道会差 1。
        return (trunc255(fr) << 16) | (trunc255(fg) << 8) | trunc255(fb);
    }

    /**
     * 颜色通道“截断取整”并裁剪到 0~255，与 Python 的 astype(np.uint8) 完全一致。
     */
    private static int trunc255(float v) {
        // 负数（理论上不会出现）按 0 处理，避免强转成负值。
        if (v <= 0f) {
            // 下界。
            return 0;
        }
        // 超过 255 的按 255 处理（等价于 np.clip 的上界）。
        if (v >= 255f) {
            // 上界。
            return 255;
        }
        // 强转 int 就是向零截断，与 numpy 的 uint8 转换行为相同。
        return (int) v;
    }

    /**
     * 浮点通道值四舍六入五成双并裁剪到 0~255（与 Python 的 np.rint 规则一致）。
     */
    private static int clamp255(double v) {
        // Math.rint 就是“四舍六入五成双”，与 numpy.rint 的取整方式完全相同，
        // 这样同一张图在 Java 与 Python 下会得到同一组 8 位颜色值。
        long n = (long) Math.rint(v);
        // 下界裁剪。
        if (n < 0L) {
            // 颜色分量不能为负。
            return 0;
        }
        // 上界裁剪。
        if (n > 255L) {
            // 颜色分量不能超过 255。
            return 255;
        }
        // 转成 int 返回（此处已在 0~255 内，强转安全）。
        return (int) n;
    }

    /**
     * 可复用缓冲的帧渲染器（导出长视频专用）。
     * <p>
     * 为什么需要它：800 列 × 225 行时输出位图是 3200×1800（约 23 MB），
     * 如果每帧都 `new` 一份，24fps 下几秒钟就会把堆撑爆。这里把
     * “缩放用的位图 + 网格数组 + 输出数组 + 输出位图”全部复用，
     * 每帧只做纯计算，内存占用恒定。
     * <p>
     * 线程安全：一个实例只能在一个线程里用（导出线程独占）。
     */
    public static final class FrameRenderer {

        /**
         * 缩放画笔：开启双线性过滤，与 createScaledBitmap(..., true) 等效。
         */
        private final Paint paint = new Paint(Paint.FILTER_BITMAP_FLAG);

        /**
         * 目标矩形（复用，避免每帧分配）。
         */
        private final Rect dstRect = new Rect();

        /**
         * 缩放后的小网格位图（复用）。
         */
        private Bitmap scaled;

        /**
         * 网格像素数组（复用）。
         */
        private int[] gridBuf;

        /**
         * 输出字符画位图（复用）。
         */
        private Bitmap outBitmap;

        /**
         * 输出像素数组（复用）。
         */
        private int[] outBuf;

        /**
         * 当前列数（用于判断是否需要重建缓冲）。
         */
        private int cols;

        /**
         * 当前行数。
         */
        private int rows;

        /**
         * 渲染一帧。
         *
         * @param frame   源帧（解码器提供的复用位图，调用后即可被覆盖）
         * @param columns 字符列数
         * @param fill    是否填充背景
         * @return 字符画位图（复用对象，下一帧会被覆盖，调用方必须立即使用）
         */
        public Bitmap render(Bitmap frame, int columns, boolean fill) {
            // 空帧直接返回 null。
            if (frame == null || frame.getWidth() <= 0 || frame.getHeight() <= 0) {
                // 调用方跳过该帧。
                return null;
            }
            // 列数夹到合法范围。
            int c = clampColumns(columns);
            // 按比例算行数。
            int r = rowCount(frame.getWidth(), frame.getHeight(), c);
            // 行数非法直接失败。
            if (r <= 0) {
                // 无结果。
                return null;
            }
            // 列数/行数变化或首次调用时重建所有缓冲。
            if (scaled == null || c != cols || r != rows) {
                // 释放旧缓冲，避免内存翻倍。
                releaseBuffers();
                // 记录新尺寸。
                cols = c;
                rows = r;
                // 缩放目标位图（小网格，一格一像素）。
                scaled = Bitmap.createBitmap(c, r, Bitmap.Config.ARGB_8888);
                // 网格像素数组。
                gridBuf = new int[c * r];
                // 输出像素数组。
                outBuf = new int[c * CELL_W * r * CELL_H];
                // 输出字符画位图（可写，后面 setPixels 填充）。
                outBitmap = Bitmap.createBitmap(c * CELL_W, r * CELL_H, Bitmap.Config.ARGB_8888);
            }
            // 目标矩形就是整个小网格。
            dstRect.set(0, 0, c, r);
            // 用 Canvas 把源帧平滑缩放画进复用的小位图（不分配新位图）。
            new Canvas(scaled).drawBitmap(frame, null, dstRect, paint);
            // 取出网格像素。
            scaled.getPixels(gridBuf, 0, c, 0, 0, c, r);
            // 渲染成字符画像素（复用数组）。
            int[] out = renderGrid(gridBuf, c, r, fill, outBuf);
            // 渲染失败返回 null。
            if (out.length == 0) {
                // 无结果。
                return null;
            }
            // 记下输出数组引用（renderGrid 可能因为长度不足新建数组）。
            outBuf = out;
            // 把像素写进复用位图。
            outBitmap.setPixels(outBuf, 0, c * CELL_W, 0, 0, c * CELL_W, r * CELL_H);
            // 返回渲染结果。
            return outBitmap;
        }

        /**
         * 当前字符行数（导出时用于日志/状态显示）。
         */
        public int getRows() {
            // 直接返回。
            return rows;
        }

        /**
         * 释放全部缓冲（导出结束或异常时调用）。
         */
        public void releaseBuffers() {
            // 缩放位图。
            if (scaled != null && !scaled.isRecycled()) {
                // 回收。
                scaled.recycle();
            }
            // 置空。
            scaled = null;
            // 输出位图。
            if (outBitmap != null && !outBitmap.isRecycled()) {
                // 回收。
                outBitmap.recycle();
            }
            // 置空。
            outBitmap = null;
            // 数组交给 GC。
            gridBuf = null;
            // 输出数组交给 GC。
            outBuf = null;
            // 尺寸清零，下次调用会重建。
            cols = 0;
            // 行数清零。
            rows = 0;
        }
    }
}
