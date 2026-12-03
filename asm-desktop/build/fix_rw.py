# -*- coding: utf-8 -*-
"""一次性修补：修正 ReadFile/WriteFile 的“第 5 个参数（重叠结构）必须为 NULL”位置。"""
import io
import re

PATH = r"MyApp_uc5fec4r\task6_3-202612021825-rewrite\asm-desktop\src\xu_media.S"
PATH = r"d:\\" + PATH
text = io.open(PATH, encoding="utf-8").read()
# 把“lea r9,[rsp+40] 之后紧跟着 mov [rsp+40],0”的写法改成参数 5 放 [rsp+32]
text = re.sub(r"(lea r9, \[rsp\+40\][^\n]*\n)(\s*)mov qword ptr \[rsp\+40\], 0[^\n]*\n",
              lambda m: m.group(1) + m.group(
                  2) + "mov qword ptr [rsp+32], 0             /* 参数 5：同步 IO，重叠结构必须 NULL */\n",
              text)
io.open(PATH, "w", encoding="utf-8", newline="").write(text)
print("patched")
