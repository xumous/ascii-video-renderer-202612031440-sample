package xu.web;

import java.util.Base64;

/**
 * 徐某 ASCII 字符画渲染引擎（Java EE 网页版，服务端渲染）。
 * <p>
 * 与 Python 版 xu_ascii.py / Java Swing 版逐像素一致，原因是三处都用同一份图集数据
 * （shared/atlas_base64.txt）和同一套公式：
 * 1. 亮度：Rec.709，Y = 0.2126R + 0.7152G + 0.0722B，与原版 QColor::luminance 相同；
 * 2. 查表：整数亮度 0~255 直接查 LOOKUP 得到字符序号（coverage ≤ target 的最后一个字符）；
 * 3. 前景亮度：wantFg = min(1, luma + 0.26)，让笔画比底色亮一点；
 * 4. 背景亮度：勾选填充时由 “平均亮度 = 墨量×前景 + (1-墨量)×背景” 反解；
 * 5. 每个 4×8 字符格用 alpha 蒙版在背景→前景之间线性插值，输出不透明 RGB。
 * <p>
 * 线程安全：所有方法都是无状态静态方法，图集在类加载时初始化一次；
 * 多个 HTTP 请求、播放会话线程、导出线程可以同时调用。
 */
public final class XuMouAsciiEngine {

    /**
     * 字符格宽度（像素），与原版固定值一致。
     */
    public static final int CELL_W = 4;
    /**
     * 字符格高度（像素），与原版固定值一致。
     */
    public static final int CELL_H = 8;
    /**
     * 列数下限（界面滑块最小 10 列）。
     */
    public static final int MIN_COLUMNS = 10;
    /**
     * 列数上限（界面滑块最大 800 列）。
     */
    public static final int MAX_COLUMNS = 800;
    /**
     * 可打印 ASCII 字符个数：32~126 共 95 个。
     */
    public static final int GLYPH_COUNT = 95;
    /**
     * 图集总字节数：95×32 蒙版 + 95 字符顺序 + 256 查找表 = 3391，用于校验完整性。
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
     * alpha 查表：把 0~255 放大成 0~256，配合 >>8 做整数插值，比浮点快很多。
     */
    private static final int[] ALPHA = new int[256];

    /**
     * Rec.709 红通道权重。
     */
    private static final float R_WEIGHT = 0.2126f;
    /**
     * Rec.709 绿通道权重（人眼最敏感）。
     */
    private static final float G_WEIGHT = 0.7152f;
    /**
     * Rec.709 蓝通道权重。
     */
    private static final float B_WEIGHT = 0.0722f;

    // 静态初始化：解码图集、填充蒙版/字符表/查找表/墨量/alpha 表，全局只执行一次。
    static {
        // 把 base64 文本还原成 3391 字节原始图集（与所有语言版本同一份数据）。
        byte[] raw = Base64.getDecoder().decode(AtlasData.BASE64);
        // 长度不符说明数据被改动过，直接抛错，避免“悄悄渲染错图”。
        if (raw.length != ATLAS_BYTES) {
            // 用异常终止类加载，让问题第一时间暴露。
            throw new IllegalStateException("图集数据长度错误：" + raw.length + "，应为 " + ATLAS_BYTES);
        }
        // 蒙版区之后的偏移：95×32 字节。
        int maskBytes = GLYPH_COUNT * CELL_W * CELL_H;
        // 逐字符解析蒙版并累计 alpha 求墨量。
        for (int g = 0; g < GLYPH_COUNT; g++) {
            // 该字符 32 个像素的 alpha 总和。
            int sum = 0;
            // 每个字符占 32 字节，按像素顺序从上到下、从左到右。
            for (int i = 0; i < CELL_W * CELL_H; i++) {
                // 取无符号 alpha（Java 的 byte 有符号，必须 & 0xFF）。
                byte v = raw[g * CELL_W * CELL_H + i];
                // 存进蒙版，渲染时按字符序号整块取用。
                MASKS[g][i] = v;
                // 累加用于算墨量。
                sum += v & 0xFF;
            }
            // 墨量 = 平均 alpha / 255，范围 0~1，与图集生成时的排序依据一致。
            COVERAGE[g] = sum / 255.0f / (CELL_W * CELL_H);
        }
        // 解析 95 字节字符顺序表（按墨量升序的真实 ASCII 字符）。
        for (int g = 0; g < GLYPH_COUNT; g++) {
            // 直接按 ASCII 编码转 char，导出 TXT 时逐格拼接。
            ORDER[g] = (char) (raw[maskBytes + g] & 0xFF);
        }
        // 解析 256 字节亮度查找表：亮度 0~255 → 字符序号。
        for (int i = 0; i < 256; i++) {
            // & 0xFF 保证下标在 0~94，数据损坏也不会越界。
            LOOKUP[i] = raw[maskBytes + GLYPH_COUNT + i] & 0xFF;
        }
        // 预生成 alpha 放大表：a=0→0、a=255→256，配合 >>8 得到 0~1 的定点比例。
        for (int a = 0; a < 256; a++) {
            // +127 是四舍五入补偿，保证 255 精确得到 256（即 1.0）。
            ALPHA[a] = (a * 256 + 127) / 255;
        }
    }

    /**
     * 工具类不需要实例，私有化构造器防止误用。
     */
    private XuMouAsciiEngine() {
    }

    /**
     * 版本名，页面标题与“关于”区域共用，改一处全局生效。
     */
    public static String styleName() {
        // 标注技术栈，便于和其它 22 个版本区分。
        return "V6 字符视频·Java EE Servlet·视频/TXT导出";
    }

    /**
     * 版本说明文字，与原版 task6_3 的“关于”内容一一对应。
     */
    public static String styleDetail() {
        // 用换行拼接多段说明，前端用 white-space:pre-line 展示。
        return "播放：服务端内置 ffmpeg 解码，逐帧转换为彩色字符画，浏览器 Canvas 逐格绘制；原视频声音由浏览器播放。\n"
                + "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n"
                + "显示：字符图像按原比例最大程度填满画布；列数滑块调整（10~800），"
                + "字符格固定 4×8 像素，画面比例不变。\n"
                + "导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，"
                + "不可用时回退 libx264 / libx265；支持编码格式、封装格式、帧率、列数、质量、音频、背景填充。\n"
                + "导出文本：可把当前画面导出为 TXT 字符画。\n"
                + "长视频修复：音频补静音（apad）后再 -shortest，按视频帧数收尾；"
                + "帧数/时长双重校验，残缺文件绝不会报告“已完成”，也不会覆盖同名文件。";
    }

    /**
     * 使用默认字符格 4×8 计算行数的便捷重载。
     */
    public static int rowCount(int srcW, int srcH, int columns) {
        // 转发到完整签名，保持只有一份公式。
        return rowCount(srcW, srcH, columns, CELL_W, CELL_H);
    }

    /**
     * 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
     * 公式：rows = round(cols × srcH × cellW / (srcW × cellH))，最少 1 行。
     */
    public static int rowCount(int srcW, int srcH, int columns, int cellW, int cellH) {
        // 源尺寸或列数非法时返回 0，调用方据此显示“无图像”，避免除零崩溃。
        if (srcW <= 0 || srcH <= 0 || columns <= 0) {
            // 0 表示算不出来。
            return 0;
        }
        // 字符格至少 1 像素，防止外部传 0 造成除零。
        int cw = Math.max(1, cellW);
        // 高度同理做下限保护。
        int ch = Math.max(1, cellH);
        // 用 double 计算后四舍五入（Math.round 是四舍五入到最近整数）。
        long rows = Math.round(columns * (double) srcH * cw / ((double) srcW * ch));
        // 最少 1 行，避免极小图算出 0 行导致空图。
        return (int) Math.max(1L, rows);
    }

    /**
     * 把“列数×行数”的 RGB 小网格渲染成字符画位图（高 rows×8、宽 columns×4，RGB24 字节流）。
     * <p>
     * 导出视频时 ffmpeg 已经把帧缩放到该网格，直接渲染可省一次缩放，也保证与预览一致。
     *
     * @return RGB24 字节数组，长度 = columns×4 × rows×8 × 3；参数非法时返回长度 0 的数组
     */
    public static byte[] renderGrid(byte[] grid, int columns, int rows, boolean fillBackground) {
        // 空输入或尺寸非法时返回空数组，调用方保持界面/画面不变。
        if (grid == null || columns <= 0 || rows <= 0) {
            // 空数组代替 null，调用方用 length 判断即可。
            return new byte[0];
        }
        // 网格字节数必须够，否则上游算错尺寸，直接返回空，绝不越界读。
        if (grid.length < columns * rows * 3) {
            // 统一用空数组表达“渲染失败”。
            return new byte[0];
        }
        // 输出位图宽度：列数 × 4 像素。
        final int outW = columns * CELL_W;
        // 输出位图高度：行数 × 8 像素。
        final int outH = rows * CELL_H;
        // 输出缓冲：RGB24 三通道交织，可直接写进 ffmpeg 编码管道。
        byte[] out = new byte[outW * outH * 3];
        // 网格读取游标（每格 3 字节），行优先前进。
        int p = 0;
        // 逐字符行扫描。
        for (int gy = 0; gy < rows; gy++) {
            // 当前字符行在输出位图中的首像素序号。
            int rowBase = gy * CELL_H * outW;
            // 逐字符列扫描。
            for (int gx = 0; gx < columns; gx++) {
                // 该格红色分量（无符号）。
                int r = grid[p] & 0xFF;
                // 绿色分量。
                int g = grid[p + 1] & 0xFF;
                // 蓝色分量。
                int b = grid[p + 2] & 0xFF;
                // 跳过三字节，指向下一格。
                p += 3;
                // 浮点亮度 0~1：Rec.709 加权平均。
                float y = (R_WEIGHT * r + G_WEIGHT * g + B_WEIGHT * b) / 255.0f;
                // 整数亮度：查表用，四舍五入后裁剪到 0~255。
                int luma255 = Math.round(R_WEIGHT * r + G_WEIGHT * g + B_WEIGHT * b);
                // 下界裁剪，防止浮点误差算出 -1 造成数组越界。
                if (luma255 < 0) {
                    // 亮度不可能小于 0。
                    luma255 = 0;
                } else if (luma255 > 255) {
                    // 上界裁剪，保证查表安全。
                    luma255 = 255;
                }
                // 查表得到该格字符序号。
                int glyph = LOOKUP[luma255];
                // 前景亮度：wantFg = min(1, luma + 0.26)。
                float wantFg = Math.min(1.0f, y + 0.26f);
                // 前景色：保持色相按亮度缩放，打包成 0xRRGGBB。
                int fg = scaleColor(r, g, b, y, wantFg);
                // 背景色默认纯黑，勾选填充时再覆盖。
                int bg = 0;
                // 勾选“背景颜色填充”：用墨量反解背景亮度。
                if (fillBackground) {
                    // 该字符的墨量（0~1）。
                    float cov = COVERAGE[glyph];
                    // 分母 1-cov，做下限保护防除零。
                    float denom = 1.0f - cov;
                    // 墨量接近 1 时背景亮度已无意义，用极小值兜底。
                    if (denom < 1e-6f) {
                        // 极小正数即可，结果会被后续裁剪吸收。
                        denom = 1e-6f;
                    }
                    // 由平均亮度公式反解背景亮度。
                    float bgY = (y - cov * wantFg) / denom;
                    // 下界裁剪，负亮度无法表示。
                    if (bgY < 0f) {
                        // 亮度不能小于 0。
                        bgY = 0f;
                    } else if (bgY > 1f) {
                        // 亮度不能大于 1，超过会过曝。
                        bgY = 1f;
                    }
                    // 背景色同样保持色相。
                    bg = scaleColor(r, g, b, y, bgY);
                }
                // 拆出前景色三通道，后面按蒙版做整数插值。
                int fgR = (fg >> 16) & 0xFF;
                // 前景绿通道。
                int fgG = (fg >> 8) & 0xFF;
                // 前景蓝通道。
                int fgB = fg & 0xFF;
                // 背景红通道（未勾选填充时为 0）。
                int bgR = (bg >> 16) & 0xFF;
                // 背景绿通道。
                int bgG = (bg >> 8) & 0xFF;
                // 背景蓝通道。
                int bgB = bg & 0xFF;
                // 取出该字符整块 4×8 蒙版，避免内层循环反复访问二维数组。
                byte[] mask = MASKS[glyph];
                // 该格左上角像素在输出位图中的序号（不含通道偏移）。
                int cellBase = rowBase + gx * CELL_W;
                // 逐像素行（字符格的 8 行）。
                for (int my = 0; my < CELL_H; my++) {
                    // 该像素行起始字节下标（×3 是通道数）。
                    int o = (cellBase + my * outW) * 3;
                    // 蒙版行偏移：第 my 行第 0 个像素。
                    int mrow = my * CELL_W;
                    // 逐像素列（字符格的 4 列）。
                    for (int mx = 0; mx < CELL_W; mx++) {
                        // alpha 放大成 0~256 的定点比例，>>8 即 0~1。
                        int a = ALPHA[mask[mrow + mx] & 0xFF];
                        // 红通道：背景与前景按 alpha 线性插值（>>8 是除以 256）。
                        out[o] = (byte) (bgR + (((fgR - bgR) * a) >> 8));
                        // 绿通道同样插值。
                        out[o + 1] = (byte) (bgG + (((fgG - bgG) * a) >> 8));
                        // 蓝通道同样插值。
                        out[o + 2] = (byte) (bgB + (((fgB - bgB) * a) >> 8));
                        // 前进 3 字节到下一像素。
                        o += 3;
                    }
                }
            }
        }
        // 返回不透明 RGB 位图字节流。
        return out;
    }

    /**
     * 保持色相把颜色缩放到指定亮度：三通道同乘一个系数；峰值超 255 再等比压回，
     * 避免某个通道先溢出造成偏色（对应原版 Xyx::scaledColor）。
     */
    private static int scaleColor(int r, int g, int b, float y, float yTarget) {
        // 原始亮度为 0（纯黑）时任何缩放都没意义，直接返回黑色。
        if (y < 1e-6f) {
            // 黑色打包值就是 0。
            return 0;
        }
        // 缩放系数 = 目标亮度 / 当前亮度，三通道共享，色相不变。
        float s = yTarget / y;
        // 红色缩放结果。
        float fr = r * s;
        // 绿色缩放结果。
        float fg = g * s;
        // 蓝色缩放结果。
        float fb = b * s;
        // 取三通道最大值（两次 Math.max，不分配数组）。
        float peak = Math.max(fr, Math.max(fg, fb));
        // 峰值超过 255 必须整体压回，否则会被裁剪成偏色。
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
        return (clamp255(fr) << 16) | (clamp255(fg) << 8) | clamp255(fb);
    }

    /**
     * 浮点通道值四舍五入并裁剪到 0~255。
     */
    private static int clamp255(float v) {
        // 四舍五入到最近整数。
        long n = Math.round(v);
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
        // 已在 0~255 内，强转安全。
        return (int) n;
    }

    /**
     * 把任意尺寸的 RGB 帧渲染成字符画（静态图片预览、单帧截图走这条路径）。
     *
     * @param rgb            源图 RGB24 字节流（长度 = w×h×3）
     * @param w              源图宽
     * @param h              源图高
     * @param columns        字符列数（10~800）
     * @param cellW          字符格宽
     * @param cellH          字符格高
     * @param fillBackground 是否做背景颜色填充
     * @return 字符画 RGB24 字节流；参数非法时返回长度 0 的数组
     */
    public static byte[] renderImage(byte[] rgb, int w, int h, int columns,
                                     int cellW, int cellH, boolean fillBackground) {
        // 空图直接返回空结果，调用方据此提示“无法读取图片”。
        if (rgb == null || w <= 0 || h <= 0 || rgb.length < w * h * 3) {
            // 用空数组表达失败。
            return new byte[0];
        }
        // 列数限制在合法范围，防止 0 列或超大列把内存吃光。
        int cols = Math.max(MIN_COLUMNS, Math.min(MAX_COLUMNS, columns));
        // 按字符格宽高比换算行数。
        int rows = rowCount(w, h, cols, cellW, cellH);
        // 行数为 0 说明源尺寸非法。
        if (rows <= 0) {
            // 空数组表示渲染失败。
            return new byte[0];
        }
        // 先把原图重采样成“一格一像素”的小网格（三角滤波，缩小时等效面积平均）。
        byte[] grid = resample(rgb, w, h, cols, rows);
        // 再复用网格渲染，保证静态图与视频帧颜色逻辑完全一致。
        return renderGrid(grid, cols, rows, fillBackground);
    }

    /**
     * 把已经是“列×行”的网格直接转成 TXT；播放帧与导出帧都用它，避免二次缩放破坏比例。
     */
    public static String textOfGrid(byte[] grid, int columns, int rows) {
        // 尺寸校验，避免越界读。
        if (grid == null || columns <= 0 || rows <= 0 || grid.length < columns * rows * 3) {
            // 空串表示无法生成。
            return "";
        }
        // 用 StringBuilder 逐行拼接，比字符串相加快得多（300 列一帧几万字符）。
        StringBuilder sb = new StringBuilder(columns * rows + rows);
        // 网格读取游标。
        int p = 0;
        // 逐行扫描。
        for (int y = 0; y < rows; y++) {
            // 逐列扫描。
            for (int x = 0; x < columns; x++) {
                // 该格红通道。
                int r = grid[p] & 0xFF;
                // 绿通道。
                int g = grid[p + 1] & 0xFF;
                // 蓝通道。
                int b = grid[p + 2] & 0xFF;
                // 前进到下一格。
                p += 3;
                // 整数亮度（查表下标）。
                int luma255 = Math.round(R_WEIGHT * r + G_WEIGHT * g + B_WEIGHT * b);
                // 下界裁剪。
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

    // ------------------------------------------------------------------
    // 重采样：把原帧缩到“列数×行数”的小网格，每格一个像素。
    // 采用“三角滤波 + 支撑随缩放比扩大”的可分离卷积，缩小时等效面积平均，
    // 效果与 Pillow BILINEAR / Qt SmoothTransformation 基本一致。
    // ------------------------------------------------------------------

    /**
     * 可分离重采样：先横向、再纵向，把 sw×sh 的 RGB24 缩成 dw×dh。
     */
    private static byte[] resample(byte[] src, int sw, int sh, int dw, int dh) {
        // 尺寸没变化时直接复制，省掉两次卷积。
        if (sw == dw && sh == dh) {
            // 复制一份，避免调用方误改原数组。
            return src.clone();
        }
        // 横向权重表：每个目标列对应一组“源列下标 + 定点权重”。
        int[][] xTaps = buildTaps(sw, dw);
        // 纵向权重表：每个目标行对应一组“源行下标 + 定点权重”。
        int[][] yTaps = buildTaps(sh, dh);
        // 中间缓冲：宽度已缩好、高度仍为原高。
        byte[] tmp = new byte[dw * sh * 3];
        // 逐源行做横向卷积。
        for (int y = 0; y < sh; y++) {
            // 该源行起始字节下标。
            int srcRow = y * sw * 3;
            // 中间缓冲对应行的起始下标。
            int dstRow = y * dw * 3;
            // 逐目标列。
            for (int x = 0; x < dw; x++) {
                // 该目标列的抽头表：第 0 项是起始源下标，后面是权重。
                int[] tap = xTaps[x];
                // 起始源列。
                int lo = tap[0];
                // 红通道累加器（12 位定点）。
                int sumR = 0;
                // 绿通道累加器。
                int sumG = 0;
                // 蓝通道累加器。
                int sumB = 0;
                // 遍历所有抽头。
                for (int k = 1; k < tap.length; k++) {
                    // 抽头对应源像素的字节下标。
                    int idx = srcRow + (lo + k - 1) * 3;
                    // 抽头权重（已归一化到 4096）。
                    int wgt = tap[k];
                    // 红通道加权累加。
                    sumR += (src[idx] & 0xFF) * wgt;
                    // 绿通道加权累加。
                    sumG += (src[idx + 1] & 0xFF) * wgt;
                    // 蓝通道加权累加。
                    sumB += (src[idx + 2] & 0xFF) * wgt;
                }
                // 中间缓冲写入位置。
                int o = dstRow + x * 3;
                // 右移 12 位并加 2048 做四舍五入。
                tmp[o] = (byte) ((sumR + 2048) >> 12);
                // 绿通道同理。
                tmp[o + 1] = (byte) ((sumG + 2048) >> 12);
                // 蓝通道同理。
                tmp[o + 2] = (byte) ((sumB + 2048) >> 12);
            }
        }
        // 最终输出缓冲：目标尺寸。
        byte[] out = new byte[dw * dh * 3];
        // 逐目标行做纵向卷积。
        for (int y = 0; y < dh; y++) {
            // 该目标行的抽头表。
            int[] tap = yTaps[y];
            // 起始源行（相对中间缓冲）。
            int lo = tap[0];
            // 逐目标列。
            for (int x = 0; x < dw; x++) {
                // 红通道累加器。
                int sumR = 0;
                // 绿通道累加器。
                int sumG = 0;
                // 蓝通道累加器。
                int sumB = 0;
                // 遍历所有纵向抽头。
                for (int k = 1; k < tap.length; k++) {
                    // 中间缓冲里对应像素的下标（行优先）。
                    int idx = ((lo + k - 1) * dw + x) * 3;
                    // 抽头权重。
                    int wgt = tap[k];
                    // 红通道加权累加。
                    sumR += (tmp[idx] & 0xFF) * wgt;
                    // 绿通道加权累加。
                    sumG += (tmp[idx + 1] & 0xFF) * wgt;
                    // 蓝通道加权累加。
                    sumB += (tmp[idx + 2] & 0xFF) * wgt;
                }
                // 输出位置。
                int o = (y * dw + x) * 3;
                // 红通道收尾（右移 12 + 四舍五入）。
                out[o] = (byte) ((sumR + 2048) >> 12);
                // 绿通道收尾。
                out[o + 1] = (byte) ((sumG + 2048) >> 12);
                // 蓝通道收尾。
                out[o + 2] = (byte) ((sumB + 2048) >> 12);
            }
        }
        // 返回缩好的网格。
        return out;
    }

    /**
     * 预计算一维抽头表：返回 int[dstLen][]，每个元素是 [起始源下标, 权重1, 权重2, …]，
     * 权重为归一化后的 12 位定点数（总和约 4096）。
     */
    private static int[][] buildTaps(int srcLen, int dstLen) {
        // 缩放比：>1 表示缩小，<1 表示放大。
        double scale = (double) srcLen / dstLen;
        // 三角滤波半径：放大时 1（双线性），缩小时随比例扩大，等效面积平均。
        double radius = Math.max(1.0, scale);
        // 结果数组：每个目标位置一组抽头。
        int[][] taps = new int[dstLen][];
        // 逐目标位置计算。
        for (int i = 0; i < dstLen; i++) {
            // 目标像素中心映射回源坐标（像素中心对齐，避免整体偏移半像素）。
            double center = (i + 0.5) * scale - 0.5;
            // 参与计算的源下标下界。
            int lo = (int) Math.floor(center - radius);
            // 参与计算的源下标上界。
            int hi = (int) Math.ceil(center + radius);
            // 裁剪到合法范围，避免越界。
            if (lo < 0) {
                // 左边界裁剪。
                lo = 0;
            }
            // 右边界裁剪。
            if (hi > srcLen - 1) {
                // 不能超过最后一个样本。
                hi = srcLen - 1;
            }
            // 抽头个数。
            int n = hi - lo + 1;
            // 临时权重（浮点），归一化后再转定点。
            double[] w = new double[n];
            // 权重总和，边界处抽头变少必须重新归一化。
            double sum = 0.0;
            // 逐抽头算三角权重：1 - 距离/半径。
            for (int j = 0; j < n; j++) {
                // 抽头到目标中心的距离。
                double d = Math.abs((lo + j) - center);
                // 三角核，负值截断为 0。
                double v = Math.max(0.0, 1.0 - d / radius);
                // 记录权重。
                w[j] = v;
                // 累加总和。
                sum += v;
            }
            // 结果：第 0 项放起始下标，后面放定点权重。
            int[] out = new int[n + 1];
            // 起始源下标。
            out[0] = lo;
            // 逐抽头归一化并转 12 位定点。
            for (int j = 0; j < n; j++) {
                // 总和为 0（极端参数）时把全部权重给第一个抽头，保证亮度不塌陷。
                out[j + 1] = (sum <= 0.0) ? (j == 0 ? 4096 : 0)
                        : (int) Math.round(w[j] * 4096.0 / sum);
            }
            // 存进表里。
            taps[i] = out;
        }
        // 返回完整抽头表。
        return taps;
    }
}
