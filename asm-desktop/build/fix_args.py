# -*- coding: utf-8 -*-
"""一次性修补：x64 有栈帧（push rbp; mov rbp,rsp）时，第 5 个及以后的参数
实际位于 [rbp+48] 起（[rbp+16] 是 32 字节影子空间），这里把偏移统一 +32。"""
import io
import re

PATHS = [
    r"d:\MyApp_uc5fec4r\task6_3-202612021825-rewrite\asm-desktop\src\xu_engine.S",
]

for p in PATHS:
    text = io.open(p, encoding="utf-8").read()


    def shift(m):
        n = int(m.group(1))
        return "[rbp+%d]" % (n + 32) if n > 0 else m.group(0)


    new = re.sub(r"\[rbp\+(\d+)\]", shift, text)
    # row_count 没有栈帧，入口 rsp=S-8，第 5 个参数在 rsp+40
    new = new.replace("mov eax, dword ptr [rsp+8]        /* 本函数没有 push，第 5 个参数在 rsp+8（入口约定） */",
                      "mov eax, dword ptr [rsp+40]       /* 无栈帧：入口 rsp=返回地址，第 5 个参数在 rsp+40 */")
    io.open(p, "w", encoding="utf-8", newline="").write(new)
    print("patched", p)
