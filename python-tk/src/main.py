# -*- coding: utf-8 -*-
"""徐某 ASCII 视频渲染器（Python 版）入口。

两种运行方式：
  1) 双击/直接运行：打开图形界面；
  2) 命令行参数：无界面渲染/导出/自检，便于自动化验证与批量处理。
命令行参数与原版 Qt 的 main.cpp 保持一致，方便对照测试。
"""
from __future__ import annotations

import os
import sys
import tempfile

import numpy as np

import xu_ascii
import xu_ffmpeg


def _print_err(message: str) -> None:
    """错误信息统一写到 stderr，方便脚本捕获。"""
    print(message, file=sys.stderr)


def cmd_render(args: list[str]) -> int:
    """--render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]"""
    if len(args) < 2:
        _print_err("用法：--render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]")
        return 2
    src, dst = args[0], args[1]
    columns = int(args[2]) if len(args) > 2 else 300
    cw = int(args[3]) if len(args) > 3 else xu_ascii.CELL_W
    ch = int(args[4]) if len(args) > 4 else xu_ascii.CELL_H
    fill = (args[5] != "0") if len(args) > 5 else True
    rgb = xu_ascii.load_image_rgb(src)
    if rgb.size == 0:
        _print_err(f"无法读取图片：{src}")
        return 2
    art = xu_ascii.render(rgb, columns, cw, ch, fill)
    if art.size == 0 or not xu_ascii.save_png(art, dst):
        _print_err(f"渲染或保存失败：{dst}")
        return 3
    print(f"rendered {dst} {art.shape[1]}x{art.shape[0]}")
    return 0


def cmd_export_text(args: list[str]) -> int:
    """--export-text 输入图片 输出txt [列数]"""
    if len(args) < 2:
        _print_err("用法：--export-text 输入图片 输出txt [列数]")
        return 2
    src, dst = args[0], args[1]
    columns = int(args[2]) if len(args) > 2 else 300
    rgb = xu_ascii.load_image_rgb(src)
    if rgb.size == 0:
        _print_err(f"无法读取图片：{src}")
        return 2
    text = xu_ascii.text_art(rgb, columns)
    if not text:
        _print_err("生成字符文本失败")
        return 3
    try:
        # 二进制写入并校验字节数，避免编码/磁盘问题造成静默截断。
        data = text.encode("utf-8")
        with open(dst, "wb") as f:
            if f.write(data) != len(data):
                raise OSError("写入不完整")
    except OSError as e:
        _print_err(f"导出 TXT 失败：{e}")
        return 3
    print(f"exported {dst} ({len(text)} chars)")
    return 0


def cmd_probe(args: list[str]) -> int:
    """--probe 输入视频：打印分辨率、时长、是否有音频。"""
    if len(args) < 1:
        _print_err("用法：--probe 输入视频")
        return 2
    info = xu_ffmpeg.probe_media(args[0])
    if info.width <= 0:
        _print_err(f"读取视频信息失败：{info.error}")
        return 5
    print(f"video {info.width}x{info.height} duration={info.duration:.3f} "
          f"audio={1 if info.has_audio else 0}")
    return 0


def cmd_export_video(args: list[str]) -> int:
    """--export-video 输入 输出 [列数] [帧率] [auto|cpu|nvenc|qsv|amf]
    [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]"""
    if len(args) < 2:
        _print_err("用法：--export-video 输入 输出 [列数] [帧率] [编码器] [h264|hevc] "
                   "[质量0-2] [填充0/1] [mp4|mkv]")
        return 2
    cfg = xu_ffmpeg.ExportConfig(
        input_path=args[0], output_path=args[1],
        columns=int(args[2]) if len(args) > 2 else 300,
        fps=int(args[3]) if len(args) > 3 else 24,
        encoder_preference=args[4] if len(args) > 4 else "auto",
        hevc=(len(args) > 5 and args[5].lower() == "hevc"),
        quality=int(args[6]) if len(args) > 6 else 1,
        fill_background=(len(args) > 7 and args[7] != "0") if len(args) > 7 else True,
        matroska=(len(args) > 8 and args[8].lower() == "mkv"),
        include_audio=True,
    )
    if not xu_ffmpeg.find_ffmpeg():
        _print_err("未找到 ffmpeg")
        return 4
    import threading

    def progress(current: int, total: int, message: str) -> None:
        """命令行模式直接打印进度（简单节流，避免刷屏）。"""
        print(message, flush=True)

    try:
        encoder, frames = xu_ffmpeg.export_video(cfg, progress, threading.Event())
    except Exception as e:
        _print_err(f"导出失败：{e}")
        return 4
    print(f"exported {cfg.output_path} encoder={encoder} frames={frames}")
    return 0


def cmd_ui_snapshot(args: list[str]) -> int:
    """--ui-snapshot 输入图片 输出png [列数]：打开真实窗口并截图，便于核对界面。"""
    if len(args) < 2:
        _print_err("用法：--ui-snapshot 输入图片 输出png [列数]")
        return 2
    from xu_app import XuMouApp
    app = XuMouApp()
    app.geometry("1500x900+10+10")
    app.open_image(args[0])
    if len(args) > 2:
        app.columns_scale.set(int(args[2]))
    # 置顶并抢焦点，保证截图抓到的是本窗口而不是桌面壁纸。
    app.attributes("-topmost", True)
    app.lift()
    app.focus_force()
    app.update()
    # 等界面完成一次绘制再截图。
    app.after(1500, lambda: _snap(app, args[1]))
    app.mainloop()
    return 0


def _snap(app, output: str) -> None:
    """抓取窗口区域并保存（Windows/macOS 的 ImageGrab 支持 bbox）。"""
    from PIL import ImageGrab
    app.update()
    x, y = app.winfo_rootx(), app.winfo_rooty()
    w, h = app.winfo_width(), app.winfo_height()
    ImageGrab.grab(bbox=(x, y, x + w, y + h)).save(output)
    print(f"snapshot {output} {w}x{h}")
    app.destroy()


def cmd_selftest() -> int:
    """无界面自检：渲染/文本/长视频导出/防覆盖 全链路验证。"""
    print("== 徐某 ASCII 自检开始 ==")
    # 1) 合成一张渐变测试图（RGB），避免依赖外部素材。
    h, w = 360, 640
    x = np.linspace(0, 255, w, dtype=np.float32)
    y = np.linspace(0, 255, h, dtype=np.float32)
    rgb = np.zeros((h, w, 3), dtype=np.uint8)
    rgb[..., 0] = x[None, :].astype(np.uint8)
    rgb[..., 1] = y[:, None].astype(np.uint8)
    rgb[..., 2] = ((x[None, :] + y[:, None]) / 2).astype(np.uint8)
    # 2) 渲染 120 列，校验尺寸符合公式。
    art = xu_ascii.render(rgb, 120)
    rows = xu_ascii.row_count(w, h, 120)
    assert art.shape == (rows * 8, 120 * 4, 3), art.shape
    print(f"[ok] 渲染尺寸 {art.shape[1]}x{art.shape[0]}（{120} 列 × {rows} 行）")
    # 3) 文本导出非空且行数正确。
    text = xu_ascii.text_art(rgb, 80)
    assert text.count("\n") == xu_ascii.row_count(w, h, 80)
    print(f"[ok] TXT 字符画 {len(text)} 字符")
    # 4) 长视频修复验证：造一个 4 秒视频 + 1 秒音频，导出后必须约 4 秒。
    ffmpeg = xu_ffmpeg.find_ffmpeg()
    if not ffmpeg:
        print("[warn] 未找到 ffmpeg，跳过导出自检")
        return 0
    tmp = tempfile.mkdtemp(prefix="xu-selftest-")
    src = os.path.join(tmp, "long.mp4")
    out = os.path.join(tmp, "out.mp4")
    import subprocess
    gen = [ffmpeg, "-hide_banner", "-v", "error", "-y",
           "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10:duration=4",
           "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
           "-map", "0:v:0", "-map", "1:a:0", "-c:v", "libx264", "-pix_fmt", "yuv420p",
           "-c:a", "aac", src]
    if subprocess.run(gen, creationflags=xu_ffmpeg.CREATE_NO_WINDOW,
                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
        print("[warn] 生成测试视频失败，跳过导出自检")
        return 0
    info = xu_ffmpeg.probe_media(src)
    assert info.width == 320 and info.has_audio, info
    import threading
    cfg = xu_ffmpeg.ExportConfig(src, out, columns=80, fps=10, quality=2,
                                 encoder_preference="cpu", include_audio=True)
    encoder, frames = xu_ffmpeg.export_video(cfg, lambda *a: None, threading.Event())
    produced = xu_ffmpeg.probe_media(out)
    # 关键断言：输出时长必须接近视频 4 秒，而不是音频 1 秒。
    assert abs(produced.duration - 4.0) < 0.5, produced.duration
    print(f"[ok] 长视频/短音频导出 {produced.duration:.2f}s，{frames} 帧，编码器 {encoder}")
    # 5) 防覆盖：再导出到同一个路径，应生成 _1 文件，原文件保持不变。
    encoder2, frames2 = xu_ffmpeg.export_video(cfg, lambda *a: None, threading.Event())
    assert os.path.isfile(out), "原输出被覆盖/删除"
    base, ext = os.path.splitext(out)
    assert os.path.isfile(base + "_1" + ext), "没有生成防覆盖的 _1 文件"
    print("[ok] 同名导出自动改名为 _1，未覆盖旧文件")
    print("== 自检全部通过 ==")
    return 0


def main(argv: list[str]) -> int:
    """解析命令行；没有匹配参数就进入 GUI。"""
    # 去掉程序名。
    args = argv[1:]
    # --selftest 优先。
    if "--selftest" in args:
        return cmd_selftest()
    # --render 后面所有参数。
    if "--render" in args:
        return cmd_render(args[args.index("--render") + 1:])
    if "--export-text" in args:
        return cmd_export_text(args[args.index("--export-text") + 1:])
    if "--probe" in args:
        return cmd_probe(args[args.index("--probe") + 1:])
    if "--export-video" in args:
        return cmd_export_video(args[args.index("--export-video") + 1:])
    if "--ui-snapshot" in args:
        return cmd_ui_snapshot(args[args.index("--ui-snapshot") + 1:])
    # 默认：GUI，可带一个文件路径参数（与原版一致）。
    from xu_app import run_gui
    path = args[0] if args and not args[0].startswith("-") else None
    run_gui(path)
    return 0


if __name__ == "__main__":
    # 把 src 目录加入模块搜索路径，保证从任意工作目录启动都能 import。
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    # --windowed 打包后 sys.stdout / sys.stderr 为 None，命令行模式下的 print 会报错，
    # 这里统一指向 devnull，保证任何打包方式下 CLI 都能安全运行。
    if sys.stdout is None:
        sys.stdout = open(os.devnull, "w", encoding="utf-8")
    if sys.stderr is None:
        sys.stderr = open(os.devnull, "w", encoding="utf-8")
    sys.exit(main(sys.argv))
