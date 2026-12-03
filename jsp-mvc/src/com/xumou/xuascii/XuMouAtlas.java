package com.xumou.xuascii;

import java.util.Base64;

/**
 * 徐某 ASCII 图集解码器（Java 版）。
 *
 * <p>职责：把 {@link AtlasData#BASE64} 里的 3391 字节 blob 一次性解码成渲染引擎要用的
 * 三个结构：字符蒙版、字符顺序、亮度查找表。为什么要单独一个类：图集是“预览 / 导出 PNG /
 * 导出 TXT / 导出视频 / 前端 Canvas”五条路径的共同基准，任何一处解码出错都会导致
 * 跨语言渲染不一致，所以把解码集中到唯一入口，并在构造时做完整性校验。</p>
 *
 * <p>知识点：Base64 是一种把二进制数据编码成 64 个可打印字符的编码方式，用在这里是因为
 * Java 源码里不能直接写二进制字面量。blob 的布局见 {@link AtlasData} 的类注释。</p>
 *
 * <p>署名：徐某。</p>
 */
public final class XuMouAtlas {

    /**
     * 可打印 ASCII 字符个数：32(空格)~126(~) 共 95 个，与 Python 版 GLYPH_COUNT 一致。
     */
    public static final int GLYPH_COUNT = 95;
    /**
     * 单个字符格的宽（像素），与原版 task6_3 完全一致。
     */
    public static final int CELL_W = 4;
    /**
     * 单个字符格的高（像素），4×8 是等宽字体常用的比例。
     */
    public static final int CELL_H = 8;
    /**
     * 一个字符蒙版的像素数：4×8=32 字节。
     */
    public static final int CELL_PIXELS = CELL_W * CELL_H;
    /**
     * 蒙版区总字节数：95×32=3040，后面紧接 95 字节字符顺序和 256 字节查找表。
     */
    public static final int MASK_BYTES = GLYPH_COUNT * CELL_PIXELS;

    /**
     * 单例：图集只解码一次，所有线程共享同一份只读数组（无锁安全）。
     */
    private static final XuMouAtlas INSTANCE = new XuMouAtlas();

    /**
     * 95 个字符的蒙版，取值 0~1 的浮点不透明度；下标 [字符序号][格内像素 y*4+x]。
     */
    private final float[][] masks;
    /**
     * 排序后的字符顺序，长度 95，例如第 0 个是最“淡”的空格。
     */
    private final char[] order;
    /**
     * 亮度查找表，长度 256，lookup[亮度] = 字符序号。
     */
    private final int[] lookup;
    /**
     * 每个字符的墨量覆盖率（0~1），等于 32 个蒙版像素的平均值，用于反推背景色。
     */
    private final float[] coverage;

    /**
     * 私有构造：单例模式，避免外部重复解码与状态不一致。
     */
    private XuMouAtlas() {
        // 1) 解码 base64 文本成原始字节；getDecoder() 是标准解码器（非 MIME 宽松模式）。
        byte[] blob = Base64.getDecoder().decode(AtlasData.BASE64);
        // 2) 长度校验：任何偏差都说明图集被改坏，直接抛错比静默渲染出错图更安全。
        int need = MASK_BYTES + GLYPH_COUNT + 256;
        if (blob.length != need) {
            // Error（而不是 Exception）表示“程序自身数据损坏”，无法在运行期恢复。
            throw new IllegalStateException("图集长度异常：期望 " + need + " 字节，实际 " + blob.length);
        }
        // 3) 先分配三个容器，后面逐字节填充。
        this.masks = new float[GLYPH_COUNT][CELL_PIXELS];
        this.order = new char[GLYPH_COUNT];
        this.lookup = new int[256];
        this.coverage = new float[GLYPH_COUNT];
        // 4) 解蒙版：前 3040 字节，每字节是 0~255 的 alpha，除以 255 变成 0~1 浮点。
        for (int g = 0; g < GLYPH_COUNT; g++) {
            // base 是第 g 个字符蒙版在 blob 中的起始偏移。
            int base = g * CELL_PIXELS;
            // sum 累计该字符所有像素的 alpha，用于算 coverage（墨量）。
            float sum = 0f;
            for (int p = 0; p < CELL_PIXELS; p++) {
                // & 0xFF：Java 的 byte 是有符号的，必须先转成 0~255 的无符号整数。
                int v = blob[base + p] & 0xFF;
                // 归一化后存入二维数组，后续插值直接用，省掉每帧的除法。
                masks[g][p] = v / 255f;
                // 同步累加，循环结束后求平均即得覆盖率。
                sum += v / 255f;
            }
            // 平均值 = 总墨量 / 像素数；与原生成图集时的排序依据完全一致。
            coverage[g] = sum / CELL_PIXELS;
        }
        // 5) 解字符顺序：中间 95 字节，每个字节就是一个 ASCII 码。
        for (int i = 0; i < GLYPH_COUNT; i++) {
            // (char) 强转把 0~255 的整数当作码位，得到 ' '、'.'、'#' 等字符。
            order[i] = (char) (blob[MASK_BYTES + i] & 0xFF);
        }
        // 6) 解查找表：最后 256 字节，下标是亮度，值是字符序号（0~94）。
        for (int i = 0; i < 256; i++) {
            // 与蒙版同理，先做无符号转换再保存为 int。
            lookup[i] = blob[MASK_BYTES + GLYPH_COUNT + i] & 0xFF;
        }
    }

    /**
     * 取全局唯一实例；调用方不需要关心初始化时机（类加载时已完成）。
     */
    public static XuMouAtlas get() {
        // 直接返回静态常量，零开销。
        return INSTANCE;
    }

    /**
     * 取第 g 个字符的 32 像素蒙版（0~1 浮点），供渲染内层循环使用，避免重复查表。
     */
    public float[] mask(int g) {
        // 不做越界判断：内部调用者总是用 lookup 出来的合法序号，属于内部契约。
        return masks[g];
    }

    /**
     * 取排序后的字符数组，TXT 导出时按序号取字符。
     */
    public char[] order() {
        // 返回引用而非拷贝，因为本类是不可变的只读数据源（数组从未被写入）。
        return order;
    }

    /**
     * 按 0~255 整数亮度取字符序号，等价于 Python 版 _LOOKUP[index]。
     */
    public int lookupIndex(int luma255) {
        // 防御性裁剪，避免浮点误差把下标算到 256。
        int i = luma255 < 0 ? 0 : (luma255 > 255 ? 255 : luma255);
        // 查表得到字符序号。
        return lookup[i];
    }

    /**
     * 取第 g 个字符的覆盖率（墨量），背景色反解时使用。
     */
    public float coverage(int g) {
        // 同样只读访问，无拷贝开销。
        return coverage[g];
    }

    /**
     * 取第 g 个字符本身，供调试/自检输出使用。
     */
    public char glyph(int g) {
        // 顺序表是“按墨量升序”，第 g 个就是查找表里序号 g 对应的字符。
        return order[g];
    }

    /**
     * 整张图的字符顺序串，用于“关于/自检”页面展示图集的 95 个字符。
     */
    public String orderString() {
        // String 构造器会复制内容，安全且方便前端展示。
        return new String(order);
    }
}
