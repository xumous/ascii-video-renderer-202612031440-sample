/*
 * 徐某 ASCII 视频渲染器 —— Kotlin/JVM 版原生启动器（C，MinGW 编译，UTF-16 宽字符 API）。
 *
 * 为什么需要这个启动器：
 *   单文件发行包（shared/pack_sfx.py 生成的自解压 exe）只能启动“某个 exe”，并原样传递命令行参数。
 *   而本程序真正要跑的是 “<解压目录>\runtime\jre\bin\javaw.exe -jar app.jar <参数>”，
 *   这个参数结构不可能由自解压壳直接拼出来，因此这里放一个极小的 C 启动器：
 *     1. 取自身所在目录（也就是 _runtime 解压目录）；
 *     2. 拼出 runtime\jre\bin\javaw.exe 与 app.jar 的绝对路径；
 *     3. 有命令行参数（--selftest / --probe / --render …）时用 java.exe 并等待，
 *        把子进程退出码原样返回（自动化脚本据此判断成功与否）；
 *        没有参数（图形界面模式）时用 javaw.exe 且不等待，启动器立刻退出，不留黑框。
 *   全部使用 *W 宽字符 API，中文路径（如“世界很温柔—《龙族》”）不会乱码。
 *
 * 与 Java 版的区别：Kotlin 版的 jlink 运行时装在 runtime\jre\ 子目录（runtime\kotlinc 放编译器），
 * 所以下面的相对路径多一层 jre。
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

/* 统一的错误上报：命令行模式写 stderr（不弹窗，避免自动化流程被卡住），
   图形界面模式弹消息框（用户双击时能看到原因）。返回值就是进程退出码。 */
static int report_error(const wchar_t* msg, int code, int cliMode)
{
    if (cliMode) /* 命令行模式：只写标准错误 */
    {
        fwprintf(stderr, L"%ls\n", msg); /* 宽字符输出，中文不乱码 */
        fflush(stderr); /* 立刻刷出，避免进程退出丢日志 */
    }
    else /* 图形界面模式：弹窗提示 */
    {
        MessageBoxW(NULL, msg, L"徐某 ASCII", MB_ICONERROR); /* 阻塞直到用户点确定 */
    }
    return code; /* 交给调用方直接 return */
}

/* 把 src 复制到 dst（带容量保护），返回 1 表示成功。 */
static int copy_wide(wchar_t* dst, int cap, const wchar_t* src)
{
    int i = 0; /* 已复制字符数 */
    if (cap <= 0) return 0; /* 容量非法直接失败 */
    while (src[i] && i < cap - 1) /* 逐字符复制，留出结尾 0 的位置 */
    {
        dst[i] = src[i]; /* 复制一个宽字符 */
        i++; /* 前进 */
    }
    dst[i] = 0; /* 补字符串结尾 */
    return 1; /* 复制成功 */
}

/* 拼出目录下的相对路径：dir + "\" + rel，返回 1 表示成功。 */
static int join_path(wchar_t* out, int cap, const wchar_t* dir, const wchar_t* rel)
{
    int n = _snwprintf(out, (size_t)(cap - 1), L"%s\\%s", dir, rel); /* 宽字符格式化拼接 */
    if (n < 0 || n >= cap) return 0; /* 截断说明缓冲不够 */
    out[cap - 1] = 0; /* 防御性补结尾 */
    return 1; /* 拼接成功 */
}

/* 命令行里是否出现参数（用于区分图形界面模式与命令行模式）。 */
static int has_arguments(PWSTR cmdLine)
{
    if (cmdLine == NULL) return 0; /* 没有命令行字符串 */
    while (*cmdLine == L' ' || *cmdLine == L'\t') cmdLine++; /* 跳过前导空白 */
    return *cmdLine != 0; /* 非空就说明有参数 */
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, PWSTR cmdLine, int show)
{
    (void)inst;
    (void)prev;
    (void)show; /* 三个参数本程序用不到 */
    int cliMode = has_arguments(cmdLine); /* 有参数 = 命令行模式 */
    if (cliMode) /* 命令行模式先把输出接回调用者控制台 */
    {
        /* 本启动器是 GUI 子系统程序，默认没有控制台；挂到父进程（cmd/PowerShell）的控制台上，
           再把 CRT 的 stderr 绑到 CONOUT$，这样 --selftest 的进度和错误都能看到。 */
        if (AttachConsole(ATTACH_PARENT_PROCESS)) /* 从资源管理器双击时这里会失败，无妨 */
        {
            freopen("CONOUT$", "w", stderr); /* 让 fwprintf/stderr 真正有去处 */
            freopen("CONOUT$", "w", stdout); /* 顺带把 stdout 也接上，便于调试 */
        }
    }

    wchar_t exePath[MAX_PATH * 2]; /* 自身 exe 的完整路径 */
    DWORD n = GetModuleFileNameW(NULL, exePath, MAX_PATH * 2); /* 取自身路径（宽字符） */
    if (n == 0 || n >= MAX_PATH * 2) /* 取值失败或超长 */
    {
        return report_error(L"无法获取程序自身路径。", 2, cliMode); /* 上报并返回错误码 */
    }
    wchar_t* slash = wcsrchr(exePath, L'\\'); /* 找最后一个反斜杠 */
    if (slash == NULL) /* 理论上不可能发生 */
    {
        return report_error(L"程序路径异常。", 2, cliMode); /* 上报并返回 */
    }
    *slash = 0; /* 截断成“所在目录” */

    wchar_t jarPath[MAX_PATH * 4]; /* app.jar 的完整路径 */
    if (!join_path(jarPath, MAX_PATH * 4, exePath, L"app.jar")) /* 拼出 jar 路径 */
    {
        return report_error(L"路径太长，无法定位 app.jar。", 2, cliMode); /* 上报 */
    }
    if (GetFileAttributesW(jarPath) == INVALID_FILE_ATTRIBUTES) /* jar 必须存在 */
    {
        return report_error(L"缺少 app.jar，请重新下载完整发行包。", 2, cliMode); /* 上报 */
    }

    /* 命令行模式用 java.exe（有控制台输出）；图形界面模式用 javaw.exe（无黑框）。
       Kotlin 版运行时在 runtime\jre 子目录下。 */
    const wchar_t* javaRel = cliMode ? L"runtime\\jre\\bin\\java.exe" : L"runtime\\jre\\bin\\javaw.exe";
    wchar_t javaPath[MAX_PATH * 4]; /* java 可执行文件完整路径 */
    if (!join_path(javaPath, MAX_PATH * 4, exePath, javaRel)) /* 拼出 java 路径 */
    {
        return report_error(L"路径太长，无法定位 Java 运行时。", 2, cliMode); /* 上报 */
    }
    if (GetFileAttributesW(javaPath) == INVALID_FILE_ATTRIBUTES) /* 运行时必须解压完整 */
    {
        return report_error(L"缺少 Java 运行时（runtime\\jre 目录），请重新下载完整发行包。", 2, cliMode);
    }

    /* 组装命令行："java.exe" -jar "app.jar" <原参数原样追加> */
    wchar_t command[MAX_PATH * 12]; /* 命令行缓冲，留足空间 */
    int len = _snwprintf(command, MAX_PATH * 12 - 1, L"\"%s\" -jar \"%s\"", javaPath, jarPath);
    if (len < 0 || len >= MAX_PATH * 12 - 1) /* 超长判定 */
    {
        return report_error(L"命令行过长，无法启动。", 2, cliMode); /* 上报 */
    }
    if (cliMode) /* 命令行模式下追加用户参数 */
    {
        wcscat(command, L" "); /* 分隔符 */
        wcscat(command, cmdLine); /* 参数原样传递，不做解析（避免破坏引号） */
    }

    /* CreateProcessW 可能原地修改命令行缓冲，因此复制一份可写副本。 */
    wchar_t cmdCopy[MAX_PATH * 12]; /* 可写副本 */
    copy_wide(cmdCopy, MAX_PATH * 12, command); /* 复制命令行 */

    STARTUPINFOW si; /* 子进程启动信息 */
    PROCESS_INFORMATION pi; /* 子进程/线程句柄 */
    ZeroMemory(&si, sizeof(si)); /* 清零，避免随机值 */
    si.cb = sizeof(si); /* 结构体大小，必须正确 */
    ZeroMemory(&pi, sizeof(pi)); /* 清零 */
    /* 工作目录设为解压目录，保证相对路径（ffmpeg 等）都能找到。 */
    if (!CreateProcessW(javaPath, cmdCopy, NULL, NULL, TRUE, 0, NULL, exePath, &si, &pi))
    {
        DWORD err = GetLastError(); /* 记录失败原因码 */
        wchar_t msg[512]; /* 提示文本缓冲 */
        _snwprintf(msg, 511, L"启动 Java 失败（错误码 %lu）。请确认 runtime 目录完整。",
                   (unsigned long)err); /* 组装错误提示 */
        msg[511] = 0; /* 补结尾 */
        return report_error(msg, 3, cliMode); /* 上报并返回 */
    }
    CloseHandle(pi.hThread); /* 线程句柄用完即关 */

    if (!cliMode) /* 图形界面模式：不等待，启动器立刻退出 */
    {
        CloseHandle(pi.hProcess); /* 关闭进程句柄 */
        return 0; /* 正常退出 */
    }

    WaitForSingleObject(pi.hProcess, INFINITE); /* 命令行模式：等 Java 进程跑完 */
    DWORD exitCode = 0; /* 子进程退出码 */
    GetExitCodeProcess(pi.hProcess, &exitCode); /* 取退出码 */
    CloseHandle(pi.hProcess); /* 关闭进程句柄 */
    return (int)exitCode; /* 原样返回，供自动化脚本判断 */
}