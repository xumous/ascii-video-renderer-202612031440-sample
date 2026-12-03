/* ============================================================================
 * XuImage.cpp —— 徐某 Win32 版图片读写实现（GDI+）
 *
 * 关键知识点：
 *   * GdiplusStartup 必须在任何 GDI+ 调用之前执行，否则 GDI+ 函数直接返回错误；
 *   * GDI+ 的 Bitmap::LockBits 可以把源图“转换成指定像素格式”后再取像素，所以
 *     我们直接要求 24bppRGB，省掉手工处理调色板/alpha 的麻烦；
 *   * Scan0 + Stride 的扫描行可能带对齐填充，因此必须逐行拷贝，不能整块 memcpy；
 *   * 保存时通过 MimeType 查找编码器 CLSID，PNG/JPEG 都是系统自带编码器。
 * ==========================================================================*/
#include "XuImage.h"
#include "XuUtil.h"

// WIN32_LEAN_AND_MEAN 降低编译时间，也避免和 gdiplus.h 里的定义冲突。
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
// PROPID（GDI+ 属性项 ID）定义在 propidl.h 里，且必须排在 gdiplus.h 之前，
// 否则 MinGW 的 gdiplus 头会因为找不到 PROPID 直接编译失败（经典坑）。
#include <propidl.h>
#include <gdiplus.h>     // Windows 自带 GDI+ 头文件（MinGW 与 VS 都提供）

#include <cstring>       // memset / memcpy
#include <vector>        // 编码器信息缓冲

// 链接 gdiplus 的库名由编译命令里的 -lgdiplus 指定，源码不需要 #pragma comment。

namespace xu
{
    namespace
    {
        // GDI+ 的令牌：Startup 时得到，Shutdown 时使用。
        ULONG_PTR g_gdiplusToken = 0;
        // 是否已经成功初始化，避免重复 Startup。
        bool g_gdiplusReady = false;

        /* 按 MIME 类型查找系统图片编码器的 CLSID（GDI+ 的标准做法）。
 * 返回 0 表示找到，-1 表示系统里没有对应编码器。 */
        int findEncoderClsid(const wchar_t* mime, CLSID* clsid)
        {
            // 先取编码器数量与信息结构所需字节数。
            UINT num = 0, size = 0;
            // 第一次调用只取尺寸。
            Gdiplus::GetImageEncodersSize(&num, &size);
            // 尺寸为 0 说明系统没有可用编码器（极罕见）。
            if (size == 0 || num == 0) return -1;
            // 按尺寸开缓冲，ImageCodecInfo 是变长数组，必须字节缓冲承接。
            std::vector<unsigned char> buf(size);
            // 强转成编码器信息数组。
            Gdiplus::ImageCodecInfo* codecs = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buf.data());
            // 取全部编码器信息。
            Gdiplus::GetImageEncoders(num, size, codecs);
            // 逐个比对 MIME 类型。
            for (UINT i = 0; i < num; ++i)
            {
                // MimeType 是宽字符串，例如 L"image/png"。
                if (codecs[i].MimeType && wcscmp(codecs[i].MimeType, mime) == 0)
                {
                    // 命中就拷出 CLSID，保存时用它。
                    *clsid = codecs[i].Clsid;
                    // 返回成功。
                    return 0;
                }
            }
            // 没找到对应编码器。
            return -1;
        }
    } // namespace

    // 初始化 GDI+：进程内只需要一次。
    bool xuGdiplusStartup()
    {
        // 已经初始化过就直接返回成功（可被多处无脑调用）。
        if (g_gdiplusReady) return true;
        // 启动参数：不要后台线程，退出时不做额外清理，最省事也最稳。
        Gdiplus::GdiplusStartupInput input;
        // 真正启动 GDI+，成功返回 Ok（0）。
        Gdiplus::Status st = Gdiplus::GdiplusStartup(&g_gdiplusToken, &input, nullptr);
        // 成功则置标记。
        if (st == Gdiplus::Ok) g_gdiplusReady = true;
        // 返回是否成功。
        return g_gdiplusReady;
    }

    // 关闭 GDI+：注意必须先释放所有 GDI+ 对象（本项目在窗口销毁后才调用）。
    void xuGdiplusShutdown()
    {
        // 没初始化过就无需关闭。
        if (!g_gdiplusReady) return;
        // 关闭 GDI+。
        Gdiplus::GdiplusShutdown(g_gdiplusToken);
        // 清标记，允许再次初始化（自检里会反复进出）。
        g_gdiplusReady = false;
        // 令牌清零。
        g_gdiplusToken = 0;
    }

    // 读图片：统一转成紧凑 RGB24。
    bool xuLoadImage(const std::wstring& path, XuImage& out)
    {
        // 先确保 GDI+ 可用，否则后面全部失败。
        if (!xuGdiplusStartup()) return false;
        // 用 GDI+ 从文件创建位图，第二个参数 FALSE 表示不做颜色校正（更快）。
        Gdiplus::Bitmap* src = Gdiplus::Bitmap::FromFile(path.c_str(), FALSE);
        // 创建失败（文件不存在/格式不支持）直接返回 false。
        if (!src) return false;
        // 再查一次状态，GDI+ 有些错误只在 GetLastStatus 里体现。
        if (src->GetLastStatus() != Gdiplus::Ok)
        {
            // 释放资源，避免泄漏。
            delete src;
            // 返回失败，由调用方提示“无法读取图片”。
            return false;
        }
        // 取原始宽高（UINT，正常图片不会超过 int 范围）。
        const UINT w = src->GetWidth();
        // 取原始高度。
        const UINT h = src->GetHeight();
        // 宽高为 0 说明文件损坏。
        if (w == 0 || h == 0)
        {
            // 释放后返回失败。
            delete src;
            // 失败退出。
            return false;
        }
        // 准备输出图尺寸。
        out.width = static_cast<int>(w);
        // 准备输出图高度。
        out.height = static_cast<int>(h);
        // 分配紧凑 RGB 缓冲（w*h*3）。
        out.rgb.assign(size_t(w) * size_t(h) * 3, 0);
        // 锁定区域：整张图。
        Gdiplus::Rect rect(0, 0, INT(w), INT(h));
        // 像素数据描述结构。
        Gdiplus::BitmapData data;
        // 清零，避免 UnlockBits 用到未初始化字段。
        std::memset(&data, 0, sizeof(data));
        // 以“读 + 24bppRGB”锁定：GDI+ 会自动把调色板/32 位图转成 24 位，省掉手工转换。
        Gdiplus::Status st = src->LockBits(&rect, Gdiplus::ImageLockModeRead,
                                           PixelFormat24bppRGB, &data);
        // 锁失败时尝试 32bppARGB（极少数带 alpha 的图只支持这种锁定方式）。
        bool use32 = false;
        // 第一种方式失败就换第二种。
        if (st != Gdiplus::Ok)
        {
            // 清结构再试。
            std::memset(&data, 0, sizeof(data));
            // 以 32 位 ARGB 锁定。
            st = src->LockBits(&rect, Gdiplus::ImageLockModeRead,
                               PixelFormat32bppARGB, &data);
            // 记录成功的是 32 位格式。
            use32 = (st == Gdiplus::Ok);
        }
        // 两种方式都失败，释放位图并返回失败。
        if (st != Gdiplus::Ok)
        {
            // 释放 GDI+ 位图。
            delete src;
            // 返回失败。
            return false;
        }
        // 源图每行字节数（可能含对齐填充，必须按它跨行）。
        const int stride = data.Stride;
        // 逐行拷贝。
        for (UINT y = 0; y < h; ++y)
        {
            // 源行首指针：Scan0 加上 y 行的步长（stride 可能为负，用有符号运算）。
            const unsigned char* srcRow =
                reinterpret_cast<const unsigned char*>(data.Scan0) + ptrdiff_t(y) * ptrdiff_t(stride);
            // 目标行首指针。
            unsigned char* dstRow = out.rgb.data() + size_t(y) * size_t(w) * 3;
            // 24 位：GDI+ 的 24bppRGB 在内存里实际是 B,G,R 顺序（这是 GDI+ 的经典坑），
            // 必须逐像素交换 R/B，否则整幅图红蓝互换。
            if (!use32)
            {
                // 逐像素转换。
                for (UINT x = 0; x < w; ++x)
                {
                    // 源像素（B,G,R）。
                    const unsigned char* p = srcRow + size_t(x) * 3;
                    // 目标像素（R,G,B）。
                    dstRow[size_t(x) * 3 + 0] = p[2]; // R
                    // 绿通道原样。
                    dstRow[size_t(x) * 3 + 1] = p[1]; // G
                    // 蓝通道。
                    dstRow[size_t(x) * 3 + 2] = p[0]; // B
                }
            }
            else
            {
                // 32 位需要丢掉 alpha 通道，逐像素取前三个字节。
                for (UINT x = 0; x < w; ++x)
                {
                    // 源像素（BGRA 顺序，GDI+ 的 32bppARGB 实际内存是 BGRA）。
                    const unsigned char* p = srcRow + size_t(x) * 4;
                    // GDI+ 内部字节序是 BGRA，所以 B、G、R 分别是 p[0]、p[1]、p[2]。
                    dstRow[size_t(x) * 3 + 0] = p[2]; // R
                    // 绿通道。
                    dstRow[size_t(x) * 3 + 1] = p[1]; // G
                    // 蓝通道。
                    dstRow[size_t(x) * 3 + 2] = p[0]; // B
                }
            }
        }
        // 解锁像素。
        src->UnlockBits(&data);
        // 释放源位图。
        delete src;
        // 读取成功。
        return true;
    }

    // 存图片：按扩展名选 PNG 或 JPEG。
    bool xuSaveImage(const XuImage& img, const std::wstring& path)
    {
        // 空图不保存，避免生成 0 字节文件。
        if (img.empty() || path.empty()) return false;
        // 确保 GDI+ 已初始化。
        if (!xuGdiplusStartup()) return false;
        // 取小写扩展名判断编码器。
        const std::wstring ext = xuExtLower(path);
        // jpg/jpeg 走 JPEG，其余一律 PNG（无损、支持透明，最保险）。
        const bool isJpeg = (ext == L"jpg" || ext == L"jpeg");
        // 目标 MIME 类型。
        const wchar_t* mime = isJpeg ? L"image/jpeg" : L"image/png";
        // 编码器 CLSID。
        CLSID clsid;
        // 查找编码器，找不到就失败。
        if (findEncoderClsid(mime, &clsid) != 0) return false;
        // 用外部缓冲直接构造 GDI+ 位图（24bppRGB，行步长 = width*3，无对齐填充）。
        // 注意：GDI+ 的 24bppRGB 内存布局是 B,G,R，所以必须先把 RGB 转成 BGR 再交给它，
        // 否则存出来的图红蓝互换（这是 GDI+ 最经典的坑）。
        std::vector<unsigned char> bgr(img.rgb.size());
        // 逐像素交换 R/B。
        for (size_t i = 0; i + 2 < img.rgb.size(); i += 3)
        {
            // GDI+ 期望的字节序：B 在前。
            bgr[i + 0] = img.rgb[i + 2];
            // 绿通道不变。
            bgr[i + 1] = img.rgb[i + 1];
            // R 放在最后。
            bgr[i + 2] = img.rgb[i + 0];
        }
        // 构造位图（外部缓冲，不拷贝，所以 bgr 必须活到 Save 结束）。
        Gdiplus::Bitmap bmp(img.width, img.height, img.width * 3,
                            PixelFormat24bppRGB,
                            reinterpret_cast<BYTE*>(bgr.data()));
        // 构造失败（参数非法）时返回失败。
        if (bmp.GetLastStatus() != Gdiplus::Ok) return false;
        // 编码参数：JPEG 用质量 92，PNG 不需要参数。
        Gdiplus::EncoderParameters params;
        // 参数个数。
        params.Count = 1;
        // JPEG 质量值（0~100），92 在体积与画质之间比较均衡。
        ULONG quality = 92;
        // 参数项：质量。
        params.Parameter[0].Guid = Gdiplus::EncoderQuality;
        // 参数类型是长整数。
        params.Parameter[0].Type = Gdiplus::EncoderParameterValueTypeLong;
        // 一个值。
        params.Parameter[0].NumberOfValues = 1;
        // 指向质量值。
        params.Parameter[0].Value = &quality;
        // 保存：JPEG 传参数，PNG 传空。
        Gdiplus::Status st = bmp.Save(path.c_str(), &clsid, isJpeg ? &params : nullptr);
        // 返回是否成功。
        return st == Gdiplus::Ok;
    }
} // namespace xu