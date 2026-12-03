# -*- coding: utf-8 -*-
"""徐某 ffmpeg 工具层（Python 版）：定位、探测、播放、导出。

设计要点：
  * 播放与导出全部基于随程序分发的 ffmpeg/ffprobe/ffplay，目标机器无需安装任何东西；
  * 导出采用“解码进程 → 本程序渲染 → 编码进程”的流式管道，逐帧处理，长视频不占内存；
  * 针对原版长视频被截断的 bug 做了强制校验（详见 export_video 内的注释与 SPEC.md）。
"""
from __future__ import annotations

import json
import math
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from dataclasses import dataclass
from typing import Callable, Optional

import numpy as np

import xu_ascii

# Windows 下隐藏子进程黑框；其它平台为 0。
CREATE_NO_WINDOW = 0x08000000 if os.name == "nt" else 0
# 子进程通用参数：禁止从标准输入读命令，避免 ffmpeg 在后台等待按键。
BASE_FLAGS = ["-hide_banner", "-nostdin"]


def _exe(name: str) -> str:
    """按平台补全可执行文件后缀；Linux/macOS 上直接用无后缀名字。"""
    return name + ".exe" if os.name == "nt" else name


def app_dir() -> str:
    """返回程序所在目录：PyInstaller 单文件模式下是 exe 所在目录，开发时是源码目录。"""
    # sys.frozen 由 PyInstaller 注入；存在说明是打包后的 exe。
    if getattr(sys, "frozen", False):
        return os.path.dirname(os.path.abspath(sys.executable))
    return os.path.dirname(os.path.abspath(sys.argv[0]))


def _candidate_dirs() -> list[str]:
    """按优先级列出可能存放 ffmpeg 的目录，保证“程序目录自带”永远优先于系统安装。"""
    base = app_dir()
    # 开发态从 src/ 启动时，ffmpeg 在工程根目录，需要把上一级也纳入候选。
    parent = os.path.dirname(base)
    dirs = [
        os.path.join(base, "ffmpeg"),  # 随包分发的 ffmpeg 目录（构建脚本复制到这里）
        os.path.join(base, "ffmpeg", "bin"),  # 有些发行版多一层 bin
        os.path.join(parent, "ffmpeg"),  # 开发态：python-tk/ffmpeg
        base,  # exe 同级
        os.path.join(base, "bin"),  # bin 子目录
        "/usr/bin", "/usr/local/bin",  # Linux 常见位置（CentOS/Kali 通用）
    ]
    # 环境变量优先于系统安装，便于批处理临时指定。
    env = os.environ.get("XU_FFMPEG")
    if env:
        # 环境变量可能指向目录，也可能直接指向 ffmpeg.exe。
        if os.path.isfile(env):
            dirs.insert(0, os.path.dirname(env))
        else:
            dirs.insert(0, env)
    # Windows 常见安装位置；Linux 上这些路径不存在，判断会自动跳过。
    dirs += [r"C:\ffmpeg\bin", r"C:\Program Files\ffmpeg\bin", "/opt/ffmpeg/bin"]
    return dirs


def _find_tool(name: str) -> str:
    """在候选目录、PATH 中查找工具，返回绝对路径；找不到返回空串。"""
    exe = _exe(name)
    # 1) 候选目录。
    for d in _candidate_dirs():
        p = os.path.join(d, exe)
        if os.path.isfile(p):
            return os.path.abspath(p)
    # 2) 系统 PATH（shutil.which 跨平台，且会处理 PATHEXT）。
    import shutil
    found = shutil.which(name)
    return os.path.abspath(found) if found else ""


def find_ffmpeg() -> str:
    """定位 ffmpeg；空串表示没找到，界面会引导用户手动指定。"""
    return _find_tool("ffmpeg")


def find_ffprobe(ffmpeg_path: str = "") -> str:
    """定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配。"""
    if ffmpeg_path:
        p = os.path.join(os.path.dirname(ffmpeg_path), _exe("ffprobe"))
        if os.path.isfile(p):
            return os.path.abspath(p)
    return _find_tool("ffprobe")


def find_ffplay(ffmpeg_path: str = "") -> str:
    """定位 ffplay（只用于播放原视频声音）。"""
    if ffmpeg_path:
        p = os.path.join(os.path.dirname(ffmpeg_path), _exe("ffplay"))
        if os.path.isfile(p):
            return os.path.abspath(p)
    return _find_tool("ffplay")


def _run(args: list[str], timeout: float = 30.0) -> tuple[int, bytes, bytes]:
    """同步执行命令并返回 (退出码, stdout, stderr)；超时会杀死进程。"""
    try:
        # stdin=DEVNULL：不让 ffmpeg 读键盘；超时后 kill 防止界面卡死。
        p = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=timeout,
                           creationflags=CREATE_NO_WINDOW)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        # 超时视为失败，返回码 -1，调用方按失败处理。
        return -1, e.stdout or b"", e.stderr or b""
    except OSError as e:
        # 可执行文件不存在/无权限等。
        return -1, b"", str(e).encode("utf-8", "ignore")


@dataclass
class MediaInfo:
    """视频基本信息；duration=0 表示未知（例如流式输入）。"""
    width: int = 0
    height: int = 0
    duration: float = 0.0
    has_audio: bool = False
    error: str = ""


def _parse_ffmpeg_info(text: str) -> MediaInfo:
    """没有 ffprobe 时的兜底：从 `ffmpeg -i` 的文本里解析分辨率、时长、音频。"""
    info = MediaInfo()
    # Duration: 00:01:23.45
    m = re.search(r"Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)", text)
    if m:
        info.duration = int(m.group(1)) * 3600 + int(m.group(2)) * 60 + float(m.group(3).replace(",", "."))
    # 逐行找第一条 Video 流；跳过 attached pic（封面图）。
    video_found = False
    for line in text.splitlines():
        line = line.strip()
        if "Audio:" in line:
            info.has_audio = True
        if not video_found and "Video:" in line and "attached pic" not in line:
            video_found = True
            # 形如 1920x1080 或 3840x2160 [SAR 1:1 DAR 16:9]
            sm = re.search(r"(\d{2,5})x(\d{2,5})(?=[\s,\[\(]|$)", line)
            if sm:
                info.width, info.height = int(sm.group(1)), int(sm.group(2))
    # 旋转 90/270 度时交换宽高，保证后续比例计算正确。
    rot = re.search(r"rotation\s+of\s+(-?\d+)", text)
    if rot:
        deg = int(rot.group(1)) % 360
        if deg == 90 or deg == 270:
            info.width, info.height = info.height, info.width
    if not video_found or info.width <= 0 or info.height <= 0:
        info.error = "文件中没有可用的视频流"
    return info


def probe_media(path: str, timeout: float = 30.0) -> MediaInfo:
    """读取媒体信息：优先 ffprobe（JSON），失败再用 ffmpeg -i 文本兜底。"""
    ffmpeg = find_ffmpeg()
    ffprobe = find_ffprobe(ffmpeg)
    # ffprobe 路径：字段齐全、解析稳定。
    if ffprobe:
        rc, out, err = _run([ffprobe, "-v", "error", "-show_entries",
                             "stream=codec_type,width,height,duration:stream_tags=rotate:"
                             "stream_side_data=rotation:format=duration",
                             "-of", "json", path], timeout)
        if rc == 0 and out:
            try:
                data = json.loads(out.decode("utf-8", "ignore"))
                info = MediaInfo()
                # format.duration 通常最准，优先使用。
                info.duration = float(data.get("format", {}).get("duration", 0) or 0)
                rotation = 0
                found = False
                for s in data.get("streams", []):
                    t = s.get("codec_type")
                    if t == "audio":
                        info.has_audio = True
                    elif t == "video" and not found:
                        found = True
                        info.width = int(s.get("width", 0) or 0)
                        info.height = int(s.get("height", 0) or 0)
                        if not info.duration:
                            info.duration = float(s.get("duration", 0) or 0)
                        rot = s.get("tags", {}).get("rotate")
                        if rot:
                            rotation = int(float(rot))
                        for sd in s.get("side_data_list", []):
                            if "rotation" in sd:
                                rotation = int(round(float(sd["rotation"])))
                if rotation % 360 in (90, 270):
                    info.width, info.height = info.height, info.width
                if found and info.width > 0:
                    return info
                info.error = "文件中没有可用的视频流"
                return info
            except (ValueError, TypeError):
                pass  # JSON 异常时继续走 ffmpeg 兜底
    # ffmpeg -i 兜底：只读输入时退出码非 0 是正常现象，能否解析出信息才是判据。
    if ffmpeg:
        rc, out, err = _run([ffmpeg] + BASE_FLAGS + ["-v", "info", "-i", path], timeout)
        info = _parse_ffmpeg_info((err + out).decode("utf-8", "ignore"))
        if info.width > 0:
            return info
        if not info.error:
            info.error = "无法解析视频信息"
        return info
    return MediaInfo(error="未找到可用的 ffmpeg / ffprobe")


def probe_encoder(ffmpeg: str, encoder: str, width: int, height: int) -> bool:
    """用 1 帧黑画面实测编码器是否真的可用（比查 `-encoders` 列表可靠）。

    为什么必须实测：显卡驱动/硬件不匹配时编码器虽然出现在列表里，初始化仍会失败，
    原版就是靠这一步才敢自动回退 CPU。
    """
    rc, _, _ = _run([ffmpeg] + BASE_FLAGS + [
        "-v", "error", "-f", "lavfi", "-i",
        f"color=c=black:s={max(2, width)}x{max(2, height)}:r=1:d=0.1",
        "-frames:v", "1", "-c:v", encoder, "-pix_fmt", "yuv420p",
        "-f", "null", "-"], timeout=15)
    return rc == 0


def encoder_candidates(pref: str, hevc: bool) -> list[str]:
    """按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表。"""
    prefix = "hevc_" if hevc else "h264_"
    cpu = "libx265" if hevc else "libx264"
    pref = (pref or "auto").strip().lower()
    out: list[str] = []
    if pref != "cpu":
        auto = pref == "auto"
        if auto or pref == "nvenc":
            out.append(prefix + "nvenc")
        if auto or pref == "qsv":
            out.append(prefix + "qsv")
        if auto or pref == "amf":
            out.append(prefix + "amf")
    out.append(cpu)
    # 去重但保持顺序。
    seen = set()
    return [e for e in out if not (e in seen or seen.add(e))]


def _quality_args(encoder: str, quality: int) -> list[str]:
    """把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。"""
    quality = max(0, min(2, int(quality)))
    if encoder.startswith("libx"):
        # H.265 同画质下 CRF 比 H.264 高 2~5，这里分别取值。
        crf = ([20, 26, 30] if encoder == "libx265" else [18, 23, 28])[quality]
        return ["-preset", "medium", "-crf", str(crf)]
    # NVENC/QSV/AMF 统一用码率，兼容性最好。
    return ["-b:v", ["10M", "6M", "3M"][quality]]


class Cancelled(Exception):
    """用户主动取消导出。"""


class ExportError(Exception):
    """导出失败（含长视频截断校验失败）。"""


@dataclass
class ExportConfig:
    """导出参数，字段与原版 AsciiExportConfig 一一对应。"""
    input_path: str
    output_path: str
    columns: int = 300
    fps: int = 24
    encoder_preference: str = "auto"
    hevc: bool = False
    quality: int = 1
    fill_background: bool = True
    matroska: bool = False
    include_audio: bool = True


def _unique_path(path: str) -> str:
    """目标已存在时自动追加 _1/_2…，绝不覆盖已有文件（修复同名覆盖问题）。"""
    if not os.path.exists(path):
        return path
    base, ext = os.path.splitext(path)
    for i in range(1, 10000):
        cand = f"{base}_{i}{ext}"
        if not os.path.exists(cand):
            return cand
    # 极端情况下用时间戳兜底。
    return f"{base}_{int(time.time())}{ext}"


def _kill(proc: Optional[subprocess.Popen]) -> None:
    """安全终止子进程：先 terminate，1 秒后仍在就 kill，并回收僵尸。"""
    if proc is None:
        return
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=1.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2.0)
    except Exception:
        pass


def export_video(cfg: ExportConfig,
                 progress: Callable[[int, int, str], None],
                 cancel: threading.Event,
                 log_dir: Optional[str] = None) -> tuple[str, int]:
    """导出字符视频，返回 (使用的编码器, 帧数)；失败抛 ExportError，取消抛 Cancelled。

    核心修复（与原版对比）：
      1. 音频加 -af apad 再 -shortest：用视频长度收尾，不再被较短音频截断；
      2. 逐帧计数，结束帧数不足期望的 98% 判为“导出中断”，绝不报完成；
      3. 写临时文件 + 原子改名，目标同名自动加序号，不覆盖旧文件；
      4. 完成后二次探测时长，容差 1.5%，防止封装层异常导致文件残缺。
    """
    # 基本参数校验。
    if not cfg.input_path or not os.path.isfile(cfg.input_path):
        raise ExportError(f"输入视频不存在：{cfg.input_path}")
    if not cfg.output_path.strip():
        raise ExportError("输出文件路径为空")
    # 输出不能覆盖输入本身。
    if os.path.abspath(cfg.input_path).lower() == os.path.abspath(cfg.output_path).lower():
        raise ExportError("输出文件不能与原视频相同")
    ffmpeg = find_ffmpeg()
    if not ffmpeg:
        raise ExportError("未找到 ffmpeg，无法导出视频")
    info = probe_media(cfg.input_path)
    if info.width <= 0 or info.height <= 0:
        raise ExportError(f"无法读取视频信息：{info.error}")
    # 输出布局：列数 × 行数，字符格 4×8。
    columns = max(xu_ascii.MIN_COLUMNS, min(xu_ascii.MAX_COLUMNS, int(cfg.columns)))
    rows = xu_ascii.row_count(info.width, info.height, columns)
    width, height = columns * xu_ascii.CELL_W, rows * xu_ascii.CELL_H
    fps = max(1, int(cfg.fps))
    # 期望帧数用于“是否被截断”的判定；时长未知时为 0，跳过比例校验。
    expected = int(round(info.duration * fps)) if info.duration > 0 else 0
    frame_bytes = columns * rows * 3
    # 音频只在源视频真的有音轨且用户勾选时保留。
    with_audio = bool(cfg.include_audio and info.has_audio)
    # 临时目录：默认系统临时目录，日志放这里便于出错时排查。
    log_dir = log_dir or tempfile.gettempdir()
    ext = "mkv" if cfg.matroska else "mp4"
    # 临时文件与目标同目录，保证最后 os.replace 是同一磁盘上的原子操作。
    out_abs = os.path.abspath(cfg.output_path)
    out_dir = os.path.dirname(out_abs) or "."
    if not os.path.isdir(out_dir):
        raise ExportError(f"输出目录不存在：{out_dir}")
    temp_path = os.path.join(out_dir, f".{os.path.splitext(os.path.basename(out_abs))[0]}"
                                      f"-ascii-{uuid.uuid4().hex[:8]}.{ext}")
    dec_log = os.path.join(log_dir, f"xu-decode-{uuid.uuid4().hex[:8]}.log")
    enc_log = os.path.join(log_dir, f"xu-encode-{uuid.uuid4().hex[:8]}.log")

    # 解码参数：把输入视频按 fps 缩放到“列×行”的小网格，输出原始 RGB 字节流。
    decoder_args = [ffmpeg] + BASE_FLAGS + [
        "-v", "error", "-i", os.path.abspath(cfg.input_path),
        "-map", "0:v:0", "-an",
        "-vf", f"scale={columns}:{rows}:flags=lanczos,fps={fps}",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1",
    ]
    # 编码参数：从 stdin 读原始帧；音频来自第二个输入。
    encoder_args = [ffmpeg, "-hide_banner", "-v", "error", "-y",
                    "-f", "rawvideo", "-pix_fmt", "rgb24",
                    "-s", f"{width}x{height}", "-r", str(fps), "-i", "pipe:0"]
    if with_audio:
        # apad：音频不够长就补静音；shortest 在视频输入结束时收尾。
        # 这两者配合才不会让较短的音轨把视频截断（原版 bug 的根因）。
        encoder_args += ["-i", os.path.abspath(cfg.input_path),
                         "-map", "0:v:0", "-map", "1:a:0?",
                         "-c:a", "aac", "-b:a", "192k", "-af", "apad", "-shortest"]
    else:
        # 没有音频时只映射视频流，避免误把封面图等当成输入。
        encoder_args += ["-map", "0:v:0"]
    # 编码器与质量。
    encoder_args += ["-c:v", "__ENCODER__"] + _quality_args("libx264", cfg.quality)
    # 上面只是占位，真正编码器在候选循环里替换（保持参数顺序）。
    encoder_args += ["-pix_fmt", "yuv420p"]
    if cfg.hevc and not cfg.matroska:
        # hvc1 标签让 QuickTime/Safari 更兼容。
        encoder_args += ["-tag:v", "hvc1"]
    if not cfg.matroska:
        # faststart 把索引放到文件头，网页即时播放更友好。
        encoder_args += ["-movflags", "+faststart"]
    encoder_args += ["-f", "matroska" if cfg.matroska else "mp4", temp_path]

    failures: list[str] = []
    for encoder in encoder_candidates(cfg.encoder_preference, cfg.hevc):
        if cancel.is_set():
            raise Cancelled()
        progress(0, max(1, expected), f"正在检测编码器 {encoder}（GPU 失败自动回退 CPU）")
        if not probe_encoder(ffmpeg, encoder, width, height):
            failures.append(f"{encoder} 不可用")
            continue
        # 用真实编码器替换占位符，并按该编码器重新生成质量参数。
        args = [a for a in encoder_args]
        idx = args.index("__ENCODER__")
        args[idx] = encoder
        # 去掉前一编码器的质量参数（占位时加的是 libx264 的），统一重建。
        qargs = _quality_args(encoder, cfg.quality)
        # 定位占位附近：args[idx+1:idx+3] 就是 crf/preset 参数，直接替换。
        args[idx + 1: idx + 5] = qargs if encoder.startswith("libx") else qargs
        decoder = encoder_proc = None
        try:
            progress(0, max(1, expected), f"使用 {encoder} 导出")
            # 日志写文件：长视频导出几小时，stderr 若接管道会塞满导致卡死。
            dlog = open(dec_log, "wb")
            elog = open(enc_log, "wb")
            decoder = subprocess.Popen(decoder_args, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=dlog,
                                       creationflags=CREATE_NO_WINDOW)
            encoder_proc = subprocess.Popen(args, stdin=subprocess.PIPE,
                                            stdout=subprocess.DEVNULL, stderr=elog,
                                            creationflags=CREATE_NO_WINDOW)
            frames = 0
            last_report = 0.0
            # 逐帧读取：read(n) 会一直阻塞到凑满 n 字节或 EOF，正好是一帧。
            while True:
                if cancel.is_set():
                    raise Cancelled()
                buf = decoder.stdout.read(frame_bytes)
                if not buf or len(buf) < frame_bytes:
                    break  # 解码器 EOF
                if encoder_proc.poll() is not None:
                    raise ExportError("编码器提前退出：" + _tail(enc_log))
                # 一帧正好是 rows×columns×3，重塑后直接渲染。
                grid = np.frombuffer(buf, dtype=np.uint8).reshape(rows, columns, 3)
                art = xu_ascii.render_grid(grid, columns, rows,
                                           xu_ascii.CELL_W, xu_ascii.CELL_H,
                                           cfg.fill_background)
                try:
                    # 阻塞写入形成背压；管道满时自动等编码器消费。
                    encoder_proc.stdin.write(art.tobytes())
                    if frames % 8 == 0:
                        encoder_proc.stdin.flush()
                except (BrokenPipeError, OSError):
                    raise ExportError("写入编码器失败：" + _tail(enc_log))
                frames += 1
                now = time.time()
                if now - last_report > 0.4:
                    last_report = now
                    progress(frames, max(1, expected),
                             f"正在渲染第 {frames} / {expected or '?'} 帧")
            # 1) 解码器必须正常退出。
            rc = decoder.wait()
            dlog.close()
            if rc != 0:
                raise ExportError("视频解码失败：" + _tail(dec_log))
            # 2) 帧数校验：长视频截断的核心防线。
            if expected > 0 and frames < expected * 0.98:
                raise ExportError(
                    f"导出中断：只得到 {frames} 帧，期望约 {expected} 帧（视频未导出完整）")
            if frames <= 0:
                raise ExportError("解码器没有输出任何视频帧")
            # 3) 关闭编码器 stdin，等待其冲洗收尾。
            try:
                encoder_proc.stdin.close()
            except OSError:
                pass
            rc = encoder_proc.wait(timeout=1800)
            elog.close()
            if rc != 0:
                raise ExportError("视频编码失败：" + _tail(enc_log))
            if not os.path.isfile(temp_path) or os.path.getsize(temp_path) < 1024:
                raise ExportError("编码器没有生成有效的输出文件")
            # 4) 二次探测时长：与“写入帧数/帧率”比对，容差 1.5% + 0.5 秒。
            produced = probe_media(temp_path)
            want = frames / float(fps)
            if produced.duration > 0 and abs(produced.duration - want) > max(0.5, want * 0.015):
                raise ExportError(
                    f"导出结果时长异常：{produced.duration:.2f}s，应为 {want:.2f}s")
            # 5) 原子改名，目标同名自动加序号，绝不覆盖。
            target = _unique_path(out_abs)
            os.replace(temp_path, target)
            progress(frames, max(1, frames), f"导出完成，共 {frames} 帧")
            return encoder, frames
        except Cancelled:
            _kill(decoder)
            _kill(encoder_proc)
            _cleanup(temp_path, dec_log, enc_log)
            raise
        except ExportError as e:
            _kill(decoder)
            _kill(encoder_proc)
            _cleanup(temp_path, dec_log, enc_log)
            failures.append(f"{encoder} 失败：{e}")
            # 明确是“截断/不完整”时不再尝试其它编码器，直接把真实原因抛给用户。
            if "导出中断" in str(e) or "时长异常" in str(e):
                raise
        finally:
            _kill(decoder)
            _kill(encoder_proc)
    _cleanup(temp_path, dec_log, enc_log)
    raise ExportError("所有编码器均失败：\n" + "\n".join(failures))


def _tail(path: str, limit: int = 400) -> str:
    """读取日志末尾一段，作为错误详情展示。"""
    try:
        with open(path, "rb") as f:
            data = f.read()
        return data[-limit:].decode("utf-8", "ignore").strip() or "无详细信息"
    except OSError:
        return "无详细信息"


def _cleanup(*paths: str) -> None:
    """删除临时文件/日志，任何异常都吞掉（清理失败不应掩盖真正的错误）。"""
    for p in paths:
        try:
            if p and os.path.exists(p):
                os.remove(p)
        except OSError:
            pass


class PlaybackEngine:
    """实时播放引擎：ffmpeg 解码视频帧 + ffplay 播放原声。

    为什么不用 GUI 自带的播放器：各语言 GUI 的多媒体后端格式支持参差不齐，
    统一走 ffmpeg 才能保证 Windows/Linux 上行为一致，也天然复用了随包分发的二进制。
    """

    def __init__(self) -> None:
        # 当前视频路径。
        self.path = ""
        # 列数/帧率/音量，改动后需要重启解码进程。
        self.columns = 300
        self.fps = 24
        self.volume = 50
        # 媒体信息。
        self.info = MediaInfo()
        # 解码进程与音频进程。
        self._decoder: Optional[subprocess.Popen] = None
        self._audio: Optional[subprocess.Popen] = None
        # 读取线程。
        self._thread: Optional[threading.Thread] = None
        # 停止标志。
        self._stop = threading.Event()
        # 最新一帧与序号（GUI 只画最新的，渲染跟不上时自动丢帧）。
        self._lock = threading.Lock()
        self._latest: Optional[np.ndarray] = None
        self._seq = 0
        # 已解码帧数（用于暂停时换算时间点）。
        self._frames = 0
        # 起始偏移秒数（暂停续播用）。
        self._start_offset = 0.0
        # 播放状态。
        self.playing = False

    def open(self, path: str, columns: int, fps: int, volume: int) -> MediaInfo:
        """打开视频并读取信息；不自动播放。"""
        self.close()
        self.path = path
        self.columns = max(xu_ascii.MIN_COLUMNS, min(xu_ascii.MAX_COLUMNS, columns))
        self.fps = max(1, min(60, fps))
        self.volume = max(0, min(100, volume))
        self.info = probe_media(path)
        return self.info

    def _rows(self) -> int:
        """按当前列数和源分辨率计算字符行数。"""
        return xu_ascii.row_count(self.info.width, self.info.height, self.columns)

    def start(self, offset: float = 0.0) -> bool:
        """从 offset 秒开始播放（暂停后恢复也走这里）。"""
        if not self.path or self.info.width <= 0:
            return False
        self.stop()
        # 清空上一轮残留。
        with self._lock:
            self._latest = None
            self._seq = 0
        self._frames = 0
        self._start_offset = max(0.0, offset)
        self._stop.clear()
        ffmpeg = find_ffmpeg()
        if not ffmpeg:
            return False
        rows = self._rows()
        if rows <= 0:
            return False
        # -ss 放在 -i 前是快速定位（关键帧），对本程序“暂停续播”足够精确。
        args = [ffmpeg] + BASE_FLAGS + [
            "-v", "error",
            "-ss", f"{self._start_offset:.3f}",
            "-re",  # 按原始速度读，避免瞬间读完整个视频
            "-i", self.path,
            "-map", "0:v:0", "-an",
            "-vf", f"scale={self.columns}:{rows}:flags=bilinear,fps={self.fps}",
            "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1",
        ]
        self._decoder = subprocess.Popen(args, stdin=subprocess.DEVNULL,
                                         stdout=subprocess.PIPE,
                                         stderr=subprocess.DEVNULL,
                                         creationflags=CREATE_NO_WINDOW)
        # 原声：ffplay 只播声音，-volume 0~100。
        if self.info.has_audio:
            ffplay = find_ffplay(ffmpeg)
            if ffplay:
                self._audio = subprocess.Popen(
                    [ffplay, "-nodisp", "-autoexit", "-loglevel", "error",
                     "-ss", f"{self._start_offset:.3f}",
                     "-volume", str(self.volume), self.path],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL, creationflags=CREATE_NO_WINDOW)
        # 后台线程持续读帧，GUI 线程只取最新帧，避免界面被解码卡住。
        self._thread = threading.Thread(target=self._reader, daemon=True)
        self.playing = True
        self._thread.start()
        return True

    def _reader(self) -> None:
        """读取线程：把 ffmpeg 原始帧读成 numpy 数组，只保留最新一帧。"""
        rows = self._rows()
        frame_bytes = self.columns * rows * 3
        proc = self._decoder
        if proc is None or proc.stdout is None:
            return
        try:
            while not self._stop.is_set():
                buf = proc.stdout.read(frame_bytes)
                if not buf or len(buf) < frame_bytes:
                    break
                arr = np.frombuffer(buf, dtype=np.uint8).reshape(rows, self.columns, 3).copy()
                with self._lock:
                    self._latest = arr
                    self._seq += 1
                    self._frames += 1
        except (OSError, ValueError):
            pass
        finally:
            self.playing = False

    def latest(self) -> tuple[Optional[np.ndarray], int]:
        """取最新帧与序号；GUI 发现序号没变就不重复渲染。"""
        with self._lock:
            return (None if self._latest is None else self._latest.copy(), self._seq)

    def position(self) -> float:
        """当前播放位置（秒），用于暂停后继续。"""
        return self._start_offset + self._frames / float(max(1, self.fps))

    def set_volume(self, volume: int) -> None:
        """调整音量；下次 start 生效（ffplay 命令行音量无法热改）。"""
        self.volume = max(0, min(100, int(volume)))

    def pause(self) -> float:
        """暂停并返回当前位置。"""
        pos = self.position()
        self.stop()
        return pos

    def stop(self) -> None:
        """停止播放并回收所有子进程。"""
        self._stop.set()
        _kill(self._decoder)
        _kill(self._audio)
        self._decoder = None
        self._audio = None
        # 读取线程会因管道关闭自行退出；这里不 join，避免界面卡顿。
        self._thread = None
        self.playing = False

    def close(self) -> None:
        """关闭当前视频（等同 stop + 清空状态）。"""
        self.stop()
        self.path = ""
        self.info = MediaInfo()
        with self._lock:
            self._latest = None
            self._seq = 0
        self._frames = 0
        self._start_offset = 0.0
