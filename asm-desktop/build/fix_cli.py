# -*- coding: utf-8 -*-
"""一次性修补：把 xu_cli.S 里 argv 索引统一成“argv[0]=程序、argv[1]=开关、argv[2..]=参数”。"""
import io

PATH = r"d:\MyApp_uc5fec4r\task6_3-202612021825-rewrite\asm-desktop\src\xu_cli.S"

# 行号(1 基) -> 新内容
FIX = {
    204: "    cmp dword ptr [rip+xu_g_argc], 4",
    216: "    cmp dword ptr [rip+xu_g_argc], 5",
    218: "    mov ecx, 4",
    227: "    cmp dword ptr [rip+xu_g_argc], 6",
    229: "    mov ecx, 5",
    236: "    cmp dword ptr [rip+xu_g_argc], 7",
    238: "    mov ecx, 6",
    245: "    cmp dword ptr [rip+xu_g_argc], 8",
    247: "    mov ecx, 7",
    254: "    mov ecx, 2",
    294: "    mov ecx, 3",
    320: "    mov ecx, 3",
    367: "    cmp dword ptr [rip+xu_g_argc], 4",
    375: "    cmp dword ptr [rip+xu_g_argc], 5",
    377: "    mov ecx, 4",
    383: "    mov ecx, 2",
    430: "    mov ecx, 3",
    457: "    mov ecx, 3",
    495: "    cmp dword ptr [rip+xu_g_argc], 3",
    503: "    mov ecx, 2",
    561: "    cmp dword ptr [rip+xu_g_argc], 4",
    573: "    mov ecx, 2",
    580: "    mov ecx, 3",
    596: "    cmp dword ptr [rip+xu_g_argc], 5",
    598: "    mov ecx, 4",
    605: "    cmp dword ptr [rip+xu_g_argc], 6",
    607: "    mov ecx, 5",
    614: "    cmp dword ptr [rip+xu_g_argc], 7",
    616: "    mov ecx, 6",
    651: "    cmp dword ptr [rip+xu_g_argc], 8",
    653: "    mov ecx, 7",
    663: "    cmp dword ptr [rip+xu_g_argc], 9",
    665: "    mov ecx, 8",
    672: "    cmp dword ptr [rip+xu_g_argc], 10",
    674: "    mov ecx, 9",
    681: "    cmp dword ptr [rip+xu_g_argc], 11",
    683: "    mov ecx, 10",
    700: "    mov ecx, 3",
    1201: "    cmp dword ptr [rip+xu_g_argc], 2",
    1208: "    mov ecx, 1",
}

lines = io.open(PATH, encoding="utf-8").read().split("\n")
for no, text in FIX.items():
    lines[no - 1] = text
io.open(PATH, "w", encoding="utf-8", newline="").write("\n".join(lines))
print("fixed", len(FIX), "lines")
