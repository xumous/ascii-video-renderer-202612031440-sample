# -*- coding: utf-8 -*-
"""跨语言一致性校验：Java(Android) 引擎 vs Python(python-tk) 引擎，逐像素比较。

为什么做这件事：SPEC 要求“图集与算法与 python-tk/src/xu_ascii.py 完全一致”。
Android 版没法在这台机器上跑（没有模拟器），但渲染核心 renderGrid 是纯 int[] 运算，
用桩类把它放到普通 JVM 上跑，再与 Python 版对同一份网格求值，就能证明两端一致。

步骤：
  1. 生成确定性测试网格（渐变 + 伪随机），写成 grid.txt；
  2. 调 java Harness 用 Android 版引擎算 ARGB 像素与 TXT；
  3. 用 python 的 render_grid / text_art_grid 算期望值；
  4. 逐像素比较，统计最大差值、差异数量，并比较 TXT 是否完全相同。
"""
from __future__ import annotations

import os
import random
import subprocess
import sys

import numpy as np

# 项目根目录（android-java/tools/verify → 上三级）。
HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.dirname(os.path.dirname(HERE))
REPO = os.path.dirname(PROJECT)
# 把 python-tk/src 加入模块搜索路径，直接复用官方 Python 引擎。
sys.path.insert(0, os.path.join(REPO, "python-tk", "src"))

import xu_ascii  # noqa: E402  依赖 numpy/Pillow，tools-venv 里已装好

# 测试网格尺寸：故意用非 2 的幂，覆盖边界对齐情况。
COLS = 57
ROWS = 23


def make_grid(seed: int = 20261202) -> np.ndarray:
    """构造确定性测试网格：横向渐变 + 纵向渐变 + 少量随机噪声。"""
    # 固定随机种子，保证每次生成的网格相同，便于复现。
    rnd = random.Random(seed)
    # 先建空数组（uint8，0~255）。
    grid = np.zeros((ROWS, COLS, 3), dtype=np.uint8)
    # 逐行逐列填充。
    for y in range(ROWS):
        for x in range(COLS):
            # 水平渐变到 255，垂直方向做衰减，形成明暗层次。
            r = int(255 * x / (COLS - 1))
            g = int(255 * y / (ROWS - 1))
            b = int(255 * (1.0 - (x + y) / float(COLS + ROWS - 2)))
            # 叠加 ±12 的噪声，覆盖查找表相邻档位。
            r = max(0, min(255, r + rnd.randint(-12, 12)))
            g = max(0, min(255, g + rnd.randint(-12, 12)))
            b = max(0, min(255, b + rnd.randint(-12, 12)))
            grid[y, x] = (r, g, b)
    return grid


def write_grid_txt(grid: np.ndarray, path: str) -> None:
    """把网格写成 “r,g,b” 逗号分隔的文本，供 Java 侧读取。"""
    lines = []
    for y in range(grid.shape[0]):
        parts = []
        for x in range(grid.shape[1]):
            r, g, b = grid[y, x]
            parts.extend([str(int(r)), str(int(g)), str(int(b))])
        lines.append(",".join(parts))
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def run_java(grid_txt: str, out_bin: str, out_txt: str, fill: int) -> str:
    """调用 JVM 版引擎，返回它的标准输出。"""
    java_home = r"C:\Java2025\jdk-19.0.2"
    java = os.path.join(java_home, "bin", "java.exe")
    # 工作目录用校验目录，classpath 指向 out。
    out_dir = os.path.join(HERE, "out")
    proc = subprocess.run(
        [java, "-cp", out_dir, "Harness", grid_txt, out_bin, out_txt, str(fill)],
        capture_output=True, text=True, encoding="utf-8", errors="replace")
    if proc.returncode != 0:
        raise RuntimeError("Java 侧执行失败：" + proc.stderr)
    return proc.stdout.strip()


def compare(fill: int) -> int:
    """对指定 fill 模式做一次完整比较，返回失败项数量。"""
    grid = make_grid()
    grid_txt = os.path.join(HERE, "grid.txt")
    out_bin = os.path.join(HERE, "java_%d.bin" % fill)
    out_txt = os.path.join(HERE, "java_%d.txt" % fill)
    write_grid_txt(grid, grid_txt)
    info = run_java(grid_txt, out_bin, out_txt, fill)

    # Python 侧期望值：与 Android 引擎同一份图集、同一套公式。
    expected = xu_ascii.render_grid(grid.astype(np.float32), COLS, ROWS,
                                    fill_background=bool(fill))
    with open(out_bin, "rb") as f:
        raw = f.read()
    got = np.frombuffer(raw, dtype=">u4").reshape(expected.shape[0], expected.shape[1])
    # Java 输出是 ARGB（带 0xFF000000），Python 是 RGB 三通道，取低 24 位比较。
    got_rgb = got & 0x00FFFFFF
    exp_rgb = (expected[:, :, 0].astype(np.uint32) << 16) \
              | (expected[:, :, 1].astype(np.uint32) << 8) \
              | expected[:, :, 2].astype(np.uint32)
    diff = np.abs(got_rgb.astype(np.int64) - exp_rgb.astype(np.int64))
    # 逐通道拆开看最大误差。
    d_r = np.abs(((got_rgb >> 16) & 0xFF).astype(np.int64) - expected[:, :, 0].astype(np.int64))
    d_g = np.abs(((got_rgb >> 8) & 0xFF).astype(np.int64) - expected[:, :, 1].astype(np.int64))
    d_b = np.abs((got_rgb & 0xFF).astype(np.int64) - expected[:, :, 2].astype(np.int64))
    max_err = int(max(d_r.max(), d_g.max(), d_b.max()))
    # 完全相同的像素占比。
    same_ratio = float(np.mean((d_r == 0) & (d_g == 0) & (d_b == 0)))

    # TXT 比较：同一份网格查表得到的字符必须完全一致。
    exp_text = xu_ascii.text_art_grid(grid.astype(np.float32), COLS, ROWS)
    with open(out_txt, "r", encoding="utf-8") as f:
        got_text = f.read()

    print("fill=%d  %s" % (fill, info))
    print("  像素：最大单通道误差 = %d，完全一致比例 = %.4f%%（差异 %d / %d 像素）"
          % (max_err, same_ratio * 100, int(np.sum(diff > 0)), diff.size))
    print("  TXT ：一致 = %s（Java %d 字符 / Python %d 字符）"
          % (got_text == exp_text, len(got_text), len(exp_text)))
    failures = 0
    # 允许 ±1 的量化误差（Python 用 float32+rint，Java 用 float+Math.round）。
    if max_err > 1:
        failures += 1
    if got_text != exp_text:
        failures += 1
    return failures


def main() -> None:
    """跑 fill=1 与 fill=0 两种模式。"""
    total = compare(1) + compare(0)
    print("结论：", "PASS（Java 与 Python 引擎一致）" if total == 0 else
    "FAIL（%d 项不一致）" % total)
    sys.exit(0 if total == 0 else 1)


if __name__ == "__main__":
    main()
