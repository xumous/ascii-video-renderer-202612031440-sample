    .intel_syntax noprefix
    .text
    .globl WinMain
WinMain:
    push rbp
    mov rbp, rsp
    sub rsp, 64
    lea rcx, [rip+hello]
    call xu_cli_out
    mov ecx, 5
    call ExitProcess
    .section .rdata,"dr"
hello:
    .short 0x0048,0x0065,0x006C,0x006C,0x006F,0x000A,0x0000
