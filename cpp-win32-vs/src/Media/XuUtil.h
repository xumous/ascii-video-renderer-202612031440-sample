/* ============================================================================
 * XuUtil.h —— 徐某 Win32 版公共小工具（字符串编码、路径、目录、随机名）
 *
 * 为什么单独一个文件：C++ 里 UTF-8（命令行、日志、错误信息）和 UTF-16
 * （Win32 的 W 系列 API）之间要反复转换，路径拼接、同名自动改名也被多处使用。
 * 集中实现一次，界面层、媒体层、导出层就都只调用这些函数，不会出现各写一套的乱象。
 * ==========================================================================*/
#ifndef XU_UTIL_H
#define XU_UTIL_H

#include <string>
#include <vector>

namespace xu
{
    // UTF-8 字符串转 UTF-16 宽字符串（Win32 的 W 系列 API 需要）。失败返回空串。
    std::wstring xuWiden(const std::string& utf8);

    // UTF-16 宽字符串转 UTF-8。用于把宽路径写进日志、拼命令行给命令行工具。
    std::string xuNarrow(const std::wstring& wide);

    // 取当前进程 exe 所在目录（不带结尾反斜杠）；失败返回空串。
    std::wstring xuExeDir();

    // 取路径的目录部分（不含结尾反斜杠）；没有分隔符时返回空串。
    std::wstring xuDirOf(const std::wstring& path);

    // 取路径的文件名部分（含扩展名）。
    std::wstring xuFileNameOf(const std::wstring& path);

    // 取小写扩展名（不含点）；没有扩展名时返回空串。
    std::wstring xuExtLower(const std::wstring& path);

    // 去掉扩展名后的路径（"a\b.mp4" → "a\b"）。
    std::wstring xuStripExt(const std::wstring& path);

    // 路径拼接：自动补一个反斜杠，已存在则不重复补。
    std::wstring xuJoinPath(const std::wstring& dir, const std::wstring& name);

    // 文件或目录是否存在。
    bool xuPathExists(const std::wstring& path);

    // 是否是已存在的目录。
    bool xuIsDir(const std::wstring& path);

    // 是否是可读的普通文件。
    bool xuIsFile(const std::wstring& path);

    // 递归创建目录（已存在视为成功）。
    bool xuMakeDirs(const std::wstring& dir);

    // 取系统临时目录（不带结尾反斜杠，去掉可能的短路径 ~1）。
    std::wstring xuTempDir();

    // 生成 n 位十六进制随机码，用于临时文件名，避免并发导出相互覆盖。
    std::wstring xuRandomHex(int n);

    /* 目标已存在时自动追加 _1、_2…（SPEC 强制要求：绝不覆盖同名文件）。
 * 全部候选都被占用时用随机码兜底，保证一定返回一个不存在的路径。 */
    std::wstring xuUniquePath(const std::wstring& path);

    // 把 double 格式化成指定小数位的宽字符串（状态栏/对话框里的时长、百分比）。
    std::wstring xuFormatDouble(double v, int decimals);

    // 截取日志文件末尾若干字节并转成 UTF-8，用于把 ffmpeg 的报错展示给用户。
    std::string xuTailOfFile(const std::wstring& path, size_t limit = 400);

    // 删除文件（失败不抛错，清理临时文件时用）。
    void xuRemoveFile(const std::wstring& path);
} // namespace xu

#endif // XU_UTIL_H