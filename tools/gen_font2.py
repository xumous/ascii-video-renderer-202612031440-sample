# -*- coding: utf-8 -*-
"""徐某 ASCII 视频工坊 · 高质量 4x8 字符图集生成器（开发期工具）
思路：用真实等宽字体在 8 倍超采样画布上绘制，再 LANCZOS 缩到 4x8，得到带抗锯齿的
      字符透明度（与原项目 QPainter + 超采样一致），按覆盖率排序取 48 级梯度。
输出：shared/font_data.json（ramp / cover / lut / glyphs[48][8][4]），供所有语言版本内嵌。
"""
import json  # 输出 JSON
from pathlib import Path  # 路径

from PIL import Image, ImageDraw, ImageFont  # 字体栅格化

ROOT = Path(__file__).resolve().parents[1]  # 工程根目录
SS = 8  # 超采样倍数
CW, CH = 4, 8  # 字符格最终像素

FONT_CANDIDATES = [  # 依次尝试的等宽粗体
    "C:/Windows/Fonts/consolab.ttf",
    "C:/Windows/Fonts/CascadiaMono.ttf",
    "C:/Windows/Fonts/DejaVuSansMono-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
]


def load_font(size):  # 找一个可用字体
    for p in FONT_CANDIDATES:  # 逐个尝试
        if Path(p).is_file():  # 存在
            try:  # 加载
                return ImageFont.truetype(p, size), p  # 返回
            except Exception:  # 跳过坏字体
                pass
    return ImageFont.load_default(), "default"  # 兜底


font, font_path = load_font(int(CH * SS * 1.35))  # 字号按原项目比例


def glyph_alpha(ch):  # 计算单个字符 4x8 透明度
    img = Image.new("L", (CW * SS, CH * SS), 0)  # 超采样画布（黑底）
    d = ImageDraw.Draw(img)  # 画笔
    box = d.textbbox((0, 0), ch, font=font)  # 文字包围盒
    tw, th = box[2] - box[0], box[3] - box[1]  # 宽高
    x = (CW * SS - tw) / 2 - box[0]  # 水平居中
    y = (CH * SS - th) / 2 - box[1]  # 垂直居中
    d.text((x, y), ch, fill=255, font=font)  # 白色绘制
    small = img.resize((CW, CH), Image.LANCZOS)  # 缩到字符格
    return [[small.getpixel((x2, y2)) for x2 in range(CW)] for y2 in range(CH)]  # 返回 8x4


chars = []  # (字符, 透明度, 覆盖率)
for code in range(32, 127):  # 95 个可打印 ASCII
    ch = chr(code)  # 字符
    a = glyph_alpha(ch)  # 透明度
    cov = sum(sum(r) for r in a) / (255.0 * CW * CH)  # 覆盖率
    chars.append((ch, a, cov))  # 收集

chars.sort(key=lambda t: t[2])  # 按覆盖率升序
LEVELS = 48  # 48 级梯度
pick = []  # 选中的字符
for i in range(LEVELS):  # 等间隔取
    idx = round(i * (len(chars) - 1) / (LEVELS - 1))  # 映射
    pick.append(chars[idx])  # 收集

pick[0] = (" ", [[0] * CW for _ in range(CH)], 0.0)  # 第一级强制空格，保证纯黑区域无笔画
ramp = "".join(t[0] for t in pick)  # 梯度串
cover = [round(t[2], 5) for t in pick]  # 覆盖率
glyphs = [[[int(v) for v in row] for row in t[1]] for t in pick]  # 48×8×4

lut = []  # 256 项亮度 -> 梯度下标
for v in range(256):  # 遍历亮度
    target = min(v / 255.0, 0.82)  # 与原项目一致的上限
    idx = 0  # 默认最暗
    for i, c in enumerate(cover):  # 逐级
        if c <= target + 1e-9:  # 足够暗
            idx = i  # 记录
        else:
            break  # 结束
    lut.append(idx)  # 记录

data = {"comment": "徐某 ASCII 视频工坊 4x8 抗锯齿字符图集，字体 " + font_path,
        "ramp": ramp, "cover": cover, "lut": lut, "glyphs": glyphs}  # 汇总
out = ROOT / "shared" / "font_data.json"  # 输出路径
out.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")  # 写文件
print("font:", font_path)  # 字体
print("ramp:", ramp)  # 梯度
print("levels:", len(ramp), "size:", out.stat().st_size)  # 统计
