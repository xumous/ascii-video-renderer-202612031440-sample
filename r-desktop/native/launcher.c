/*
 * 徐某 ASCII 视频渲染器 · 原生启动器（R + tcltk 桌面版）
 * 文件：native/launcher.c        作者：徐某
 *
 * 作用：
 *   1. 这个程序只做一件事 —— 把 R 的脚本跑起来：Rscript.exe --vanilla src/main.R <参数…>。
 *      单文件 exe 解压后目录里全是文件，需要一个“入口 exe”让用户双击就能用，
 *      而且必须是 GUI 子系统（-mwindows），双击不弹黑框。
 *   2. 修掉 R for Windows 的一个坑：R 启动时如果 TMP/TEMP 路径里带空格，
 *      会直接 Fatal error: 'R_TempDir' contains space 退出。
 *      这里在启动前把 TMP/TEMP 设成一个绝对不含空格的目录（能写就先用）。
 *   3. 命令行模式（--selftest 等）下，把自己“挂”到父进程的控制台上，
 *      这样 R 的输出能正常显示，同时把子进程的退出码原样返回，方便脚本判定成败。
 *
 * 编译（build.ps1 里实际使用的命令）：
 *   windres launcher.rc -O coff -o launcher.res.o
 *   gcc -O2 -s -municode -mwindows launcher.c launcher.res.o -o XyxAsciiR.exe
 *
 * 用到的 Windows 知识：
 *   * GetModuleFileNameW：取自身路径，据此推断程序目录；
 *   * AttachConsole(ATTACH_PARENT_PROCESS)：GUI 程序借用调用方的控制台；
 *   * CreateProcessW + CREATE_NO_WINDOW：GUI 调起无窗口的子进程；
 *   * 命令行必须用“可变缓冲区”传给 CreateProcessW（它可能会改写字符串）。
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

/* ---------------------------------------------------------------------------
 * 取自身 exe 的完整路径（宽字符版本，能正确处理中文目录）。
 * ------------------------------------------------------------------------- */
static int get_self_path(wchar_t* out, DWORD cch)
{
    DWORD n = GetModuleFileNameW(NULL, out, cch); /* 写入自身路径 */
    if (n == 0 || n >= cch) return 0; /* 0 或截断都算失败 */
    return 1; /* 成功 */
}

/* ---------------------------------------------------------------------------
 * 从完整文件路径里截出目录部分（原地修改）。
 * 例如 D:\a\b\app.exe → D:\a\b
 * ------------------------------------------------------------------------- */
static void dirname_inplace(wchar_t* path)
{
    wchar_t* p = wcsrchr(path, L'\\'); /* 找最后一个反斜杠 */
    if (p) *p = 0; /* 截断，保留目录 */
}

/* ---------------------------------------------------------------------------
 * 递归创建目录（逐级 CreateDirectoryW，已存在则忽略）。
 * ------------------------------------------------------------------------- */
static void ensure_dir(const wchar_t* path)
{
    wchar_t tmp[MAX_PATH * 2]; /* 临时缓冲 */
    wcsncpy(tmp, path, MAX_PATH * 2 - 1); /* 复制一份再改 */
    tmp[MAX_PATH * 2 - 1] = 0; /* 保证结尾 0 */
    for (wchar_t* p = tmp + 1; *p; ++p) /* 从第 2 个字符开始扫 */
    {
        if (*p == L'\\' || *p == L'/') /* 遇到分隔符 */
        {
            wchar_t save = *p; /* 暂存分隔符 */
            *p = 0; /* 临时截断 */
            CreateDirectoryW(tmp, NULL); /* 创建这一级 */
            *p = save; /* 恢复分隔符 */
        }
    }
    CreateDirectoryW(tmp, NULL); /* 创建最后一级 */
}

/* ---------------------------------------------------------------------------
 * 判断路径里有没有空格（R 的临时目录不能带空格）。
 * ------------------------------------------------------------------------- */
static int has_space(const wchar_t* s)
{
    for (; *s; ++s) if (*s == L' ') return 1; /* 发现空格 */
    return 0; /* 没有空格 */
}

/* ---------------------------------------------------------------------------
 * 选一个不含空格、且确实可写的临时目录，写进 TMP/TEMP。
 * 候选顺序：<程序目录>\tmp → <程序目录>\runtime\tmp → %ProgramData%\XuAscii\tmp
 *           → %WINDIR%\Temp\XuAscii
 * 为什么不用 %TEMP% 优先：用户目录常常叫 "C:\Users\Zhang San"，一带空格 R 就起不来。
 * ------------------------------------------------------------------------- */
static void set_temp_env(const wchar_t* base)
{
    wchar_t cand[4][MAX_PATH * 2]; /* 候选目录 */
    int n = 0; /* 候选数量 */

    /* 1) 程序目录下 tmp（解压目录一般可写）。 */
    _snwprintf(cand[n], MAX_PATH * 2 - 1, L"%s\\tmp", base);
    n++;
    /* 2) 程序目录下 runtime\tmp。 */
    _snwprintf(cand[n], MAX_PATH * 2 - 1, L"%s\\runtime\\tmp", base);
    n++;
    /* 3) ProgramData（所有用户可写，路径通常没有空格）。 */
    {
        wchar_t pd[MAX_PATH * 2] = {0};
        DWORD got = GetEnvironmentVariableW(L"ProgramData", pd, MAX_PATH * 2);
        if (got > 0 && got < MAX_PATH * 2)
        {
            _snwprintf(cand[n], MAX_PATH * 2 - 1, L"%s\\XuAscii\\tmp", pd);
            n++;
        }
    }
    /* 4) Windows 目录下的 Temp 子目录，兜底选项。 */
    {
        wchar_t wd[MAX_PATH * 2] = {0};
        UINT got = GetWindowsDirectoryW(wd, MAX_PATH * 2);
        if (got > 0 && got < MAX_PATH * 2)
        {
            _snwprintf(cand[n], MAX_PATH * 2 - 1, L"%s\\Temp\\XuAscii", wd);
            n++;
        }
    }

    /* 逐个尝试：没有空格 + 能创建 + 能写文件，就用它。 */
    for (int i = 0; i < n; ++i)
    {
        if (has_space(cand[i])) continue; /* 带空格直接跳过 */
        ensure_dir(cand[i]); /* 建目录 */
        wchar_t probe[MAX_PATH * 4]; /* 写测试文件 */
        _snwprintf(probe, MAX_PATH * 4 - 1, L"%s\\xu-probe.tmp", cand[i]);
        HANDLE h = CreateFileW(probe, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                               FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, NULL);
        if (h == INVALID_HANDLE_VALUE) continue; /* 不可写，换下一个 */
        CloseHandle(h); /* 可写（文件会自动删除） */
        SetEnvironmentVariableW(L"TMP", cand[i]); /* 设置 TMP */
        SetEnvironmentVariableW(L"TEMP", cand[i]); /* 设置 TEMP */
        SetEnvironmentVariableW(L"TMPDIR", cand[i]); /* 有些包看 TMPDIR */
        return; /* 设置成功 */
    }
    /* 全部失败就保持原样（R 可能仍能启动，只是风险高）。 */
}

/* ---------------------------------------------------------------------------
 * 尽量把标准输出/错误挂到父进程控制台，让命令行输出能看见。
 * 返回 1 表示“有可用的标准输出”，调用方据此决定子进程是否继承句柄。
 * ------------------------------------------------------------------------- */
static int attach_console(void)
{
    HANDLE hOut = GetStdHandle(STD_OUTPUT_HANDLE); /* 当前标准输出 */
    if (hOut != NULL && hOut != INVALID_HANDLE_VALUE) return 1; /* 已被重定向，直接用 */
    if (!AttachConsole(ATTACH_PARENT_PROCESS)) return 0; /* 父进程没有控制台 */
    /* 把 C 运行库的 stdout/stderr 重新指向控制台，printf 才有地方去。 */
    freopen("CONOUT$", "w", stdout); /* 重定向 stdout */
    freopen("CONOUT$", "w", stderr); /* 重定向 stderr */
    freopen("CONIN$", "r", stdin); /* 重定向 stdin */
    return 1; /* 成功 */
}

/* ---------------------------------------------------------------------------
 * 主函数：GUI 子系统入口（-municode 对应 wWinMain）。
 * ------------------------------------------------------------------------- */
int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, PWSTR cmdLine, int show)
{
    (void)inst;
    (void)prev;
    (void)show; /* 未使用的参数 */

    wchar_t exePath[MAX_PATH * 2]; /* 自身路径 */
    if (!get_self_path(exePath, MAX_PATH * 2)) return 1; /* 取不到就只能退出 */
    dirname_inplace(exePath); /* 变成程序目录 */

    /* 1) 修掉 R 的“临时目录不能含空格”限制（必须在启动 R 之前）。 */
    set_temp_env(exePath);

    /* 2) 找 Rscript.exe：优先大写名称，R 4.x 同时提供 rscript.exe。 */
    wchar_t rscript[MAX_PATH * 4]; /* Rscript 完整路径 */
    _snwprintf(rscript, MAX_PATH * 4 - 1, L"%s\\runtime\\R\\bin\\Rscript.exe", exePath);
    rscript[MAX_PATH * 4 - 1] = 0; /* 保证结尾 0 */
    if (GetFileAttributesW(rscript) == INVALID_FILE_ATTRIBUTES)
    {
        /* 退回小写文件名。 */
        _snwprintf(rscript, MAX_PATH * 4 - 1, L"%s\\runtime\\R\\bin\\rscript.exe", exePath);
        rscript[MAX_PATH * 4 - 1] = 0;
    }
    /* 还是找不到：说明解压不完整，给用户明确提示。 */
    if (GetFileAttributesW(rscript) == INVALID_FILE_ATTRIBUTES)
    {
        MessageBoxW(NULL,
                    L"找不到内置的 R 运行时：\n<程序目录>\\runtime\\R\\bin\\Rscript.exe\n\n"
                    L"请重新下载完整的程序包（单文件 exe 请确认解压目录完整）。",
                    L"徐某 ASCII 视频渲染器", MB_ICONERROR);
        return 1;
    }

    /* 3) 主脚本路径：<程序目录>\src\main.R。 */
    wchar_t mainR[MAX_PATH * 4]; /* 主脚本路径 */
    _snwprintf(mainR, MAX_PATH * 4 - 1, L"%s\\src\\main.R", exePath);
    mainR[MAX_PATH * 4 - 1] = 0; /* 结尾 0 */
    /* 脚本缺失同样是解压不完整。 */
    if (GetFileAttributesW(mainR) == INVALID_FILE_ATTRIBUTES)
    {
        MessageBoxW(NULL, L"找不到主脚本 src\\main.R，程序包不完整。",
                    L"徐某 ASCII 视频渲染器", MB_ICONERROR);
        return 1;
    }

    /* 4) 命令行模式下借用父控制台，让 --selftest 的输出看得见。 */
    int haveStd = attach_console();

    /* 5) 拼子进程命令行："Rscript.exe" --vanilla "main.R" <原始参数…> */
    wchar_t command[MAX_PATH * 16]; /* 命令行缓冲 */
    _snwprintf(command, MAX_PATH * 16 - 1, L"\"%s\" --vanilla \"%s\"", rscript, mainR);
    command[MAX_PATH * 16 - 1] = 0; /* 结尾 0 */
    /* 原始参数原样追加（单文件 exe 的启动器已经把参数传给我们了）。 */
    if (cmdLine && cmdLine[0])
    {
        wcscat(command, L" "); /* 分隔 */
        wcsncat(command, cmdLine, MAX_PATH * 16 - wcslen(command) - 2); /* 追加参数 */
    }

    /* 6) 启动 R：显式把标准句柄传给子进程。
     *    为什么必须用 STARTF_USESTDHANDLES：GUI 子系统的启动器没有控制台，
     *    如果只是继承句柄，Rscript.exe（控制台程序）会自己新开一个控制台，
     *    于是输出跑到那个新窗口里（重定向到文件的调用方就什么都收不到）。
     *    显式指定句柄 + CREATE_NO_WINDOW（无控制台时）才能保证输出和退出码都正常。 */
    STARTUPINFOW si; /* 启动信息 */
    PROCESS_INFORMATION pi; /* 进程信息 */
    ZeroMemory(&si, sizeof(si)); /* 清零 */
    si.cb = sizeof(si); /* 结构大小 */
    si.dwFlags = STARTF_USESTDHANDLES; /* 指定标准句柄 */
    si.hStdInput = GetStdHandle(STD_INPUT_HANDLE); /* 标准输入 */
    si.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE); /* 标准输出 */
    si.hStdError = GetStdHandle(STD_ERROR_HANDLE); /* 标准错误 */
    ZeroMemory(&pi, sizeof(pi)); /* 清零 */
    DWORD flags = haveStd ? 0 : CREATE_NO_WINDOW; /* 无控制台时隐藏窗口 */
    BOOL ok = CreateProcessW(NULL, command, NULL, NULL, TRUE, flags,
                             NULL, exePath, &si, &pi); /* 工作目录设为程序目录 */
    if (!ok)
    {
        wchar_t msg[MAX_PATH * 4]; /* 错误信息 */
        _snwprintf(msg, MAX_PATH * 4 - 1, L"启动 R 运行时失败（错误码 %lu）。", GetLastError());
        msg[MAX_PATH * 4 - 1] = 0; /* 结尾 0 */
        MessageBoxW(NULL, msg, L"徐某 ASCII 视频渲染器", MB_ICONERROR);
        return 1;
    }

    /* 7) 等 R 结束，把退出码透传给调用方（命令行自检需要）。 */
    WaitForSingleObject(pi.hProcess, INFINITE); /* 无限等待 */
    DWORD code = 1; /* 默认失败 */
    GetExitCodeProcess(pi.hProcess, &code); /* 取真实退出码 */
    CloseHandle(pi.hThread); /* 关闭线程句柄 */
    CloseHandle(pi.hProcess); /* 关闭进程句柄 */
    return (int)code; /* 返回给外壳/脚本 */
}