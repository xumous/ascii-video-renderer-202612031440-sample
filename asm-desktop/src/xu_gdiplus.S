/* ============================================================================
 * xu_gdiplus.S —— 图片读写（GDI+ flat API）
 *
 * 为什么要 GDI+：PNG/JPEG 是压缩格式，纯汇编手写编码器不现实（要 deflate + CRC），
 * 而 Windows 自带的 gdiplus.dll 提供 C 风格的 flat API（GdipXxx 一族），
 * 汇编可以直接 call，最终 exe 仍然只需要系统 DLL、没有任何第三方库。
 *
 * 关键知识：
 *   * GdipCreateBitmapFromScan0：从“裸像素指针”创建位图，24bppRGB 的 stride
 *     （一行字节数）必须是 4 的倍数，所以保存前要把每行补齐；
 *   * GdipSaveImageToFile 需要“编码器 CLSID”：PNG / JPEG / BMP 的 CLSID 是
 *     公开固定值（557CF406 / 557CF401 / 557CF400 开头），直接内嵌即可，
 *     不必调用 GdipGetImageEncoders 枚举（少一次内存分配，也少一类越界风险）；
 *   * GdipBitmapLockBits：把图片像素锁进内存，得到 Scan0/Stride 后自己转成 RGB24。
 * ==========================================================================*/
#include "xu_defs.h"
#include "xu_cn.inc"

    .text

/* ==========================================================================
 * int xu_gp_init(void)：初始化 GDI+（进程内只需一次）
 * ==========================================================================*/
函数 xu_gp_init
    cmp dword ptr [rip+xu_g_gp_ready], 0     /* 已经初始化过就直接成功 */
    若非零 .L已初始化
    push rbp
    mov rbp, rsp
    sub rsp, 64                      /* 32 影子 + 24 字节 GdiplusStartupInput + 对齐 */
    /* 填 GdiplusStartupInput：版本 1，其余全 0（不调试、不抑制后台线程、不抑制外部编解码器） */
    lea rax, [rsp+32]                /* 结构放在局部区（不在影子空间） */
    mov qword ptr [rax+GPI_GdiplusVersion], 1
    mov qword ptr [rax+GPI_DebugEventCallback], 0
    mov qword ptr [rax+GPI_SuppressBackgroundThread], 0
    mov qword ptr [rax+GPI_SuppressExternalCodecs], 0
    lea rcx, [rip+xu_g_gp_token]     /* 参数 1：接收 token 的位置 */
    mov rdx, rax                     /* 参数 2：输入结构 */
    xor r8d, r8d                     /* 参数 3：不需要输出结构 */
    call GdiplusStartup
    test eax, eax                    /* 0 = Ok */
    若非零 .L初始化失败
    mov dword ptr [rip+xu_g_gp_ready], 1
    mov eax, 1
    leave
    ret
.L初始化失败:
    xor eax, eax
    leave
    ret
.L已初始化:
    mov eax, 1
    ret
结束函数

/* void xu_gp_shutdown(void)：关闭 GDI+ */
函数 xu_gp_shutdown
    cmp dword ptr [rip+xu_g_gp_ready], 0
    若零 .L无需关闭
    push rbp
    mov rbp, rsp
    sub rsp, 32
    mov rcx, qword ptr [rip+xu_g_gp_token]  /* 参数 1：启动时拿到的 token */
    call GdiplusShutdown
    mov dword ptr [rip+xu_g_gp_ready], 0
    leave
.L无需关闭:
    ret
结束函数

    .section .rdata,"dr"
    .p2align 4
/* PNG 编码器 CLSID = {557CF406-1A04-11D3-9A73-0000F81EF32E}（Windows 固定值） */
xu_clsid_png:
    .long 0x557CF406
    .short 0x1A04, 0x11D3
    .byte 0x9A,0x73,0x00,0x00,0xF8,0x1E,0xF3,0x2E
/* JPEG 编码器 CLSID = {557CF401-1A04-11D3-9A73-0000F81EF32E} */
xu_clsid_jpeg:
    .long 0x557CF401
    .short 0x1A04, 0x11D3
    .byte 0x9A,0x73,0x00,0x00,0xF8,0x1E,0xF3,0x2E
    .text

/* ==========================================================================
 * int xu_gp_save(const wchar_t* path, const unsigned char* rgb, int w, int h)
 * 把 RGB24 像素保存成 PNG/JPEG（按扩展名选编码器）；成功返回 1
 * ==========================================================================*/
.equ GS_PATH,   -56                   /* 文件路径 */
.equ GS_RGB,    -64                   /* 源像素 */
.equ GS_W,      -72                   /* 宽 */
.equ GS_H,      -80                   /* 高 */
.equ GS_STRIDE, -88                   /* 补齐后的一行字节数 */
.equ GS_BUF,    -96                   /* 补齐后的像素缓冲（堆） */
.equ GS_BITMAP, -104                  /* GpBitmap* */
.equ GS_CLSID,  -112                  /* 选中的编码器 CLSID 指针 */

函数 xu_gp_save
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 176
    mov qword ptr [rbp+GS_BUF], 0     /* 指针先清零，失败路径才能安全释放 */
    mov qword ptr [rbp+GS_BITMAP], 0
    test rcx, rcx                     /* 参数校验 */
    若零 .L存图失败
    test rdx, rdx
    若零 .L存图失败
    test r8d, r8d
    若小于等于 .L存图失败
    test r9d, r9d
    若小于等于 .L存图失败
    mov qword ptr [rbp+GS_PATH], rcx
    mov qword ptr [rbp+GS_RGB], rdx
    movsxd rax, r8d
    mov qword ptr [rbp+GS_W], rax
    movsxd rax, r9d
    mov qword ptr [rbp+GS_H], rax
    call xu_gp_init                   /* 确保 GDI+ 已启动 */
    test eax, eax
    若零 .L存图失败
    /* stride = (w*3 + 3) & ~3：GDI+ 要求 24bpp 每行 4 字节对齐 */
    mov rax, qword ptr [rbp+GS_W]
    imul rax, rax, 3
    add rax, 3
    and rax, -4
    mov qword ptr [rbp+GS_STRIDE], rax
    /* 分配补齐缓冲：stride * h */
    imul rax, qword ptr [rbp+GS_H]
    mov rcx, rax
    call xu_alloc
    test rax, rax
    若零 .L存图失败
    mov qword ptr [rbp+GS_BUF], rax
    /* 逐行复制（源每行 w*3 字节，目标每行 stride 字节，行尾补的垃圾无所谓） */
    mov rbx, qword ptr [rbp+GS_RGB]   /* 源行指针 */
    mov r12, rax                      /* 目标行指针 */
    mov r13, qword ptr [rbp+GS_W]
    imul r13, r13, 3                  /* 每行有效字节数 */
    mov r14, qword ptr [rbp+GS_H]     /* 行数 */
.L拷行循环:
    test r14, r14
    若零 .L拷行完成
    mov rcx, r12                      /* 参数 1：目标行 */
    mov rdx, rbx                      /* 参数 2：源行 */
    mov r8, r13                       /* 参数 3：有效字节数 */
    call xu_memcpy
    mov rax, qword ptr [rbp+GS_STRIDE]
    add r12, rax                      /* 目标行前进 stride */
    add rbx, r13                      /* 源行前进 w*3 */
    sub r14, 1
    跳转 .L拷行循环
.L拷行完成:
    /* GdipCreateBitmapFromScan0(w, h, stride, PixelFormat24bppRGB, buf, &bitmap) */
    mov ecx, dword ptr [rbp+GS_W]     /* 参数 1：宽 */
    mov edx, dword ptr [rbp+GS_H]     /* 参数 2：高 */
    mov r8d, dword ptr [rbp+GS_STRIDE] /* 参数 3：stride */
    mov r9d, PIXFMT_24BPP_RGB         /* 参数 4：像素格式 */
    mov rax, qword ptr [rbp+GS_BUF]   /* 参数 5：像素数据 */
    mov qword ptr [rsp+32], rax
    lea rax, [rbp+GS_BITMAP]          /* 参数 6：&bitmap */
    mov qword ptr [rsp+40], rax
    call GdipCreateBitmapFromScan0
    test eax, eax
    若非零 .L存图释放
    /* 按扩展名选编码器：.png → PNG，其余按 JPEG */
    lea rax, [rip+xu_clsid_jpeg]
    mov qword ptr [rbp+GS_CLSID], rax
    mov rcx, qword ptr [rbp+GS_PATH]
    call xu_wlen                      /* rcx 仍是路径（xu_wlen 只读） */
    mov r9, rax                       /* r9 = 路径长度 */
.L扫扩展名:
    cmp r9, 4                         /* 至少还剩 4 个字符 ".png" */
    若小于 .L扩展名扫完
    sub r9, 1
    mov rcx, qword ptr [rbp+GS_PATH]
    cmp word ptr [rcx+r9*2], 0x2E     /* '.' */
    若不等 .L扫扩展名
    movzx eax, word ptr [rcx+r9*2+2]  /* 第 1 个字符 */
    or eax, 0x20                      /* 忽略大小写 */
    cmp eax, 0x70                     /* 'p' */
    若不等 .L扩展名扫完
    movzx eax, word ptr [rcx+r9*2+4]  /* 第 2 个字符 */
    or eax, 0x20
    cmp eax, 0x6E                     /* 'n' */
    若不等 .L扩展名扫完
    movzx eax, word ptr [rcx+r9*2+6]  /* 第 3 个字符 */
    or eax, 0x20
    cmp eax, 0x67                     /* 'g' */
    若不等 .L扩展名扫完
    lea rax, [rip+xu_clsid_png]       /* 命中 .png */
    mov qword ptr [rbp+GS_CLSID], rax
.L扩展名扫完:
    /* GdipSaveImageToFile(bitmap, path, clsid, NULL) */
    mov rcx, qword ptr [rbp+GS_BITMAP]
    mov rdx, qword ptr [rbp+GS_PATH]
    mov r8, qword ptr [rbp+GS_CLSID]
    xor r9d, r9d                      /* 编码参数 NULL：用默认质量 */
    call GdipSaveImageToFile
    mov r12d, eax                     /* 保存返回值（0=成功） */
    mov rcx, qword ptr [rbp+GS_BITMAP]
    call GdipDisposeImage
    mov qword ptr [rbp+GS_BITMAP], 0
    mov rcx, qword ptr [rbp+GS_BUF]
    call xu_free
    mov qword ptr [rbp+GS_BUF], 0
    xor eax, eax
    test r12d, r12d
    若非零 .L存图失败
    mov eax, 1
    jmp .L存图返回
.L存图释放:
    mov rcx, qword ptr [rbp+GS_BITMAP]
    call GdipDisposeImage
    mov qword ptr [rbp+GS_BITMAP], 0
    mov rcx, qword ptr [rbp+GS_BUF]
    call xu_free
    mov qword ptr [rbp+GS_BUF], 0
.L存图失败:
    xor eax, eax
.L存图返回:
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
 * int xu_gp_load(const wchar_t* path, unsigned char** outRgb, int* outW, int* outH)
 * 读图片为 RGB24；成功返回 1，缓冲用 xu_free 释放
 * ==========================================================================*/
.equ GL_PATH,   -56
.equ GL_OUTP,   -64
.equ GL_OUTW,   -72
.equ GL_OUTH,   -80
.equ GL_BITMAP, -88                   /* GpBitmap* */
.equ GL_RGB,    -96                   /* 输出像素缓冲 */
.equ GL_W,      -104
.equ GL_H,      -112
.equ GL_DATA,   -176                  /* BitmapData（32 字节）：-176..-145 */
.equ GL_RECT,   -192                  /* GpRect（16 字节）：-192..-177 */

函数 xu_gp_load
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 240
    mov qword ptr [rbp+GL_RGB], 0     /* 指针先清零，失败路径才能安全释放 */
    mov qword ptr [rbp+GL_BITMAP], 0
    test rcx, rcx
    若零 .L读图失败
    mov qword ptr [rbp+GL_PATH], rcx
    mov qword ptr [rbp+GL_OUTP], rdx
    mov qword ptr [rbp+GL_OUTW], r8
    mov qword ptr [rbp+GL_OUTH], r9
    /* 输出先清零 */
    test rdx, rdx
    若零 .L读图无出参1
    mov qword ptr [rdx], 0
.L读图无出参1:
    test r8, r8
    若零 .L读图无出参2
    mov dword ptr [r8], 0
.L读图无出参2:
    test r9, r9
    若零 .L读图无出参3
    mov dword ptr [r9], 0
.L读图无出参3:
    call xu_gp_init                   /* 确保 GDI+ 已启动 */
    test eax, eax
    若零 .L读图失败
    mov rcx, qword ptr [rbp+GL_PATH]  /* 参数 1：文件名 */
    lea rdx, [rbp+GL_BITMAP]          /* 参数 2：&bitmap */
    call GdipCreateBitmapFromFile
    test eax, eax
    若非零 .L读图失败
    mov rcx, qword ptr [rbp+GL_BITMAP]
    lea rdx, [rbp+GL_W]               /* 取宽度（UINT，占低 4 字节） */
    call GdipGetImageWidth
    mov rcx, qword ptr [rbp+GL_BITMAP]
    lea rdx, [rbp+GL_H]
    call GdipGetImageHeight
    mov eax, dword ptr [rbp+GL_W]
    test eax, eax                     /* 尺寸为 0 说明读取失败 */
    若小于等于 .L读图释放位图
    mov eax, dword ptr [rbp+GL_H]
    test eax, eax
    若小于等于 .L读图释放位图
    /* 分配 RGB24 输出：w*h*3 */
    mov eax, dword ptr [rbp+GL_W]
    imul eax, dword ptr [rbp+GL_H]
    imul eax, eax, 3
    mov ecx, eax
    call xu_alloc
    test rax, rax
    若零 .L读图释放位图
    mov qword ptr [rbp+GL_RGB], rax
    /* 锁定整幅图为 32bppARGB，方便统一按 4 字节读 */
    mov dword ptr [rbp+GL_RECT+GPR_X], 0
    mov dword ptr [rbp+GL_RECT+GPR_Y], 0
    mov eax, dword ptr [rbp+GL_W]
    mov dword ptr [rbp+GL_RECT+GPR_Width], eax
    mov eax, dword ptr [rbp+GL_H]
    mov dword ptr [rbp+GL_RECT+GPR_Height], eax
    mov rcx, qword ptr [rbp+GL_BITMAP]     /* 参数 1：位图 */
    lea rdx, [rbp+GL_RECT]                 /* 参数 2：整幅矩形 */
    mov r8d, IMAGE_LOCK_READ               /* 参数 3：只读锁 */
    mov r9d, PIXFMT_32BPP_ARGB             /* 参数 4：ARGB 像素格式 */
    lea rax, [rbp+GL_DATA]                 /* 参数 5：BitmapData 输出 */
    mov qword ptr [rsp+32], rax
    call GdipBitmapLockBits
    test eax, eax
    若非零 .L读图释放像素
    /* 逐像素 ARGB → RGB（丢弃 alpha） */
    mov rbx, qword ptr [rbp+GL_DATA+BD_Scan0]     /* 像素首地址 */
    movsxd r12, dword ptr [rbp+GL_DATA+BD_Stride] /* 每行字节数 */
    mov r13, qword ptr [rbp+GL_RGB]               /* 输出写指针 */
    mov r14d, dword ptr [rbp+GL_H]                /* 行数 */
.L读图行循环:
    test r14d, r14d
    若小于等于 .L读图行完成
    mov rsi, rbx                                  /* 当前源行 */
    mov edi, dword ptr [rbp+GL_W]                 /* 列数 */
.L读图列循环:
    test edi, edi
    若小于等于 .L读图列完成
    mov eax, dword ptr [rsi]                      /* 内存里依次是 B,G,R,A */
    mov byte ptr [r13], al                        /* B */
    shr eax, 8
    mov byte ptr [r13+1], al                      /* G */
    shr eax, 8
    mov byte ptr [r13+2], al                      /* R */
    add rsi, 4                                    /* 下一像素（4 字节） */
    add r13, 3                                    /* 输出每像素 3 字节 */
    sub edi, 1
    跳转 .L读图列循环
.L读图列完成:
    add rbx, r12                                  /* 源行前进 stride（可能为负，但 GDI+ 给的是正的） */
    sub r14d, 1
    跳转 .L读图行循环
.L读图行完成:
    mov rcx, qword ptr [rbp+GL_BITMAP]
    lea rdx, [rbp+GL_DATA]
    call GdipBitmapUnlockBits                     /* 解锁 */
    mov rcx, qword ptr [rbp+GL_BITMAP]
    call GdipDisposeImage                         /* 释放位图 */
    mov qword ptr [rbp+GL_BITMAP], 0
    /* 回填输出参数 */
    mov rax, qword ptr [rbp+GL_OUTP]
    test rax, rax
    若零 .L读图无回填1
    mov rdx, qword ptr [rbp+GL_RGB]
    mov qword ptr [rax], rdx
.L读图无回填1:
    mov rax, qword ptr [rbp+GL_OUTW]
    test rax, rax
    若零 .L读图无回填2
    mov edx, dword ptr [rbp+GL_W]
    mov dword ptr [rax], edx          /* 宽 */
.L读图无回填2:
    mov rax, qword ptr [rbp+GL_OUTH]
    test rax, rax
    若零 .L读图成功
    mov edx, dword ptr [rbp+GL_H]
    mov dword ptr [rax], edx          /* 高（独立指针） */
.L读图成功:
    mov eax, 1
    jmp .L读图返回
.L读图释放像素:
    mov rcx, qword ptr [rbp+GL_RGB]
    call xu_free
    mov qword ptr [rbp+GL_RGB], 0
.L读图释放位图:
    mov rcx, qword ptr [rbp+GL_BITMAP]
    call GdipDisposeImage
    mov qword ptr [rbp+GL_BITMAP], 0
.L读图失败:
    xor eax, eax
.L读图返回:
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
