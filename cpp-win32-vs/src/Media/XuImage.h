/* ============================================================================
 * XuImage.h —— 徐某 Win32 版图片读写（GDI+ 实现，零第三方依赖）
 *
 * 为什么用 GDI+ 而不是自己写解码器：gdiplus.dll 是 Windows 自带组件（XP 之后一直在），
 * 既能读 bmp/png/jpg/gif/tiff，也能把位图存成 PNG/JPEG（Bitmap::Save + 编码器 CLSID），
 * 于是本项目对外部库的依赖数为 0 —— 静态链接后单 exe 即可运行。
 * ==========================================================================*/
#ifndef XU_IMAGE_H
#define XU_IMAGE_H

#include "../Engine/XuAsciiEngine.h"

#include <string>

namespace xu
{
    // 初始化 GDI+（进程内只需一次，重复调用返回 true）。
    bool xuGdiplusStartup();

    // 关闭 GDI+（程序退出前调用一次；不调用也不影响功能，只是稍慢的清理）。
    void xuGdiplusShutdown();

    /* 读取图片文件为紧凑 RGB24（丢弃 alpha，统一成三通道）。
 * 支持 GDI+ 能识别的全部格式：bmp / png / jpg / jpeg / gif / tif / webp(视系统)。 */
    bool xuLoadImage(const std::wstring& path, XuImage& out);

    /* 把紧凑 RGB24 存成图片，按扩展名选择编码器：png → PNG，jpg/jpeg → JPEG。
 * 其它扩展名统一按 PNG 保存，保证“点保存就一定有文件”。 */
    bool xuSaveImage(const XuImage& img, const std::wstring& path);
} // namespace xu

#endif // XU_IMAGE_H