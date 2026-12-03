/*
 * 徐某 ASCII 视频渲染器 —— Ruby 版原生启动器（C 语言，MinGW gcc 编译），作者：徐某
 *
 * 职责：
 *   1. 找出自己所在的目录（单文件 exe 解压后就是 <exe名>_runtime 目录）；
 *   2. 用该目录下的 runtime\ruby\bin\ruby.exe 运行 src\main.rb，并把命令行参数原样转发；
 *   3. 处理控制台：命令行模式下让 ruby 的 stdout 接到父进程控制台（能看到 --selftest 输出）；
 *      双击启动时给 ruby 创建一个“隐藏的”控制台，这样 ffmpeg/ffplay 子进程会继承它，
 *      不会每开一次播放就闪一个黑框；
 *   4. 等待 ruby 退出并把它自己的退出码原样返回，方便脚本用 $LASTEXITCODE 判断结果。
 *
 * 编译（build.ps1 会自动执行）：
 *   gcc -O2 -s -municode -mwindows native/launcher.c -o build/launcher.exe
 *   -municode 让入口是 wWinMain；-mwindows 生成 GUI 子系统（双击不弹黑框）。
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

/* 拼接目录与文件名，结果放在 out 里（宽字符） */
static void join_path(wchar_t* out, DWORD cap, const wchar_t* dir, const wchar_t* name)
{
    _snwprintf(out, cap - 1, L"%s%s", dir, name); /* dir 已经带结尾反斜杠 */
    out[cap - 1] = 0; /* 防御性截断 */
}

/* 弹出错误框（启动失败时用户至少知道发生了什么） */
static void fail(const wchar_t* msg)
{
    MessageBoxW(NULL, msg, L"徐某 ASCII 视频渲染器", MB_ICONERROR | MB_OK);
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, PWSTR cmdLine, int show)
{
    (void)inst;
    (void)prev;
    (void)show; /* 这三个参数用不到，显式忽略避免告警 */

    /* 1) 取自身路径，例如 D:\App_runtime\launcher.exe */
    wchar_t self[MAX_PATH * 2];
    DWORD n = GetModuleFileNameW(NULL, self, MAX_PATH * 2);
    if (n == 0 || n >= MAX_PATH * 2)
    {
        fail(L"无法取得程序路径。");
        return 2;
    }

    /* 2) 截掉文件名，得到所在目录（保留结尾反斜杠） */
    wchar_t* slash = wcsrchr(self, L'\\');
    if (slash) *(slash + 1) = 0;
    else wcscat(self, L"\\");

    /* 3) 拼出 ruby.exe 与 main.rb 的完整路径 */
    wchar_t ruby_exe[MAX_PATH * 4];
    wchar_t main_rb[MAX_PATH * 4];
    join_path(ruby_exe, MAX_PATH * 4, self, L"runtime\\ruby\\bin\\ruby.exe");
    join_path(main_rb, MAX_PATH * 4, self, L"src\\main.rb");

    /* 4) 缺文件就直接报错（这种情况下继续跑也没意义） */
    if (GetFileAttributesW(ruby_exe) == INVALID_FILE_ATTRIBUTES)
    {
        fail(L"找不到 Ruby 运行时：runtime\\ruby\\bin\\ruby.exe\n请确认解压目录是否完整。");
        return 3;
    }
    if (GetFileAttributesW(main_rb) == INVALID_FILE_ATTRIBUTES)
    {
        fail(L"找不到程序入口：src\\main.rb\n请确认解压目录是否完整。");
        return 4;
    }

    /* 5) 先记下自己拿到的标准句柄：如果父进程做了重定向（比如 cmd 里的 > 文件），
     *    这些句柄就是有效的，必须显式传给 ruby，否则输出会跑到控制台而不是文件里。 */
    HANDLE hIn = GetStdHandle(STD_INPUT_HANDLE);
    HANDLE hOut = GetStdHandle(STD_OUTPUT_HANDLE);
    HANDLE hErr = GetStdHandle(STD_ERROR_HANDLE);
    int haveStd = (hOut != NULL && hOut != INVALID_HANDLE_VALUE);

    /* 6) 处理控制台：
     *    先尝试附着到父进程的控制台（命令行场景），成功后 ruby 的输出就能直接显示；
     *    附着失败说明是双击启动，那就给 ruby 开一个“隐藏的新控制台”，
     *    让 ffmpeg 等子进程继承它，避免每次调用都闪出黑框。 */
    int haveConsole = (AttachConsole(ATTACH_PARENT_PROCESS) != 0);
    DWORD flags = 0;
    STARTUPINFOW si;
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    /* 判断是不是命令行模式：参数里出现以 '-' 开头的东西（如 --selftest、--render） */
    int isCli = (cmdLine && cmdLine[0] == L'-');
    if (!haveConsole && isCli && !haveStd)
    {
        /* 由单文件外壳（GUI 进程）带参数启动时，父进程没有控制台也没有可继承的句柄，
         * 这时给 ruby 开一个“看得见”的控制台，用户才能看到 --selftest 的输出。 */
        haveConsole = (AllocConsole() != 0);
    }
    if (!haveConsole)
    {
        /* 给 ruby 单独开一个控制台（好让 ffmpeg/ffplay 子进程继承它，不再各自弹黑框）。
         * 注意：这里**不能**用 STARTF_USESHOWWINDOW + SW_HIDE —— 那会让 Tk 主窗口
         * 也按“隐藏”状态创建（Tk 会读 STARTUPINFO 的 wShowWindow），界面直接看不见。
         * 正确做法：正常创建控制台，随后附着上去把它隐藏掉（见下面的 CreateProcess 之后）。 */
        flags = CREATE_NEW_CONSOLE;
    }
    /* 父进程有重定向时，把三个标准句柄原样继承下去（命令行输出就能被脚本捕获） */
    if (haveStd)
    {
        si.dwFlags |= STARTF_USESTDHANDLES;
        si.hStdOutput = hOut;
        si.hStdError = (hErr != NULL && hErr != INVALID_HANDLE_VALUE) ? hErr : hOut;
        si.hStdInput = (hIn != NULL && hIn != INVALID_HANDLE_VALUE) ? hIn : NULL;
    }

    /* 7) 组装命令行："ruby.exe" "main.rb" <原参数> */
    size_t need = wcslen(ruby_exe) + wcslen(main_rb) + (cmdLine ? wcslen(cmdLine) : 0) + 32;
    wchar_t* command = (wchar_t*)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, need * sizeof(wchar_t));
    if (!command)
    {
        fail(L"内存不足，无法启动程序。");
        return 5;
    }
    _snwprintf(command, need - 1, L"\"%s\" \"%s\"", ruby_exe, main_rb);
    if (cmdLine && cmdLine[0])
    {
        wcscat(command, L" ");
        wcscat(command, cmdLine); /* 参数（如 --selftest、视频路径）原样传递 */
    }

    /* 8) 创建工作目录 = 自身目录，保证相对路径（assets/ffmpeg）都能找到 */
    wchar_t workdir[MAX_PATH * 2];
    wcscpy(workdir, self);
    size_t len = wcslen(workdir);
    if (len > 0 && workdir[len - 1] == L'\\') workdir[len - 1] = 0; /* 去掉结尾反斜杠 */

    /* 9) 启动 ruby 进程 */
    PROCESS_INFORMATION pi;
    ZeroMemory(&pi, sizeof(pi));
    BOOL ok = CreateProcessW(NULL, command, NULL, NULL, TRUE, flags, NULL, workdir, &si, &pi);
    HeapFree(GetProcessHeap(), 0, command);
    if (!ok)
    {
        fail(L"无法启动 Ruby 运行时（CreateProcess 失败）。");
        return 6;
    }

    /* 9.1) 隐藏刚为 ruby 创建的那个控制台窗口（避免“黑框”一直挂在任务栏） */
    if (flags & CREATE_NEW_CONSOLE)
    {
        if (AttachConsole(pi.dwProcessId))
        {
            /* 附着到子进程的控制台 */
            HWND conWnd = GetConsoleWindow(); /* 取该控制台的窗口句柄 */
            if (conWnd) ShowWindow(conWnd, SW_HIDE); /* 直接隐藏，用户看不到黑框 */
            FreeConsole(); /* 立刻脱离，不影响 ruby 继续使用 */
        }
    }

    /* 10) 等 ruby 退出并取它的退出码（这样 --selftest 的返回值可以传给脚本） */
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 0;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);

    /* 11) 把自己附着的控制台安全放开（有控制台时才需要） */
    if (haveConsole) FreeConsole();

    return (int)code;
}