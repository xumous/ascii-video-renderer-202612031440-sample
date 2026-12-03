    .intel_syntax noprefix
    .text
    .globl WinMain
WinMain:
    push rbp
    mov rbp, rsp
    sub rsp, 64
    lea rcx, [rip+msg]
    lea rdx, [rip+cap]
    mov r8d, 0
    call MessageBoxA
    mov ecx, 7
    call ExitProcess
    .section .rdata,"dr"
msg: .asciz "hello from asm"
cap: .asciz "test"
