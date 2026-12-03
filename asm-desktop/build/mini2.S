    .intel_syntax noprefix
    .text
    .globl WinMain
WinMain:
    push rbp
    mov rbp, rsp
    sub rsp, 64
    call GetCommandLineW
    mov rcx, rax
    lea rdx, [rip+n]
    call CommandLineToArgvW
    mov rdx, rax
    mov eax, dword ptr [rip+n]
    shl eax, 8
    test rdx, rdx
    jnz .Lok
    or eax, 1
.Lok:
    mov ecx, eax
    call ExitProcess
    .comm n, 4, 4
