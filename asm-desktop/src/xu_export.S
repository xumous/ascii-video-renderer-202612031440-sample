/* ============================================================================
 * xu_export.S —— 字符视频导出（含 SPEC 第 3 节的长视频不截断修复）
 *
 * 数据流（流式，不缓存整段视频，长视频内存恒定）：
 *   ffmpeg 解码进程 ──rawvideo rgb24(列×行)──> 本程序逐帧渲染
 *        ──rawvideo rgb24(列×4 × 行×8)──> ffmpeg 编码进程 ──> 临时文件
 *   全部帧写完且校验通过 → 原子改名成目标名（同名自动 _1，绝不覆盖）
 *
 * 四条硬性防线（对应原版 bug 的根因）：
 *   1. 音频 -af apad + -shortest：用“视频”长度收尾，短音轨不再截断视频；
 *   2. 逐帧 64 位计数，结束时校验 实际帧数 ≥ 期望帧数×0.98，否则判“导出中断”；
 *   3. 完成后用 ffprobe 读产物时长，与 帧数/帧率 比对（容差 1.5% 且 ≥0.5 秒）；
 *   4. 全程写临时文件，校验通过才 MoveFileW 改名；目标已存在就追加 _1、_2…
 * ==========================================================================*/
#include "xu_defs.h"
#include "xu_cn.inc"

    .text

/* ==========================================================================
 * 内部：把“质量档位 + 编码器名”翻译成 ffmpeg 参数，追加到 xu_g_cmd2
 * void xu_export_quality(const wchar_t* encoder)
 * ==========================================================================*/
私有函数 xu_export_quality
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rcx                      /* 编码器名 */
    /* 判断是否 libx 开头（CPU 编码器用 CRF，硬件编码器用码率） */
    mov rcx, rbx
    call xu_wlen
    cmp rax, 4                        /* "libx" 至少 4 个字符 */
    若小于 .L质量码率
    cmp word ptr [rbx], 0x6C          /* 'l' */
    若不等 .L质量码率
    cmp word ptr [rbx+2], 0x69        /* 'i' */
    若不等 .L质量码率
    cmp word ptr [rbx+4], 0x62        /* 'b' */
    若不等 .L质量码率
    lea rcx, [rip+xu_g_cmd2]          /* 追加 " -preset medium -crf " */
    lea rdx, [rip+xu_s_frag_crf]
    call xu_wcat
    /* CRF：libx265 用 20/26/30，libx264 用 18/23/28（H.265 同画质要更高 CRF） */
    mov eax, dword ptr [rip+xu_g_exp_quality]
    lea r12, [rip+.LCRF264]           /* 默认 H.264 表 */
    mov ecx, dword ptr [rip+xu_g_exp_codec]
    test ecx, ecx
    若零 .L选表完
    lea r12, [rip+.LCRF265]           /* HEVC 表 */
.L选表完:
    movsxd rax, eax
    mov edx, dword ptr [r12+rax*4]    /* 按质量档取 CRF 值 */
    lea rcx, [rip+xu_g_cmd2]
    call xu_wcat_num
    add rsp, 40
    pop r12
    pop rbx
    ret
.L质量码率:
    lea rcx, [rip+xu_g_cmd2]          /* 硬件编码器： -b:v 10M/6M/3M */
    lea rdx, [rip+xu_s_frag_bv]
    call xu_wcat
    mov eax, dword ptr [rip+xu_g_exp_quality]
    lea r12, [rip+.L码率表]           /* 三档码率字符串指针表 */
    movsxd rax, eax
    mov rdx, qword ptr [r12+rax*8]
    lea rcx, [rip+xu_g_cmd2]
    call xu_wcat
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

    .section .rdata,"dr"
    .p2align 4
.LCRF264:
    .long 18, 23, 28                  /* H.264 三档质量 */
.LCRF265:
    .long 20, 26, 30                  /* H.265 三档质量 */
.L码率表:
    .quad xu_s_bitrate_hi, xu_s_bitrate_mid, xu_s_bitrate_lo
    .text

/* ==========================================================================
 * int xu_export_run(HWND hwnd)：执行一次导出；返回 EXP_OK / EXP_FAIL / EXP_CANCEL
 * 参数与输入全部取自全局变量（UI 线程填好后再启动本函数所在线程）
 * ==========================================================================*/
.equ EX_COLS,    -56                  /* 列数 */
.equ EX_FPS,     -72                  /* 帧率 */
.equ EX_FRAMEB,  -88                  /* 一帧网格字节数 */
.equ EX_ARTB,    -96                  /* 一帧字符画字节数 */
.equ EX_EXPECT,  -104                 /* 期望帧数 */
.equ EX_FRAMES,  -112                 /* 已写帧数 */
.equ EX_IDX,     -120                 /* 当前候选序号 */
.equ EX_FATAL,   -124                 /* 致命错误标记（截断/时长异常） */
.equ EX_LAST,    -136                 /* 上次上报进度的时刻 */

函数 xu_export_run
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 592                      /* 32 影子 + CreateProcess 栈参数 + 局部，互不重叠 */
    mov qword ptr [rip+xu_g_exp_hwnd], rcx  /* 进度投递目标（0=CLI） */
    mov dword ptr [rip+xu_g_exp_state], EXP_RUNNING
    mov word ptr [rip+xu_g_exp_err], 0      /* 错误文案清空 */
    mov word ptr [rip+xu_g_exp_out], 0
    mov qword ptr [rip+xu_g_exp_frames], 0
    /* ---- 前置校验 ---- */
    cmp dword ptr [rip+xu_g_tools_ok], 0
    若非零 .L有工具
    lea rcx, [rip+xu_s_msg_no_ffmpeg_export] /* 没有 ffmpeg 直接失败 */
    lea rdx, [rip+xu_g_exp_err]
    call xu_wcpy
    跳转 .L导出失败
.L有工具:
    lea rcx, [rip+xu_g_exp_input]
    cmp word ptr [rcx], 0             /* 输入路径为空 */
    若相等 .L输入缺失
    call xu_file_exists
    test eax, eax
    若非零 .L输入就绪
.L输入缺失:
    lea rcx, [rip+xu_g_exp_err]       /* 拼 "输入视频不存在：<路径>" */
    lea rdx, [rip+xu_s_msg_input_missing]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_g_exp_input]
    call xu_wcat
    跳转 .L导出失败
.L输入就绪:
    lea rcx, [rip+xu_g_exp_target]
    cmp word ptr [rcx], 0             /* 输出路径为空 */
    若相等 .L导出失败
    /* 输出不能等于输入（忽略大小写） */
    lea rcx, [rip+xu_g_exp_input]
    lea rdx, [rip+xu_g_exp_target]
    call lstrcmpiW
    test eax, eax
    若不等 .L路径不同
    lea rcx, [rip+xu_s_msg_same_path]
    lea rdx, [rip+xu_g_exp_err]
    call xu_wcpy
    跳转 .L导出失败
.L路径不同:
    /* ---- 探测源视频 ---- */
    lea rcx, [rip+xu_g_exp_input]
    call xu_probe_media
    test eax, eax
    若非零 .L探测完成
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_bad_media]
    call xu_wcpy
    跳转 .L导出失败
.L探测完成:
    /* ---- 计算输出尺寸 ---- */
    mov eax, dword ptr [rip+xu_g_exp_cols]
    cmp eax, XU_MIN_COLUMNS
    若大于等于 .L列下限过
    mov eax, XU_MIN_COLUMNS
.L列下限过:
    cmp eax, XU_MAX_COLUMNS
    若小于等于 .L列上限过
    mov eax, XU_MAX_COLUMNS
.L列上限过:
    mov dword ptr [rbp+EX_COLS], eax
    mov ecx, dword ptr [rip+xu_g_src_w]
    mov edx, dword ptr [rip+xu_g_src_h]
    mov r8d, eax
    mov r9d, XU_CELL_W
    mov dword ptr [rsp+32], XU_CELL_H /* 第 5 个参数：字符格高 */
    call xu_engine_row_count
    test eax, eax
    若小于等于 .L导出失败
    mov dword ptr [rip+xu_g_exp_rows], eax   /* 行数同时写全局，供命令行拼装使用 */
    mov ecx, dword ptr [rbp+EX_COLS]
    shl ecx, 2                        /* outW = cols * 4 */
    mov dword ptr [rip+xu_g_exp_outw], ecx
    mov edx, eax
    shl edx, 3                        /* outH = rows * 8 */
    mov dword ptr [rip+xu_g_exp_outh], edx
    mov eax, dword ptr [rip+xu_g_exp_fps]
    cmp eax, XU_MIN_FPS
    若大于等于 .L帧率下限过
    mov eax, XU_MIN_FPS
.L帧率下限过:
    cmp eax, XU_MAX_FPS
    若小于等于 .L帧率上限过
    mov eax, XU_MAX_FPS
.L帧率上限过:
    mov dword ptr [rbp+EX_FPS], eax
    /* expected = round(时长 × 帧率)，时长未知时为 0（跳过比例校验） */
    mov qword ptr [rbp+EX_EXPECT], 0
    movsd xmm0, qword ptr [rip+xu_g_duration]
    xorpd xmm1, xmm1
    comisd xmm0, xmm1
    若进位 .L期望帧算完                 /* 时长 <= 0 就保持 0 */
    cvtsi2sd xmm1, dword ptr [rbp+EX_FPS]
    mulsd xmm0, xmm1
    addsd xmm0, qword ptr [rip+.L半双]
    cvttsd2si rax, xmm0
    mov qword ptr [rbp+EX_EXPECT], rax
.L期望帧算完:
    /* 一帧网格/字符画字节数 */
    mov eax, dword ptr [rbp+EX_COLS]
    imul eax, dword ptr [rip+xu_g_exp_rows]
    imul eax, eax, 3
    movsxd rax, eax
    mov qword ptr [rbp+EX_FRAMEB], rax
    mov eax, dword ptr [rip+xu_g_exp_outw]
    imul eax, dword ptr [rip+xu_g_exp_outh]
    imul eax, eax, 3
    movsxd rax, eax
    mov qword ptr [rbp+EX_ARTB], rax
    cmp rax, 67108864                 /* 64MB 上限，防止列数异常把内存吃光 */
    若大于 .L尺寸过大
    /* ---- 音频：源真有音轨且用户勾选才保留 ---- */
    mov dword ptr [rip+xu_g_exp_use_audio], 0
    cmp dword ptr [rip+xu_g_exp_audio], 0
    若零 .L音频定
    cmp dword ptr [rip+xu_g_has_audio], 0
    若零 .L音频定
    mov dword ptr [rip+xu_g_exp_use_audio], 1
.L音频定:
    /* ---- 输出目录必须存在 ---- */
    lea rcx, [rip+xu_g_exp_target]
    lea rdx, [rip+xu_g_exp_dir]
    mov r8d, 1024
    call xu_path_dirname
    lea rcx, [rip+xu_g_exp_dir]
    call xu_dir_exists
    test eax, eax
    若非零 .L目录就绪
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_outdir_missing]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_g_exp_dir]
    call xu_wcat
    跳转 .L导出失败
.L目录就绪:
    /* ---- 临时文件名： .主名-ascii-随机码.ext（与目标同目录，便于原子改名） ---- */
    lea rcx, [rip+xu_g_exp_target]
    lea rdx, [rip+xu_g_exp_base]
    mov r8d, 1024
    call xu_path_basename
    /* 去掉扩展名：从后往前找 '.' 并截断 */
    lea rcx, [rip+xu_g_exp_base]
    call xu_wlen
    mov rsi, rax                      /* rsi = 长度 */
.L去扩展名:
    test rsi, rsi
    若零 .L扩展名去完
    dec rsi
    lea rax, [rip+xu_g_exp_base]
    cmp word ptr [rax+rsi*2], 0x2E    /* '.' */
    若不等 .L去扩展名
    mov word ptr [rax+rsi*2], 0       /* 截断 */
.L扩展名去完:
    lea rcx, [rip+xu_g_str1]          /* 随机码放临时串 */
    mov edx, 16
    call xu_random_tag
    /* 拼临时路径 */
    lea rcx, [rip+xu_g_exp_temp]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_g_exp_dir]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_temp]
    lea rdx, [rip+xu_s_s_dotprefix]   /* "\." 隐藏前缀 */
    call xu_wcat
    lea rcx, [rip+xu_g_exp_temp]
    lea rdx, [rip+xu_g_exp_base]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_temp]
    lea rdx, [rip+xu_s_s_dash_ascii]  /* "-ascii-" */
    call xu_wcat
    lea rcx, [rip+xu_g_exp_temp]
    lea rdx, [rip+xu_g_str1]          /* 随机码 */
    call xu_wcat
    lea rcx, [rip+xu_g_exp_temp]
    lea rdx, [rip+xu_s_s_dot]
    call xu_wcat
    lea rdx, [rip+xu_s_ext_mp4]
    cmp dword ptr [rip+xu_g_exp_mux], 0
    若零 .L后缀选定
    lea rdx, [rip+xu_s_ext_mkv]
.L后缀选定:
    lea rcx, [rip+xu_g_exp_temp]
    call xu_wcat
    /* 两个子进程的日志：放系统临时目录 */
    mov ecx, 1024                     /* 参数 1：缓冲字符数 */
    lea rdx, [rip+xu_g_str2]          /* 参数 2：接收临时目录（结尾带反斜杠） */
    call GetTempPathW                 /* 取临时目录 */
    lea rcx, [rip+xu_g_exp_declog]
    lea rdx, [rip+xu_g_str2]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_declog]
    lea rdx, [rip+xu_s_s_dash_decode]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_declog]
    lea rdx, [rip+xu_g_str1]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_declog]
    lea rdx, [rip+xu_s_s_log_ext]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_enclog]
    lea rdx, [rip+xu_g_str2]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_enclog]
    lea rdx, [rip+xu_s_s_dash_encode]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_enclog]
    lea rdx, [rip+xu_g_str1]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_enclog]
    lea rdx, [rip+xu_s_s_log_ext]
    call xu_wcat
    /* ---- 分配网格与字符画缓冲（整段导出复用，逐帧不 malloc） ---- */
    mov rcx, qword ptr [rbp+EX_FRAMEB]
    call xu_alloc
    test rax, rax
    若零 .L内存不足
    mov qword ptr [rip+xu_g_exp_grid], rax
    mov rcx, qword ptr [rbp+EX_ARTB]
    call xu_alloc
    test rax, rax
    若零 .L内存不足
    mov qword ptr [rip+xu_g_exp_art], rax
    /* ---- 候选编码器列表 ---- */
    call xu_export_build_candidates
    mov dword ptr [rbp+EX_IDX], 0
.L候选循环:
    mov eax, dword ptr [rbp+EX_IDX]
    cmp eax, dword ptr [rip+xu_g_exp_candn]
    若大于等于 .L全部失败
    /* 用户是否已经点了取消 */
    cmp dword ptr [rip+xu_g_exp_cancel], 0
    若零 .L未取消
    lea rcx, [rip+xu_s_msg_cancel_export]
    lea rdx, [rip+xu_g_exp_err]
    call xu_wcpy
    跳转 .L导出取消
.L未取消:
    mov dword ptr [rbp+EX_FATAL], 0
    /* 取当前候选编码器名 */
    mov eax, dword ptr [rbp+EX_IDX]
    shl eax, 7                        /* 每个候选 128 字节（64 个宽字符） */
    lea rbx, [rip+xu_g_exp_cands]
    add rbx, rax                      /* rbx = 编码器名 */
    /* 上报“正在检测编码器” */
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_msg_prog_check]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    mov rdx, rbx
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_msg_prog_check2]
    call xu_wcat
    xor ecx, ecx
    mov rdx, qword ptr [rbp+EX_EXPECT]
    lea r8, [rip+xu_g_str2]
    call xu_progress_set
    /* 实测编码器可用性（只看 -encoders 列表不可靠，驱动不匹配时初始化会失败） */
    mov rcx, rbx
    mov edx, dword ptr [rip+xu_g_exp_outw]
    mov r8d, dword ptr [rip+xu_g_exp_outh]
    call xu_probe_encoder
    test eax, eax
    若非零 .L编码器可用
    add dword ptr [rbp+EX_IDX], 1     /* 换下一个候选 */
    跳转 .L候选循环
.L编码器可用:
    /* ---- 拼解码命令行 ---- */
    call xu_export_build_decoder
    /* ---- 拼编码命令行 ---- */
    mov rcx, rbx
    call xu_export_build_encoder      /* 参数：编码器名 */
    /* 上报“使用 xxx 导出” */
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_msg_prog_use]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    mov rdx, rbx
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_msg_prog_use2]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    mov edx, dword ptr [rip+xu_g_exp_cols]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_msg_prog_use3]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    mov edx, dword ptr [rip+xu_g_exp_rows]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_msg_prog_use4]
    call xu_wcat
    xor ecx, ecx
    mov rdx, qword ptr [rbp+EX_EXPECT]
    lea r8, [rip+xu_g_str2]
    call xu_progress_set
    /* 删掉上一轮可能残留的日志 */
    lea rcx, [rip+xu_g_exp_declog]
    call xu_delete_file
    lea rcx, [rip+xu_g_exp_enclog]
    call xu_delete_file
    /* 启动解码进程（捕获 stdout） */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_dec_s]
    mov r8d, 1                        /* 捕获 stdout */
    lea r9, [rip+xu_g_exp_declog]
    call xu_spawn
    test eax, eax
    若非零 .L解码已启动
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_dec_start_fail]
    call xu_wcpy
    跳转 .L本次失败
.L解码已启动:
    /* 启动编码进程（喂 stdin） */
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_g_enc_s]
    mov r8d, 2                        /* 需要 stdin 管道 */
    lea r9, [rip+xu_g_exp_enclog]
    call xu_spawn
    test eax, eax
    若非零 .L编码已启动
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_kill                 /* 编码器起不来：立刻杀掉解码器 */
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_enc_start_fail]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_err]
    mov rdx, rbx
    call xu_wcat
    跳转 .L本次失败
.L编码已启动:
    /* ---- 逐帧循环：读网格 → 渲染 → 写编码器 ---- */
    mov qword ptr [rbp+EX_FRAMES], 0
    call GetTickCount64
    mov qword ptr [rbp+EX_LAST], rax
.L帧循环:
    cmp dword ptr [rip+xu_g_exp_cancel], 0
    若零 .L未取消2
    lea rcx, [rip+xu_s_msg_cancel_export]
    lea rdx, [rip+xu_g_exp_err]
    call xu_wcpy
    跳转 .L取消本次
.L未取消2:
    /* 阻塞读满一帧；读不满说明解码器 EOF */
    mov rcx, qword ptr [rip+xu_g_dec_s+16]  /* XP_READ = 16 */
    mov rdx, qword ptr [rip+xu_g_exp_grid]
    mov r8, qword ptr [rbp+EX_FRAMEB]
    call xu_read_full
    cmp rax, qword ptr [rbp+EX_FRAMEB]
    若小于 .L帧循环结束
    /* 编码器提前退出（参数不支持/磁盘满）→ 立刻失败 */
    mov rcx, qword ptr [rip+xu_g_enc_s]     /* XP_PROC = 0 */
    mov edx, 0
    call WaitForSingleObject
    test eax, eax
    若非零 .L编码器还活着
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_enc_exit_early]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_enclog]
    lea rdx, [rip+xu_g_exp_err]
    mov r8d, 900
    call xu_exp_log_tail              /* 把日志尾部拼到错误后面 */
    跳转 .L本次失败
.L编码器还活着:
    /* 渲染这一帧字符画 */
    mov rcx, qword ptr [rip+xu_g_exp_grid]
    mov edx, dword ptr [rbp+EX_COLS]
    mov r8d, dword ptr [rip+xu_g_exp_rows]
    mov r9d, XU_CELL_W
    mov dword ptr [rsp+32], XU_CELL_H
    mov eax, dword ptr [rip+xu_g_exp_fill]
    mov dword ptr [rsp+40], eax
    mov rax, qword ptr [rip+xu_g_exp_art]
    mov qword ptr [rsp+48], rax
    call xu_engine_render_grid
    /* 阻塞写入编码器 stdin（管道满自动形成背压） */
    mov rcx, qword ptr [rip+xu_g_enc_s+24]  /* XP_WRITE = 24 */
    mov rdx, qword ptr [rip+xu_g_exp_art]
    mov r8, qword ptr [rbp+EX_ARTB]
    call xu_write_full
    test eax, eax
    若非零 .L写帧成功
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_write_fail]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_enclog]
    lea rdx, [rip+xu_g_exp_err]
    mov r8d, 900
    call xu_exp_log_tail
    跳转 .L本次失败
.L写帧成功:
    add qword ptr [rbp+EX_FRAMES], 1  /* 64 位帧计数（长视频够用） */
    mov rax, qword ptr [rbp+EX_FRAMES]
    mov qword ptr [rip+xu_g_exp_frames], rax
    /* 进度节流：每 400 毫秒上报一次 */
    call GetTickCount64
    mov rsi, rax
    sub rsi, qword ptr [rbp+EX_LAST]
    cmp rsi, 400
    若小于 .L帧循环
    mov qword ptr [rbp+EX_LAST], rax
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_msg_prog_frames]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    mov rdx, qword ptr [rbp+EX_FRAMES]
    call xu_wcat_num
    cmp qword ptr [rbp+EX_EXPECT], 0   /* 期望帧数已知时显示 “/ 期望” */
    若零 .L进度拼完
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_msg_prog_frames2]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    mov rdx, qword ptr [rbp+EX_EXPECT]
    call xu_wcat_num
.L进度拼完:
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_msg_prog_frames3]
    call xu_wcat
    mov rcx, qword ptr [rbp+EX_FRAMES]
    mov rdx, qword ptr [rbp+EX_EXPECT]
    lea r8, [rip+xu_g_str2]
    call xu_progress_set
    跳转 .L帧循环
.L帧循环结束:
    /* ---- 校验 1：解码器必须正常退出（退出码 0 才代表解码完整） ---- */
    lea rcx, [rip+xu_g_dec_s]
    mov edx, 60000
    call xu_proc_wait
    mov r14d, eax                     /* 解码器退出码 */
    test r14d, r14d
    若零 .L解码正常
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_dec_failed]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_declog]
    lea rdx, [rip+xu_g_exp_err]
    mov r8d, 900
    call xu_exp_log_tail
    跳转 .L本次失败
.L解码正常:
    /* ---- 校验 2：帧数不得少于期望的 98%（长视频截断的核心防线） ---- */
    mov rax, qword ptr [rbp+EX_EXPECT]
    test rax, rax
    若零 .L跳过帧数校验
    cvtsi2sd xmm0, qword ptr [rbp+EX_FRAMES]
    cvtsi2sd xmm1, qword ptr [rbp+EX_EXPECT]
    mulsd xmm1, qword ptr [rip+.L零点九八]
    comisd xmm0, xmm1                 /* 实际 < 期望*0.98 → 判中断 */
    若进位 .L帧数不足
    跳转 .L跳过帧数校验
.L帧数不足:
    lea rcx, [rip+xu_g_exp_err]       /* 拼“导出中断：只得到 N 帧，期望约 M 帧” */
    lea rdx, [rip+xu_s_msg_interrupt]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_err]
    mov rdx, qword ptr [rbp+EX_FRAMES]
    call xu_wcat_num
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_interrupt2]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_err]
    mov rdx, qword ptr [rbp+EX_EXPECT]
    call xu_wcat_num
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_interrupt3]
    call xu_wcat
    mov dword ptr [rbp+EX_FATAL], 1   /* 截断是致命错误：换编码器也没用 */
    跳转 .L本次失败
.L跳过帧数校验:
    cmp qword ptr [rbp+EX_FRAMES], 0
    若非零 .L有帧
    lea rcx, [rip+xu_s_msg_noframes]
    lea rdx, [rip+xu_g_exp_err]
    call xu_wcpy
    mov dword ptr [rbp+EX_FATAL], 1
    跳转 .L本次失败
.L有帧:
    /* ---- 校验 3：关闭编码器 stdin 让它收尾，并检查退出码 ---- */
    mov rcx, qword ptr [rip+xu_g_enc_s+24]
    test rcx, rcx
    若零 .L写端已关
    call CloseHandle
    mov qword ptr [rip+xu_g_enc_s+24], 0
.L写端已关:
    lea rcx, [rip+xu_g_enc_s]
    mov edx, 1800000                  /* 最多等 30 分钟（yuv420p + faststart 收尾可能较慢） */
    call xu_proc_wait
    mov r14d, eax
    test r14d, r14d
    若零 .L编码正常
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_enc_failed]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_enclog]
    lea rdx, [rip+xu_g_exp_err]
    mov r8d, 900
    call xu_exp_log_tail
    跳转 .L本次失败
.L编码正常:
    /* ---- 校验 4：产物存在且不是空壳 ---- */
    lea rcx, [rip+xu_g_exp_temp]
    call xu_file_size
    cmp rax, 1024
    若大于等于 .L产物有效
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_nofile]
    call xu_wcpy
    跳转 .L本次失败
.L产物有效:
    /* ---- 校验 5：重新探测产物时长，与 帧数/帧率 比对（容差 1.5%，且不少于 0.5 秒） ---- */
    lea rcx, [rip+xu_g_exp_temp]
    call xu_probe_duration
    xorpd xmm1, xmm1
    comisd xmm0, xmm1                 /* 取不到时长就跳过这一步 */
    若进位 .L时长校验过
    /* want = frames / fps */
    cvtsi2sd xmm2, qword ptr [rbp+EX_FRAMES]
    cvtsi2sd xmm3, dword ptr [rbp+EX_FPS]
    divsd xmm2, xmm3                  /* xmm2 = 应为多少秒 */
    movsd xmm4, xmm0
    subsd xmm4, xmm2                  /* 差值 */
    andpd xmm4, xmmword ptr [rip+.L绝对掩码] /* |差值| */
    /* 容差 = max(0.5, want*0.015) */
    movsd xmm5, xmm2
    mulsd xmm5, qword ptr [rip+.L零点一五]
    maxsd xmm5, qword ptr [rip+.L半双]
    comisd xmm4, xmm5                 /* |差值| >= 容差 → 判异常（CF=1 表示小于，故用“若无进位”） */
    若无进位 .L时长异常
    跳转 .L时长校验过
.L时长异常:
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_duration_bad]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_err]
    call xu_wcat_f2                   /* 实际时长（两位小数） */
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_duration_bad2]
    call xu_wcat
    lea rcx, [rip+xu_g_exp_err]
    movapd xmm0, xmm2                 /* 期望时长 */
    call xu_wcat_f2
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_duration_bad3]
    call xu_wcat
    mov dword ptr [rbp+EX_FATAL], 1
    跳转 .L本次失败
.L时长校验过:
    /* ---- 原子改名：同名自动加 _1，绝不覆盖用户已有文件 ---- */
    lea rcx, [rip+xu_g_exp_target]
    lea rdx, [rip+xu_g_exp_out]
    mov r8d, 1024
    call xu_unique_path
    lea rcx, [rip+xu_g_exp_temp]
    lea rdx, [rip+xu_g_exp_out]
    call MoveFileW
    test eax, eax
    若非零 .L改名成功
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_rename_fail]
    call xu_wcpy
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_g_exp_out]
    call xu_wcat
    跳转 .L本次失败
.L改名成功:
    /* ---- 全部通过：回收子进程、删日志、回填结果 ---- */
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_close
    lea rcx, [rip+xu_g_enc_s]
    call xu_proc_close
    lea rcx, [rip+xu_g_exp_declog]
    call xu_delete_file
    lea rcx, [rip+xu_g_exp_enclog]
    call xu_delete_file
    lea rcx, [rip+xu_g_exp_encoder]
    mov rdx, rbx
    mov r8d, 64
    call xu_wcpy_n
    /* 上报 100% 完成 */
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_msg_prog_done]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    mov rdx, qword ptr [rbp+EX_FRAMES]
    call xu_wcat_num
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_msg_prog_frames3]
    call xu_wcat
    mov rcx, qword ptr [rbp+EX_FRAMES]
    mov rdx, qword ptr [rbp+EX_FRAMES]
    lea r8, [rip+xu_g_str2]
    call xu_progress_set
    call xu_export_release            /* 释放缓冲 */
    mov dword ptr [rip+xu_g_exp_state], EXP_OK
    mov eax, EXP_OK
    jmp .L导出返回
.L取消本次:
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_kill
    lea rcx, [rip+xu_g_enc_s]
    call xu_proc_kill
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_close
    lea rcx, [rip+xu_g_enc_s]
    call xu_proc_close
    lea rcx, [rip+xu_g_exp_temp]
    call xu_delete_file               /* 取消：删掉半成品，不留垃圾 */
    lea rcx, [rip+xu_g_exp_declog]
    call xu_delete_file
    lea rcx, [rip+xu_g_exp_enclog]
    call xu_delete_file
    jmp .L导出取消
.L本次失败:
    /* 结束两个子进程、删临时文件与日志（绝不留下残缺产物） */
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_kill
    lea rcx, [rip+xu_g_enc_s]
    call xu_proc_kill
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_close
    lea rcx, [rip+xu_g_enc_s]
    call xu_proc_close
    lea rcx, [rip+xu_g_exp_temp]
    call xu_delete_file
    lea rcx, [rip+xu_g_exp_declog]
    call xu_delete_file
    lea rcx, [rip+xu_g_exp_enclog]
    call xu_delete_file
    cmp dword ptr [rbp+EX_FATAL], 0    /* 截断/时长异常：不再试其它编码器 */
    若非零 .L致命结束
    add dword ptr [rbp+EX_IDX], 1      /* 换下一个候选编码器重试 */
    跳转 .L候选循环
.L致命结束:
    call xu_export_release
    mov dword ptr [rip+xu_g_exp_state], EXP_FAIL
    mov eax, EXP_FAIL
    jmp .L导出返回
.L全部失败:
    /* 保留最后一次真实报错（比“全部失败”有用得多）：err 为空时才填通用文案 */
    lea rax, [rip+xu_g_exp_err]
    cmp word ptr [rax], 0
    若不等 .L失败文案就绪
    lea rcx, [rip+xu_g_exp_err]
    lea rdx, [rip+xu_s_msg_all_fail]
    call xu_wcpy
.L失败文案就绪:
    call xu_export_release
    mov dword ptr [rip+xu_g_exp_state], EXP_FAIL
    mov eax, EXP_FAIL
    jmp .L导出返回
.L导出取消:
    call xu_export_release
    mov dword ptr [rip+xu_g_exp_state], EXP_CANCEL
    mov eax, EXP_CANCEL
    jmp .L导出返回
.L内存不足:
    lea rcx, [rip+xu_s_msg_oom]
    lea rdx, [rip+xu_g_exp_err]
    call xu_wcpy
    call xu_export_release
    mov dword ptr [rip+xu_g_exp_state], EXP_FAIL
    mov eax, EXP_FAIL
    jmp .L导出返回
.L尺寸过大:
    lea rcx, [rip+xu_s_msg_too_big]
    lea rdx, [rip+xu_g_exp_err]
    call xu_wcpy
.L导出失败:
    mov dword ptr [rip+xu_g_exp_state], EXP_FAIL
    mov eax, EXP_FAIL
.L导出返回:
    add rsp, 592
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
    .p2align 4
.L半双:
    .double 0.5                       /* 四舍五入 / 时长容差下限 */
.L零点九八:
    .double 0.98                      /* 帧数容差：少于期望 98% 判中断 */
.L零点一五:
    .double 0.015                     /* 时长容差 1.5% */
    .p2align 4
.L绝对掩码:
    .quad 0x7FFFFFFFFFFFFFFF          /* fabs 掩码 */
    .quad 0x7FFFFFFFFFFFFFFF
    .text

/* ==========================================================================
 * 内部：释放导出缓冲
 * ==========================================================================*/
私有函数 xu_export_release
    push rbp
    mov rbp, rsp
    sub rsp, 32
    mov rcx, qword ptr [rip+xu_g_exp_grid]
    call xu_free
    mov qword ptr [rip+xu_g_exp_grid], 0
    mov qword ptr [rip+xu_g_exp_gridbn], 0
    mov rcx, qword ptr [rip+xu_g_exp_art]
    call xu_free
    mov qword ptr [rip+xu_g_exp_art], 0
    mov qword ptr [rip+xu_g_exp_artbn], 0
    leave
    ret
结束函数

/* ==========================================================================
 * 内部：把日志文件末尾一段追加到错误文案后面（把 ffmpeg 真实报错展示给用户）
 * void xu_exp_log_tail(const wchar_t* logPath, wchar_t* dst, size_t dstBytes)
 * ==========================================================================*/
私有函数 xu_exp_log_tail
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 64                      /* 32 影子 + CreateFileW 三个栈参数(24) + 对齐（64 使 rsp%16==0） */
    mov rbx, rdx                      /* dst（错误文案缓冲） */
    /* 打开日志（只读） */
    mov rdx, GENERIC_READ
    mov r8d, FILE_SHARE_READ|FILE_SHARE_WRITE
    xor r9d, r9d
    mov qword ptr [rsp+32], OPEN_EXISTING
    mov qword ptr [rsp+40], FILE_ATTRIBUTE_NORMAL
    mov qword ptr [rsp+48], 0
    call CreateFileW
    cmp rax, INVALID_HANDLE_VALUE
    若相等 .L日志读结束
    mov r12, rax                      /* r12 = 文件句柄 */
    /* 只读最后 600 字节 */
    mov rcx, r12
    lea rdx, [rip+xu_g_str1]          /* 借 str1 当临时缓冲（2KB） */
    mov r8d, 600
    call xu_read_full
    mov r9, rax
    mov rcx, r12
    call CloseHandle
    test r9, r9
    若零 .L日志读结束
    /* UTF-8 日志尾部转宽字符后追加到 dst */
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_g_str2]
    mov r8d, 1024
    call xu_utf8_to_wide
    mov rcx, rbx                      /* 追加到错误文案 */
    lea rdx, [rip+xu_g_str2]
    call xu_wcat
.L日志读结束:
    add rsp, 64
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 内部：生成候选编码器列表（按 用户偏好 → 显卡 → CPU 回退）
 * 结果写入本函数的调用者栈上的 EX_CANDS 区，个数写入 EX_CANDN
 * ==========================================================================*/
私有函数 xu_export_build_candidates
    push rbx
    push r12
    push r13
    sub rsp, 48
    /* 这里需要访问调用者的局部变量，改用固定全局缓冲不行，
     * 因此候选列表存放在模块级 .bss 中（简单可靠）。 */
    lea rbx, [rip+xu_g_exp_cands]     /* 候选数组基址 */
    xor r12d, r12d                    /* 个数 */
    /* 前缀：H.264 → h264_，HEVC → hevc_ */
    lea r13, [rip+xu_s_enc_h264]
    cmp dword ptr [rip+xu_g_exp_codec], 0
    若零 .L前缀定
    lea r13, [rip+xu_s_enc_hevc]
.L前缀定:
    /* 用户不是“仅 CPU”时，依次追加 GPU 编码器 */
    cmp dword ptr [rip+xu_g_exp_gpu], ENC_CPU
    若相等 .L加CPU
    /* auto 或明确指定 nvenc */
    cmp dword ptr [rip+xu_g_exp_gpu], ENC_AUTO
    若相等 .L加NVENC
    cmp dword ptr [rip+xu_g_exp_gpu], ENC_NVENC
    若不等 .L看QSV
.L加NVENC:
    mov rcx, rbx
    mov rdx, r13
    call xu_wcpy                       /* 前缀 */
    mov rcx, rbx
    lea rdx, [rip+xu_s_enc_nvenc]
    call xu_wcat                        /* + nvenc */
    add rbx, 128                       /* 下一个槽位 */
    add r12d, 1
.L看QSV:
    cmp dword ptr [rip+xu_g_exp_gpu], ENC_AUTO
    若相等 .L加QSV
    cmp dword ptr [rip+xu_g_exp_gpu], ENC_QSV
    若不等 .L看AMF
.L加QSV:
    mov rcx, rbx
    mov rdx, r13
    call xu_wcpy
    mov rcx, rbx
    lea rdx, [rip+xu_s_enc_qsv]
    call xu_wcat
    add rbx, 128
    add r12d, 1
.L看AMF:
    cmp dword ptr [rip+xu_g_exp_gpu], ENC_AUTO
    若相等 .L加AMF
    cmp dword ptr [rip+xu_g_exp_gpu], ENC_AMF
    若不等 .L加CPU
.L加AMF:
    mov rcx, rbx
    mov rdx, r13
    call xu_wcpy
    mov rcx, rbx
    lea rdx, [rip+xu_s_enc_amf]
    call xu_wcat
    add rbx, 128
    add r12d, 1
.L加CPU:
    /* CPU 兜底编码器永远是最后一档 */
    cmp dword ptr [rip+xu_g_exp_codec], 0
    若零 .L用264
    lea rdx, [rip+xu_s_enc_libx265]
    跳转 .L写CPU
.L用264:
    lea rdx, [rip+xu_s_enc_libx264]
.L写CPU:
    mov rcx, rbx
    call xu_wcpy
    add r12d, 1
    mov dword ptr [rip+xu_g_exp_candn], r12d
    add rsp, 48
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 内部：拼解码命令行到 xu_g_cmd
 * "ffmpeg" -hide_banner -nostdin -v error -i "IN" -map 0:v:0 -an
 *          -vf scale=COLS:ROWS:flags=lanczos,fps=FPS -f rawvideo -pix_fmt rgb24 pipe:1
 * ==========================================================================*/
私有函数 xu_export_build_decoder
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 40
    lea rbx, [rip+xu_g_cmd]
    mov word ptr [rbx], 0
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_ffmpeg]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_base]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_i_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_exp_input]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_map_v]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_vf_scale]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov edx, dword ptr [rip+xu_g_exp_cols]
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_colon]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov edx, dword ptr [rip+xu_g_exp_rows] /* 行数：导出前已算好 */
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_lanczos]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_comma_fps]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov edx, dword ptr [rip+xu_g_exp_fps]
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_raw_out]
    call xu_wcat
    add rsp, 40
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 内部：拼编码命令行到 xu_g_cmd2（参数顺序与 python/C 版完全一致）
 * ==========================================================================*/
私有函数 xu_export_build_encoder
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 48
    mov r12, rcx                      /* 编码器名 */
    lea rbx, [rip+xu_g_cmd2]
    mov word ptr [rbx], 0
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_g_ffmpeg]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_base]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_y]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_raw_in]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    mov edx, dword ptr [rip+xu_g_exp_outw]  /* 输出宽：全局，导出前算好 */
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_x]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    mov edx, dword ptr [rip+xu_g_exp_outh]
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_r]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    mov edx, dword ptr [rip+xu_g_exp_fps]
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_pipe0]
    call xu_wcat
    /* 音频：apad + shortest（用视频长度收尾，短音轨不会截断视频） */
    cmp dword ptr [rip+xu_g_exp_use_audio], 0
    若零 .L无音频参数
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_i_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_g_exp_input]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_map_audio]
    call xu_wcat
    跳转 .L编码器参数
.L无音频参数:
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_map_v_only]
    call xu_wcat
.L编码器参数:
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_cv]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    mov rdx, r12
    call xu_wcat
    mov rcx, r12
    call xu_export_quality            /* 追加质量参数 */
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_pixfmt]
    call xu_wcat
    /* HEVC + MP4 时打 hvc1 标签，QuickTime/Safari 才认 */
    cmp dword ptr [rip+xu_g_exp_codec], 0
    若零 .L不需标签
    cmp dword ptr [rip+xu_g_exp_mux], 0
    若非零 .L不需标签
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_hvc1]
    call xu_wcat
.L不需标签:
    /* MP4 加 faststart：索引放文件头，网页播放不用等下完 */
    cmp dword ptr [rip+xu_g_exp_mux], 0
    若非零 .L不加faststart
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_faststart]
    call xu_wcat
.L不加faststart:
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_f_mp4]
    cmp dword ptr [rip+xu_g_exp_mux], 0
    若零 .L输出格式定
    lea rdx, [rip+xu_s_frag_f_mkv]
.L输出格式定:
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_g_exp_temp]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    add rsp, 48
    pop r12
    pop rbx
    pop rbp
    ret
结束函数
