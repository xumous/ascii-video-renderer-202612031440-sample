#ifndef XU_RENDERER_H
#define XU_RENDERER_H

// =============================================================================
// 徐某 ASCII 字符画渲染引擎（Android / Qt 版）
// -----------------------------------------------------------------------------
// 这个类是整个程序的“算法唯一入口”：实时预览、保存 PNG、导出 TXT、导出视频
// 四条路径全部调用它，从而保证“看到的”和“导出的”逐像素一致。
//
// 算法完全对齐 python-tk/src/xu_ascii.py 与 qt-cpp/src/xuascii.cpp：
//   1. 图集：95 个可打印 ASCII 字符，每个 4×8 像素 alpha 蒙版（shared/atlas_blob.h）；
//   2. 亮度：Rec.709，luma = (0.2126R + 0.7152G + 0.0722B) / 255；
//   3. 选字：luma255 作为下标查 256 字节查找表；
//   4. 前景：wantFg = min(1, luma + 0.26)，保持色相缩放；
//   5. 背景：fill 时用 bgY = clamp((luma - cov*wantFg) / (1-cov), 0, 1) 反推；
//   6. 逐像素在 bg→fg 之间按蒙版 alpha 线性插值，输出不透明 RGB32。
// =============================================================================

#include <QByteArray>
#include <QImage>
#include <QString>

class XuAsciiRenderer
{
public:
    // ---- 图集固定参数（改这里会破坏与其它语言版本的一致性，禁止随意改动）----
    static constexpr int kCellWidth = 4; // 每个字符格宽 4 像素
    static constexpr int kCellHeight = 8; // 每个字符格高 8 像素
    static constexpr int kMinColumns = 10; // 列数下限（与原版滑块一致）
    static constexpr int kMaxColumns = 800; // 列数上限（与原版滑块一致）
    static constexpr int kGlyphCount = 95; // 32..126 共 95 个可打印字符

    // 版本名，标题栏“关于”对话框共用，改一处即可全局生效。
    static QString styleName();
    // 版本说明长文本，介绍播放/帧率/显示/导出/长视频修复能力。
    static QString styleDetail();

    // 按字符格宽高比换算行数：rows = round(cols * srcH * cellW / (srcW * cellH))。
    // 源尺寸非法时返回 0，调用方据此显示“无图像”，同时避免除零崩溃。
    static int rowCount(int srcWidth, int srcHeight, int columns,
                        int cellWidth = kCellWidth, int cellHeight = kCellHeight);

    // 把任意尺寸的一帧 RGB 图像渲染成彩色字符画（预览、保存 PNG 都走这里）。
    // 内部先平滑缩放到“一格一像素”的小网格，再交给 renderGrid。
    static QImage render(const QImage& frame, int columns, bool fillBackground,
                         int cellWidth = kCellWidth, int cellHeight = kCellHeight);

    // 把已经是“列×行”的小网格渲染成字符画；导出视频时上游已给出网格，省一次缩放。
    static QImage renderGrid(const QImage& grid, int columns, int rows, bool fillBackground,
                             int cellWidth = kCellWidth, int cellHeight = kCellHeight);

    // 把一帧图像转成纯文本字符画（每格一个 ASCII 字符，行尾换行）。
    static QString textArt(const QImage& frame, int columns,
                           int cellWidth = kCellWidth, int cellHeight = kCellHeight);

    // 把“列×行”网格直接转成 TXT；避免二次缩放导致 TXT 与 PNG 构图不一致。
    static QString textArtGrid(const QImage& grid, int columns, int rows);

    // 把字符画转成 NV12 平面（Y 平面 + 交错 UV），供 Android MediaCodec 编码使用。
    // 编码器要求宽高对齐到 16，超出部分用边缘像素复制填充，避免出现绿边。
    static QByteArray toNv12(const QImage& image, int alignedWidth, int alignedHeight);
};

#endif // XU_RENDERER_H