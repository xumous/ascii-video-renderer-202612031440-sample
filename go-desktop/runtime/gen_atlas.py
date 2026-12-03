# -*- coding: utf-8 -*-
"""一次性脚本：把 shared/atlas_base64.txt 转成 go-desktop/src/atlas.go（之后可删除）。"""
import base64
import os
import textwrap

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
SRC = os.path.join(ROOT, "shared", "atlas_base64.txt")
OUT = os.path.join(os.path.dirname(HERE), "src", "atlas.go")

raw = base64.b64decode(open(SRC, "r", encoding="ascii").read())
assert len(raw) == 3391, len(raw)

lines = []
lines.append("// 徐某 ASCII 图集原始字节（由 shared/atlas_base64.txt 自动生成，请勿手改）。")
lines.append("//")
lines.append("// 布局（共 3391 字节，跨语言完全一致，保证逐像素一致）：")
lines.append("//   0    .. 3039 : 95 个可打印 ASCII 字符（32..126）的 4x8 alpha 蒙版，按墨量升序")
lines.append("//   3040 .. 3134 : 95 字节字符顺序（ASCII 码）")
lines.append("//   3135 .. 3390 : 256 字节亮度查找表（下标=亮度 0..255，值=字符序号）")
lines.append("//")
lines.append("// 为什么用 Go 字节切片而不是外部文件：程序单 exe 分发，运行时不依赖任何数据文件；")
lines.append("// 为什么用字面量而不是 base64：避免运行时解码与出错的可能，编译器直接放进只读段。")
lines.append("package main")
lines.append("")
lines.append("// xuAtlasBlob 就是那 3391 字节，声明为数组（不是切片）以便编译期长度可校验。")
lines.append("var xuAtlasBlob = [xuAtlasBlobSize]byte{")
# 每行 16 个字节，行尾注释标注当前偏移。
for off in range(0, len(raw), 16):
    chunk = raw[off:off + 16]
    body = "".join("0x%02x, " % b for b in chunk)
    tag = ""
    if off == 0:
        tag = " // 字符 ' ' 的 4x8 蒙版（几乎全空）"
    elif off == 3040:
        tag = " // 以下是 95 字节字符顺序"
    elif off == 3135:
        tag = " // 以下是 256 字节亮度查找表"
    lines.append("\t%s%s" % (body, tag))
lines.append("}")
lines.append("")

os.makedirs(os.path.dirname(OUT), exist_ok=True)
open(OUT, "w", encoding="utf-8", newline="\n").write("\n".join(lines))
print("wrote", OUT, os.path.getsize(OUT))
