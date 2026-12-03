/*
 * 徐某单文件启动器（SFX，自解压外壳）—— 所有“必须释放才能运行”的语言版本共用。
 *
 * 设计目标（对应用户要求）：
 *   1. 最终交付只有一个 exe；
 *   2. 运行时的所有释放动作只能发生在“单文件 exe 同级目录下新建的、名字不同的文件夹”里；
 *   3. 解压完成后启动真正的程序，并把命令行参数原样传进去。
 *
 * 发行包格式（追加在启动器 exe 末尾）：
 *   [若干文件]  每个文件 = uint16 路径长度 + 路径(UTF-8) + uint64 长度 + 数据
 *   [152 字节尾部] 魔数 "XUPAYLD2" + 入口文件名(128 字节 UTF-8) + 偏移(uint64) + 总长(uint64)
 * 解压目录：<exe 去扩展名>_runtime
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* 在文件末尾读取固定 152 字节尾部；读取失败返回 0。 */
static int read_footer(HANDLE file, uint64_t fileSize, char* entry, uint64_t* offset, uint64_t* size)
{
    if (fileSize < 152) return 0; /* 文件太小，不可能是发行包 */
    LARGE_INTEGER pos;
    pos.QuadPart = (LONGLONG)(fileSize - 152); /* 尾部起始位置 */
    if (!SetFilePointerEx(file, pos, NULL, FILE_BEGIN)) return 0;
    unsigned char buf[152];
    DWORD got = 0; /* 读缓冲 */
    if (!ReadFile(file, buf, 152, &got, NULL) || got != 152) return 0;
    if (memcmp(buf, "XUPAYLD2", 8) != 0) return 0; /* 魔数不符：不是发行包 */
    memcpy(entry, buf + 8, 128); /* 入口文件名 */
    entry[127] = 0; /* 防御性截断 */
    memcpy(offset, buf + 136, 8); /* 负载偏移 */
    memcpy(size, buf + 144, 8); /* 负载长度 */
    return 1;
}

/* 递归创建目录（逐级 CreateDirectory，已存在则忽略）。 */
static void ensure_dir(const wchar_t* path)
{
    wchar_t tmp[MAX_PATH * 2]; /* 临时路径缓冲 */
    wcsncpy(tmp, path, MAX_PATH * 2 - 1);
    tmp[MAX_PATH * 2 - 1] = 0;
    for (wchar_t* p = tmp + 1; *p; ++p) /* 从第二个字符开始扫描 */
    {
        if (*p == L'\\' || *p == L'/') /* 遇到分隔符 */
        {
            wchar_t save = *p;
            *p = 0; /* 临时截断 */
            CreateDirectoryW(tmp, NULL); /* 创建这一级 */
            *p = save; /* 恢复分隔符 */
        }
    }
    CreateDirectoryW(tmp, NULL); /* 创建最后一级 */
}

/* UTF-8 转宽字符；失败返回 0。 */
static int utf8_to_wide(const char* in, wchar_t* out, int outCount)
{
    int n = MultiByteToWideChar(CP_UTF8, 0, in, -1, out, outCount);
    if (n <= 0) return 0;
    return 1;
}

/* 把 src 文件从 offset 开始的 size 字节解压到 destDir/relative。 */
static int extract_one(HANDLE src, uint64_t offset, uint64_t size,
                       const wchar_t* destDir, const char* relative)
{
    wchar_t relW[MAX_PATH * 2]; /* 宽字符相对路径 */
    if (!utf8_to_wide(relative, relW, MAX_PATH * 2)) return 0;
    /* 统一把正斜杠换成反斜杠：不然最后一级目录不会被 ensure_dir 创建。 */
    for (wchar_t* p = relW; *p; ++p)
        if (*p == L'/') *p = L'\\';
    wchar_t full[MAX_PATH * 4]; /* 完整目标路径 */
    _snwprintf(full, MAX_PATH * 4 - 1, L"%s\\%s", destDir, relW);
    full[MAX_PATH * 4 - 1] = 0;
    wchar_t dirPart[MAX_PATH * 4]; /* 目标所在目录 */
    wcscpy(dirPart, full); /* 复制 */
    wchar_t* slash = wcsrchr(dirPart, L'\\'); /* 找最后分隔符 */
    if (slash)
    {
        *slash = 0;
        ensure_dir(dirPart);
    } /* 创建父目录 */
    HANDLE out = CreateFileW(full, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                             FILE_ATTRIBUTE_NORMAL, NULL); /* 覆盖写 */
    if (out == INVALID_HANDLE_VALUE) return 0;
    LARGE_INTEGER pos;
    pos.QuadPart = (LONGLONG)offset; /* 源偏移 */
    if (!SetFilePointerEx(src, pos, NULL, FILE_BEGIN))
    {
        CloseHandle(out);
        return 0;
    }
    unsigned char buf[65536]; /* 64KB 复制缓冲 */
    uint64_t left = size; /* 剩余字节 */
    while (left > 0)
    {
        DWORD want = (DWORD)(left > sizeof(buf) ? sizeof(buf) : left);
        DWORD got = 0, wrote = 0;
        if (!ReadFile(src, buf, want, &got, NULL) || got == 0) break;
        if (!WriteFile(out, buf, got, &wrote, NULL) || wrote != got) break;
        left -= got;
    }
    CloseHandle(out);
    return left == 0; /* 全部写完才算成功 */
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, PWSTR cmdLine, int show)
{
    (void)inst;
    (void)prev;
    (void)show; /* 未使用的参数 */
    wchar_t exePath[MAX_PATH * 2]; /* 自身路径 */
    DWORD n = GetModuleFileNameW(NULL, exePath, MAX_PATH * 2);
    if (n == 0 || n >= MAX_PATH * 2) return 1;
    HANDLE self = CreateFileW(exePath, GENERIC_READ, FILE_SHARE_READ, NULL,
                              OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (self == INVALID_HANDLE_VALUE) return 1;
    LARGE_INTEGER li;
    GetFileSizeEx(self, &li); /* 文件大小 */
    char entry[128] = {0};
    uint64_t offset = 0, size = 0;
    if (!read_footer(self, (uint64_t)li.QuadPart, entry, &offset, &size))
    {
        CloseHandle(self);
        MessageBoxW(NULL, L"发行包已损坏（缺少 XUPAYLD2 尾部）。", L"徐某 ASCII", MB_ICONERROR);
        return 1;
    }
    /* 计算解压目录：<exe 去扩展名>_runtime */
    wchar_t dataDir[MAX_PATH * 2];
    wcscpy(dataDir, exePath);
    wchar_t* dot = wcsrchr(dataDir, L'.'); /* 去扩展名 */
    if (dot) *dot = 0;
    wcscat(dataDir, L"_runtime");
    ensure_dir(dataDir);
    /* 解压标记：负载大小一致就跳过重复解压，加快第二次启动。 */
    wchar_t marker[MAX_PATH * 4];
    _snwprintf(marker, MAX_PATH * 4 - 1, L"%s\\.payload_%llu", dataDir,
               (unsigned long long)size);
    marker[MAX_PATH * 4 - 1] = 0;
    if (GetFileAttributesW(marker) == INVALID_FILE_ATTRIBUTES)
    {
        uint64_t cursor = offset; /* 当前读取位置 */
        uint64_t end = offset + size; /* 负载末尾 */
        int allOk = 1; /* 是否全部解压成功 */
        while (cursor + 10 <= end)
        {
            LARGE_INTEGER p;
            p.QuadPart = (LONGLONG)cursor;
            if (!SetFilePointerEx(self, p, NULL, FILE_BEGIN)) break;
            uint16_t nameLen = 0;
            uint64_t fileSize = 0;
            DWORD got = 0;
            if (!ReadFile(self, &nameLen, 2, &got, NULL) || got != 2) break;
            cursor += 2;
            if (nameLen == 0 || nameLen >= 1024) break; /* 路径长度异常 */
            char rel[1024] = {0}; /* 相对路径 */
            if (!ReadFile(self, rel, nameLen, &got, NULL) || got != nameLen) break;
            cursor += nameLen;
            if (!ReadFile(self, &fileSize, 8, &got, NULL) || got != 8) break;
            cursor += 8;
            if (cursor + fileSize > end) break; /* 越界说明包损坏 */
            if (!extract_one(self, cursor, fileSize, dataDir, rel))
                allOk = 0; /* 记录失败，最后不写完成标记 */
            cursor += fileSize;
        }
        if (allOk)
        {
            HANDLE m = CreateFileW(marker, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                                   FILE_ATTRIBUTE_NORMAL, NULL); /* 写完成标记 */
            if (m != INVALID_HANDLE_VALUE) CloseHandle(m);
        }
    }
    CloseHandle(self);
    /* 组装子进程命令行：入口 exe + 原命令行参数。 */
    wchar_t entryW[512]; /* 入口文件名（宽字符） */
    if (!utf8_to_wide(entry, entryW, 512))
    {
        MessageBoxW(NULL, L"发行包入口名无效。", L"徐某 ASCII", MB_ICONERROR);
        return 1;
    }
    wchar_t exeFull[MAX_PATH * 4];
    _snwprintf(exeFull, MAX_PATH * 4 - 1, L"%s\\%s", dataDir, entryW);
    exeFull[MAX_PATH * 4 - 1] = 0;
    if (GetFileAttributesW(exeFull) == INVALID_FILE_ATTRIBUTES)
    {
        MessageBoxW(NULL, L"解压后的程序缺失，请重新下载。", L"徐某 ASCII", MB_ICONERROR);
        return 1;
    }
    wchar_t command[MAX_PATH * 8]; /* 完整命令行 */
    _snwprintf(command, MAX_PATH * 8 - 1, L"\"%s\"", exeFull);
    command[MAX_PATH * 8 - 1] = 0;
    if (cmdLine && cmdLine[0])
    {
        wcscat(command, L" ");
        wcscat(command, cmdLine); /* 参数原样传递 */
    }
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    ZeroMemory(&pi, sizeof(pi));
    if (!CreateProcessW(NULL, command, NULL, NULL, FALSE, 0, NULL,
                        dataDir, &si, &pi)) /* 工作目录设为解压目录 */
    {
        MessageBoxW(NULL, L"启动失败：无法创建进程。", L"徐某 ASCII", MB_ICONERROR);
        return 1;
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess); /* 不等待，立即返回 */
    return 0;
}