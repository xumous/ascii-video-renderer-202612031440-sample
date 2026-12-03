#include "xuascii.h"

// 图集字节数组：95×32 蒙版 + 95 字符顺序 + 256 查找表，共 3391 字节。
// 直接编译进可执行文件，运行时不需要任何外部数据文件（单文件发布的关键）。
#include "atlas_blob.h"

#include <QColor>
#include <QRgb>

#include <algorithm>
#include <cmath>
#include <cstring>

namespace
{
    // 图集布局常量：95 个可打印 ASCII 字符，每个字符 4×8 = 32 字节 alpha 蒙版。
    constexpr int kGlyphCount = 95; // 32..126 共 95 个字符
    constexpr int kMaskBytes = kGlyphCount * 4 * 8; // 95 * 32 = 3040
    constexpr int kOrderOffset = kMaskBytes; // 字符顺序起始偏移
    constexpr int kLookupOffset = kMaskBytes + kGlyphCount; // 查找表起始偏移

    // 取某个字符的 32 字节蒙版首地址；蒙版已经按行优先 8 行 × 4 列存放。
    inline const unsigned char* maskOf(int glyph)
    {
        return xu_atlas_blob + glyph * 4 * 8;
    }

    // 字符顺序表（按墨量升序），textArt 用它把下标翻译成字符。
    inline const char* orderTable()
    {
        return reinterpret_cast<const char*>(xu_atlas_blob + kOrderOffset);
    }

    // 亮度查找表：下标是 0~255 亮度，值是字符下标。
    inline const unsigned char* lookupTable()
    {
        return xu_atlas_blob + kLookupOffset;
    }

    // 每个字符的墨量（alpha 平均值，0~1）。启动时算一次，之后每帧直接查表。
    // 用函数内静态数组，线程安全（C++11 起局部静态初始化是线程安全的）。
    const double* coverageTable()
    {
        static double table[kGlyphCount]; // 95 个字符的墨量缓存
        static bool ready = false; // 是否已经计算过
        if (!ready) // 只在第一次调用时计算
        {
            for (int g = 0; g < kGlyphCount; ++g) // 遍历每个字形
            {
                const unsigned char* m = maskOf(g); // 取蒙版
                int sum = 0; // 累计 alpha
                for (int i = 0; i < 32; ++i) // 4×8 共 32 像素
                    sum += m[i]; // 累加
                table[g] = sum / (255.0 * 32.0); // 归一化到 0~1
            }
            ready = true; // 标记已初始化
        }
        return table; // 返回缓存地址
    }

    // Rec.709 亮度，输入 0~255 分量，输出 0~1。
    inline double luminance(int r, int g, int b)
    {
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
    }

    // 亮度取整到 0~255，作为查找表下标；与原版 luminance255 一致。
    inline int luminance255(QRgb px)
    {
        const double y = 0.2126 * qRed(px) + 0.7152 * qGreen(px) + 0.0722 * qBlue(px);
        return std::clamp(int(std::lround(y)), 0, 255);
    }

    // 保持色相把颜色缩放到目标亮度；峰值超过 255 时等比压回，避免偏色。
    struct RgbF
    {
        double r, g, b;
    }; // 0~255 浮点颜色，方便中间运算

    RgbF scaledColor(const QColor& source, double yTarget)
    {
        const double y = luminance(source.red(), source.green(), source.blue()); // 当前亮度
        if (y < 1e-6) // 纯黑直接返回黑
            return {0.0, 0.0, 0.0};
        const double scale = yTarget / y; // 亮度缩放倍数
        double r = source.red() * scale; // 红通道缩放
        double g = source.green() * scale; // 绿通道缩放
        double b = source.blue() * scale; // 蓝通道缩放
        const double peak = std::max(r, std::max(g, b)); // 最亮通道
        if (peak > 255.0) // 超范围时整体压回
        {
            const double k = 255.0 / peak; // 压缩比例
            r *= k;
            g *= k;
            b *= k; // 三通道同比压缩
        }
        return {
            std::clamp(r, 0.0, 255.0), // 裁剪红
            std::clamp(g, 0.0, 255.0), // 裁剪绿
            std::clamp(b, 0.0, 255.0)
        }; // 裁剪蓝
    }

    // 把一帧“列×行”的网格渲染成字符画；render 与 renderGrid 共用这段核心逻辑。
    QImage renderCells(const QImage& grid, int columns, int rows,
                       int cellWidth, int cellHeight, bool fillBackground)
    {
        // 参数校验：网格尺寸必须与列/行完全一致，否则说明上游算错。
        if (grid.isNull() || grid.width() != columns || grid.height() != rows)
            return QImage();
        // 输出位图：每格 cellWidth × cellHeight 像素。
        QImage out(columns * cellWidth, rows * cellHeight, QImage::Format_RGB32);
        if (out.isNull()) // 内存不足等极端情况
            return QImage();
        out.fill(Qt::black); // 默认黑底
        // 统一转成 RGB32，保证 scanLine 的像素布局是 0xAARRGGBB。
        const QImage source = grid.convertToFormat(QImage::Format_RGB32);
        const double* coverage = coverageTable(); // 每个字形的墨量
        const unsigned char* lookup = lookupTable(); // 亮度→字形查找表

        for (int y = 0; y < rows; ++y) // 逐字符行
        {
            const QRgb* srcLine = reinterpret_cast<const QRgb*>(source.constScanLine(y)); // 源行
            for (int x = 0; x < columns; ++x) // 逐字符列
            {
                const QRgb px = srcLine[x]; // 该格颜色
                const QColor color(qRed(px), qGreen(px), qBlue(px)); // 拆成 QColor 便于算法对照
                const double t = luminance(color.red(), color.green(), color.blue()); // 格亮度
                const int glyph = lookup[luminance255(px)]; // 选字符
                const double wantFg = std::min(1.0, t + 0.26); // 前景亮度（提亮 0.26）
                const RgbF fg = scaledColor(color, wantFg); // 前景色
                RgbF bg{0.0, 0.0, 0.0}; // 背景默认黑
                if (fillBackground) // 勾选背景填充时反推背景亮度
                {
                    const double cov = coverage[glyph]; // 该字符墨量
                    double bgY = (t - cov * wantFg) / std::max(1e-6, 1.0 - cov); // 反解
                    bgY = std::clamp(bgY, 0.0, 1.0); // 裁剪
                    bg = scaledColor(color, bgY); // 背景色
                }
                const unsigned char* mask = maskOf(glyph); // 该字符 32 字节蒙版
                // 逐像素写入 4×8 字符格：dst 指向该格左上角，行跨度为整幅图的行字节数。
                for (int cy = 0; cy < cellHeight; ++cy)
                {
                    unsigned char* dst = out.scanLine(y * cellHeight + cy)
                        + x * cellWidth * 4; // BGRA 四字节一像素
                    const unsigned char* mrow = mask + cy * cellWidth; // 蒙版该行
                    for (int cx = 0; cx < cellWidth; ++cx)
                    {
                        const int a = mrow[cx]; // 该像素 alpha 0~255
                        // 在背景色和前景色之间线性插值（整数运算足够快）。
                        dst[cx * 4 + 0] = static_cast<unsigned char>(bg.b + (fg.b - bg.b) * a / 255.0); // 蓝
                        dst[cx * 4 + 1] = static_cast<unsigned char>(bg.g + (fg.g - bg.g) * a / 255.0); // 绿
                        dst[cx * 4 + 2] = static_cast<unsigned char>(bg.r + (fg.r - bg.r) * a / 255.0); // 红
                        dst[cx * 4 + 3] = 255; // 不透明
                    }
                }
            }
        }
        return out; // 返回渲染结果
    }
} // namespace

QString XuAscii::styleName()
{
    // 标题栏/关于对话框显示的版本名。
    return QStringLiteral("V6 字符视频·跨平台·视频/TXT导出");
}

QString XuAscii::styleDetail()
{
    // 详细的版本说明，和原版文案保持一致并补充长视频修复说明。
    return QStringLiteral(
        "播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，原视频声音同步输出。\n"
        "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n"
        "显示：字符图像按原比例最大程度填满窗口；列数用滑块调整（10~800），"
        "字符格固定 4×8 像素，画面比例不变。\n"
        "导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，"
        "不可用时回退 libx264 / libx265；支持编码、封装、帧率、列数、质量、音频、背景填充。\n"
        "导出文本：可把当前画面导出为 TXT 字符画。\n"
        "长视频修复：音频补静音后按视频长度收尾；帧数与时长双重校验，"
        "残缺文件绝不报告“已完成”，同名导出自动改名，不覆盖旧文件。");
}

int XuAscii::rowCount(int srcWidth, int srcHeight, int columns, int cellWidth, int cellHeight)
{
    // 源尺寸非法时返回 0，调用方显示“无图像”，避免除零。
    if (srcWidth <= 0 || srcHeight <= 0 || columns <= 0)
        return 0;
    // 字符格至少 1 像素。
    cellWidth = std::max(1, cellWidth);
    cellHeight = std::max(1, cellHeight);
    // 按比例换算行数并四舍五入，最少 1 行。
    const double rows = columns * double(srcHeight) * cellWidth
        / (double(srcWidth) * cellHeight);
    return std::max(1, int(std::lround(rows)));
}

QImage XuAscii::render(const QImage& frame, int columns, int cellWidth, int cellHeight,
                       bool fillBackground)
{
    // 空帧直接返回空。
    if (frame.isNull() || frame.width() <= 0 || frame.height() <= 0)
        return QImage();
    // 列数/格尺寸限制到合法范围，防止越界内存分配。
    columns = std::clamp(columns, kMinColumns, kMaxColumns);
    cellWidth = std::clamp(cellWidth, 2, 32);
    cellHeight = std::clamp(cellHeight, 4, 64);
    // 计算行数。
    const int rows = rowCount(frame.width(), frame.height(), columns, cellWidth, cellHeight);
    if (rows <= 0)
        return QImage();
    // 平滑缩放到“一格一像素”，再复用网格渲染。
    const QImage small = frame.convertToFormat(QImage::Format_RGB32)
                              .scaled(columns, rows, Qt::IgnoreAspectRatio,
                                      Qt::SmoothTransformation)
                              .convertToFormat(QImage::Format_RGB32);
    return renderCells(small, columns, rows, cellWidth, cellHeight, fillBackground);
}

QImage XuAscii::renderGrid(const QImage& grid, int columns, int rows,
                           int cellWidth, int cellHeight, bool fillBackground)
{
    // 导出时网格已是目标尺寸；仍做一次防御性缩放，避免上游尺寸错位导致花屏。
    if (grid.isNull() || grid.width() <= 0 || grid.height() <= 0)
        return QImage();
    columns = std::clamp(columns, kMinColumns, kMaxColumns);
    rows = std::max(1, rows);
    cellWidth = std::clamp(cellWidth, 2, 32);
    cellHeight = std::clamp(cellHeight, 4, 64);
    QImage small = grid.convertToFormat(QImage::Format_RGB32);
    if (small.width() != columns || small.height() != rows)
    {
        small = small.scaled(columns, rows, Qt::IgnoreAspectRatio,
                             Qt::SmoothTransformation).convertToFormat(QImage::Format_RGB32);
    }
    return renderCells(small, columns, rows, cellWidth, cellHeight, fillBackground);
}

QString XuAscii::textArt(const QImage& frame, int columns, int cellWidth, int cellHeight)
{
    // 空帧返回空串。
    if (frame.isNull() || frame.width() <= 0 || frame.height() <= 0)
        return QString();
    columns = std::clamp(columns, kMinColumns, kMaxColumns);
    cellWidth = std::clamp(cellWidth, 2, 32);
    cellHeight = std::clamp(cellHeight, 4, 64);
    const int rows = rowCount(frame.width(), frame.height(), columns, cellWidth, cellHeight);
    if (rows <= 0)
        return QString();
    // 缩放到网格尺寸后逐格查表取字符。
    const QImage small = frame.convertToFormat(QImage::Format_RGB32)
                              .scaled(columns, rows, Qt::IgnoreAspectRatio,
                                      Qt::SmoothTransformation)
                              .convertToFormat(QImage::Format_RGB32);
    return textArtGrid(small, columns, rows);
}

QString XuAscii::textArtGrid(const QImage& grid, int columns, int rows)
{
    // 网格尺寸必须与列/行一致，否则上游算错，返回空串让界面提示。
    if (grid.isNull() || grid.width() != columns || grid.height() != rows)
        return QString();
    const QImage small = grid.convertToFormat(QImage::Format_RGB32);
    QString text;
    text.reserve(rows * (columns + 1)); // 预留容量
    const char* order = orderTable(); // 字符顺序
    const unsigned char* lookup = lookupTable(); // 亮度查找表
    for (int y = 0; y < rows; ++y)
    {
        const QRgb* line = reinterpret_cast<const QRgb*>(small.constScanLine(y));
        for (int x = 0; x < columns; ++x)
            text += QLatin1Char(order[lookup[luminance255(line[x])]]); // 查表
        text += QLatin1Char('\n'); // 行尾换行
    }
    return text;
}