/* ============================================================================
 * XuUtil.cpp —— 徐某 Win32 版公共小工具实现
 *
 * 全部基于 Win32 API（kernel32），不引入 <filesystem>，这样在 MinGW 下静态链接
 * 最省心（不会踩到 libstdc++fs / 异常处理差异的坑），行为也与 VS 编译结果一致。
 * ==========================================================================*/
#include "XuUtil.h"

// WIN32_LEAN_AND_MEAN 先定义，避免 windows.h 把 winsock1 等一堆用不到的头也拉进来。
#define WIN32_LEAN_AND_MEAN
#include <windows.h>    // Win32 基础 API：文件、路径、模块句柄
#include <cstdio>       // swprintf / snprintf
#include <cwchar>       // wcslen / wcscpy

namespace xu
{
    // UTF-8 → UTF-16。命令行参数、日志里都是 UTF-8，Win32 的 W 接口要 UTF-16。
    std::wstring xuWiden(const std::string& utf8)
    {
        // 空串直接返回空，省掉一次 API 调用。
        if (utf8.empty()) return std::wstring();
        // 先问需要多少个宽字符（失败时返回 0 表示编码非法）。
        int need = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), int(utf8.size()), nullptr, 0);
        // 需要长度 <= 0 说明转换失败，返回空串让调用方走错误分支。
        if (need <= 0) return std::wstring();
        // 按需要的长度开缓冲（+1 留给结尾 0）。
        std::wstring out(size_t(need), L'\0');
        // 真正转换；这里不做结尾补 0（std::wstring 自己管理长度）。
        MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), int(utf8.size()), &out[0], need);
        // 返回宽字符串。
        return out;
    }

    // UTF-16 → UTF-8。用于把宽路径交给 ffmpeg 命令行/写入日志文件。
    std::string xuNarrow(const std::wstring& wide)
    {
        // 空串快速返回。
        if (wide.empty()) return std::string();
        // 先算需要的字节数。
        int need = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), int(wide.size()),
                                       nullptr, 0, nullptr, nullptr);
        // 失败返回空串。
        if (need <= 0) return std::string();
        // 开缓冲。
        std::string out(size_t(need), '\0');
        // 实际转换。
        WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), int(wide.size()),
                            &out[0], need, nullptr, nullptr);
        // 返回 UTF-8 结果。
        return out;
    }

    // 取 exe 所在目录：单文件发行包解压出的运行时目录里就有 ffmpeg 子目录。
    std::wstring xuExeDir()
    {
        // MAX_PATH 够用，但用 1024 更保险（长路径场景）。
        wchar_t buf[1024];
        // GetModuleFileNameW 返回实际写入的字符数，0 表示失败。
        DWORD n = GetModuleFileNameW(nullptr, buf, 1024);
        // 失败或截断时返回空串。
        if (n == 0 || n >= 1024) return std::wstring();
        // 转成 wstring 后去掉文件名部分。
        return xuDirOf(std::wstring(buf, n));
    }

    // 取目录部分：从末尾往前找第一个反斜杠或正斜杠。
    std::wstring xuDirOf(const std::wstring& path)
    {
        // 找最后一个反斜杠。
        size_t p = path.find_last_of(L"\\/");
        // 没找到说明是纯文件名，没有目录部分。
        if (p == std::wstring::npos) return std::wstring();
        // 截断到分隔符之前（保留盘符形式 "C:"）。
        return path.substr(0, p);
    }

    // 取文件名部分（含扩展名）。
    std::wstring xuFileNameOf(const std::wstring& path)
    {
        // 找最后一个分隔符。
        size_t p = path.find_last_of(L"\\/");
        // 没有分隔符，整个就是文件名。
        if (p == std::wstring::npos) return path;
        // 取分隔符之后的部分。
        return path.substr(p + 1);
    }

    // 取小写扩展名（不含点），便于统一比较 ".PNG" / ".png"。
    std::wstring xuExtLower(const std::wstring& path)
    {
        // 找最后一个点，注意要在最后一个分隔符之后找，避免 "a.b\c" 这种误判。
        size_t slash = path.find_last_of(L"\\/");
        // 搜索起点：有分隔符就从分隔符后开始找点。
        size_t start = (slash == std::wstring::npos) ? 0 : slash + 1;
        // 在该范围内找点。
        size_t dot = path.find_last_of(L'.');
        // 没有点，或点位于分隔符之前（说明点在目录名里），当作没有扩展名。
        if (dot == std::wstring::npos || dot < start) return std::wstring();
        // 取点后面的部分。
        std::wstring ext = path.substr(dot + 1);
        // 统一转小写，方便扩展名比较。
        for (wchar_t& c : ext)
        {
            // 只处理 ASCII 大写字母，足够覆盖 png/jpg/bmp 等。
            if (c >= L'A' && c <= L'Z') c = wchar_t(c - L'A' + L'a');
        }
        // 返回小写扩展名。
        return ext;
    }

    // 去掉扩展名。
    std::wstring xuStripExt(const std::wstring& path)
    {
        // 只在文件名范围内找点。
        size_t slash = path.find_last_of(L"\\/");
        // 起点的处理同上。
        size_t start = (slash == std::wstring::npos) ? 0 : slash + 1;
        // 找最后一个点。
        size_t dot = path.find_last_of(L'.');
        // 没有点或点在目录名里，原样返回。
        if (dot == std::wstring::npos || dot < start) return path;
        // 截到点之前。
        return path.substr(0, dot);
    }

    // 拼路径：目录为空就直接返回名字，否则补一个反斜杠。
    std::wstring xuJoinPath(const std::wstring& dir, const std::wstring& name)
    {
        // 目录为空：直接用名字（相对路径）。
        if (dir.empty()) return name;
        // 取目录最后一个字符，判断是否已经是分隔符。
        wchar_t last = dir.back();
        // 已经是分隔符就不再补，避免出现双反斜杠。
        if (last == L'\\' || last == L'/') return dir + name;
        // 常规情况：目录 + 反斜杠 + 名字。
        return dir + L"\\" + name;
    }

    // 路径是否存在（文件和目录都算）。
    bool xuPathExists(const std::wstring& path)
    {
        // 空路径直接判不存在。
        if (path.empty()) return false;
        // GetFileAttributesW 返回 INVALID 表示不存在（或无权访问，同样按不存在处理）。
        return GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES;
    }

    // 是否是目录。
    bool xuIsDir(const std::wstring& path)
    {
        // 取属性。
        DWORD attr = GetFileAttributesW(path.c_str());
        // 无效属性或没有 DIRECTORY 位，都不是目录。
        return attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY) != 0;
    }

    // 是否是普通文件（存在且不是目录）。
    bool xuIsFile(const std::wstring& path)
    {
        // 取属性。
        DWORD attr = GetFileAttributesW(path.c_str());
        // 必须存在且不是目录。
        return attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY) == 0;
    }

    // 递归建目录：逐级截断调用 CreateDirectoryW，已存在视为成功。
    bool xuMakeDirs(const std::wstring& dir)
    {
        // 空目录名视为成功（无需创建）。
        if (dir.empty()) return true;
        // 已经是目录，直接成功。
        if (xuIsDir(dir)) return true;
        // 拷贝一份用于逐级截断，避免改动调用方数据。
        std::wstring tmp = dir;
        // 从第 2 个字符开始扫描（跳过盘符 "C:" 的冒号）。
        for (size_t i = 1; i < tmp.size(); ++i)
        {
            // 遇到分隔符就把这一级目录建出来。
            if (tmp[i] == L'\\' || tmp[i] == L'/')
            {
                // 暂存分隔符并截断成前缀。
                wchar_t save = tmp[i];
                // 截断字符串。
                tmp[i] = L'\0';
                // 建这一级（已存在会失败，忽略即可）。
                CreateDirectoryW(tmp.c_str(), nullptr);
                // 恢复分隔符继续后面的扫描。
                tmp[i] = save;
            }
        }
        // 建最后一级。
        if (CreateDirectoryW(tmp.c_str(), nullptr)) return true;
        // 最后一级可能刚好被别的线程建好，再查一次属性。
        return xuIsDir(dir);
    }

    // 取系统临时目录。
    std::wstring xuTempDir()
    {
        // 1024 个字符足够放临时路径。
        wchar_t buf[1024];
        // 查询临时目录。
        DWORD n = GetTempPathW(1024, buf);
        // 查询失败时退化到当前目录。
        if (n == 0 || n >= 1024) return L".";
        // 去掉结尾的反斜杠，方便后面用 xuJoinPath 拼接。
        std::wstring out(buf, n);
        // 结尾反斜杠剥离。
        while (!out.empty() && (out.back() == L'\\' || out.back() == L'/')) out.pop_back();
        // 空串兜底成当前目录。
        return out.empty() ? std::wstring(L".") : out;
    }

    // 生成 n 位十六进制随机码（用于临时文件名）。
    std::wstring xuRandomHex(int n)
    {
        // 取系统高精度计数器 + 进程号 + tick 混合，避免同一毫秒内重复。
        LARGE_INTEGER counter;
        // 读取性能计数器。
        QueryPerformanceCounter(&counter);
        // 混入当前进程 ID，跨进程也不撞名。
        unsigned long long seed = (unsigned long long)counter.QuadPart
            ^ ((unsigned long long)GetCurrentProcessId() << 32)
            ^ (unsigned long long)GetTickCount64();
        // 结果字符串。
        std::wstring out;
        // 十六进制字符表。
        static const wchar_t* hex = L"0123456789abcdef";
        // 逐位生成。
        for (int i = 0; i < n; ++i)
        {
            // 简易 LCG 递推，够随机也够快，不追求密码学强度。
            seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
            // 取高位做索引，低位随机性差。
            out.push_back(hex[(seed >> 60) & 0xF]);
        }
        // 返回随机码。
        return out;
    }

    // 同名自动加序号：这是 SPEC 里“绝不覆盖”的强制要求。
    std::wstring xuUniquePath(const std::wstring& path)
    {
        // 目标不存在，直接用它。
        if (!xuPathExists(path)) return path;
        // 拆出“去掉扩展名的基名”和扩展名。
        const std::wstring base = xuStripExt(path);
        // 扩展名（保留点）。
        std::wstring ext;
        // 原路径长度比基名长，说明确实有扩展名。
        if (base.size() < path.size()) ext = path.substr(base.size());
        // 从 _1 开始试到 _9999。
        for (int i = 1; i < 10000; ++i)
        {
            // 候选路径：基名_序号 + 扩展名。
            std::wstring cand = base + L"_" + std::to_wstring(i) + ext;
            // 找到第一个不存在的就返回。
            if (!xuPathExists(cand)) return cand;
        }
        // 极端情况（几千个同名文件）用随机码兜底，保证一定不覆盖。
        return base + L"_" + xuRandomHex(8) + ext;
    }

    // 数字格式化：状态栏与对话框里显示时长/百分比用。
    std::wstring xuFormatDouble(double v, int decimals)
    {
        // 缓冲够放一个 double。
        wchar_t buf[64];
        // 按指定小数位拼格式串。
        _snwprintf(buf, 63, L"%.*f", decimals, v);
        // 手工补结尾 0，_snwprintf 在截断时不保证。
        buf[63] = L'\0';
        // 转成 wstring 返回。
        return std::wstring(buf);
    }

    // 读文件末尾：ffmpeg 的报错在这里，展示给用户定位问题。
    std::string xuTailOfFile(const std::wstring& path, size_t limit)
    {
        // 打开文件只读。
        HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                               nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        // 打不开就返回“无详细信息”，不抛错（这本身只是辅助信息）。
        if (h == INVALID_HANDLE_VALUE) return "no detail";
        // 取文件大小，决定从哪里开始读。
        LARGE_INTEGER size;
        // 查询大小。
        GetFileSizeEx(h, &size);
        // 计算读取起点：只读最后 limit 字节。
        LONGLONG start = size.QuadPart > (LONGLONG)limit ? size.QuadPart - (LONGLONG)limit : 0;
        // 定位到起点。
        LARGE_INTEGER pos;
        // 64 位赋值。
        pos.QuadPart = start;
        // 移动文件指针。
        SetFilePointerEx(h, pos, nullptr, FILE_BEGIN);
        // 读缓冲。
        std::string buf;
        // 按剩余长度分配。
        buf.resize(size_t(size.QuadPart - start));
        // 实际读到的字节数。
        DWORD got = 0;
        // 读一次就够（长度已限制）。
        if (!buf.empty()) ReadFile(h, &buf[0], DWORD(buf.size()), &got, nullptr);
        // 关闭句柄。
        CloseHandle(h);
        // 截到实际长度。
        buf.resize(got);
        // 去掉首尾空白，展示更干净。
        while (!buf.empty() && (buf.back() == '\n' || buf.back() == '\r' || buf.back() == ' ')) buf.pop_back();
        // 空内容时给一句说明。
        return buf.empty() ? std::string("no detail") : buf;
    }

    // 删除文件：清理临时产物，失败也要继续（不能因为清理失败掩盖真正错误）。
    void xuRemoveFile(const std::wstring& path)
    {
        // 空路径直接返回。
        if (path.empty()) return;
        // DeleteFileW 失败时忽略（文件可能本来就不存在）。
        DeleteFileW(path.c_str());
    }
} // namespace xu