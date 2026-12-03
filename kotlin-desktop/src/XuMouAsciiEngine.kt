package xumou.ascii

import java.awt.Graphics2D
import java.awt.image.BufferedImage
import java.awt.image.DataBufferInt
import java.io.File
import java.nio.file.Files
import java.nio.file.Path
import java.util.Base64
import java.util.Locale
import javax.imageio.ImageIO

/**
 * 徐某 ASCII 字符画渲染引擎（Kotlin/JVM 版）。
 *
 * 知识点与设计动机：
 *   1. 图集（atlas）：95 个可打印 ASCII（32~126）等宽粗体字符，每个字符预先栅格化成 4×8 的
 *      8 位 alpha 蒙版，共 95×32 = 3040 字节；随后是 95 字节的字符顺序表、256 字节的亮度查找表。
 *      这份数据与 Qt / Python / Java / C# 等所有版本逐字节相同（shared/atlas_base64.txt），
 *      因此各平台渲染出的字符画在视觉上完全一致。
 *   2. 亮度（luma）：原版用的是 Qt 的 QColor::luminance()，即 Rec.709 权重
 *      Y = 0.2126R + 0.7152G + 0.0722B，这里照抄同一公式。
 *   3. 墨量（coverage）：蒙版里 alpha 的平均值（0~1），表示“这个字符有多少墨水”。
 *      查表时按 coverage 升序排列，所以“越亮的地方用越浓的字符”。
 *   4. 颜色：前景色把原色按目标亮度等比缩放（保持色相），背景色由“平均亮度 = 墨量×前景 +
 *      (1-墨量)×背景”反解，从而让 4×8 的字符格在远处看依然保持原图色调。
 *
 * 为什么用 object：本类全部是无状态工具函数（图集在类加载时初始化一次），
 * Kotlin 的 object 正好等价于“静态工具类 + 单例”，播放线程、导出线程、界面线程可以同时调用。
 */
object XuMouAsciiEngine {

    /** 字符格宽度（像素），与原版固定值一致。 */
    const val CELL_W: Int = 4

    /** 字符格高度（像素），与原版固定值一致。 */
    const val CELL_H: Int = 8

    /** 列数下限（滑块最小 10 列）。 */
    const val MIN_COLUMNS: Int = 10

    /** 列数上限（滑块最大 800 列）。 */
    const val MAX_COLUMNS: Int = 800

    /** 可打印 ASCII 字符个数：32~126 共 95 个。 */
    const val GLYPH_COUNT: Int = 95

    /** 图集总字节数：95×32 蒙版 + 95 字符顺序 + 256 查找表 = 3391，用于校验数据完整性。 */
    private const val ATLAS_BYTES: Int = GLYPH_COUNT * CELL_W * CELL_H + GLYPH_COUNT + 256

    /** 每个字符的 4×8 alpha 蒙版（0~255），下标 = 字符序号。 */
    private val MASKS: Array<ByteArray> = Array(GLYPH_COUNT) { ByteArray(CELL_W * CELL_H) }

    /** 排序后的字符表：下标 = 字符序号，值是真实 ASCII 字符（按墨量升序）。 */
    private val ORDER: CharArray = CharArray(GLYPH_COUNT)

    /** 亮度查找表：下标 = 0~255 整数亮度，值 = 该亮度应使用的字符序号。 */
    private val LOOKUP: IntArray = IntArray(256)

    /** 每个字符的墨量（0~1），用于反解背景亮度。 */
    private val COVERAGE: FloatArray = FloatArray(GLYPH_COUNT)

    /** alpha 查表：把 0~255 的蒙版值放大成 0~256，方便用 shr 8 做“除法”，比浮点快很多。 */
    private val ALPHA: IntArray = IntArray(256)

    /** Rec.709 红通道权重，单精度常量，避免每格重复生成 double。 */
    private const val R_WEIGHT: Float = 0.2126f

    /** Rec.709 绿通道权重（人眼最敏感，权重最大）。 */
    private const val G_WEIGHT: Float = 0.7152f

    /** Rec.709 蓝通道权重。 */
    private const val B_WEIGHT: Float = 0.0722f

    // 静态初始化块：解码图集、填充蒙版/字符表/查找表/墨量/alpha 表，全局只执行一次。
    // 知识点：Kotlin object 的 init 块相当于 Java 的 static { }，在第一次访问本类时执行且仅执行一次。
    init {
        // 把 base64 文本还原成 3391 字节的原始图集（与所有语言版本同一份数据）。
        val raw: ByteArray = Base64.getDecoder().decode(AtlasData.BASE64)
        // 长度不符说明数据被改动过，直接抛错，避免“悄悄渲染错图”。
        if (raw.size != ATLAS_BYTES) {
            // 用异常终止类加载，让错误第一时间暴露，而不是运行到一半才发现字符错位。
            throw IllegalStateException("图集数据长度错误：" + raw.size + "，应为 " + ATLAS_BYTES)
        }
        // 蒙版区之后的偏移：95×32 字节之后紧跟字符顺序表。
        val maskBytes = GLYPH_COUNT * CELL_W * CELL_H
        // 逐字符解析蒙版，并累加 alpha 求墨量。
        for (g in 0 until GLYPH_COUNT) {
            // 该字符 32 个像素的 alpha 总和，用来算平均值（墨量）。
            var sum = 0
            // 每个字符占 32 字节，按像素顺序（从上到下、从左到右）排列。
            for (i in 0 until CELL_W * CELL_H) {
                // 取出无符号 alpha 值：Kotlin 的 Byte 有符号，必须 and 0xFF 才拿到 0~255。
                val v: Byte = raw[g * CELL_W * CELL_H + i]
                // 存进蒙版二维数组，渲染时按字符序号直接取整块蒙版。
                MASKS[g][i] = v
                // 累加 alpha（转成无符号）用于计算墨量。
                sum += v.toInt() and 0xFF
            }
            // 墨量 = 平均 alpha / 255，范围 0~1，与图集生成时的排序依据完全一致。
            COVERAGE[g] = sum / 255.0f / (CELL_W * CELL_H)
        }
        // 解析 95 字节的字符顺序表：这是按墨量升序排好的真实 ASCII 字符。
        for (g in 0 until GLYPH_COUNT) {
            // 直接按 ASCII 编码存成 Char，导出 TXT 时逐格拼接即可。
            ORDER[g] = (raw[maskBytes + g].toInt() and 0xFF).toChar()
        }
        // 解析 256 字节亮度查找表：亮度 0~255 直接映射到字符序号，省掉运行时二分搜索。
        for (i in 0 until 256) {
            // 表里的值就是字符序号（0~94）；and 0xFF 保证即使数据异常也不会出现负下标。
            LOOKUP[i] = raw[maskBytes + GLYPH_COUNT + i].toInt() and 0xFF
        }
        // 预生成 alpha 放大表：a=0→0，a=255→256，中间线性放大，配合 shr 8 得到 0~1 的定点比例。
        for (a in 0 until 256) {
            // +127 是四舍五入补偿，保证 255 能精确得到 256（也就是 1.0）。
            ALPHA[a] = (a * 256 + 127) / 255
        }
    }

    /** 版本名，标题栏与“关于”对话框共用，改一处全局生效。 */
    fun styleName(): String {
        // 标明这是 Kotlin 版本，便于用户在多版本发行包里区分。
        return "V6 字符视频·Kotlin/JVM·视频/TXT导出"
    }

    /** 版本说明文字：介绍播放、显示、导出与长视频修复，和原版一一对应。 */
    fun styleDetail(): String {
        // 用 \n 拼接多段说明，界面里用 JLabel/JTextArea 多行显示。
        return "播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，原视频声音同步输出。\n" +
                "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n" +
                "显示：字符图像按原比例最大程度填满窗口；列数用滑块调整（10~800），" +
                "字符格固定 4×8 像素，画面比例不变。\n" +
                "导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，" +
                "不可用时回退 libx264 / libx265；支持编码格式、封装格式、帧率、列数、质量、音频、背景填充。\n" +
                "导出文本：可把当前画面导出为 TXT 字符画。\n" +
                "长视频修复：音频补静音（apad）后再 -shortest，按视频帧数收尾；" +
                "帧数/时长双重校验，残缺文件绝不会报告“已完成”，也不会覆盖同名文件。"
    }

    /**
     * 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
     * 公式：rows = round(cols × srcH × cellW / (srcW × cellH))，最少 1 行。
     */
    fun rowCount(srcW: Int, srcH: Int, columns: Int, cellW: Int, cellH: Int): Int {
        // 源尺寸或列数非法时返回 0，调用方据此显示“无图像”，避免除零崩溃。
        if (srcW <= 0 || srcH <= 0 || columns <= 0) {
            // 0 表示“算不出来”，与渲染空结果的约定保持一致。
            return 0
        }
        // 字符格至少 1 像素，防止外部传入 0 造成除零。
        val cw: Int = Math.max(1, cellW)
        // 高度同理做下限保护。
        val ch: Int = Math.max(1, cellH)
        // 用 double 计算后四舍五入；Math.round(double) 返回 Long，是“四舍五入到最近整数”。
        val rows: Long = Math.round(columns * srcH.toDouble() * cw / (srcW.toDouble() * ch))
        // 最少 1 行，避免极小图算出 0 行导致输出空图。
        return Math.max(1L, rows).toInt()
    }

    /**
     * 把“列数×行数”的 RGB 小网格渲染成字符画位图（rows×8 高、columns×4 宽，RGB24 字节流）。
     * 导出视频时 ffmpeg 已经把帧缩放到这个网格，直接渲染可省一次缩放，也保证与预览一致。
     *
     * @return RGB24 字节数组，长度 = columns*4 × rows*8 × 3；参数非法时返回长度 0 的数组
     */
    fun renderGrid(grid: ByteArray?, columns: Int, rows: Int, fillBackground: Boolean): ByteArray {
        // 空输入或尺寸非法时返回空数组，调用方保持界面不变即可。
        if (grid == null || columns <= 0 || rows <= 0) {
            // 空数组代替 null，调用方用 size 判断即可，不用到处判空。
            return ByteArray(0)
        }
        // 网格字节数必须够，否则说明上游算错尺寸，直接返回空，绝不能越界读。
        if (grid.size < columns * rows * 3) {
            // 同上，统一用空数组表达“渲染失败”。
            return ByteArray(0)
        }
        // 输出位图宽度：列数 × 4 像素。
        val outW: Int = columns * CELL_W
        // 输出位图高度：行数 × 8 像素。
        val outH: Int = rows * CELL_H
        // 输出缓冲：RGB24，三通道交织，可直接写进编码器管道或转成 BufferedImage。
        val out = ByteArray(outW * outH * 3)
        // 网格读取游标（每格 3 字节），按行优先顺序前进。
        var p = 0
        // 逐字符行扫描。
        for (gy in 0 until rows) {
            // 当前字符行在输出位图中的第一行像素下标（行首像素序号）。
            val rowBase: Int = gy * CELL_H * outW
            // 逐字符列扫描。
            for (gx in 0 until columns) {
                // 取该格的红色分量（and 0xFF 转成无符号）。
                val r: Int = grid[p].toInt() and 0xFF
                // 取该格的绿色分量。
                val g: Int = grid[p + 1].toInt() and 0xFF
                // 取该格的蓝色分量。
                val b: Int = grid[p + 2].toInt() and 0xFF
                // 跳过这三字节，指向下一格。
                p += 3
                // 浮点亮度 0~1：与 Qt QColor::luminance() 一致的 Rec.709 加权平均。
                val y: Float = (R_WEIGHT * r + G_WEIGHT * g + B_WEIGHT * b) / 255.0f
                // 整数亮度：查表用，四舍五入后裁剪到 0~255（与 Python 版 rint 等价）。
                var luma255: Int = Math.round(R_WEIGHT * r + G_WEIGHT * g + B_WEIGHT * b)
                // 下界裁剪，防止浮点误差算出 -1 造成数组下标越界。
                if (luma255 < 0) {
                    // 亮度不可能小于 0，这里只是防御。
                    luma255 = 0
                } else if (luma255 > 255) {
                    // 上界裁剪同理，保证查表安全。
                    luma255 = 255
                }
                // 查表得到该格使用的字符序号（coverage ≤ target 的最后一个字符）。
                val glyph: Int = LOOKUP[luma255]
                // 前景亮度：原版 wantFg = min(1, luma + 0.26)，让笔画比底色更亮、更清楚。
                val wantFg: Float = Math.min(1.0f, y + 0.26f)
                // 前景色：保持色相按亮度缩放，结果打包成 0xRRGGBB。
                val fg: Int = scaleColor(r, g, b, y, wantFg)
                // 背景色先按“纯黑”初始化，勾选填充时再覆盖。
                var bg = 0
                // 勾选“背景颜色填充”：用墨量反解背景亮度，让远看仍是原图颜色。
                if (fillBackground) {
                    // 该字符的墨量（0~1），越大表示笔画越密、能盖住的亮度越多。
                    val cov: Float = COVERAGE[glyph]
                    // 分母 1-cov，做下限保护防除零（cov 理论最大 1）。
                    var denom: Float = 1.0f - cov
                    // 墨量接近 1 时背景亮度已无意义，用极小值兜底避免 Inf/NaN。
                    if (denom < 1e-6f) {
                        // 极小正数即可，结果会被后面的裁剪吸收。
                        denom = 1e-6f
                    }
                    // 由“平均亮度 = cov×前景亮度 + (1-cov)×背景亮度”反解背景亮度。
                    var bgY: Float = (y - cov * wantFg) / denom
                    // 下界裁剪，避免负亮度（负数无法表示颜色）。
                    if (bgY < 0f) {
                        // 亮度不能小于 0。
                        bgY = 0f
                    } else if (bgY > 1f) {
                        // 亮度不能大于 1，超过会过曝。
                        bgY = 1f
                    }
                    // 背景色同样保持色相，只是亮度不同。
                    bg = scaleColor(r, g, b, y, bgY)
                }
                // 拆出前景色的红通道，后面按蒙版插值要用整数运算。
                val fgR: Int = (fg shr 16) and 0xFF
                // 前景绿通道。
                val fgG: Int = (fg shr 8) and 0xFF
                // 前景蓝通道。
                val fgB: Int = fg and 0xFF
                // 拆出背景色的红通道（未勾选填充时是 0）。
                val bgR: Int = (bg shr 16) and 0xFF
                // 背景绿通道。
                val bgG: Int = (bg shr 8) and 0xFF
                // 背景蓝通道。
                val bgB: Int = bg and 0xFF
                // 取出该字符整块 4×8 蒙版，避免内层循环反复取二维数组。
                val mask: ByteArray = MASKS[glyph]
                // 该格左上角像素在输出位图中的序号（不含通道偏移）。
                val cellBase: Int = rowBase + gx * CELL_W
                // 逐像素行（字符格的 8 行）。
                for (my in 0 until CELL_H) {
                    // 该像素行在字节数组中的起始下标（×3 是通道数）。
                    var o: Int = (cellBase + my * outW) * 3
                    // 蒙版行偏移：第 my 行第 0 个像素。
                    val mrow: Int = my * CELL_W
                    // 逐像素列（字符格的 4 列）。
                    for (mx in 0 until CELL_W) {
                        // 取出 alpha 并放大成 0~256 的定点比例，shr 8 即得 0~1。
                        val a: Int = ALPHA[mask[mrow + mx].toInt() and 0xFF]
                        // 红通道：背景色与前景色按 alpha 线性插值（右移 8 位等于除以 256）。
                        out[o] = (bgR + (((fgR - bgR) * a) shr 8)).toByte()
                        // 绿通道同样插值。
                        out[o + 1] = (bgG + (((fgG - bgG) * a) shr 8)).toByte()
                        // 蓝通道同样插值。
                        out[o + 2] = (bgB + (((fgB - bgB) * a) shr 8)).toByte()
                        // 前进 3 字节到下一像素。
                        o += 3
                    }
                }
            }
        }
        // 返回不透明 RGB 位图字节流。
        return out
    }

    /**
     * 保持色相把颜色缩放到指定亮度：三通道同乘一个系数；若峰值超过 255 再等比压回，
     * 避免某个通道先溢出导致偏色（对应原版 Xyx::scaledColor）。
     */
    private fun scaleColor(r: Int, g: Int, b: Int, y: Float, yTarget: Float): Int {
        // 原始亮度为 0（纯黑）时任何缩放都没有意义，直接返回黑色。
        if (y < 1e-6f) {
            // 黑色在打包格式里就是 0。
            return 0
        }
        // 缩放系数 = 目标亮度 / 当前亮度，三通道共享，因此色相不变。
        val s: Float = yTarget / y
        // 红色缩放结果。
        var fr: Float = r * s
        // 绿色缩放结果。
        var fg: Float = g * s
        // 蓝色缩放结果。
        var fb: Float = b * s
        // 取三通道最大值（用两次 Math.max，避免分配数组）。
        val peak: Float = Math.max(fr, Math.max(fg, fb))
        // 峰值超过 255 说明要溢出，必须整体压回，否则会被裁剪成偏色。
        if (peak > 255f) {
            // 压回系数：让最大通道正好等于 255。
            val k: Float = 255f / peak
            // 红通道一起压。
            fr *= k
            // 绿通道一起压。
            fg *= k
            // 蓝通道一起压。
            fb *= k
        }
        // 打包成 0xRRGGBB，方便用移位拆解，省一次数组传递。
        return (clamp255(fr) shl 16) or (clamp255(fg) shl 8) or clamp255(fb)
    }

    /** 浮点通道值四舍五入并裁剪到 0~255，供打包颜色使用。 */
    private fun clamp255(v: Float): Int {
        // 四舍五入到最近整数（Math.round(float) 返回 Int）。
        val n: Int = Math.round(v)
        // 下界裁剪。
        if (n < 0) {
            // 颜色分量不能为负。
            return 0
        }
        // 上界裁剪。
        if (n > 255) {
            // 颜色分量不能超过 255。
            return 255
        }
        // 返回合法值。
        return n
    }

    /**
     * 把任意尺寸的 RGB 帧渲染成字符画（静态图片、命令行 --render 走这条路径）。
     *
     * @param rgb 源图 RGB24 字节流（长度 = w×h×3）
     * @param w 源图宽
     * @param h 源图高
     * @param columns 字符列数（10~800）
     * @return 字符画 RGB24 字节流；参数非法时返回长度 0 的数组
     */
    fun renderImage(
            rgb: ByteArray?, w: Int, h: Int, columns: Int, cellW: Int, cellH: Int, fillBackground: Boolean
    ): ByteArray {
        // 空图直接返回空结果，调用方据此提示“无法读取图片”。
        if (rgb == null || w <= 0 || h <= 0 || rgb.size < w * h * 3) {
            // 用空数组表达失败，和 renderGrid 的约定一致。
            return ByteArray(0)
        }
        // 列数限制在合法范围，防止 0 列或超大列把内存吃光。
        val cols: Int = Math.max(MIN_COLUMNS, Math.min(MAX_COLUMNS, columns))
        // 按字符格宽高比换算行数，保证画面比例不变。
        val rows: Int = rowCount(w, h, cols, cellW, cellH)
        // 行数为 0 说明源尺寸非法，直接返回空。
        if (rows <= 0) {
            // 空数组表示渲染失败。
            return ByteArray(0)
        }
        // 先把原图重采样成“一格一像素”的小网格（三角滤波，缩小时等效面积平均）。
        val grid: ByteArray = resample(rgb, w, h, cols, rows)
        // 再复用网格渲染，保证静态图与视频帧的颜色逻辑完全一致。
        return renderGrid(grid, cols, rows, fillBackground)
    }

    /** 把 RGB 帧转成纯文本字符画（每个字符格一个 ASCII 字符，逐行加换行）。 */
    fun textOfImage(rgb: ByteArray?, w: Int, h: Int, columns: Int, cellW: Int, cellH: Int): String {
        // 空图返回空串，导出时由界面提示失败。
        if (rgb == null || w <= 0 || h <= 0 || rgb.size < w * h * 3) {
            // 空字符串表示没有内容。
            return ""
        }
        // 列数限制与渲染一致，保证 TXT 与 PNG 的构图完全相同。
        val cols: Int = Math.max(MIN_COLUMNS, Math.min(MAX_COLUMNS, columns))
        // 计算行数。
        val rows: Int = rowCount(w, h, cols, cellW, cellH)
        // 行数非法直接返回空串。
        if (rows <= 0) {
            // 空字符串表示失败。
            return ""
        }
        // 缩到网格尺寸后查表取字符。
        val grid: ByteArray = resample(rgb, w, h, cols, rows)
        // 交给网格版本拼接文本。
        return textOfGrid(grid, cols, rows)
    }

    /** 把已经是“列×行”的网格直接转成 TXT；播放帧和导出帧都用它，避免二次缩放破坏比例。 */
    fun textOfGrid(grid: ByteArray?, columns: Int, rows: Int): String {
        // 尺寸校验，避免越界读。
        if (grid == null || columns <= 0 || rows <= 0 || grid.size < columns * rows * 3) {
            // 空串表示无法生成。
            return ""
        }
        // 用 StringBuilder 逐行拼接，比字符串相加快得多（长视频一帧几万字符）。
        val sb = StringBuilder(columns * rows + rows)
        // 网格读取游标。
        var p = 0
        // 逐行扫描。
        for (y in 0 until rows) {
            // 逐列扫描。
            for (x in 0 until columns) {
                // 取该格红色通道（无符号）。
                val r: Int = grid[p].toInt() and 0xFF
                // 绿通道。
                val g: Int = grid[p + 1].toInt() and 0xFF
                // 蓝通道。
                val b: Int = grid[p + 2].toInt() and 0xFF
                // 前进到下一格。
                p += 3
                // 整数亮度（查表下标），四舍五入。
                var luma255: Int = Math.round(R_WEIGHT * r + G_WEIGHT * g + B_WEIGHT * b)
                // 裁剪上下界，保证下标合法。
                if (luma255 < 0) {
                    // 下界保护。
                    luma255 = 0
                } else if (luma255 > 255) {
                    // 上界保护。
                    luma255 = 255
                }
                // 查表得到字符序号，再换成真实字符追加。
                sb.append(ORDER[LOOKUP[luma255]])
            }
            // 每行结束加换行，形成标准文本字符画。
            sb.append('\n')
        }
        // 返回完整文本。
        return sb.toString()
    }

    /**
     * 把 RGB 字节流转成 TYPE_INT_RGB 的 BufferedImage，供 Swing 绘制或 ImageIO 保存。
     * 直接写 DataBufferInt 比 setRGB 快一个数量级（每帧 80 万像素时差距明显）。
     */
    fun toBufferedImage(rgb: ByteArray?, w: Int, h: Int): BufferedImage? {
        // 尺寸校验，避免创建 0 尺寸图片（ImageIO 会抛异常）。
        if (rgb == null || w <= 0 || h <= 0 || rgb.size < w * h * 3) {
            // 返回 null 表示无法转换。
            return null
        }
        // TYPE_INT_RGB 是 3 字节/像素的内存位图，正好适合逐像素写 int。
        val img = BufferedImage(w, h, BufferedImage.TYPE_INT_RGB)
        // 拿到像素数据缓冲（TYPE_INT_RGB 的 DataBuffer 一定是 DataBufferInt）。
        val data: IntArray = (img.raster.dataBuffer as DataBufferInt).data
        // 源字节流游标。
        var p = 0
        // 逐像素打包成 0xRRGGBB 写入（INT_RGB 的 alpha 由 ColorModel 统一视为不透明）。
        for (i in data.indices) {
            // 三通道移位拼装成一个 int 像素。
            data[i] = ((rgb[p].toInt() and 0xFF) shl 16) or
                    ((rgb[p + 1].toInt() and 0xFF) shl 8) or
                    (rgb[p + 2].toInt() and 0xFF)
            // 前进 3 字节到下一像素。
            p += 3
        }
        // 返回可直接绘制的图片对象。
        return img
    }

    /** 解码后的静态图片：宽、高、RGB24 字节流。 */
    class Image32 internal constructor(
            /** 图片宽度（像素）。 */
            val width: Int,
            /** 图片高度（像素）。 */
            val height: Int,
            /** RGB24 像素数据，长度 = width×height×3。 */
            val rgb: ByteArray
    ) {
        /** 是否为空（读取失败）。 */
        fun isEmpty(): Boolean {
            // 宽高或数据任一无效即视为空图，与 Python 版的判断保持一致。
            return width <= 0 || height <= 0 || rgb.size < width * height * 3
        }
    }

    /**
     * 读取图片为 RGB24。先用 ImageIO（bmp/png/jpg/gif…），不认识的格式（如 webp）再用随包 ffmpeg
     * 转成临时 PNG 兜底，保证支持的格式与原版一致。
     */
    fun loadImage(path: String?): Image32 {
        // 路径为空直接返回空图，避免后续空指针。
        if (path == null || path.isEmpty()) {
            // 空图由调用方提示“无法读取图片”。
            return Image32(0, 0, ByteArray(0))
        }
        try {
            // ImageIO 覆盖了绝大多数常见格式，且不依赖外部程序。
            var img: BufferedImage? = ImageIO.read(File(path))
            // 读不出来时走 ffmpeg 兜底（webp 等 JDK 不支持的编码）。
            if (img == null) {
                // 用 ffmpeg 解成临时 PNG 后再交给 ImageIO。
                img = decodeViaFFmpeg(path)
            }
            // 仍然失败说明文件损坏或格式不支持。
            if (img == null) {
                // 返回空图，让界面提示用户。
                return Image32(0, 0, ByteArray(0))
            }
            // 统一转成 RGB24 字节流返回。
            return fromBufferedImage(img)
        } catch (e: Exception) {
            // 任何读取异常都按“无法读取”处理，不向上抛，界面更好写。
            return Image32(0, 0, ByteArray(0))
        }
    }

    /** 用随包 ffmpeg 把任意图片解成 PNG，再读成 BufferedImage（webp/ico 等的兜底路径）。 */
    private fun decodeViaFFmpeg(path: String): BufferedImage? {
        // 找 ffmpeg；找不到就没法兜底，直接返回 null。
        val ffmpeg: String = FFmpegTools.findFFmpeg()
        // 空串表示没有 ffmpeg。
        if (ffmpeg.isEmpty()) {
            // 交给上层报“无法读取图片”。
            return null
        }
        // 临时 PNG 路径，读完就删，避免污染用户目录。
        var tmp: Path? = null
        try {
            // 创建唯一的临时文件（扩展名保持 .png，ImageIO 靠内容也认得）。
            tmp = Files.createTempFile("xu-img-", ".png")
            // -frames:v 1 只取第一帧；-y 允许覆盖刚创建的临时文件。
            val cmd = listOf(
                    ffmpeg, "-hide_banner", "-nostdin", "-v", "error", "-y",
                    "-i", File(path).absolutePath, "-frames:v", "1", tmp.toString()
            )
            // 同步执行，30 秒足够解一张图。
            val res = FFmpegTools.run(cmd, 30000L)
            // 退出码非 0 说明 ffmpeg 也没认出来。
            if (res.code != 0) {
                // 返回 null 让上层提示。
                return null
            }
            // 读回 PNG（ffmpeg 输出的肯定是标准 PNG，ImageIO 一定认识）。
            return ImageIO.read(tmp.toFile())
        } catch (e: Exception) {
            // 任何异常都按“无法解码”处理。
            return null
        } finally {
            // 删除临时文件（失败也不影响结果）。
            if (tmp != null) {
                try {
                    // 忽略删除失败的异常。
                    Files.deleteIfExists(tmp)
                } catch (ignored: Exception) {
                    // 临时文件删不掉也无所谓，系统会回收。
                }
            }
        }
    }

    /** 把任意 BufferedImage（带 alpha/索引色）统一转成 RGB24 字节流。 */
    private fun fromBufferedImage(src: BufferedImage): Image32 {
        // 宽高先从源图取。
        val w: Int = src.width
        // 高同理。
        val h: Int = src.height
        // 统一绘制到 TYPE_INT_RGB，顺手完成 alpha 合成（透明底变黑，和原版一致）。
        val rgbImg = BufferedImage(w, h, BufferedImage.TYPE_INT_RGB)
        // 取画笔。
        val g2: Graphics2D = rgbImg.createGraphics()
        try {
            // 直接绘制源图，透明区域会保留底层黑色。
            g2.drawImage(src, 0, 0, null)
        } finally {
            // 及时释放画笔资源。
            g2.dispose()
        }
        // 拿像素缓冲。
        val data: IntArray = (rgbImg.raster.dataBuffer as DataBufferInt).data
        // 目标 RGB24 字节流。
        val rgb = ByteArray(w * h * 3)
        // 输出游标。
        var p = 0
        // 逐像素拆成三字节。
        for (i in data.indices) {
            // 取一个像素。
            val v: Int = data[i]
            // 红通道。
            rgb[p] = ((v shr 16) and 0xFF).toByte()
            // 绿通道。
            rgb[p + 1] = ((v shr 8) and 0xFF).toByte()
            // 蓝通道。
            rgb[p + 2] = (v and 0xFF).toByte()
            // 前进 3 字节。
            p += 3
        }
        // 打包成 Image32 返回。
        return Image32(w, h, rgb)
    }

    /** 保存 BufferedImage 为 PNG 或 JPEG（按扩展名判断），成功返回 true。 */
    fun saveImage(img: BufferedImage?, path: String?): Boolean {
        // 空图不保存，避免产生 0 字节文件。
        if (img == null || path == null || path.isEmpty()) {
            // false 表示保存失败，界面会弹提示。
            return false
        }
        try {
            // 统一小写再判断扩展名，兼容 .PNG / .JPG。
            val lower: String = path.lowercase(Locale.ROOT)
            // jpg/jpeg 用 JPEG 编码器，其它（含无扩展名）一律按 PNG 保存。
            val format: String = if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) "jpg" else "png"
            // JPEG 不支持 alpha，这里已经是 TYPE_INT_RGB，可以直接写。
            return ImageIO.write(img, format, File(path))
        } catch (e: Exception) {
            // 磁盘满、路径无权限等统一返回失败。
            return false
        }
    }

    // ------------------------------------------------------------------
    // 重采样：把原帧缩到“列数×行数”的小网格，每格一个像素。
    // 采用“三角滤波 + 支撑随缩放比扩大”的可分离卷积，缩小时等效面积平均，
    // 效果与 Pillow 的 BILINEAR / Qt 的 SmoothTransformation 基本一致。
    // ------------------------------------------------------------------

    /** 可分离重采样：先横向、再纵向，把 sw×sh 的 RGB24 缩成 dw×dh。 */
    private fun resample(src: ByteArray, sw: Int, sh: Int, dw: Int, dh: Int): ByteArray {
        // 尺寸没变化时直接复制，省掉两次卷积。
        if (sw == dw && sh == dh) {
            // 复制一份，避免调用方误改原数组。
            return src.copyOf()
        }
        // 横向权重表：每个目标列对应一组“源列下标 + 定点权重”。
        val xTaps: Array<IntArray> = buildTaps(sw, dw)
        // 纵向权重表：每个目标行对应一组“源行下标 + 定点权重”。
        val yTaps: Array<IntArray> = buildTaps(sh, dh)
        // 中间缓冲：宽度已缩好、高度仍为原高。
        val tmp = ByteArray(dw * sh * 3)
        // 逐源行做横向卷积。
        for (y in 0 until sh) {
            // 该源行的起始字节下标。
            val srcRow: Int = y * sw * 3
            // 中间缓冲对应行的起始字节下标。
            val dstRow: Int = y * dw * 3
            // 逐目标列。
            for (x in 0 until dw) {
                // 该目标列的抽头表：第 0 项是起始源下标，后面是权重。
                val tap: IntArray = xTaps[x]
                // 起始源列。
                val lo: Int = tap[0]
                // 红通道累加器（定点 12 位小数）。
                var sumR = 0
                // 绿通道累加器。
                var sumG = 0
                // 蓝通道累加器。
                var sumB = 0
                // 遍历所有抽头（tap[0] 是起始下标，所以从 1 开始）。
                for (k in 1 until tap.size) {
                    // 抽头对应的源像素字节下标。
                    val idx: Int = srcRow + (lo + k - 1) * 3
                    // 抽头权重（已归一化到 4096）。
                    val wgt: Int = tap[k]
                    // 红通道加权累加。
                    sumR += (src[idx].toInt() and 0xFF) * wgt
                    // 绿通道加权累加。
                    sumG += (src[idx + 1].toInt() and 0xFF) * wgt
                    // 蓝通道加权累加。
                    sumB += (src[idx + 2].toInt() and 0xFF) * wgt
                }
                // 中间缓冲写入位置。
                val o: Int = dstRow + x * 3
                // 右移 12 位并加 2048 做四舍五入。
                tmp[o] = ((sumR + 2048) shr 12).toByte()
                // 绿通道同理。
                tmp[o + 1] = ((sumG + 2048) shr 12).toByte()
                // 蓝通道同理。
                tmp[o + 2] = ((sumB + 2048) shr 12).toByte()
            }
        }
        // 最终输出缓冲：目标尺寸。
        val out = ByteArray(dw * dh * 3)
        // 逐目标行做纵向卷积。
        for (y in 0 until dh) {
            // 该目标行的抽头表。
            val tap: IntArray = yTaps[y]
            // 起始源行（相对中间缓冲）。
            val lo: Int = tap[0]
            // 逐目标列。
            for (x in 0 until dw) {
                // 红通道累加器。
                var sumR = 0
                // 绿通道累加器。
                var sumG = 0
                // 蓝通道累加器。
                var sumB = 0
                // 遍历所有纵向抽头。
                for (k in 1 until tap.size) {
                    // 中间缓冲里对应像素的下标（行优先）。
                    val idx: Int = ((lo + k - 1) * dw + x) * 3
                    // 抽头权重。
                    val wgt: Int = tap[k]
                    // 红通道加权累加。
                    sumR += (tmp[idx].toInt() and 0xFF) * wgt
                    // 绿通道加权累加。
                    sumG += (tmp[idx + 1].toInt() and 0xFF) * wgt
                    // 蓝通道加权累加。
                    sumB += (tmp[idx + 2].toInt() and 0xFF) * wgt
                }
                // 输出位置。
                val o: Int = (y * dw + x) * 3
                // 红通道收尾（右移 12 + 四舍五入）。
                out[o] = ((sumR + 2048) shr 12).toByte()
                // 绿通道收尾。
                out[o + 1] = ((sumG + 2048) shr 12).toByte()
                // 蓝通道收尾。
                out[o + 2] = ((sumB + 2048) shr 12).toByte()
            }
        }
        // 返回缩好的网格。
        return out
    }

    /**
     * 预计算一维抽头表：返回 Array<IntArray>，每个元素是 [起始源下标, 权重1, 权重2, …]，
     * 权重为归一化后的 12 位定点数（总和约 4096）。
     */
    private fun buildTaps(srcLen: Int, dstLen: Int): Array<IntArray> {
        // 缩放比：>1 表示缩小，<1 表示放大。
        val scale: Double = srcLen.toDouble() / dstLen
        // 三角滤波半径：放大时半径 1（双线性），缩小时半径随比例扩大，等效面积平均。
        val radius: Double = Math.max(1.0, scale)
        // 结果数组：每个目标位置一组抽头。
        val taps = arrayOfNulls<IntArray>(dstLen)
        // 逐目标位置计算。
        for (i in 0 until dstLen) {
            // 目标像素中心映射回源坐标（像素中心对齐，避免整体偏移半像素）。
            val center: Double = (i + 0.5) * scale - 0.5
            // 参与计算的源下标下界。
            var lo: Int = Math.floor(center - radius).toInt()
            // 参与计算的源下标上界。
            var hi: Int = Math.ceil(center + radius).toInt()
            // 左边界裁剪。
            if (lo < 0) {
                // 不能小于 0。
                lo = 0
            }
            // 右边界裁剪。
            if (hi > srcLen - 1) {
                // 不能超过最后一行/列。
                hi = srcLen - 1
            }
            // 抽头个数（至少 1，避免极端参数得到空数组）。
            val n: Int = Math.max(1, hi - lo + 1)
            // 临时权重数组，先存浮点，归一化后再转定点。
            val w = DoubleArray(n)
            // 权重总和，用于归一化（边界处抽头变少，必须重新归一化）。
            var sum = 0.0
            // 逐抽头算三角权重：1 - 距离/半径。
            for (j in 0 until n) {
                // 抽头到目标中心的距离。
                val d: Double = Math.abs((lo + j) - center)
                // 三角核，负值截断为 0。
                val v: Double = Math.max(0.0, 1.0 - d / radius)
                // 记录权重。
                w[j] = v
                // 累加总和。
                sum += v
            }
            // 结果：第 0 项放起始下标，后面放定点权重。
            val outTap = IntArray(n + 1)
            // 起始源下标。
            outTap[0] = lo
            // 逐抽头归一化并转 12 位定点。
            for (j in 0 until n) {
                // 总和为 0（极端参数）时把全部权重给第一个抽头，保证亮度不塌陷。
                outTap[j + 1] = if (sum <= 0.0) {
                    if (j == 0) 4096 else 0
                } else {
                    Math.round(w[j] * 4096.0 / sum).toInt()
                }
            }
            // 存进表里。
            taps[i] = outTap
        }
        // 转成非空类型返回（上面已保证每个位置都赋值）。
        @Suppress("UNCHECKED_CAST")
        return taps as Array<IntArray>
    }
}
