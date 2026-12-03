# -*- coding: utf-8 -*-
"""徐某 ASCII 字符视频播放/导出器 —— Android 启动图标生成脚本。

为什么需要这个脚本：项目只提供 Windows 的 App.ico / App2.ico（512×512 单帧 ICO），
而 Android 要求每个屏幕密度各一张 PNG（48~192 px），并且 API 26+ 还推荐“自适应图标”
（前景层 + 背景层，108dp 画布、内容只占中间 72dp 安全区）。手写 10 张图不现实，
所以用 Pillow 一次性从 ICO 生成，保证两套图标（App / App2）完全同源。

知识点：
  * ICO 里可以内嵌 PNG，Pillow 能直接读成 RGBA；
  * 自适应图标前景必须留白：把内容缩到画布 66%（72/108）再居中，否则会被系统裁掉边角；
  * 圆形图标（roundIcon）用于旧启动器，用圆形蒙版裁一次即可。

用法（在项目根目录执行）：
  python android-java/tools/make_icons.py
"""
from __future__ import annotations

import os

from PIL import Image, ImageDraw

# 当前脚本所在目录（android-java/tools），用于定位源码与输出目录。
HERE = os.path.dirname(os.path.abspath(__file__))
# android-java 目录。
PROJECT = os.path.dirname(HERE)
# 仓库根目录（App.ico 与 App2.ico 放在这里）。
REPO = os.path.dirname(PROJECT)
# 资源根目录。
RES = os.path.join(PROJECT, "app", "src", "main", "res")

# Android 各密度对应的启动图标边长（dp 48 × 密度倍数）。
LAUNCHER_SIZES = {
    "mipmap-mdpi": 48,
    "mipmap-hdpi": 72,
    "mipmap-xhdpi": 96,
    "mipmap-xxhdpi": 144,
    "mipmap-xxxhdpi": 192,
}
# 自适应图标前景层尺寸：108dp × 密度倍数。
ADAPTIVE_SIZES = {
    "mipmap-mdpi": 108,
    "mipmap-hdpi": 162,
    "mipmap-xhdpi": 216,
    "mipmap-xxhdpi": 288,
    "mipmap-xxxhdpi": 432,
}


def load_icon(name: str) -> Image.Image:
    """读取 ICO 并转成 RGBA；读不到就抛错（宁可构建失败也不要生成空白图标）。"""
    # Pillow 的 ICO 插件会自动选取最大的一帧（本项目里是 512×512）。
    img = Image.open(os.path.join(REPO, name))
    # 统一成 RGBA：后面加圆形蒙版、加透明留白都依赖 alpha 通道。
    return img.convert("RGBA")


def round_mask(size: int) -> Image.Image:
    """生成圆形蒙版（白色圆 = 保留，黑色 = 透明）。"""
    # L 模式单通道图，先填全黑（全部透明）。
    mask = Image.new("L", (size, size), 0)
    # 在蒙版上画一个填满整张图的白色圆。
    ImageDraw.Draw(mask).ellipse((0, 0, size - 1, size - 1), fill=255)
    # 返回蒙版，供 putalpha 使用。
    return mask


def make_launcher(src: Image.Image, size: int, round_icon: bool) -> Image.Image:
    """生成一张桌面图标：等比缩放到 size×size，可选圆形裁剪。"""
    # 用 LANCZOS 缩小，边缘更干净（ICO 是 512 的大图，缩到 48 时差别明显）。
    img = src.resize((size, size), Image.LANCZOS)
    # 圆形图标：直接替换 alpha 通道即可得到圆角效果。
    if round_icon:
        img.putalpha(round_mask(size))
    # 返回结果。
    return img


def make_adaptive_foreground(src: Image.Image, size: int) -> Image.Image:
    """生成自适应图标前景层：内容缩到 66%（72/108）居中，四周透明。"""
    # 透明画布，尺寸正好是 108dp。
    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    # 内容边长：72/108 = 2/3，留出安全区，避免被系统裁成圆角/水滴形时切掉主体。
    inner = max(1, int(size * 72.0 / 108.0))
    # 等比缩放原图到内容尺寸。
    content = src.resize((inner, inner), Image.LANCZOS)
    # 居中粘贴（两个方向的偏移相同）。
    offset = (size - inner) // 2
    # 用自身作为蒙版粘贴，保留原图 alpha。
    canvas.paste(content, (offset, offset), content)
    # 返回前景层。
    return canvas


def main() -> None:
    """入口：为 App.ico 与 App2.ico 各生成一套完整图标资源。"""
    # 两套图标：App.ico 作为默认 ic_launcher，App2.ico 作为备用（ic_launcher_alt）。
    sets = [("App.ico", "ic_launcher"), ("App2.ico", "ic_launcher_alt")]
    for ico, base in sets:
        # 读取源图标（512×512 RGBA）。
        src = load_icon(ico)
        for folder, size in LAUNCHER_SIZES.items():
            # 目标目录（按密度分文件夹），不存在就创建。
            out_dir = os.path.join(RES, folder)
            os.makedirs(out_dir, exist_ok=True)
            # 普通方形图标。
            make_launcher(src, size, False).save(os.path.join(out_dir, base + ".png"))
            # 圆形图标（仅主图标需要额外一份 ic_launcher_round）。
            if base == "ic_launcher":
                make_launcher(src, size, True).save(os.path.join(out_dir, base + "_round.png"))
        for folder, size in ADAPTIVE_SIZES.items():
            # 自适应图标的前景层，命名 base + "_foreground"，与 anydpi-v26 的 XML 对应。
            out_dir = os.path.join(RES, folder)
            os.makedirs(out_dir, exist_ok=True)
            make_adaptive_foreground(src, size).save(os.path.join(out_dir, base + "_foreground.png"))
        print("生成完成：", base)


if __name__ == "__main__":
    # 直接执行脚本时生成全部图标。
    main()
