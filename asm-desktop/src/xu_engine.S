/* ============================================================================
 * xu_engine.S —— 徐某字符画渲染引擎（与 python-tk/src/xu_ascii.py 逐像素一致）
 *
 * 算法来源（SPEC 第 2 节）：
 *   1. 亮度 Rec.709：Y = 0.2126R + 0.7152G + 0.0722B，再除 255 归一化；
 *   2. 整数亮度（四舍五入）查 256 字节 lut，得到该格用哪个字符；
 *   3. 前景亮度 wantFg = min(1, luma + 0.26)，前景色保持色相缩放到该亮度；
 *   4. 背景（开启“背景颜色填充”时）由“整格平均亮度 = 墨量*前景 + (1-墨量)*背景”
 *      反解出背景亮度，再同样保持色相缩放；
 *   5. 用 4×8 alpha 蒙版在 背景色 → 前景色 之间线性插值，逐像素写 RGB。
 *
 * 为什么用 SSE 标量浮点：颜色运算本身是浮点语义，和 Python numpy / C 版完全一致，
 * 量化误差只在最后四舍五入时出现（最多 1 个色阶，肉眼不可见）。
 *
 * 本文件所有函数都在 rbp 处建栈帧，栈参数一律用 [rbp+48] 起算（第 5 个参数），
 * 这样不会被 push 数量影响，是 x64 汇编里最不容易出错的做法。
 * ==========================================================================*/
#include "xu_defs.h"
#include "xu_cn.inc"

/* ---- render_grid 的局部变量偏移（相对 rbp；rbp-8..rbp-48 是 6 个被保存的寄存器） ---- */
.equ RG_COLS,   -56                   /* 列数 */
.equ RG_ROWS,   -64                   /* 行数 */
.equ RG_CELLW,  -72                   /* 字符格宽 */
.equ RG_CELLH,  -80                   /* 字符格高 */
.equ RG_FILL,   -88                   /* 是否背景填充 */
.equ RG_ARTW,   -96                   /* 输出位图宽（cols*cellW） */
.equ RG_CW4,    -104                  /* 格宽是否等于 4（1=是，走快路径） */
.equ RG_CH8,    -112                  /* 格高是否等于 8 */
.equ RG_LUMA,   -120                  /* 当前格亮度（0~1） */
.equ RG_WANT,   -124                  /* 当前格前景目标亮度 */
.equ RG_CX,     -128                  /* 当前列 */
.equ RG_CY,     -132                  /* 当前行 */

    .text

/* ==========================================================================
 * 一、图集解码：3391 字节 blob → float 蒙版 + 墨量 + 字符顺序 + 查找表
 * int xu_atlas_init(void)：成功返回 1（重复调用直接返回 1）
 * ==========================================================================*/
函数 xu_atlas_init
    cmp dword ptr [rip+xu_g_atlas_ready], 0  /* 已经解码过就直接成功（图集是常量） */
    若非零 .L图集已就绪
    lea rsi, [rip+xu_atlas_blob]      /* rsi = 图集 blob 基址（只读数据段） */
    lea rdi, [rip+xu_g_masks]         /* rdi = float 蒙版表（运行期解码结果） */
    xor r8d, r8d                      /* r8 = 字符序号 0..94 */
.L字符循环:
    xor r9d, r9d                      /* r9 = 字符内字节下标 0..31 */
    xorpd xmm7, xmm7                  /* xmm7 = 墨量累加器，清零 */
.L蒙版循环:
    movzx eax, byte ptr [rsi]         /* 取一个蒙版字节（0~255 墨量） */
    cvtsi2ss xmm0, eax                /* 转单精度浮点 */
    divss xmm0, dword ptr [rip+xu_consts+FC_0255*4] /* 除以 255 → 0~1 覆盖度 */
    movss dword ptr [rdi], xmm0       /* 写入 float 蒙版表 */
    addss xmm7, xmm0                  /* 累加，后面求平均值当墨量 */
    add rsi, 1                        /* 源指针推进 1 字节 */
    add rdi, 4                        /* 目的指针推进 4 字节（一个 float） */
    add r9d, 1
    cmp r9d, 32                       /* 每字符 4×8 = 32 个蒙版值 */
    若小于 .L蒙版循环
    movss xmm1, xmm7                  /* 墨量 = 32 个值之和 / 32 */
    divss xmm1, dword ptr [rip+.L三十二]
    lea rax, [rip+xu_g_cov]           /* 按字符序号写入墨量数组 */
    movss dword ptr [rax+r8*4], xmm1
    add r8d, 1
    cmp r8d, XU_GLYPH_COUNT
    若小于 .L字符循环
    /* 95 字节字符顺序表：按墨量升序排好的字符本体 */
    lea rsi, [rip+xu_atlas_blob+XU_MASK_BYTES]
    lea rdi, [rip+xu_g_order]
    mov ecx, XU_GLYPH_COUNT
.L拷顺序:
    mov al, byte ptr [rsi]            /* 逐字节复制 */
    mov byte ptr [rdi], al
    add rsi, 1
    add rdi, 1
    sub ecx, 1
    若非零 .L拷顺序
    mov byte ptr [rdi], 0             /* 补结尾 0，方便当字符串调试 */
    /* 256 字节亮度查找表：下标 = 整数亮度，值 = 字符序号 */
    lea rsi, [rip+xu_atlas_blob+XU_LUT_OFFSET]
    lea rdi, [rip+xu_g_lut]
    mov ecx, 256
.L拷查找表:
    mov al, byte ptr [rsi]
    mov byte ptr [rdi], al
    add rsi, 1
    add rdi, 1
    sub ecx, 1
    若非零 .L拷查找表
    mov dword ptr [rip+xu_g_atlas_ready], 1 /* 标记已解码，后续零开销 */
    mov eax, 1
    ret
.L图集已就绪:
    mov eax, 1
    ret
结束函数

    .section .rdata,"dr"
    .p2align 4
.L三十二:
    .float 32.0                       /* 一个字符格的蒙版值个数 */
    .text

/* ==========================================================================
 * 二、行数换算
 * int xu_engine_row_count(int srcW, int srcH, int cols, int cellW, int cellH)
 *   rows = round(cols * srcH * cellW / (srcW * cellH))，至少 1 行
 * ==========================================================================*/
函数 xu_engine_row_count
    test ecx, ecx                     /* 源宽 <= 0 非法 */
    若小于等于 .L行数零
    test edx, edx                     /* 源高 <= 0 非法 */
    若小于等于 .L行数零
    test r8d, r8d                     /* 列数 <= 0 非法 */
    若小于等于 .L行数零
    test r9d, r9d                     /* 格宽至少 1，避免除零 */
    若非零 .L格宽有效
    mov r9d, 1
.L格宽有效:
    mov eax, dword ptr [rsp+40]       /* 无栈帧：入口 rsp=返回地址，第 5 个参数在 rsp+40 */
    test eax, eax                     /* 格高至少 1 */
    若非零 .L格高有效
    mov eax, 1
.L格高有效:
    cvtsi2ss xmm0, r8d                /* cols */
    cvtsi2ss xmm1, edx                /* srcH */
    mulss xmm0, xmm1
    cvtsi2ss xmm1, r9d                /* cellW */
    mulss xmm0, xmm1                  /* 分子 = cols*srcH*cellW */
    cvtsi2ss xmm1, ecx                /* srcW */
    cvtsi2ss xmm2, eax                /* cellH */
    mulss xmm1, xmm2                  /* 分母 = srcW*cellH */
    divss xmm0, xmm1                  /* 比例 */
    addss xmm0, dword ptr [rip+xu_consts+FC_05*4] /* +0.5 四舍五入 */
    cvttss2si eax, xmm0
    cmp eax, 1                        /* 至少 1 行 */
    若大于等于 .L行数返回
    mov eax, 1
.L行数返回:
    ret
.L行数零:
    xor eax, eax                      /* 参数非法返回 0，调用方显示“无图像” */
    ret
结束函数

/* ==========================================================================
 * 三、颜色缩放（内部）：保持色相把颜色缩放到目标亮度
 * void xu_scale_color(float r,xmm1 g,xmm2 b,xmm3 yTarget, float* out)
 * 输入输出都是 0~255 的浮点；结果写 out[0..2]
 * ==========================================================================*/
私有函数 xu_scale_color
    movss xmm4, xmm0                  /* r * 0.2126 */
    mulss xmm4, dword ptr [rip+xu_consts+FC_WR*4]
    movss xmm5, xmm1                  /* g * 0.7152 */
    mulss xmm5, dword ptr [rip+xu_consts+FC_WG*4]
    addss xmm4, xmm5
    movss xmm5, xmm2                  /* b * 0.0722 */
    mulss xmm5, dword ptr [rip+xu_consts+FC_WB*4]
    addss xmm4, xmm5
    divss xmm4, dword ptr [rip+xu_consts+FC_0255*4] /* y = 亮度(0~1) */
    comiss xmm4, dword ptr [rip+xu_consts+FC_1E6*4] /* 近黑无法缩放 */
    若无进位 .L非黑
    xorps xmm7, xmm7                  /* 直接输出黑色（与原版一致） */
    movss dword ptr [rcx+0], xmm7
    movss dword ptr [rcx+4], xmm7
    movss dword ptr [rcx+8], xmm7
    ret
.L非黑:
    movss xmm6, xmm3                  /* k = yTarget / y */
    divss xmm6, xmm4
    mulss xmm0, xmm6                  /* 三通道同乘，色相不变 */
    mulss xmm1, xmm6
    mulss xmm2, xmm6
    movss xmm5, xmm0                  /* peak = max(r',g',b') */
    maxss xmm5, xmm1
    maxss xmm5, xmm2
    comiss xmm5, dword ptr [rip+xu_consts+FC_0255*4] /* 超过 255 说明过曝 */
    若无进位 .L不必压回
    movss xmm6, dword ptr [rip+xu_consts+FC_0255*4]
    divss xmm6, xmm5                  /* kk = 255/peak，等比压回 */
    mulss xmm0, xmm6
    mulss xmm1, xmm6
    mulss xmm2, xmm6
.L不必压回:
    xorps xmm7, xmm7                  /* 裁剪到 0~255 */
    maxss xmm0, xmm7
    maxss xmm1, xmm7
    maxss xmm2, xmm7
    movss xmm7, dword ptr [rip+xu_consts+FC_0255*4]
    minss xmm0, xmm7
    minss xmm1, xmm7
    minss xmm2, xmm7
    movss dword ptr [rcx+0], xmm0     /* 写回结果 */
    movss dword ptr [rcx+4], xmm1
    movss dword ptr [rcx+8], xmm2
    ret
结束函数

/* ==========================================================================
 * 四、网格渲染（全程序最热的函数，每帧都跑一遍）
 * void xu_engine_render_grid(const unsigned char* grid, int cols, int rows,
 *                            int cellW, int cellH, int fill, unsigned char* out)
 * 参数：rcx=grid, rdx=cols, r8=rows, r9=cellW, [rbp+48]=cellH,
 *       [rbp+56]=fill, [rbp+64]=out
 * ==========================================================================*/
函数 xu_engine_render_grid
    push rbp
    mov rbp, rsp                      /* 建立栈帧，栈参数从 rbp+16 开始 */
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14                          /* 6 个 push = 48 字节，栈保持 16 字节对齐 */
    sub rsp, 176                      /* 局部变量区（16 的倍数，对齐不变） */
    test rcx, rcx                     /* 网格空指针直接返回 */
    若零 .L渲染返回
    test edx, edx
    若小于等于 .L渲染返回
    test r8d, r8d
    若小于等于 .L渲染返回
    test r9d, r9d
    若小于等于 .L渲染返回
    mov rbx, rcx                      /* rbx = grid 基址 */
    mov dword ptr [rbp+RG_COLS], edx  /* 存列数 */
    mov dword ptr [rbp+RG_ROWS], r8d  /* 存行数 */
    mov dword ptr [rbp+RG_CELLW], r9d /* 存格宽 */
    mov eax, dword ptr [rbp+48]       /* 第 5 个参数：格高 */
    mov dword ptr [rbp+RG_CELLH], eax
    mov eax, dword ptr [rbp+56]       /* 第 6 个参数：是否填充背景 */
    mov dword ptr [rbp+RG_FILL], eax
    mov r12, qword ptr [rbp+64]       /* 第 7 个参数：输出缓冲 */
    test r12, r12
    若零 .L渲染返回
    /* artW = cols * cellW */
    mov eax, edx
    imul eax, dword ptr [rbp+RG_CELLW]
    mov dword ptr [rbp+RG_ARTW], eax
    /* 记录是否默认 4×8（快路径判断用） */
    mov dword ptr [rbp+RG_CW4], 0
    cmp dword ptr [rbp+RG_CELLW], 4
    若不等 .L格宽非四
    mov dword ptr [rbp+RG_CW4], 1
.L格宽非四:
    mov dword ptr [rbp+RG_CH8], 0
    cmp dword ptr [rbp+RG_CELLH], 8
    若不等 .L格高非八
    mov dword ptr [rbp+RG_CH8], 1
.L格高非八:
    mov dword ptr [rbp+RG_CY], 0      /* 从第 0 行字符开始 */
.L行循环:
    mov eax, dword ptr [rbp+RG_CY]
    cmp eax, dword ptr [rbp+RG_ROWS]
    若大于等于 .L渲染返回
    mov dword ptr [rbp+RG_CX], 0      /* 每行从第 0 列开始 */
.L列循环:
    mov eax, dword ptr [rbp+RG_CX]
    cmp eax, dword ptr [rbp+RG_COLS]
    若大于等于 .L行末
    /* ---- 取该格对应的源像素（网格一格一像素） ---- */
    mov eax, dword ptr [rbp+RG_CY]
    imul eax, dword ptr [rbp+RG_COLS]
    add eax, dword ptr [rbp+RG_CX]
    imul eax, eax, 3                  /* 每像素 3 字节 */
    lea rsi, [rbx+rax]                /* rsi 指向该格 RGB 源 */
    movzx r8d, byte ptr [rsi]         /* r（0~255） */
    movzx r9d, byte ptr [rsi+1]       /* g */
    movzx r10d, byte ptr [rsi+2]      /* b */
    cvtsi2ss xmm0, r8d                /* 转浮点参与运算 */
    cvtsi2ss xmm1, r9d
    cvtsi2ss xmm2, r10d
    /* 亮度（0~255 版本先算出来，顺便给查找表用） */
    movss xmm3, xmm0
    mulss xmm3, dword ptr [rip+xu_consts+FC_WR*4]
    movss xmm4, xmm1
    mulss xmm4, dword ptr [rip+xu_consts+FC_WG*4]
    addss xmm3, xmm4
    movss xmm4, xmm2
    mulss xmm4, dword ptr [rip+xu_consts+FC_WB*4]
    addss xmm3, xmm4                  /* xmm3 = 亮度（0~255） */
    movss xmm4, xmm3                  /* 备份给查找表 */
    divss xmm3, dword ptr [rip+xu_consts+FC_0255*4] /* xmm3 = luma（0~1） */
    movss dword ptr [rbp+RG_LUMA], xmm3
    addss xmm4, dword ptr [rip+xu_consts+FC_05*4]   /* +0.5 四舍五入 */
    cvttss2si r11d, xmm4              /* 整数亮度 */
    cmp r11d, 0
    若大于等于 .L亮度非负
    xor r11d, r11d
.L亮度非负:
    cmp r11d, 255
    若小于等于 .L亮度未超
    mov r11d, 255
.L亮度未超:
    lea rax, [rip+xu_g_lut]           /* 查表得字符序号 */
    movzx r13d, byte ptr [rax+r11]
    cmp r13d, XU_GLYPH_COUNT          /* 防御：图集若损坏，序号别越界 */
    若小于 .L序号有效
    xor r13d, r13d
.L序号有效:
    /* ---- 前景色：wantFg = min(1, luma + 0.26) ---- */
    movss xmm3, dword ptr [rbp+RG_LUMA]
    addss xmm3, dword ptr [rip+xu_consts+FC_026*4]
    minss xmm3, dword ptr [rip+xu_consts+FC_1*4]
    movss dword ptr [rbp+RG_WANT], xmm3
    lea rcx, [rbp-160]                /* 前景色结果放在 rbp-160（3 个 float） */
    call xu_scale_color               /* 参数：xmm0/1/2 = r/g/b，xmm3 = 目标亮度 */
    movss xmm8, dword ptr [rbp-160]   /* fgR：放到 xmm8~xmm10，像素循环里直接用 */
    movss xmm9, dword ptr [rbp-156]   /* fgG */
    movss xmm10, dword ptr [rbp-152]  /* fgB */
    /* ---- 背景色 ---- */
    xorps xmm11, xmm11                /* 默认纯黑背景 */
    xorps xmm12, xmm12
    xorps xmm13, xmm13
    cmp dword ptr [rbp+RG_FILL], 0     /* 没勾选“背景颜色填充”就保持黑色 */
    若相等 .L背景算完
    lea rax, [rip+xu_g_cov]           /* 该字符的墨量 */
    movss xmm6, dword ptr [rax+r13*4]
    movss xmm7, dword ptr [rip+xu_consts+FC_1*4]
    subss xmm7, xmm6                  /* 1 - cov */
    maxss xmm7, dword ptr [rip+xu_consts+FC_1E6*4] /* 分母下限 1e-6 */
    movss xmm5, dword ptr [rbp+RG_WANT]
    mulss xmm5, xmm6                  /* cov * wantFg */
    movss xmm4, dword ptr [rbp+RG_LUMA]
    subss xmm4, xmm5                  /* luma - cov*wantFg */
    divss xmm4, xmm7                  /* 反解背景亮度 bgY */
    maxss xmm4, dword ptr [rip+xu_consts+FC_0*4]   /* 裁剪到 0~1 */
    minss xmm4, dword ptr [rip+xu_consts+FC_1*4]
    /* 重新取原始 RGB（xu_scale_color 破坏了 xmm0~2） */
    movzx r8d, byte ptr [rsi]
    movzx r9d, byte ptr [rsi+1]
    movzx r10d, byte ptr [rsi+2]
    cvtsi2ss xmm0, r8d
    cvtsi2ss xmm1, r9d
    cvtsi2ss xmm2, r10d
    movss xmm3, xmm4                  /* 目标亮度 = bgY */
    lea rcx, [rbp-144]                /* 背景色结果放在 rbp-144 */
    call xu_scale_color
    movss xmm11, dword ptr [rbp-144]  /* bgR */
    movss xmm12, dword ptr [rbp-140]  /* bgG */
    movss xmm13, dword ptr [rbp-136]  /* bgB */
.L背景算完:
    /* ---- 逐像素用蒙版插值，写出该字符格 ---- */
    movss xmm14, dword ptr [rip+xu_consts+FC_05*4]  /* 0.5，四舍五入用 */
    movss xmm15, dword ptr [rip+xu_consts+FC_0255*4] /* 255，裁剪用 */
    /* maskbase = masks + gi*32 个 float（= gi*128 字节） */
    mov eax, r13d
    shl eax, 7                        /* gi*128 = gi*32*4 */
    lea r13, [rip+xu_g_masks]
    add r13, rax                      /* r13 = 该字符的蒙版首地址 */
    /* py0 = cy * cellH */
    mov eax, dword ptr [rbp+RG_CY]
    imul eax, dword ptr [rbp+RG_CELLH]
    mov r14d, eax                     /* r14 = 该字符格的第一行像素 */
    xor r8d, r8d                      /* r8 = 格内行号 y */
.L格行循环:
    cmp r8d, dword ptr [rbp+RG_CELLH]
    若大于等于 .L格行结束
    /* 蒙版行号 my = (cellH==8) ? y : y*8/cellH */
    mov r9d, r8d
    cmp dword ptr [rbp+RG_CH8], 0
    若非零 .L蒙版行得到
    mov eax, r8d
    shl eax, 3                        /* y*8 */
    xor edx, edx
    div dword ptr [rbp+RG_CELLH]
    mov r9d, eax
.L蒙版行得到:
    cmp r9d, 8                        /* 蒙版只有 8 行，越界就夹住 */
    若小于 .L蒙版行有效
    mov r9d, 7
.L蒙版行有效:
    mov eax, r9d
    shl eax, 4                        /* 每行 4 个 float = 16 字节 */
    lea rsi, [r13+rax]                /* rsi = 该行蒙版首地址 */
    /* 输出行地址 = out + ((py0+y)*artW + cx*cellW)*3 */
    lea eax, [r14+r8]                 /* py = py0 + y */
    imul eax, dword ptr [rbp+RG_ARTW]
    mov ecx, dword ptr [rbp+RG_CX]
    imul ecx, dword ptr [rbp+RG_CELLW]
    add eax, ecx
    imul eax, eax, 3
    lea rdi, [r12+rax]                /* rdi = 该行像素写指针 */
    xor r10d, r10d                    /* r10 = 格内列号 x */
.L格列循环:
    cmp r10d, dword ptr [rbp+RG_CELLW]
    若大于等于 .L格列结束
    /* 蒙版列号 mx = (cellW==4) ? x : x*4/cellW */
    mov r9d, r10d
    cmp dword ptr [rbp+RG_CW4], 0
    若非零 .L蒙版列得到
    mov eax, r10d
    shl eax, 2                        /* x*4 */
    xor edx, edx
    div dword ptr [rbp+RG_CELLW]
    mov r9d, eax
.L蒙版列得到:
    cmp r9d, 4                        /* 蒙版只有 4 列 */
    若小于 .L蒙版列有效
    mov r9d, 3
.L蒙版列有效:
    movss xmm0, dword ptr [rsi+r9*4]  /* a = 该点的 alpha（0~1） */
    /* R 通道：bgR + (fgR-bgR)*a */
    movss xmm1, xmm8
    subss xmm1, xmm11
    mulss xmm1, xmm0
    addss xmm1, xmm11
    addss xmm1, xmm14                 /* +0.5 四舍五入 */
    cvttss2si eax, xmm1
    cmp eax, 255                      /* 裁剪到 0~255 */
    若小于等于 .L红未超
    mov eax, 255
.L红未超:
    mov byte ptr [rdi], al
    /* G 通道 */
    movss xmm1, xmm9
    subss xmm1, xmm12
    mulss xmm1, xmm0
    addss xmm1, xmm12
    addss xmm1, xmm14
    cvttss2si eax, xmm1
    cmp eax, 255
    若小于等于 .L绿未超
    mov eax, 255
.L绿未超:
    mov byte ptr [rdi+1], al
    /* B 通道 */
    movss xmm1, xmm10
    subss xmm1, xmm13
    mulss xmm1, xmm0
    addss xmm1, xmm13
    addss xmm1, xmm14
    cvttss2si eax, xmm1
    cmp eax, 255
    若小于等于 .L蓝未超
    mov eax, 255
.L蓝未超:
    mov byte ptr [rdi+2], al
    add rdi, 3                        /* 下一个像素 */
    add r10d, 1
    跳转 .L格列循环
.L格列结束:
    add r8d, 1                        /* 下一行 */
    跳转 .L格行循环
.L格行结束:
    add dword ptr [rbp+RG_CX], 1      /* 下一格 */
    跳转 .L列循环
.L行末:
    add dword ptr [rbp+RG_CY], 1
    跳转 .L行循环
.L渲染返回:
    add rsp, 176                      /* 还原栈与寄存器 */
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
 * 五、一维重采样（三角滤波，等价于 Pillow 的 BILINEAR + 缩放支撑域）
 *
 * void xu_engine_resample(const unsigned char* src, long srcStep, int srcN,
 *                         unsigned char* dst, long dstStep, int dstN,
 *                         int count, long srcAdv, long dstAdv)
 * 参数：rcx=src, rdx=srcStep, r8d=srcN, r9=dst,
 *       [rbp+48]=dstStep, [rbp+56]=dstN, [rbp+64]=count,
 *       [rbp+72]=srcAdv, [rbp+80]=dstAdv
 *
 * 一次调用处理 count 条“线”：每条线从 src 起按 srcStep 取 srcN 个点，
 * 滤波成 dstN 个点写到 dst，然后 src/dst 各前进一个 advance。
 * 水平趟：srcStep=3、srcAdv=sw*3；垂直趟：srcStep=dw*3、srcAdv=3。
 * ==========================================================================*/
.equ RS_SRCN,   -56                   /* 源长度 */
.equ RS_DSTN,   -64                   /* 目标长度 */
.equ RS_CNT,    -72                   /* 线数 */
.equ RS_SADV,   -80                   /* 源线步进 */
.equ RS_DADV,   -88                   /* 目标线步进 */
.equ RS_SSTEP,  -96                   /* 源点步进 */
.equ RS_DSTEP,  -104                  /* 目标点步进 */
.equ RS_SCALE,  -112                  /* 缩放比（double） */
.equ RS_SUPP,   -120                  /* 滤波支撑（double） */
.equ RS_SS,     -128                  /* 1/支撑（double） */
.equ RS_CENTER, -136                  /* 目标点中心（double） */
.equ RS_Y,      -144                  /* 当前线号 */
.equ RS_X,      -148                  /* 当前目标点 */
.equ RS_XMIN,   -152                  /* 采样起点 */
.equ RS_XMAX,   -156                  /* 采样终点（不含） */
.equ RS_I,      -160                  /* 采样下标 */

函数 xu_engine_resample
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 176
    test rcx, rcx                     /* 参数校验 */
    若零 .L重采样返回
    test r9, r9
    若零 .L重采样返回
    test r8d, r8d
    若小于等于 .L重采样返回
    cmp dword ptr [rbp+56], 0         /* dstN */
    若小于等于 .L重采样返回
    cmp dword ptr [rbp+64], 0         /* count */
    若小于等于 .L重采样返回
    mov rbx, rcx                      /* rbx = 当前源线基址 */
    mov r12, r9                       /* r12 = 当前目标线基址 */
    movsxd rax, r8d
    mov qword ptr [rbp+RS_SRCN], rax
    movsxd rax, dword ptr [rbp+56]
    mov qword ptr [rbp+RS_DSTN], rax
    movsxd rax, dword ptr [rbp+64]
    mov qword ptr [rbp+RS_CNT], rax
    movsxd rax, dword ptr [rbp+72]     /* 调用方用 dword 传参，读的时候要符号扩展 */
    mov qword ptr [rbp+RS_SADV], rax
    movsxd rax, dword ptr [rbp+80]
    mov qword ptr [rbp+RS_DADV], rax
    mov qword ptr [rbp+RS_SSTEP], rdx
    movsxd rax, dword ptr [rbp+48]
    mov qword ptr [rbp+RS_DSTEP], rax
    /* 缩放比 scale = srcN / dstN */
    cvtsi2sd xmm0, qword ptr [rbp+RS_SRCN]
    cvtsi2sd xmm1, qword ptr [rbp+RS_DSTN]
    divsd xmm0, xmm1
    movsd qword ptr [rbp+RS_SCALE], xmm0
    /* 滤波支撑 = max(1, scale)（下采样时放大支撑域，这就是抗锯齿的关键） */
    maxsd xmm0, qword ptr [rip+.L一之双]
    movsd qword ptr [rbp+RS_SUPP], xmm0
    movsd xmm1, qword ptr [rip+.L一之双]
    divsd xmm1, xmm0                  /* ss = 1/支撑 */
    movsd qword ptr [rbp+RS_SS], xmm1
    mov dword ptr [rbp+RS_Y], 0       /* 从第 0 条线开始 */
.L线循环:
    mov eax, dword ptr [rbp+RS_Y]
    movsxd rax, eax
    cmp rax, qword ptr [rbp+RS_CNT]
    若大于等于 .L重采样返回
    mov dword ptr [rbp+RS_X], 0       /* 每条线从第 0 个目标点开始 */
.L点循环:
    mov eax, dword ptr [rbp+RS_X]
    movsxd rax, eax
    cmp rax, qword ptr [rbp+RS_DSTN]
    若大于等于 .L线末
    /* 目标点中心 center = (x+0.5) * scale */
    cvtsi2sd xmm0, dword ptr [rbp+RS_X]
    addsd xmm0, qword ptr [rip+.L半之双]
    mulsd xmm0, qword ptr [rbp+RS_SCALE]
    movsd qword ptr [rbp+RS_CENTER], xmm0
    /* xmin = (int)(center - 支撑 + 0.5)，裁剪到 [0, srcN) */
    movapd xmm1, xmm0
    subsd xmm1, qword ptr [rbp+RS_SUPP]
    addsd xmm1, qword ptr [rip+.L半之双]
    cvttsd2si eax, xmm1
    test eax, eax
    若大于等于 .L起点非负
    xor eax, eax
.L起点非负:
    movsxd rdx, dword ptr [rbp+RS_SRCN]
    cmp rax, rdx
    若小于 .L起点有效
    lea rax, [rdx-1]
.L起点有效:
    mov dword ptr [rbp+RS_XMIN], eax
    /* xmax = (int)(center + 支撑 + 0.5)，裁剪到 [0, srcN] */
    movsd xmm1, qword ptr [rbp+RS_CENTER]
    addsd xmm1, qword ptr [rbp+RS_SUPP]
    addsd xmm1, qword ptr [rip+.L半之双]
    cvttsd2si eax, xmm1
    cmp eax, 0
    若大于等于 .L终点非负
    xor eax, eax
.L终点非负:
    movsxd rdx, dword ptr [rbp+RS_SRCN]
    cmp rax, rdx
    若小于等于 .L终点有效
    mov rax, rdx
.L终点有效:
    mov dword ptr [rbp+RS_XMAX], eax
    /* 极端浮点误差导致没采到点：退化成最近邻一个点 */
    cmp eax, dword ptr [rbp+RS_XMIN]
    若大于 .L采样区间有效
    cvttsd2si eax, qword ptr [rbp+RS_CENTER]
    movsxd rdx, dword ptr [rbp+RS_SRCN]
    cmp rax, rdx
    若小于 .L最近邻有效
    lea rax, [rdx-1]
.L最近邻有效:
    mov dword ptr [rbp+RS_XMIN], eax
    add eax, 1
    mov dword ptr [rbp+RS_XMAX], eax
.L采样区间有效:
    /* 累加三个通道：xmm8=r xmm9=g xmm10=b，xmm11=权重和 */
    xorps xmm8, xmm8
    xorps xmm9, xmm9
    xorps xmm10, xmm10
    xorps xmm11, xmm11
    mov eax, dword ptr [rbp+RS_XMIN]
    mov dword ptr [rbp+RS_I], eax     /* i = xmin */
.L采样循环:
    mov eax, dword ptr [rbp+RS_I]
    cmp eax, dword ptr [rbp+RS_XMAX]
    若大于等于 .L采样结束
    /* d = i - center + 0.5；t = |d*ss| */
    cvtsi2sd xmm2, eax
    subsd xmm2, qword ptr [rbp+RS_CENTER]
    addsd xmm2, qword ptr [rip+.L半之双]
    mulsd xmm2, qword ptr [rbp+RS_SS]
    andpd xmm2, xmmword ptr [rip+.L绝对值掩码]  /* fabs：抹掉符号位 */
    /* w = (t<1) ? 1-t : 0（三角核） */
    movsd xmm3, qword ptr [rip+.L一之双]
    subsd xmm3, xmm2                  /* 1 - t */
    comisd xmm2, qword ptr [rip+.L一之双]
    若进位 .L权重有效
    xorpd xmm3, xmm3                  /* t>=1 → 权重 0 */
.L权重有效:
    cvtsd2ss xmm4, xmm3               /* 权重转单精度 */
    /* 源像素地址 = src + i*srcStep */
    movsxd rax, dword ptr [rbp+RS_I]
    imul rax, qword ptr [rbp+RS_SSTEP]
    lea rsi, [rbx+rax]
    movzx eax, byte ptr [rsi]         /* R */
    cvtsi2ss xmm5, eax
    mulss xmm5, xmm4
    addss xmm8, xmm5
    movzx eax, byte ptr [rsi+1]       /* G */
    cvtsi2ss xmm5, eax
    mulss xmm5, xmm4
    addss xmm9, xmm5
    movzx eax, byte ptr [rsi+2]       /* B */
    cvtsi2ss xmm5, eax
    mulss xmm5, xmm4
    addss xmm10, xmm5
    addss xmm11, xmm4                 /* 权重累加，用于归一化 */
    add dword ptr [rbp+RS_I], 1
    跳转 .L采样循环
.L采样结束:
    /* 归一化：权重和为 0 时（理论上不会）退化成平均分 */
    comiss xmm11, dword ptr [rip+xu_consts+FC_1E6*4]
    若无进位 .L权重和有效              /* 权重和 >= 1e-6 才是正常情况 */
    mov eax, dword ptr [rbp+RS_XMAX]
    sub eax, dword ptr [rbp+RS_XMIN]
    cvtsi2ss xmm11, eax
.L权重和有效:
    divss xmm8, xmm11                 /* 三个通道各自除以权重和 */
    divss xmm9, xmm11
    divss xmm10, xmm11
    /* 四舍五入 + 裁剪到 0~255，写到目标点 */
    addss xmm8, dword ptr [rip+xu_consts+FC_05*4]
    addss xmm9, dword ptr [rip+xu_consts+FC_05*4]
    addss xmm10, dword ptr [rip+xu_consts+FC_05*4]
    cvttss2si eax, xmm8
    cmp eax, 255
    若小于等于 .L红裁剪完
    mov eax, 255
.L红裁剪完:
    test eax, eax
    若大于等于 .L红下限
    xor eax, eax
.L红下限:
    movsxd rcx, dword ptr [rbp+RS_X]
    imul rcx, qword ptr [rbp+RS_DSTEP]
    mov byte ptr [r12+rcx], al
    cvttss2si eax, xmm9
    cmp eax, 255
    若小于等于 .L绿裁剪完
    mov eax, 255
.L绿裁剪完:
    test eax, eax
    若大于等于 .L绿下限
    xor eax, eax
.L绿下限:
    mov byte ptr [r12+rcx+1], al
    cvttss2si eax, xmm10
    cmp eax, 255
    若小于等于 .L蓝裁剪完
    mov eax, 255
.L蓝裁剪完:
    test eax, eax
    若大于等于 .L蓝下限
    xor eax, eax
.L蓝下限:
    mov byte ptr [r12+rcx+2], al
    add dword ptr [rbp+RS_X], 1
    跳转 .L点循环
.L线末:
    mov rax, qword ptr [rbp+RS_SADV]
    add rbx, rax                      /* 源线前进 */
    mov rax, qword ptr [rbp+RS_DADV]
    add r12, rax                      /* 目标线前进 */
    add dword ptr [rbp+RS_Y], 1
    跳转 .L线循环
.L重采样返回:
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

    .section .rdata,"dr"
    .p2align 4
.L一之双:
    .double 1.0                       /* 双精度 1.0 */
.L半之双:
    .double 0.5                       /* 双精度 0.5 */
    .p2align 4
.L绝对值掩码:
    .quad 0x7FFFFFFFFFFFFFFF           /* 抹掉 double 的符号位 → fabs */
    .quad 0x7FFFFFFFFFFFFFFF
    .text

/* ==========================================================================
 * 六、整帧 → 字符画（静态图片路径：先缩到网格，再复用网格渲染）
 * int xu_engine_render_frame(const unsigned char* frame, int fw, int fh,
 *                            int cols, int cellW, int cellH, int fill,
 *                            unsigned char** outPtr, int* outW, int* outH)
 * 参数：rcx=frame, edx=fw, r8d=fh, r9d=cols,
 *       [rbp+48]=cellW, [rbp+56]=cellH, [rbp+64]=fill,
 *       [rbp+72]=outPtr, [rbp+80]=outW, [rbp+88]=outH
 * 成功返回 1，失败返回 0（不分配任何内存时也返回 0）
 * ==========================================================================*/
.equ RF_FW,     -56
.equ RF_FH,     -64
.equ RF_COLS,   -72
.equ RF_ROWS,   -80
.equ RF_CELLW,  -88
.equ RF_CELLH,  -96
.equ RF_FILL,   -104
.equ RF_GRID,   -112                  /* 缩放后的网格缓冲 */
.equ RF_ART,    -120                  /* 字符画缓冲 */
.equ RF_OUTP,   -128
.equ RF_OUTW,   -136
.equ RF_OUTH,   -144
.equ RF_TMP,    -152                  /* 水平趟的临时缓冲 */

函数 xu_engine_render_frame
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 176
    mov qword ptr [rbp+RF_TMP], 0     /* 临时缓冲指针先清零，失败路径才能安全释放 */
    /* 先把输出参数清零，失败时调用方不会拿到野指针 */
    mov rax, qword ptr [rbp+72]
    test rax, rax
    若零 .L帧无出参1
    mov qword ptr [rax], 0
.L帧无出参1:
    mov rax, qword ptr [rbp+80]
    test rax, rax
    若零 .L帧无出参2
    mov dword ptr [rax], 0
.L帧无出参2:
    mov rax, qword ptr [rbp+88]
    test rax, rax
    若零 .L帧无出参3
    mov dword ptr [rax], 0
.L帧无出参3:
    test rcx, rcx                     /* 空帧视为失败 */
    若零 .L帧失败
    test edx, edx
    若小于等于 .L帧失败
    test r8d, r8d
    若小于等于 .L帧失败
    mov rbx, rcx                      /* rbx = 帧数据 */
    movsxd rax, edx
    mov qword ptr [rbp+RF_FW], rax
    movsxd rax, r8d
    mov qword ptr [rbp+RF_FH], rax
    /* 列数钳到 10~800 */
    mov eax, r9d
    cmp eax, XU_MIN_COLUMNS
    若大于等于 .L列数下限过
    mov eax, XU_MIN_COLUMNS
.L列数下限过:
    cmp eax, XU_MAX_COLUMNS
    若小于等于 .L列数上限过
    mov eax, XU_MAX_COLUMNS
.L列数上限过:
    mov dword ptr [rbp+RF_COLS], eax
    /* 字符格尺寸兜底 */
    mov eax, dword ptr [rbp+48]
    test eax, eax
    若非零 .L格宽兜底过
    mov eax, XU_CELL_W
.L格宽兜底过:
    mov dword ptr [rbp+RF_CELLW], eax
    mov eax, dword ptr [rbp+56]
    test eax, eax
    若非零 .L格高兜底过
    mov eax, XU_CELL_H
.L格高兜底过:
    mov dword ptr [rbp+RF_CELLH], eax
    mov eax, dword ptr [rbp+64]
    mov dword ptr [rbp+RF_FILL], eax
    /* rows = 行数换算(fw, fh, cols, cellW, cellH) */
    mov ecx, dword ptr [rbp+RF_FW]
    mov edx, dword ptr [rbp+RF_FH]
    mov r8d, dword ptr [rbp+RF_COLS]
    mov r9d, dword ptr [rbp+RF_CELLW]
    mov eax, dword ptr [rbp+RF_CELLH]
    mov dword ptr [rsp+32], eax       /* 第 5 个参数经栈传递，预留影子空间后放在 rsp+32 */
    call xu_engine_row_count
    test eax, eax
    若小于等于 .L帧失败
    mov dword ptr [rbp+RF_ROWS], eax
    /* 分配网格缓冲 cols*rows*3 */
    mov eax, dword ptr [rbp+RF_COLS]
    imul eax, dword ptr [rbp+RF_ROWS]
    imul eax, eax, 3
    mov ecx, eax
    call xu_alloc
    test rax, rax
    若零 .L帧失败
    mov qword ptr [rbp+RF_GRID], rax
    /* 水平趟需要一块 cols × 源高 的临时缓冲（下采样中间结果，不能直接用网格缓冲，
     * 否则源高 > 行数时会写越界） */
    mov eax, dword ptr [rbp+RF_COLS]
    imul eax, dword ptr [rbp+RF_FH]
    imul eax, eax, 3
    mov ecx, eax
    call xu_alloc
    test rax, rax
    若零 .L帧释放网格
    mov qword ptr [rbp+RF_TMP], rax
    /* 三角滤波缩放到 cols×rows：第一趟 宽→cols，写进临时缓冲 */
    mov rcx, rbx                      /* 源 */
    mov edx, 3                        /* 源点步进 3 字节 */
    mov r8d, dword ptr [rbp+RF_FW]    /* 源宽 */
    mov r9, rax                       /* 目标：临时缓冲 */
    mov dword ptr [rsp+32], 3         /* dstStep = 3 */
    mov eax, dword ptr [rbp+RF_COLS]
    mov dword ptr [rsp+40], eax       /* dstN = cols */
    mov eax, dword ptr [rbp+RF_FH]
    mov dword ptr [rsp+48], eax       /* count = 源高（逐行） */
    mov eax, dword ptr [rbp+RF_FW]
    imul eax, eax, 3
    mov dword ptr [rsp+56], eax       /* srcAdv = fw*3 */
    mov eax, dword ptr [rbp+RF_COLS]
    imul eax, eax, 3
    mov dword ptr [rsp+64], eax       /* dstAdv = cols*3 */
    call xu_engine_resample           /* 水平趟 */
    /* 第二趟：高度 源高→rows，从临时缓冲缩到网格缓冲 */
    mov rcx, qword ptr [rbp+RF_TMP]
    mov eax, dword ptr [rbp+RF_COLS]
    imul eax, eax, 3
    movsxd rdx, eax                   /* 源点步进 = 一行字节数 */
    mov r8d, dword ptr [rbp+RF_FH]    /* 源高 */
    mov r9, qword ptr [rbp+RF_GRID]   /* 目标：网格缓冲 */
    mov dword ptr [rsp+32], eax       /* dstStep = 一行字节数 */
    mov eax, dword ptr [rbp+RF_ROWS]
    mov dword ptr [rsp+40], eax       /* dstN = rows */
    mov eax, dword ptr [rbp+RF_COLS]
    mov dword ptr [rsp+48], eax       /* count = cols（逐列） */
    mov dword ptr [rsp+56], 3         /* srcAdv = 3（下一列） */
    mov dword ptr [rsp+64], 3         /* dstAdv = 3 */
    call xu_engine_resample
    /* 临时缓冲用完即释放（逐帧流式处理，不能积累内存） */
    mov rcx, qword ptr [rbp+RF_TMP]
    call xu_free
    mov qword ptr [rbp+RF_TMP], 0
    /* 分配字符画缓冲 artW*artH*3 */
    mov eax, dword ptr [rbp+RF_COLS]
    imul eax, dword ptr [rbp+RF_CELLW]
    mov r12d, eax                     /* artW */
    mov eax, dword ptr [rbp+RF_ROWS]
    imul eax, dword ptr [rbp+RF_CELLH]
    mov r13d, eax                     /* artH */
    mov eax, r12d
    imul eax, r13d
    imul eax, eax, 3
    mov ecx, eax
    call xu_alloc
    test rax, rax
    若零 .L帧释放网格
    mov qword ptr [rbp+RF_ART], rax
    /* 渲染网格 */
    mov rcx, qword ptr [rbp+RF_GRID]
    mov edx, dword ptr [rbp+RF_COLS]
    mov r8d, dword ptr [rbp+RF_ROWS]
    mov r9d, dword ptr [rbp+RF_CELLW]
    mov eax, dword ptr [rbp+RF_CELLH]
    mov dword ptr [rsp+32], eax       /* 第 5 个参数：cellH */
    mov eax, dword ptr [rbp+RF_FILL]
    mov dword ptr [rsp+40], eax       /* 第 6 个参数：fill */
    mov rax, qword ptr [rbp+RF_ART]
    mov qword ptr [rsp+48], rax       /* 第 7 个参数：out */
    call xu_engine_render_grid
    /* 释放网格（逐帧流式处理，不能积累内存） */
    mov rcx, qword ptr [rbp+RF_GRID]
    call xu_free
    /* 回填输出参数 */
    mov rax, qword ptr [rbp+72]
    test rax, rax
    若零 .L帧无出参4
    mov rdx, qword ptr [rbp+RF_ART]
    mov qword ptr [rax], rdx
.L帧无出参4:
    mov rax, qword ptr [rbp+80]
    test rax, rax
    若零 .L帧无出参5
    mov dword ptr [rax], r12d
.L帧无出参5:
    mov rax, qword ptr [rbp+88]
    test rax, rax
    若零 .L帧成功
    mov dword ptr [rax], r13d
.L帧成功:
    mov eax, 1
    jmp .L帧返回
.L帧释放网格:
    mov rcx, qword ptr [rbp+RF_TMP]   /* 先释放水平趟临时缓冲（可能是 0，安全） */
    call xu_free
    mov rcx, qword ptr [rbp+RF_GRID]
    call xu_free
.L帧失败:
    xor eax, eax
.L帧返回:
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
 * 七、网格 → 纯文本字符画
 * void xu_engine_text_grid(const unsigned char* grid, int cols, int rows, char* out)
 * 每行 cols 个字符 + '\n'，最后补结尾 0（与 Python 版逐字节一致）
 * ==========================================================================*/
函数 xu_engine_text_grid
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 96                       /* 局部 + 影子空间；6 个 push 保证对齐 */
    test rcx, rcx
    若零 .L文本返回
    test r9, r9
    若零 .L文本返回
    test edx, edx
    若小于等于 .L文本返回
    test r8d, r8d
    若小于等于 .L文本返回
    mov rbx, rcx                      /* grid */
    mov r12, r9                       /* out */
    mov dword ptr [rbp-56], edx       /* cols */
    mov dword ptr [rbp-60], r8d       /* rows */
    xor r13d, r13d                    /* 行号 */
.L文行循环:
    cmp r13d, dword ptr [rbp-60]
    若大于等于 .L文本结束
    xor r14d, r14d                    /* 列号 */
.L文列循环:
    cmp r14d, dword ptr [rbp-56]
    若大于等于 .L文行尾
    /* 该格源像素地址 */
    mov eax, r13d
    imul eax, dword ptr [rbp-56]
    add eax, r14d
    imul eax, eax, 3
    lea rsi, [rbx+rax]
    movzx r8d, byte ptr [rsi]         /* R */
    movzx r9d, byte ptr [rsi+1]       /* G */
    movzx r10d, byte ptr [rsi+2]      /* B */
    cvtsi2ss xmm0, r8d
    cvtsi2ss xmm1, r9d
    cvtsi2ss xmm2, r10d
    movss xmm3, xmm0
    mulss xmm3, dword ptr [rip+xu_consts+FC_WR*4]
    movss xmm4, xmm1
    mulss xmm4, dword ptr [rip+xu_consts+FC_WG*4]
    addss xmm3, xmm4
    movss xmm4, xmm2
    mulss xmm4, dword ptr [rip+xu_consts+FC_WB*4]
    addss xmm3, xmm4
    addss xmm3, dword ptr [rip+xu_consts+FC_05*4]
    cvttss2si eax, xmm3               /* 整数亮度 */
    cmp eax, 255
    若小于等于 .L文亮度未超
    mov eax, 255
.L文亮度未超:
    cmp eax, 0
    若大于等于 .L文亮度非负
    xor eax, eax
.L文亮度非负:
    lea rcx, [rip+xu_g_lut]           /* 查表得到字符序号 */
    movzx r9d, byte ptr [rcx+rax]
    cmp r9d, XU_GLYPH_COUNT
    若小于 .L文序号有效
    xor r9d, r9d
.L文序号有效:
    lea rcx, [rip+xu_g_order]         /* 取字符本体 */
    mov al, byte ptr [rcx+r9]
    mov byte ptr [r12], al
    add r12, 1                        /* 输出指针推进 */
    add r14d, 1
    跳转 .L文列循环
.L文行尾:
    mov byte ptr [r12], 0x0A          /* 行尾换行（与原版 TXT 一致） */
    add r12, 1
    add r13d, 1
    跳转 .L文行循环
.L文本结束:
    mov byte ptr [r12], 0             /* 结尾 0 */
.L文本返回:
    add rsp, 96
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
 * 八、缓冲管理：按需分配/复用字符画与网格缓冲
 * ==========================================================================*/

/* int xu_engine_ensure_art(int w, int h)：保证 xu_g_art_ptr 能容纳 w*h*3 字节 */
函数 xu_engine_ensure_art
    push rbx
    push r12
    sub rsp, 40
    movsxd rbx, ecx                   /* w */
    movsxd r12, edx                   /* h */
    imul rbx, r12                     /* w*h */
    imul rbx, rbx, 3                  /* 字节数 */
    cmp rbx, qword ptr [rip+xu_g_art_bytes]
    若大于 .L需重分配
    cmp qword ptr [rip+xu_g_art_ptr], 0
    若不等 .L画布已够
.L需重分配:
    mov rcx, qword ptr [rip+xu_g_art_ptr]
    call xu_free                      /* 先释放旧缓冲 */
    mov qword ptr [rip+xu_g_art_ptr], 0
    mov qword ptr [rip+xu_g_art_bytes], 0
    mov rcx, rbx
    call xu_alloc
    test rax, rax
    若零 .L画布失败
    mov qword ptr [rip+xu_g_art_ptr], rax
    mov qword ptr [rip+xu_g_art_bytes], rbx
.L画布已够:
    mov eax, 1
    add rsp, 40
    pop r12
    pop rbx
    ret
.L画布失败:
    xor eax, eax
    add rsp, 40
    pop r12
    pop rbx
    ret
结束函数

/* int xu_engine_ensure_grid(long bytes)：保证 xu_g_grid_ptr 能容纳 bytes 字节 */
函数 xu_engine_ensure_grid
    push rbx
    sub rsp, 32
    mov rbx, rcx
    cmp rbx, qword ptr [rip+xu_g_grid_bytes]
    若大于 .L网格需分配
    cmp qword ptr [rip+xu_g_grid_ptr], 0
    若不等 .L网格已够
.L网格需分配:
    mov rcx, qword ptr [rip+xu_g_grid_ptr]
    call xu_free
    mov qword ptr [rip+xu_g_grid_ptr], 0
    mov qword ptr [rip+xu_g_grid_bytes], 0
    mov rcx, rbx
    call xu_alloc
    test rax, rax
    若零 .L网格失败
    mov qword ptr [rip+xu_g_grid_ptr], rax
    mov qword ptr [rip+xu_g_grid_bytes], rbx
.L网格已够:
    mov eax, 1
    add rsp, 32
    pop rbx
    ret
.L网格失败:
    xor eax, eax
    add rsp, 32
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 九、整帧 → 网格（TXT 导出用：只要网格，不要彩色字符画）
 * int xu_engine_prepare_grid(const unsigned char* frame, int fw, int fh, int cols,
 *                            unsigned char** outGrid, int* outRows)
 * 参数：rcx=frame, edx=fw, r8d=fh, r9d=cols, [rbp+48]=&grid, [rbp+56]=&rows
 * 成功返回 1，网格缓冲由调用方用 xu_free 释放
 * ==========================================================================*/
.equ PG_FW,    -56
.equ PG_FH,    -64
.equ PG_COLS,  -72
.equ PG_GRID,  -80
.equ PG_ROWS,  -88
.equ PG_OUTG,  -96
.equ PG_OUTR,  -104
.equ PG_TMP,   -112                   /* 水平趟临时缓冲 */

函数 xu_engine_prepare_grid
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    sub rsp, 176
    test rcx, rcx                     /* 空帧 */
    若零 .L备网格失败
    test edx, edx
    若小于等于 .L备网格失败
    test r8d, r8d
    若小于等于 .L备网格失败
    mov rbx, rcx                      /* 帧数据 */
    movsxd rax, edx
    mov qword ptr [rbp+PG_FW], rax
    movsxd rax, r8d
    mov qword ptr [rbp+PG_FH], rax
    mov eax, r9d                      /* 列数钳制 */
    cmp eax, XU_MIN_COLUMNS
    若大于等于 .L备列下限过
    mov eax, XU_MIN_COLUMNS
.L备列下限过:
    cmp eax, XU_MAX_COLUMNS
    若小于等于 .L备列上限过
    mov eax, XU_MAX_COLUMNS
.L备列上限过:
    mov dword ptr [rbp+PG_COLS], eax
    mov rax, qword ptr [rbp+48]
    mov qword ptr [rbp+PG_TMP], 0     /* 临时缓冲先清零 */
    mov qword ptr [rbp+PG_OUTG], rax
    mov rax, qword ptr [rbp+56]
    mov qword ptr [rbp+PG_OUTR], rax
    /* rows = 行数换算 */
    mov ecx, dword ptr [rbp+PG_FW]
    mov edx, dword ptr [rbp+PG_FH]
    mov r8d, dword ptr [rbp+PG_COLS]
    mov r9d, XU_CELL_W
    mov dword ptr [rsp+32], XU_CELL_H
    call xu_engine_row_count
    test eax, eax
    若小于等于 .L备网格失败
    mov dword ptr [rbp+PG_ROWS], eax
    /* 分配 cols*rows*3 */
    mov ecx, dword ptr [rbp+PG_COLS]
    imul ecx, eax
    imul ecx, ecx, 3
    call xu_alloc
    test rax, rax
    若零 .L备网格失败
    mov qword ptr [rbp+PG_GRID], rax
    /* 水平趟临时缓冲：cols × 源高 × 3（下采样中间结果） */
    mov ecx, dword ptr [rbp+PG_COLS]
    imul ecx, dword ptr [rbp+PG_FH]
    imul ecx, ecx, 3
    call xu_alloc
    test rax, rax
    若零 .L备网格失败
    mov qword ptr [rbp+PG_TMP], rax
    /* 水平趟 */
    mov rcx, rbx
    mov edx, 3
    mov r8d, dword ptr [rbp+PG_FW]
    mov r9, rax
    mov dword ptr [rsp+32], 3
    mov eax, dword ptr [rbp+PG_COLS]
    mov dword ptr [rsp+40], eax
    mov eax, dword ptr [rbp+PG_FH]
    mov dword ptr [rsp+48], eax
    mov eax, dword ptr [rbp+PG_FW]
    imul eax, eax, 3
    mov dword ptr [rsp+56], eax
    mov eax, dword ptr [rbp+PG_COLS]
    imul eax, eax, 3
    mov dword ptr [rsp+64], eax
    call xu_engine_resample
    /* 垂直趟：临时缓冲 → 网格缓冲 */
    mov rcx, qword ptr [rbp+PG_TMP]
    mov eax, dword ptr [rbp+PG_COLS]
    imul eax, eax, 3
    movsxd rdx, eax
    mov r8d, dword ptr [rbp+PG_FH]
    mov r9, qword ptr [rbp+PG_GRID]
    mov dword ptr [rsp+32], eax
    mov eax, dword ptr [rbp+PG_ROWS]
    mov dword ptr [rsp+40], eax
    mov eax, dword ptr [rbp+PG_COLS]
    mov dword ptr [rsp+48], eax
    mov dword ptr [rsp+56], 3
    mov dword ptr [rsp+64], 3
    call xu_engine_resample
    mov rcx, qword ptr [rbp+PG_TMP]
    call xu_free
    /* 回填输出 */
    mov rax, qword ptr [rbp+PG_OUTG]
    test rax, rax
    若零 .L备无出参1
    mov rdx, qword ptr [rbp+PG_GRID]
    mov qword ptr [rax], rdx
.L备无出参1:
    mov rax, qword ptr [rbp+PG_OUTR]
    test rax, rax
    若零 .L备成功
    mov edx, dword ptr [rbp+PG_ROWS]
    mov dword ptr [rax], edx
.L备成功:
    mov eax, 1
    jmp .L备网格返回
.L备网格失败:
    mov rcx, qword ptr [rbp+PG_TMP]   /* 失败时把临时缓冲与网格都释放，避免泄漏 */
    call xu_free
    mov rcx, qword ptr [rbp+PG_GRID]
    call xu_free
    xor eax, eax
.L备网格返回:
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

    .section .rdata,"dr"
.L调试FW:
    .short 0x5BBD,0x003A,0x0020,0x0000
.L调试FH:
    .short 0x9AD8,0x003A,0x0020,0x0000
.L调试COLS:
    .short 0x5217,0x003A,0x0020,0x0000
.L调试ROWS:
    .short 0x884C,0x003A,0x0020,0x0000
    .text


    .section .rdata,"dr"
.L调试SRCN:
    .short 0x6E90,0x003A,0x0020,0x0000
.L调试DSTN:
    .short 0x76EE,0x003A,0x0020,0x0000
.L调试CNT:
    .short 0x7EBF,0x003A,0x0020,0x0000
.L调试STEP:
    .short 0x6B65,0x003A,0x0020,0x0000
    .text


    .section .rdata,"dr"
.L调试PTR:
    .short 0x6307,0x003A,0x0020,0x0000
    .text


    .section .rdata,"dr"
.LT1: .short 0x0054,0x0031,0x003A,0x0020,0x0000
.LT2: .short 0x0054,0x0032,0x003A,0x0020,0x0000
.LT3: .short 0x0054,0x0033,0x003A,0x0020,0x0000
.LT4: .short 0x0054,0x0034,0x003A,0x0020,0x0000
    .text

