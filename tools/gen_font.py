# -*- coding: utf-8 -*-
"""徐某 ASCII 视频工坊 —— 点阵字库与字符密度表生成器（开发期工具，不参与发布）
作用：
1) 解析 font8x8_basic.h，取出 ASCII 32..126 共 95 个 8x8 点阵字形；
2) 按原项目 4x8 的字符格宽高比做水平 2:1 抽样，算出每个字符的"墨迹覆盖率"；
3) 按覆盖率排序、去重、等间隔抽取，得到 40 级字符梯度表（越靠后越亮/越密）；
4) 生成 shared/font_data.json 供各语言版本内嵌，保证 20 多个版本渲染结果完全一致。
"""
import json  # 读写 JSON：把字体与梯度表落盘，供其余语言版本引用
import re  # 正则：从头文件里抓取每行的 8 个十六进制字节
from pathlib import Path  # 路径处理：跨平台定位工程目录

ROOT = Path(__file__).resolve().parents[1]  # 工程根目录（tools 的上一级）
HEADER = ROOT / "shared" / "font8x8_basic.h"  # 字体头文件路径
OUT = ROOT / "shared" / "font_data.json"  # 生成结果路径

text = HEADER.read_text(encoding="utf-8", errors="ignore")  # 一次性读入头文件文本
rows = re.findall(r"\{\s*((?:0x[0-9A-Fa-f]{2}\s*,\s*){7}0x[0-9A-Fa-f]{2})\s*\}", text)  # 抓取每行 8 字节
assert len(rows) >= 128, f"字体行数不足：{len(rows)}"  # 头文件应包含 128 个字符，校验防止解析错误
font = []  # 存放 128 个字符的点阵（每个 8 字节）
for row in rows[:128]:  # 只取前 128 个（U+0000..U+007F）
    font.append([int(x, 16) for x in re.findall(r"0x([0-9A-Fa-f]{2})", row)])  # 转成 0..255 的整数


def cell_alpha(code: int):  # 把 8x8 字形转成 4x8 的灰度（0..255），与运行期渲染一致
    out = []  # 结果：8 行 × 4 列
    glyph = font[code]  # 该字符的 8 行点阵
    for y in range(8):  # 逐行
        line = glyph[y]  # 当前行的 8 位
        vals = []  # 该行 4 个像素
        for x in range(4):  # 每两个横向像素合并成一个（水平 2:1 抽样，抵消字符格 4x8 的扁宽）
            b0 = (line >> (7 - x * 2)) & 1  # 左像素
            b1 = (line >> (6 - x * 2)) & 1  # 右像素
            vals.append((b0 + b1) * 127)  # 0/127/254 三档灰度，近似抗锯齿
        out.append(vals)  # 收集该行
    return out  # 返回 4x8 灰度


def coverage(code: int) -> float:  # 计算字符墨迹覆盖率（0..1）
    alpha = cell_alpha(code)  # 取灰度
    return sum(sum(r) for r in alpha) / (255.0 * 32.0)  # 32 个像素的总亮度归一化


chars = [(chr(c), coverage(c)) for c in range(32, 127)]  # 95 个可打印 ASCII 字符及覆盖率
chars.sort(key=lambda t: t[1])  # 按覆盖率从低到高排序（暗 -> 亮）
LEVELS = 48  # 目标梯度级数：兼顾亮度层次与字形多样性
pick = []  # 等间隔抽取的字符
for i in range(LEVELS):  # 均匀取 LEVELS 个点（允许相邻级覆盖率接近，但字形不同，画面更有"字符画"质感）
    idx = round(i * (len(chars) - 1) / (LEVELS - 1))  # 线性映射到排序后字符表下标
    pick.append(chars[idx])  # 记录字符与覆盖率

# 首字符强制为空格（覆盖率 0），保证纯黑区域完全无笔画
pick[0] = (" ", 0.0)  # 覆盖率为 0
ramp = "".join(ch for ch, _ in pick)  # 梯度字符串
covers = [round(c, 5) for _, c in pick]  # 对应的覆盖率

# 生成 256 项亮度 -> 梯度下标的查找表：先按覆盖率找"不超过目标亮度"的最大级
lut = []  # 查找表
for v in range(256):  # 亮度 0..255
    target = min(v / 255.0, 0.82)  # 与原项目一致：上限 0.82，避免最亮处全部变成 @
    idx = 0  # 默认最暗
    for i, cov in enumerate(covers):  # 逐级比较
        if cov <= target + 1e-9:  # 该级足够暗
            idx = i  # 更新
        else:
            break  # 已超过目标亮度，停止
    lut.append(idx)  # 记录

data = {  # 汇总输出
    "comment": "徐某 ASCII 视频工坊 8x8 点阵字库（ASCII 32..126）与字符梯度表，公共领域字体 font8x8",
    "ramp": ramp,  # 字符梯度
    "cover": covers,  # 每级覆盖率
    "lut": lut,  # 亮度查找表
    "glyphs": [font[c] for c in range(32, 127)],  # 95 个字形点阵
}
OUT.write_text(json.dumps(data, ensure_ascii=False, indent=1), encoding="utf-8")  # 写文件
print("ramp =", ramp)  # 打印便于人工检查
print("levels =", LEVELS, "font bytes =", len(data["glyphs"]) * 8)  # 统计
print("saved", OUT)  # 输出路径
