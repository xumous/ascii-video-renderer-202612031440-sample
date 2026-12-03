/* ============================================================================
 * xu_util.S —— 基础层：内存、宽字符串、路径、文件、控制台输出
 *
 * 这一层被引擎/媒体/导出/界面/命令行全部调用，只依赖 kernel32 + user32，
 * 不使用 C 运行库（没有 malloc/printf/strlen），所以最终 exe 是“纯 Win32 + 汇编”。
 *
 * 汇编约定（x64 Windows ABI，本文件所有函数都遵守）：
 *   * 前 4 个整数参数依次放 rcx / rdx / r8 / r9，返回值放 rax；
 *   * 调用前必须留 32 字节影子空间（[rsp..rsp+32) 归被调用者使用），
 *     所以局部变量一律放在 rsp+32 之后，绝不能放进影子空间；
 *   * 栈指针在 call 指令处必须 16 字节对齐（进入函数时 rsp%16==8，
 *     push rbp 后变成 0，之后每次 push 8 字节，sub 的数量要与之配合）。
 * ==========================================================================*/
#include "xu_defs.h"
#include "xu_cn.inc"

    .text

/* ==========================================================================
 * 一、内存操作
 * ==========================================================================*/

/* void xu_memzero(void* ptr, size_t bytes)：把一段内存清零 */
函数 xu_memzero
    test rdx, rdx                    /* 长度为 0 就什么都不做 */
    若零 .L零结束
    mov r8, rdi                      /* rdi 是“非易失”寄存器，先暂存到 r8 */
    mov rdi, rcx                     /* rdi = 目的指针（stosb 只认 rdi） */
    mov rcx, rdx                     /* rcx = 重复次数 */
    xor eax, eax                     /* al = 0，要写入的字节 */
    rep stosb                        /* 重复执行“写 al 到 [rdi]，rdi+1”，共 rcx 次 */
    mov rdi, r8                      /* 还原 rdi，遵守调用约定 */
.L零结束:
    ret
结束函数

/* void xu_memcpy(void* dst, const void* src, size_t bytes) */
函数 xu_memcpy
    test r8, r8                      /* 长度为 0 直接返回 */
    若零 .L拷结束
    mov r9, rdi                      /* 保存非易失寄存器 rdi */
    mov r10, rsi                     /* 保存非易失寄存器 rsi */
    mov rdi, rcx                     /* 目的 */
    mov rsi, rdx                     /* 源 */
    mov rcx, r8                      /* 字节数 */
    rep movsb                        /* 逐字节复制 */
    mov rdi, r9                      /* 还原 */
    mov rsi, r10
.L拷结束:
    ret
结束函数

/* void* xu_alloc(size_t bytes)：用进程默认堆分配，失败返回 0 */
函数 xu_alloc
    push rbp                         /* 建立栈帧：push 后 rsp 16 字节对齐 */
    mov rbp, rsp                     /* 记录旧栈顶，leave 时恢复 */
    sub rsp, 32                      /* 32 字节影子空间 */
    mov r8, rcx                      /* 参数 3：dwBytes = 申请字节数 */
    call GetProcessHeap              /* 取进程默认堆（系统启动时就存在，无需创建） */
    mov rcx, rax                     /* 参数 1：hHeap */
    xor edx, edx                     /* 参数 2：dwFlags = 0 */
    call HeapAlloc                   /* 申请，返回指针（失败为 NULL） */
    leave                            /* mov rsp,rbp; pop rbp */
    ret
结束函数

/* void xu_free(void* ptr)：释放堆内存，空指针安全 */
函数 xu_free
    test rcx, rcx                    /* 空指针直接返回 */
    若零 .L释放结束
    push rbp
    mov rbp, rsp
    sub rsp, 32
    mov r8, rcx                      /* 参数 3：要释放的指针 */
    call GetProcessHeap              /* 取堆句柄 */
    mov rcx, rax                     /* 参数 1：hHeap */
    xor edx, edx                     /* 参数 2：dwFlags = 0 */
    call HeapFree                    /* 归还内存 */
    leave
.L释放结束:
    ret
结束函数

/* ==========================================================================
 * 二、宽字符串（UTF-16）基础操作
 * ==========================================================================*/

/* size_t xu_wlen(const wchar_t* s)：字符数（不含结尾 0） */
函数 xu_wlen
    xor eax, eax                     /* eax 同时作为下标计数器与返回值 */
.L测长循环:
    cmp word ptr [rcx+rax*2], 0       /* wchar_t 占 2 字节，下标要乘 2 */
    若相等 .L测长结束
    inc rax                          /* 未到结尾，长度 +1 */
    跳转 .L测长循环
.L测长结束:
    ret
结束函数

/* wchar_t* xu_wend(const wchar_t* s)：指向结尾 0 的指针（内部使用） */
私有函数 xu_wend
    xor eax, eax
.L找尾循环:
    cmp word ptr [rcx+rax*2], 0
    若相等 .L找到尾
    inc rax
    跳转 .L找尾循环
.L找到尾:
    lea rax, [rcx+rax*2]             /* 基址 + 下标*2 = 字符地址 */
    ret
结束函数

/* wchar_t* xu_wcpy(wchar_t* dst, const wchar_t* src)：整串复制 */
函数 xu_wcpy
    mov r8, rcx                      /* 保存 dst 作为返回值 */
    xor r9d, r9d                     /* 下标 */
.L复制循环:
    mov ax, word ptr [rdx+r9*2]      /* 读一个源字符（ax 正好 16 位） */
    mov word ptr [rcx+r9*2], ax       /* 写入目标 */
    test ax, ax                      /* 判断是否结尾 0（ax 为 0 时 ZF=1） */
    若零 .L复制完成
    inc r9
    跳转 .L复制循环
.L复制完成:
    mov rax, r8                      /* 返回 dst，便于链式调用 */
    ret
结束函数

/* size_t xu_wcpy_n(wchar_t* dst, const wchar_t* src, size_t cap)：安全复制，cap 含结尾 0 */
函数 xu_wcpy_n
    test r8, r8                      /* 容量 0 无处可写 */
    若零 .L安全零
    xor r9d, r9d                     /* 已写字符数 */
    dec r8                           /* 最多写 cap-1 个，留一个位置给结尾 0 */
.L安全循环:
    cmp r9, r8                       /* 写满了吗 */
    若大于等于 .L安全收尾
    mov ax, word ptr [rdx+r9*2]      /* 读源字符 */
    mov word ptr [rcx+r9*2], ax       /* 写入目标 */
    test ax, ax                      /* 源串结束 */
    若零 .L安全返回
    inc r9
    跳转 .L安全循环
.L安全收尾:
    mov word ptr [rcx+r9*2], 0        /* 强制补结尾 0 */
.L安全返回:
    mov rax, r9                      /* 返回实际字符数 */
    ret
.L安全零:
    xor eax, eax
    ret
结束函数

/* wchar_t* xu_wcat(wchar_t* dst, const wchar_t* src)：追加到末尾 */
函数 xu_wcat
    sub rsp, 8                       /* 对齐：进入函数时 rsp%16==8，再减 8 才满足调用约定 */
    mov r8, rcx                      /* 保存 dst */
    call xu_wend                     /* rax = dst 的结尾位置（rcx 传参，rdx 未被破坏） */
    mov rcx, rax                     /* 从结尾开始写 */
    xor r9d, r9d                     /* 下标 */
.L追加循环:
    mov ax, word ptr [rdx+r9*2]      /* 读源字符 */
    mov word ptr [rcx+r9*2], ax       /* 追加 */
    test ax, ax
    若零 .L追加完成
    inc r9
    跳转 .L追加循环
.L追加完成:
    mov rax, r8                      /* 返回 dst */
    add rsp, 8                       /* 还原栈指针（与上面的 sub 成对） */
    ret
结束函数

/* wchar_t* xu_wcat_byte(wchar_t* dst, int ch)：追加一个字符 */
函数 xu_wcat_byte
    sub rsp, 8                       /* 对齐：进入函数时 rsp%16==8，再减 8 才满足调用约定 */
    mov r8, rcx                      /* 保存 dst */
    mov r9d, edx                     /* 保存字符（低 16 位有效） */
    call xu_wend                     /* rax = 结尾指针 */
    mov word ptr [rax], r9w          /* 写字符 */
    mov word ptr [rax+2], 0          /* 新的结尾 0 */
    mov rax, r8                      /* 返回 dst */
    add rsp, 8                       /* 还原栈指针 */
    ret
结束函数

/* wchar_t* xu_wcat_num(wchar_t* dst, unsigned long long v)：追加十进制无符号数（64 位） */
函数 xu_wcat_num
    push rbx                         /* 非易失：保存 dst */
    push r12                         /* 非易失：数字串指针 */
    sub rsp, 56                      /* 32 影子空间 + 20 字节局部缓冲（向上取整到 16 的倍数） */
    mov rbx, rcx                     /* rbx = dst */
    mov rax, rdx                     /* rax = 待转换的数 */
    lea r12, [rsp+52]                /* 局部缓冲末尾（[rsp+32, rsp+52) 共 20 字节 = 10 个字符） */
    mov r10d, 10                     /* 进制 10 */
.L拆位:
    xor edx, edx                     /* div 需要 rdx:rax，高半部分清零 */
    div r10                          /* rax = 商，rdx = 余数（0~9） */
    add dl, 0x30                     /* 数字 + '0' → ASCII */
    sub r12, 2                       /* 从后往前放，先减指针再写 */
    mov word ptr [r12], dx            /* 存入该位 */
    test rax, rax                    /* 商为 0 说明拆完（0 本身也会写一个 '0'） */
    若非零 .L拆位
    mov rcx, rbx                     /* 目标串 */
    call xu_wend                     /* 定位到目标串结尾 */
    mov rcx, rax                     /* rcx = 写指针 */
    lea r11, [rsp+52]                /* 局部缓冲末尾，作为循环上界 */
.L数字拷贝:
    mov dx, word ptr [r12]           /* 取一位数字 */
    mov word ptr [rcx], dx           /* 写入目标 */
    add r12, 2                       /* 源指针后移 */
    add rcx, 2                       /* 目标指针后移 */
    cmp r12, r11                     /* 到缓冲末尾了吗 */
    若进位 .L数字拷贝
    mov word ptr [rcx], 0            /* 补结尾 0 */
    mov rax, rbx                     /* 返回 dst */
    add rsp, 56
    pop r12
    pop rbx
    ret
结束函数

/* wchar_t* xu_wcat_int(wchar_t* dst, int v)：追加有符号十进制数 */
函数 xu_wcat_int
    push rbx                          /* 非易失：保存原值（调用会破坏 r9） */
    sub rsp, 32
    mov ebx, edx                      /* ebx = 原值 */
    test edx, edx                     /* 判断符号（SF=1 表示负数） */
    若符号 .L负数
    mov edx, ebx                      /* 正数：清高 32 位后按无符号处理 */
    mov edx, edx
    call xu_wcat_num
    add rsp, 32
    pop rbx
    ret
.L负数:
    mov edx, 0x2D                     /* '-' */
    call xu_wcat_byte                 /* 先写负号 */
    mov edx, ebx                      /* 恢复原值 */
    neg edx                           /* 取绝对值 */
    mov edx, edx
    call xu_wcat_num
    add rsp, 32
    pop rbx
    ret
结束函数

/* wchar_t* xu_wcat_f2(wchar_t* dst, double v)：追加两位小数（时长等） */
函数 xu_wcat_f2
    push rbx
    sub rsp, 48                      /* 32 影子 + 8 保存 xmm0 + 对齐 */
    mov rbx, rcx                     /* rbx = dst */
    movsd qword ptr [rsp+32], xmm0   /* 保存原值，负数时要用绝对值 */
    xorpd xmm1, xmm1                 /* xmm1 = 0.0 */
    comisd xmm0, xmm1                /* 与 0 比较：CF=0 表示 xmm0 >= 0 */
    若无进位 .L非负
    mov edx, 0x2D                    /* 负号 '-' */
    call xu_wcat_byte
    movsd xmm0, qword ptr [rsp+32]   /* 取回原值 */
    xorpd xmm1, xmm1
    subsd xmm1, xmm0                 /* xmm1 = 0 - v = |v| */
    movapd xmm0, xmm1                /* 放回 xmm0 */
.L非负:
    mulsd xmm0, qword ptr [rip+.L百]  /* 放大 100 倍，保留两位小数 */
    addsd xmm0, qword ptr [rip+.L半]  /* +0.5 实现四舍五入 */
    cvttsd2si rax, xmm0              /* 截断成 64 位整数（单位：0.01） */
    xor edx, edx                     /* 清高半部分，准备除法 */
    mov r10d, 100                    /* 除以 100 得到整数部分与小数部分 */
    div r10
    mov r10, rdx                     /* r10 = 小数部分（0~99） */
    mov rcx, rbx                     /* 追加整数部分 */
    mov rdx, rax
    call xu_wcat_num
    mov rcx, rbx                     /* 追加小数点 */
    mov edx, 0x2E                    /* '.' */
    call xu_wcat_byte
    /* 小数部分固定两位：十位、个位 */
    mov rax, r10                     /* 小数部分 */
    xor edx, edx
    mov r11d, 10
    div r11                          /* rax = 十位，rdx = 个位 */
    add al, 0x30                     /* 十位转 ASCII */
    mov rcx, rbx
    mov edx, eax
    call xu_wcat_byte
    /* 重新算个位（div 后 rdx 是余数，但已被上面的 call 覆盖，故再算一遍） */
    mov rax, r10
    xor edx, edx
    div r11
    add dl, 0x30                     /* 个位转 ASCII */
    movzx edx, dl
    mov rcx, rbx
    call xu_wcat_byte
    mov rax, rbx                     /* 返回 dst */
    add rsp, 48
    pop rbx
    ret
结束函数

    .section .rdata,"dr"
    .p2align 3
.L百:
    .double 100.0                    /* 两位小数的放大系数 */
.L半:
    .double 0.5                      /* 四舍五入偏移 */
    .text

/* int xu_wcmp(const wchar_t* a, const wchar_t* b)：完全相同返回 0，否则 1 */
函数 xu_wcmp
    xor eax, eax                     /* 下标 */
.L比较循环:
    mov r8w, word ptr [rcx+rax*2]    /* a 的字符 */
    mov r9w, word ptr [rdx+rax*2]    /* b 的字符 */
    cmp r8w, r9w                     /* 逐字符比较 */
    若不等 .L比较不等
    test r8w, r8w                    /* 两边都到结尾 → 相同 */
    若零 .L比较相同
    inc rax
    跳转 .L比较循环
.L比较不等:
    mov eax, 1
    ret
.L比较相同:
    xor eax, eax
    ret
结束函数

/* int xu_wicmp_ascii_ci(const wchar_t* a, const char* b)：与 ASCII 串忽略大小写比较 */
函数 xu_wicmp_ascii_ci
    xor eax, eax                     /* 下标 */
.L忽略比较循环:
    mov r8w, word ptr [rcx+rax*2]    /* 宽字符 */
    movzx r9d, byte ptr [rdx+rax]    /* 窄字符 */
    cmp r8w, 0x41                    /* 小于 'A' 就不用转小写 */
    若进位 .L跳过转小写
    cmp r8w, 0x5A                    /* 大于 'Z' 也不是大写字母 */
    若大于 .L跳过转小写
    add r8w, 0x20                    /* +32 转小写 */
.L跳过转小写:
    cmp r9d, 0x41
    若进位 .L窄跳过
    cmp r9d, 0x5A
    若大于 .L窄跳过
    add r9d, 0x20
.L窄跳过:
    cmp r8w, r9w                     /* 比较 */
    若不等 .L忽略不等
    test r9d, r9d                    /* 同时到结尾 → 相等 */
    若零 .L忽略相同
    inc rax
    跳转 .L忽略比较循环
.L忽略不等:
    mov eax, 1
    ret
.L忽略相同:
    xor eax, eax
    ret
结束函数

/* ==========================================================================
 * 三、UTF-8 / UTF-16 互转
 * ==========================================================================*/

/* int xu_utf8_to_wide(const char* src, wchar_t* out, int cap)：返回字符数 */
函数 xu_utf8_to_wide
    push rbx
    sub rsp, 64                      /* 32 影子 + 两个栈参数（16）+ 对齐（16 的倍数） */
    mov rbx, rdx                     /* 保存 out（调用后 rdx 会被破坏） */
    mov r9, -1                       /* 参数 4：cbMultiByte=-1，源串以 0 结尾 */
    mov qword ptr [rsp+32], rbx      /* 参数 5：目标宽字符缓冲 */
    movsxd rax, r8d                  /* 参数 6：目标容量（字符数） */
    mov qword ptr [rsp+40], rax
    mov r8, rcx                      /* 参数 3：源 UTF-8 串 */
    mov ecx, 65001                   /* 参数 1：CP_UTF8 */
    xor edx, edx                     /* 参数 2：dwFlags=0 */
    call MultiByteToWideChar
    test eax, eax                    /* 0 表示转换失败 */
    若零 .L转宽结束
    movsxd rcx, eax                  /* 返回的字符数（含结尾 0） */
    /* API 已写入结尾 0，这里再显式补一次，防止容量刚好卡边界 */
    mov eax, eax
    mov word ptr [rbx+rax*2-2], 0
.L转宽结束:
    add rsp, 64
    pop rbx
    ret
结束函数

/* int xu_wide_to_utf8(const wchar_t* src, char* out, int cap)：返回字节数（不含结尾 0） */
函数 xu_wide_to_utf8
    push rbx
    sub rsp, 64                      /* 32 影子 + 4 个栈参数（32）+ 对齐（16 的倍数） */
    mov rbx, rdx                     /* 保存 out */
    mov r9, -1                       /* 参数 4：cchWideChar=-1 */
    mov qword ptr [rsp+32], rbx      /* 参数 5：目标字节缓冲 */
    movsxd rax, r8d                  /* 参数 6：目标容量（字节） */
    mov qword ptr [rsp+40], rax
    mov qword ptr [rsp+48], 0        /* 参数 7：lpDefaultChar=NULL */
    mov qword ptr [rsp+56], 0        /* 参数 8：lpUsedDefaultChar=NULL */
    mov r8, rcx                      /* 参数 3：源宽字符 */
    mov ecx, 65001                   /* 参数 1：CP_UTF8 */
    xor edx, edx                     /* 参数 2：dwFlags=0 */
    call WideCharToMultiByte
    test eax, eax
    若零 .L转窄结束
    dec eax                          /* 返回值含结尾 0，减 1 得到内容长度 */
.L转窄结束:
    add rsp, 64
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 四、路径与文件
 * ==========================================================================*/

/* int xu_exe_dir(wchar_t* out, int cap)：程序所在目录（不带结尾反斜杠） */
函数 xu_exe_dir
    push rbx
    sub rsp, 32
    mov rbx, rcx                     /* 保存 out */
    xor ecx, ecx                     /* 参数 1：hModule=NULL 表示当前 exe */
    mov rdx, rbx                     /* 参数 2：接收完整路径 */
    mov r8d, 1024                    /* 参数 3：缓冲字符数 */
    call GetModuleFileNameW
    mov rcx, rbx
    call xu_wlen                     /* rax = 路径长度 */
    mov r9, rax                      /* r9 = 扫描下标 */
.L找反斜杠:
    test r9, r9
    若零 .L目录失败
    dec r9
    cmp word ptr [rbx+r9*2], 0x5C    /* '\\' */
    若不等 .L找反斜杠
    mov word ptr [rbx+r9*2], 0        /* 截断成目录 */
    mov eax, 1
    add rsp, 32
    pop rbx
    ret
.L目录失败:
    xor eax, eax
    add rsp, 32
    pop rbx
    ret
结束函数

/* int xu_path_join(wchar_t* out, int cap, const wchar_t* dir, const wchar_t* name) */
函数 xu_path_join
    push rbx
    push r12
    push r13
    sub rsp, 48                      /* 3 个 push（24）+ 48 = 72 → rsp 仍 16 对齐 */
    mov rbx, rcx                     /* out */
    mov r13d, edx                    /* cap */
    mov r12, r9                      /* 先保存 name（xu_wcpy_n 会破坏 r9） */
    mov rcx, rbx                     /* dst = out */
    mov rdx, r8                      /* src = dir */
    mov r8d, r13d                    /* cap */
    call xu_wcpy_n                   /* 复制目录部分 */
    test rax, rax                    /* 目录为空时不加分隔符 */
    若零 .L拼名字
    mov rcx, rbx
    call xu_wend
    cmp word ptr [rax-2], 0x5C       /* 目录末尾已经有反斜杠 */
    若相等 .L拼名字
    mov rcx, rbx
    mov edx, 0x5C                    /* 追加 '\\' */
    call xu_wcat_byte
.L拼名字:
    mov rcx, rbx                     /* 追加文件名 */
    mov rdx, r12
    call xu_wcat
    mov eax, 1
    add rsp, 48
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* void xu_path_dirname(const wchar_t* path, wchar_t* out, int cap)：取目录部分 */
函数 xu_path_dirname
    push rbx                         /* 非易失：保存 out */
    push r12                         /* 非易失：保存 path */
    push r13                         /* 非易失：保存 cap */
    sub rsp, 48                      /* 3 个 push 后栈已 16 对齐，再减 48 保持对齐 */
    mov r12, rcx                     /* r12 = path */
    mov rbx, rdx                     /* rbx = out */
    mov r13d, r8d                    /* r13d = cap */
    mov rcx, rbx                     /* 参数 1：dst = out */
    mov rdx, r12                     /* 参数 2：src = path */
    mov r8d, r13d                    /* 参数 3：cap */
    call xu_wcpy_n                   /* 先把整条路径复制过去，再就地截断 */
    mov rcx, rbx                     /* 求长度 */
    call xu_wlen
    mov r9, rax                      /* r9 = 扫描下标（从末尾往前） */
.L目录回扫:
    test r9, r9                      /* 扫到最前面还没遇到分隔符 */
    若零 .L无分隔符
    dec r9                           /* 前移一个字符 */
    mov ax, word ptr [rbx+r9*2]      /* 取该字符 */
    cmp ax, 0x5C                     /* '\\' */
    若相等 .L截断目录
    cmp ax, 0x2F                     /* '/'（允许用户输入正斜杠路径） */
    若相等 .L截断目录
    跳转 .L目录回扫
.L截断目录:
    mov word ptr [rbx+r9*2], 0        /* 把分隔符改成结尾 0，目录部分留下 */
    跳转 .L目录完成
.L无分隔符:
    mov word ptr [rbx], 0x2E         /* 没有分隔符 → 退化成当前目录 "." */
    mov word ptr [rbx+2], 0
.L目录完成:
    add rsp, 48
    pop r13                          /* 还原非易失寄存器（顺序与 push 相反） */
    pop r12
    pop rbx
    ret
结束函数

/* void xu_path_basename(const wchar_t* path, wchar_t* out, int cap)：取文件名（含扩展名） */
函数 xu_path_basename
    push rbx
    push r12
    push r13
    sub rsp, 48
    mov r12, rcx                     /* path */
    mov rbx, rdx                     /* out */
    mov r13d, r8d                    /* cap */
    mov rcx, r12
    call xu_wlen                     /* rax = 路径长度 */
    mov r9, rax                      /* r9 = 扫描下标 */
    xor r10, r10                     /* r10 = 文件名起始下标（默认 0） */
.L找名循环:
    test r9, r9                      /* 到最前面就停 */
    若零 .L名确定
    dec r9
    mov ax, word ptr [r12+r9*2]      /* 取字符 */
    cmp ax, 0x5C                     /* '\\' */
    若相等 .L取名字
    cmp ax, 0x2F                     /* '/' */
    若相等 .L取名字
    跳转 .L找名循环
.L取名字:
    lea r10, [r9+1]                  /* 分隔符后一位就是文件名起点 */
.L名确定:
    mov rcx, rbx                     /* 参数 1：dst = out（xu_wcpy_n 的第一个参数是目的地） */
    lea rdx, [r12+r10*2]             /* 参数 2：源 = path + 文件名起点 */
    mov r8d, r13d                    /* 参数 3：cap */
    call xu_wcpy_n
    add rsp, 48
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* int xu_file_exists(const wchar_t* path)：是存在的普通文件返回 1 */
函数 xu_file_exists
    push rbp
    mov rbp, rsp
    sub rsp, 32
    call GetFileAttributesW          /* rcx 已是路径参数 */
    cmp eax, INVALID_FILE_ATTRIBUTES /* 0xFFFFFFFF = 不存在 */
    若相等 .L文件不存在
    test eax, FILE_ATTRIBUTE_DIRECTORY /* 目录不算文件 */
    若非零 .L文件不存在
    mov eax, 1
    leave
    ret
.L文件不存在:
    xor eax, eax
    leave
    ret
结束函数

/* int xu_dir_exists(const wchar_t* path)：是存在的目录返回 1 */
函数 xu_dir_exists
    push rbp
    mov rbp, rsp
    sub rsp, 32
    call GetFileAttributesW
    cmp eax, INVALID_FILE_ATTRIBUTES
    若相等 .L目录不存在
    test eax, FILE_ATTRIBUTE_DIRECTORY /* 必须带“目录”属性位 */
    若零 .L目录不存在
    mov eax, 1
    leave
    ret
.L目录不存在:
    xor eax, eax
    leave
    ret
结束函数

/* int xu_path_exists(const wchar_t* path)：文件或目录存在即 1（用于“同名不覆盖”） */
函数 xu_path_exists
    push rbp
    mov rbp, rsp
    sub rsp, 32
    call GetFileAttributesW
    cmp eax, INVALID_FILE_ATTRIBUTES
    若相等 .L路径不存在
    mov eax, 1
    leave
    ret
.L路径不存在:
    xor eax, eax
    leave
    ret
结束函数

/* void xu_delete_file(const wchar_t* path)：删除文件，失败静默（清理临时文件用） */
函数 xu_delete_file
    push rbp
    mov rbp, rsp
    sub rsp, 32
    call DeleteFileW                  /* 文件不存在/被占用都忽略，不掩盖真正的错误 */
    leave
    ret
结束函数

/* long long xu_file_size(const wchar_t* path)：返回字节数，失败 -1 */
函数 xu_file_size
    push rbx                          /* 非易失：文件句柄 */
    sub rsp, 96                       /* 32 影子 + 3 个栈参数(24) + 局部(8) + 对齐 */
    mov rbx, rcx                      /* 先保存路径 */
    mov rcx, rbx                      /* 参数 1：文件名 */
    mov edx, GENERIC_READ             /* 参数 2：只读即可取大小 */
    mov r8d, FILE_SHARE_READ|FILE_SHARE_WRITE /* 参数 3：允许编码器同时持有该文件 */
    xor r9d, r9d                      /* 参数 4：安全属性 NULL */
    mov qword ptr [rsp+32], OPEN_EXISTING          /* 参数 5：必须已存在 */
    mov qword ptr [rsp+40], FILE_ATTRIBUTE_NORMAL  /* 参数 6：普通文件 */
    mov qword ptr [rsp+48], 0         /* 参数 7：模板句柄 NULL */
    call CreateFileW
    cmp rax, INVALID_HANDLE_VALUE     /* -1 表示打开失败 */
    若相等 .L大小失败
    mov rbx, rax                      /* rbx = 文件句柄 */
    mov rcx, rax                      /* 参数 1：句柄 */
    lea rdx, [rsp+64]                 /* 参数 2：LARGE_INTEGER 输出位置（局部，不在影子空间） */
    call GetFileSizeEx
    mov rax, qword ptr [rsp+64]       /* 取 64 位文件大小 */
    mov qword ptr [rsp+72], rax       /* 先存局部，因为 CloseHandle 会破坏 rax */
    mov rcx, rbx                      /* 关闭句柄，避免泄漏 */
    call CloseHandle
    mov rax, qword ptr [rsp+72]       /* 返回大小 */
    add rsp, 96
    pop rbx
    ret
.L大小失败:
    mov rax, -1                       /* 约定：-1 表示取不到 */
    add rsp, 96
    pop rbx
    ret
结束函数

/* void xu_random_tag(wchar_t* out, int cap)：生成 8 位十六进制随机标签（临时文件名用） */
函数 xu_random_tag
    push rbx
    sub rsp, 48
    mov rbx, rcx                      /* rbx = out */
    call GetTickCount64               /* 毫秒级计时，作为随机源 1 */
    mov r9, rax
    lea rcx, [rsp+32]                 /* 局部位置接收高性能计数器（不在影子空间） */
    call QueryPerformanceCounter      /* 微秒级计数器，作为随机源 2 */
    xor r9, qword ptr [rsp+32]        /* 两个源异或，基本不会重复 */
    mov r10d, 8                       /* 生成 8 个十六进制字符 */
    xor r11d, r11d                    /* 下标 */
.L标签循环:
    mov eax, r9d                      /* 取低 32 位 */
    and eax, 15                       /* 取 4 位（0~15） */
    cmp eax, 9
    若小于等于 .L数字位
    add eax, 0x57                     /* 10~15 → 'a'..'f'（'a'=0x61，减 10 得 0x57） */
    跳转 .L写位
.L数字位:
    add eax, 0x30                     /* 0~9 → '0'..'9' */
.L写位:
    mov word ptr [rbx+r11*2], ax      /* 写入宽字符 */
    shr r9, 4                         /* 丢掉已用的 4 位 */
    inc r11
    cmp r11, r10
    若小于 .L标签循环
    mov word ptr [rbx+16], 0          /* 8 字符后补结尾 0 */
    add rsp, 48
    pop rbx
    ret
结束函数

/* wchar_t* xu_unique_path(const wchar_t* path, wchar_t* out, int cap)
 * 目标已存在就改成 name_1.ext / name_2.ext…，绝不覆盖已有文件（SPEC 第 3 节强制要求） */
函数 xu_unique_path
    push rbx                          /* path */
    push r12                          /* out */
    push r13                          /* cap */
    push r14                          /* 扩展名点位置 / 主名长度 */
    push r15                          /* 序号 / 长度 */
    sub rsp, 48                       /* 5 个 push 已对齐，48 字节局部（含 2 个 qword 状态） */
    mov rbx, rcx                      /* rbx = path */
    mov r12, rdx                      /* r12 = out */
    mov r13d, r8d                     /* r13d = cap */
    mov rcx, rbx
    call xu_path_exists               /* 原名存在吗 */
    test eax, eax
    若零 .L原名可用
    /* 原名被占用：先复制到 out，再就地拼 _n */
    mov rcx, r12
    mov rdx, rbx
    mov r8d, r13d
    call xu_wcpy_n
    mov rcx, r12
    call xu_wlen                      /* rax = 长度 */
    mov r15, rax                      /* r15 = 原长度 */
    xor r14, r14                      /* r14 = 最后一个 '.' 的位置（0 表示没有） */
    mov r9, r15
.L找扩展名点:
    test r9, r9
    若零 .L无扩展名
    dec r9
    cmp word ptr [r12+r9*2], 0x2E     /* '.' */
    若相等 .L有扩展名
    跳转 .L找扩展名点
.L有扩展名:
    mov r14, r9                       /* 记住点位置 */
.L无扩展名:
    xor eax, eax
    test r14, r14
    setnz al                          /* 有扩展名 → al=1 */
    mov qword ptr [rsp+32], rax       /* 局部状态：是否要拼扩展名 */
    mov qword ptr [rsp+40], r15       /* 局部状态：原长度（无扩展名时主名长度 = 全长） */
    test r14, r14
    若非零 .L主名定
    mov r14, r15                      /* 没有扩展名：主名就是整串 */
.L主名定:
    mov r15d, 1                       /* 序号从 1 开始（"_1"） */
.L试序号:
    mov word ptr [r12+r14*2], 0        /* 先截断掉扩展名（或整串末尾） */
    mov rcx, r12
    mov edx, 0x5F                     /* '_' */
    call xu_wcat_byte
    mov rcx, r12
    mov edx, r15d
    call xu_wcat_num                  /* 追加序号 */
    cmp qword ptr [rsp+32], 0
    若零 .L检查可用
    mov rcx, r12                      /* 把原扩展名接回去 */
    lea rdx, [rbx+r14*2]              /* 原路径 + 点位置 */
    call xu_wcat
.L检查可用:
    mov rcx, r12
    call xu_path_exists
    test eax, eax
    若零 .L唯一完成
    inc r15d                          /* 换下一个序号 */
    cmp r15d, 9999                    /* 防御：同名文件上千个几乎不可能 */
    若小于 .L试序号
.L唯一完成:
    mov rax, r12                      /* 返回 out */
    add rsp, 48
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.L原名可用:
    mov rcx, r12
    mov rdx, rbx
    mov r8d, r13d
    call xu_wcpy_n
    mov rax, r12
    add rsp, 48
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 五、界面小工具：消息框、状态栏
 * ==========================================================================*/

/* int xu_msgbox(HWND hwnd, const wchar_t* text, const wchar_t* caption, UINT flags) */
函数 xu_msgbox
    push rbp
    mov rbp, rsp
    sub rsp, 32
    call MessageBoxW                  /* 参数已经在 rcx/rdx/r8/r9 上，直接调 */
    leave
    ret
结束函数

/* void xu_status_text(const wchar_t* text)：状态栏左栏显示操作提示 */
函数 xu_status_text
    push rbp
    mov rbp, rsp
    sub rsp, 32
    mov r9, rcx                       /* 参数 4：lParam = 文字指针（SendMessageW 第 4 参） */
    mov rcx, qword ptr [rip+xu_g_hwnd_status]
    test rcx, rcx                     /* 状态栏还没建好就忽略 */
    若零 .L状态结束
    mov edx, SB_SETTEXTW              /* 参数 2：SB_SETTEXTW = WM_USER+11，设置某栏文字 */
    xor r8d, r8d                      /* 参数 3：wParam=0 → 第 0 栏、无边框样式 */
    call SendMessageW
.L状态结束:
    leave
    ret
结束函数

/* void xu_status_refresh(void)：状态栏右栏显示“列×行 · 字符 4×8 px · 输出 W×H · 徐某” */
函数 xu_status_refresh
    push rbp
    mov rbp, rsp
    sub rsp, 32
    mov rcx, qword ptr [rip+xu_g_hwnd_status]
    test rcx, rcx
    若零 .L刷新结束
    lea rcx, [rip+xu_g_str3]          /* 借用 3 号临时串拼接 */
    mov word ptr [rcx], 0             /* 先清空 */
    mov edx, dword ptr [rip+xu_g_columns]
    call xu_wcat_num                  /* 列数 */
    lea rcx, [rip+xu_g_str3]
    mov edx, 0x00D7                   /* '×'（U+00D7） */
    call xu_wcat_byte
    mov edx, dword ptr [rip+xu_g_rows]
    lea rcx, [rip+xu_g_str3]
    call xu_wcat_num                  /* 行数 */
    lea rcx, [rip+xu_g_str3]
    lea rdx, [rip+xu_s_st_char]       /* “ · 字符 4×8 px · 输出 ” */
    call xu_wcat
    mov edx, dword ptr [rip+xu_g_art_w]
    lea rcx, [rip+xu_g_str3]
    call xu_wcat_num                  /* 输出宽 */
    lea rcx, [rip+xu_g_str3]
    mov edx, 0x00D7
    call xu_wcat_byte
    mov edx, dword ptr [rip+xu_g_art_h]
    lea rcx, [rip+xu_g_str3]
    call xu_wcat_num                  /* 输出高 */
    lea rcx, [rip+xu_g_str3]
    lea rdx, [rip+xu_s_st_sign]       /* “ · 徐某” */
    call xu_wcat
    mov rcx, qword ptr [rip+xu_g_hwnd_status]
    test rcx, rcx
    若零 .L刷新结束
    mov edx, SB_SETTEXTW              /* 参数 2：设置文字 */
    mov r8d, 1                        /* 参数 3：wParam=1 → 第 1 栏（右下角） */
    lea r9, [rip+xu_g_str3]           /* 参数 4：文字 */
    call SendMessageW
.L刷新结束:
    leave
    ret
结束函数

/* ==========================================================================
 * 六、控制台输出（CLI 模式：自检/渲染/探测/导出都靠它打印结果）
 * ==========================================================================*/

/* void xu_cli_out(const wchar_t* text)：输出宽字符文本到控制台或重定向文件 */
函数 xu_cli_out
    push rbx                          /* 文本指针 */
    push r12                          /* 标准输出句柄 */
    sub rsp, 56                       /* 2 个 push (16) + 56 = 72，16 对齐；局部从 rsp+32 开始 */
    mov rbx, rcx                      /* rbx = 文本 */
    mov ecx, STD_OUTPUT_HANDLE        /* -11：标准输出 */
    call GetStdHandle
    mov r12, rax                      /* r12 = 句柄 */
    cmp r12, INVALID_HANDLE_VALUE     /* -1 无效 */
    若相等 .L附加控制台
    test r12, r12                     /* NULL 也无效 */
    若零 .L附加控制台
    跳转 .L有句柄
.L附加控制台:
    mov ecx, ATTACH_PARENT_PROCESS    /* 附加到启动本程序的命令行窗口（GUI 子系统默认没控制台） */
    call AttachConsole
    mov ecx, STD_OUTPUT_HANDLE
    call GetStdHandle
    mov r12, rax
    cmp r12, INVALID_HANDLE_VALUE
    若相等 .L输出结束
    test r12, r12
    若零 .L输出结束
.L有句柄:
    mov rcx, r12
    call GetFileType                  /* 判断输出设备类型 */
    cmp eax, FILE_TYPE_CHAR           /* 控制台：用 WriteConsoleW，中文才不会乱码 */
    若相等 .L控制台输出
    /* 文件/管道（build.ps1 重定向）：转成 UTF-8 字节写出去 */
    mov rcx, rbx
    lea rdx, [rip+xu_g_out8]
    mov r8d, 16000
    call xu_wide_to_utf8
    test eax, eax                     /* 转换失败就不输出 */
    若零 .L输出结束
    mov r9d, eax                      /* r9d = 字节数 */
    mov rcx, r12                      /* 参数 1：句柄 */
    lea rdx, [rip+xu_g_out8]          /* 参数 2：UTF-8 数据 */
    mov r8d, r9d                      /* 参数 3：字节数 */
    lea r9, [rsp+40]                  /* 参数 4：实际写入字节数（局部，避开影子空间） */
    mov qword ptr [rsp+32], 0         /* 参数 5：同步写，重叠结构必须 NULL */
    call WriteFile
    跳转 .L输出结束
.L控制台输出:
    mov rcx, rbx
    call xu_wlen                      /* 取字符数 */
    mov r9d, eax                      /* r9d = 字符数 */
    mov rcx, r12                      /* 参数 1：控制台句柄 */
    mov rdx, rbx                      /* 参数 2：文本 */
    mov r8d, r9d                      /* 参数 3：字符数 */
    lea r9, [rsp+40]                  /* 参数 4：实际写出字符数 */
    mov qword ptr [rsp+32], 0         /* 参数 5：保留字段，必须 NULL */
    call WriteConsoleW
.L输出结束:
    add rsp, 56
    pop r12
    pop rbx
    ret
结束函数

/* void xu_cli_line(const wchar_t* text)：输出一行（自动补 \r\n） */
函数 xu_cli_line
    push rbx
    sub rsp, 32
    mov rbx, rcx                      /* 保存正文 */
    call xu_cli_out                   /* 输出正文 */
    lea rcx, [rip+xu_s_s_crlf]        /* 再输出换行 */
    call xu_cli_out
    add rsp, 32
    pop rbx
    ret
结束函数

/* void xu_cli_num(const wchar_t* label, unsigned long long v)：输出“标签 + 数字 + 换行” */
函数 xu_cli_num
    push rbx
    sub rsp, 48
    mov rbx, rcx                      /* 标签 */
    mov qword ptr [rsp+32], rdx       /* 数字先存栈（下面要做字符串拼接） */
    mov rcx, rbx
    call xu_cli_out                   /* 先输出标签 */
    lea rcx, [rip+xu_g_fmt]           /* 用格式化缓冲拼数字 */
    mov word ptr [rcx], 0
    mov rdx, qword ptr [rsp+32]
    call xu_wcat_num
    lea rcx, [rip+xu_g_fmt]
    call xu_cli_line                  /* 输出数字 + 换行 */
    add rsp, 48
    pop rbx
    ret
结束函数

/* ==========================================================================
 * 七、数字解析（命令行参数与 ffprobe 文本输出都要用）
 * ==========================================================================*/

/* long xu_wtoi(const wchar_t* s)：解析开头的十进制整数（允许前导空格与正负号） */
函数 xu_wtoi
    xor eax, eax                      /* 累加器 */
    xor r9d, r9d                      /* 符号：0 正、1 负 */
.Lwtoi_空格:
    cmp word ptr [rcx], 0x20          /* 空格 */
    若不等 .Lwtoi_符号
    add rcx, 2                        /* 宽字符占 2 字节 */
    跳转 .Lwtoi_空格
.Lwtoi_符号:
    cmp word ptr [rcx], 0x2D          /* '-' */
    若不等 .Lwtoi_正
    mov r9d, 1
    add rcx, 2
    跳转 .Lwtoi_数字
.Lwtoi_正:
    cmp word ptr [rcx], 0x2B          /* '+' */
    若不等 .Lwtoi_数字
    add rcx, 2
.Lwtoi_数字:
    movzx r8d, word ptr [rcx]         /* 取字符 */
    cmp r8d, 0x30                     /* 小于 '0' 结束 */
    若小于 .Lwtoi_结束
    cmp r8d, 0x39                     /* 大于 '9' 结束 */
    若大于 .Lwtoi_结束
    imul eax, eax, 10                 /* 累加：结果*10 + 数字 */
    sub r8d, 0x30                     /* 字符转数值 */
    add eax, r8d
    add rcx, 2
    跳转 .Lwtoi_数字
.Lwtoi_结束:
    test r9d, r9d                     /* 负数取反 */
    若零 .Lwtoi_返回
    neg eax
.Lwtoi_返回:
    movsxd rax, eax                   /* 符号扩展到 64 位返回 */
    ret
结束函数

/* double xu_wtof(const wchar_t* s)：解析开头的十进制小数（ffprobe 的时长） */
函数 xu_wtof
    push rbp
    mov rbp, rsp
    sub rsp, 32
    xorpd xmm0, xmm0                  /* 整数部分累加器 */
    xor r10d, r10d                    /* 负号标志（1=负数） */
.Lwtof_空格:
    cmp word ptr [rcx], 0x20          /* 前导空格 */
    若不等 .Lwtof_符号
    add rcx, 2
    跳转 .Lwtof_空格
.Lwtof_符号:
    cmp word ptr [rcx], 0x2D          /* '-' */
    若不等 .Lwtof_正
    mov r10d, 1                       /* 记住负数 */
    add rcx, 2
    跳转 .Lwtof_整数
.Lwtof_正:
    cmp word ptr [rcx], 0x2B          /* '+' */
    若不等 .Lwtof_整数
    add rcx, 2
.Lwtof_整数:
    movzx r8d, word ptr [rcx]         /* 取字符 */
    cmp r8d, 0x30                     /* 非数字就结束 */
    若小于 .Lwtof_整数完
    cmp r8d, 0x39
    若大于 .Lwtof_整数完
    movsd xmm1, qword ptr [rip+.L十之双]
    mulsd xmm0, xmm1                  /* 累加器 *10 */
    sub r8d, 0x30                     /* 字符转数值 */
    cvtsi2sd xmm1, r8d
    addsd xmm0, xmm1                  /* + 当前数字 */
    add rcx, 2
    跳转 .Lwtof_整数
.Lwtof_整数完:
    cmp word ptr [rcx], 0x2E          /* 小数点 */
    若不等 .Lwtof_符号处理
    add rcx, 2                        /* 跳过小数点 */
    movsd xmm1, qword ptr [rip+.L小数一] /* 当前位权重 0.1 */
.Lwtof_小数:
    movzx r8d, word ptr [rcx]
    cmp r8d, 0x30
    若小于 .Lwtof_符号处理
    cmp r8d, 0x39
    若大于 .Lwtof_符号处理
    sub r8d, 0x30                     /* 字符转数值 */
    cvtsi2sd xmm2, r8d
    mulsd xmm2, xmm1                  /* 数字 * 权重 */
    addsd xmm0, xmm2
    movsd xmm2, qword ptr [rip+.L小数一]
    mulsd xmm1, xmm2                  /* 权重再缩小 10 倍 */
    add rcx, 2
    跳转 .Lwtof_小数
.Lwtof_符号处理:
    test r10d, r10d                   /* 负数取反 */
    若零 .Lwtof_返回
    xorpd xmm1, xmm1
    subsd xmm1, xmm0
    movapd xmm0, xmm1
.Lwtof_返回:
    leave
    ret
结束函数

    .section .rdata,"dr"
    .p2align 3
.L小数一:
    .double 0.1                       /* 小数位权重基数 */
.L十之双:
    .double 10.0                      /* 十进制基数 */
    .text
