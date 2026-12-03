# -*- coding: utf-8 -*-
"""徐某 ASCII 字符画渲染引擎（Python 版，numpy 向量化实现）。

为什么单独一个模块：GUI、命令行、导出三条路径都要用同一套渲染算法，
放一个模块里可以保证“预览看到的”和“导出的”逐像素一致；同时方便单元自检。

用到的知识：
  * 亮度公式 Rec.709：Y = 0.2126R + 0.7152G + 0.0722B，和原版一致；
  * 字符墨量(coverage)：字符 alpha 蒙版的平均不透明度，用于把字符从“淡”到“浓”排序；
  * 向量化：把“每个字符格独立计算”写成 numpy 数组运算，300 列 × 169 行一帧只要几毫秒，
    纯 Python 循环则会慢几十倍，无法做到 24fps 实时。
"""
from __future__ import annotations

import math

import numpy as np
from PIL import Image

from xu_atlas_data import load_blob

# 图集固定参数：字符格 4×8 像素，与原版 task6_3 完全一致。
CELL_W = 4
CELL_H = 8
# 列数范围，与原版滑块一致。
MIN_COLUMNS = 10
MAX_COLUMNS = 800
# 可打印 ASCII 字符个数：32..126 共 95 个。
GLYPH_COUNT = 95

# 解码图集；模块导入时只做一次，后面所有渲染共用，避免每帧重复解码。
_RAW = load_blob()
# 前 95*32 字节是蒙版，重塑成 (95, 8, 4)，除以 255 变成 0~1 的浮点覆盖度。
_MASKS = (np.frombuffer(_RAW[: GLYPH_COUNT * CELL_W * CELL_H], dtype=np.uint8)
          .reshape(GLYPH_COUNT, CELL_H, CELL_W).astype(np.float32) / 255.0)
# 中间 95 字节是排序后的字符顺序，解码成 str 便于按索引取字符。
_ORDER = _RAW[GLYPH_COUNT * CELL_W * CELL_H: GLYPH_COUNT * CELL_W * CELL_H + GLYPH_COUNT].decode("ascii")
# 最后 256 字节是亮度查找表：下标 = 亮度 0~255，值 = 字符序号。
_LOOKUP = np.frombuffer(_RAW[GLYPH_COUNT * CELL_W * CELL_H + GLYPH_COUNT:], dtype=np.uint8)
# 每个字符的墨量（0~1），用于计算背景色；和生成图集时的排序依据一致。
_COVERAGE = _MASKS.mean(axis=(1, 2))
# Rec.709 亮度权重，提出来避免每帧重复构造。
_WR = np.float32(0.2126)
_WG = np.float32(0.7152)
_WB = np.float32(0.0722)


def style_name() -> str:
    """版本名，标题栏和“关于”对话框共用，改一处即可全局生效。"""
    return "V6 字符视频·跨平台·视频/TXT导出"


def style_detail() -> str:
    """版本说明文字，和原版一致地介绍播放、帧率、导出能力。"""
    return (
        "播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，原视频声音同步输出。\n"
        "帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n"
        "显示：字符图像按原比例最大程度填满窗口；列数用滑块调整（10~800），"
        "字符格固定 4×8 像素，画面比例不变。\n"
        "导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，"
        "不可用时回退 libx264 / libx265；支持编码格式、封装格式、帧率、列数、质量、音频、背景填充。\n"
        "导出文本：可把当前画面导出为 TXT 字符画。\n"
        "长视频修复：音频补静音（apad）后再 -shortest，按视频帧数收尾；"
        "帧数/时长双重校验，残缺文件绝不会报告“已完成”，也不会覆盖同名文件。"
    )


def row_count(src_w: int, src_h: int, columns: int, cell_w: int = CELL_W, cell_h: int = CELL_H) -> int:
    """按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。

    公式：rows = round(columns * srcH * cellW / (srcW * cellH))。
    例：1920×1080、300 列、4×8 格 → 300*1080*4/(1920*8) ≈ 84 行。
    """
    # 参数非法时直接返回 0，调用方会显示“无图像”，避免除零崩溃。
    if src_w <= 0 or src_h <= 0 or columns <= 0:
        return 0
    # 字符格至少 1 像素，防止外部传入 0 导致除零。
    cell_w = max(1, cell_w)
    cell_h = max(1, cell_h)
    # 浮点计算后四舍五入，最少 1 行。
    return max(1, int(round(columns * float(src_h) * cell_w / (float(src_w) * cell_h))))


def _resize_bilinear(rgb: np.ndarray, width: int, height: int) -> np.ndarray:
    """把原帧缩到“列数×行数”的小图，每个像素对应一个字符格。

    用 Pillow 的双线性缩放，等价于 Qt 的 SmoothTransformation，
    对后续取亮度足够，也保留了局部平均效果（不会像最近邻那样丢细节）。
    """
    # PIL 要求 uint8 HxWx3；输入的源帧已经保证是这种格式。
    img = Image.fromarray(rgb, mode="RGB")
    # BILINEAR 比 LANCZOS 快，预览/导出都要每帧调用，速度优先。
    return np.asarray(img.resize((width, height), Image.BILINEAR), dtype=np.uint8)


def _luma(rgb: np.ndarray) -> np.ndarray:
    """计算 0~1 的 Rec.709 亮度；rgb 是 0~255 的浮点数组，最后一维是通道。"""
    # 先加权求和再除以 255，得到与原版 luminance(QColor) 完全一致的浮点亮度。
    return (rgb[..., 0] * _WR + rgb[..., 1] * _WG + rgb[..., 2] * _WB) / np.float32(255.0)


def _luma255(rgb: np.ndarray) -> np.ndarray:
    """计算 0~255 的整数亮度，四舍五入后裁剪，作为查找表下标。"""
    # 原版 luminance255 用 round + clamp；numpy 的 rint 同样是四舍五入到偶数，
    # 对查找表来说差异最多 1 级亮度，肉眼不可见。
    v = np.rint(rgb[..., 0] * _WR + rgb[..., 1] * _WG + rgb[..., 2] * _WB)
    # 裁剪到 0~255，防止浮点误差越界。
    return np.clip(v, 0, 255).astype(np.uint8)


def _scale_color(rgb: np.ndarray, y_target: np.ndarray) -> np.ndarray:
    """保持色相，把颜色整体缩放到指定亮度；峰值超 255 时等比压回，避免偏色。

    对应原版 Xyx::scaledColor。输入输出都是 0~255 浮点，最后一维 3 个通道。
    """
    # 当前亮度；用 maximum 避免 0 亮度除零。
    y = _luma(rgb)
    # 目标亮度为 0 或原色全黑 → 直接返回黑色（与原版 if (y < 1e-6) return 黑 一致）。
    scale = np.where(y < 1e-6, 0.0, y_target / np.maximum(y, 1e-6))
    # 三个通道同乘缩放系数，色相不变。
    out = rgb * scale[..., None]
    # 找出每个像素的最大通道值，超过 255 就整体压回，避免某个通道先溢出造成偏色。
    peak = out.max(axis=-1)
    k = np.where(peak > 255.0, 255.0 / np.maximum(peak, 1e-6), 1.0)
    out = out * k[..., None]
    # 亮度为 0 的像素强制黑，规避 0 * inf 之类的数值噪声。
    out = np.where((y < 1e-6)[..., None], 0.0, out)
    # 裁到合法范围并转 uint8。
    return np.clip(out, 0, 255).astype(np.uint8)


def render_grid(grid: np.ndarray, columns: int, rows: int,
                cell_w: int = CELL_W, cell_h: int = CELL_H,
                fill_background: bool = True) -> np.ndarray:
    """把“列数×行数”的小网格渲染成 (rows*8, columns*4, 3) 的字符画。

    导出视频时 ffmpeg 已经把帧缩放成这个网格，直接渲染可省一次缩放。
    返回 None 之外的数组；参数非法时返回空数组由调用方处理。
    """
    # 尺寸校验：网格必须正好是 columns × rows，否则说明上游算错，直接返回空。
    if grid is None or grid.size == 0 or grid.shape[0] != rows or grid.shape[1] != columns:
        return np.zeros((0, 0, 3), dtype=np.uint8)
    # 统一成浮点，后面所有颜色运算都用 float，最后一次转 uint8，减少中间量化误差。
    src = grid.astype(np.float32)
    # 亮度（0~1）与整数亮度（查表用）。
    luma = _luma(src)
    # 查表得到每个格子用哪个字符；高级索引一次取出全部蒙版，形状 (rows, cols, 8, 4)。
    idx = _LOOKUP[_luma255(src)]
    masks = _MASKS[idx]
    # 前景亮度：原版 wantFg = min(1, t + 0.26)，让笔画比底色亮一点，字符更清楚。
    want_fg = np.minimum(1.0, luma + np.float32(0.26))
    # 前景色：保持色相缩放到目标亮度。
    fg = _scale_color(src, want_fg).astype(np.float32)
    # 背景默认纯黑；勾选“背景颜色填充”时按覆盖率反推背景亮度。
    if fill_background:
        # cov 是该格字符的墨量（0~1），广播到 (rows, cols)。
        cov = _COVERAGE[idx].astype(np.float32)
        # 由“平均亮度 = 墨量*前景亮度 + (1-墨量)*背景亮度”反解背景亮度。
        bg_y = (luma - cov * want_fg) / np.maximum(1e-6, 1.0 - cov)
        # 背景亮度裁剪到 0~1，避免出现负色/过曝。
        bg_y = np.clip(bg_y, 0.0, 1.0)
        # 背景色同样保持色相。
        bg = _scale_color(src, bg_y).astype(np.float32)
    else:
        # 纯黑背景：形状与 fg 相同，方便后面统一广播。
        bg = np.zeros_like(fg)
    # 在背景色和前景色之间按蒙版 alpha 线性插值：
    # 形状从 (r,c,3) 扩成 (r,c,1,1,3)，蒙版 (r,c,8,4,1)，得到 (r,c,8,4,3)。
    out = bg[:, :, None, None, :] + (fg - bg)[:, :, None, None, :] * masks[..., None]
    # 把 (行,列,格高,格宽,通道) 重排成图像的 (行*格高, 列*格宽, 通道)。
    out = out.transpose(0, 2, 1, 3, 4).reshape(rows * cell_h, columns * cell_w, 3)
    # 四舍五入并裁剪，得到可直接保存/显示的 RGB 图。
    return np.clip(np.rint(out), 0, 255).astype(np.uint8)


def render(frame_rgb: np.ndarray, columns: int,
           cell_w: int = CELL_W, cell_h: int = CELL_H,
           fill_background: bool = True) -> np.ndarray:
    """把任意尺寸的 RGB 帧渲染成字符画；预览、导出静态图都走这里。"""
    # 空帧直接返回空，调用方据此保持界面不变。
    if frame_rgb is None or frame_rgb.size == 0:
        return np.zeros((0, 0, 3), dtype=np.uint8)
    # 列数限制在合法范围，防止外部传 0 或超大值拖垮内存。
    columns = int(max(MIN_COLUMNS, min(MAX_COLUMNS, columns)))
    # 源帧高宽。
    src_h, src_w = int(frame_rgb.shape[0]), int(frame_rgb.shape[1])
    # 计算字符行数；为 0 说明源帧尺寸非法。
    rows = row_count(src_w, src_h, columns, cell_w, cell_h)
    if rows <= 0:
        return np.zeros((0, 0, 3), dtype=np.uint8)
    # 先缩到“一格一像素”的小图，再复用网格渲染，避免重复实现两套颜色逻辑。
    small = _resize_bilinear(frame_rgb, columns, rows)
    return render_grid(small, columns, rows, cell_w, cell_h, fill_background)


def text_art(frame_rgb: np.ndarray, columns: int,
             cell_w: int = CELL_W, cell_h: int = CELL_H) -> str:
    """把一帧完整图像转成纯文本字符画（每个字符格一个 ASCII 字符）。"""
    # 空帧返回空串，导出时提示失败。
    if frame_rgb is None or frame_rgb.size == 0:
        return ""
    # 列数限制与渲染一致，保证 TXT 和 PNG 的构图一致。
    columns = int(max(MIN_COLUMNS, min(MAX_COLUMNS, columns)))
    src_h, src_w = int(frame_rgb.shape[0]), int(frame_rgb.shape[1])
    rows = row_count(src_w, src_h, columns, cell_w, cell_h)
    if rows <= 0:
        return ""
    # 缩到网格尺寸后查表取字符。
    small = _resize_bilinear(frame_rgb, columns, rows)
    return text_art_grid(small, columns, rows)


def text_art_grid(grid: np.ndarray, columns: int, rows: int) -> str:
    """把已经是“列×行”的网格直接转成 TXT；播放/导出时避免二次缩放导致比例错乱。"""
    # 尺寸校验：上游必须给出准确列行数。
    if grid is None or grid.size == 0 or grid.shape[0] != rows or grid.shape[1] != columns:
        return ""
    # 查表得到每个格子的字符下标。
    idx = _LOOKUP[_luma255(grid.astype(np.float32))]
    # 逐行拼接字符 + 换行。
    lines = []
    for y in range(rows):
        lines.append("".join(_ORDER[i] for i in idx[y]))
    return "\n".join(lines) + "\n"


def load_image_rgb(path: str) -> np.ndarray:
    """读取图片为 RGB numpy 数组；失败返回空数组，由调用方提示。"""
    try:
        # Pillow 自动识别 bmp/png/jpg/gif/webp 等格式。
        with Image.open(path) as im:
            # convert("RGB") 统一去掉 alpha/调色板，后续只处理三通道。
            return np.asarray(im.convert("RGB"), dtype=np.uint8)
    except Exception:
        # 任何读取异常都当成“无法读取”，不向上抛，GUI 更好处理。
        return np.zeros((0, 0, 3), dtype=np.uint8)


def save_png(rgb: np.ndarray, path: str) -> bool:
    """把渲染结果保存为 PNG/JPEG（按扩展名决定格式），成功返回 True。"""
    # 空图不保存，避免生成 0 字节文件。
    if rgb is None or rgb.size == 0:
        return False
    try:
        # Image.fromarray 支持 uint8 HxWx3；save 会根据扩展名选择编码器。
        Image.fromarray(rgb, mode="RGB").save(path)
        return True
    except Exception:
        # 磁盘满、路径无权限等统一返回失败，由界面弹提示。
        return False
