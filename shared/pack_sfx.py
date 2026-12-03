# -*- coding: utf-8 -*-
"""徐某单文件发行包打包器：把启动器 stub + 整个程序目录打成一个 exe。

用法：
  python shared/pack_sfx.py --folder <目录> --entry <入口exe相对路径>
                            --output <输出exe> --icon <App.ico> [--stub-dir <缓存目录>]

原理：
  1. 用 MinGW 把 shared/sfx_launcher.c 编译成无控制台 GUI stub（带图标资源）；
  2. 把目录内所有文件按“uint16 名长 + 名字 + uint64 长度 + 数据”追加到 stub 后面；
  3. 末尾写 152 字节尾部（魔数/入口名/偏移/长度）。
运行 exe 时由 stub 解压到 <exe去扩展名>_runtime 并启动入口程序。
"""
import argparse
import os
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
GCC = r"C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe"
WINDRES = r"C:\Qt2025\Tools\mingw1310_64\bin\windres.exe"


def build_stub(icon: str, out_exe: str, work: str) -> None:
    """编译带图标的 GUI 启动器 stub。"""
    os.makedirs(work, exist_ok=True)
    rc = os.path.join(work, "launcher.rc")
    # 资源脚本：把 ico 作为程序图标（资源 ID 1 会被系统识别为主图标）。
    with open(rc, "w", encoding="utf-8") as f:
        f.write('1 ICON "%s"\n' % icon.replace("\\", "\\\\"))
    res = os.path.join(work, "launcher.res.o")
    # 先编译资源。
    subprocess.run([WINDRES, rc, "-O", "coff", "-o", res], check=True)
    # -municode 让入口使用 wWinMain；-mwindows 生成 GUI 子系统（无黑框）。
    subprocess.run([GCC, "-O2", "-s", "-municode", "-mwindows",
                    os.path.join(HERE, "sfx_launcher.c"), res,
                    "-o", out_exe, "-luser32", "-lshell32"], check=True)


def iter_files(folder: str):
    """遍历目录内所有普通文件，返回 (绝对路径, 相对路径[正斜杠])。"""
    for root, _dirs, files in os.walk(folder):
        for name in files:
            full = os.path.join(root, name)
            rel = os.path.relpath(full, folder).replace("\\", "/")
            yield full, rel


def pack(folder: str, entry: str, output: str, icon: str) -> None:
    """生成单文件 exe。"""
    work = os.path.join(HERE, "_sfx_build")
    stub = os.path.join(work, "stub.exe")
    build_stub(icon, stub, work)
    # 先复制 stub，再追加负载。
    with open(stub, "rb") as src, open(output, "wb") as dst:
        while True:
            chunk = src.read(1024 * 1024)
            if not chunk:
                break
            dst.write(chunk)
        offset = dst.tell()  # 负载起始偏移（等于 stub 大小）
        count = 0
        for full, rel in iter_files(folder):
            name = rel.encode("utf-8")
            if len(name) > 65535 or len(name) == 0:
                raise SystemExit("路径过长：%s" % rel)
            size = os.path.getsize(full)
            # 头部：路径长度、路径、文件长度。
            dst.write(struct.pack("<H", len(name)))
            dst.write(name)
            dst.write(struct.pack("<Q", size))
            # 流式复制，避免 600MB 文件一次性读入内存。
            with open(full, "rb") as f:
                left = size
                while left > 0:
                    chunk = f.read(min(1024 * 1024, left))
                    if not chunk:
                        raise SystemExit("文件读取不完整：%s" % full)
                    dst.write(chunk)
                    left -= len(chunk)
            count += 1
        payload_size = dst.tell() - offset
        # 入口名固定 128 字节，不足补 0。
        entry_bytes = entry.replace("\\", "/").encode("utf-8")
        if len(entry_bytes) >= 128:
            raise SystemExit("入口名过长")
        footer = b"XUPAYLD2" + entry_bytes.ljust(128, b"\0")
        footer += struct.pack("<Q", offset) + struct.pack("<Q", payload_size)
        dst.write(footer)
    print("packed %d files -> %s (%.1f MB)" % (count, output, os.path.getsize(output) / 1048576.0))


def main() -> int:
    # 固定参数：--folder / --entry / --output / --icon。
    ap = argparse.ArgumentParser()
    ap.add_argument("--folder", required=True)
    ap.add_argument("--entry", required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--icon", required=True)
    args = ap.parse_args()
    if not os.path.isdir(args.folder):
        print("目录不存在：" + args.folder, file=sys.stderr)
        return 2
    pack(args.folder, args.entry, args.output, args.icon)
    return 0


if __name__ == "__main__":
    sys.exit(main())
