#ifndef XUASCII_H
#define XUASCII_H

// ============================================================================
// 徐某 ASCII 渲染引擎（Qt/C++ 版）
// 与 Python/Java/C#/C 等所有版本共用同一份 4×8 字符图集，算法逐行对齐原版 Xyx。
// 单文件发布：本模块不依赖任何外部数据文件，图集以字节数组形式链进可执行文件。
// ============================================================================

#include <QImage>
#include <QString>

namespace XuAscii
{
    // 字符格固定 4×8 像素；列数 10~800，与原版滑块范围一致。
    constexpr int kCellWidth = 4; // 字符格宽度（像素）
    constexpr int kCellHeight = 8; // 字符格高度（像素）
    constexpr int kMinColumns = 10; // 滑块最小值
    constexpr int kMaxColumns = 800; // 滑块最大值

    // 版本名，显示在标题栏和“关于”对话框；改一处即可全局生效。
    QString styleName();
    // 版本说明，列出播放、帧率、导出、长视频修复等能力。
    QString styleDetail();

    // 根据源图尺寸与字符格宽高比计算字符行数，保证画面比例不变。
    int rowCount(int srcWidth, int srcHeight, int columns,
                 int cellWidth = kCellWidth, int cellHeight = kCellHeight);

    // 把任意尺寸的源帧渲染成字符画（内部先平滑缩放到“列×行”网格）。
    QImage render(const QImage& frame, int columns,
                  int cellWidth = kCellWidth, int cellHeight = kCellHeight,
                  bool fillBackground = true);

    // 导出专用：输入已经是“列×行”的网格，跳过再次缩放，省一次采样。
    QImage renderGrid(const QImage& grid, int columns, int rows,
                      int cellWidth = kCellWidth, int cellHeight = kCellHeight,
                      bool fillBackground = true);

    // 把一帧源图转成纯文本字符画（每格一个 ASCII 字符），用于导出 TXT。
    QString textArt(const QImage& frame, int columns,
                    int cellWidth = kCellWidth, int cellHeight = kCellHeight);

    // 直接把“列×行”网格转成 TXT；播放帧已是网格，避免二次缩放导致行列数错误。
    QString textArtGrid(const QImage& grid, int columns, int rows);
}

#endif // XUASCII_H