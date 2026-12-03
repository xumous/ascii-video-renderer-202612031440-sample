/* ============================================================================
 * main.c —— 程序入口（纯 C99 + Win32）
 *
 * 两种运行模式：
 *   1) 带参数：命令行模式（--selftest / --render / --export-text / --probe /
 *      --export-video / --ui-snapshot），附加到父控制台输出结果后退出；
 *   2) 不带参数：图形界面。
 *
 * 为什么用 wWinMain：工程编译时加了 -mwindows（GUI 子系统），入口必须是
 * wWinMain；命令行模式下再 AttachConsole 把输出接回调用者的控制台。
 * ==========================================================================*/
#include "xu_common.h"
#include "xu_cli.h"
#include "xu_ui.h"

/* 命令行模式下处理 --ui-snapshot（要用到界面模块）。 */
static int run_snapshot(int argc, wchar_t** argv)
{
    /* 至少需要“图片 + 输出 png”两个参数（argv[0] 是子命令本身）。 */
    if (argc < 3)
    {
        xu_cli_print(L"用法：--ui-snapshot 输入图片 输出png [列数]");
        return 2;
    }
    /* 列数可选，缺省 0 表示沿用默认 300。 */
    int columns = (argc > 3) ? _wtoi(argv[3]) : 0;
    /* 打开真实窗口并截图。 */
    int rc = xu_ui_snapshot(argv[1], argv[2], columns);
    /* 输出结果行，便于脚本判断。 */
    xu_cli_print(L"snapshot %ls", argv[2]);
    return rc;
}

/* GUI 子系统入口。 */
int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, LPWSTR cmdLine, int show)
{
    /* 未使用的参数显式丢弃，避免编译器告警。 */
    (void)prev;
    (void)cmdLine;

    /* 把命令行拆成参数数组（CommandLineToArgvW 会正确处理引号与转义）。 */
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (argv == NULL) { return 1; }

    /* 有参数 → 命令行模式。 */
    if (argc > 1)
    {
        /* 附加到父控制台，让输出回到 PowerShell/cmd。 */
        xu_cli_attach_console();
        int rc = 0;
        if (wcscmp(argv[1], L"--ui-snapshot") == 0)
        {
            /* 界面截图子命令。 */
            rc = run_snapshot(argc - 1, argv + 1);
        }
        else
        {
            /* 其余子命令交给 CLI 模块。 */
            rc = xu_cli_main(argc, argv);
        }
        /* 释放参数数组。 */
        LocalFree(argv);
        /* 返回退出码：脚本据此判断成功/失败（--selftest 成功为 0）。 */
        return rc;
    }

    /* 无参数 → 图形界面。 */
    LocalFree(argv);
    return xu_ui_run(inst, show);
}