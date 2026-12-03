/* 临时占位（仅用于先验证命令行链路，正式界面由 xu_ui.S 提供） */
    .intel_syntax noprefix
    .text
    .globl xu_ui_create
xu_ui_create:
    xor eax, eax
    ret
    .globl xu_ui_loop
xu_ui_loop:
    xor eax, eax
    ret
