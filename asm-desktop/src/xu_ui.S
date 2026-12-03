/* ============================================================================
 * xu_ui.S —— 主窗口界面（Win32 原生控件 + GDI 自绘画布）
 *
 * 结构（全部用系统默认样式，不自定义外观）：
 *   主窗口 ── 菜单栏（文件 / 播放 / 视图 / 帮助）
 *          ├─ 画布子窗口（黑底，StretchDIBits 等比放大显示字符画）
 *          ├─ 右侧控制面板（6 个按钮 + 3 个轨道条 + 复选框 + 说明文字）
 *          └─ 状态栏（左：操作提示；右：列×行·输出尺寸·徐某）
 *   导出窗口（独立窗口，打开时禁用主窗口以模拟模态）：参数区 + 进度条 + 开始/取消
 *
 * 线程模型（关键）：
 *   UI 线程只处理消息和绘制；后台线程负责 ffmpeg 解码与逐帧渲染，
 *   渲染结果放进全局缓冲后 PostMessage(WM_XU_FRAME) 通知界面重绘。
 *   长视频播放因此不会卡住界面，也与导出共用同一套“流式逐帧”思路。
 *
 * 栈偏移约定：本文件所有函数都先 push rbp 再 mov rbp,rsp，
 *   因此第 5 个参数固定位于 [rbp+48]（影子空间 32 字节 + 返回地址 + 保存的 rbp）。
 * ==========================================================================*/
#include "xu_defs.h"
#include "xu_cn.inc"

/* ---- 布局用局部（rbp 负方向） ---- */
.equ L_RECT,   -48                    /* RECT：客户区大小（16 字节：-48..-33） */
.equ L_CW,     -32                    /* 客户区宽 */
.equ L_CH,     -28                    /* 客户区高 */
.equ L_PX,     -24                    /* 面板左边界（= 画布右边界） */
.equ L_CANVH,  -20                    /* 画布高 */

/* ---- 画布绘制用局部 ---- */
.equ P_PS,     -184                   /* PAINTSTRUCT（72 字节：-184..-113） */
.equ P_RECT,   -112                   /* RECT（16 字节：-112..-97） */
.equ P_DW,     -96                    /* 等比缩放后的目标宽 */
.equ P_DH,     -92                    /* 等比缩放后的目标高 */
.equ P_DX,     -88                    /* 目标左上角 x */
.equ P_DY,     -84                    /* 目标左上角 y */
.equ P_HWND,   -72                    /* 画布窗口句柄（8 字节） */
.equ P_HDC,    -64                    /* 设备上下文（8 字节） */

/* ---- 打开/保存对话框用局部 ---- */
.equ F_OFN,    -176                   /* OPENFILENAMEW（152 字节） */

/* ---- 打开图片用局部 ---- */
.equ G_RGB,    -40                    /* GDI+ 取出的 RGB 缓冲（8 字节） */
.equ G_W,      -44                    /* 图片宽 */
.equ G_H,      -48                    /* 图片高 */
.equ G_GRID,   -56                    /* 网格缓冲（8 字节） */
.equ G_ROWS,   -60                    /* 行数 */
.equ G_TEXT,   -72                    /* 导出的 TXT 文本缓冲（8 字节） */

/* ---- 播放线程用局部 ---- */
.equ T_FRAME,  -56                    /* 一帧网格缓冲（8 字节） */
.equ T_FRAMEB, -64                    /* 一帧网格字节数（8 字节） */
.equ T_ART,    -72                    /* 新渲染出的字符画（8 字节） */
.equ T_AW,     -76                    /* 字符画宽 */
.equ T_AH,     -80                    /* 字符画高 */
.equ T_HWND,   -88                    /* 通知重绘的目标窗口（8 字节） */
.equ T_TARGET, -96                    /* 本帧应出现的目标时刻（毫秒，8 字节） */

/* ---- 导出窗口尺寸 ---- */
.equ D_W,      620                    /* 客户区宽 */
.equ D_H,      316                    /* 客户区高 */

    .text

/* ==========================================================================
 * 一、界面小工具
 * ==========================================================================*/

/* void xu_ui_center(void)：把主窗口摆到屏幕正中 */
函数 xu_ui_center
    push rbp
    mov rbp, rsp
    push rbx                          /* 暂存 x */
    sub rsp, 72                       /* 影子 32 + RECT 16 + 对齐（72 使 rsp 对齐） */
    mov rcx, qword ptr [rip+xu_g_hwnd]
    lea rdx, [rbp-48]                 /* 接收窗口矩形（-48..-33） */
    call GetWindowRect
    xor ecx, ecx                      /* SM_CXSCREEN = 0 */
    call GetSystemMetrics
    sub eax, dword ptr [rbp-48+8]     /* 屏幕宽 - 窗口右边 */
    add eax, dword ptr [rbp-48]       /* + 窗口左边 = 左右空白之和 */
    sar eax, 1                        /* 一半即左边距 */
    mov ebx, eax
    mov ecx, 1                        /* SM_CYSCREEN = 1 */
    call GetSystemMetrics
    sub eax, dword ptr [rbp-48+12]
    add eax, dword ptr [rbp-48+4]
    sar eax, 1
    mov r9d, eax                      /* 参数 5：y */
    mov rcx, qword ptr [rip+xu_g_hwnd]
    xor edx, edx                      /* 参数 2：HWND_TOP */
    mov r8d, ebx                      /* 参数 4：x */
    /* SetWindowPos 有 7 个参数：第 5/6 个是 cx/cy（这里给 0，配合 SWP_NOSIZE 不改尺寸），
     * 第 7 个才是 uFlags，必须放在 [rsp+48]（放错到 [rsp+32] 会把窗口缩成 0 宽）。 */
    mov qword ptr [rsp+32], 0         /* 参数 5：cx = 0 */
    mov qword ptr [rsp+40], 0         /* 参数 6：cy = 0 */
    mov qword ptr [rsp+48], 5         /* 参数 7：SWP_NOSIZE|SWP_NOZORDER */
    call SetWindowPos
    add rsp, 72
    pop rbx
    pop rbp
    ret
结束函数

/* int xu_ui_dialog(filter, title, defext, path, cap, isSave)
 *   rcx=filter rdx=title r8=defext r9=path [rbp+48]=cap [rbp+56]=isSave */
函数 xu_ui_dialog
    push rbp
    mov rbp, rsp
    push rbx                          /* isSave */
    sub rsp, 200                      /* 影子 32 + OPENFILENAMEW 152 + 余量；200 保持对齐 */
    mov ebx, dword ptr [rbp+56]       /* 第 6 个参数：保存还是打开 */
    mov dword ptr [rbp+F_OFN+OFN_lStructSize], OFN_SIZE
    mov rax, qword ptr [rip+xu_g_hwnd]
    mov qword ptr [rbp+F_OFN+OFN_hwndOwner], rax
    mov qword ptr [rbp+F_OFN+OFN_hInstance], 0
    mov qword ptr [rbp+F_OFN+OFN_lpstrFilter], rcx
    mov qword ptr [rbp+F_OFN+OFN_lpstrCustomFilter], 0
    mov dword ptr [rbp+F_OFN+OFN_nMaxCustFilter], 0
    mov dword ptr [rbp+F_OFN+OFN_nFilterIndex], 1
    mov qword ptr [rbp+F_OFN+OFN_lpstrFile], r9
    movsxd rax, dword ptr [rbp+48]    /* 第 5 个参数：缓冲字符数 */
    mov qword ptr [rbp+F_OFN+OFN_nMaxFile], rax
    mov qword ptr [rbp+F_OFN+OFN_lpstrFileTitle], 0
    mov qword ptr [rbp+F_OFN+OFN_nMaxFileTitle], 0
    mov qword ptr [rbp+F_OFN+OFN_lpstrInitialDir], 0
    mov qword ptr [rbp+F_OFN+OFN_lpstrTitle], rdx
    mov eax, OFN_EXPLORER|OFN_PATHMUSTEXIST|OFN_NOCHANGEDIR
    test ebx, ebx
    若零 .L对话框开标志
    or eax, OFN_OVERWRITEPROMPT
    跳转 .L对话框标志定
.L对话框开标志:
    or eax, OFN_FILEMUSTEXIST|OFN_HIDEREADONLY
.L对话框标志定:
    mov dword ptr [rbp+F_OFN+OFN_Flags], eax
    mov dword ptr [rbp+F_OFN+OFN_nFileOffset], 0
    mov dword ptr [rbp+F_OFN+OFN_nFileExtension], 0
    mov qword ptr [rbp+F_OFN+OFN_lpstrDefExt], r8
    mov qword ptr [rbp+F_OFN+OFN_lCustData], 0
    mov qword ptr [rbp+F_OFN+OFN_lpfnHook], 0
    mov qword ptr [rbp+F_OFN+OFN_lpTemplateName], 0
    mov word ptr [r9], 0              /* 缓冲先清空：取消时调用者能判断出空串 */
    lea rcx, [rbp+F_OFN]
    test ebx, ebx
    若零 .L走打开
    call GetSaveFileNameW
    跳转 .L对话框判结果
.L走打开:
    call GetOpenFileNameW
.L对话框判结果:
    test eax, eax
    若零 .L对话框取消
    mov eax, 1
    add rsp, 200
    pop rbx
    pop rbp
    ret
.L对话框取消:
    xor eax, eax
    add rsp, 200
    pop rbx
    pop rbp
    ret
结束函数

/* int xu_ui_is_image(const wchar_t* path)：按扩展名判断是否为静态图片 */
函数 xu_ui_is_image
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rcx
    call xu_wlen
    mov r12, rax                      /* 从末尾往前找点 */
.L图找点:
    test r12, r12
    若零 .L不是图片
    dec r12
    cmp word ptr [rbx+r12*2], 0x2E    /* '.' */
    若不等 .L图找点
    lea r9, [rbx+r12*2]
    add r9, 2                         /* 扩展名首字符地址 */
    mov r10, rax
    sub r10, r12
    dec r10                           /* 扩展名字符数 */
    cmp r10, 3
    若不等 .L图看四字符
    movzx ecx, word ptr [r9]
    or ecx, 0x20
    movzx edx, word ptr [r9+2]
    or edx, 0x20
    movzx r8d, word ptr [r9+4]
    or r8d, 0x20
    cmp ecx, 0x70                     /* 'p' */
    若不等 .L试bmp
    cmp edx, 0x6E
    若不等 .L试bmp
    cmp r8d, 0x67
    若不等 .L试bmp
    跳转 .L是图片                     /* png */
.L试bmp:
    cmp ecx, 0x62                     /* 'b' */
    若不等 .L试jpg
    cmp edx, 0x6D
    若不等 .L试jpg
    cmp r8d, 0x70
    若不等 .L试jpg
    跳转 .L是图片                     /* bmp */
.L试jpg:
    cmp ecx, 0x6A                     /* 'j' */
    若不等 .L试gif
    cmp edx, 0x70
    若不等 .L试gif
    cmp r8d, 0x67
    若不等 .L试gif
    跳转 .L是图片                     /* jpg */
.L试gif:
    cmp ecx, 0x67                     /* 'g' */
    若不等 .L不是图片
    cmp edx, 0x69
    若不等 .L不是图片
    cmp r8d, 0x66
    若不等 .L不是图片
    跳转 .L是图片                     /* gif */
.L图看四字符:
    cmp r10, 4
    若不等 .L不是图片
    movzx ecx, word ptr [r9]
    or ecx, 0x20
    movzx edx, word ptr [r9+2]
    or edx, 0x20
    movzx r8d, word ptr [r9+4]
    or r8d, 0x20
    movzx r11d, word ptr [r9+6]
    or r11d, 0x20
    cmp ecx, 0x6A                     /* 'j' */
    若不等 .L试webp
    cmp edx, 0x70
    若不等 .L试webp
    cmp r8d, 0x65                     /* 'e' */
    若不等 .L试webp
    cmp r11d, 0x67
    若不等 .L试webp
    跳转 .L是图片                     /* jpeg */
.L试webp:
    cmp ecx, 0x77                     /* 'w' */
    若不等 .L试jfif
    cmp edx, 0x65
    若不等 .L试jfif
    cmp r8d, 0x62                     /* 'b' */
    若不等 .L试jfif
    cmp r11d, 0x70
    若不等 .L试jfif
    跳转 .L是图片                     /* webp */
.L试jfif:
    cmp ecx, 0x6A
    若不等 .L不是图片
    cmp edx, 0x66
    若不等 .L不是图片
    cmp r8d, 0x69
    若不等 .L不是图片
    cmp r11d, 0x66
    若不等 .L不是图片
.L是图片:
    mov eax, 1
    add rsp, 40
    pop r12
    pop rbx
    ret
.L不是图片:
    xor eax, eax
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

/* void xu_ui_setfont(HWND ctl)：给控件套上界面统一字体 */
函数 xu_ui_setfont
    sub rsp, 40                       /* 32 字节影子空间 + 8 字节对齐 */
    test rcx, rcx
    若零 .L设字结束
    mov edx, WM_SETFONT               /* 参数 2：设置字体 */
    mov r8, qword ptr [rip+xu_g_font] /* 参数 3：字体句柄 */
    mov r9d, 1                        /* 参数 4：立即重绘 */
    call SendMessageW
.L设字结束:
    add rsp, 40                       /* 与 sub rsp,40 配对 */
    ret
结束函数

/* void xu_ui_labels(void)：刷新列数/帧率/音量的数字标签 */
函数 xu_ui_labels
    sub rsp, 40                       /* 32 字节影子空间 + 8 字节对齐 */
    lea rax, [rip+xu_g_fmt]
    mov word ptr [rax], 0
    lea rcx, [rip+xu_g_fmt]
    mov edx, dword ptr [rip+xu_g_columns]
    call xu_wcat_num
    mov rcx, qword ptr [rip+xu_g_hwnd_cols_val]
    lea rdx, [rip+xu_g_fmt]
    call SetWindowTextW
    lea rax, [rip+xu_g_fmt]
    mov word ptr [rax], 0
    lea rcx, [rip+xu_g_fmt]
    mov edx, dword ptr [rip+xu_g_fps]
    call xu_wcat_num
    mov rcx, qword ptr [rip+xu_g_hwnd_fps_val]
    lea rdx, [rip+xu_g_fmt]
    call SetWindowTextW
    lea rax, [rip+xu_g_fmt]
    mov word ptr [rax], 0
    lea rcx, [rip+xu_g_fmt]
    mov edx, dword ptr [rip+xu_g_volume]
    call xu_wcat_num
    mov rcx, qword ptr [rip+xu_g_hwnd_vol_val]
    lea rdx, [rip+xu_g_fmt]
    call SetWindowTextW
    add rsp, 40                       /* 与 sub rsp,40 配对 */
    ret
结束函数

/* int xu_ui_create_from_table(HWND parent, const void* table)
 *   表项 64 字节：cls,text,style,id,x,y,w,h；cls=0 结束。
 *   控件句柄按 ID 存进全局的控件变量（见调用处的回调），这里只负责创建与套字体。 */
函数 xu_ui_create_from_table
    push rbp
    mov rbp, rsp
    push rbx                          /* 表指针 */
    push r12                          /* 父窗口 */
    push r13                          /* 当前控件句柄 */
    sub rsp, 104                       /* 影子 32 + CreateWindowExW 八个栈参数 64 → 96? 用 88+8 */
    mov r12, rcx                      /* parent */
    mov rbx, rdx                      /* table */
.L建控件循环:
    cmp qword ptr [rbx], 0
    若零 .L建控件完成
    /* CreateWindowExW(0, cls, text, style|WS_CHILD|WS_VISIBLE, x, y, w, h,
     *                 parent, id, hinst, NULL) */
    xor ecx, ecx                      /* dwExStyle = 0 */
    mov rdx, qword ptr [rbx]          /* lpClassName */
    mov r8, qword ptr [rbx+8]         /* lpWindowName */
    mov r9, qword ptr [rbx+16]        /* dwStyle */
    or r9, WS_CHILD|WS_VISIBLE
    mov rax, qword ptr [rbx+32]
    mov qword ptr [rsp+32], rax       /* x */
    mov rax, qword ptr [rbx+40]
    mov qword ptr [rsp+40], rax       /* y */
    mov rax, qword ptr [rbx+48]
    mov qword ptr [rsp+48], rax       /* 宽 */
    mov rax, qword ptr [rbx+56]
    mov qword ptr [rsp+56], rax       /* 高 */
    mov qword ptr [rsp+64], r12       /* 父窗口 */
    mov rax, qword ptr [rbx+24]
    mov qword ptr [rsp+72], rax       /* 控件 ID */
    mov rax, qword ptr [rip+xu_g_hinst]
    mov qword ptr [rsp+80], rax       /* hInstance */
    mov qword ptr [rsp+88], 0         /* lpParam */
    call CreateWindowExW
    mov r13, rax                      /* 保存句柄 */
    mov rcx, rax
    call xu_ui_setfont                /* 统一字体 */
    /* 按 ID 把常用控件句柄记进全局，避免每次 GetDlgItem */
    mov eax, dword ptr [rbx+24]
    lea rdx, [rip+.L控件句柄表]
.L找句柄槽:
    cmp dword ptr [rdx], 0
    若零 .L下一控件
    cmp dword ptr [rdx], eax
    若相等 .L记句柄
    add rdx, 16
    跳转 .L找句柄槽
.L记句柄:
    mov rcx, qword ptr [rdx+8]        /* 全局变量的地址 */
    mov qword ptr [rcx], r13          /* 写入句柄 */
.L下一控件:
    add rbx, 64
    跳转 .L建控件循环
.L建控件完成:
    add rsp, 104
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* void xu_ui_layout(void)：按客户区尺寸摆放画布、右侧控件与状态栏 */
函数 xu_ui_layout
    push rbp
    mov rbp, rsp
    push rbx                          /* 面板宽 / 表指针 */
    sub rsp, 72                       /* 影子 32 + 局部 + 对齐（72 使 rsp%16==0） */
    mov rcx, qword ptr [rip+xu_g_hwnd]
    test rcx, rcx
    若零 .L布局结束
    lea rdx, [rbp+L_RECT]
    call GetClientRect
    mov eax, dword ptr [rbp+L_RECT+8]
    mov dword ptr [rbp+L_CW], eax
    mov eax, dword ptr [rbp+L_RECT+12]
    mov dword ptr [rbp+L_CH], eax
    /* 状态栏贴底 */
    mov rcx, qword ptr [rip+xu_g_hwnd_status]
    test rcx, rcx
    若零 .L无状态栏
    xor edx, edx
    mov r8d, dword ptr [rbp+L_CH]
    sub r8d, UI_STATUS_H
    mov r9d, dword ptr [rbp+L_CW]
    mov qword ptr [rsp+32], UI_STATUS_H
    mov qword ptr [rsp+40], 1
    call MoveWindow
.L无状态栏:
    mov eax, dword ptr [rbp+L_CH]
    sub eax, UI_STATUS_H
    mov dword ptr [rbp+L_CANVH], eax
    /* 面板宽（隐藏时 0） */
    mov ebx, UI_PANEL_W
    cmp dword ptr [rip+xu_g_panel_visible], 0
    若非零 .L面板宽定
    xor ebx, ebx
.L面板宽定:
    mov eax, dword ptr [rbp+L_CW]
    sub eax, ebx
    mov dword ptr [rbp+L_PX], eax
    /* 画布 */
    mov rcx, qword ptr [rip+xu_g_hwnd_canvas]
    test rcx, rcx
    若零 .L画布定位完
    xor edx, edx
    xor r8d, r8d
    mov r9d, dword ptr [rbp+L_PX]
    mov eax, dword ptr [rbp+L_CANVH]
    mov qword ptr [rsp+32], rax
    mov qword ptr [rsp+40], 1
    call MoveWindow
    mov rcx, qword ptr [rip+xu_g_hwnd_canvas]
    xor edx, edx
    mov r8d, 1
    xor r9d, r9d
    call InvalidateRect
.L画布定位完:
    /* 右侧控件：同一张表，x = 面板左边界 + dx */
    mov rcx, qword ptr [rip+xu_g_hwnd_cols_val]
    test rcx, rcx                     /* 控件还没建好就不摆 */
    若零 .L布局结束
    lea rbx, [rip+xu_u_panel_table]
.L摆放循环:
    cmp qword ptr [rbx], 0
    若零 .L摆放完成
    mov rcx, qword ptr [rip+xu_g_hwnd]
    mov edx, dword ptr [rbx+24]       /* ID */
    call GetDlgItem
    test rax, rax
    若零 .L下一项
    mov rcx, rax
    mov edx, dword ptr [rbx+32]       /* dx */
    add edx, dword ptr [rbp+L_PX]
    mov r8d, dword ptr [rbx+40]       /* y */
    mov r9d, dword ptr [rbx+48]       /* 宽 */
    mov eax, dword ptr [rbx+56]       /* 高 */
    /* 面板隐藏：整块挪到屏幕外，比逐个 ShowWindow 更简单可靠 */
    cmp dword ptr [rip+xu_g_panel_visible], 0
    若非零 .L正常位置
    mov edx, -6000
.L正常位置:
    mov qword ptr [rsp+32], rax
    mov qword ptr [rsp+40], 1
    call MoveWindow
.L下一项:
    add rbx, 64
    跳转 .L摆放循环
.L摆放完成:
    add rsp, 72
    pop rbx
    pop rbp
    ret
.L布局结束:
    add rsp, 72
    pop rbx
    pop rbp
    ret
结束函数

/* void xu_ui_paint_canvas(HWND hwnd)：黑底 + 等比居中显示字符画 */
函数 xu_ui_paint_canvas
    push rbp
    mov rbp, rsp
    push rbx                          /* 客户区宽 */
    push r12                          /* 客户区高 */
    push r13                          /* 字符画宽 */
    push r14                          /* 字符画高 */
    sub rsp, 256                      /* 影子 32 + StretchDIBits 九个栈参数 72 + 局部 */
    mov qword ptr [rbp+P_HWND], rcx   /* 保存窗口句柄 */
    /* BeginPaint/EndPaint：让系统把更新区域标为有效，否则会无限重绘 */
    mov rcx, qword ptr [rbp+P_HWND]
    lea rdx, [rbp+P_PS]
    call BeginPaint
    mov qword ptr [rbp+P_HDC], rax
    mov rcx, qword ptr [rbp+P_HWND]
    lea rdx, [rbp+P_RECT]
    call GetClientRect
    /* 先刷黑底 */
    mov rcx, qword ptr [rbp+P_HDC]
    lea rdx, [rbp+P_RECT]
    mov r8, qword ptr [rip+xu_g_brush]
    call FillRect
    mov ebx, dword ptr [rbp+P_RECT+8]  /* 客户宽 */
    mov r12d, dword ptr [rbp+P_RECT+12]/* 客户高 */
    mov r13d, dword ptr [rip+xu_g_art_w]
    mov r14d, dword ptr [rip+xu_g_art_h]
    cmp qword ptr [rip+xu_g_art_ptr], 0
    若零 .L画提示
    test r13d, r13d
    若零 .L画提示
    test r14d, r14d
    若零 .L画提示
    test ebx, ebx
    若零 .L画布收尾
    test r12d, r12d
    若零 .L画布收尾
    /* ---- 等比缩放：比较“按宽放”与“按高放”哪个更小 ---- */
    movsxd rax, ebx
    movsxd rcx, r14d
    imul rax, rcx                     /* 客户宽 × 画高 */
    movsxd rcx, r13d
    cqo
    idiv rcx                          /* rax = 按宽放后的高度 */
    movsxd rcx, r12d
    cmp rax, rcx
    若小于等于 .L按宽
    /* 按高放：目标宽 = 客户高 × 画宽 / 画高 */
    movsxd rax, r12d
    movsxd rcx, r13d
    imul rax, rcx
    movsxd rcx, r14d
    cqo
    idiv rcx
    mov dword ptr [rbp+P_DW], eax
    mov dword ptr [rbp+P_DH], r12d
    跳转 .L算居中
.L按宽:
    mov dword ptr [rbp+P_DW], ebx
    movsxd rax, ebx
    movsxd rcx, r14d
    imul rax, rcx
    movsxd rcx, r13d
    cqo
    idiv rcx
    mov dword ptr [rbp+P_DH], eax
.L算居中:
    mov eax, ebx
    sub eax, dword ptr [rbp+P_DW]
    sar eax, 1
    mov dword ptr [rbp+P_DX], eax
    mov eax, r12d
    sub eax, dword ptr [rbp+P_DH]
    sar eax, 1
    mov dword ptr [rbp+P_DY], eax
    /* ---- BITMAPINFOHEADER（负高度 = 自上而下） ---- */
    lea rdx, [rip+xu_g_bmi]
    mov dword ptr [rdx+BIH_biSize], BIH_SIZE
    mov dword ptr [rdx+BIH_biWidth], r13d
    mov eax, r14d
    neg eax
    mov dword ptr [rdx+BIH_biHeight], eax
    mov word ptr [rdx+BIH_biPlanes], 1
    mov word ptr [rdx+BIH_biBitCount], 24
    mov dword ptr [rdx+BIH_biCompression], 0
    mov eax, r13d
    imul eax, r14d
    imul eax, eax, 3
    mov dword ptr [rdx+BIH_biSizeImage], eax
    /* ---- StretchDIBits ---- */
    mov rcx, qword ptr [rbp+P_HDC]
    mov edx, dword ptr [rbp+P_DX]
    mov r8d, dword ptr [rbp+P_DY]
    mov r9d, dword ptr [rbp+P_DW]
    mov eax, dword ptr [rbp+P_DH]
    mov qword ptr [rsp+32], rax       /* 目标高 */
    mov qword ptr [rsp+40], 0         /* 源 x */
    mov qword ptr [rsp+48], 0         /* 源 y */
    movsxd rax, r13d
    mov qword ptr [rsp+56], rax       /* 源宽 */
    movsxd rax, r14d
    mov qword ptr [rsp+64], rax       /* 源高 */
    mov rax, qword ptr [rip+xu_g_art_ptr]
    mov qword ptr [rsp+72], rax       /* 像素数据 */
    lea rax, [rip+xu_g_bmi]
    mov qword ptr [rsp+80], rax       /* &BITMAPINFO */
    mov qword ptr [rsp+88], DIB_RGB_COLORS
    mov qword ptr [rsp+96], SRCCOPY
    call StretchDIBits
    跳转 .L画布收尾
.L画提示:
    /* 空状态：在画布正中写一行提示（白字，默认字体） */
    mov rcx, qword ptr [rbp+P_HDC]
    lea rdx, [rip+xu_s_canvas_hint]
    mov r8d, -1
    lea r9, [rbp+P_RECT]
    mov qword ptr [rsp+32], 0x00000125 /* DT_CENTER|DT_VCENTER|DT_SINGLELINE|DT_NOPREFIX */
    call DrawTextW
.L画布收尾:
    mov rcx, qword ptr [rbp+P_HWND]
    lea rdx, [rbp+P_PS]
    call EndPaint
    add rsp, 256
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* LRESULT xu_ui_canvas_proc(HWND, UINT, WPARAM, LPARAM) */
函数 xu_ui_canvas_proc
    push rbp
    mov rbp, rsp
    push rbx                          /* 窗口 */
    push r12                          /* 消息 */
    push r13                          /* wParam */
    push r14                          /* lParam */
    sub rsp, 48
    mov rbx, rcx
    mov r12d, edx
    mov r13, r8
    mov r14, r9
    cmp r12d, WM_PAINT
    若相等 .L画布重绘
    cmp r12d, WM_ERASEBKGND
    若相等 .L画布擦除
    jmp .L画布默认
.L画布重绘:
    mov rcx, rbx
    call xu_ui_paint_canvas
    xor eax, eax
    跳转 .L画布返回
.L画布擦除:
    mov eax, 1                        /* 背景已由自绘处理 */
    跳转 .L画布返回
.L画布默认:
    mov rcx, rbx
    mov edx, r12d
    mov r8, r13
    mov r9, r14
    call DefWindowProcW
.L画布返回:
    add rsp, 48
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 二、打开媒体（图片 / 视频）
 * ==========================================================================*/

/* int xu_ui_render_image(const wchar_t* path)：图片 → 字符画（结果放全局） */
函数 xu_ui_render_image
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 112                      /* 影子 32 + 三个栈参数 24 + 局部，112 保持对齐 */
    mov qword ptr [rbp+G_RGB], 0
    mov qword ptr [rbp+G_GRID], 0
    mov rbx, rcx                      /* 图片路径 */
    mov rcx, rbx
    lea rdx, [rbp+G_RGB]
    lea r8, [rbp+G_W]
    lea r9, [rbp+G_H]
    call xu_gp_load                   /* GDI+ 解码成 RGB24 */
    test eax, eax
    若零 .L图片失败
    mov rcx, qword ptr [rbp+G_RGB]
    mov edx, dword ptr [rbp+G_W]
    mov r8d, dword ptr [rbp+G_H]
    mov r9d, dword ptr [rip+xu_g_columns]
    lea rax, [rbp+G_GRID]
    mov qword ptr [rsp+32], rax
    lea rax, [rbp+G_ROWS]
    mov qword ptr [rsp+40], rax
    call xu_engine_prepare_grid       /* 平滑缩放 + 亮度查找表 */
    test eax, eax
    若零 .L图片释放失败
    /* 保证全局字符画缓冲够大，然后渲染 */
    mov ecx, dword ptr [rip+xu_g_columns]
    imul ecx, XU_CELL_W
    mov edx, dword ptr [rbp+G_ROWS]
    imul edx, XU_CELL_H
    call xu_engine_ensure_art
    test eax, eax
    若零 .L图片释放失败
    mov rcx, qword ptr [rbp+G_GRID]
    mov edx, dword ptr [rip+xu_g_columns]
    mov r8d, dword ptr [rbp+G_ROWS]
    mov r9d, XU_CELL_W
    mov dword ptr [rsp+32], XU_CELL_H
    mov eax, dword ptr [rip+xu_g_fill]
    mov dword ptr [rsp+40], eax
    mov rax, qword ptr [rip+xu_g_art_ptr]
    mov qword ptr [rsp+48], rax
    call xu_engine_render_grid
    /* 回填界面状态 */
    mov eax, dword ptr [rip+xu_g_columns]
    imul eax, XU_CELL_W
    mov dword ptr [rip+xu_g_art_w], eax
    mov eax, dword ptr [rbp+G_ROWS]
    imul eax, XU_CELL_H
    mov dword ptr [rip+xu_g_art_h], eax
    mov eax, dword ptr [rbp+G_ROWS]
    mov dword ptr [rip+xu_g_rows], eax
    mov rcx, qword ptr [rbp+G_RGB]
    call xu_free
    mov rcx, qword ptr [rbp+G_GRID]
    call xu_free
    mov eax, 1
    add rsp, 112
    pop r12
    pop rbx
    pop rbp
    ret
.L图片释放失败:
    mov rcx, qword ptr [rbp+G_RGB]
    call xu_free
    mov rcx, qword ptr [rbp+G_GRID]
    call xu_free
.L图片失败:
    xor eax, eax
    add rsp, 112
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* int xu_ui_open_media(const wchar_t* path)：打开视频或图片（自动区分） */
函数 xu_ui_open_media
    push rbp
    mov rbp, rsp
    push rbx                          /* 路径 */
    push r12                          /* 是否图片 */
    sub rsp, 80                       /* 影子 32 + 调用参数 + 局部（80 保持对齐） */
    mov rbx, rcx
    call xu_ui_stop_play              /* 先停掉正在播的内容 */
    mov rcx, rbx
    call xu_ui_is_image
    mov r12d, eax
    test eax, eax
    若零 .L当视频处理
    /* ---- 图片：清掉视频状态，直接渲染 ---- */
    mov dword ptr [rip+xu_g_is_image], 1
    mov word ptr [rip+xu_g_video], 0
    lea rcx, [rip+xu_g_image]
    mov rdx, rbx
    mov r8d, 1024
    call xu_wcpy_n
    mov rcx, rbx
    call xu_ui_render_image
    test eax, eax
    若零 .L打开失败
    mov rcx, qword ptr [rip+xu_g_hwnd_canvas]
    xor edx, edx
    xor r8d, r8d
    call InvalidateRect              /* 画布重绘 */
    call xu_status_refresh           /* 状态栏右侧尺寸 */
    /* 状态栏左侧：已打开：xxx */
    lea rcx, [rip+xu_g_str1]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_st_opened]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_g_image]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    call xu_status_text
    mov eax, 1
    跳转 .L打开返回
.L当视频处理:
    /* ---- 视频：先探测，再启动播放 ---- */
    mov dword ptr [rip+xu_g_is_image], 0
    mov word ptr [rip+xu_g_image], 0
    lea rcx, [rip+xu_g_video]
    mov rdx, rbx
    mov r8d, 1024
    call xu_wcpy_n
    mov rcx, rbx
    call xu_probe_media
    test eax, eax
    若零 .L打开失败
    mov qword ptr [rip+xu_g_start_off], 0  /* 从头开始 */
    call xu_ui_play_start
    mov eax, 1
    跳转 .L打开返回
.L打开失败:
    lea rcx, [rip+xu_s_msg_open_fail]
    call xu_status_text
    xor eax, eax
.L打开返回:
    add rsp, 80
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 三、播放
 * ==========================================================================*/

/* void xu_play_build_cmd(void)：拼解码命令行（rawvideo rgb24 → 管道） */
函数 xu_play_build_cmd
    sub rsp, 40                       /* 32 字节影子空间 + 8 字节对齐 */
    lea rax, [rip+xu_g_cmd]
    mov word ptr [rax], 0
    /* "ffmpeg.exe" */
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
    /* -ss 起始位置（保留两位小数，暂停续播用） */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_ss]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    movsd xmm0, qword ptr [rip+xu_g_start_off]
    call xu_wcat_f2
    /* -i "视频" */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_i_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_video]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    /* 只取视频流，丢掉音频（声音由 ffplay 单独播，避免管道互相拖累） */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_map_v]
    call xu_wcat
    /* -vf scale=列:行:flags=lanczos,fps=帧率 */
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_vf_scale]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov edx, dword ptr [rip+xu_g_columns]
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_colon]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov edx, dword ptr [rip+xu_g_rows]
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_lanczos]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_s_comma_fps]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd]
    mov edx, dword ptr [rip+xu_g_fps]
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_s_frag_raw_out]
    call xu_wcat
    add rsp, 40                       /* 与 sub rsp,40 配对 */
    ret
结束函数

/* void xu_play_build_audio(void)：拼 ffplay 命令（无声时跳过） */
函数 xu_play_build_audio
    sub rsp, 40                       /* 32 字节影子空间 + 8 字节对齐 */
    lea rax, [rip+xu_g_cmd2]
    mov word ptr [rax], 0
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_g_ffplay]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_ffplay]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    mov edx, dword ptr [rip+xu_g_volume]
    call xu_wcat_num
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_frag_ss]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    movsd xmm0, qword ptr [rip+xu_g_start_off]
    call xu_wcat_f2
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_space]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_g_video]
    call xu_wcat
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    add rsp, 40                       /* 与 sub rsp,40 配对 */
    ret
结束函数

/* DWORD WINAPI xu_play_thread(LPVOID hwnd)：解码 + 逐帧渲染 + 通知重绘 */
函数 xu_play_thread
    push rbp
    mov rbp, rsp
    push rbx                          /* 解码读端 */
    push r12                          /* 目标窗口 */
    push r13                          /* 一帧网格缓冲 */
    push r14                          /* 网格字节数 */
    push r15                          /* 已送帧数 */
    push rsi                          /* 新字符画指针 */
    sub rsp, 160                       /* 影子 32 + render_frame 三个栈参数 24 + 局部 */
    mov qword ptr [rbp+T_HWND], rcx
    mov qword ptr [rbp+T_FRAME], 0
    mov qword ptr [rbp+T_ART], 0
    mov r12, rcx
    /* ---- 命令行与进程 ---- */
    call xu_play_build_cmd
    lea rcx, [rip+xu_g_cmd]
    lea rdx, [rip+xu_g_dec_s]
    mov r8d, 1                        /* 捕获 stdout */
    lea r9, [rip+xu_s_nul]            /* 日志扔进 NUL，播放时不需要 */
    call xu_spawn
    test eax, eax
    若零 .L播放结束2                  /* 解码器都起不来，直接收工 */
    /* 有音轨且勾选了音量才起 ffplay */
    cmp dword ptr [rip+xu_g_has_audio], 0
    若零 .L无声音
    cmp dword ptr [rip+xu_g_volume], 0
    若零 .L无声音
    call xu_play_build_audio
    lea rcx, [rip+xu_g_cmd2]
    lea rdx, [rip+xu_g_aud_s]
    xor r8d, r8d
    lea r9, [rip+xu_s_nul]
    call xu_spawn
.L无声音:
    /* ---- 一帧网格缓冲：列 × 行 × 3 ---- */
    mov eax, dword ptr [rip+xu_g_columns]
    imul eax, dword ptr [rip+xu_g_rows]
    imul eax, eax, 3
    movsxd rcx, eax
    mov qword ptr [rbp+T_FRAMEB], rcx
    call xu_alloc
    test rax, rax
    若零 .L播放清理
    mov r13, rax                      /* r13 = 帧缓冲 */
    mov qword ptr [rbp+T_FRAME], rax
    mov r14, qword ptr [rbp+T_FRAMEB]
    mov rbx, qword ptr [rip+xu_g_dec_s+16]  /* XP_READ = 16 */
    xor r15, r15                      /* 已送帧数 */
    call GetTickCount64
    mov qword ptr [rip+xu_g_play_ms], rax   /* 播放起点时刻（节流基准） */
.L播放循环:
    cmp dword ptr [rip+xu_g_stop_flag], 0
    若非零 .L播放清理                /* 用户点了停止/暂停 */
    mov rcx, rbx
    mov rdx, r13
    mov r8, r14
    call xu_read_full
    cmp rax, r14
    若小于 .L播放自然结束             /* 读不满一帧 = 解码器 EOF */
    /* 解码器已经用 -vf scale=列:行 把画面缩到 列×行 的 RGB24，
     * 所以这里不能再走 render_frame（那会按“源宽高”再换算一次行数，
     * 结果是行数被算成一半甚至 1，字符画尺寸全乱）。
     * 正确做法：直接 render_grid 把 列×行 的网格渲染成 列*4 × 行*8 的字符画。 */
    mov eax, dword ptr [rip+xu_g_columns]
    imul eax, XU_CELL_W               /* artW = 列 × 4 */
    mov dword ptr [rbp+T_AW], eax
    mov eax, dword ptr [rip+xu_g_rows]
    imul eax, XU_CELL_H               /* artH = 行 × 8 */
    mov dword ptr [rbp+T_AH], eax
    mov eax, dword ptr [rbp+T_AW]
    imul eax, dword ptr [rbp+T_AH]
    imul eax, eax, 3                  /* 字符画字节数 = artW*artH*3 */
    mov ecx, eax
    call xu_alloc
    test rax, rax
    若零 .L播放清理                   /* 内存不足：结束播放 */
    mov qword ptr [rbp+T_ART], rax
    /* xu_engine_render_grid(grid, cols, rows, cellW, cellH, fill, out) */
    mov rcx, r13                      /* 参数 1：网格（解码帧） */
    mov edx, dword ptr [rip+xu_g_columns]
    mov r8d, dword ptr [rip+xu_g_rows]
    mov r9d, XU_CELL_W                /* 参数 4：格宽 */
    mov dword ptr [rsp+32], XU_CELL_H /* 参数 5：格高 */
    mov eax, dword ptr [rip+xu_g_fill]
    mov dword ptr [rsp+40], eax       /* 参数 6：背景填充 */
    mov rax, qword ptr [rbp+T_ART]
    mov qword ptr [rsp+48], rax       /* 参数 7：输出缓冲 */
    call xu_engine_render_grid
    /* ---- 换上新字符画（临界区保护，界面线程可能正在画） ---- */
    call xu_ui_enter_cs
    mov rcx, qword ptr [rip+xu_g_art_ptr]
    call xu_free                      /* 释放上一帧 */
    mov rsi, qword ptr [rbp+T_ART]
    mov qword ptr [rip+xu_g_art_ptr], rsi
    mov eax, dword ptr [rbp+T_AW]
    mov dword ptr [rip+xu_g_art_w], eax
    mov eax, dword ptr [rbp+T_AH]
    mov dword ptr [rip+xu_g_art_h], eax
    shr eax, 3                        /* 行数 = 高 / 8 */
    mov dword ptr [rip+xu_g_rows], eax
    mov qword ptr [rbp+T_ART], 0      /* 已交给全局，别重复释放（必须整 8 字节清零，否则高位残留成野指针） */
    add dword ptr [rip+xu_g_grid_seq], 1
    call xu_ui_leave_cs
    /* 通知界面重绘 */
    mov rcx, r12
    mov edx, WM_XU_FRAME
    xor r8d, r8d
    xor r9d, r9d
    call PostMessageW
    add r15, 1
    mov qword ptr [rip+xu_g_play_sent], r15
    /* ---- 按帧率节流：目标时刻 = 起点 + 帧数*1000/fps ---- */
    mov rax, r15
    imul rax, rax, 1000
    movsxd rcx, dword ptr [rip+xu_g_fps]
    cqo
    idiv rcx
    add rax, qword ptr [rip+xu_g_play_ms]
    mov qword ptr [rbp+T_TARGET], rax
    call GetTickCount64
    mov rcx, qword ptr [rbp+T_TARGET]
    sub rcx, rax                      /* 还要等多久（毫秒） */
    cmp rcx, 0
    若小于等于 .L播放循环              /* 已经落后，不睡继续解码 */
    mov edx, 0xFFFFFFFF               /* 上限：避免一次睡太久 */
    cmp rcx, 200
    若大于 .L睡一会
    mov edx, ecx
.L睡一会:
    mov ecx, edx
    call Sleep
    跳转 .L播放循环
.L播放清理:
    mov rcx, qword ptr [rbp+T_ART]
    call xu_free                      /* 未交给全局的字符画要自己释放 */
.L播放自然结束:
    mov rcx, qword ptr [rbp+T_FRAME]
    call xu_free                      /* 释放帧缓冲 */
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_kill
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_close
    lea rcx, [rip+xu_g_aud_s]
    call xu_proc_kill
    lea rcx, [rip+xu_g_aud_s]
    call xu_proc_close
    /* 只有在“自然播完”（不是被停止）时才回报结束 */
    cmp dword ptr [rip+xu_g_stop_flag], 0
    若非零 .L播放结束2
    mov rcx, r12
    mov edx, WM_XU_FRAME
    mov r8d, 1                        /* wParam=1：播放到底了 */
    xor r9d, r9d
    call PostMessageW
.L播放结束2:
    xor eax, eax
    add rsp, 160
    pop rsi
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* void xu_ui_enter_cs(void) / xu_ui_leave_cs(void)：包一层临界区，空表也能安全调用 */
函数 xu_ui_enter_cs
    sub rsp, 40                       /* 32 字节影子空间 + 8 字节对齐 */
    cmp dword ptr [rip+xu_g_cs_ready], 0
    若零 .L进区结束
    lea rcx, [rip+xu_g_cs]
    call EnterCriticalSection
.L进区结束:
    add rsp, 40                       /* 与 sub rsp,40 配对 */
    ret
结束函数

函数 xu_ui_leave_cs
    sub rsp, 40                       /* 32 字节影子空间 + 8 字节对齐 */
    cmp dword ptr [rip+xu_g_cs_ready], 0
    若零 .L出区结束
    lea rcx, [rip+xu_g_cs]
    call LeaveCriticalSection
.L出区结束:
    add rsp, 40                       /* 与 sub rsp,40 配对 */
    ret
结束函数

/* void xu_ui_play_start(void)：启动播放线程 */
函数 xu_ui_play_start
    push rbx
    sub rsp, 64
    cmp dword ptr [rip+xu_g_is_image], 0
    若非零 .L不用播                   /* 图片不需要播放线程 */
    cmp word ptr [rip+xu_g_video], 0
    若相等 .L不用播                   /* 还没打开视频 */
    cmp dword ptr [rip+xu_g_state], ST_PLAY
    若相等 .L播放已启动
    mov dword ptr [rip+xu_g_stop_flag], 0
    mov qword ptr [rip+xu_g_play_sent], 0
    /* 行数按当前列数重算（列数滑块可能改过） */
    mov ecx, dword ptr [rip+xu_g_src_w]
    mov edx, dword ptr [rip+xu_g_src_h]
    mov r8d, dword ptr [rip+xu_g_columns]
    mov r9d, XU_CELL_W
    mov dword ptr [rsp+32], XU_CELL_H
    call xu_engine_row_count
    test eax, eax
    若小于等于 .L不用播
    mov dword ptr [rip+xu_g_rows], eax
    /* CreateThread(NULL, 0, xu_play_thread, hwnd, 0, &tid) */
    xor ecx, ecx
    xor edx, edx
    lea r8, [rip+xu_play_thread]
    mov r9, qword ptr [rip+xu_g_hwnd]
    mov qword ptr [rsp+32], 0         /* 立即运行 */
    lea rax, [rip+xu_g_fmt]
    mov qword ptr [rsp+40], rax       /* 线程 ID 输出（借用格式化缓冲） */
    call CreateThread
    test rax, rax
    若零 .L不用播
    mov qword ptr [rip+xu_g_play_thread], rax
    mov dword ptr [rip+xu_g_state], ST_PLAY
    mov dword ptr [rip+xu_g_play_ok], 1
    lea rcx, [rip+xu_s_st_playing]
    call xu_status_text
.L播放已启动:
    mov eax, 1
    add rsp, 64
    pop rbx
    ret
.L不用播:
    xor eax, eax
    add rsp, 64
    pop rbx
    ret
结束函数

/* void xu_ui_stop_play(void)：停止解码/声音进程并回收播放线程 */
函数 xu_ui_stop_play
    push rbx
    sub rsp, 32
    mov dword ptr [rip+xu_g_stop_flag], 1
    lea rcx, [rip+xu_g_dec_s]
    call xu_proc_kill                 /* 杀进程让阻塞的 ReadFile 立刻返回 */
    lea rcx, [rip+xu_g_aud_s]
    call xu_proc_kill
    mov rcx, qword ptr [rip+xu_g_play_thread]
    test rcx, rcx
    若零 .L无线程
    mov edx, 5000                     /* 最多等 5 秒 */
    call WaitForSingleObject
    mov rcx, qword ptr [rip+xu_g_play_thread]
    call CloseHandle
    mov qword ptr [rip+xu_g_play_thread], 0
.L无线程:
    mov dword ptr [rip+xu_g_play_ok], 0
    add rsp, 32
    pop rbx
    ret
结束函数

/* void xu_ui_pause(void)：暂停，并把播放位置记到 xu_g_start_off（续播用） */
函数 xu_ui_pause
    push rbx
    sub rsp, 32
    cmp dword ptr [rip+xu_g_is_image], 0
    若非零 .L无需暂停
    call xu_ui_stop_play
    /* 位置 = 上次起点 + 已送帧数 / fps */
    movsd xmm0, qword ptr [rip+xu_g_start_off]
    cvtsi2sd xmm1, qword ptr [rip+xu_g_play_sent]
    cvtsi2sd xmm2, dword ptr [rip+xu_g_fps]
    divsd xmm1, xmm2
    addsd xmm0, xmm1
    movsd qword ptr [rip+xu_g_start_off], xmm0
    mov dword ptr [rip+xu_g_state], ST_PAUSE
    lea rcx, [rip+xu_s_st_paused]
    call xu_status_text
.L无需暂停:
    add rsp, 32
    pop rbx
    ret
结束函数

/* void xu_ui_stop(void)：停止：位置归零，保留当前画面 */
函数 xu_ui_stop
    push rbx
    sub rsp, 32
    call xu_ui_stop_play
    mov qword ptr [rip+xu_g_start_off], 0
    mov qword ptr [rip+xu_g_play_sent], 0
    mov dword ptr [rip+xu_g_state], ST_STOP
    lea rcx, [rip+xu_s_st_stopped]
    call xu_status_text
    add rsp, 32
    pop rbx
    ret
结束函数

/* void xu_ui_toggle_play(void)：空格/菜单：播放⇄暂停 */
函数 xu_ui_toggle_play
    push rbx
    sub rsp, 32
    cmp dword ptr [rip+xu_g_is_image], 0
    若非零 .L切换结束               /* 图片没有播放概念 */
    cmp dword ptr [rip+xu_g_state], ST_PLAY
    若相等 .L去暂停
    call xu_ui_play_start
    跳转 .L切换结束
.L去暂停:
    call xu_ui_pause
.L切换结束:
    add rsp, 32
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 四、保存 PNG / 导出 TXT
 * ==========================================================================*/

/* void xu_ui_save_png(void) */
函数 xu_ui_save_png
    push rbx
    sub rsp, 48
    cmp qword ptr [rip+xu_g_art_ptr], 0
    若零 .L存图无内容
    lea rcx, [rip+xu_g_str1]          /* 复用临时串当路径缓冲 */
    mov word ptr [rcx], 0
    /* 默认文件名：程序目录\徐某字符画.png（用图片/视频主名更友好，这里取主名） */
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_g_image]
    cmp word ptr [rdx], 0
    若非零 .L存图有名
    lea rdx, [rip+xu_g_video]
.L存图有名:
    call xu_wcpy
    /* 去掉扩展名后加 .png */
    lea rcx, [rip+xu_g_str1]
    call xu_wlen
    mov rbx, rax
.L存图去扩展:
    test rbx, rbx
    若零 .L存图拼后缀
    dec rbx
    lea rax, [rip+xu_g_str1]
    cmp word ptr [rax+rbx*2], 0x2E
    若不等 .L存图去扩展
    mov word ptr [rax+rbx*2], 0
.L存图拼后缀:
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_s_dot]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_ext_png]
    call xu_wcat
    /* 弹保存对话框 */
    lea rcx, [rip+xu_s_filter_png]
    lea rdx, [rip+xu_s_d_save_png]    /* 标题用简洁文案，不菜单里的快捷键文字 */
    lea r8, [rip+xu_s_ext_png]
    lea r9, [rip+xu_g_str1]
    mov qword ptr [rsp+32], 1024      /* 第 5 参：缓冲字符数 */
    mov qword ptr [rsp+40], 1         /* 第 6 参：保存对话框 */
    call xu_ui_dialog
    test eax, eax
    若零 .L存图结束
    /* GDI+ 存 PNG */
    lea rcx, [rip+xu_g_str1]
    mov rdx, qword ptr [rip+xu_g_art_ptr]
    mov r8d, dword ptr [rip+xu_g_art_w]
    mov r9d, dword ptr [rip+xu_g_art_h]
    call xu_gp_save
    test eax, eax
    若零 .L存图失败
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_msg_save_ok]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_str1]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    call xu_status_text
    跳转 .L存图结束
.L存图失败:
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_msg_save_fail]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_str1]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    call xu_status_text
    跳转 .L存图结束
.L存图无内容:
    lea rcx, [rip+xu_s_msg_no_image]
    call xu_status_text
.L存图结束:
    add rsp, 48
    pop rbx
    ret
结束函数

/* void xu_ui_export_txt(void)：把当前画面导出 TXT 字符画 */
函数 xu_ui_export_txt
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 112
    mov qword ptr [rbp+G_RGB], 0
    mov qword ptr [rbp+G_GRID], 0
    mov qword ptr [rbp+G_TEXT], 0
    cmp qword ptr [rip+xu_g_art_ptr], 0
    若零 .L导T无内容
    /* 默认文件名：图片/视频主名 + .txt */
    lea rcx, [rip+xu_g_str1]
    mov word ptr [rcx], 0
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_g_image]
    cmp word ptr [rdx], 0
    若非零 .L导T有名字
    lea rdx, [rip+xu_g_video]
.L导T有名字:
    call xu_wcpy
    lea rcx, [rip+xu_g_str1]
    call xu_wlen
    mov rbx, rax
.L导T去扩展:
    test rbx, rbx
    若零 .L导T拼后缀
    dec rbx
    lea rax, [rip+xu_g_str1]
    cmp word ptr [rax+rbx*2], 0x2E
    若不等 .L导T去扩展
    mov word ptr [rax+rbx*2], 0
.L导T拼后缀:
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_s_dot]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_ext_txt]
    call xu_wcat
    lea rcx, [rip+xu_s_filter_txt]
    lea rdx, [rip+xu_s_d_save_txt]
    lea r8, [rip+xu_s_ext_txt]
    lea r9, [rip+xu_g_str1]
    mov qword ptr [rsp+32], 1024
    mov qword ptr [rsp+40], 1
    call xu_ui_dialog
    test eax, eax
    若零 .L导T结束
    /* 重新解码原图/原视频首帧 → 网格 → 文本（保证与当前列数一致） */
    cmp dword ptr [rip+xu_g_is_image], 0
    若零 .L导T从视频
    lea rcx, [rip+xu_g_image]
    lea rdx, [rbp+G_RGB]
    lea r8, [rbp+G_W]
    lea r9, [rbp+G_H]
    call xu_gp_load
    test eax, eax
    若零 .L导T失败
    跳转 .L导T有源
.L导T从视频:
    /* 视频：用 ffmpeg 抽第 1 帧到临时 PNG 再读，保证与播放画面同算法 */
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_ffmpeg]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_frag_base]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_frag_i_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_video]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_frag_one_png]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_str3]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_s_s_quote]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_probe_s]
    xor r8d, r8d
    lea r9, [rip+xu_s_nul]
    call xu_spawn
    test eax, eax
    若零 .L导T失败
    lea rcx, [rip+xu_g_probe_s]
    mov edx, 20000
    call xu_proc_wait
    lea rcx, [rip+xu_g_probe_s]
    call xu_proc_close
    lea rcx, [rip+xu_g_str3]
    lea rdx, [rbp+G_RGB]
    lea r8, [rbp+G_W]
    lea r9, [rbp+G_H]
    call xu_gp_load
    test eax, eax
    若零 .L导T失败
.L导T有源:
    mov rcx, qword ptr [rbp+G_RGB]
    mov edx, dword ptr [rbp+G_W]
    mov r8d, dword ptr [rbp+G_H]
    mov r9d, dword ptr [rip+xu_g_columns]
    lea rax, [rbp+G_GRID]
    mov qword ptr [rsp+32], rax
    lea rax, [rbp+G_ROWS]
    mov qword ptr [rsp+40], rax
    call xu_engine_prepare_grid
    test eax, eax
    若零 .L导T失败
    /* 文本缓冲 = rows*(cols+1)+1 */
    mov eax, dword ptr [rbp+G_ROWS]
    mov ecx, dword ptr [rip+xu_g_columns]
    add ecx, 1
    imul eax, ecx
    add eax, 1
    movsxd rcx, eax
    call xu_alloc
    test rax, rax
    若零 .L导T失败
    mov qword ptr [rbp+G_TEXT], rax
    mov rcx, qword ptr [rbp+G_GRID]
    mov edx, dword ptr [rip+xu_g_columns]
    mov r8d, dword ptr [rbp+G_ROWS]
    mov r9, rax
    call xu_engine_text_grid
    /* 写文件：rows*(cols+1) 字节 */
    lea rcx, [rip+xu_g_str1]
    mov rdx, qword ptr [rbp+G_TEXT]
    mov eax, dword ptr [rbp+G_ROWS]
    mov r8d, dword ptr [rip+xu_g_columns]
    add r8d, 1
    imul eax, r8d
    mov r8d, eax
    call xu_cli_write_file
    mov r12d, eax
    /* 状态栏提示 */
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_msg_save_ok]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_str1]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    call xu_status_text
    jmp .L导T清理
.L导T失败:
    lea rcx, [rip+xu_s_msg_save_fail]
    call xu_status_text
.L导T清理:
    mov rcx, qword ptr [rbp+G_RGB]
    call xu_free
    mov rcx, qword ptr [rbp+G_GRID]
    call xu_free
    mov rcx, qword ptr [rbp+G_TEXT]
    call xu_free
    /* 视频抽帧留下的临时 PNG 删掉 */
    cmp dword ptr [rip+xu_g_is_image], 0
    若非零 .L导T结束
    lea rcx, [rip+xu_g_str3]
    call xu_delete_file
    jmp .L导T结束
.L导T无内容:
    lea rcx, [rip+xu_s_msg_no_image]
    call xu_status_text
.L导T结束:
    add rsp, 112
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 五、导出窗口
 * ==========================================================================*/

/* void xu_dlg_ffstat(void)：刷新“ffmpeg 状态”那一行文字 */
函数 xu_dlg_ffstat
    sub rsp, 40                       /* 32 字节影子空间 + 8 字节对齐 */
    mov rcx, qword ptr [rip+xu_g_dlg_ffstat]
    test rcx, rcx
    若零 .L状态行结束
    lea rdx, [rip+xu_s_d_ff_missing]
    cmp dword ptr [rip+xu_g_tools_ok], 0
    若零 .L设状态行
    lea rdx, [rip+xu_s_d_ff_ok]
.L设状态行:
    call SetWindowTextW
.L状态行结束:
    add rsp, 40                       /* 与 sub rsp,40 配对 */
    ret
结束函数

/* void xu_dlg_info(void)：刷新“输出尺寸”那一行（列×行 → 像素宽×高） */
函数 xu_dlg_info
    push rbx
    sub rsp, 48
    mov rcx, qword ptr [rip+xu_g_dlg_info]
    test rcx, rcx
    若零 .L信息结束
    lea rbx, [rip+xu_g_fmt]
    mov word ptr [rbx], 0
    mov rcx, rbx
    lea rdx, [rip+xu_s_d_out_info]
    call xu_wcat
    mov rcx, rbx
    mov edx, dword ptr [rip+xu_g_exp_cols]
    call xu_wcat_num                 /* 列数 */
    mov rcx, rbx
    mov edx, 0x00D7                  /* '×' */
    call xu_wcat_byte
    /* 行数按源视频宽高比换算（源信息可能在打开前还是 0，按 16:9 兜底） */
    mov ecx, dword ptr [rip+xu_g_src_w]
    mov edx, dword ptr [rip+xu_g_src_h]
    test ecx, ecx
    若非零 .L信息有源
    mov ecx, 1920
    mov edx, 1080
.L信息有源:
    mov r8d, dword ptr [rip+xu_g_exp_cols]
    mov r9d, XU_CELL_W
    mov dword ptr [rsp+32], XU_CELL_H
    call xu_engine_row_count
    mov edx, eax                     /* 行数 */
    mov rcx, rbx
    call xu_wcat_num
    mov rcx, rbx
    lea rdx, [rip+xu_s_st_char]      /* “ · 字符 4×8 px · 输出 ” */
    call xu_wcat
    mov eax, dword ptr [rip+xu_g_exp_cols]
    shl eax, 2
    mov edx, eax
    mov rcx, rbx
    call xu_wcat_num
    mov rcx, rbx
    mov edx, 0x00D7
    call xu_wcat_byte
    mov eax, dword ptr [rip+xu_g_exp_cols]
    mov ecx, dword ptr [rip+xu_g_src_w]
    mov edx, dword ptr [rip+xu_g_src_h]
    /* 参数顺序必须是 (srcW, srcH, cols, cellW, cellH)，否则行数会算成 1 */
    mov r8d, dword ptr [rip+xu_g_exp_cols]
    mov r9d, XU_CELL_W
    mov dword ptr [rsp+32], XU_CELL_H
    call xu_engine_row_count
    shl eax, 3                       /* 高 = 行 × 8 */
    mov rcx, rbx
    mov edx, eax
    call xu_wcat_num
    mov rcx, qword ptr [rip+xu_g_dlg_info]
    lea rdx, [rip+xu_g_fmt]
    call SetWindowTextW
.L信息结束:
    add rsp, 48
    pop rbx
    ret
结束函数

/* void xu_dlg_defaults(void)：把当前主界面的参数填进导出窗口 */
函数 xu_dlg_defaults
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 64
    /* 输出路径：主名 + -ascii.mp4 */
    lea rcx, [rip+xu_g_str1]
    mov word ptr [rcx], 0
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_g_video]
    call xu_wcpy
    lea rcx, [rip+xu_g_str1]
    call xu_wlen
    mov rbx, rax
.L默认去扩展:
    test rbx, rbx
    若零 .L默认拼名
    dec rbx
    lea rax, [rip+xu_g_str1]
    cmp word ptr [rax+rbx*2], 0x2E
    若不等 .L默认去扩展
    mov word ptr [rax+rbx*2], 0
.L默认拼名:
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_s_dash_ascii]
    call xu_wcat
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_s_ext_mp4]
    call xu_wcat
    mov rcx, qword ptr [rip+xu_g_dlg_path]
    lea rdx, [rip+xu_g_str1]
    call SetWindowTextW
    /* 源视频路径 */
    mov rcx, qword ptr [rip+xu_g_dlg_src]
    lea rdx, [rip+xu_s_d_no_input]
    cmp word ptr [rip+xu_g_video], 0
    若相等 .L设源文字
    lea rdx, [rip+xu_g_video]
.L设源文字:
    call SetWindowTextW
    /* 帧率 / 列数编辑框 */
    lea rbx, [rip+xu_g_fmt]
    mov word ptr [rbx], 0
    mov rcx, rbx
    mov edx, dword ptr [rip+xu_g_fps]
    call xu_wcat_num
    mov rcx, qword ptr [rip+xu_g_dlg_fps]
    mov rdx, rbx
    call SetWindowTextW
    lea rbx, [rip+xu_g_fmt]
    mov word ptr [rbx], 0
    mov rcx, rbx
    mov edx, dword ptr [rip+xu_g_columns]
    call xu_wcat_num
    mov rcx, qword ptr [rip+xu_g_dlg_cols]
    mov rdx, rbx
    call SetWindowTextW
    /* 复选框状态 */
    mov rcx, qword ptr [rip+xu_g_dlg_audio]
    mov edx, 0x00F1                  /* BM_SETCHECK */
    mov r8d, 1                       /* BST_CHECKED */
    xor r9d, r9d
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_fill]
    mov edx, 0x00F1
    xor r8d, r8d                     /* 先清空 */
    xor r9d, r9d
    call SendMessageW
    cmp dword ptr [rip+xu_g_fill], 0
    若零 .L填填充框
    mov rcx, qword ptr [rip+xu_g_dlg_fill]
    mov edx, 0x00F1
    mov r8d, 1
    xor r9d, r9d
    call SendMessageW
.L填填充框:
    /* 下拉框选中项 */
    mov rcx, qword ptr [rip+xu_g_dlg_codec]
    mov edx, CB_SETCURSEL
    mov r8d, dword ptr [rip+xu_g_exp_codec]
    xor r9d, r9d
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_mux]
    mov edx, CB_SETCURSEL
    mov r8d, dword ptr [rip+xu_g_exp_mux]
    xor r9d, r9d
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_quality]
    mov edx, CB_SETCURSEL
    mov r8d, dword ptr [rip+xu_g_exp_quality]
    xor r9d, r9d
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_gpu]
    mov edx, CB_SETCURSEL
    xor r8d, r8d                     /* 默认“自动” */
    xor r9d, r9d
    call SendMessageW
    /* 状态文字与信息行 */
    mov rcx, qword ptr [rip+xu_g_dlg_status]
    lea rdx, [rip+xu_s_d_export_ready]
    call SetWindowTextW
    /* 信息行要用当前列数，先把全局同步过来（否则开机就显示 0×0） */
    mov eax, dword ptr [rip+xu_g_columns]
    mov dword ptr [rip+xu_g_exp_cols], eax
    call xu_dlg_ffstat
    call xu_dlg_info
    add rsp, 64
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* int xu_dlg_collect(void)：把界面上的参数读进全局导出变量；参数不合法返回 0 */
函数 xu_dlg_collect
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 64
    /* 输出路径 */
    mov rcx, qword ptr [rip+xu_g_dlg_path]
    lea rdx, [rip+xu_g_exp_target]
    mov r8d, 1024
    call GetWindowTextW
    cmp word ptr [rip+xu_g_exp_target], 0
    若相等 .L收集失败                /* 路径空：不导出 */
    /* 输入视频 */
    lea rcx, [rip+xu_g_exp_input]
    lea rdx, [rip+xu_g_video]
    mov r8d, 1024
    call xu_wcpy_n
    cmp word ptr [rip+xu_g_exp_input], 0
    若相等 .L收集失败
    /* 编码 / 封装 / 质量 / 加速 */
    mov rcx, qword ptr [rip+xu_g_dlg_codec]
    mov edx, CB_GETCURSEL
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    mov dword ptr [rip+xu_g_exp_codec], eax
    mov rcx, qword ptr [rip+xu_g_dlg_mux]
    mov edx, CB_GETCURSEL
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    mov dword ptr [rip+xu_g_exp_mux], eax
    mov rcx, qword ptr [rip+xu_g_dlg_quality]
    mov edx, CB_GETCURSEL
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    mov dword ptr [rip+xu_g_exp_quality], eax
    mov rcx, qword ptr [rip+xu_g_dlg_gpu]
    mov edx, CB_GETCURSEL
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    mov dword ptr [rip+xu_g_exp_gpu], eax
    /* 帧率（1~60） */
    mov rcx, qword ptr [rip+xu_g_dlg_fps]
    lea rdx, [rip+xu_g_fmt]
    mov r8d, 64
    call GetWindowTextW
    lea rcx, [rip+xu_g_fmt]
    call xu_wtoi
    cmp eax, XU_MIN_FPS
    若大于等于 .L帧率下限过
    mov eax, XU_MIN_FPS
.L帧率下限过:
    cmp eax, XU_MAX_FPS
    若小于等于 .L帧率上限过
    mov eax, XU_MAX_FPS
.L帧率上限过:
    mov dword ptr [rip+xu_g_exp_fps], eax
    /* 列数（10~800） */
    mov rcx, qword ptr [rip+xu_g_dlg_cols]
    lea rdx, [rip+xu_g_fmt]
    mov r8d, 64
    call GetWindowTextW
    lea rcx, [rip+xu_g_fmt]
    call xu_wtoi
    cmp eax, XU_MIN_COLUMNS
    若大于等于 .L列下限过
    mov eax, XU_MIN_COLUMNS
.L列下限过:
    cmp eax, XU_MAX_COLUMNS
    若小于等于 .L列上限过
    mov eax, XU_MAX_COLUMNS
.L列上限过:
    mov dword ptr [rip+xu_g_exp_cols], eax
    /* 复选框 */
    mov rcx, qword ptr [rip+xu_g_dlg_audio]
    mov edx, 0x00F0                  /* BM_GETCHECK */
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    mov dword ptr [rip+xu_g_exp_audio], eax
    mov rcx, qword ptr [rip+xu_g_dlg_fill]
    mov edx, 0x00F0
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    mov dword ptr [rip+xu_g_exp_fill], eax
    /* 复位状态：取消标志清 0，错误文案清空 */
    mov dword ptr [rip+xu_g_exp_cancel], 0
    mov dword ptr [rip+xu_g_exp_state], EXP_RUNNING
    lea rax, [rip+xu_g_exp_err]
    mov word ptr [rax], 0
    call xu_dlg_info
    mov eax, 1
    add rsp, 64
    pop r12
    pop rbx
    pop rbp
    ret
.L收集失败:
    xor eax, eax
    add rsp, 64
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* DWORD WINAPI xu_ui_export_thread(LPVOID hwnd)：后台执行导出，结束后发 WM_XU_DONE */
函数 xu_ui_export_thread
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 48
    mov rbx, rcx                      /* 进度消息目标窗口 */
    mov rcx, rbx
    call xu_export_run                /* 真正的导出流程（含全部校验） */
    mov r12d, eax                     /* 结果码 */
    /* 通知界面：导出结束 */
    mov rcx, rbx
    mov edx, WM_XU_DONE
    mov r8d, r12d
    xor r9d, r9d
    call PostMessageW
    xor eax, eax
    add rsp, 48
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* LRESULT xu_dlg_proc(HWND, UINT, WPARAM, LPARAM)：导出窗口过程 */
函数 xu_dlg_proc
    push rbp
    mov rbp, rsp
    push rbx                          /* 窗口 */
    push r12                          /* 消息 */
    push r13                          /* wParam */
    push r14                          /* lParam */
    sub rsp, 64
    mov rbx, rcx
    mov r12d, edx
    mov r13, r8
    mov r14, r9
    cmp r12d, WM_COMMAND
    若相等 .L导出命令
    cmp r12d, WM_CLOSE
    若相等 .L导出关闭
    cmp r12d, WM_XU_PROGRESS
    若相等 .L导出进度
    cmp r12d, WM_XU_DONE
    若相等 .L导出结束消息
    跳转 .L导出默认
.L导出命令:
    mov eax, r13d
    and eax, 0xFFFF                   /* LOWORD(wParam) = 控件 ID */
    cmp eax, IDX_START
    若相等 .L点开始
    cmp eax, IDX_CANCEL
    若相等 .L点取消
    cmp eax, IDX_BROWSE
    若相等 .L点浏览
    cmp eax, IDX_FFLOCATE
    若相等 .L点定位
    跳转 .L导出默认
.L点开始:
    /* 已有导出在跑就不重复启动 */
    cmp dword ptr [rip+xu_g_exp_running], 0
    若非零 .L导出默认
    call xu_dlg_collect
    test eax, eax
    若零 .L开始失败
    cmp dword ptr [rip+xu_g_tools_ok], 0
    若零 .L开始失败
    /* 禁用开始按钮，允许取消 */
    mov rcx, qword ptr [rip+xu_g_dlg_start]
    xor edx, edx                     /* FALSE */
    call EnableWindow
    mov rcx, qword ptr [rip+xu_g_dlg_status]
    lea rdx, [rip+xu_s_d_export_running]
    call SetWindowTextW
    mov dword ptr [rip+xu_g_exp_running], 1
    /* 进度条归零 */
    mov rcx, qword ptr [rip+xu_g_dlg_progress]
    mov edx, PBM_SETPOS
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    /* 起导出线程 */
    xor ecx, ecx
    xor edx, edx
    lea r8, [rip+xu_ui_export_thread]
    mov r9, rbx                      /* 参数：本窗口句柄 */
    mov qword ptr [rsp+32], 0
    lea rax, [rip+xu_g_fmt]
    mov qword ptr [rsp+40], rax
    call CreateThread
    test rax, rax
    若零 .L开始失败
    mov qword ptr [rip+xu_g_exp_thread], rax
    jmp .L导出默认
.L开始失败:
    mov dword ptr [rip+xu_g_exp_running], 0
    xor ecx, ecx
    lea rdx, [rip+xu_s_msg_need_input]
    lea r8, [rip+xu_s_msg_hint]
    mov r9d, MB_OK|MB_ICONWARNING
    call xu_msgbox
    jmp .L导出默认
.L点取消:
    cmp dword ptr [rip+xu_g_exp_running], 0
    若零 .L关闭导出窗
    mov dword ptr [rip+xu_g_exp_cancel], 1  /* 通知导出线程收工 */
    mov rcx, qword ptr [rip+xu_g_dlg_status]
    lea rdx, [rip+xu_s_d_export_cancel]
    call SetWindowTextW
    jmp .L导出默认
.L点浏览:
    /* 先取编辑框当前文本当默认名 */
    mov rcx, qword ptr [rip+xu_g_dlg_path]
    lea rdx, [rip+xu_g_str1]
    mov r8d, 1024
    call GetWindowTextW
    lea rcx, [rip+xu_s_filter_video_out]
    lea rdx, [rip+xu_s_d_path]
    lea r8, [rip+xu_s_ext_mp4]
    lea r9, [rip+xu_g_str1]
    mov qword ptr [rsp+32], 1024
    mov qword ptr [rsp+40], 1
    call xu_ui_dialog
    test eax, eax
    若零 .L导出默认
    mov rcx, qword ptr [rip+xu_g_dlg_path]
    lea rdx, [rip+xu_g_str1]
    call SetWindowTextW
    jmp .L导出默认
.L点定位:
    /* 选择 ffmpeg.exe，校验后记住 */
    mov word ptr [rip+xu_g_str1], 0
    lea rcx, [rip+xu_s_filter_exe]
    lea rdx, [rip+xu_s_msg_locate_ffmpeg]
    lea r8, [rip+xu_s_ext_exe]
    lea r9, [rip+xu_g_str1]
    mov qword ptr [rsp+32], 1024
    mov qword ptr [rsp+40], 0        /* 打开对话框 */
    call xu_ui_dialog
    test eax, eax
    若零 .L导出默认
    lea rcx, [rip+xu_g_str1]
    call xu_tools_set
    test eax, eax
    若非零 .L定位刷新
    xor ecx, ecx
    lea rdx, [rip+xu_s_msg_ffmpeg_bad]
    lea r8, [rip+xu_s_msg_error]
    mov r9d, MB_OK|MB_ICONERROR
    call xu_msgbox
    jmp .L定位刷新
.L定位刷新:
    call xu_dlg_ffstat
    jmp .L导出默认
.L导出进度:
    /* 进度条：优先按“帧数/期望帧数”，未知期望时用已写帧数取模显示 */
    mov r8, qword ptr [rip+xu_g_exp_frames]
    mov r9, qword ptr [rip+xu_g_exp_expected]
    mov rcx, qword ptr [rip+xu_g_dlg_progress]
    mov edx, PBM_SETPOS
    test r9, r9
    若零 .L进度用帧数
    mov rax, r8
    imul rax, rax, 100
    cqo
    idiv r9                          /* rax = 百分比 */
    跳转 .L设进度
.L进度用帧数:
    mov rax, r8
    and rax, 0x7F                    /* 未知总时长：用帧数低 7 位做循环动画 */
.L设进度:
    mov r8, rax
    xor r9d, r9d
    call SendMessageW
    /* 状态文字：xu_g_exp_msg */
    mov rcx, qword ptr [rip+xu_g_dlg_status]
    lea rdx, [rip+xu_g_exp_msg]
    call SetWindowTextW
    jmp .L导出默认
.L导出结束消息:
    mov dword ptr [rip+xu_g_exp_running], 0
    /* 回收线程句柄 */
    mov rcx, qword ptr [rip+xu_g_exp_thread]
    test rcx, rcx
    若零 .L无线程句柄
    mov edx, 1000
    call WaitForSingleObject
    mov rcx, qword ptr [rip+xu_g_exp_thread]
    call CloseHandle
    mov qword ptr [rip+xu_g_exp_thread], 0
.L无线程句柄:
    mov rcx, qword ptr [rip+xu_g_dlg_start]
    mov edx, 1                       /* 恢复“开始导出”按钮 */
    call EnableWindow
    cmp r13d, EXP_OK
    若不等 .L导出没成功
    /* 成功：状态栏 + 提示 */
    mov rcx, qword ptr [rip+xu_g_dlg_status]
    lea rdx, [rip+xu_s_d_export_ok]
    call SetWindowTextW
    mov rcx, qword ptr [rip+xu_g_dlg_progress]
    mov edx, PBM_SETPOS
    mov r8d, 100
    xor r9d, r9d
    call SendMessageW
    lea rcx, [rip+xu_g_str2]
    mov word ptr [rcx], 0
    lea rdx, [rip+xu_s_msg_export_done]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    lea rdx, [rip+xu_g_exp_out]
    call xu_wcat
    lea rcx, [rip+xu_g_str2]
    call xu_status_text
    xor ecx, ecx
    lea rdx, [rip+xu_g_str2]
    lea r8, [rip+xu_s_msg_export_title]
    mov r9d, MB_OK|MB_ICONINFORMATION
    call xu_msgbox
    jmp .L导出默认
.L导出没成功:
    mov rcx, qword ptr [rip+xu_g_dlg_status]
    cmp r13d, EXP_CANCEL
    若不等 .L导出失败文字
    lea rdx, [rip+xu_s_d_export_cancel]
    call SetWindowTextW
    lea rcx, [rip+xu_s_msg_cancel_export]
    call xu_status_text
    jmp .L导出默认
.L导出失败文字:
    lea rdx, [rip+xu_s_d_export_fail]
    call SetWindowTextW
    lea rcx, [rip+xu_g_exp_err]
    call xu_status_text
    xor ecx, ecx
    lea rdx, [rip+xu_g_exp_err]
    lea r8, [rip+xu_s_msg_export_title]
    mov r9d, MB_OK|MB_ICONERROR
    call xu_msgbox
    jmp .L导出默认
.L导出关闭:
    cmp dword ptr [rip+xu_g_exp_running], 0
    若零 .L关闭导出窗
    mov dword ptr [rip+xu_g_exp_cancel], 1  /* 先取消导出，再关窗口 */
    jmp .L导出默认
.L关闭导出窗:
    mov rcx, rbx
    call DestroyWindow
    jmp .L导出默认
.L导出默认:
    mov rcx, rbx
    mov edx, r12d
    mov r8, r13
    mov r9, r14
    call DefWindowProcW
.L导出返回:
    add rsp, 64
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* void xu_ui_export_open(void)：打开导出窗口（禁用主窗口，模拟模态） */
函数 xu_ui_export_open
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 216                      /* 影子 32 + WNDCLASSEX 80 + CreateWindowExW 栈参数 64 */
    cmp qword ptr [rip+xu_g_dlg], 0
    若零 .L需要新建
    /* 已经开着：拉到前面即可 */
    mov rcx, qword ptr [rip+xu_g_dlg]
    call SetForegroundWindow
    跳转 .L导出窗结束
.L需要新建:
    /* 注册导出窗口类（重复注册会失败，忽略即可） */
    lea rax, [rbp-192]
    mov dword ptr [rax+WCE_cbSize], WCE_SIZE
    mov dword ptr [rax+WCE_style], 3   /* CS_HREDRAW|CS_VREDRAW */
    lea rdx, [rip+xu_dlg_proc]
    mov qword ptr [rax+WCE_lpfnWndProc], rdx
    mov dword ptr [rax+WCE_cbClsExtra], 0
    mov dword ptr [rax+WCE_cbWndExtra], 0
    mov rdx, qword ptr [rip+xu_g_hinst]
    mov qword ptr [rax+WCE_hInstance], rdx
    mov qword ptr [rax+WCE_hIcon], 0
    xor ecx, ecx
    mov edx, IDC_ARROW
    call LoadCursorW
    lea rdx, [rbp-192]
    mov qword ptr [rdx+WCE_hCursor], rax
    mov qword ptr [rdx+WCE_hbrBackground], COLOR_WINDOW+1
    mov qword ptr [rdx+WCE_lpszMenuName], 0
    lea rax, [rip+xu_s_cls_export]
    mov qword ptr [rdx+WCE_lpszClassName], rax
    mov qword ptr [rdx+WCE_hIconSm], 0
    mov rcx, rdx
    call RegisterClassExW
    /* 创建窗口：WS_POPUP|WS_CAPTION|WS_SYSMENU|WS_VISIBLE */
    xor ecx, ecx                      /* dwExStyle */
    lea rdx, [rip+xu_s_cls_export]
    lea r8, [rip+xu_s_dlg_title]
    mov r9d, 0x90880000               /* WS_POPUP|WS_CAPTION|WS_SYSMENU|WS_VISIBLE */
    mov eax, CW_USEDEFAULT
    mov qword ptr [rsp+32], rax
    mov eax, CW_USEDEFAULT
    mov qword ptr [rsp+40], rax
    mov qword ptr [rsp+48], D_W       /* 宽 */
    mov qword ptr [rsp+56], D_H       /* 高 */
    mov rax, qword ptr [rip+xu_g_hwnd]
    mov qword ptr [rsp+64], rax       /* 父窗口（用于居中/禁用） */
    mov qword ptr [rsp+72], 0         /* 菜单 */
    mov rax, qword ptr [rip+xu_g_hinst]
    mov qword ptr [rsp+80], rax
    mov qword ptr [rsp+88], 0
    call CreateWindowExW
    test rax, rax
    若零 .L导出窗结束
    mov qword ptr [rip+xu_g_dlg], rax
    /* 创建控件 */
    mov rcx, rax
    lea rdx, [rip+xu_u_dlg_table]
    call xu_ui_create_from_table
    /* 下拉框填选项 */
    mov rcx, qword ptr [rip+xu_g_dlg_codec]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_c_h264]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_codec]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_c_hevc]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_mux]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_m_mp4]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_mux]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_m_mkv]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_quality]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_q_high]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_quality]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_q_mid]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_quality]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_q_low]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_gpu]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_g_auto]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_gpu]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_g_cpu]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_gpu]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_g_nvenc]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_gpu]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_g_qsv]
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_dlg_gpu]
    mov edx, CB_ADDSTRING
    xor r8d, r8d
    lea r9, [rip+xu_s_g_amf]
    call SendMessageW
    /* 进度条范围 0~100 */
    mov rcx, qword ptr [rip+xu_g_dlg_progress]
    mov edx, PBM_SETRANGE32
    xor r8d, r8d
    mov r9d, 100
    call SendMessageW
    /* 填默认值 */
    call xu_dlg_defaults
    /* 禁用主窗口（模态效果），居中显示 */
    mov rcx, qword ptr [rip+xu_g_hwnd]
    xor edx, edx
    call EnableWindow
    mov rcx, qword ptr [rip+xu_g_dlg]
    mov edx, SW_SHOW
    call ShowWindow
    /* 居中到主窗口：x = 父左 + (父宽-对话框宽)/2，y 同理（D_W/D_H 是已知尺寸） */
    mov rcx, qword ptr [rip+xu_g_hwnd]
    lea rdx, [rbp-216]                /* 父窗口屏幕矩形（16 字节，避开 WNDCLASSEX） */
    call GetWindowRect
    mov eax, dword ptr [rbp-216+8]    /* right */
    sub eax, dword ptr [rbp-216]      /* left → 父宽 */
    sub eax, D_W
    sar eax, 1
    add eax, dword ptr [rbp-216]      /* → x */
    mov r8d, eax                      /* 参数 4：x */
    mov eax, dword ptr [rbp-216+12]   /* bottom */
    sub eax, dword ptr [rbp-216+4]    /* top → 父高 */
    sub eax, D_H
    sar eax, 1
    add eax, dword ptr [rbp-216+4]    /* → y */
    mov r9d, eax                      /* 参数 5：y */
    mov rcx, qword ptr [rip+xu_g_dlg]
    xor edx, edx                      /* 参数 2：HWND_TOP */
    mov qword ptr [rsp+32], 0         /* 参数 5：cx = 0（配合 SWP_NOSIZE 保持 620×316） */
    mov qword ptr [rsp+40], 0         /* 参数 6：cy = 0 */
    mov qword ptr [rsp+48], 0x0005    /* 参数 7：SWP_NOSIZE|SWP_NOZORDER */
    call SetWindowPos
.L导出窗结束:
    add rsp, 216
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 六、打开视频/图片的命令入口
 * ==========================================================================*/

/* void xu_ui_cmd_open(void)：弹“打开”对话框并载入媒体 */
函数 xu_ui_cmd_open
    push rbx
    sub rsp, 48
    /* 默认位置沿用当前已打开的路径 */
    lea rcx, [rip+xu_g_str1]
    mov word ptr [rcx], 0
    lea rcx, [rip+xu_g_str1]
    lea rdx, [rip+xu_g_video]
    cmp word ptr [rdx], 0
    若非零 .L打开取路径
    lea rdx, [rip+xu_g_image]
.L打开取路径:
    call xu_wcpy
    lea rcx, [rip+xu_s_filter_media]
    lea rdx, [rip+xu_s_menu_open]
    lea r8, [rip+xu_s_ext_mp4]
    lea r9, [rip+xu_g_str1]
    mov qword ptr [rsp+32], 1024
    mov qword ptr [rsp+40], 0         /* 打开对话框 */
    call xu_ui_dialog
    test eax, eax
    若零 .L打开命令结束
    lea rcx, [rip+xu_g_str1]
    call xu_ui_open_media
.L打开命令结束:
    add rsp, 48
    pop rbx
    ret
结束函数

/* void xu_ui_about(void)：关于对话框 */
函数 xu_ui_about
    sub rsp, 40
    mov rcx, qword ptr [rip+xu_g_hwnd]
    lea rdx, [rip+xu_s_about_text]
    lea r8, [rip+xu_s_about_title]
    mov r9d, MB_OK|MB_ICONINFORMATION
    call xu_msgbox
    add rsp, 40
    ret
结束函数

/* ==========================================================================
 * 七、主窗口过程
 * ==========================================================================*/

/* LRESULT xu_ui_wndproc(HWND, UINT, WPARAM, LPARAM) */
函数 xu_ui_wndproc
    push rbp
    mov rbp, rsp
    push rbx                          /* 窗口 */
    push r12                          /* 消息 */
    push r13                          /* wParam */
    push r14                          /* lParam */
    sub rsp, 96                       /* 影子 32 + 局部（MINMAXINFO 40） */
    mov rbx, rcx
    mov r12d, edx
    mov r13, r8
    mov r14, r9
    cmp r12d, WM_COMMAND
    若相等 .L主命令
    cmp r12d, WM_SIZE
    若相等 .L主尺寸
    cmp r12d, WM_HSCROLL
    若相等 .L主滚动
    cmp r12d, WM_KEYDOWN
    若相等 .L主按键
    cmp r12d, WM_DROPFILES
    若相等 .L主拖放
    cmp r12d, WM_XU_FRAME
    若相等 .L主新帧
    cmp r12d, WM_GETMINMAXINFO
    若相等 .L主最小尺寸
    cmp r12d, WM_INITMENU
    若相等 .L主菜单初始化
    cmp r12d, WM_CLOSE
    若相等 .L主关闭
    cmp r12d, WM_DESTROY
    若相等 .L主销毁
    跳转 .L主默认
/* ---- 菜单与按钮命令 ---- */
.L主命令:
    mov eax, r13d
    and eax, 0xFFFF                   /* LOWORD(wParam) */
    cmp eax, IDM_OPEN
    若相等 .L去打开
    cmp eax, ID_BTN_OPEN
    若相等 .L去打开
    cmp eax, IDM_OPEN_IMG
    若相等 .L去打开
    cmp eax, IDM_SAVE
    若相等 .L去存图
    cmp eax, ID_BTN_SAVE
    若相等 .L去存图
    cmp eax, IDM_EXPORT
    若相等 .L去导出
    cmp eax, ID_BTN_EXPORT
    若相等 .L去导出
    cmp eax, IDM_TXT
    若相等 .L去导TXT
    cmp eax, ID_BTN_TXT
    若相等 .L去导TXT
    cmp eax, IDM_PLAY
    若相等 .L去播放
    cmp eax, ID_BTN_PLAY
    若相等 .L去播放
    cmp eax, IDM_STOP
    若相等 .L去停止
    cmp eax, ID_BTN_STOP
    若相等 .L去停止
    cmp eax, IDM_PANEL
    若相等 .L去面板
    cmp eax, IDM_ABOUT
    若相等 .L去关于
    cmp eax, IDM_EXIT
    若相等 .L去退出
    跳转 .L主默认
.L去打开:
    call xu_ui_cmd_open
    跳转 .L主返回
.L去存图:
    call xu_ui_save_png
    跳转 .L主返回
.L去导出:
    call xu_ui_export_open
    跳转 .L主返回
.L去导TXT:
    call xu_ui_export_txt
    跳转 .L主返回
.L去播放:
    call xu_ui_toggle_play
    跳转 .L主返回
.L去停止:
    call xu_ui_stop
    跳转 .L主返回
.L去面板:
    xor dword ptr [rip+xu_g_panel_visible], 1  /* 0↔1 翻转 */
    call xu_ui_layout
    跳转 .L主返回
.L去关于:
    call xu_ui_about
    跳转 .L主返回
.L去退出:
    mov rcx, rbx
    call DestroyWindow
    跳转 .L主返回
/* ---- 尺寸变化：重新布局 ---- */
.L主尺寸:
    call xu_ui_layout
    跳转 .L主返回
/* ---- 轨道条滚动 ---- */
.L主滚动:
    /* lParam = 轨道条句柄，逐个比对 */
    mov rax, qword ptr [rip+xu_g_hwnd_cols]
    cmp r14, rax
    若相等 .L滚动列数
    mov rax, qword ptr [rip+xu_g_hwnd_fps]
    cmp r14, rax
    若相等 .L滚帧率
    mov rax, qword ptr [rip+xu_g_hwnd_vol]
    cmp r14, rax
    若相等 .L滚音量
    跳转 .L主返回
.L滚动列数:
    mov rcx, r14
    mov edx, TBM_GETPOS
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    cmp eax, XU_MIN_COLUMNS
    若大于等于 .L列数下限过
    mov eax, XU_MIN_COLUMNS
.L列数下限过:
    cmp eax, XU_MAX_COLUMNS
    若小于等于 .L列数上限过
    mov eax, XU_MAX_COLUMNS
.L列数上限过:
    cmp eax, dword ptr [rip+xu_g_columns]
    若相等 .L主返回                   /* 没变化就不重排 */
    mov dword ptr [rip+xu_g_columns], eax
    call xu_ui_labels
    /* 图片：按新列数重新渲染；视频：从当前位置重启播放 */
    cmp dword ptr [rip+xu_g_is_image], 0
    若零 .L列数重播
    cmp word ptr [rip+xu_g_image], 0
    若相等 .L主返回
    lea rcx, [rip+xu_g_image]
    call xu_ui_render_image
    mov rcx, qword ptr [rip+xu_g_hwnd_canvas]
    xor edx, edx
    xor r8d, r8d
    call InvalidateRect
    call xu_status_refresh
    跳转 .L主返回
.L列数重播:
    cmp word ptr [rip+xu_g_video], 0
    若相等 .L主返回
    call xu_ui_pause                    /* 记住当前位置 */
    call xu_ui_play_start
    跳转 .L主返回
.L滚帧率:
    mov rcx, r14
    mov edx, TBM_GETPOS
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    cmp eax, XU_MIN_FPS
    若大于等于 .L滚帧率下限过
    mov eax, XU_MIN_FPS
.L滚帧率下限过:
    cmp eax, XU_MAX_FPS
    若小于等于 .L滚帧率上限过
    mov eax, XU_MAX_FPS
.L滚帧率上限过:
    mov dword ptr [rip+xu_g_fps], eax
    call xu_ui_labels
    跳转 .L主返回
.L滚音量:
    mov rcx, r14
    mov edx, TBM_GETPOS
    xor r8d, r8d
    xor r9d, r9d
    call SendMessageW
    test eax, eax
    若非零 .L音量有值
    xor eax, eax
.L音量有值:
    mov dword ptr [rip+xu_g_volume], eax
    call xu_ui_labels
    跳转 .L主返回
/* ---- 空格键播放/暂停 ---- */
.L主按键:
    cmp r13d, VK_SPACE
    若不等 .L主默认
    call xu_ui_toggle_play
    跳转 .L主返回
/* ---- 拖放打开 ---- */
.L主拖放:
    mov rcx, r13                      /* 参数 1：HDROP */
    xor edx, edx                      /* 参数 2：第 0 个文件 */
    lea r8, [rip+xu_g_str1]           /* 参数 3：接收路径 */
    mov r9d, 1024                     /* 参数 4：缓冲字符数 */
    call DragQueryFileW
    mov rcx, r13
    call DragFinish                   /* 释放系统分配的拖放数据 */
    lea rcx, [rip+xu_g_str1]
    call xu_ui_open_media
    跳转 .L主返回
/* ---- 播放线程送来新帧 ---- */
.L主新帧:
    test r13, r13
    若非零 .L播放到头                 /* wParam=1：播放结束 */
    mov rcx, qword ptr [rip+xu_g_hwnd_canvas]
    xor edx, edx
    xor r8d, r8d
    call InvalidateRect
    call xu_status_refresh
    跳转 .L主返回
.L播放到头:
    mov dword ptr [rip+xu_g_state], ST_STOP
    lea rcx, [rip+xu_s_st_stopped]
    call xu_status_text
    跳转 .L主返回
/* ---- 限制最小窗口尺寸 ---- */
.L主最小尺寸:
    test r14, r14
    若零 .L主返回
    mov dword ptr [r14+24], UI_MIN_W  /* ptMinTrackSize.x */
    mov dword ptr [r14+28], UI_MIN_H  /* ptMinTrackSize.y */
    跳转 .L主返回
/* ---- 打开菜单时同步“控制面板”的勾选状态 ---- */
.L主菜单初始化:
    mov rcx, qword ptr [rip+xu_g_menu]
    mov edx, IDM_PANEL
    mov r8d, MF_BYCOMMAND
    cmp dword ptr [rip+xu_g_panel_visible], 0
    若零 .L菜单不勾
    or r8d, MF_CHECKED
.L菜单不勾:
    call CheckMenuItem
    跳转 .L主返回
/* ---- 关闭与销毁 ---- */
.L主关闭:
    mov rcx, rbx
    call DestroyWindow
    跳转 .L主返回
.L主销毁:
    call xu_ui_stop_play
    call xu_ui_stop
    xor ecx, ecx
    call PostQuitMessage
    跳转 .L主返回
/* ---- 其余消息交回系统 ---- */
.L主默认:
    mov rcx, rbx
    mov edx, r12d
    mov r8, r13
    mov r9, r14
    call DefWindowProcW
.L主返回:
    add rsp, 96
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 八、创建与消息循环
 * ==========================================================================*/

/* int xu_ui_create(HINSTANCE hinst, int nCmdShow) */
函数 xu_ui_create
    push rbp
    mov rbp, rsp
    push rbx                          /* hinst */
    push r12                          /* nCmdShow */
    sub rsp, 160                      /* 影子 32 + WNDCLASSEX 80 + 局部；160 保持对齐 */
    mov rbx, rcx
    mov r12d, edx
    mov qword ptr [rip+xu_g_hinst], rcx
    /* ---- 默认参数（与原版一致） ---- */
    mov dword ptr [rip+xu_g_columns], XU_DEF_COLUMNS
    mov dword ptr [rip+xu_g_fps], XU_DEF_FPS
    mov dword ptr [rip+xu_g_volume], XU_DEF_VOLUME
    mov dword ptr [rip+xu_g_fill], 1
    mov dword ptr [rip+xu_g_panel_visible], 1
    mov dword ptr [rip+xu_g_state], ST_STOP
    /* ---- 公共控件（状态栏/轨道条/进度条） ---- */
    call InitCommonControls
    /* ---- GDI+（PNG/JPEG 读写） ---- */
    call xu_gp_init
    /* ---- 临界区：播放线程与绘制线程共享字符画缓冲 ---- */
    lea rcx, [rip+xu_g_cs]
    call InitializeCriticalSection
    mov dword ptr [rip+xu_g_cs_ready], 1
    /* ---- 画布黑底画刷 + 界面字体 ---- */
    xor ecx, ecx                      /* 颜色 0 = 纯黑 */
    call CreateSolidBrush
    mov qword ptr [rip+xu_g_brush], rax
    mov ecx, DEFAULT_GUI_FONT         /* 系统默认界面字体（朴素） */
    call GetStockObject
    mov qword ptr [rip+xu_g_font], rax
    /* ---- 注册主窗口类 ---- */
    lea rax, [rbp-144]
    mov dword ptr [rax+WCE_cbSize], WCE_SIZE
    mov dword ptr [rax+WCE_style], 3  /* CS_HREDRAW|CS_VREDRAW */
    lea rdx, [rip+xu_ui_wndproc]
    mov qword ptr [rax+WCE_lpfnWndProc], rdx
    mov dword ptr [rax+WCE_cbClsExtra], 0
    mov dword ptr [rax+WCE_cbWndExtra], 0
    mov qword ptr [rax+WCE_hInstance], rbx
    mov qword ptr [rax+WCE_hIcon], 0
    xor ecx, ecx
    mov edx, IDC_ARROW
    call LoadCursorW
    lea rdx, [rbp-144]
    mov qword ptr [rdx+WCE_hCursor], rax
    mov qword ptr [rdx+WCE_hbrBackground], COLOR_WINDOW+1
    mov qword ptr [rdx+WCE_lpszMenuName], 0
    lea rax, [rip+xu_s_cls_main]
    mov qword ptr [rdx+WCE_lpszClassName], rax
    mov qword ptr [rdx+WCE_hIconSm], 0
    mov rcx, rdx
    call RegisterClassExW
    test eax, eax
    若零 .L界面创建失败
    /* ---- 注册画布窗口类 ---- */
    lea rax, [rbp-144]
    mov dword ptr [rax+WCE_cbSize], WCE_SIZE
    mov dword ptr [rax+WCE_style], 3
    lea rdx, [rip+xu_ui_canvas_proc]
    mov qword ptr [rax+WCE_lpfnWndProc], rdx
    mov qword ptr [rax+WCE_hInstance], rbx
    mov qword ptr [rax+WCE_hIcon], 0
    mov qword ptr [rax+WCE_hCursor], 0
    mov qword ptr [rax+WCE_hbrBackground], 0
    mov qword ptr [rax+WCE_lpszMenuName], 0
    lea rdx, [rip+xu_s_cls_canvas]
    mov qword ptr [rax+WCE_lpszClassName], rdx
    mov qword ptr [rax+WCE_hIconSm], 0
    mov rcx, rax
    call RegisterClassExW
    /* ---- 建菜单 ---- */
    call CreateMenu
    mov qword ptr [rbp-64], rax       /* 主菜单 */
    /* 文件 */
    call CreatePopupMenu
    mov qword ptr [rbp-56], rax
    mov rcx, rax
    mov edx, MF_STRING
    mov r8d, IDM_OPEN
    lea r9, [rip+xu_s_menu_open]
    call AppendMenuW
    mov rcx, qword ptr [rbp-56]
    mov edx, MF_STRING
    mov r8d, IDM_OPEN_IMG
    lea r9, [rip+xu_s_menu_open_img]
    call AppendMenuW
    mov rcx, qword ptr [rbp-56]
    mov edx, MF_SEPARATOR
    xor r8d, r8d
    xor r9d, r9d
    call AppendMenuW
    mov rcx, qword ptr [rbp-56]
    mov edx, MF_STRING
    mov r8d, IDM_SAVE
    lea r9, [rip+xu_s_menu_save]
    call AppendMenuW
    mov rcx, qword ptr [rbp-56]
    mov edx, MF_STRING
    mov r8d, IDM_EXPORT
    lea r9, [rip+xu_s_menu_export]
    call AppendMenuW
    mov rcx, qword ptr [rbp-56]
    mov edx, MF_STRING
    mov r8d, IDM_TXT
    lea r9, [rip+xu_s_menu_txt]
    call AppendMenuW
    mov rcx, qword ptr [rbp-56]
    mov edx, MF_SEPARATOR
    xor r8d, r8d
    xor r9d, r9d
    call AppendMenuW
    mov rcx, qword ptr [rbp-56]
    mov edx, MF_STRING
    mov r8d, IDM_EXIT
    lea r9, [rip+xu_s_menu_exit]
    call AppendMenuW
    mov rcx, qword ptr [rbp-64]
    mov edx, MF_POPUP
    mov r8, qword ptr [rbp-56]
    lea r9, [rip+xu_s_menu_file]
    call AppendMenuW
    /* 播放 */
    call CreatePopupMenu
    mov qword ptr [rbp-56], rax
    mov rcx, rax
    mov edx, MF_STRING
    mov r8d, IDM_PLAY
    lea r9, [rip+xu_s_menu_playpause]
    call AppendMenuW
    mov rcx, qword ptr [rbp-56]
    mov edx, MF_STRING
    mov r8d, IDM_STOP
    lea r9, [rip+xu_s_menu_stop]
    call AppendMenuW
    mov rcx, qword ptr [rbp-64]
    mov edx, MF_POPUP
    mov r8, qword ptr [rbp-56]
    lea r9, [rip+xu_s_menu_play]
    call AppendMenuW
    /* 视图 */
    call CreatePopupMenu
    mov qword ptr [rbp-56], rax
    mov rcx, rax
    mov edx, MF_STRING
    mov r8d, IDM_PANEL
    lea r9, [rip+xu_s_menu_panel]
    call AppendMenuW
    mov rcx, qword ptr [rbp-64]
    mov edx, MF_POPUP
    mov r8, qword ptr [rbp-56]
    lea r9, [rip+xu_s_menu_view]
    call AppendMenuW
    /* 帮助 */
    call CreatePopupMenu
    mov qword ptr [rbp-56], rax
    mov rcx, rax
    mov edx, MF_STRING
    mov r8d, IDM_ABOUT
    lea r9, [rip+xu_s_menu_about]
    call AppendMenuW
    mov rcx, qword ptr [rbp-64]
    mov edx, MF_POPUP
    mov r8, qword ptr [rbp-56]
    lea r9, [rip+xu_s_menu_help]
    call AppendMenuW
    mov rax, qword ptr [rbp-64]
    mov qword ptr [rip+xu_g_menu], rax
    /* ---- 建主窗口 ---- */
    xor ecx, ecx                      /* dwExStyle */
    lea rdx, [rip+xu_s_cls_main]
    lea r8, [rip+xu_s_app_title]
    mov r9d, WS_OVERLAPPEDWINDOW      /* 标题栏 + 可缩放 + 菜单 */
    mov eax, CW_USEDEFAULT
    mov qword ptr [rsp+32], rax
    mov qword ptr [rsp+40], 0
    mov qword ptr [rsp+48], UI_MIN_W  /* 初始宽 */
    mov qword ptr [rsp+56], UI_MIN_H  /* 初始高 */
    mov qword ptr [rsp+64], 0         /* 父窗口 */
    mov rax, qword ptr [rbp-64]
    mov qword ptr [rsp+72], rax       /* 菜单 */
    mov qword ptr [rsp+80], rbx       /* hInstance */
    mov qword ptr [rsp+88], 0
    call CreateWindowExW
    test rax, rax
    若零 .L界面创建失败
    mov qword ptr [rip+xu_g_hwnd], rax
    /* ---- 画布子窗口（带凹陷边框，黑底） ---- */
    mov ecx, WS_EX_CLIENTEDGE
    lea rdx, [rip+xu_s_cls_canvas]
    xor r8d, r8d                      /* 无标题 */
    mov r9d, WS_CHILD|WS_VISIBLE|WS_CLIPCHILDREN
    mov qword ptr [rsp+32], 0
    mov qword ptr [rsp+40], 0
    mov qword ptr [rsp+48], 100
    mov qword ptr [rsp+56], 100
    mov rax, qword ptr [rip+xu_g_hwnd]
    mov qword ptr [rsp+64], rax
    mov qword ptr [rsp+72], 0
    mov qword ptr [rsp+80], rbx
    mov qword ptr [rsp+88], 0
    call CreateWindowExW
    mov qword ptr [rip+xu_g_hwnd_canvas], rax
    /* ---- 状态栏 ---- */
    xor ecx, ecx
    lea rdx, [rip+xu_s_cls_statusbar]
    xor r8d, r8d
    mov r9d, WS_CHILD|WS_VISIBLE
    mov qword ptr [rsp+32], 0
    mov qword ptr [rsp+40], 0
    mov qword ptr [rsp+48], 0
    mov qword ptr [rsp+56], 0
    mov rax, qword ptr [rip+xu_g_hwnd]
    mov qword ptr [rsp+64], rax
    mov qword ptr [rsp+72], 0
    mov qword ptr [rsp+80], rbx
    mov qword ptr [rsp+88], 0
    call CreateWindowExW
    mov qword ptr [rip+xu_g_hwnd_status], rax
    test rax, rax
    若零 .L无分栏
    /* 分成两栏：左提示、右尺寸信息 */
    mov rcx, rax
    mov edx, SB_SETPARTS
    mov r8d, 2
    lea r9, [rip+xu_u_status_parts]
    call SendMessageW
.L无分栏:
    /* ---- 右侧控制面板：表驱动建控件 ---- */
    mov rcx, qword ptr [rip+xu_g_hwnd]
    lea rdx, [rip+xu_u_panel_table]
    call xu_ui_create_from_table
    /* ---- 轨道条范围与初始位置 ---- */
    mov rcx, qword ptr [rip+xu_g_hwnd_cols]
    mov edx, TBM_SETRANGE
    xor r8d, r8d                      /* wParam=0：不重绘 */
    mov r9d, (XU_MAX_COLUMNS<<16)|XU_MIN_COLUMNS   /* MAKELONG(min,max) */
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_hwnd_cols]
    mov edx, TBM_SETPOS
    mov r8d, 1
    mov r9d, XU_DEF_COLUMNS
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_hwnd_fps]
    mov edx, TBM_SETRANGE
    xor r8d, r8d
    mov r9d, (XU_MAX_FPS<<16)|XU_MIN_FPS
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_hwnd_fps]
    mov edx, TBM_SETPOS
    mov r8d, 1
    mov r9d, XU_DEF_FPS
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_hwnd_vol]
    mov edx, TBM_SETRANGE
    xor r8d, r8d
    mov r9d, (100<<16)|0              /* 音量 0~100 */
    call SendMessageW
    mov rcx, qword ptr [rip+xu_g_hwnd_vol]
    mov edx, TBM_SETPOS
    mov r8d, 1
    mov r9d, XU_DEF_VOLUME
    call SendMessageW
    /* 背景填充复选框默认勾选 */
    mov rcx, qword ptr [rip+xu_g_hwnd_fill]
    mov edx, 0x00F1                   /* BM_SETCHECK */
    mov r8d, 1                        /* BST_CHECKED */
    xor r9d, r9d
    call SendMessageW
    /* ---- 拖放 + 加速键 ---- */
    mov rcx, qword ptr [rip+xu_g_hwnd]
    mov edx, 1                        /* fAccept = TRUE */
    call DragAcceptFiles
    lea rcx, [rip+xu_u_accel]
    mov edx, 5                        /* 5 个加速键 */
    call CreateAcceleratorTableW
    mov qword ptr [rip+xu_g_accel], rax
    /* ---- 显示与收尾 ---- */
    mov rcx, qword ptr [rip+xu_g_hwnd]
    mov edx, r12d                     /* WinMain 传来的 nCmdShow */
    call ShowWindow
    mov rcx, qword ptr [rip+xu_g_hwnd]
    call UpdateWindow
    call xu_ui_center                 /* 摆到屏幕中间 */
    call xu_ui_layout
    call xu_ui_labels
    call xu_status_refresh            /* 状态栏右侧尺寸 */
    lea rcx, [rip+xu_s_st_ready]
    call xu_status_text
    /* ffmpeg 缺失时提示一次（不阻塞使用） */
    cmp dword ptr [rip+xu_g_tools_ok], 0
    若非零 .L界面成功
    mov rcx, qword ptr [rip+xu_g_hwnd]
    lea rdx, [rip+xu_s_msg_no_ffmpeg]
    lea r8, [rip+xu_s_msg_hint]
    mov r9d, MB_OK|MB_ICONWARNING
    call xu_msgbox
.L界面成功:
    mov eax, 1
    add rsp, 160
    pop r12
    pop rbx
    pop rbp
    ret
.L界面创建失败:
    xor eax, eax
    add rsp, 160
    pop r12
    pop rbx
    pop rbp
    ret
结束函数

/* int xu_ui_loop(void)：消息循环（含加速键翻译），返回退出码 */
函数 xu_ui_loop
    push rbp
    mov rbp, rsp
    push rbx                          /* 退出码 */
    sub rsp, 88                       /* 影子 32 + MSG 48 + 对齐（88 使 rsp%16==0） */
    xor ebx, ebx
.L消息循环:
    lea rcx, [rbp-64]                 /* 参数 1：&MSG */
    xor edx, edx                      /* 参数 2：hwnd = NULL，取整个线程的消息 */
    xor r8d, r8d
    xor r9d, r9d
    call GetMessageW
    test eax, eax
    若零 .L消息结束                 /* 0 = WM_QUIT */
    cmp eax, -1
    若相等 .L消息结束                /* -1 = 出错 */
    /* 先试加速键（Ctrl+O/S/E/T/Q），命中就不进窗口过程 */
    mov rcx, qword ptr [rip+xu_g_accel]
    mov rdx, qword ptr [rip+xu_g_hwnd]
    lea r8, [rbp-64]
    call TranslateAcceleratorW
    test eax, eax
    若非零 .L消息循环               /* 已处理 */
    lea rcx, [rbp-64]
    call TranslateMessage
    lea rcx, [rbp-64]
    call DispatchMessageW
    跳转 .L消息循环
.L消息结束:
    mov rax, rbx
    add rsp, 88
    pop rbx
    pop rbp
    ret
结束函数

/* ==========================================================================
 * 九、静态数据：控件句柄映射、控件表、加速键
 * ==========================================================================*/
    .section .rdata,"dr"
    .p2align 4

/* 控件 ID → 全局句柄变量地址（每个表项 16 字节：id(4) + 填充(4) + 地址(8)） */
.L控件句柄表:
    .long ID_TRK_COLS
    .long 0
    .quad xu_g_hwnd_cols
    .long ID_TRK_FPS
    .long 0
    .quad xu_g_hwnd_fps
    .long ID_TRK_VOL
    .long 0
    .quad xu_g_hwnd_vol
    .long ID_CHK_FILL
    .long 0
    .quad xu_g_hwnd_fill
    .long ID_VAL_COLS
    .long 0
    .quad xu_g_hwnd_cols_val
    .long ID_VAL_FPS
    .long 0
    .quad xu_g_hwnd_fps_val
    .long ID_VAL_VOL
    .long 0
    .quad xu_g_hwnd_vol_val
    .long ID_LBL_TIP
    .long 0
    .quad xu_g_hwnd_tip
    .long ID_LBL_VER
    .long 0
    .quad xu_g_hwnd_ver
    .long IDX_PATH
    .long 0
    .quad xu_g_dlg_path
    .long IDX_BROWSE
    .long 0
    .quad xu_g_dlg_browse
    .long IDX_CODEC
    .long 0
    .quad xu_g_dlg_codec
    .long IDX_MUX
    .long 0
    .quad xu_g_dlg_mux
    .long IDX_FPS
    .long 0
    .quad xu_g_dlg_fps
    .long IDX_COLS
    .long 0
    .quad xu_g_dlg_cols
    .long IDX_QUALITY
    .long 0
    .quad xu_g_dlg_quality
    .long IDX_GPU
    .long 0
    .quad xu_g_dlg_gpu
    .long IDX_AUDIO
    .long 0
    .quad xu_g_dlg_audio
    .long IDX_FILL
    .long 0
    .quad xu_g_dlg_fill
    .long IDX_START
    .long 0
    .quad xu_g_dlg_start
    .long IDX_CANCEL
    .long 0
    .quad xu_g_dlg_cancel
    .long IDX_PROGRESS
    .long 0
    .quad xu_g_dlg_progress
    .long IDX_STATUS
    .long 0
    .quad xu_g_dlg_status
    .long IDX_FFLOCATE
    .long 0
    .quad xu_g_dlg_ffbtn
    .long IDX_INFO
    .long 0
    .quad xu_g_dlg_info
    .long IDX_SRC
    .long 0
    .quad xu_g_dlg_src
    .long IDX_FFSTAT
    .long 0
    .quad xu_g_dlg_ffstat
    .long 0
    .long 0
    .quad 0

/* 主界面右侧面板控件表：cls,text,style,id,x,y,w,h（64 字节一项，cls=0 结束） */
    .globl xu_u_panel_table
xu_u_panel_table:
    .quad xu_s_cls_button, xu_s_btn_open,   0x00010000, ID_BTN_OPEN,   16, 10,  297, 28
    .quad xu_s_cls_button, xu_s_btn_play,   0x00010000, ID_BTN_PLAY,   16, 44,  297, 28
    .quad xu_s_cls_button, xu_s_btn_stop,   0x00010000, ID_BTN_STOP,   16, 78,  297, 28
    .quad xu_s_cls_button, xu_s_btn_save,   0x00010000, ID_BTN_SAVE,   16, 112, 297, 28
    .quad xu_s_cls_button, xu_s_btn_export, 0x00010000, ID_BTN_EXPORT, 16, 146, 297, 28
    .quad xu_s_cls_button, xu_s_btn_txt,    0x00010000, ID_BTN_TXT,    16, 180, 297, 28
    .quad xu_s_cls_static, xu_s_lbl_cols,   0x00000000, ID_LBL_COLS,   16, 216, 150, 16
    .quad xu_s_cls_static, xu_s_empty,      0x00000002, ID_VAL_COLS,   200, 216, 113, 16
    .quad xu_s_cls_trackbar, xu_s_empty,    0x00010001, ID_TRK_COLS,   16, 238, 297, 26
    .quad xu_s_cls_static, xu_s_lbl_fps,    0x00000000, ID_LBL_FPS,    16, 272, 150, 16
    .quad xu_s_cls_static, xu_s_empty,      0x00000002, ID_VAL_FPS,    200, 272, 113, 16
    .quad xu_s_cls_trackbar, xu_s_empty,    0x00010001, ID_TRK_FPS,    16, 294, 297, 26
    .quad xu_s_cls_static, xu_s_lbl_vol,    0x00000000, ID_LBL_VOL,    16, 328, 150, 16
    .quad xu_s_cls_static, xu_s_empty,      0x00000002, ID_VAL_VOL,    200, 328, 113, 16
    .quad xu_s_cls_trackbar, xu_s_empty,    0x00010001, ID_TRK_VOL,    16, 350, 297, 26
    .quad xu_s_cls_button, xu_s_chk_fill,   0x00010003, ID_CHK_FILL,   16, 386, 297, 22
    .quad xu_s_cls_static, xu_s_panel_ver,  0x00000000, ID_LBL_VER,    16, 418, 297, 16
    .quad xu_s_cls_static, xu_s_panel_sign, 0x00000000, ID_LBL_SIGN,   16, 438, 297, 16
    .quad xu_s_cls_static, xu_s_panel_tip,  0x00000000, ID_LBL_TIP,    16, 462, 297, 96
    .quad 0, 0, 0, 0, 0, 0, 0, 0

/* 导出窗口控件表（坐标是客户区绝对坐标） */
    .globl xu_u_dlg_table
xu_u_dlg_table:
    .quad xu_s_cls_static, xu_s_d_input,   0x00000000, 3907,        12, 10,  80,  16
    .quad xu_s_cls_static, xu_s_d_no_input,0x00000000, IDX_SRC,      96, 10,  510, 16
    .quad xu_s_cls_static, xu_s_d_path,    0x00000000, 3900,         12, 34,  80,  16
    .quad xu_s_cls_edit,   xu_s_empty,     0x00810080, IDX_PATH,     96, 32,  390, 24
    .quad xu_s_cls_button, xu_s_d_browse,  0x00010000, IDX_BROWSE,  492, 32,  112, 24
    .quad xu_s_cls_static, xu_s_d_codec,   0x00000000, 3901,         12, 70,  80,  16
    .quad xu_s_cls_combo,  xu_s_empty,     0x00010003, IDX_CODEC,    96, 68,  150, 200
    .quad xu_s_cls_static, xu_s_d_mux,     0x00000000, 3902,        260, 70,  60,  16
    .quad xu_s_cls_combo,  xu_s_empty,     0x00010003, IDX_MUX,     322, 68,  90,  200
    .quad xu_s_cls_static, xu_s_d_quality, 0x00000000, 3903,        424, 70,  50,  16
    .quad xu_s_cls_combo,  xu_s_empty,     0x00010003, IDX_QUALITY, 478, 68,  126, 200
    .quad xu_s_cls_static, xu_s_d_fps,     0x00000000, 3904,         12, 104, 40,  16
    .quad xu_s_cls_edit,   xu_s_empty,     0x00820080, IDX_FPS,      56, 102, 60,  24
    .quad xu_s_cls_static, xu_s_d_cols,    0x00000000, 3905,        130, 104, 40,  16
    .quad xu_s_cls_edit,   xu_s_empty,     0x00820080, IDX_COLS,    174, 102, 60,  24
    .quad xu_s_cls_static, xu_s_d_gpu,     0x00000000, 3906,        250, 104, 60,  16
    .quad xu_s_cls_combo,  xu_s_empty,     0x00010003, IDX_GPU,     314, 102, 180, 200
    .quad xu_s_cls_button, xu_s_d_audio,   0x00010003, IDX_AUDIO,    96, 136, 110, 20
    .quad xu_s_cls_button, xu_s_d_fill2,   0x00010003, IDX_FILL,    220, 136, 110, 20
    .quad xu_s_cls_static, xu_s_empty,     0x00000000, IDX_FFSTAT,   12, 162, 470, 16
    .quad xu_s_cls_button, xu_s_d_locate,  0x00010000, IDX_FFLOCATE,492, 158, 112, 24
    .quad xu_s_cls_static, xu_s_empty,     0x00000000, IDX_INFO,     12, 190, 590, 16
    .quad xu_s_cls_progress, xu_s_empty,   0x00000000, IDX_PROGRESS, 12, 212, 590, 18
    .quad xu_s_cls_static, xu_s_d_export_ready, 0x00000000, IDX_STATUS, 12, 240, 590, 16
    .quad xu_s_cls_button, xu_s_d_start,   0x00010001, IDX_START,   392, 272, 100, 28
    .quad xu_s_cls_button, xu_s_d_cancel,  0x00010000, IDX_CANCEL,  500, 272, 104, 28
    .quad 0, 0, 0, 0, 0, 0, 0, 0

/* 状态栏分栏右边界：左栏到 9999，右栏到结尾 */
    .p2align 2
xu_u_status_parts:
    .long 9999
    .long -1

/* 加速键表：ACCEL = {WORD fVirt; WORD key; WORD cmd}，共 6 字节 */
    .p2align 2
xu_u_accel:
    .short FVIRTKEY|FCONTROL, 0x4F, IDM_OPEN     /* Ctrl+O 打开视频 */
    .short FVIRTKEY|FCONTROL, 0x53, IDM_SAVE     /* Ctrl+S 保存 PNG */
    .short FVIRTKEY|FCONTROL, 0x45, IDM_EXPORT   /* Ctrl+E 导出视频 */
    .short FVIRTKEY|FCONTROL, 0x54, IDM_TXT      /* Ctrl+T 导出 TXT */
    .short FVIRTKEY|FCONTROL, 0x51, IDM_EXIT     /* Ctrl+Q 退出 */
    .text


