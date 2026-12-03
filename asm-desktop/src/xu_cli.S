/* ============================================================================
 * xu_cli.S —— 命令行模式：--selftest / --render / --export-text / --probe /
 *              --export-video / --ui-snapshot
 *
 * 为什么要有命令行：SPEC 第 7 节要求桌面版能被自动化脚本验证。GUI 程序没法
 * 用脚本点按钮，所以同一套内核再挂一个无窗口入口：构建脚本跑 --selftest 就能
 * 确认“图集 → 渲染 → TXT → PNG → 探测 → 长视频导出 → 同名不覆盖”整条链路。
 *
 * 参数解析：WinMain 里用 CommandLineToArgvW 解析好放进 xu_g_argv/xu_g_argc，
 * 本文件用 xu_cli_arg(索引) 取参数，避免寄存器参数在多次调用中被破坏。
 * ==========================================================================*/
#include "xu_defs.h"
#include "xu_cn.inc"

    .text

/* ==========================================================================
 * 一、小工具
 * ==========================================================================*/

/* wchar_t* xu_cli_arg(int index)：取第 index 个命令行参数（越界返回 0） */
函数 xu_cli_arg
    mov eax, ecx                      /* 索引 */
    cmp eax, dword ptr [rip+xu_g_argc]
    若大于等于 .L参数越界
    mov rdx, qword ptr [rip+xu_g_argv]
    test rdx, rdx
    若零 .L参数越界
    mov rax, qword ptr [rdx+rax*8]    /* 指针数组取第 index 项 */
    test rax, rax
    若零 .L参数越界
    ret
.L参数越界:
    xor eax, eax
    ret
结束函数

/* int xu_cli_check(const wchar_t* label, int ok)：打印“标签 通过/失败” */
函数 xu_cli_check
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rcx                      /* 标签 */
    mov r12d, edx                     /* 结果 */
    call xu_cli_out
    lea rcx, [rip+xu_s_s_space]
    call xu_cli_out
    test r12d, r12d
    若零 .L检查失败
    lea rcx, [rip+xu_s_cli_pass]
    call xu_cli_line
    add rsp, 40
    pop r12
    pop rbx
    ret
.L检查失败:
    lea rcx, [rip+xu_s_cli_fail]
    call xu_cli_line
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

/* void xu_cli_info(const wchar_t* label, unsigned long long value)：打印“标签 数值” */
函数 xu_cli_info
    push rbx
    sub rsp, 48
    mov rbx, rcx
    mov qword ptr [rsp+32], rdx
    call xu_cli_out
    lea rcx, [rip+xu_s_s_space]
    call xu_cli_out
    lea rcx, [rip+xu_g_fmt]
    mov word ptr [rcx], 0
    mov rdx, qword ptr [rsp+32]
    call xu_wcat_num
    lea rcx, [rip+xu_g_fmt]
    call xu_cli_line
    add rsp, 48
    pop rbx
    ret
结束函数

/* void xu_cli_str(const wchar_t* label, const wchar_t* value)：打印“标签 文本” */
函数 xu_cli_str
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rcx
    mov r12, rdx
    call xu_cli_out
    lea rcx, [rip+xu_s_s_space]
    call xu_cli_out
    mov rcx, r12
    call xu_cli_line
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

/* void xu_cli_make_temp(const wchar_t* suffix, wchar_t* out)：生成临时文件路径 */
函数 xu_cli_make_temp
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rcx                      /* 后缀 */
    mov r12, rdx                      /* 输出缓冲 */
    mov ecx, 1024                     /* 参数 1：缓冲字符数 */
    lea rdx, [rip+xu_g_str1]          /* 参数 2：接收系统临时目录（结尾带反斜杠） */
    call GetTempPathW
    mov rcx, r12
    lea rdx, [rip+xu_g_str1]
    call xu_wcpy
    lea rcx, [rip+xu_g_str2]          /* 8 位随机码，避免与别的实例撞名 */
    mov edx, 16
    call xu_random_tag
    mov rcx, r12
    lea rdx, [rip+xu_s_cli_tmp_prefix]
    call xu_wcat
    mov rcx, r12
    lea rdx, [rip+xu_g_str2]
    call xu_wcat
    mov rcx, r12
    mov rdx, rbx
    call xu_wcat
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

/* int xu_cli_write_file(const wchar_t* path, const void* buf, int len) */
函数 xu_cli_write_file
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 64
    mov rbx, rdx                      /* buf */
    mov r12d, r8d                     /* len */
    mov edx, GENERIC_WRITE            /* 参数 2：只写 */
    xor r8d, r8d                      /* 参数 3：不共享（写独占） */
    xor r9d, r9d                      /* 参数 4：安全属性 */
    mov qword ptr [rsp+32], CREATE_ALWAYS
    mov qword ptr [rsp+40], FILE_ATTRIBUTE_NORMAL
    mov qword ptr [rsp+48], 0
    call CreateFileW
    cmp rax, INVALID_HANDLE_VALUE
    若相等 .L写文件失败
    mov qword ptr [rbp-24], rax       /* 保存句柄（局部，不用易失寄存器） */
    mov rcx, rax                      /* 参数 1：句柄 */
    mov rdx, rbx                      /* 参数 2：数据 */
    mov r8d, r12d                     /* 参数 3：字节数 */
    lea r9, [rbp-32]                  /* 参数 4：实写字节数 */
    mov qword ptr [rbp-40], 0         /* 参数 5：无重叠 */
    mov qword ptr [rsp+32], 0
    call WriteFile
    mov r12d, eax                     /* 保存结果 */
    mov rcx, qword ptr [rbp-24]
    call CloseHandle
    mov eax, r12d
    add rsp, 64
    pop r12
    pop rbx
    pop rbp
    ret
.L写文件失败:
    xor eax, eax
    add rsp, 64
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 二、--render：图片 → PNG 字符画
 * argv[0]=--render argv[1]=图片 argv[2]=输出png [列数] [格宽] [格高] [填充0/1]
 * ==========================================================================*/
.equ RD_COLS,  -56
.equ RD_CW,    -60
.equ RD_CH,    -64
.equ RD_FILL,  -68
.equ RD_RGB,   -80
.equ RD_W,     -88
.equ RD_H,     -92
.equ RD_ART,   -104
.equ RD_AW,    -108
.equ RD_AH,    -112

函数 xu_cli_render
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 176
    /* 缺参数就打印用法 */
    cmp dword ptr [rip+xu_g_argc], 4
    若大于等于 .L渲染参数够
    lea rcx, [rip+xu_s_cli_usage]
    call xu_cli_line
    mov eax, 2
    jmp .L渲染返回
.L渲染参数够:
    mov dword ptr [rbp+RD_COLS], XU_DEF_COLUMNS  /* 默认 300 列 */
    mov dword ptr [rbp+RD_CW], XU_CELL_W         /* 默认格宽 4 */
    mov dword ptr [rbp+RD_CH], XU_CELL_H         /* 默认格高 8 */
    mov dword ptr [rbp+RD_FILL], 1               /* 默认填充背景 */
    /* 可选参数：列数 */
    cmp dword ptr [rip+xu_g_argc], 5
    若小于 .L渲染无列数
    mov ecx, 4
    call xu_cli_arg
    test rax, rax
    若零 .L渲染无列数
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rbp+RD_COLS], eax
.L渲染无列数:
    /* 可选参数：格宽 */
    cmp dword ptr [rip+xu_g_argc], 6
    若小于 .L渲染无格宽
    mov ecx, 5
    call xu_cli_arg
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rbp+RD_CW], eax
.L渲染无格宽:
    /* 可选参数：格高 */
    cmp dword ptr [rip+xu_g_argc], 7
    若小于 .L渲染无格高
    mov ecx, 6
    call xu_cli_arg
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rbp+RD_CH], eax
.L渲染无格高:
    /* 可选参数：背景填充 */
    cmp dword ptr [rip+xu_g_argc], 8
    若小于 .L渲染无填充
    mov ecx, 7
    call xu_cli_arg
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rbp+RD_FILL], eax
.L渲染无填充:
    /* 读图片（GDI+） */
    mov ecx, 2
    call xu_cli_arg
    mov rcx, rax
    lea rdx, [rbp+RD_RGB]
    lea r8, [rbp+RD_W]
    lea r9, [rbp+RD_H]
    call xu_gp_load
    test eax, eax
    若非零 .L渲染已加载
    lea rcx, [rip+xu_s_msg_open_fail]
    call xu_cli_line
    mov eax, 3
    jmp .L渲染返回
.L渲染已加载:
    /* 渲染字符画 */
    mov rcx, qword ptr [rbp+RD_RGB]
    mov edx, dword ptr [rbp+RD_W]
    mov r8d, dword ptr [rbp+RD_H]
    mov r9d, dword ptr [rbp+RD_COLS]
    mov eax, dword ptr [rbp+RD_CW]
    mov dword ptr [rsp+32], eax
    mov eax, dword ptr [rbp+RD_CH]
    mov dword ptr [rsp+40], eax
    mov eax, dword ptr [rbp+RD_FILL]
    mov dword ptr [rsp+48], eax
    lea rax, [rbp+RD_ART]
    mov qword ptr [rsp+56], rax
    lea rax, [rbp+RD_AW]
    mov qword ptr [rsp+64], rax
    lea rax, [rbp+RD_AH]
    mov qword ptr [rsp+72], rax
    call xu_engine_render_frame
    test eax, eax
    若非零 .L渲染成图
    lea rcx, [rip+xu_s_cli_fail]
    call xu_cli_line
    mov eax, 4
    jmp .L渲染返回
.L渲染成图:
    /* 保存 PNG/JPEG（按扩展名选编码器） */
    mov ecx, 3
    call xu_cli_arg
    mov rcx, rax
    mov rdx, qword ptr [rbp+RD_ART]
    mov r8d, dword ptr [rbp+RD_AW]
    mov r9d, dword ptr [rbp+RD_AH]
    call xu_gp_save
    mov r12d, eax                     /* 保存结果 */
    /* 打印“渲染 WxH（N 列 × M 行）” */
    lea rcx, [rip+xu_g_str1]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_cli_render]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    mov edx, dword ptr [rbp+RD_AW]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_s_x]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    mov edx, dword ptr [rbp+RD_AH]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str1]
    call xu_cli_line
    /* 打印输出路径 */
    lea rcx, [rip+xu_s_cli_output]
    mov ecx, 3
    call xu_cli_arg
    mov rdx, rax
    lea rcx, [rip+xu_s_cli_output]
    call xu_cli_str
    /* 释放缓冲 */
    mov rcx, qword ptr [rbp+RD_RGB]
    call xu_free
    mov rcx, qword ptr [rbp+RD_ART]
    call xu_free
    xor eax, eax
    test r12d, r12d                   /* 保存失败返回 5 */
    若非零 .L渲染返回
    mov eax, 5
.L渲染返回:
    add rsp, 176
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 三、--export-text：图片 → TXT 字符画
 * ==========================================================================*/
.equ TX_COLS, -56
.equ TX_RGB,  -64
.equ TX_W,    -72
.equ TX_H,    -76
.equ TX_GRID, -88
.equ TX_ROWS, -92
.equ TX_TEXT, -104

函数 xu_cli_export_text
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 176
    cmp dword ptr [rip+xu_g_argc], 4
    若大于等于 .L文本参数够
    lea rcx, [rip+xu_s_cli_usage]
    call xu_cli_line
    mov eax, 2
    jmp .L文本返回
.L文本参数够:
    mov dword ptr [rbp+TX_COLS], XU_DEF_COLUMNS
    cmp dword ptr [rip+xu_g_argc], 5
    若小于 .L文本无列数
    mov ecx, 4
    call xu_cli_arg
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rbp+TX_COLS], eax
.L文本无列数:
    mov ecx, 2
    call xu_cli_arg
    mov rcx, rax
    lea rdx, [rbp+TX_RGB]
    lea r8, [rbp+TX_W]
    lea r9, [rbp+TX_H]
    call xu_gp_load
    test eax, eax
    若非零 .L文本已加载
    lea rcx, [rip+xu_s_msg_open_fail]
    call xu_cli_line
    mov eax, 3
    jmp .L文本返回
.L文本已加载:
    mov rcx, qword ptr [rbp+TX_RGB]
    mov edx, dword ptr [rbp+TX_W]
    mov r8d, dword ptr [rbp+TX_H]
    mov r9d, dword ptr [rbp+TX_COLS]
    lea rax, [rbp+TX_GRID]
    mov qword ptr [rsp+32], rax
    lea rax, [rbp+TX_ROWS]
    mov qword ptr [rsp+40], rax
    call xu_engine_prepare_grid
    test eax, eax
    若非零 .L文本有网格
    lea rcx, [rip+xu_s_cli_fail]
    call xu_cli_line
    mov eax, 4
    jmp .L文本返回
.L文本有网格:
    /* 文本缓冲：rows*(cols+1)+1 字节 */
    mov eax, dword ptr [rbp+TX_ROWS]
    mov ecx, dword ptr [rbp+TX_COLS]
    add ecx, 1
    imul eax, ecx
    add eax, 1
    movsxd rcx, eax
    call xu_alloc
    test rax, rax
    若零 .L文本失败
    mov qword ptr [rbp+TX_TEXT], rax
    mov rcx, qword ptr [rbp+TX_GRID]
    mov edx, dword ptr [rbp+TX_COLS]
    mov r8d, dword ptr [rbp+TX_ROWS]
    mov r9, rax
    call xu_engine_text_grid
    /* 写文件 */
    mov ecx, 3
    call xu_cli_arg
    mov rcx, rax
    mov rdx, qword ptr [rbp+TX_TEXT]
    mov eax, dword ptr [rbp+TX_ROWS]
    mov r8d, dword ptr [rbp+TX_COLS]
    add r8d, 1
    imul eax, r8d
    mov r8d, eax                      /* 字节数 = rows*(cols+1) */
    call xu_cli_write_file
    mov r12d, eax
    /* 打印行列数 */
    lea rcx, [rip+xu_g_str1]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_cli_txt]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    mov edx, dword ptr [rbp+TX_COLS]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_s_x]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    mov edx, dword ptr [rbp+TX_ROWS]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str1]
    call xu_cli_line
    mov ecx, 3
    call xu_cli_arg
    mov rdx, rax
    lea rcx, [rip+xu_s_cli_output]
    call xu_cli_str
    mov rcx, qword ptr [rbp+TX_GRID]
    call xu_free
    mov rcx, qword ptr [rbp+TX_TEXT]
    call xu_free
    mov rcx, qword ptr [rbp+TX_RGB]
    call xu_free
    xor eax, eax
    test r12d, r12d
    若非零 .L文本返回
    mov eax, 5
    jmp .L文本返回
.L文本失败:
    xor eax, eax
    mov eax, 4
.L文本返回:
    add rsp, 176
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 四、--probe：探测视频信息
 * ==========================================================================*/
函数 xu_cli_probe
    push rbp
    mov rbp, rsp
    sub rsp, 64
    cmp dword ptr [rip+xu_g_argc], 3
    若大于等于 .L探测参数够
    lea rcx, [rip+xu_s_cli_usage]
    call xu_cli_line
    mov eax, 2
    leave
    ret
.L探测参数够:
    mov ecx, 2
    call xu_cli_arg
    mov rcx, rax
    call xu_probe_media
    test eax, eax
    若非零 .L探测成功
    lea rcx, [rip+xu_s_cli_fail]
    call xu_cli_line
    mov eax, 3
    leave
    ret
.L探测成功:
    /* “视频 1920x1080” */
    lea rcx, [rip+xu_g_str1]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_cli_video]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    mov edx, dword ptr [rip+xu_g_src_w]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_s_x]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    mov edx, dword ptr [rip+xu_g_src_h]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str1]
    call xu_cli_line
    /* “时长 123.45” */
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_cli_duration]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    movsd xmm0, qword ptr [rip+xu_g_duration]
    call xu_wcat_f2
    lea rcx, [rip+xu_g_str2]
    call xu_cli_line
    /* “音频 1/0” */
    mov edx, dword ptr [rip+xu_g_has_audio]
    lea rcx, [rip+xu_s_cli_audio]
    call xu_cli_info
    xor eax, eax
    leave
    ret
结束函数

/* ==========================================================================
 * 五、--export-video：导出字符视频
 * argv: --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf]
 *       [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
 * ==========================================================================*/
函数 xu_cli_export_video
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 48
    cmp dword ptr [rip+xu_g_argc], 4
    若大于等于 .L导出参数够
    lea rcx, [rip+xu_s_cli_usage]
    call xu_cli_line
    mov eax, 2
    add rsp, 48
    pop r12
    pop rbx
    pop rbp
    ret
.L导出参数够:
    /* 输入路径 */
    mov ecx, 2
    call xu_cli_arg
    lea rcx, [rip+xu_g_exp_input]
    mov rdx, rax
    mov r8d, 1024
    call xu_wcpy_n
    /* 输出路径 */
    mov ecx, 3
    call xu_cli_arg
    lea rcx, [rip+xu_g_exp_target]
    mov rdx, rax
    mov r8d, 1024
    call xu_wcpy_n
    /* 默认参数 */
    mov dword ptr [rip+xu_g_exp_cols], XU_DEF_COLUMNS
    mov dword ptr [rip+xu_g_exp_fps], XU_DEF_FPS
    mov dword ptr [rip+xu_g_exp_gpu], ENC_AUTO
    mov dword ptr [rip+xu_g_exp_codec], 0
    mov dword ptr [rip+xu_g_exp_quality], 1
    mov dword ptr [rip+xu_g_exp_audio], 1
    mov dword ptr [rip+xu_g_exp_fill], 1
    mov dword ptr [rip+xu_g_exp_mux], 0
    /* [列数] */
    cmp dword ptr [rip+xu_g_argc], 5
    若小于 .L导出无列数
    mov ecx, 4
    call xu_cli_arg
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rip+xu_g_exp_cols], eax
.L导出无列数:
    /* [fps] */
    cmp dword ptr [rip+xu_g_argc], 6
    若小于 .L导出无帧率
    mov ecx, 5
    call xu_cli_arg
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rip+xu_g_exp_fps], eax
.L导出无帧率:
    /* [gpu 偏好] */
    cmp dword ptr [rip+xu_g_argc], 7
    若小于 .L导出无GPU
    mov ecx, 6
    call xu_cli_arg
    mov rbx, rax
    mov rcx, rbx
    lea rdx, [rip+.Lascii_cpu]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L试NVENC
    mov dword ptr [rip+xu_g_exp_gpu], ENC_CPU
    跳转 .L导出无GPU
.L试NVENC:
    mov rcx, rbx
    lea rdx, [rip+.Lascii_nvenc]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L试QSV
    mov dword ptr [rip+xu_g_exp_gpu], ENC_NVENC
    跳转 .L导出无GPU
.L试QSV:
    mov rcx, rbx
    lea rdx, [rip+.Lascii_qsv]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L试AMF
    mov dword ptr [rip+xu_g_exp_gpu], ENC_QSV
    跳转 .L导出无GPU
.L试AMF:
    mov rcx, rbx
    lea rdx, [rip+.Lascii_amf]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L导出无GPU
    mov dword ptr [rip+xu_g_exp_gpu], ENC_AMF
.L导出无GPU:
    /* [h264|hevc] */
    cmp dword ptr [rip+xu_g_argc], 8
    若小于 .L导出无编码
    mov ecx, 7
    call xu_cli_arg
    mov rcx, rax
    lea rdx, [rip+.Lascii_hevc]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L导出无编码
    mov dword ptr [rip+xu_g_exp_codec], 1
.L导出无编码:
    /* [质量 0-2] */
    cmp dword ptr [rip+xu_g_argc], 9
    若小于 .L导出无质量
    mov ecx, 8
    call xu_cli_arg
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rip+xu_g_exp_quality], eax
.L导出无质量:
    /* [填充 0/1] */
    cmp dword ptr [rip+xu_g_argc], 10
    若小于 .L导出无填充
    mov ecx, 9
    call xu_cli_arg
    mov rcx, rax
    call xu_wtoi
    mov dword ptr [rip+xu_g_exp_fill], eax
.L导出无填充:
    /* [mp4|mkv] */
    cmp dword ptr [rip+xu_g_argc], 11
    若小于 .L导出无封装
    mov ecx, 10
    call xu_cli_arg
    mov rcx, rax
    lea rdx, [rip+.Lascii_mkv]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L导出无封装
    mov dword ptr [rip+xu_g_exp_mux], 1
.L导出无封装:
    xor eax, eax                      /* 取消标志：CLI 不取消 */
    mov dword ptr [rip+xu_g_exp_cancel], 0
    xor ecx, ecx                      /* 进度投递目标为 0：纯命令行 */
    call xu_export_run
    mov r12d, eax                     /* 结果码 */
    /* 打印结果 */
    cmp r12d, EXP_OK
    若不等 .L导出不成功
    mov ecx, 3
    call xu_cli_arg                   /* 输出路径在第 2 个参数，这里只打印真实产物路径 */
    lea rcx, [rip+xu_s_cli_output]
    lea rdx, [rip+xu_g_exp_out]
    call xu_cli_str
    lea rcx, [rip+xu_s_cli_frame]
    mov rdx, qword ptr [rip+xu_g_exp_frames]
    call xu_cli_info
    lea rcx, [rip+xu_s_cli_result]
    lea rdx, [rip+xu_g_exp_encoder]
    call xu_cli_str
    xor eax, eax
    add rsp, 48
    pop r12
    pop rbx
    pop rbp
    ret
.L导出不成功:
    lea rcx, [rip+xu_s_cli_result]
    lea rdx, [rip+xu_g_exp_err]
    call xu_cli_str
    mov eax, 1
    add rsp, 48
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

    .section .rdata,"dr"
.Lascii_cpu:
    .asciz "cpu"
.Lascii_nvenc:
    .asciz "nvenc"
.Lascii_qsv:
    .asciz "qsv"
.Lascii_amf:
    .asciz "amf"
.Lascii_hevc:
    .asciz "hevc"
.Lascii_mkv:
    .asciz "mkv"
    .text

/* ==========================================================================
 * 六、--selftest：全链路自检
 *   1. 图集解码    2. 渲染非空   3. TXT 非空   4. PNG 落盘
 *   5. ffmpeg 生成 4 秒视频 + 1 秒音频 → 探测时长≈4 秒
 *   6. 导出字符视频：帧数、产物、时长校验全部通过
 *   7. 同名再导出 → 自动生成 _1，绝不覆盖
 * 全部通过返回 0，否则返回 1（构建脚本据此判断）
 * ==========================================================================*/
.equ SE_RGB,   -56
.equ SE_ART,   -64
.equ SE_AW,    -72
.equ SE_AH,    -76
.equ SE_GRID,  -88
.equ SE_ROWS,  -92
.equ SE_TEXT,  -104
.equ SE_FAIL,  -108
.equ SE_FIRST, -120
.equ SE_W,     -124
.equ SE_H,     -128

函数 xu_cli_selftest
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 240
    mov dword ptr [rbp+SE_FAIL], 0    /* 失败计数 */
    lea rcx, [rip+xu_s_cli_selftest_begin]
    call xu_cli_line
    /* ---- 1. 图集 ---- */
    call xu_atlas_init
    test eax, eax
    若零 .L自检图集失败
    lea rax, [rip+xu_g_order]
    cmp byte ptr [rax], 0             /* 字符顺序表第一项非空即视为正常 */
    若零 .L自检图集失败
    lea rcx, [rip+xu_s_cli_atlas]
    mov edx, 1
    call xu_cli_check
    跳转 .L自检渲染
.L自检图集失败:
    lea rcx, [rip+xu_s_cli_atlas]
    xor edx, edx
    call xu_cli_check
    add dword ptr [rbp+SE_FAIL], 1
.L自检渲染:
    /* ---- 2. 生成渐变测试图并渲染 ---- */
    mov dword ptr [rbp+SE_W], 320
    mov dword ptr [rbp+SE_H], 180
    mov ecx, 320*180*3                /* 172800 字节 */
    call xu_alloc
    test rax, rax
    若零 .L自检渲染失败
    mov qword ptr [rbp+SE_RGB], rax
    mov rdi, rax                      /* rdi = 写指针 */
    xor r13d, r13d                    /* y */
.L渐变行:
    cmp r13d, 180
    若大于等于 .L渐变完成
    xor r14d, r14d                    /* x */
.L渐变的列:
    cmp r14d, 320
    若大于等于 .L渐变下一行
    /* r = x*255/319：水平渐变 */
    mov eax, r14d
    imul eax, eax, 255
    xor edx, edx
    mov ecx, 319
    div ecx
    mov byte ptr [rdi], al
    /* g = y*255/179：垂直渐变 */
    mov eax, r13d
    imul eax, eax, 255
    xor edx, edx
    mov ecx, 179
    div ecx
    mov byte ptr [rdi+1], al
    mov byte ptr [rdi+2], 128         /* 蓝色固定 128，保证有色彩变化 */
    add rdi, 3
    add r14d, 1
    跳转 .L渐变的列
.L渐变下一行:
    add r13d, 1
    跳转 .L渐变行
.L渐变完成:
    mov rcx, qword ptr [rbp+SE_RGB]
    mov edx, dword ptr [rbp+SE_W]
    mov r8d, dword ptr [rbp+SE_H]
    mov r9d, 80                       /* 80 列 */
    mov dword ptr [rsp+32], XU_CELL_W
    mov dword ptr [rsp+40], XU_CELL_H
    mov dword ptr [rsp+48], 1         /* 填充背景 */
    lea rax, [rbp+SE_ART]
    mov qword ptr [rsp+56], rax
    lea rax, [rbp+SE_AW]
    mov qword ptr [rsp+64], rax
    lea rax, [rbp+SE_AH]
    mov qword ptr [rsp+72], rax
    call xu_engine_render_frame
    test eax, eax
    若零 .L自检渲染失败
    /* 检查：宽度必须是 80*4=320，且像素不全为 0 */
    cmp dword ptr [rbp+SE_AW], 320
    若不等 .L自检渲染失败
    mov rsi, qword ptr [rbp+SE_ART]
    xor r13d, r13d                    /* 采样前 4096 字节 */
    xor r12d, r12d                    /* 非零字节计数 */
.L像素检查:
    cmp r13d, 4096
    若大于等于 .L像素检查完
    cmp byte ptr [rsi+r13], 0
    若相等 .L像素下一个
    add r12d, 1
.L像素下一个:
    add r13d, 1
    跳转 .L像素检查
.L像素检查完:
    test r12d, r12d
    若零 .L自检渲染失败
    lea rcx, [rip+xu_s_cli_render]
    mov edx, 1
    call xu_cli_check
    跳转 .L自检文本
.L自检渲染失败:
    lea rcx, [rip+xu_s_cli_render]
    xor edx, edx
    call xu_cli_check
    add dword ptr [rbp+SE_FAIL], 1
    mov qword ptr [rbp+SE_ART], 0
.L自检文本:
    /* ---- 3. TXT 非空 ---- */
    mov rcx, qword ptr [rbp+SE_RGB]
    test rcx, rcx
    若零 .L自检文本失败
    mov edx, dword ptr [rbp+SE_W]
    mov r8d, dword ptr [rbp+SE_H]
    mov r9d, 40                       /* 40 列 */
    lea rax, [rbp+SE_GRID]
    mov qword ptr [rsp+32], rax
    lea rax, [rbp+SE_ROWS]
    mov qword ptr [rsp+40], rax
    call xu_engine_prepare_grid
    test eax, eax
    若零 .L自检文本失败
    /* 文本缓冲 rows*(40+1)+1 */
    mov eax, dword ptr [rbp+SE_ROWS]
    imul eax, eax, 41
    add eax, 1
    movsxd rcx, eax
    call xu_alloc
    test rax, rax
    若零 .L自检文本失败
    mov qword ptr [rbp+SE_TEXT], rax
    mov rcx, qword ptr [rbp+SE_GRID]
    mov edx, 40
    mov r8d, dword ptr [rbp+SE_ROWS]
    mov r9, rax
    call xu_engine_text_grid
    mov rax, qword ptr [rbp+SE_TEXT]
    cmp byte ptr [rax], 0             /* 首字符非 0 说明确实生成了内容 */
    若零 .L自检文本失败
    lea rcx, [rip+xu_s_cli_txt]
    mov edx, 1
    call xu_cli_check
    跳转 .L自检PNG
.L自检文本失败:
    lea rcx, [rip+xu_s_cli_txt]
    xor edx, edx
    call xu_cli_check
    add dword ptr [rbp+SE_FAIL], 1
.L自检PNG:
    /* ---- 4. 保存 PNG ---- */
    lea rcx, [rip+.L自检后缀png]
    lea rdx, [rip+xu_g_selftest_png]
    call xu_cli_make_temp
    lea rcx, [rip+xu_g_selftest_png]
    mov rdx, qword ptr [rbp+SE_ART]
    mov r8d, dword ptr [rbp+SE_AW]
    mov r9d, dword ptr [rbp+SE_AH]
    call xu_gp_save
    test eax, eax
    若零 .L自检PNG失败
    lea rcx, [rip+xu_g_selftest_png]
    call xu_file_size
    cmp rax, 512                      /* 一张真的 PNG 不可能小于 512 字节 */
    若小于等于 .L自检PNG失败
    lea rcx, [rip+xu_s_cli_png]
    mov edx, 1
    call xu_cli_check
    跳转 .L自检探测
.L自检PNG失败:
    lea rcx, [rip+xu_s_cli_png]
    xor edx, edx
    call xu_cli_check
    add dword ptr [rbp+SE_FAIL], 1
.L自检探测:
    /* ---- 5. ffmpeg 生成 4 秒视频 + 1 秒音频，再探测（验证“短音频不截断”） ---- */
    cmp dword ptr [rip+xu_g_tools_ok], 0
    若零 .L自检跳过媒体
    lea rcx, [rip+.L自检后缀mp4]
    lea rdx, [rip+xu_g_selftest_video]
    call xu_cli_make_temp
    /* 拼生成命令："ffmpeg" <frag_testsrc> "路径" */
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
    lea rdx, [rip+xu_s_frag_testsrc]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_selftest_video]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_probe_s]
    xor r8d, r8d                      /* 不需要捕获输出 */
    lea r9, [rip+xu_s_nul]
    call xu_spawn
    test eax, eax
    若零 .L自检生成失败
    lea rcx, [rip+xu_g_probe_s]
    mov edx, 120000                   /* 最多等 2 分钟 */
    call xu_proc_wait
    lea rcx, [rip+xu_g_probe_s]
    call xu_proc_close
    /* 探测生成结果 */
    lea rcx, [rip+xu_g_selftest_video]
    call xu_probe_media
    test eax, eax
    若零 .L自检生成失败
    cmp dword ptr [rip+xu_g_src_w], 320
    若不等 .L自检生成失败
    cmp dword ptr [rip+xu_g_src_h], 180
    若不等 .L自检生成失败
    cmp dword ptr [rip+xu_g_has_audio], 0
    若相等 .L自检生成失败
    movsd xmm0, qword ptr [rip+xu_g_duration]
    comisd xmm0, qword ptr [rip+.L三点六]   /* 时长必须 ≈4 秒（不是 1 秒） */
    若进位 .L自检生成失败
    comisd xmm0, qword ptr [rip+.L四点四]
    若无进位 .L自检生成失败
    lea rcx, [rip+xu_s_cli_probe]
    mov edx, 1
    call xu_cli_check
    /* ---- 6. 导出字符视频 ---- */
    call xu_cli_selftest_export
    test eax, eax
    若零 .L自检导出失败
    lea rcx, [rip+xu_s_cli_export]
    mov edx, 1
    call xu_cli_check
    跳转 .L自检清理
.L自检导出失败:
    lea rcx, [rip+xu_s_cli_export]
    xor edx, edx
    call xu_cli_check
    add dword ptr [rbp+SE_FAIL], 1
    跳转 .L自检清理
.L自检生成失败:
    lea rcx, [rip+xu_s_cli_probe]
    xor edx, edx
    call xu_cli_check
    add dword ptr [rbp+SE_FAIL], 1
    跳转 .L自检清理
.L自检跳过媒体:
    /* 没有 ffmpeg：探测/导出两项跳过（不算失败，但会明确提示） */
    lea rcx, [rip+xu_s_cli_probe]
    lea rdx, [rip+xu_s_msg_no_ffmpeg]
    call xu_cli_str
.L自检清理:
    /* ---- 7. 清理临时文件 ---- */
    lea rcx, [rip+xu_g_selftest_png]
    call xu_delete_file
    lea rcx, [rip+xu_g_selftest_txt]
    call xu_delete_file
    lea rcx, [rip+xu_g_selftest_video]
    call xu_delete_file
    lea rcx, [rip+xu_g_selftest_out]
    call xu_delete_file
    /* 可能存在的 _1 产物也要删干净 */
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_g_selftest_out]
    call xu_wcpy
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+.L自检后缀一]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    call xu_delete_file
    /* 释放内存 */
    mov rcx, qword ptr [rbp+SE_RGB]
    call xu_free
    mov rcx, qword ptr [rbp+SE_ART]
    call xu_free
    mov rcx, qword ptr [rbp+SE_GRID]
    call xu_free
    mov rcx, qword ptr [rbp+SE_TEXT]
    call xu_free
    /* ---- 汇总 ---- */
    cmp dword ptr [rbp+SE_FAIL], 0
    若不等 .L自检不通过
    lea rcx, [rip+xu_s_cli_done]
    call xu_cli_line
    xor eax, eax                      /* 全部通过 */
    jmp .L自检返回
.L自检不通过:
    lea rcx, [rip+xu_s_cli_abort]
    call xu_cli_line
    mov eax, 1
.L自检返回:
    add rsp, 240
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret
结束函数

    .section .rdata,"dr"
    .p2align 2
.L自检后缀png:
    .short 0x002D,0x0073,0x0065,0x006C,0x0066,0x002E,0x0070,0x006E,0x0067,0x0000   /* "-self.png" */
.L自检后缀mp4:
    .short 0x002D,0x0073,0x0065,0x006C,0x0066,0x002E,0x006D,0x0070,0x0034,0x0000   /* "-self.mp4" */
.L自检后缀一:
    .short 0x005F,0x0031,0x002E,0x006D,0x0070,0x0034,0x0000                        /* "_1.mp4" */
    .p2align 3
.L三点六:
    .double 3.6                       /* 时长下限：4 秒视频允许的误差 */
.L四点四:
    .double 4.4                       /* 时长上限 */
    .text

/* ==========================================================================
 * 七、自检里的导出环节：导一次 + 同名再导一次（验证 _1 不覆盖）
 * int xu_cli_selftest_export(void)
 * ==========================================================================*/
函数 xu_cli_selftest_export
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 48
    /* 目标路径：临时目录\xu-asm-<随机>-out.mp4 */
    lea rcx, [rip+.L导出后缀]
    lea rdx, [rip+xu_g_selftest_out]
    call xu_cli_make_temp
    /* 参数：源视频 → 目标，60 列 10fps，CPU 编码，质量中，带音频，填充背景，MP4 */
    lea rcx, [rip+xu_g_exp_input]
    lea rdx, [rip+xu_g_selftest_video]
    mov r8d, 1024
    call xu_wcpy_n
    lea rcx, [rip+xu_g_exp_target]
    lea rdx, [rip+xu_g_selftest_out]
    mov r8d, 1024
    call xu_wcpy_n
    mov dword ptr [rip+xu_g_exp_cols], 60
    mov dword ptr [rip+xu_g_exp_fps], 10
    mov dword ptr [rip+xu_g_exp_codec], 0
    mov dword ptr [rip+xu_g_exp_mux], 0
    mov dword ptr [rip+xu_g_exp_quality], 1
    mov dword ptr [rip+xu_g_exp_gpu], ENC_CPU   /* 自检固定用 CPU，结果可复现 */
    mov dword ptr [rip+xu_g_exp_audio], 1
    mov dword ptr [rip+xu_g_exp_fill], 1
    mov dword ptr [rip+xu_g_exp_cancel], 0
    xor ecx, ecx                      /* 不投递进度消息 */
    call xu_export_run
    cmp eax, EXP_OK
    若不等 .L自检导出失败2
    /* 帧数应约等于 4 秒 × 10fps = 40，允许 ±2 帧误差 */
    mov rax, qword ptr [rip+xu_g_exp_frames]
    cmp rax, 38
    若小于 .L自检导出失败2
    cmp rax, 42
    若大于 .L自检导出失败2
    /* 产物必须存在且不是空壳 */
    lea rcx, [rip+xu_g_selftest_out]
    call xu_file_size
    cmp rax, 2000
    若小于 .L自检导出失败2
    /* 第一次导出的真实路径记下来，用于比对“同名 → _1” */
    lea rcx, [rip+xu_g_str3]
    lea rdx, [rip+xu_g_exp_out]
    mov r8d, 1024
    call xu_wcpy_n
    /* ---- 同名再导一次：必须自动加 _1，绝不覆盖 ---- */
    xor ecx, ecx
    call xu_export_run
    cmp eax, EXP_OK
    若不等 .L自检导出失败2
    /* 新路径必须与原路径不同（说明加了 _1） */
    lea rcx, [rip+xu_g_exp_out]
    lea rdx, [rip+xu_g_str3]
    call xu_wcmp
    test eax, eax
    若零 .L自检导出失败2
    lea rcx, [rip+xu_g_exp_out]
    call xu_file_size
    cmp rax, 2000
    若小于 .L自检导出失败2
    /* 第二个产物也删掉（避免留下垃圾）：用 _1 路径 */
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_g_exp_out]
    mov r8d, 1024
    call xu_wcpy_n
    lea rcx, [rip+xu_g_str1]
    call xu_delete_file
    mov eax, 1
    add rsp, 48
    pop r12
    pop rbx
    pop rbp
    ret
.L自检导出失败2:
    xor eax, eax
    add rsp, 48
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

    .section .rdata,"dr"
    .p2align 2
.L导出后缀:
    .short 0x002D,0x006F,0x0075,0x0074,0x002E,0x006D,0x0070,0x0034,0x0000          /* "-out.mp4" */
    .text

/* ==========================================================================
 * 八、命令分发
 * int xu_cli_dispatch(void)：返回进程退出码
 * ==========================================================================*/
函数 xu_cli_dispatch
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 40
    mov dword ptr [rip+xu_g_cli_mode], 1  /* 标记命令行模式（不建窗口） */
    cmp dword ptr [rip+xu_g_argc], 2
    若大于等于 .L分发有参数
    lea rcx, [rip+xu_s_cli_usage]
    call xu_cli_line
    mov eax, 2
    jmp .L分发返回
.L分发有参数:
    mov ecx, 1
    call xu_cli_arg
    mov rbx, rax                      /* rbx = argv[1] */
    /* --selftest */
    mov rcx, rbx
    lea rdx, [rip+.L开关自检]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L试渲染
    call xu_cli_selftest
    jmp .L分发返回
.L试渲染:
    mov rcx, rbx
    lea rdx, [rip+.L开关渲染]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L试快照
    call xu_cli_render
    jmp .L分发返回
.L试快照:
    /* --ui-snapshot 与 --render 等价（都是把一帧渲染成 PNG） */
    mov rcx, rbx
    lea rdx, [rip+.L开关注快照]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L试导文本
    call xu_cli_render
    jmp .L分发返回
.L试导文本:
    mov rcx, rbx
    lea rdx, [rip+.L开关文本]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L试探测
    call xu_cli_export_text
    jmp .L分发返回
.L试探测:
    mov rcx, rbx
    lea rdx, [rip+.L开关探测]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L试导出视频
    call xu_cli_probe
    jmp .L分发返回
.L试导出视频:
    mov rcx, rbx
    lea rdx, [rip+.L开关导出视频]
    call xu_wicmp_ascii_ci
    test eax, eax
    若非零 .L未知命令
    call xu_cli_export_video
    jmp .L分发返回
.L未知命令:
    lea rcx, [rip+xu_s_cli_usage]
    call xu_cli_line
    mov eax, 2
.L分发返回:
    add rsp, 40
    pop rbx
    pop rbp
    ret
结束函数

    .section .rdata,"dr"
.L开关自检:
    .asciz "--selftest"
.L开关渲染:
    .asciz "--render"
.L开关注快照:
    .asciz "--ui-snapshot"
.L开关文本:
    .asciz "--export-text"
.L开关探测:
    .asciz "--probe"
.L开关导出视频:
    .asciz "--export-video"
    .text

