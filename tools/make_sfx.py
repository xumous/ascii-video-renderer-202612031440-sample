# -*- coding: utf-8 -*-
"""徐某 ASCII 视频工坊 · 单文件启动器构建脚本
用法：python tools/make_sfx.py <payload目录> <运行时目录名> <入口相对路径> <固定参数> <图标> <输出exe>
把 payload 目录压成 zip，嵌进 C 启动器，生成带图标的单文件 exe。
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SFX = ROOT / "tools" / "sfx"
MINIZ = ROOT / "tools" / "miniz"
GCC = "gcc"
WINDRES = "windres"
SEVEN = r"C:\Program Files\7-Zip\7z.exe"


def main():
    if len(sys.argv) < 7:  # 参数检查
        print(__doc__)
        return 2
    payload = Path(sys.argv[1]).resolve()  # 负载目录
    runtime_name = sys.argv[2]  # 运行时目录名
    entry = sys.argv[3]  # 入口
    pre_args = sys.argv[4]  # 固定参数
    icon = Path(sys.argv[5]).resolve()  # 图标
    out = Path(sys.argv[6]).resolve()  # 输出 exe
    work = ROOT / "build_tmp" / ("sfx_" + out.stem)  # 临时目录
    if work.exists():
        shutil.rmtree(work, ignore_errors=True)  # 清理
    work.mkdir(parents=True)  # 新建
    zpath = work / "payload.zip"  # zip 路径
    reuse = os.environ.get("SFX_ZIP", "")  # 复用已压缩的负载（换图标时省时间）
    if reuse and Path(reuse).is_file():  # 复用
        shutil.copy(reuse, zpath)  # 直接拷贝
        print("复用 zip", reuse)  # 提示
    else:
        print("压缩负载…", payload)  # 提示
        r = subprocess.run([SEVEN, "a", "-tzip", "-mx=5", "-bso0", "-bsp0", str(zpath), "."],
                           cwd=str(payload))  # 用 7z 打 zip
        if r.returncode != 0 or not zpath.exists():
            print("压缩失败")  # 失败
            return 3
    print("zip =", zpath.stat().st_size)  # 大小
    esc = lambda s: s.replace("\\", "\\\\").replace('"', '\\"')  # C 字符串转义
    (work / "sfx_config.h").write_text(
        "#pragma once\n"
        f'#define RUNTIME_NAME_W L"{esc(runtime_name)}"\n'  # 运行时目录名
        f'#define ENTRY_CMD_W L"{esc(entry)}"\n'  # 入口
        f'#define PRE_ARGS_W L"{esc(pre_args)}"\n'  # 固定参数
        '#define MARKER_NAME_W L".xyx_extracted_v1"\n'  # 完成标记
        f'#define APP_TITLE_W L"{esc(out.stem)}"\n',  # 标题
        encoding="utf-8")
    (work / "res.rc").write_text(
        f'101 RCDATA "{zpath.as_posix()}"\n'  # 负载
        f'1 ICON "{icon.as_posix()}"\n',  # 图标
        encoding="utf-8")
    print("编译资源…")  # 提示
    r = subprocess.run([WINDRES, "-I", str(work), str(work / "res.rc"), str(work / "res.o")], capture_output=True,
                       text=True)
    if r.returncode != 0:
        print(r.stderr)  # 错误
        return 4
    print("编译启动器…")  # 提示
    cmd = [GCC, "-O2", "-s", "-mwindows", "-o", str(out), str(SFX / "sfx.c"), str(MINIZ / "miniz.c"),
           str(work / "res.o"), "-I", str(work), "-I", str(MINIZ), "-I", str(SFX), "-lcomctl32",
           "-static", "-static-libgcc", "-Wl,--no-insert-timestamp"]  # 编译命令
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr[-3000:])  # 错误
        return 5
    print("生成", out, out.stat().st_size)  # 完成
    return 0


if __name__ == "__main__":
    sys.exit(main())
