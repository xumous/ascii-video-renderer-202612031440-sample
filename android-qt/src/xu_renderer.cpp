#include "xu_renderer.h"

// 图集原始字节：95×32 蒙版 + 95 字符顺序 + 256 查找表，共 3391 字节。
// 直接编译进 .so，运行时零外部数据依赖（APK 里不需要 assets 里的二进制）。
// 内容与 shared/atlas_blob.h、python-tk/src/xu_atlas_data.py 完全相同。
#include "atlas_blob.h"

#include <QColor>
#include <QRgb>
#include <QVector>

#include <algorithm>
#include <cmath>

namespace
{
    // ---- 图集内部偏移量：靠这三个常量把一维数组“切”成三段 ----
    // 蒙版段长度：95 个字符 × 32 字节 = 3040 字节。
    constexpr int kMaskBytes = XuAsciiRenderer::kGlyphCount * XuAsciiRenderer::kCellWidth
        * XuAsciiRenderer::kCellHeight;
    // 字符顺序段起始偏移。
    constexpr int kOrderOffset = kMaskBytes;
    // 查找表段起始偏移 = 蒙版段 + 95 字节字符顺序。
    constexpr int kLookupOffset = kMaskBytes + XuAsciiRenderer::kGlyphCount;

    // 取某个字形的 32 字节蒙版首地址；蒙版按“行优先 8 行 × 4 列”存放。
    inline const unsigned char* maskOf(int glyph)
    {
        // 直接做指针偏移，避免每帧构造容器；glyph 由查找表保证在 0..94 内。
        return xu_atlas_blob + glyph * XuAsciiRenderer::kCellWidth * XuAsciiRenderer::kCellHeight;
    }

    // 字符顺序表：把“字形下标”翻译成真正要显示的 ASCII 字符（按墨量升序排列）。
    inline const char* orderTable()
    {
        // 图集里存的是 unsigned char，这里 reinterpret 成 char 便于按字符取出。
        return reinterpret_cast<const char*>(xu_atlas_blob + kOrderOffset);
    }

    // 亮度查找表：下标是 0~255 的整数亮度，值是字形下标。
    inline const unsigned char* lookupTable()
    {
        // 简单的偏移取址，热路径每格调用一次。
        return xu_atlas_blob + kLookupOffset;
    }

    // 每个字形的墨量（alpha 平均值，0~1）。启动时算一次，之后每帧直接查表。
    // C++11 起函数内静态变量的初始化是线程安全的，导出线程与 UI 线程同时调用也安全。
    const double* coverageTable()
    {
        // 95 个字符的墨量缓存。
        static double table[XuAsciiRenderer::kGlyphCount];
        // 是否已经计算过，避免重复扫描。
        static bool ready = false;
        // 只在第一次调用时计算。
        if (!ready)
        {
            // 遍历每个字形，累加 32 个 alpha 再归一化。
            for (int g = 0; g < XuAsciiRenderer::kGlyphCount; ++g)
            {
                // 该字形的蒙版首地址。
                const unsigned char* m = maskOf(g);
                // 累加器。
                int sum = 0;
                // 4×8 共 32 个像素，逐个累加 alpha。
                for (int i = 0; i < 32; ++i)
                    sum += m[i];
                // 归一化到 0~1，与 numpy 的 masks.mean() 结果一致。
                table[g] = sum / (255.0 * 32.0);
            }
            // 标记完成。
            ready = true;
        }
        // 返回缓存地址。
        return table;
    }

    // Rec.709 亮度：输入 0~255 的分量，输出 0~1 的浮点亮度。
    inline double luminance(int r, int g, int b)
    {
        // 权重固定写死，和原版 QColor::luminance 的公式保持一致。
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
    }

    // 整数亮度 0~255，作为查找表下标。
    // 用 nearbyint（默认“四舍六入五取偶”）与 numpy 的 np.rint 完全一致，
    // 而 std::lround 是“五入”，两者在亮度恰好 .5 时会差 1 级，从而选到不同字符。
    inline int luminance255(QRgb px)
    {
        // 先按 Rec.709 加权求和。
        const double y = 0.2126 * qRed(px) + 0.7152 * qGreen(px) + 0.0722 * qBlue(px);
        // 银行家舍入后裁到 0..255，与 Python 版的 np.rint + np.clip 行为一致。
        return std::clamp(int(std::nearbyint(y)), 0, 255);
    }

    // 0~255 的浮点颜色结构，便于中间运算而不用反复构造 QColor。
    struct RgbF
    {
        double r, g, b;
    };

    // 保持色相把颜色缩放到指定亮度；峰值超过 255 时等比压回，避免某个通道先溢出造成偏色。
    RgbF scaledColor(const QColor& source, double yTarget)
    {
        // 当前亮度。
        const double y = luminance(source.red(), source.green(), source.blue());
        // 纯黑没有色相，任何缩放都没意义，直接返回黑色（与原版一致）。
        if (y < 1e-6)
            return {0.0, 0.0, 0.0};
        // 亮度缩放倍数：目标亮度 / 当前亮度。
        const double scale = yTarget / y;
        // 三个通道同乘缩放系数，色相因此保持不变。
        double r = source.red() * scale;
        double g = source.green() * scale;
        double b = source.blue() * scale;
        // 取最大通道值判断是否溢出。
        const double peak = std::max(r, std::max(g, b));
        // 溢出时整体压回 0~255，而不是逐通道裁剪（逐通道会偏色）。
        if (peak > 255.0)
        {
            // 压缩比例。
            const double k = 255.0 / peak;
            // 三通道同比压缩。
            r *= k;
            g *= k;
            b *= k;
        }
        // 最后再裁剪一次，并像 Python 版那样截断成整数（np.astype(np.uint8) 是截断而非四舍五入），
        // 这样后续插值用的前景/背景色与参考实现逐位相同。
        return {
            double(int(std::clamp(r, 0.0, 255.0))), double(int(std::clamp(g, 0.0, 255.0))),
            double(int(std::clamp(b, 0.0, 255.0)))
        };
    }

    // -----------------------------------------------------------------------------
    // 与 Pillow 的 Image.resize(BILINEAR) 行为一致的平滑缩放
    // -----------------------------------------------------------------------------
    // 为什么不用 QImage::scaled(SmoothTransformation)：Qt 的重采样核与 Pillow 不同，
    // 同一帧缩小到“一格一像素”时会出现 ±几个色阶的偏差，进而改变部分字符格选到的字符，
    // 导致与 Python 参考版本的字符画不一致。这里按 Pillow 的做法实现：
    //   * 缩小（scale > 1）时把三角形滤波器的支撑域按缩放比例放大（等价于带权平均）；
    //   * 权重按输出像素中心对齐后归一化；
    //   * 先横向再纵向两遍处理，每一遍结束都做一次“四舍五入 + 裁剪”到 8 位，
    //     与 Pillow 的中间结果量化方式一致。
    // -----------------------------------------------------------------------------
    namespace
    {
        // 一个输出像素在某一维上的采样贡献（起点 + 归一化权重）。
        struct XuContrib
        {
            int start = 0; // 起始源像素下标
            QVector<double> weights; // 每个源像素的权重，已归一化

            int count() const { return int(weights.size()); }
        };

        // 预计算某一维的贡献表。
        QVector<XuContrib> buildContribs(int inSize, int outSize)
        {
            // 输出尺寸非法时返回空表。
            QVector<XuContrib> list;
            if (inSize <= 0 || outSize <= 0)
                return list;
            // 预留输出数量，避免反复扩容。
            list.resize(outSize);
            // 缩放比例（Pillow 里 scale = inSize / outSize）。
            const double scale = double(inSize) / double(outSize);
            // 放大时不做支撑域放大，缩小时按比例放大（这是 Pillow 的 filterscale 逻辑）。
            const double filterScale = scale < 1.0 ? 1.0 : scale;
            // 三角形滤波器（BILINEAR）的支撑半径为 1，乘以 filterscale。
            const double support = 1.0 * filterScale;
            // 逐输出像素计算。
            for (int i = 0; i < outSize; ++i)
            {
                // 输出像素中心映射到源坐标。
                const double center = (i + 0.5) * scale;
                // 采样窗口起点：+0.5 是为了四舍五入到最近整数（与 Pillow 一致）。
                int xmin = int(center - support + 0.5);
                // 裁到图像范围内。
                if (xmin < 0)
                    xmin = 0;
                // 采样窗口终点。
                int xmax = int(center + support + 0.5);
                // 裁到图像范围内。
                if (xmax > inSize)
                    xmax = inSize;
                // 窗口宽度（至少 1，防止空窗口）。
                const int count = std::max(1, xmax - xmin);
                // 填贡献结构。
                XuContrib& c = list[i];
                c.start = xmin;
                c.weights.resize(count);
                // 权重和，用于归一化。
                double total = 0.0;
                // 逐个源像素算三角权重：w = max(0, 1 - |t|)，t 是归一化距离。
                for (int x = 0; x < count; ++x)
                {
                    // 归一化距离。
                    const double t = (x + xmin - center + 0.5) / filterScale;
                    // 三角核（线性插值核）。
                    const double w = std::max(0.0, 1.0 - std::fabs(t));
                    // 记录并累加。
                    c.weights[x] = w;
                    total += w;
                }
                // 归一化：所有权重之和必须为 1，否则整体亮度会漂移。
                if (total > 1e-12)
                {
                    // 逐个除。
                    for (int x = 0; x < count; ++x)
                        c.weights[x] /= total;
                }
            }
            // 返回贡献表。
            return list;
        }

        // Pillow 的 clip8：先加 0.5 再取整（四舍五入），然后裁剪到 0~255。
        inline unsigned char clip8(double v)
        {
            // 四舍五入到整数。
            const double rounded = std::floor(v + 0.5);
            // 裁剪并转成字节。
            return static_cast<unsigned char>(rounded < 0 ? 0 : (rounded > 255 ? 255 : rounded));
        }

        // 用 Pillow 兼容的双线性算法把图像缩放到目标尺寸。
        QImage resizeBilinearPillow(const QImage& src, int outWidth, int outHeight)
        {
            // 源图统一成 RGB32，避免不同格式的分支。
            const QImage image = src.convertToFormat(QImage::Format_RGB32);
            // 尺寸非法直接返回空图。
            if (image.isNull() || outWidth <= 0 || outHeight <= 0)
                return QImage();
            // 源尺寸。
            const int srcW = image.width();
            const int srcH = image.height();
            // 尺寸完全一致时无需重采样，直接返回（保证恒等缩放的逐像素一致）。
            if (srcW == outWidth && srcH == outHeight)
                return image;
            // 横纵向贡献表。
            const QVector<XuContrib> cols = buildContribs(srcW, outWidth);
            const QVector<XuContrib> rows = buildContribs(srcH, outHeight);
            // 贡献表为空说明参数异常。
            if (cols.isEmpty() || rows.isEmpty())
                return QImage();
            // 第一遍：横向重采样，结果暂存为 outWidth × srcH 的 8 位三通道缓冲。
            QVector<unsigned char> tmp(outWidth * srcH * 3);
            // 逐源行处理。
            for (int y = 0; y < srcH; ++y)
            {
                // 该源行的像素指针。
                const QRgb* line = reinterpret_cast<const QRgb*>(image.constScanLine(y));
                // 该行在临时缓冲里的起始位置。
                unsigned char* dst = tmp.data() + y * outWidth * 3;
                // 逐输出列。
                for (int x = 0; x < outWidth; ++x)
                {
                    // 该列的采样窗口与权重。
                    const XuContrib& c = cols[x];
                    // 三个通道的累加器。
                    double r = 0.0, g = 0.0, b = 0.0;
                    // 逐个采样点加权累加。
                    for (int k = 0; k < c.count(); ++k)
                    {
                        // 源像素。
                        const QRgb px = line[c.start + k];
                        // 权重。
                        const double w = c.weights[k];
                        // 分别累加 RGB。
                        r += qRed(px) * w;
                        g += qGreen(px) * w;
                        b += qBlue(px) * w;
                    }
                    // 每遍结束都量化到 8 位，与 Pillow 的中间结果一致。
                    dst[x * 3 + 0] = clip8(r);
                    dst[x * 3 + 1] = clip8(g);
                    dst[x * 3 + 2] = clip8(b);
                }
            }
            // 第二遍：纵向重采样，输出最终图像。
            QImage out(outWidth, outHeight, QImage::Format_RGB32);
            // 分配失败时返回空图。
            if (out.isNull())
                return QImage();
            // 逐输出行。
            for (int y = 0; y < outHeight; ++y)
            {
                // 该行的采样窗口与权重。
                const XuContrib& c = rows[y];
                // 目标行指针。
                unsigned char* dst = out.scanLine(y);
                // 逐输出列。
                for (int x = 0; x < outWidth; ++x)
                {
                    // 三个通道累加器。
                    double r = 0.0, g = 0.0, b = 0.0;
                    // 逐采样行加权累加。
                    for (int k = 0; k < c.count(); ++k)
                    {
                        // 临时缓冲里对应行、列的起始地址。
                        const unsigned char* p = tmp.constData() + ((c.start + k) * outWidth + x) * 3;
                        // 权重。
                        const double w = c.weights[k];
                        // 累加。
                        r += p[0] * w;
                        g += p[1] * w;
                        b += p[2] * w;
                    }
                    // Format_RGB32 内存序是 BGRA。
                    dst[x * 4 + 0] = clip8(b);
                    dst[x * 4 + 1] = clip8(g);
                    dst[x * 4 + 2] = clip8(r);
                    // 不透明。
                    dst[x * 4 + 3] = 255;
                }
            }
            // 返回缩放结果。
            return out;
        }
    } // namespace

    // 渲染核心：把“列×行”的小网格逐格画成 cellWidth×cellHeight 的字符画。
    // render / renderGrid 都汇聚到这里，因此算法只有一份实现。
    QImage renderCells(const QImage& grid, int columns, int rows, int cellWidth, int cellHeight,
                       bool fillBackground)
    {
        // 参数校验：网格尺寸必须与列/行完全一致，否则说明上游算错，返回空图让界面提示。
        if (grid.isNull() || grid.width() != columns || grid.height() != rows)
            return QImage();
        // 输出位图：每格 cellWidth × cellHeight 像素；RGB32 是最快的 32 位不透明格式。
        QImage out(columns * cellWidth, rows * cellHeight, QImage::Format_RGB32);
        // 内存不足等极端情况会得到空图，直接返回。
        if (out.isNull())
            return QImage();
        // 先用黑底填满，保证没写到的像素也是黑的（fill 关闭时正好是纯黑背景）。
        out.fill(Qt::black);
        // 统一转成 RGB32，保证 scanLine 的像素布局是 0xAARRGGBB，可以直接按 int 取。
        const QImage source = grid.convertToFormat(QImage::Format_RGB32);
        // 每个字形的墨量（0~1），用于反推背景亮度。
        const double* coverage = coverageTable();
        // 亮度→字形查找表。
        const unsigned char* lookup = lookupTable();

        // 逐字符行渲染。
        for (int y = 0; y < rows; ++y)
        {
            // 源网格第 y 行的像素指针（每行 columns 个 QRgb）。
            const QRgb* srcLine = reinterpret_cast<const QRgb*>(source.constScanLine(y));
            // 逐字符列渲染。
            for (int x = 0; x < columns; ++x)
            {
                // 该格的代表颜色（网格一格 = 原视频一小块区域的平均色）。
                const QRgb px = srcLine[x];
                // 拆成 QColor 便于与算法文档逐条对照。
                const QColor color(qRed(px), qGreen(px), qBlue(px));
                // 该格亮度（0~1）。
                const double t = luminance(color.red(), color.green(), color.blue());
                // 查表选出字符：亮度越高，字符墨量越大（画面越“实”）。
                const int glyph = lookup[luminance255(px)];
                // 前景亮度比底色亮 0.26，字符才会从背景里“跳”出来（与原版一致）。
                const double wantFg = std::min(1.0, t + 0.26);
                // 前景色：保持色相缩放到 wantFg。
                const RgbF fg = scaledColor(color, wantFg);
                // 背景色默认纯黑。
                RgbF bg{0.0, 0.0, 0.0};
                // 勾选“背景颜色填充”时，用平均亮度反推背景亮度，让整格色块补齐。
                if (fillBackground)
                {
                    // 该字符的墨量（覆盖率）。
                    const double cov = coverage[glyph];
                    // 由“平均亮度 = cov*wantFg + (1-cov)*bgY”反解 bgY；分母加 1e-6 防除零。
                    double bgY = (t - cov * wantFg) / std::max(1e-6, 1.0 - cov);
                    // 裁剪到 0~1，避免负色或过曝。
                    bgY = std::clamp(bgY, 0.0, 1.0);
                    // 背景色同样保持色相。
                    bg = scaledColor(color, bgY);
                }
                // 该字形的 32 字节蒙版（行优先 8 行 × 4 列）。
                const unsigned char* mask = maskOf(glyph);
                // 逐像素写入这个字符格：纵向 cellHeight 行。
                for (int cy = 0; cy < cellHeight; ++cy)
                {
                    // 目标行首地址 + 该格横向偏移（每像素 4 字节）。
                    unsigned char* dst = out.scanLine(y * cellHeight + cy) + x * cellWidth * 4;
                    // 蒙版对应行。
                    const unsigned char* mrow = mask + cy * cellWidth;
                    // 横向 cellWidth 个像素。
                    for (int cx = 0; cx < cellWidth; ++cx)
                    {
                        // 该像素的 alpha（0=背景，255=全前景）。
                        const int a = mrow[cx];
                        // 线性插值后四舍五入（nearbyint 与 numpy 的 np.rint 一致）。
                        // 线性插值：alpha 越大越接近前景色；QImage::Format_RGB32 内存序是 BGRA。
                        dst[cx * 4 + 0] = static_cast<unsigned char>(
                            std::clamp(int(std::nearbyint(bg.b + (fg.b - bg.b) * a / 255.0)), 0, 255));
                        dst[cx * 4 + 1] = static_cast<unsigned char>(
                            std::clamp(int(std::nearbyint(bg.g + (fg.g - bg.g) * a / 255.0)), 0, 255));
                        dst[cx * 4 + 2] = static_cast<unsigned char>(
                            std::clamp(int(std::nearbyint(bg.r + (fg.r - bg.r) * a / 255.0)), 0, 255));
                        // 不透明，避免保存 PNG 时出现半透明边。
                        dst[cx * 4 + 3] = 255;
                    }
                }
            }
        }
        // 返回渲染结果。
        return out;
    }
} // namespace

QString XuAsciiRenderer::styleName()
{
    // 标题栏与“关于”对话框共用的版本名。
    return QStringLiteral("V6 字符视频·Android·视频/TXT导出");
}

QString XuAsciiRenderer::styleDetail()
{
    // 版本说明：把能力写清楚，用户点“关于”就能看到。
    return QStringLiteral(
        "播放：Qt Multimedia 解码视频，逐帧转换成彩色字符画，原声同步输出。\n"
        "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n"
        "显示：字符画按原比例最大程度填满窗口；列数滑块 10~800，"
        "字符格固定 4×8 像素，画面比例不变。\n"
        "导出视频：Android MediaCodec(H.264) + MediaMuxer 编码 MP4，"
        "原音频轨道直接封装（不重新压缩），支持码率三档、帧率、列数、背景填充。\n"
        "导出文本：把当前画面导出为 TXT 字符画。\n"
        "长视频修复：逐帧计数，实际帧数少于期望帧数 98% 即判“导出中断”并删除半成品；"
        "导出先写临时文件，成功后原子改名；同名自动追加 _1、_2，绝不覆盖。\n"
        "本程序由徐某编写。");
}

int XuAsciiRenderer::rowCount(int srcWidth, int srcHeight, int columns, int cellWidth,
                              int cellHeight)
{
    // 源尺寸或列数非法时返回 0，调用方显示“无图像”。
    if (srcWidth <= 0 || srcHeight <= 0 || columns <= 0)
        return 0;
    // 字符格至少 1 像素，防止外部传 0 导致除零。
    cellWidth = std::max(1, cellWidth);
    cellHeight = std::max(1, cellHeight);
    // 按比例换算行数：例 1920×1080、300 列 → 300*1080*4/(1920*8) ≈ 84 行。
    const double rows = columns * double(srcHeight) * cellWidth / (double(srcWidth) * cellHeight);
    // 四舍五入并保证至少 1 行。
    return std::max(1, int(std::lround(rows)));
}

QImage XuAsciiRenderer::render(const QImage& frame, int columns, bool fillBackground,
                               int cellWidth, int cellHeight)
{
    // 空帧直接返回空图，界面据此保持原样。
    if (frame.isNull() || frame.width() <= 0 || frame.height() <= 0)
        return QImage();
    // 列数裁剪到 10~800，防止外部传 0 或超大值拖垮内存。
    columns = std::clamp(columns, kMinColumns, kMaxColumns);
    // 字符格尺寸也做防御性裁剪。
    cellWidth = std::clamp(cellWidth, 2, 32);
    cellHeight = std::clamp(cellHeight, 4, 64);
    // 计算字符行数。
    const int rows = rowCount(frame.width(), frame.height(), columns, cellWidth, cellHeight);
    // 行数为 0 说明源尺寸非法。
    if (rows <= 0)
        return QImage();
    // 平滑缩放到“一格一像素”。这里用与 Pillow BILINEAR 完全对齐的实现，
    // 而不是 QImage::scaled(SmoothTransformation)，否则选到的字符会和参考版本不同。
    const QImage small = resizeBilinearPillow(frame, columns, rows);
    // 复用网格渲染，保证只有一套颜色逻辑。
    return renderCells(small, columns, rows, cellWidth, cellHeight, fillBackground);
}

QImage XuAsciiRenderer::renderGrid(const QImage& grid, int columns, int rows, bool fillBackground,
                                   int cellWidth, int cellHeight)
{
    // 参数非法直接返回空图。
    if (grid.isNull() || grid.width() <= 0 || grid.height() <= 0)
        return QImage();
    // 列数裁剪到合法范围。
    columns = std::clamp(columns, kMinColumns, kMaxColumns);
    // 行数至少 1。
    rows = std::max(1, rows);
    // 字符格尺寸裁剪。
    cellWidth = std::clamp(cellWidth, 2, 32);
    cellHeight = std::clamp(cellHeight, 4, 64);
    // 统一成 RGB32 便于按 int 访问像素。
    QImage small = grid.convertToFormat(QImage::Format_RGB32);
    // 上游尺寸不对时做一次防御性缩放，避免花屏。
    if (small.width() != columns || small.height() != rows)
    {
        small = small.scaled(columns, rows, Qt::IgnoreAspectRatio, Qt::SmoothTransformation)
                     .convertToFormat(QImage::Format_RGB32);
    }
    // 渲染。
    return renderCells(small, columns, rows, cellWidth, cellHeight, fillBackground);
}

QString XuAsciiRenderer::textArt(const QImage& frame, int columns, int cellWidth, int cellHeight)
{
    // 空帧返回空串，导出时提示失败。
    if (frame.isNull() || frame.width() <= 0 || frame.height() <= 0)
        return QString();
    // 列数与渲染保持一致，保证 TXT 和 PNG 构图一致。
    columns = std::clamp(columns, kMinColumns, kMaxColumns);
    // 字符格尺寸裁剪。
    cellWidth = std::clamp(cellWidth, 2, 32);
    cellHeight = std::clamp(cellHeight, 4, 64);
    // 计算行数。
    const int rows = rowCount(frame.width(), frame.height(), columns, cellWidth, cellHeight);
    // 行数非法返回空串。
    if (rows <= 0)
        return QString();
    // 缩放到网格尺寸后查表取字符（同样用 Pillow 兼容的重采样，保证与 PNG 构图一致）。
    const QImage small = resizeBilinearPillow(frame, columns, rows);
    // 复用网格版本。
    return textArtGrid(small, columns, rows);
}

QString XuAsciiRenderer::textArtGrid(const QImage& grid, int columns, int rows)
{
    // 网格尺寸必须与列/行一致，否则上游算错。
    if (grid.isNull() || grid.width() != columns || grid.height() != rows)
        return QString();
    // 转成 RGB32 便于按行取像素。
    const QImage small = grid.convertToFormat(QImage::Format_RGB32);
    // 结果字符串，预留 rows*(columns+1) 个字符容量，避免频繁扩容。
    QString text;
    text.reserve(rows * (columns + 1));
    // 字符顺序表与亮度查找表。
    const char* order = orderTable();
    const unsigned char* lookup = lookupTable();
    // 逐行拼接。
    for (int y = 0; y < rows; ++y)
    {
        // 该行像素。
        const QRgb* line = reinterpret_cast<const QRgb*>(small.constScanLine(y));
        // 逐格查表取字符。
        for (int x = 0; x < columns; ++x)
            text += QLatin1Char(order[lookup[luminance255(line[x])]]);
        // 行尾换行，保持每行长度固定为 columns。
        text += QLatin1Char('\n');
    }
    // 返回整段文本。
    return text;
}

QByteArray XuAsciiRenderer::toNv12(const QImage& image, int alignedWidth, int alignedHeight)
{
    // 编码器只接受偶数且通常要求 16 对齐的尺寸，这里先做一次兜底对齐。
    alignedWidth = std::max(2, (alignedWidth + 1) & ~1);
    alignedHeight = std::max(2, (alignedHeight + 1) & ~1);
    // 空图直接返回空数组，调用方据此报错。
    if (image.isNull() || alignedWidth <= 0 || alignedHeight <= 0)
        return QByteArray();
    // 统一成 RGB32，方便按 QRgb 取颜色。
    const QImage src = image.convertToFormat(QImage::Format_RGB32);
    // 源图实际尺寸；比对齐尺寸小时，超出部分复制边缘像素（避免右侧/底部出现绿边）。
    const int srcW = src.width();
    const int srcH = src.height();
    // NV12 总字节数 = Y 平面 + UV 平面（每个 2×2 块 2 字节）。
    QByteArray out(alignedWidth * alignedHeight * 3 / 2, Qt::Uninitialized);
    // 拿到裸指针方便逐字节写；Android 上这比 QByteArray::append 快一个数量级。
    unsigned char* base = reinterpret_cast<unsigned char*>(out.data());
    // Y 平面偏移 0，UV 平面紧跟在 Y 之后。
    unsigned char* yPlane = base;
    unsigned char* uvPlane = base + alignedWidth * alignedHeight;

    // 逐行填 Y。
    for (int y = 0; y < alignedHeight; ++y)
    {
        // 行号取最小值实现边缘复制（源图比目标小时重复最后一行）。
        const QRgb* line = reinterpret_cast<const QRgb*>(src.constScanLine(std::min(y, srcH - 1)));
        // 目标行首。
        unsigned char* dst = yPlane + y * alignedWidth;
        // 逐列。
        for (int x = 0; x < alignedWidth; ++x)
        {
            // 列号同样做边缘复制。
            const QRgb px = line[std::min(x, srcW - 1)];
            // BT.601 全范围公式：Y = 0.299R + 0.587G + 0.114B（Android 解码侧按此还原）。
            const int yy = int(0.299 * qRed(px) + 0.587 * qGreen(px) + 0.114 * qBlue(px) + 0.5);
            // 裁剪到 0~255 写入。
            dst[x] = static_cast<unsigned char>(std::clamp(yy, 0, 255));
        }
    }

    // 逐 2×2 块填 UV：每个块取左上角像素计算色度，足够清晰且速度快。
    for (int y = 0; y < alignedHeight / 2; ++y)
    {
        // 源行号（边缘复制）。
        const QRgb* line = reinterpret_cast<const QRgb*>(src.constScanLine(std::min(y * 2, srcH - 1)));
        // UV 行首，每行 alignedWidth 字节。
        unsigned char* dst = uvPlane + y * alignedWidth;
        // 逐 2 像素列。
        for (int x = 0; x < alignedWidth / 2; ++x)
        {
            // 取该 2×2 块的代表像素。
            const QRgb px = line[std::min(x * 2, srcW - 1)];
            // 色度公式（BT.601 全范围）。
            const double r = qRed(px), g = qGreen(px), b = qBlue(px);
            const int u = int(-0.168736 * r - 0.331264 * g + 0.5 * b + 128.5);
            const int v = int(0.5 * r - 0.418688 * g - 0.081312 * b + 128.5);
            // NV12 的内存布局是 U、V 交错：偶数下标 U，奇数下标 V。
            dst[x * 2 + 0] = static_cast<unsigned char>(std::clamp(u, 0, 255));
            dst[x * 2 + 1] = static_cast<unsigned char>(std::clamp(v, 0, 255));
        }
    }
    // 返回可直接喂给 MediaCodec 的 NV12 缓冲。
    return out;
}