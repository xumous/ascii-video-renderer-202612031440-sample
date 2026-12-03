# -*- coding: utf-8 -*-
"""把 src/xu_strings.txt 里的 UTF-8 文案编译成 UTF-16LE 汇编数据段。

为什么需要这一步：Win32 的 W 版 API 只认 UTF-16，而汇编没有“宽字符串字面量”
语法，所以用本脚本把每行 `名字 = 文本` 转成 .short 序列，产出一份
xu_strings.S（含详细中文注释），再交给汇编器。
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "src", "xu_strings.txt")
DST = os.path.join(HERE, "..", "src", "xu_strings.S")


def unescape(text: str) -> str:
    """把文案里的 \\n、\\0、\\\\ 转义还原成真实字符。"""
    out = []
    i = 0
    while i < len(text):
        c = text[i]
        if c == "\\" and i + 1 < len(text):
            n = text[i + 1]
            if n == "n":
                out.append("\n")
            elif n == "0":
                out.append("\0")
            elif n == "\\":
                out.append("\\")
            elif n == "t":
                out.append("\t")
            elif n == "r":
                out.append("\r")
            else:
                out.append(c)
                out.append(n)
            i += 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def esc_comment(text: str) -> str:
    """注释里不能出现 */，把斜杠换成全角，避免把注释提前结束。"""
    return text.replace("*/", "*／").replace("\n", "\\n").replace("\0", "\\0")


def main() -> int:
    lines = []
    lines.append("/* ============================================================================")
    lines.append(" * xu_strings.S —— 界面文案（UTF-16LE 汇编数据段，由 build/gen_strings.py 生成）")
    lines.append(" *")
    lines.append(" * 为什么单独一份：Win32 的 W 版 API 要用 UTF-16 字符串，汇编没有宽字面量语法；")
    lines.append(" * 这里把 src/xu_strings.txt 的中文文案逐字符展开成 .short，程序里按标签取地址")
    lines.append(" * 传给 MessageBoxW / CreateWindowExW / SetWindowTextW 等 API，中文不会乱码。")
    lines.append(" * 末端的 .short 0 是 C 风格的字符串结束符，API 靠它判断长度。")
    lines.append(" * ==========================================================================*/")
    lines.append('    .section .rdata,"dr"')
    lines.append("    .p2align 4")
    count = 0
    with open(SRC, encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip("\r\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            if "=" not in line:
                continue
            name, text = line.split("=", 1)
            name = name.strip()
            # 只去掉“等号后那一个分隔空格”，保留文案自身的首尾空格
            # （ffmpeg 参数片段需要以空格开头，削掉就会把参数粘在一起）。
            if text.startswith(" "):
                text = text[1:]
            text = unescape(text)
            code_units = []
            data = text.encode("utf-16le")
            for i in range(0, len(data), 2):
                code_units.append(data[i] | (data[i + 1] << 8))
            code_units.append(0)
            lines.append('    .globl xu_s_%s            /* 导出符号：全局可引用 */' % name)
            lines.append("xu_s_%s:                  /* 文案：%s */" % (name, esc_comment(text)))
            # 每行 8 个码元，便于阅读与 diff。
            for i in range(0, len(code_units), 8):
                chunk = code_units[i:i + 8]
                lines.append("    .short " + ",".join("0x%04X" % u for u in chunk))
            count += 1
    lines.append("")
    open(DST, "w", encoding="utf-8", newline="\r\n").write("\n".join(lines))
    print("strings: %d -> %s" % (count, DST))
    return 0


if __name__ == "__main__":
    sys.exit(main())
