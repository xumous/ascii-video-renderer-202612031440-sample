/*
 * 徐某网页版单文件启动器（SFX 外壳内运行的入口程序）。
 *
 * 作用：读取同目录 launch.cfg（UTF-8），启动服务进程，然后自动打开浏览器。
 * 配置格式（每行 KEY=VALUE）：
 *   exe=node.exe                     要启动的可执行文件（相对路径）
 *   args=src/server.js               命令行参数
 *   url=http://127.0.0.1:17321/      启动后打开的地址（可留空）
 *   env=NAME=VALUE;NAME2=VALUE2      需要附加的环境变量（可留空）
 * 设计要点：不等待子进程（服务器要常驻），只负责“拉起 + 打开页面”。
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

/* 读取 whole file（UTF-8 原始字节），失败返回 NULL。 */
static char* read_file(const wchar_t* path)
{
    HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL,
                           OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return NULL;
    DWORD size = GetFileSize(h, NULL);
    char* buf = (char*)malloc(size + 1);
    if (!buf)
    {
        CloseHandle(h);
        return NULL;
    }
    DWORD got = 0;
    ReadFile(h, buf, size, &got, NULL);
    buf[got] = 0;
    CloseHandle(h);
    return buf;
}

/* UTF-8 → 宽字符；失败返回空串。 */
static void to_wide(const char* in, wchar_t* out, int cap)
{
    out[0] = 0;
    if (in && *in)
        MultiByteToWideChar(CP_UTF8, 0, in, -1, out, cap);
}

/* 去掉行尾 \r\n 和首尾空格。 */
static void trim(char* s)
{
    char* p = s;
    while (*p == ' ' || *p == '\t') ++p;
    if (p != s) memmove(s, p, strlen(p) + 1);
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\r' || s[n - 1] == '\n' || s[n - 1] == ' ' || s[n - 1] == '\t'))
        s[--n] = 0;
}

/* 把字符串里的 %DIR% 替换成实际目录；用于参数里的绝对路径。 */
static void expand_dir(const wchar_t* in, wchar_t* out, int cap, const wchar_t* dir)
{
    int n = 0;
    out[0] = 0;
    const wchar_t* p = in;
    while (*p && n < cap - 1)
    {
        if (wcsncmp(p, L"%DIR%", 5) == 0)
        {
            int dl = (int)wcslen(dir);
            if (n + dl < cap - 1)
            {
                wcscat(out, dir);
                n += dl;
            }
            p += 5;
        }
        else
        {
            out[n++] = *p++;
            out[n] = 0;
        }
    }
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, PWSTR cmdLine, int show)
{
    (void)inst;
    (void)prev;
    (void)cmdLine;
    (void)show;
    wchar_t self[MAX_PATH * 2];
    DWORD n = GetModuleFileNameW(NULL, self, MAX_PATH * 2);
    if (n == 0) return 1;
    /* 取 exe 所在目录，并把它设为工作目录。 */
    wchar_t dir[MAX_PATH * 2];
    wcscpy(dir, self);
    wchar_t* slash = wcsrchr(dir, L'\\');
    if (slash) *slash = 0;
    SetCurrentDirectoryW(dir);

    /* 读 launch.cfg。 */
    wchar_t cfgPath[MAX_PATH * 4];
    _snwprintf(cfgPath, MAX_PATH * 4 - 1, L"%s\\launch.cfg", dir);
    char* cfg = read_file(cfgPath);
    if (!cfg)
    {
        MessageBoxW(NULL, L"缺少 launch.cfg，无法启动服务。", L"徐某 ASCII", MB_ICONERROR);
        return 1;
    }

    char exeUtf8[512] = "node.exe";
    char argsUtf8[2048] = "";
    char urlUtf8[512] = "";
    char envUtf8[2048] = "";
    /* 逐行解析 KEY=VALUE。 */
    char* line = strtok(cfg, "\n");
    while (line)
    {
        trim(line);
        if (strncmp(line, "exe=", 4) == 0) strcpy(exeUtf8, line + 4);
        else if (strncmp(line, "args=", 5) == 0) strcpy(argsUtf8, line + 5);
        else if (strncmp(line, "url=", 4) == 0) strcpy(urlUtf8, line + 4);
        else if (strncmp(line, "env=", 4) == 0) strcpy(envUtf8, line + 4);
        line = strtok(NULL, "\n");
    }

    wchar_t exeW[1024], argsW[4096], urlW[1024], envW[4096];
    to_wide(exeUtf8, exeW, 1024);
    to_wide(argsUtf8, argsW, 4096);
    to_wide(urlUtf8, urlW, 1024);
    to_wide(envUtf8, envW, 4096);
    /* 参数里的 %DIR% 也展开，方便直接启动 Java/Tomcat 这类需要绝对路径的程序。 */
    if (wcsstr(argsW, L"%DIR%"))
    {
        wchar_t expanded[4096];
        expand_dir(argsW, expanded, 4096, dir);
        wcscpy(argsW, expanded);
    }

    /* 默认把随包 ffmpeg 目录写入 XU_FFMPEG 并加入 PATH，保证服务端能定位。 */
    wchar_t ffDir[MAX_PATH * 4], ffExe[MAX_PATH * 4], pathVar[32768];
    _snwprintf(ffDir, MAX_PATH * 4 - 1, L"%s\\ffmpeg", dir);
    _snwprintf(ffExe, MAX_PATH * 4 - 1, L"%s\\ffmpeg\\ffmpeg.exe", dir);
    if (GetFileAttributesW(ffExe) != INVALID_FILE_ATTRIBUTES)
    {
        SetEnvironmentVariableW(L"XU_FFMPEG", ffExe);
        DWORD len = GetEnvironmentVariableW(L"PATH", pathVar, 32000);
        wchar_t newPath[32768];
        _snwprintf(newPath, 32767, L"%s;%s", ffDir, len ? pathVar : L"");
        SetEnvironmentVariableW(L"PATH", newPath);
    }
    /* 应用配置里的附加环境变量（分号分隔）；%DIR% 会替换成 exe 所在目录。 */
    wchar_t* item = wcstok(envW, L";");
    while (item)
    {
        wchar_t* eq = wcschr(item, L'=');
        if (eq)
        {
            *eq = 0;
            wchar_t value[4096];
            wchar_t* token = wcsstr(eq + 1, L"%DIR%");
            if (token)
            {
                /* 把 %DIR% 展开为绝对目录，Windows 服务（Tomcat 等）需要绝对路径。 */
                int prefix = (int)(token - (eq + 1));
                wcsncpy(value, eq + 1, prefix);
                value[prefix] = 0;
                wcscat(value, dir);
                wcscat(value, token + 5);
            }
            else
            {
                wcsncpy(value, eq + 1, 4095);
                value[4095] = 0;
            }
            SetEnvironmentVariableW(item, value);
        }
        item = wcstok(NULL, L";");
    }

    /* 组装完整命令行。 */
    wchar_t exeFull[MAX_PATH * 4], command[MAX_PATH * 8];
    _snwprintf(exeFull, MAX_PATH * 4 - 1, L"%s\\%s", dir, exeW);
    if (argsW[0])
        _snwprintf(command, MAX_PATH * 8 - 1, L"\"%s\" %s", exeFull, argsW);
    else
        _snwprintf(command, MAX_PATH * 8 - 1, L"\"%s\"", exeFull);

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    ZeroMemory(&pi, sizeof(pi));
    /* 记录启动命令到 launcher.log，便于服务起不来时排查。 */
    {
        wchar_t logPath[MAX_PATH * 4];
        _snwprintf(logPath, MAX_PATH * 4 - 1, L"%s\\launcher.log", dir);
        HANDLE lh = CreateFileW(logPath, GENERIC_WRITE, FILE_SHARE_READ, NULL,
                                CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (lh != INVALID_HANDLE_VALUE)
        {
            char utf8Cmd[MAX_PATH * 8];
            WideCharToMultiByte(CP_UTF8, 0, command, -1, utf8Cmd, MAX_PATH * 8, NULL, NULL);
            DWORD wrote = 0;
            WriteFile(lh, utf8Cmd, (DWORD)strlen(utf8Cmd), &wrote, NULL);
            CloseHandle(lh);
        }
    }

    /* 不继承句柄；工作目录设为解压目录；CREATE_NO_WINDOW 隐藏服务端控制台。 */
    if (!CreateProcessW(NULL, command, NULL, NULL, FALSE, 0x08000000, NULL, dir, &si, &pi))
    {
        wchar_t msg[512];
        _snwprintf(msg, 511, L"启动服务进程失败（错误码 %lu）。\n命令：%s", GetLastError(), command);
        MessageBoxW(NULL, msg, L"徐某 ASCII", MB_ICONERROR);
        free(cfg);
        return 1;
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    /* 等服务起来再打开浏览器；失败也不影响服务本身。 */
    if (urlW[0])
    {
        Sleep(1500);
        ShellExecuteW(NULL, L"open", urlW, NULL, NULL, SW_SHOWNORMAL);
    }
    free(cfg);
    return 0;
}