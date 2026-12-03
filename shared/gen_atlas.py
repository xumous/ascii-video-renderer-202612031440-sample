# -*- coding: utf-8 -*-
"""
徐某 ASCII 字符图集生成器（全部版本共用同一份图集，保证跨语言渲染效果完全一致）。
算法与原始 Qt 版 Xyx::makeGlyph 完全对齐：
  1. 用等宽粗体字体把每个可打印 ASCII 字符（32~126）画在 6 倍超采样画布上并居中；
  2. 用 LANCZOS 缩回 4x8 像素，取 alpha 通道作为“笔画覆盖蒙版”；
  3. coverage = 蒙版平均不透明度，用于把字符按“墨量”从少到多排序；
  4. 为亮度 0~255 建查找表：target = min(v/255, 0.82)，取 coverage <= target 的最后一个字符。
输出：ascii_atlas.json（便于阅读/调试）、atlas_base64.txt（便于嵌入各语言源码）。
"""
import base64
import json
import os
from PIL import Image, ImageDraw, ImageFont

# 字符格尺寸：与原版一致（4 宽 8 高）。改这里会同时改变所有版本的效果，必须谨慎。
CELL_W = 4
CELL_H = 8
# 超采样倍数：原版 kSuperSample = 6，先在 24x48 画布上精细绘制再缩小，避免小字号糊成一团。
SS = 6
# 字体像素大小：原版 font.setPixelSize(cellH * SS * 1.35) = 64，加粗让笔画在小格子里更清晰。
FONT_PX = int(CELL_H * SS * 1.35)
# 依次尝试的等宽字体：Consolas 在 Windows 上最接近原版；Linux 上会退化到 DejaVu Sans Mono。
FONT_CANDIDATES = [
    r"C:\Windows\Fonts\consolab.ttf",  # Consolas Bold
    r"C:\Windows\Fonts\consola.ttf",  # Consolas
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
]


def pick_font():
    """按优先级选出第一个存在的字体文件；找不到就直接报错，避免悄悄生成错误图集。"""
    for path in FONT_CANDIDATES:
        if os.path.exists(path):
            return path
    raise SystemExit("找不到等宽字体，请修改 FONT_CANDIDATES")


def make_glyph(ch, font):
    """把一个字符渲染成 4x8 的 alpha 蒙版，并返回 (字符, 蒙版字节, 平均覆盖率)。"""
    # 超采样画布：transparent 背景，只保留字符本身的 alpha。
    big = Image.new("L", (CELL_W * SS, CELL_H * SS), 0)
    draw = ImageDraw.Draw(big)
    # getbbox 给出字符紧致包围盒（等价于 QFontMetricsF::boundingRect），用于水平/垂直居中。
    left, top, right, bottom = draw.textbbox((0, 0), ch, font=font)
    w = right - left
    h = bottom - top
    # 居中坐标：把包围盒中心对准格子中心。
    x = (CELL_W * SS - w) / 2.0 - left
    y = (CELL_H * SS - h) / 2.0 - top
    draw.text((x, y), ch, fill=255, font=font)
    # 缩小到目标格子尺寸，LANCZOS 平滑采样，得到灰度（即 alpha）图。
    cell = big.resize((CELL_W, CELL_H), Image.LANCZOS)
    data = bytes(cell.tobytes())
    coverage = sum(data) / (255.0 * CELL_W * CELL_H)
    return ch, data, coverage


def main():
    font_path = pick_font()
    # 用 6 倍超采样下的像素字号建字体对象；PIL 的 size 就是像素高度，和 Qt 的 setPixelSize 等价。
    font = ImageFont.truetype(font_path, FONT_PX)
    glyphs = [make_glyph(chr(c), font) for c in range(32, 127)]
    # 按墨量从少到多排序；亮度越低选越靠前的字符（空格 -> . -> : -> ... -> @）。
    glyphs.sort(key=lambda g: g[2])
    # 查找表：256 个亮度值各对应一个字符下标。
    lookup = []
    for v in range(256):
        target = min(v / 255.0, 0.82)
        index = 0
        for i, g in enumerate(glyphs):
            if g[2] <= target + 1e-9:
                index = i
            else:
                break
        lookup.append(index)

    order = "".join(g[0] for g in glyphs)
    # 二进制图集布局：95*32 字节蒙版 + 95 字节字符顺序 + 256 字节查找表。
    blob = b"".join(g[1] for g in glyphs) + order.encode("ascii") + bytes(lookup)
    # 生成 JSON（中英对照注释放在同级 README 里，JSON 自身保持纯数据，方便各语言解析）。
    out = {
        "cellW": CELL_W,
        "cellH": CELL_H,
        "superSample": SS,
        "fontPx": FONT_PX,
        "font": os.path.basename(font_path),
        "order": order,
        "lookup": lookup,
        "coverage": [round(g[2], 6) for g in glyphs],
        "maskBase64": base64.b64encode(b"".join(g[1] for g in glyphs)).decode("ascii"),
        "blobBase64": base64.b64encode(blob).decode("ascii"),
    }
    here = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(here, "ascii_atlas.json"), "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False, indent=1)
    with open(os.path.join(here, "atlas_base64.txt"), "w", encoding="ascii") as f:
        f.write(out["blobBase64"])
    print("glyph order:", order)
    print("blob bytes:", len(blob), "base64 chars:", len(out["blobBase64"]))
    print("coverage space/./@:", glyphs[0][2], glyphs[1][2], glyphs[-1][2])

    # 预览图：把 95 个字形按顺序放大画出来，人工确认每个格子不是糊的。
    preview = Image.new("RGB", (95 * CELL_W * 6, CELL_H * 6 * 2), (0, 0, 0))
    for i, (ch, mask, cov) in enumerate(glyphs):
        cell = Image.frombytes("L", (CELL_W, CELL_H), mask).resize(
            (CELL_W * 6, CELL_H * 6), Image.NEAREST
        )
        preview.paste(Image.merge("RGB", (cell, cell, cell)), (i * CELL_W * 6, 0))
        # 第二行用中等灰度再画一遍，模拟实际视频里的中间调字符。
        mid = cell.point(lambda p: int(p * 0.6))
        preview.paste(Image.merge("RGB", (mid, mid, mid)), (i * CELL_W * 6, CELL_H * 6))
    preview.save(os.path.join(here, "atlas_preview.png"))
    print("preview saved")


if __name__ == "__main__":
    main()
