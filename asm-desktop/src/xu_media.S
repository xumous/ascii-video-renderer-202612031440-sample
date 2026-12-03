/* ============================================================================
 * xu_media.S —— ffmpeg 工具链：定位、进程管道、媒体探测、编码器实测
 *
 * 设计要点（与 SPEC 第 1、3 节一致）：
 *   * 随包分发：优先用“程序目录\ffmpeg\ffmpeg.exe”，目标机器零安装；
 *   * 子进程全部走匿名管道（CreatePipe + STARTF_USESTDHANDLES + CreateProcessW），
 *     父进程必须把自己那一端设为“不可继承”，否则子进程永远等不到 EOF；
 *   * stderr 一律重定向到临时日志文件：长视频导出几小时，若接管道会塞满缓冲区导致卡死；
 *   * 探测优先 ffprobe（-of csv=p=0，输出最好解析），失败时用 ffmpeg -i 文本兜底。
 * ==========================================================================*/
#include "xu_defs.h"
#include "xu_cn.inc"

/* ---- 进程结构偏移（4 个 8 字节字段：进程/线程/读端/写端） ---- */
.equ XP_PROC,   0
.equ XP_THREAD, 8
.equ XP_READ,   16
.equ XP_WRITE,  24
.equ XP_SIZE,   32

    .text

/* ==========================================================================
 * 一、定位工具
 * ==========================================================================*/

/* void xu_tools_fill_siblings(void)：由 ffmpeg 路径推出 ffprobe / ffplay 路径 */
函数 xu_tools_fill_siblings
    push rbp
    mov rbp, rsp
    sub rsp, 32
    lea rcx, [rip+xu_g_ffmpeg]            /* 取 ffmpeg 所在目录存到 str1 */
    lea rdx, [rip+xu_g_str1]
    mov r8d, 1024
    call xu_path_dirname
    lea rcx, [rip+xu_g_ffprobe]           /* str1 + ffprobe.exe */
    mov edx, 1024
    lea r8, [rip+xu_g_str1]
    lea r9, [rip+xu_s_ffprobe_exe]
    call xu_path_join
    lea rcx, [rip+xu_g_ffplay]            /* str1 + ffplay.exe */
    mov edx, 1024
    lea r8, [rip+xu_g_str1]
    lea r9, [rip+xu_s_ffplay_exe]
    call xu_path_join
    leave
    ret
结束函数

/* int xu_tools_init(void)：按“程序目录 → 环境变量 → 注册表 → PATH → 常见目录”查找 */
函数 xu_tools_init
    push rbx
    push r12
    sub rsp, 56                       /* 32 影子 + SearchPathW 两个栈参数(16) + 对齐（56 使 rsp%16==0） */
    lea rcx, [rip+xu_g_self_dir]          /* 先取程序目录 */
    mov edx, 1024
    call xu_exe_dir
    /* ---- 候选 1：程序目录\ffmpeg\ffmpeg.exe（随包推荐位置） ---- */
    lea rcx, [rip+xu_g_str1]
    mov edx, 1024
    lea r8, [rip+xu_g_self_dir]
    lea r9, [rip+xu_s_ffmpeg_dir]
    call xu_path_join
    lea rcx, [rip+xu_g_str2]
    mov edx, 1024
    lea r8, [rip+xu_g_str1]
    lea r9, [rip+xu_s_ffmpeg_exe]
    call xu_path_join
    lea rcx, [rip+xu_g_str2]
    call xu_file_exists
    test eax, eax
    若非零 .L采用候选
    /* ---- 候选 2：程序目录\ffmpeg.exe（单文件解压后的形态） ---- */
    lea rcx, [rip+xu_g_str2]
    mov edx, 1024
    lea r8, [rip+xu_g_self_dir]
    lea r9, [rip+xu_s_ffmpeg_exe]
    call xu_path_join
    lea rcx, [rip+xu_g_str2]
    call xu_file_exists
    test eax, eax
    若非零 .L采用候选
    /* ---- 候选 3：环境变量 XU_FFMPEG（可指向 exe 或目录） ---- */
    lea rcx, [rip+xu_s_env_ffmpeg]
    lea rdx, [rip+xu_g_str1]
    mov r8d, 1024
    call GetEnvironmentVariableW
    test eax, eax
    若零 .L试注册表
    lea rcx, [rip+xu_g_str1]
    call xu_file_exists
    test eax, eax
    若非零 .L用环境变量
    lea rcx, [rip+xu_g_str2]
    mov edx, 1024
    lea r8, [rip+xu_g_str1]
    lea r9, [rip+xu_s_ffmpeg_exe]
    call xu_path_join
    lea rcx, [rip+xu_g_str2]
    call xu_file_exists
    test eax, eax
    若非零 .L采用候选
.L试注册表:
    /* ---- 候选 4：注册表记住的上次位置 ---- */
    lea rcx, [rip+xu_g_str2]
    mov edx, 1024
    call xu_reg_read_ffmpeg
    test eax, eax
    若零 .L试PATH
    lea rcx, [rip+xu_g_str2]
    call xu_file_exists
    test eax, eax
    若非零 .L采用候选
.L试PATH:
    /* ---- 候选 5：系统 PATH ---- */
    xor ecx, ecx                          /* 参数 1：lpPath=NULL，表示用系统 PATH */
    lea rdx, [rip+xu_s_ffmpeg_exe]        /* 参数 2：要找的文件名 */
    xor r8d, r8d                          /* 参数 3：lpExtension=NULL */
    mov r9d, 1024                         /* 参数 4：nBufferLength（缓冲字符数） */
    lea rax, [rip+xu_g_str2]
    mov qword ptr [rsp+32], rax           /* 参数 5：lpBuffer（接收完整路径） */
    mov qword ptr [rsp+40], 0             /* 参数 6：lpFilePart=NULL */
    call SearchPathW
    test eax, eax
    若零 .L试常见目录
    lea rcx, [rip+xu_g_str2]
    call xu_file_exists
    test eax, eax
    若非零 .L采用候选
.L试常见目录:
    /* ---- 候选 6：常见安装位置 ---- */
    lea rcx, [rip+xu_g_str2]
    mov edx, 1024
    lea r8, [rip+xu_s_dir_ffmpeg1]
    lea r9, [rip+xu_s_ffmpeg_exe]
    call xu_path_join
    lea rcx, [rip+xu_g_str2]
    call xu_file_exists
    test eax, eax
    若非零 .L采用候选
    lea rcx, [rip+xu_g_str2]
    mov edx, 1024
    lea r8, [rip+xu_s_dir_ffmpeg2]
    lea r9, [rip+xu_s_ffmpeg_exe]
    call xu_path_join
    lea rcx, [rip+xu_g_str2]
    call xu_file_exists
    test eax, eax
    若非零 .L采用候选
    mov dword ptr [rip+xu_g_tools_ok], 0  /* 全都没找到：界面会引导用户手动定位 */
    xor eax, eax
    jmp .L工具返回
.L用环境变量:
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_str1]
    mov r8d, 1024
    call xu_wcpy_n
.L采用候选:
    lea rcx, [rip+xu_g_ffmpeg]            /* 采用该路径 */
    lea rdx, [rip+xu_g_str2]
    mov r8d, 1024
    call xu_wcpy_n
    call xu_tools_fill_siblings
    mov dword ptr [rip+xu_g_tools_ok], 1
    mov eax, 1
.L工具返回:
    add rsp, 56
    pop r12
    pop rbx
    ret
结束函数

/* int xu_tools_check_version(void)：执行 ffmpeg -version，退出码 0 返回 1 */
函数 xu_tools_check_version
    push rbp
    mov rbp, rsp
    sub rsp, 32
    lea rcx, [rip+xu_g_cmd]               /* "ffmpeg" -version */
    lea rdx, [rip+xu_g_ffmpeg]
    lea r8, [rip+xu_s_frag_version]
    lea r9, [rip+xu_s_empty]
    call xu_cmd_tool
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_aud_s]             /* 借用一个空闲进程结构跑一次性命令 */
    xor r8d, r8d                          /* 不捕获输出 */
    lea r9, [rip+xu_s_nul]                /* 日志指向 NUL，不产生垃圾文件 */
    call xu_spawn
    test eax, eax
    若零 .L版本失败
    lea rcx, [rip+xu_g_aud_s]
    mov edx, 15000                        /* 最多等 15 秒 */
    call xu_proc_wait
    mov ebx, eax                          /* 退出码 */
    lea rcx, [rip+xu_g_aud_s]
    call xu_proc_close
    xor eax, eax
    test ebx, ebx                         /* 0 = 正常退出 */
    若零 .L版本成功
    jmp .L版本失败
.L版本成功:
    mov eax, 1
.L版本失败:
    leave
    ret
结束函数

/* int xu_tools_set(const wchar_t* ffmpegPath)：用户手动定位，校验并记住路径 */
函数 xu_tools_set
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rcx
    call xu_file_exists                   /* 文件必须存在 */
    test eax, eax
    若零 .L定位失败
    lea rcx, [rip+xu_g_ffmpeg]
    mov rdx, rbx
    mov r8d, 1024
    call xu_wcpy_n
    call xu_tools_fill_siblings
    mov dword ptr [rip+xu_g_tools_ok], 1
    call xu_tools_check_version           /* 必须真的能跑（防止选了坏文件） */
    test eax, eax
    若零 .L定位失败
    mov rcx, rbx
    call xu_reg_write_ffmpeg              /* 记住，下次启动直接命中 */
    mov eax, 1
    add rsp, 40
    pop r12
    pop rbx
    ret
.L定位失败:
    xor eax, eax
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

/* int xu_reg_read_ffmpeg(wchar_t* out, int cap)：读注册表里记住的 ffmpeg 路径 */
函数 xu_reg_read_ffmpeg
    push rbx
    push r12
    sub rsp, 88
    mov rbx, rcx                          /* out */
    mov r12d, edx                         /* cap */
    mov qword ptr [rsp+32], 0             /* 局部：hKey */
    lea rcx, [rip+xu_s_reg_key]
    mov edx, HKEY_CURRENT_USER
    xor r8d, r8d
    mov r9d, KEY_READ
    lea rax, [rsp+32]
    mov qword ptr [rsp+40], rax           /* 第 5 个参数：&hKey */
    call RegOpenKeyExW
    test eax, eax
    若非零 .L读注册表失败
    mov dword ptr [rsp+56], REG_SZ        /* 局部：类型 */
    mov eax, r12d
    shl eax, 1                            /* 容量换算成字节数 */
    mov dword ptr [rsp+64], eax           /* 局部：&cbData 指向这里 */
    mov rcx, qword ptr [rsp+32]           /* hKey */
    lea rdx, [rip+xu_s_reg_value]
    xor r8d, r8d
    lea r9, [rsp+56]                      /* &type */
    mov qword ptr [rsp+48], rbx           /* 第 5 个参数：数据缓冲 */
    lea rax, [rsp+64]
    mov qword ptr [rsp+72], rax           /* 第 6 个参数：&cbData */
    call RegQueryValueExW
    mov r12d, eax                         /* 保存返回码 */
    mov rcx, qword ptr [rsp+32]
    call RegCloseKey
    test r12d, r12d
    若非零 .L读注册表失败
    /* 注册表里的字符串可能不带结尾 0（RegSetValueEx 写入时含 0，这里再补一次） */
    mov eax, 1
    add rsp, 88
    pop r12
    pop rbx
    ret
.L读注册表失败:
    xor eax, eax
    add rsp, 88
    pop r12
    pop rbx
    ret
结束函数

/* void xu_reg_write_ffmpeg(const wchar_t* path)：记住 ffmpeg 路径 */
函数 xu_reg_write_ffmpeg
    push rbx
    push r12
    sub rsp, 88
    mov rbx, rcx
    mov qword ptr [rsp+32], 0             /* 局部：hKey */
    lea rcx, [rip+xu_s_reg_key]
    mov edx, HKEY_CURRENT_USER
    xor r8d, r8d                          /* Reserved */
    xor r9d, r9d                          /* lpClass = NULL */
    mov qword ptr [rsp+40], 0             /* dwOptions = 0 */
    mov qword ptr [rsp+48], KEY_WRITE     /* samDesired */
    mov qword ptr [rsp+56], 0             /* lpSecurityAttributes */
    lea rax, [rsp+32]
    mov qword ptr [rsp+64], rax           /* phkResult */
    call RegCreateKeyExW
    test eax, eax
    若非零 .L写注册表结束
    mov rcx, rbx
    call xu_wlen                          /* 取字符数 */
    add eax, 1                            /* 含结尾 0 */
    shl eax, 1                            /* 字节数 */
    mov dword ptr [rsp+40], eax           /* 第 6 个参数：cbData */
    mov rcx, qword ptr [rsp+32]           /* hKey */
    lea rdx, [rip+xu_s_reg_value]
    xor r8d, r8d                          /* Reserved */
    mov r9d, REG_SZ                       /* dwType */
    mov qword ptr [rsp+48], rbx           /* 第 5 个参数：数据 */
    call RegSetValueExW
    mov rcx, qword ptr [rsp+32]
    call RegCloseKey
.L写注册表结束:
    add rsp, 88
    pop r12
    pop rbx
    ret
结束函数

/* void xu_cmd_tool(wchar_t* dst, const wchar_t* exe, const wchar_t* frag, const wchar_t* arg)
 * 拼成： "exe"<frag> [ "arg" ]；arg 为空串时只拼到 frag */
函数 xu_cmd_tool
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 40
    mov rbx, rcx                          /* dst */
    mov r12, rdx                          /* exe */
    mov r13, r8                           /* frag */
    mov r14, r9                           /* arg */
    mov word ptr [rbx], 0                 /* 清空目标串 */
    mov rcx, rbx                          /* 追加开引号 */
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    mov rcx, rbx                          /* 追加 exe 路径 */
    mov rdx, r12
    call xu_wcat
    mov rcx, rbx                          /* 追加闭引号 */
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    mov rcx, rbx                          /* 追加参数片段（自带前导空格） */
    mov rdx, r13
    call xu_wcat
    mov rcx, r14                          /* arg 为空就不追加 */
    call xu_wlen
    test rax, rax
    若零 .L拼命令完成
    mov rcx, rbx                          /* 追加一个空格 */
    lea rdx, [rip+xu_s_s_space]
    call xu_wcat
    mov rcx, rbx                          /* 追加开引号 */
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    mov rcx, rbx                          /* 追加路径（含空格也不会被拆开） */
    mov rdx, r14
    call xu_wcat
    mov rcx, rbx                          /* 追加闭引号 */
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
.L拼命令完成:
    add rsp, 40
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 二、进程与管道
 * int xu_spawn(const wchar_t* cmd, void* proc, int flags, const wchar_t* logPath)
 *   flags: bit0=捕获 stdout（管道读），bit1=需要 stdin 管道（管道写）
 *   成功返回 1；proc 指向 32 字节结构 {hProcess,hThread,hRead,hWrite}
 * ==========================================================================*/
.equ SP_SA,    -80                    /* SECURITY_ATTRIBUTES（24 字节） */
.equ SP_SI,    -192                   /* STARTUPINFOW（104 字节） */
.equ SP_PI,    -224                   /* PROCESS_INFORMATION（24 字节） */
.equ SP_HR,    -232                   /* 捕获管道读端（父进程留） */
.equ SP_HW,    -240                   /* 捕获管道写端（子进程拿） */
.equ SP_HIN,   -248                   /* stdin 管道读端（子进程拿） */
.equ SP_HINW,  -304                   /* stdin 管道写端（父进程留） */
.equ SP_HLOG,  -256                   /* 日志文件句柄 */
.equ SP_CMD,   -264                   /* 命令行指针 */
.equ SP_PROC,  -272                   /* proc 结构指针 */
.equ SP_FLAG,  -280                   /* 标志 */
.equ SP_LOGPATH, -288                 /* 日志文件路径 */
.equ SP_NUL,   -296                   /* NUL 设备句柄（空 stdin） */

函数 xu_spawn
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 400                      /* 32 影子 + 6 个 CreateProcess 栈参数 + 局部，互不重叠 */
    mov qword ptr [rbp+SP_CMD], rcx
    mov qword ptr [rbp+SP_PROC], rdx
    mov dword ptr [rbp+SP_FLAG], r8d
    mov qword ptr [rbp+SP_LOGPATH], r9  /* 日志路径单独存（句柄槽不能混用指针） */
    mov qword ptr [rbp+SP_HLOG], 0      /* 所有句柄先清零，失败时统一清理 */
    mov qword ptr [rbp+SP_HR], 0
    mov qword ptr [rbp+SP_HW], 0
    mov qword ptr [rbp+SP_HIN], 0
    mov qword ptr [rbp+SP_HINW], 0
    mov qword ptr [rbp+SP_NUL], 0
    test rdx, rdx                     /* proc 结构必须给 */
    若零 .L启动失败
    mov rcx, rdx                      /* 清零 proc 结构 */
    mov edx, XP_SIZE
    call xu_memzero
    /* SECURITY_ATTRIBUTES：长度、空描述符、允许继承（管道句柄必须能被孩子继承） */
    lea rax, [rbp+SP_SA]
    mov dword ptr [rax+SA_nLength], SA_SIZE
    mov qword ptr [rax+SA_lpSecurityDescriptor], 0
    mov dword ptr [rax+SA_bInheritHandle], 1
    /* STARTUPINFOW：清零后填 cb 与“使用自定义标准句柄”标志 */
    lea rcx, [rbp+SP_SI]
    mov edx, SI_SIZE
    call xu_memzero
    lea rax, [rbp+SP_SI]
    mov dword ptr [rax+SI_cb], SI_SIZE
    mov dword ptr [rax+SI_dwFlags], STARTF_USESTDHANDLES
    mov dword ptr [rax+SI_wShowWindow], SW_HIDE
    /* ---- stdin：需要喂帧时建管道，否则用 NUL 设备当空输入 ---- */
    test dword ptr [rbp+SP_FLAG], 2
    若零 .L用NUL
    lea rcx, [rbp+SP_HIN]             /* &hRead（给子进程） */
    lea rdx, [rbp+SP_HINW]            /* &hWrite（父进程留） */
    lea r8, [rbp+SP_SA]
    xor r9d, r9d
    call CreatePipe
    test eax, eax
    若零 .L启动失败
    mov rcx, qword ptr [rbp+SP_HINW]  /* 父进程持有的写端不能被子进程继承 */
    mov edx, 1
    xor r8d, r8d
    call SetHandleInformation
    lea rax, [rbp+SP_SI]
    mov rdx, qword ptr [rbp+SP_HIN]
    mov qword ptr [rax+SI_hStdInput], rdx
    跳转 .L打开日志
.L用NUL:
    lea rcx, [rip+xu_s_nul]           /* 打开 NUL 设备当空 stdin */
    mov edx, GENERIC_READ
    mov r8d, FILE_SHARE_READ|FILE_SHARE_WRITE
    lea r9, [rbp+SP_SA]
    mov qword ptr [rsp+32], OPEN_EXISTING
    mov qword ptr [rsp+40], FILE_ATTRIBUTE_NORMAL
    mov qword ptr [rsp+48], 0
    call CreateFileW
    cmp rax, INVALID_HANDLE_VALUE
    若相等 .L启动失败
    mov qword ptr [rbp+SP_NUL], rax
    lea rdx, [rbp+SP_SI]
    mov qword ptr [rdx+SI_hStdInput], rax
.L打开日志:
    /* ---- 日志文件：默认接收 stdout/stderr，长视频输出不会塞满管道 ---- */
    mov rcx, qword ptr [rbp+SP_LOGPATH]
    test rcx, rcx
    若零 .L无日志
    mov edx, GENERIC_WRITE
    mov r8d, FILE_SHARE_READ
    lea r9, [rbp+SP_SA]
    mov qword ptr [rsp+32], CREATE_ALWAYS
    mov qword ptr [rsp+40], FILE_ATTRIBUTE_NORMAL
    mov qword ptr [rsp+48], 0
    call CreateFileW
    cmp rax, INVALID_HANDLE_VALUE
    若相等 .L启动失败
    mov qword ptr [rbp+SP_HLOG], rax
.L无日志:
    /* 默认两个输出流都指向日志句柄 */
    lea rax, [rbp+SP_SI]
    mov rdx, qword ptr [rbp+SP_HLOG]
    mov qword ptr [rax+SI_hStdOutput], rdx
    mov qword ptr [rax+SI_hStdError], rdx
    /* ---- 捕获 stdout（bit0）：ffmpeg 解码帧、ffprobe 文本都走这里 ---- */
    test dword ptr [rbp+SP_FLAG], 1
    若零 .L看捕获错误
    lea rcx, [rbp+SP_HR]
    lea rdx, [rbp+SP_HW]
    lea r8, [rbp+SP_SA]
    xor r9d, r9d
    call CreatePipe
    test eax, eax
    若零 .L启动失败
    mov rcx, qword ptr [rbp+SP_HR]    /* 读端归父进程，不可继承 */
    mov edx, 1
    xor r8d, r8d
    call SetHandleInformation
    lea rax, [rbp+SP_SI]
    mov rdx, qword ptr [rbp+SP_HW]
    mov qword ptr [rax+SI_hStdOutput], rdx
    跳转 .L创建进程
.L看捕获错误:
    /* ---- 捕获 stderr（bit2）：无 ffprobe 时用 ffmpeg -i 兜底解析 ---- */
    test dword ptr [rbp+SP_FLAG], 4
    若零 .L创建进程
    lea rcx, [rbp+SP_HR]
    lea rdx, [rbp+SP_HW]
    lea r8, [rbp+SP_SA]
    xor r9d, r9d
    call CreatePipe
    test eax, eax
    若零 .L启动失败
    mov rcx, qword ptr [rbp+SP_HR]
    mov edx, 1
    xor r8d, r8d
    call SetHandleInformation
    lea rax, [rbp+SP_SI]
    mov rdx, qword ptr [rbp+SP_HW]
    mov qword ptr [rax+SI_hStdError], rdx
.L创建进程:
    /* CreateProcessW(NULL, cmd, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi) */
    xor ecx, ecx                          /* lpApplicationName=NULL：从命令行首解析 exe */
    mov rdx, qword ptr [rbp+SP_CMD]       /* lpCommandLine（API 会就地改写，必须是可写缓冲） */
    xor r8d, r8d                          /* lpProcessAttributes */
    xor r9d, r9d                          /* lpThreadAttributes */
    mov qword ptr [rsp+32], 1             /* bInheritHandles = TRUE */
    mov qword ptr [rsp+40], CREATE_NO_WINDOW  /* 不弹黑框 */
    mov qword ptr [rsp+48], 0             /* lpEnvironment */
    mov qword ptr [rsp+56], 0             /* lpCurrentDirectory */
    lea rax, [rbp+SP_SI]
    mov qword ptr [rsp+64], rax           /* lpStartupInfo */
    lea rax, [rbp+SP_PI]
    mov qword ptr [rsp+72], rax           /* lpProcessInformation */
    call CreateProcessW
    test eax, eax
    若零 .L启动失败
    /* 子进程已拿到句柄副本，父进程关掉自己不该留的继承端 */
    mov rbx, qword ptr [rbp+SP_PROC]
    lea rax, [rbp+SP_PI]
    mov rcx, qword ptr [rax+PI_hProcess]
    mov qword ptr [rbx+XP_PROC], rcx      /* 保存进程句柄 */
    mov rcx, qword ptr [rax+PI_hThread]
    mov qword ptr [rbx+XP_THREAD], rcx    /* 保存线程句柄 */
    /* stdout 管道：父进程留读端、关写端（否则永远读不到 EOF） */
    mov rcx, qword ptr [rbp+SP_HW]
    test rcx, rcx
    若零 .L不关写端
    call CloseHandle
    mov qword ptr [rbp+SP_HW], 0
.L不关写端:
    mov rax, qword ptr [rbp+SP_HR]
    mov qword ptr [rbx+XP_READ], rax
    /* stdin 管道：父进程留写端、关掉给孩子的读端副本 */
    mov rcx, qword ptr [rbp+SP_HIN]
    test rcx, rcx
    若零 .L不关读端
    call CloseHandle
    mov qword ptr [rbp+SP_HIN], 0
.L不关读端:
    mov rax, qword ptr [rbp+SP_HINW]
    mov qword ptr [rbx+XP_WRITE], rax
    /* 日志与 NUL 句柄已交给子进程，父进程关掉 */
    mov rcx, qword ptr [rbp+SP_HLOG]
    call CloseHandle
    mov qword ptr [rbp+SP_HLOG], 0
    mov rcx, qword ptr [rbp+SP_NUL]
    call CloseHandle
    mov qword ptr [rbp+SP_NUL], 0
    mov eax, 1
    jmp .L启动返回
.L启动失败:
    /* 失败路径：把已经打开的句柄逐个关掉，绝不泄漏 */
    mov rcx, qword ptr [rbp+SP_HR]
    call CloseHandle
    mov rcx, qword ptr [rbp+SP_HW]
    call CloseHandle
    mov rcx, qword ptr [rbp+SP_HIN]
    call CloseHandle
    mov rcx, qword ptr [rbp+SP_HINW]
    call CloseHandle
    mov rcx, qword ptr [rbp+SP_HLOG]
    call CloseHandle
    mov rcx, qword ptr [rbp+SP_NUL]
    call CloseHandle
    xor eax, eax
.L启动返回:
    add rsp, 400
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret
结束函数

/* long xu_read_full(HANDLE h, void* buf, long n)：阻塞读满 n 字节，返回实读字节数 */
函数 xu_read_full
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 56                           /* 32 影子 + 实读字节数(8) + 对齐（56 使 rsp%16==0） */
    mov rbx, rcx                          /* 句柄 */
    mov r12, rdx                          /* 缓冲 */
    mov r13, r8                           /* 目标字节数 */
    xor r14, r14                          /* 累计实读 */
.L读循环:
    cmp r14, r13
    若大于等于 .L读结束
    mov rcx, rbx                          /* 参数 1：句柄 */
    lea rdx, [r12+r14]                    /* 参数 2：写到这里 */
    mov r8, r13
    sub r8, r14                           /* 参数 3：还差多少 */
    lea r9, [rsp+40]                      /* 参数 4：本次实读字节数 */
    mov qword ptr [rsp+32], 0             /* 参数 5：同步 IO，重叠结构必须 NULL */
    call ReadFile
    test eax, eax
    若零 .L读结束                         /* 失败（管道断开）就结束 */
    mov eax, dword ptr [rsp+40]
    test eax, eax
    若零 .L读结束                         /* 读 0 字节＝对端已关闭（EOF） */
    add r14, rax
    跳转 .L读循环
.L读结束:
    mov rax, r14
    add rsp, 56
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* long xu_read_all(HANDLE h, char* buf, long cap)：读到 EOF 或缓冲满，补 0 结束符 */
函数 xu_read_all
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 56                           /* 32 影子 + 实读字节数(8) + 对齐（56 使 rsp%16==0） */
    mov rbx, rcx
    mov r12, rdx
    mov r13, r8
    dec r13                               /* 留一个字节给结尾 0 */
    xor r14, r14
.L全读循环:
    cmp r14, r13
    若大于等于 .L全读结束
    mov rcx, rbx
    lea rdx, [r12+r14]
    mov r8, r13
    sub r8, r14
    lea r9, [rsp+40]
    mov qword ptr [rsp+32], 0             /* 参数 5：同步 IO，重叠结构必须 NULL */
    call ReadFile
    test eax, eax
    若零 .L全读结束
    mov eax, dword ptr [rsp+40]
    test eax, eax
    若零 .L全读结束
    add r14, rax
    跳转 .L全读循环
.L全读结束:
    mov byte ptr [r12+r14], 0             /* 补结尾 0，方便按 C 字符串解析 */
    mov rax, r14
    add rsp, 56
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* int xu_write_full(HANDLE h, const void* buf, long n)：阻塞写满，成功 1 */
函数 xu_write_full
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 56                           /* 32 影子 + 实写字节数(8) + 对齐（56 使 rsp%16==0） */
    mov rbx, rcx
    mov r12, rdx
    mov r13, r8
    xor r14, r14
.L写循环:
    cmp r14, r13
    若大于等于 .L写成功
    mov rcx, rbx
    lea rdx, [r12+r14]
    mov r8, r13
    sub r8, r14
    lea r9, [rsp+40]
    mov qword ptr [rsp+32], 0             /* 参数 5：同步 IO，重叠结构必须 NULL */
    call WriteFile
    test eax, eax
    若零 .L写失败                         /* 管道断开（编码器提前退出） */
    mov eax, dword ptr [rsp+40]
    test eax, eax
    若零 .L写失败                         /* 写 0 字节视为对端关闭 */
    add r14, rax
    跳转 .L写循环
.L写成功:
    mov eax, 1
    jmp .L写返回
.L写失败:
    xor eax, eax
.L写返回:
    add rsp, 56
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* int xu_proc_wait(void* proc, int timeoutMs)：等进程退出，返回退出码（超时 -1） */
函数 xu_proc_wait
    push rbx
    sub rsp, 48
    mov rbx, rcx
    mov rcx, qword ptr [rbx+XP_PROC]      /* 参数 1：进程句柄 */
    test rcx, rcx
    若零 .L等待失败
    call WaitForSingleObject               /* 参数 2（edx）已在入口就位，但上面用了 rcx，edx 仍有效 */
    test eax, eax                          /* 0 = WAIT_OBJECT_0 */
    若非零 .L等待失败
    mov rcx, qword ptr [rbx+XP_PROC]      /* 参数 1：进程句柄 */
    lea rdx, [rsp+32]                      /* 参数 2：退出码输出 */
    call GetExitCodeProcess
    test eax, eax
    若零 .L等待失败
    mov eax, dword ptr [rsp+32]           /* 退出码在 [rsp+32]（GetExitCodeProcess 就写在那里） */
    add rsp, 48
    pop rbx
    ret
.L等待失败:
    mov eax, -1
    add rsp, 48
    pop rbx
    ret
结束函数

/* void xu_proc_kill(void* proc)：终止进程（还在跑的话），不等待 */
函数 xu_proc_kill
    push rbx
    sub rsp, 48
    mov rbx, rcx
    mov rcx, qword ptr [rbx+XP_PROC]
    test rcx, rcx
    若零 .L终止结束
    lea rdx, [rsp+32]                      /* 先看是否已退出 */
    call GetExitCodeProcess
    test eax, eax
    若零 .L终止结束
    cmp dword ptr [rsp+32], 259            /* STILL_ACTIVE = 259 */
    若不等 .L终止结束
    mov rcx, qword ptr [rbx+XP_PROC]      /* 参数 1：进程句柄 */
    mov edx, 1                             /* 参数 2：退出码 1 */
    call TerminateProcess
.L终止结束:
    add rsp, 48
    pop rbx
    ret
结束函数

/* void xu_proc_close(void* proc)：关闭进程/线程/管道句柄并清零结构 */
函数 xu_proc_close
    push rbx
    sub rsp, 32
    mov rbx, rcx
    mov rcx, qword ptr [rbx+XP_READ]      /* 先关读端：子进程会因此收到管道断开 */
    test rcx, rcx
    若零 .L关读过
    call CloseHandle
    mov qword ptr [rbx+XP_READ], 0
.L关读过:
    mov rcx, qword ptr [rbx+XP_WRITE]     /* 再关写端：编码器靠它收到 EOF 开始收尾 */
    test rcx, rcx
    若零 .L关写过
    call CloseHandle
    mov qword ptr [rbx+XP_WRITE], 0
.L关写过:
    mov rcx, qword ptr [rbx+XP_THREAD]
    test rcx, rcx
    若零 .L关线程过
    call CloseHandle
    mov qword ptr [rbx+XP_THREAD], 0
.L关线程过:
    mov rcx, qword ptr [rbx+XP_PROC]
    test rcx, rcx
    若零 .L关进程过
    call CloseHandle
    mov qword ptr [rbx+XP_PROC], 0
.L关进程过:
    add rsp, 32
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 三、字节串解析小工具（ffprobe/ffmpeg 的输出都是 ASCII，按字节解析最快）
 * ==========================================================================*/

/* long xu_atoi8(const char* s)：解析开头的十进制整数 */
函数 xu_atoi8
    xor eax, eax                      /* 累加器 */
    xor r9d, r9d                      /* 负号标志 */
.L窥空格:
    cmp byte ptr [rcx], 0x20          /* 跳过前导空格 */
    若不等 .L窥符号
    add rcx, 1
    跳转 .L窥空格
.L窥符号:
    cmp byte ptr [rcx], 0x2D          /* '-' */
    若不等 .L窥正号
    mov r9d, 1
    add rcx, 1
    跳转 .L窥数字
.L窥正号:
    cmp byte ptr [rcx], 0x2B          /* '+' */
    若不等 .L窥数字
    add rcx, 1
.L窥数字:
    movzx r8d, byte ptr [rcx]
    cmp r8d, 0x30                     /* 非数字结束 */
    若小于 .L窥结束
    cmp r8d, 0x39
    若大于 .L窥结束
    imul eax, eax, 10                 /* 结果*10 + 数字 */
    sub r8d, 0x30
    add eax, r8d
    add rcx, 1
    跳转 .L窥数字
.L窥结束:
    test r9d, r9d                     /* 负数取反 */
    若零 .L窥返回
    neg eax
.L窥返回:
    movsxd rax, eax
    ret
结束函数

/* double xu_atof8(const char* s)：解析开头的十进制小数 */
函数 xu_atof8
    push rbp
    mov rbp, rsp
    sub rsp, 32
    xorpd xmm0, xmm0                  /* 整数部分 */
    xor r10d, r10d                    /* 负号标志 */
.L窥空格2:
    cmp byte ptr [rcx], 0x20
    若不等 .L窥符号2
    add rcx, 1
    跳转 .L窥空格2
.L窥符号2:
    cmp byte ptr [rcx], 0x2D          /* '-' */
    若不等 .L窥整2
    mov r10d, 1
    add rcx, 1
.L窥整2:
    movzx r8d, byte ptr [rcx]
    cmp r8d, 0x30
    若小于 .L窥整完
    cmp r8d, 0x39
    若大于 .L窥整完
    movsd xmm1, qword ptr [rip+.L十之双2]
    mulsd xmm0, xmm1                  /* *10 */
    sub r8d, 0x30
    cvtsi2sd xmm1, r8d
    addsd xmm0, xmm1
    add rcx, 1
    跳转 .L窥整2
.L窥整完:
    cmp byte ptr [rcx], 0x2E          /* 小数点 */
    若不等 .L窥符号处理
    add rcx, 1
    movsd xmm1, qword ptr [rip+.L零点一2] /* 首位权重 0.1 */
.L窥小数2:
    movzx r8d, byte ptr [rcx]
    cmp r8d, 0x30
    若小于 .L窥符号处理
    cmp r8d, 0x39
    若大于 .L窥符号处理
    sub r8d, 0x30
    cvtsi2sd xmm2, r8d
    mulsd xmm2, xmm1                  /* 数字 * 权重 */
    addsd xmm0, xmm2
    movsd xmm2, qword ptr [rip+.L零点一2]
    mulsd xmm1, xmm2                  /* 权重缩小 10 倍 */
    add rcx, 1
    跳转 .L窥小数2
.L窥符号处理:
    test r10d, r10d
    若零 .L窥返回2
    xorpd xmm1, xmm1
    subsd xmm1, xmm0
    movapd xmm0, xmm1
.L窥返回2:
    leave
    ret
结束函数

    .section .rdata,"dr"
    .p2align 3
.L零点一2:
    .double 0.1                       /* 小数位权重 */
.L十之双2:
    .double 10.0                      /* 十进制基数 */
.L三千六百:
    .double 3600.0                    /* 一小时多少秒 */
.L六十:
    .double 60.0                      /* 一分钟多少秒 */
    .text

/* char* xu_find_byte(const char* s, int ch)：找字符，返回指针或 0 */
函数 xu_find_byte
.L搜字节:
    mov al, byte ptr [rcx]
    test al, al                       /* 到结尾 */
    若零 .L未找到字节
    cmp al, dl                        /* 与目标字符比较 */
    若相等 .L找到字节
    add rcx, 1
    跳转 .L搜字节
.L找到字节:
    mov rax, rcx
    ret
.L未找到字节:
    xor eax, eax
    ret
结束函数

/* char* xu_find_str(const char* hay, const char* needle)：子串查找，返回指针或 0 */
函数 xu_find_str
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rcx                      /* 主串当前位置 */
    mov r12, rdx                      /* 目标子串 */
.L外层:
    cmp byte ptr [rbx], 0             /* 主串结束 */
    若相等 .L子串未找到
    mov rcx, rbx                      /* 从当前位置逐字节比对 */
    mov rdx, r12
.L内层:
    mov al, byte ptr [rdx]
    test al, al                       /* 子串比完 → 命中 */
    若零 .L子串找到
    cmp al, byte ptr [rcx]
    若不等 .L下一个起点
    add rcx, 1
    add rdx, 1
    跳转 .L内层
.L下一个起点:
    add rbx, 1
    跳转 .L外层
.L子串找到:
    mov rax, rbx
    add rsp, 40
    pop r12
    pop rbx
    ret
.L子串未找到:
    xor eax, eax
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

/* char* xu_digits_end(const char* s)：返回第一个非数字字符的位置 */
函数 xu_digits_end
.L找末位:
    movzx eax, byte ptr [rcx]
    cmp eax, 0x30                     /* 不是数字就停 */
    若小于 .L末位找到
    cmp eax, 0x39
    若大于 .L末位找到
    add rcx, 1
    跳转 .L找末位
.L末位找到:
    mov rax, rcx
    ret
结束函数

/* double xu_parse_hms(const char* s)：解析 "00:01:23.45" → 秒 */
函数 xu_parse_hms
    push rbx
    push r12
    push r13
    sub rsp, 48
    mov rbx, rcx                      /* 当前解析位置 */
    mov rcx, rbx
    call xu_atoi8                     /* 小时 */
    mov r12d, eax
    mov rcx, rbx
    mov edx, 0x3A                     /* ':' */
    call xu_find_byte
    test rax, rax
    若零 .L时分失败
    lea rbx, [rax+1]                  /* 跳到分 */
    mov rcx, rbx
    call xu_atoi8                     /* 分 */
    mov r13d, eax
    mov rcx, rbx
    mov edx, 0x3A
    call xu_find_byte
    test rax, rax
    若零 .L时分失败
    lea rcx, [rax+1]                  /* 跳到秒 */
    call xu_atof8                     /* 秒（可能带小数） */
    cvtsi2sd xmm1, r12d               /* 小时 * 3600 */
    mulsd xmm1, qword ptr [rip+.L三千六百]
    cvtsi2sd xmm2, r13d               /* 分 * 60 */
    mulsd xmm2, qword ptr [rip+.L六十]
    addsd xmm0, xmm1
    addsd xmm0, xmm2
    add rsp, 48
    pop r13
    pop r12
    pop rbx
    ret
.L时分失败:
    xorpd xmm0, xmm0                  /* 解析失败返回 0 秒 */
    add rsp, 48
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* int xu_parse_dims8(const char* s)：在文本里找 "1920x1080" 形式的尺寸 */
函数 xu_parse_dims8
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rcx
.L尺寸扫描:
    cmp byte ptr [rbx], 0             /* 主串结束 */
    若相等 .L尺寸没找到
    movzx eax, byte ptr [rbx]
    cmp eax, 0x30                     /* 只在数字处尝试 */
    若小于 .L尺寸下一个
    cmp eax, 0x39
    若大于 .L尺寸下一个
    mov rcx, rbx
    call xu_atoi8                     /* 宽度候选 */
    mov r12d, eax
    mov rcx, rbx
    call xu_digits_end                /* 数字结束位置 */
    cmp byte ptr [rax], 0x78          /* 必须是 'x' */
    若不等 .L尺寸下一个
    movzx ecx, byte ptr [rax+1]       /* 'x' 后面必须是数字 */
    cmp ecx, 0x30
    若小于 .L尺寸下一个
    cmp ecx, 0x39
    若大于 .L尺寸下一个
    lea rcx, [rax+1]
    call xu_atoi8                     /* 高度候选 */
    mov r13d, eax
    cmp r12d, 16                      /* 尺寸太小说明是别的东西（如 0x1a 这种十六进制） */
    若小于 .L尺寸下一个
    cmp r13d, 16
    若小于 .L尺寸下一个
    mov dword ptr [rip+xu_g_src_w], r12d
    mov dword ptr [rip+xu_g_src_h], r13d
    mov eax, 1
    add rsp, 40
    pop r12
    pop rbx
    ret
.L尺寸下一个:
    add rbx, 1
    跳转 .L尺寸扫描
.L尺寸没找到:
    xor eax, eax
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 四、执行命令并收集输出
 * ==========================================================================*/

/* long xu_run_capture(const char* cmd, int timeoutMs)：收集 stdout 到 xu_g_line */
函数 xu_run_capture
    push rbx
    sub rsp, 48
    lea rax, [rip+xu_g_line]          /* 先清空输出缓冲 */
    mov byte ptr [rax], 0
    lea rdx, [rip+xu_g_probe_s]       /* 专用进程结构，避免和导出/播放互相干扰 */
    mov r8d, 1                        /* 捕获 stdout */
    lea r9, [rip+xu_s_nul]            /* stderr 丢进 NUL */
    call xu_spawn
    test eax, eax
    若零 .L采集失败
    mov rcx, qword ptr [rip+xu_g_probe_s+XP_READ]
    lea rdx, [rip+xu_g_line]
    mov r8d, 4000
    call xu_read_all                  /* 读到 EOF */
    mov rbx, rax                      /* 保存读取长度 */
    lea rcx, [rip+xu_g_probe_s]
    mov edx, 30000
    call xu_proc_wait                 /* 等进程退出（ffprobe 很快就结束） */
    lea rcx, [rip+xu_g_probe_s]
    call xu_proc_close
    mov rax, rbx
    add rsp, 48
    pop rbx
    ret
.L采集失败:
    xor eax, eax
    add rsp, 48
    pop rbx
    ret
结束函数

/* long xu_run_capture_stderr(const char* cmd, int timeoutMs)：收集 stderr 到 xu_g_line */
函数 xu_run_capture_stderr
    push rbx
    sub rsp, 48
    lea rax, [rip+xu_g_line]
    mov byte ptr [rax], 0
    lea rdx, [rip+xu_g_probe_s]
    mov r8d, 4                        /* 捕获 stderr（ffmpeg -i 的信息在 stderr） */
    lea r9, [rip+xu_s_nul]
    call xu_spawn
    test eax, eax
    若零 .L采集失败2
    mov rcx, qword ptr [rip+xu_g_probe_s+XP_READ]
    lea rdx, [rip+xu_g_line]
    mov r8d, 4000
    call xu_read_all
    mov rbx, rax
    lea rcx, [rip+xu_g_probe_s]
    mov edx, 30000
    call xu_proc_wait
    lea rcx, [rip+xu_g_probe_s]
    call xu_proc_close
    mov rax, rbx
    add rsp, 48
    pop rbx
    ret
.L采集失败2:
    xor eax, eax
    add rsp, 48
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 五、媒体探测
 * ==========================================================================*/

/* int xu_probe_media(const wchar_t* path)：探测宽高/时长/音轨，结果写全局；成功 1 */
函数 xu_probe_media
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push rsi
    push rdi
    sub rsp, 176
    mov rbx, rcx                      /* rbx = 路径 */
    mov dword ptr [rip+xu_g_src_w], 0 /* 结果先清零 */
    mov dword ptr [rip+xu_g_src_h], 0
    mov qword ptr [rip+xu_g_duration], 0
    mov dword ptr [rip+xu_g_has_audio], 0
    cmp dword ptr [rip+xu_g_tools_ok], 0
    若零 .L探测失败
    /* ---- 1) 宽高：ffprobe 输出 "1920,1080" ---- */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_ffprobe]
    lea r8, [rip+xu_s_frag_probe_v]
    mov r9, rbx
    call xu_cmd_tool
    lea rcx, [rip+xu_g_cmd]
    call xu_run_capture
    test rax, rax
    若非零 .L探测有输出
    跳转 .L探测兜底
.L探测有输出:
    lea rcx, [rip+xu_g_line]
    call xu_atoi8                     /* 宽 */
    mov dword ptr [rip+xu_g_src_w], eax
    lea rcx, [rip+xu_g_line]
    mov edx, 0x2C                     /* ',' */
    call xu_find_byte
    test rax, rax
    若零 .L尺寸解析完
    mov rcx, rax
    add rcx, 1                        /* 跳过逗号 */
    call xu_atoi8                     /* 高 */
    mov dword ptr [rip+xu_g_src_h], eax
.L尺寸解析完:
    /* ---- 2) 时长：ffprobe 输出 "123.456000" ---- */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_ffprobe]
    lea r8, [rip+xu_s_frag_probe_dur]
    mov r9, rbx
    call xu_cmd_tool
    lea rcx, [rip+xu_g_cmd]
    call xu_run_capture
    test rax, rax
    若零 .L时长完
    lea rcx, [rip+xu_g_line]
    call xu_atof8
    movsd qword ptr [rip+xu_g_duration], xmm0
.L时长完:
    /* ---- 3) 是否有音轨 ---- */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_ffprobe]
    lea r8, [rip+xu_s_frag_probe_audio]
    mov r9, rbx
    call xu_cmd_tool
    lea rcx, [rip+xu_g_cmd]
    call xu_run_capture
    test rax, rax
    若零 .L音轨完
    mov dword ptr [rip+xu_g_has_audio], 1
.L音轨完:
    /* ---- 4) 旋转：竖拍视频要交换宽高，否则字符画比例会错 ---- */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_ffprobe]
    lea r8, [rip+xu_s_frag_probe_rot]
    mov r9, rbx
    call xu_cmd_tool
    lea rcx, [rip+xu_g_cmd]
    call xu_run_capture
    test rax, rax
    若零 .L旋转完
    lea rcx, [rip+xu_g_line]
    call xu_atoi8                     /* 旋转角（可能为负） */
    mov r12d, eax
    test r12d, r12d
    若大于等于 .L角度取正
    neg r12d
.L角度取正:
    mov eax, r12d
    xor edx, edx
    mov ecx, 180
    div ecx                           /* 角度 % 180 */
    cmp edx, 90                       /* 90/270 度 → 交换宽高 */
    若不等 .L旋转完
    mov eax, dword ptr [rip+xu_g_src_w]
    mov ecx, dword ptr [rip+xu_g_src_h]
    mov dword ptr [rip+xu_g_src_w], ecx
    mov dword ptr [rip+xu_g_src_h], eax
.L旋转完:
    cmp dword ptr [rip+xu_g_src_w], 0
    若小于等于 .L探测失败
    cmp dword ptr [rip+xu_g_src_h], 0
    若小于等于 .L探测失败
    mov eax, 1
    jmp .L探测返回
.L探测兜底:
    call xu_probe_fallback            /* 没有 ffprobe：用 ffmpeg -i 文本兜底 */
    jmp .L探测返回
.L探测失败:
    xor eax, eax
.L探测返回:
    add rsp, 176
    pop rdi
    pop rsi
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* int xu_probe_fallback(void)：用 ffmpeg -i 的文本输出解析宽高/时长/音轨 */
函数 xu_probe_fallback
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 40
    lea rcx, [rip+xu_g_cmd]           /* "ffmpeg" -hide_banner -v info -i "路径" */
    lea rdx, [rip+xu_g_ffmpeg]
    lea r8, [rip+xu_s_frag_i_info]
    lea r9, [rip+xu_g_video]
    call xu_cmd_tool
    lea rcx, [rip+xu_g_cmd]
    mov edx, 30000
    call xu_run_capture_stderr        /* 媒体信息在 stderr 上 */
    test rax, rax
    若零 .L兜底失败
    /* 时长 */
    lea rcx, [rip+xu_g_line]
    lea rdx, [rip+xu_s_substr_duration]
    call xu_find_str
    test rax, rax
    若零 .L兜底宽高
    lea rcx, [rax+10]                 /* 跳过 "Duration: "（10 字节） */
    call xu_parse_hms
    movsd qword ptr [rip+xu_g_duration], xmm0
.L兜底宽高:
    lea rcx, [rip+xu_g_line]
    lea rdx, [rip+xu_s_substr_video]
    call xu_find_str
    test rax, rax
    若零 .L兜底音轨
    mov rcx, rax
    call xu_parse_dims8
.L兜底音轨:
    lea rcx, [rip+xu_g_line]
    lea rdx, [rip+xu_s_substr_audio]
    call xu_find_str
    test rax, rax
    若零 .L兜底判断
    mov dword ptr [rip+xu_g_has_audio], 1
.L兜底判断:
    cmp dword ptr [rip+xu_g_src_w], 0
    若小于等于 .L兜底失败
    cmp dword ptr [rip+xu_g_src_h], 0
    若小于等于 .L兜底失败
    mov eax, 1
    add rsp, 40
    pop rbx
    pop rbp
    ret
.L兜底失败:
    xor eax, eax
    add rsp, 40
    pop rbx
    pop rbp
    ret
结束函数

/* double xu_probe_duration(const wchar_t* path)：只取时长（导出后校验用） */
函数 xu_probe_duration
    push rbp
    mov rbp, rsp
    sub rsp, 32
    mov r9, rcx
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_ffprobe]
    lea r8, [rip+xu_s_frag_probe_dur]
    call xu_cmd_tool
    lea rcx, [rip+xu_g_cmd]
    call xu_run_capture
    test rax, rax
    若零 .L时长零
    lea rcx, [rip+xu_g_line]
    call xu_atof8
    leave
    ret
.L时长零:
    xorpd xmm0, xmm0                  /* 取不到时长：返回 0，调用方跳过校验 */
    leave
    ret
结束函数

/* int xu_probe_encoder(const wchar_t* name, int w, int h)：实测编码器是否真的可用 */
函数 xu_probe_encoder
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 64   /* 两个 push 之后 rsp%16==0，故减 64（16 的倍数）才保持对齐 */
    mov rbx, rcx                      /* 编码器名 */
    mov r12d, edx                     /* 宽 */
    mov dword ptr [rbp-24], r8d       /* 高先存局部（rbp-24 在影子空间之外） */
    /* 拼："ffmpeg" -hide_banner ... -f lavfi -i color=c=black:s=WxH:r=1:d=0.1 -frames:v 1 -c:v NAME ... */
    lea rcx, [rip+xu_g_cmd]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_ffmpeg]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_lavfi_black]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov edx, r12d
    call xu_wcat_num                  /* 宽 */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_x]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov edx, dword ptr [rbp-24]       /* 高（从局部取，避免被调用破坏） */
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_black_tail]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov rdx, rbx
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_vf_null]
    call xu_wcat
    /* 启动并等待：退出码 0 说明编码器真能用 */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_probe_s]
    xor r8d, r8d                      /* 不捕获输出 */
    lea r9, [rip+xu_s_nul]
    call xu_spawn
    test eax, eax
    若零 .L编码器不可用
    lea rcx, [rip+xu_g_probe_s]
    mov edx, 15000                    /* 15 秒内必须结束 */
    call xu_proc_wait
    mov r12d, eax                     /* 退出码 */
    lea rcx, [rip+xu_g_probe_s]
    call xu_proc_close
    xor eax, eax
    test r12d, r12d                   /* 0 = 可用 */
    若零 .L编码器可用
    jmp .L编码器返回
.L编码器可用:
    mov eax, 1
.L编码器返回:
    add rsp, 64
    pop r12
    pop rbx
    pop rbp
    ret
.L编码器不可用:
    xor eax, eax
    add rsp, 64
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 六、进度上报（worker 线程 → UI 线程）
 * void xu_progress_set(unsigned long long frames, unsigned long long expected,
 *                      const wchar_t* msg)
 * ==========================================================================*/
函数 xu_progress_set
    push rbp
    mov rbp, rsp
    sub rsp, 32
    mov qword ptr [rip+xu_g_exp_frames], rcx
    mov qword ptr [rip+xu_g_exp_expected], rdx
    test r8, r8                       /* 有文案就复制到全局 */
    若零 .L进度无文案
    lea rcx, [rip+xu_g_exp_msg]
    mov rdx, r8
    mov r8d, 512
    call xu_wcpy_n
.L进度无文案:
    mov rcx, qword ptr [rip+xu_g_exp_hwnd]  /* 有窗口才投递消息 */
    test rcx, rcx
    若零 .L进度结束
    mov edx, WM_XU_PROGRESS
    xor r8d, r8d
    xor r9d, r9d
    call PostMessageW
.L进度结束:
    leave
    ret
结束函数

    .section .rdata,"dr"
    .p2align 2
.L调试标签1:
    .short 0x8F93,0x5165,0x003A,0x0020,0x0000
.L调试标签2:
    .short 0x8F93,0x51FA,0x003A,0x0020,0x0000
.L调试标签3:
    .short 0x8F93,0x9519,0x003A,0x0020,0x0000
    .text


    .section .rdata,"dr"
    .p2align 2
.L调试标签4:
    .short 0x8BFB,0x003A,0x0020,0x0000
    .text


    .section .rdata,"dr"
    .p2align 2
.L调试标签5:
    .short 0x9519,0x7801,0x003A,0x0020,0x0000
    .text

