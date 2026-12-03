/* ============================================================================
 * XuAsciiEngine.h —— 徐某 ASCII 字符画渲染引擎（Win32 版）对外接口
 *
 * 为什么单独抽成一个模块：预览、保存 PNG/JPEG、导出 TXT、导出视频四条路径
 * 必须使用“同一份”渲染算法，才能保证“屏幕上看到的”和“导出文件里的”逐像素一致。
 * 这里只做纯计算，不碰任何窗口、GDI+、ffmpeg，因此可以被界面线程和导出线程同时调用
 * （引擎内部没有任何可变全局状态，图集是只读常量）。
 *
 * 用到的知识：Rec.709 亮度公式、字符墨量(coverage)排序查表、双线性缩放、
 * 以及“背景色反解”这个把平均亮度还原成底色的小技巧，全部照抄原版 task6_3 的 Xyx 类。
 * ==========================================================================*/
#ifndef XU_ASCII_ENGINE_H
#define XU_ASCII_ENGINE_H

#include <cstdint>
#include <string>
#include <vector>

namespace xu
{
    // 字符格固定 4×8 像素，与 SPEC 第 2 节、原版 task6_3 完全一致。
    constexpr int kCellW = 4;
    constexpr int kCellH = 8;
    // 列数范围，与界面滑块一致（10~800，默认 300）。
    constexpr int kMinColumns = 10;
    constexpr int kMaxColumns = 800;
    // 可打印 ASCII 字符个数：32..126 共 95 个。
    constexpr int kGlyphCount = 95;
    // 图集字节总数：95*32 蒙版 + 95 字符顺序 + 256 查找表。
    constexpr int kAtlasBytes = kGlyphCount * kCellW * kCellH + kGlyphCount + 256;

    /* 一张紧凑的 RGB24 位图。为什么不用 GDI/GDI+ 的位图对象：
 * 渲染、导出、命令行都在不同线程里跑，裸内存最容易传递，也最容易和 ffmpeg 的
 * rawvideo 管道对接（管道里就是一帧 rows*cols*3 字节）。 */
    struct XuImage
    {
        int width = 0; // 宽（像素）
        int height = 0; // 高（像素）
        std::vector<unsigned char> rgb; // 紧凑 RGB 三通道，长度 = width*height*3

        // 是否为空图：宽高非法或缓冲为空都算空，调用方据此显示“无图像”。
        bool empty() const { return width <= 0 || height <= 0 || rgb.empty(); }
        // 字节数，导出/写入时用于校验长度。
        size_t bytes() const { return rgb.size(); }
    };

    // 图集（只读）。蒙版、字符顺序、亮度查找表都来自内嵌的 3391 字节 blob。
    struct XuAtlas
    {
        float mask[kGlyphCount][kCellH][kCellW]; // 每个字符 4×8 的 alpha 蒙版，已归一化到 0~1
        char order[kGlyphCount + 1]; // 按墨量升序排列的字符（末尾补 0 便于当字符串用）
        unsigned char lookup[256]; // 亮度 0~255 → 字符序号
        float coverage[kGlyphCount]; // 每个字符的墨量（蒙版均值），用于反解背景色
    };

    // 取得全局唯一的只读图集；第一次调用时从内嵌 blob 解码，之后直接返回引用（线程安全）。
    const XuAtlas& xuAtlas();

    // 版本名：标题栏、状态栏、关于框共用，改一处即可全局生效。
    const char* xuStyleName();
    // 版本详细说明（关于框正文），与原版一致的播放/导出能力介绍。
    const char* xuStyleDetail();

    /* 按字符格宽高比换算字符行数：rows = round(cols * srcH * cellW / (srcW * cellH))。
 * 这是“画面比例始终不变”的唯一来源，预览、TXT、导出视频都调用它。 */
    int xuRowCount(int srcW, int srcH, int columns, int cellW = kCellW, int cellH = kCellH);

    // 双线性缩放：把任意图缩到指定尺寸（对应 Qt 的 SmoothTransformation / PIL 的 BILINEAR）。
    XuImage xuResizeBilinear(const XuImage& src, int dstW, int dstH);

    /* 把“列×行”的小网格（每像素一个字符格）渲染成 cols*cellW × rows*cellH 的字符画。
 * grid 必须是紧凑 RGB24，长度 = columns*rows*3；参数不合法时返回空图。 */
    XuImage xuRenderGrid(const unsigned char* grid, int columns, int rows,
                         int cellW = kCellW, int cellH = kCellH, bool fillBackground = true);

    /* 把任意尺寸的 RGB 帧渲染成字符画：先双线性缩到 列×行，再走 xuRenderGrid。
 * 预览与“保存 PNG”走这里。 */
    XuImage xuRender(const XuImage& frame, int columns,
                     int cellW = kCellW, int cellH = kCellH, bool fillBackground = true);

    // 把任意尺寸的 RGB 帧转成纯文本字符画（每个字符格一个 ASCII 字符，行末换行）。
    std::string xuTextArt(const XuImage& frame, int columns,
                          int cellW = kCellW, int cellH = kCellH);

    // 把已经是“列×行”的网格直接转成文本，避免二次缩放导致文字与图像错位。
    std::string xuTextArtGrid(const unsigned char* grid, int columns, int rows);
} // namespace xu

#endif // XU_ASCII_ENGINE_H