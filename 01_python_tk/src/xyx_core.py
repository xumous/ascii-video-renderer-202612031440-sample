# -*- coding: utf-8 -*-
"""徐某 ASCII 视频工坊 · 核心引擎（Python 版）
职责：点阵字符渲染、文本字符画、FFmpeg 定位/探测、健壮的字符视频导出。
设计要点：所有语言版本共享同一套字符梯度表与 4x8 字符格算法，画面效果逐像素一致。
"""
from __future__ import annotations  # 允许在类型注解中直接使用 list[...] 等新语法（Python 3.9+ 友好）

import json  # 解析 ffprobe 输出的 JSON
import os  # 路径、进程、文件替换
import re  # 解析 ffmpeg -i 的文本信息
import shutil  # 查找 PATH 中的可执行文件
import subprocess  # 调用 ffmpeg / ffplay
import sys  # 判断运行平台、取可执行文件路径
import tempfile  # 生成唯一的临时文件名
import threading  # 导出取消标志的线程安全读写
import time  # 计时、超时
import uuid  # 生成随机后缀，避免临时文件撞名
from dataclasses import dataclass, field  # 配置对象，减少样板代码
from pathlib import Path  # 面向对象的路径操作

import numpy as np  # 向量化图像运算：纯 Python 逐像素渲染 800 列会慢到不可用

from xyx_font import COVER, GLYPHS, LUT, RAMP  # 内嵌点阵字库与 48 级字符梯度（自动生成）

CELL_W = 4  # 字符格宽度（像素）：与原项目一致，横向 4 像素
CELL_H = 8  # 字符格高度（像素）：纵向 8 像素，形成 1:2 的字符长宽比
MIN_COLS, MAX_COLS = 10, 800  # 字符列数范围，与原项目滑块一致
MIN_FPS, MAX_FPS = 1, 60  # 播放/导出帧率范围

# 把扁平的 GLYPHS 字节串还原成 48 个梯度字符各自的 8x4 透明度矩阵（0..1）
# 字库由 tools/gen_font2.py 用真实等宽字体超采样生成，带抗锯齿，笔画比 8x8 点阵更清晰
_ALPHA = (np.frombuffer(GLYPHS, dtype=np.uint8).reshape(len(RAMP), CELL_H, CELL_W)
          .astype(np.float32) / 255.0)  # 形状：(梯度级, 行, 列)
_COVER = np.asarray(COVER, dtype=np.float32)  # 覆盖率数组，用于反推背景亮度
_LUT = np.asarray(LUT, dtype=np.int32)  # 256 项亮度 -> 梯度下标
_RAMP_LIST = list(RAMP)  # 便于逐字符拼文本


def cell_rows(src_w: int, src_h: int, columns: int) -> int:
    """按原视频宽高比推算字符行数：保证字符画不被拉伸。
    公式来源：columns*cellW / rows*cellH = srcW/srcH  =>  rows = columns*srcH*cellW/(srcW*cellH)。
    """
    src_w = max(1, int(src_w))  # 防止除零
    src_h = max(1, int(src_h))  # 防止除零
    columns = max(MIN_COLS, min(MAX_COLS, int(columns)))  # 夹紧列数
    rows = columns * src_h * CELL_W / (src_w * CELL_H)  # 浮点计算行数
    return max(1, int(round(rows)))  # 四舍五入，至少 1 行


def _scaled_rgb(rgb: np.ndarray, target_y: np.ndarray) -> np.ndarray:
    """保持色相，把颜色整体缩放到目标亮度；超过 255 时按比例压回，避免偏色。
    rgb: (...,3) 0..255 float；target_y: (...) 0..1。这是原项目 scaledColor() 的向量化实现。
    """
    y = (0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]) / 255.0  # 当前亮度
    y_safe = np.maximum(y, 1e-6)  # 纯黑时避免除零
    scale = target_y / y_safe  # 缩放系数
    out = rgb * scale[..., None]  # 三通道同倍缩放，保持色相
    peak = out.max(axis=-1, keepdims=True)  # 最亮通道
    k = np.minimum(1.0, 255.0 / np.maximum(peak, 1e-6))  # 超过 255 时的压缩系数
    out = out * k  # 压回合法范围
    return np.clip(out, 0, 255)  # 截断并返回


def render_small(small: np.ndarray, fill_background: bool = True) -> np.ndarray:
    """把 (rows,cols,3) 的小图渲染成 (rows*8, cols*4, 3) 的字符画位图。
    算法与原项目完全一致：亮度查梯度表选字符，前景提亮 +0.26，背景按覆盖率反推。
    """
    if small is None or small.size == 0:  # 空帧保护
        return np.zeros((1, 1, 3), dtype=np.uint8)  # 返回占位图，避免调用方崩溃
    rows, cols = small.shape[0], small.shape[1]  # 网格尺寸
    rgb = small.astype(np.float32)  # 转浮点便于计算
    y = (0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]) / 255.0  # 亮度 0..1
    lum255 = np.clip(np.rint(y * 255.0), 0, 255).astype(np.int32)  # 量化到 0..255
    idx = _LUT[lum255]  # 每格选中的字符梯度下标
    cov = _COVER[idx]  # 该字符的墨迹覆盖率
    fg_y = np.minimum(1.0, y + 0.26)  # 前景提亮，让暗部字符仍然可见（原项目常数）
    fg = _scaled_rgb(rgb, fg_y)  # 前景色
    if fill_background:  # 需要填充字符格底色时
        bg_y = (y - cov * fg_y) / np.maximum(1e-6, 1.0 - cov)  # 由"总亮度 = 字覆盖*前景 + 其余*背景"反推
        bg_y = np.clip(bg_y, 0.0, 1.0)  # 限制在 0..1
        bg = _scaled_rgb(rgb, bg_y)  # 背景色保持原色相
    else:  # 关闭背景填充时
        bg = np.zeros_like(rgb)  # 纯黑底，只显示字符笔画
    out = np.zeros((rows, cols, CELL_H, CELL_W, 3), dtype=np.uint8)  # 先按"格"组织，便于布尔索引
    for gi in range(len(_RAMP_LIST)):  # 逐种字符批量绘制（48 次，远快于逐格 Python 循环）
        mask = idx == gi  # 该字符覆盖的所有格
        if not mask.any():  # 没有该字符就跳过
            continue
        a = _ALPHA[gi][:, :, None]  # (8,4,1) 透明度
        fg_cells = fg[mask][:, None, None, :]  # (n,1,1,3)
        bg_cells = bg[mask][:, None, None, :]  # (n,1,1,3)
        out[mask] = (bg_cells * (1.0 - a) + fg_cells * a).astype(np.uint8)  # alpha 混合写入
    # 注意内存顺序：当前是 (行, 列, 格内y, 格内x, 通道)，必须先交换 (行,格内y) 与 (列,格内x) 才能正确展开
    return out.transpose(0, 2, 1, 3, 4).reshape(rows * CELL_H, cols * CELL_W, 3)  # 展开成真实像素图


def text_art(small: np.ndarray) -> str:
    """把网格帧转成纯文本字符画（用于导出 TXT），与彩色渲染使用同一梯度表。"""
    if small is None or small.size == 0:  # 空帧保护
        return ""  # 返回空串
    rgb = small.astype(np.float32)  # 浮点
    y = (0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]) / 255.0  # 亮度
    lum255 = np.clip(np.rint(y * 255.0), 0, 255).astype(np.int32)  # 量化
    idx = _LUT[lum255]  # 梯度下标
    rows, cols = idx.shape  # 尺寸
    flat = np.asarray(_RAMP_LIST, dtype="<U1")[idx].reshape(rows * cols)  # 向量化映射成字符
    return "\n".join("".join(flat[r * cols:(r + 1) * cols].tolist()) for r in range(rows)) + "\n"  # 每行拼接


def fit_rgb(rgb: np.ndarray, cols: int, rows: int) -> np.ndarray:
    """用面积平均把任意大小的 RGB 帧缩到 cols×rows；纯 NumPy 实现，避免依赖 OpenCV。
    视频解码时 ffmpeg 已用 scale 滤镜缩放，这个函数主要给静态图片使用。
    """
    h, w = rgb.shape[:2]  # 原尺寸
    if (w, h) == (cols, rows):  # 尺寸正好
        return rgb  # 直接返回
    ys = (np.arange(rows + 1) * h / rows).astype(np.int64)  # 行分块边界
    xs = (np.arange(cols + 1) * w / cols).astype(np.int64)  # 列分块边界
    ys[-1], xs[-1] = h, w  # 保证最后一块贴边
    out = np.empty((rows, cols, 3), dtype=np.float32)  # 结果
    for r in range(rows):  # 逐行块求平均
        band = rgb[ys[r]:max(ys[r] + 1, ys[r + 1])]  # 该行覆盖的原始行
        for c in range(cols):  # 逐列块求平均
            block = band[:, xs[c]:max(xs[c] + 1, xs[c + 1])]  # 该列覆盖的原始列
            out[r, c] = block.reshape(-1, 3).mean(axis=0)  # 面积平均
    return np.clip(out, 0, 255).astype(np.uint8)  # 还原成 8 位


def app_dir() -> Path:
    """返回可执行文件/脚本所在目录：打包后是 exe 目录，开发时是 src 目录的上一级。"""
    if getattr(sys, "frozen", False):  # PyInstaller 打包标志
        return Path(sys.executable).resolve().parent  # exe 所在目录
    return Path(__file__).resolve().parent.parent  # 版本文件夹根目录


def runtime_dir() -> Path:
    """内置 ffmpeg 的释放目录：exe 同级、固定名字、可反复复用（满足"释放路线"约束）。"""
    d = app_dir() / "XyxAscii_python_runtime"  # 唯一名字，避免与其它版本互相覆盖
    d.mkdir(parents=True, exist_ok=True)  # 不存在则创建
    return d


def _exe_name(name: str) -> str:
    """按平台补全可执行文件后缀。"""
    return name + (".exe" if os.name == "nt" else "")  # Windows 需要 .exe


def find_ffmpeg() -> str:
    """按优先级定位 ffmpeg：环境变量 → 随程序释放目录 → exe 目录 → 常见安装目录 → PATH。"""
    env = os.environ.get("XYX_FFMPEG", "").strip().strip('"')  # 允许用户显式指定
    if env and Path(env).is_file():  # 环境变量有效
        return env  # 直接使用
    candidates = [  # 其余候选路径
        runtime_dir() / _exe_name("ffmpeg"),  # 内置释放目录
        app_dir() / _exe_name("ffmpeg"),  # 与 exe 同级
        app_dir() / "ffmpeg" / "bin" / _exe_name("ffmpeg"),  # 绿色包常见结构
        Path("C:/ffmpeg/bin/ffmpeg.exe") if os.name == "nt" else Path("/usr/bin/ffmpeg"),  # 常见安装位置
    ]
    for p in candidates:  # 逐个检查
        if p.is_file():  # 命中
            return str(p)  # 返回字符串路径
    found = shutil.which("ffmpeg")  # 最后查 PATH
    return found or ""  # 找不到返回空串


def find_tool(name: str) -> str:
    """在 ffmpeg 同目录、内置目录和 PATH 中查找 ffplay/ffprobe。"""
    ff = find_ffmpeg()  # 先定位 ffmpeg
    if ff:  # 找到 ffmpeg 时优先同目录
        sibling = Path(ff).with_name(_exe_name(name))  # 同目录下的工具
        if sibling.is_file():  # 存在
            return str(sibling)  # 返回
    return shutil.which(name) or ""  # 退回 PATH


@dataclass
class MediaInfo:
    """视频元信息，供布局计算、进度估算与音频判断使用。"""
    width: int = 0  # 显示宽（已按旋转角修正）
    height: int = 0  # 显示高
    duration: float = 0.0  # 时长（秒）
    has_audio: bool = False  # 是否含音频
    error: str = ""  # 失败原因


@dataclass
class ExportConfig:
    """导出参数：与导出对话框一一对应。"""
    input_path: str = ""  # 源视频
    output_path: str = ""  # 目标视频
    columns: int = 300  # 字符列数
    fps: int = 24  # 输出帧率
    encoder: str = "auto"  # auto/cpu/nvenc/qsv/amf
    hevc: bool = False  # 是否 HEVC
    quality: int = 1  # 0 高 / 1 标准 / 2 小体积
    fill_background: bool = True  # 是否填充字符格底色
    matroska: bool = False  # 是否 MKV
    include_audio: bool = True  # 是否保留音频
    ffmpeg: str = ""  # 可执行文件路径


def probe_media(path: str, ffmpeg: str | None = None) -> MediaInfo:
    """读取视频信息：优先 ffprobe，缺失时退回解析 ffmpeg -i 的输出（兼容只有 ffmpeg 的机器）。"""
    info = MediaInfo()  # 结果对象
    ffmpeg = ffmpeg or find_ffmpeg()  # 定位 ffmpeg
    ffprobe = find_tool("ffprobe")  # 定位 ffprobe
    if ffprobe:  # 有 ffprobe 时走精确路径
        cmd = [ffprobe, "-v", "error", "-show_entries",  # 只输出需要的字段
               "stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration",
               "-of", "json", path]  # JSON 便于解析
        try:  # 进程调用可能失败
            r = subprocess.run(cmd, capture_output=True, timeout=25,  # 25 秒超时
                               creationflags=0x08000000 if os.name == "nt" else 0)  # Windows 隐藏控制台
            if r.returncode == 0:  # 正常退出
                doc = json.loads(r.stdout.decode("utf-8", "replace") or "{}")  # 解析 JSON
                streams = doc.get("streams", [])  # 流列表
                rot = 0  # 旋转角
                for s in streams:  # 遍历流
                    if s.get("codec_type") == "audio":  # 音频流
                        info.has_audio = True  # 标记
                    elif s.get("codec_type") == "video" and not info.width:  # 第一条视频流
                        info.width = int(s.get("width") or 0)  # 宽
                        info.height = int(s.get("height") or 0)  # 高
                        dur = s.get("duration")  # 流时长
                        if dur:  # 有时长就用
                            info.duration = float(dur)  # 记录
                        tags = s.get("tags") or {}  # 旋转标签
                        if tags.get("rotate"):  # 老式 rotate 标签
                            rot = int(float(tags["rotate"]))  # 记录
                        for sd in s.get("side_data_list") or []:  # 新式 side_data
                            if "rotation" in sd:  # 有旋转
                                rot = int(round(float(sd["rotation"])))  # 记录
                fmt_dur = float((doc.get("format") or {}).get("duration") or 0)  # 容器时长更准
                if fmt_dur > 0:  # 容器时长有效
                    info.duration = fmt_dur  # 覆盖
                if info.width > 0 and info.height > 0:  # 拿到有效尺寸
                    if rot % 180 != 0:  # 90/270 度需要交换宽高
                        info.width, info.height = info.height, info.width  # 交换
                    return info  # 成功返回
        except Exception:  # 任何异常都退回 ffmpeg 解析
            pass  # 不中断
    if not ffmpeg:  # 连 ffmpeg 都没有
        info.error = "未找到 ffmpeg / ffprobe，无法读取视频信息"  # 明确报错
        return info  # 返回
    try:  # 用 ffmpeg -i 解析
        r = subprocess.run([ffmpeg, "-hide_banner", "-nostdin", "-i", path],  # 仅探测
                           capture_output=True, timeout=25,  # 超时
                           creationflags=0x08000000 if os.name == "nt" else 0)  # 隐藏控制台
        text = (r.stderr + r.stdout).decode("utf-8", "replace")  # ffmpeg 信息在 stderr
    except Exception as e:  # 启动失败
        info.error = f"无法启动 ffmpeg：{e}"  # 记录
        return info  # 返回
    m = re.search(r"Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)", text)  # 时长
    if m:  # 解析成功
        info.duration = int(m.group(1)) * 3600 + int(m.group(2)) * 60 + float(m.group(3).replace(",", "."))  # 秒
    info.has_audio = "Audio:" in text  # 是否含音频
    for line in text.splitlines():  # 找视频流
        if "Video:" in line and "attached pic" not in line:  # 跳过封面图
            sm = re.search(r"(\d{2,5})x(\d{2,5})(?=[\s,\[(]|$)", line)  # 分辨率
            if sm:  # 命中
                info.width, info.height = int(sm.group(1)), int(sm.group(2))  # 记录
                break  # 只取第一条
    rm = re.search(r"rotation\s+of\s+(-?\d+(?:\.\d+)?)\s+degrees", text)  # 旋转角
    if rm and int(round(float(rm.group(1)))) % 180 != 0:  # 90/270 度
        info.width, info.height = info.height, info.width  # 交换宽高
    if info.width <= 0 or info.height <= 0:  # 没解析到视频流
        info.error = "文件中没有可用的视频流"  # 报错
    return info  # 返回


def probe_encoder(ffmpeg: str, encoder: str, width: int, height: int) -> tuple[bool, str]:
    """用 1 帧黑画面探测编码器是否真的可用（避免选到只有名单没有硬件的编码器）。"""
    w, h = max(2, width), max(2, height)  # 分辨率至少 2x2
    cmd = [ffmpeg, "-hide_banner", "-v", "error", "-f", "lavfi",  # 生成测试画面
           "-i", f"color=c=black:s={w}x{h}:r=1:d=0.1", "-frames:v", "1",  # 一帧
           "-c:v", encoder, "-pix_fmt", "yuv420p", "-f", "null", "-"]  # 编码到空设备
    try:  # 调用可能超时
        r = subprocess.run(cmd, capture_output=True, timeout=12,  # 12 秒足够
                           creationflags=0x08000000 if os.name == "nt" else 0)  # 隐藏控制台
        log = r.stderr.decode("utf-8", "replace").strip()[-300:]  # 保留尾部日志
        return r.returncode == 0, log  # 返回结果与日志
    except Exception as e:  # 启动失败
        return False, str(e)  # 不可用


def encoder_candidates(pref: str, hevc: bool) -> list[str]:
    """按偏好生成编码器候选列表，最后一个一定是 CPU 软编码，保证总能出片。"""
    pref = (pref or "auto").lower()  # 归一化
    prefix = "hevc_" if hevc else "h264_"  # 硬件编码前缀
    cpu = "libx265" if hevc else "libx264"  # 软编码器
    out = []  # 候选
    if pref != "cpu":  # 非强制 CPU 时先试硬件
        if pref in ("auto", "nvenc"):  # NVIDIA
            out.append(prefix + "nvenc")  # 追加
        if pref in ("auto", "qsv"):  # Intel
            out.append(prefix + "qsv")  # 追加
        if pref in ("auto", "amf"):  # AMD
            out.append(prefix + "amf")  # 追加
    out.append(cpu)  # 软编码兜底
    out.append("mpeg4")  # 连 libx264 都没有时的最终兜底（ffmpeg 原生编码器）
    return list(dict.fromkeys(out))  # 去重且保持顺序


def unique_output(path: str) -> str:
    """生成不覆盖已有文件的输出路径：同名时追加 (1)、(2)……
    原项目同名导出会直接删除旧文件，长视频导坏后连上次的成果都一起丢失，这里彻底修掉。
    """
    p = Path(path)  # 目标路径
    if not p.exists():  # 不存在直接可用
        return str(p)  # 返回
    stem, suffix, parent = p.stem, p.suffix, p.parent  # 拆解
    i = 1  # 从 1 开始
    while True:  # 找到空位
        cand = parent / f"{stem} ({i}){suffix}"  # 候选名
        if not cand.exists():  # 可用
            return str(cand)  # 返回
        i += 1  # 下一个


def _quality_args(encoder: str, quality: int) -> list[str]:  # 质量参数
    """按编码器类型给出质量参数：软编码用 CRF，硬件编码用码率。"""
    quality = max(0, min(2, int(quality)))  # 夹紧
    if encoder.startswith("libx"):  # 软编码
        crf = (20, 26, 30)[quality] if encoder == "libx265" else (18, 23, 28)[quality]  # 原项目同款
        return ["-preset", "medium", "-crf", str(crf)]  # 输出参数
    if encoder == "mpeg4":  # 原生 mpeg4 只有 qscale
        return ["-q:v", ("2", "4", "6")[quality]]  # 质量档
    return ["-b:v", ("10M", "6M", "3M")[quality]]  # 硬件编码码率


def export_video(cfg: ExportConfig, progress=None, cancel: threading.Event | None = None,
                 log_path: str | None = None) -> tuple[bool, str, int]:
    """导出字符视频（核心修复版）。
    与原项目的区别：
    1) 音频用 apad 补齐后再 -shortest，绝不因为音轨比视频短而截断画面（原 bug 根因）；
    2) 输出文件永不覆盖，自动改名；
    3) 导出结束校验帧数与时长，帧数明显不足时判定失败，不再假报"已完成"；
    4) 编码器等待时间按实际剩余工作量放大，长视频不会提前超时。
    返回 (成功, 说明, 实际帧数)。
    """
    cancel = cancel or threading.Event()  # 缺省取消标志
    ffmpeg = cfg.ffmpeg or find_ffmpeg()  # 定位 ffmpeg
    if not ffmpeg:  # 必须有 ffmpeg
        return False, "未找到 ffmpeg", 0  # 失败
    src = Path(cfg.input_path)  # 源文件
    if not src.is_file():  # 源不存在
        return False, f"输入视频不存在：{src}", 0  # 失败
    info = probe_media(str(src), ffmpeg)  # 读取元信息
    if info.width <= 0 or info.height <= 0:  # 无有效视频流
        return False, f"无法读取视频信息：{info.error}", 0  # 失败
    cols = max(MIN_COLS, min(MAX_COLS, int(cfg.columns)))  # 夹紧列数
    rows = cell_rows(info.width, info.height, cols)  # 计算行数
    out_w, out_h = cols * CELL_W, rows * CELL_H  # 输出像素尺寸
    fps = max(MIN_FPS, min(MAX_FPS, int(cfg.fps)))  # 夹紧帧率
    frame_bytes = cols * rows * 3  # 每帧原始字节数
    expected = int(round(info.duration * fps)) if info.duration > 0 else 0  # 期望帧数
    target = unique_output(cfg.output_path)  # 绝不覆盖
    target_p = Path(target)  # Path 形式
    ext = ".mkv" if cfg.matroska else ".mp4"  # 扩展名跟随封装
    temp = target_p.parent / f".{target_p.stem}-ascii-{uuid.uuid4().hex[:8]}{ext}"  # 同目录隐藏临时文件
    dec_log = Path(tempfile.gettempdir()) / f"xyx-dec-{uuid.uuid4().hex[:8]}.log"  # 解码日志
    enc_log = Path(tempfile.gettempdir()) / f"xyx-enc-{uuid.uuid4().hex[:8]}.log"  # 编码日志
    flags = 0x08000000 if os.name == "nt" else 0  # 隐藏控制台
    with_audio = bool(cfg.include_audio and info.has_audio)  # 是否带音频

    def report(cur, total, msg):  # 进度包装
        if progress:  # 有回调才调用
            progress(cur, total, msg)  # 转发

    attempts = []  # 记录所有编码器的失败原因
    for enc in encoder_candidates(cfg.encoder, cfg.hevc):  # 逐个尝试
        if cancel.is_set():  # 用户取消
            return False, "已取消导出", 0  # 结束
        report(0, 1, f"正在检测编码器 {enc}")  # 提示
        ok, plog = probe_encoder(ffmpeg, enc, out_w, out_h)  # 探测
        if not ok:  # 不可用
            attempts.append(f"{enc} 不可用 {plog}")  # 记录
            continue  # 下一个
        report(0, max(1, expected), f"使用 {enc} 导出（{cols} 列 × {rows} 行）")  # 提示
        dec_cmd = [ffmpeg, "-hide_banner", "-nostdin", "-v", "error",  # 解码器
                   "-i", str(src), "-map", "0:v:0", "-an",  # 只要视频
                   "-vf", f"scale={cols}:{rows}:flags=lanczos,fps={fps}",  # 缩到字符网格并按帧率取样
                   "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]  # 原始 RGB 输出
        enc_cmd = [ffmpeg, "-hide_banner", "-nostdin", "-v", "error", "-y",  # 编码器
                   "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{out_w}x{out_h}",  # 输入格式
                   "-r", str(fps), "-i", "pipe:0"]  # 从管道读
        if with_audio:  # 需要音频时
            enc_cmd += ["-i", str(src), "-map", "0:v:0", "-map", "1:a:0?",  # 视频 + 可选音频
                        "-c:a", "aac", "-b:a", "192k",  # AAC 192k
                        "-af", "apad", "-shortest"]  # 关键修复：先把音频补成无限长，再按最短流结束
        else:  # 无音频
            enc_cmd += ["-map", "0:v:0"]  # 只映射视频
        enc_cmd += ["-c:v", enc] + _quality_args(enc, cfg.quality)  # 编码器与质量
        enc_cmd += ["-pix_fmt", "yuv420p"]  # 兼容性最好的像素格式
        if cfg.hevc and not cfg.matroska:  # HEVC 放进 MP4 需要 hvc1 标签
            enc_cmd += ["-tag:v", "hvc1"]  # 苹果/Windows 都能识别
        if not cfg.matroska:  # MP4 需要 faststart 便于网络播放
            enc_cmd += ["-movflags", "+faststart"]  # 元数据前置
        enc_cmd += ["-f", "matroska" if cfg.matroska else "mp4", str(temp)]  # 先写临时文件
        dec = encp = None  # 进程句柄
        try:  # 全流程异常保护
            dec = subprocess.Popen(dec_cmd, stdout=subprocess.PIPE, stderr=open(dec_log, "wb"),  # 启动解码
                                   creationflags=flags)  # 隐藏窗口
            encp = subprocess.Popen(enc_cmd, stdin=subprocess.PIPE, stderr=open(enc_log, "wb"),  # 启动编码
                                    creationflags=flags)  # 隐藏窗口
            frames = 0  # 已写帧数
            next_report = time.time()  # 下次汇报时间
            while True:  # 逐帧搬运
                if cancel.is_set():  # 取消
                    raise RuntimeError("已取消导出")  # 跳出
                buf = dec.stdout.read(frame_bytes) if dec.stdout else b""  # 读满一帧（阻塞读天然限速）
                if not buf or len(buf) < frame_bytes:  # 解码结束或残帧
                    break  # 结束循环
                small = np.frombuffer(buf, dtype=np.uint8).reshape(rows, cols, 3)  # 网格帧
                art = render_small(small, cfg.fill_background)  # 字符画
                try:  # 写管道可能因编码器退出而报错
                    encp.stdin.write(art.tobytes())  # 写入编码器
                except (BrokenPipeError, OSError):  # 编码器提前退出
                    raise RuntimeError("编码器提前退出：" + _tail(enc_log))  # 抛错
                frames += 1  # 计数
                now = time.time()  # 当前时间
                if now >= next_report:  # 控制刷新频率
                    report(frames, max(1, expected or frames), f"正在渲染第 {frames} 帧")  # 汇报
                    next_report = now + 0.4  # 400ms 一次
            if encp.stdin:  # 关闭管道通知编码器结束
                encp.stdin.close()  # 关闭
            dec.wait(timeout=60)  # 等解码结束
            if dec.returncode != 0:  # 解码失败
                raise RuntimeError("视频解码失败：" + _tail(dec_log))  # 抛错
            # 长视频编码可能很慢：按"已渲染帧数 / 帧率"估算，至少给 120 秒，最多 2 小时
            wait_s = max(120, min(7200, frames / max(1, fps) * 6 + 60))  # 超时预算
            encp.wait(timeout=wait_s)  # 等编码结束
            if encp.returncode != 0:  # 编码失败
                raise RuntimeError("视频编码失败：" + _tail(enc_log))  # 抛错
            if not temp.is_file() or temp.stat().st_size < 1024:  # 输出无效
                raise RuntimeError("编码器没有生成有效文件")  # 抛错
            if expected > 0 and frames < expected * 0.98:  # 帧数明显不足
                raise RuntimeError(f"画面只导出了 {frames}/{expected} 帧，已中止，避免假报完成")  # 关键修复
            os.replace(str(temp), target)  # 原子改名（目标已保证不存在）
            report(max(frames, expected), max(frames, expected), f"导出完成，共 {frames} 帧")  # 完成
            return True, f"导出成功：{target}（{enc}，{frames} 帧）", frames  # 成功返回
        except Exception as e:  # 任一环节失败
            attempts.append(f"{enc} 失败：{e}")  # 记录
            for p in (dec, encp):  # 清理进程
                if p and p.poll() is None:  # 仍在运行
                    p.kill()  # 强杀
            if temp.exists():  # 删除半成品临时文件
                try:
                    temp.unlink()  # 删除
                except OSError:
                    pass  # 忽略
            if cancel.is_set():  # 用户主动取消
                return False, "已取消导出", 0  # 结束
        finally:  # 关闭日志句柄
            for f in (dec_log, enc_log):  # 两个日志
                try:
                    if f.exists():  # 存在
                        f.unlink()  # 删除
                except OSError:
                    pass  # 忽略
    return False, "所有编码器均失败：\n" + "\n".join(attempts), 0  # 全部失败


def _tail(path: Path, limit: int = 400) -> str:  # 读取日志尾部
    """读取失败日志的最后若干字符，方便界面直接展示原因。"""
    try:  # 文件可能已被删除
        return path.read_text(encoding="utf-8", errors="replace").strip()[-limit:]  # 尾部
    except OSError:  # 读失败
        return ""  # 返回空串


def decode_frame(path: str, cols: int, rows: int, seek: float = 0.0) -> np.ndarray:  # 单帧解码
    """用 ffmpeg 解码一帧并缩放成 cols×rows 的 RGB 网格（静态图片和视频首帧共用）。"""
    ffmpeg = find_ffmpeg()  # 定位
    if not ffmpeg:  # 没工具
        raise RuntimeError("未找到 ffmpeg")  # 报错
    cmd = [ffmpeg, "-hide_banner", "-nostdin", "-v", "error"]  # 基础参数
    if seek > 0:  # 需要跳转
        cmd += ["-ss", f"{seek:.3f}"]  # 输入侧快速跳转
    cmd += ["-i", path, "-map", "0:v:0", "-frames:v", "1",  # 只取一帧
            "-vf", f"scale={cols}:{rows}:flags=lanczos",  # 缩放到字符网格
            "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]  # 原始输出
    r = subprocess.run(cmd, capture_output=True, timeout=60,  # 执行
                       creationflags=0x08000000 if os.name == "nt" else 0)  # 隐藏控制台
    need = cols * rows * 3  # 需要的字节数
    if r.returncode != 0 or len(r.stdout) < need:  # 失败
        raise RuntimeError((r.stderr.decode("utf-8", "replace") or "解码失败").strip()[-300:])  # 报错
    return np.frombuffer(r.stdout[:need], dtype=np.uint8).reshape(rows, cols, 3)  # 转成数组
