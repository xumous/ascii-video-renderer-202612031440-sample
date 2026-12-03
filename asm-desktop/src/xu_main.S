/* ============================================================================
 * xu_main.S —— 程序入口（WinMain）：公共初始化 + 命令行分流 + 界面启动
 *
 * 为什么入口是 WinMain 而不是 main：链接时用 -mwindows 生成 GUI 子系统，
 * MinGW 的启动代码 WinMainCRTStartup 会调用 WinMain，双击 exe 不会弹黑框。
 * 命令行模式（--selftest 等）仍然走同一个 WinMain，只是随后 AttachConsole
 * 往父进程控制台输出，这样“一个 exe 双形态”，符合 SPEC 第 7 节。
 * ==========================================================================*/
#include "xu_defs.h"
#include "xu_cn.inc"

    .text

/* int WinMain(HINSTANCE hInst, HINSTANCE hPrev, LPSTR lpCmdLine, int nCmdShow) */
函数 WinMain
    push rbp
    mov rbp, rsp                      /* 建栈帧：局部变量都按 rbp 定位，不受 push 数量影响 */
    push rbx
    sub rsp, 40                       /* 40 = 32 影子空间 + 8 字节局部，且保持 16 字节对齐 */
    mov qword ptr [rip+xu_g_hinst], rcx  /* 保存实例句柄（建窗口/建控件都要用） */
    mov dword ptr [rbp-24], r9d       /* 保存 nCmdShow（窗口显示方式） */
    /* ---- 取宽字符命令行：CommandLineToArgvW 按 Windows 规则拆参数 ---- */
    call GetCommandLineW              /* 返回整条命令行（宽字符） */
    mov rcx, rax                      /* 参数 1：命令行 */
    lea rdx, [rip+xu_g_argc]          /* 参数 2：&argc */
    call CommandLineToArgvW
    mov qword ptr [rip+xu_g_argv], rax /* 保存参数数组（进程退出时系统回收） */
    /* ---- 公共初始化：图集解码 + 定位 ffmpeg（命令行与界面都要用） ---- */
    call xu_atlas_init                /* 解码 3391 字节图集到浮点表 */
    call xu_tools_init                /* 按“程序目录 → 环境变量 → 注册表 → PATH”找 ffmpeg */
    /* ---- 判断是否命令行模式：第二个参数以 "--" 开头即是 ---- */
    cmp dword ptr [rip+xu_g_argc], 2
    若小于 .L进界面
    mov rdx, qword ptr [rip+xu_g_argv]
    mov rax, qword ptr [rdx+8]        /* argv[1] */
    test rax, rax
    若零 .L进界面
    cmp word ptr [rax], 0x2D          /* 第一个宽字符必须是 '-'（UTF-16 一个字符占一个字） */
    若不等 .L进界面
    cmp word ptr [rax+2], 0x2D        /* 第二个宽字符也是 '-'，即 "--xxx" */
    若不等 .L进界面
    call xu_cli_dispatch              /* 命令行模式：执行后立即退出 */
    mov ecx, eax                      /* 退出码透传给调用者（构建脚本据此判断） */
    call ExitProcess
.L进界面:
    mov rcx, qword ptr [rip+xu_g_hinst]
    mov edx, dword ptr [rbp-24]
    call xu_ui_create                 /* 建主窗口、菜单、画布、右侧控件、状态栏 */
    test eax, eax
    若零 .L界面失败
    call xu_ui_loop                   /* 消息循环，返回退出码 */
    mov ecx, eax
    call ExitProcess
.L界面失败:
    /* 建窗口失败（极罕见）：提示后以 1 退出 */
    xor ecx, ecx                      /* 父窗口句柄 0 */
    lea rdx, [rip+xu_s_msg_error]     /* 正文 */
    lea r8, [rip+xu_s_app_title]      /* 标题 */
    mov r9d, MB_ICONERROR             /* 图标：错误 */
    call xu_msgbox
    mov ecx, 1
    call ExitProcess
结束函数
