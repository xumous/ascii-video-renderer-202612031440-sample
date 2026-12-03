# -*- coding: utf-8 -*-
"""徐某 ASCII 视频渲染器 —— tkinter 桌面界面（Python 版）。

界面刻意保持系统默认控件样式（不换肤、不炫技），与原版 Qt 版布局一一对应：
  菜单栏 / 中央字符画布 / 右侧控制面板 / 底部状态栏 / 导出参数对话框。

线程模型：
  * 解码线程在 xu_ffmpeg.PlaybackEngine 里跑；
  * Tk 主线程用 after() 定时取“最新帧”渲染，渲染跟不上时自动丢帧；
  * 导出线程只做 ffmpeg 管道，进度通过队列回传，Tk 控件只在主线程更新。
"""
from __future__ import annotations

import os
import queue
import threading
import time
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import numpy as np
from PIL import Image, ImageTk

import xu_ascii
import xu_ffmpeg

# 支持拖拽的扩展（可选依赖 tkinterdnd2；没有就退化为 Windows 原生拖拽）。
try:
    from tkinterdnd2 import DND_FILES, TkinterDnD

    _DND_OK = True
except Exception:
    DND_FILES = None
    TkinterDnD = None
    _DND_OK = False

# 视频/图片扩展名，用于判断拖入文件的处理方式。
VIDEO_EXTS = {".mp4", ".avi", ".mkv", ".mov", ".wmv", ".flv", ".webm", ".m4v", ".mpg", ".mpeg", ".ts"}
IMAGE_EXTS = {".bmp", ".png", ".jpg", ".jpeg", ".gif", ".webp"}


class XuMouExportDialog(tk.Toplevel):
    """导出字符视频参数对话框，字段与原版 ExportDialog 完全对应。"""

    def __init__(self, master: "XuMouApp", media: xu_ffmpeg.MediaInfo,
                 default_columns: int, default_fps: int, fill: bool, source: str):
        # 模态子窗口：阻塞主窗口操作，避免导出途中改参数。
        super().__init__(master)
        self.title("导出字符视频")
        self.transient(master)
        self.resizable(False, False)
        self.grab_set()
        # 保存来源与媒体信息，用于默认文件名、校验。
        self.source = source
        self.media = media
        self.result: xu_ffmpeg.ExportConfig | None = None
        # 默认输出名：源文件同目录 + _ascii.mp4（真正保存时还会自动避免覆盖）。
        base = os.path.splitext(source)[0] + "_ascii.mp4"
        # 变量集中定义，方便 accept 时一次性读取。
        self.var_output = tk.StringVar(value=base)
        self.var_codec = tk.StringVar(value="H.264（兼容性最好）")
        self.var_container = tk.StringVar(value="MP4")
        self.var_fps = tk.IntVar(value=max(1, min(120, default_fps)))
        self.var_columns = tk.IntVar(value=max(10, min(800, default_columns)))
        self.var_quality = tk.StringVar(value="标准")
        self.var_encoder = tk.StringVar(value="自动（GPU 优先，失败回退 CPU）")
        self.var_audio = tk.BooleanVar(value=media.has_audio)
        self.var_fill = tk.BooleanVar(value=fill)
        # 表单：两列，左标签右控件，默认字体/边框。
        form = ttk.Frame(self, padding=12)
        form.grid(row=0, column=0, sticky="nsew")
        row = 0
        # 输出文件行：输入框 + 浏览按钮。
        ttk.Label(form, text="输出文件：").grid(row=row, column=0, sticky="e", pady=3)
        out_row = ttk.Frame(form)
        out_row.grid(row=row, column=1, sticky="we", pady=3)
        ttk.Entry(out_row, textvariable=self.var_output, width=52).pack(side="left", fill="x", expand=True)
        ttk.Button(out_row, text="浏览...", command=self._browse).pack(side="left", padx=(6, 0))
        row += 1
        # 编码格式。
        ttk.Label(form, text="视频编码：").grid(row=row, column=0, sticky="e", pady=3)
        ttk.Combobox(form, textvariable=self.var_codec, state="readonly", width=30,
                     values=["H.264（兼容性最好）", "HEVC / H.265（体积更小）"]).grid(
            row=row, column=1, sticky="w", pady=3)
        row += 1
        # 封装格式。
        ttk.Label(form, text="封装格式：").grid(row=row, column=0, sticky="e", pady=3)
        ttk.Combobox(form, textvariable=self.var_container, state="readonly", width=30,
                     values=["MP4", "MKV"]).grid(row=row, column=1, sticky="w", pady=3)
        row += 1
        # 帧率。
        ttk.Label(form, text="输出帧率：").grid(row=row, column=0, sticky="e", pady=3)
        ttk.Spinbox(form, from_=1, to=120, textvariable=self.var_fps, width=10).grid(
            row=row, column=1, sticky="w", pady=3)
        row += 1
        # 列数。
        ttk.Label(form, text="字符列数：").grid(row=row, column=0, sticky="e", pady=3)
        ttk.Spinbox(form, from_=10, to=800, textvariable=self.var_columns, width=10).grid(
            row=row, column=1, sticky="w", pady=3)
        row += 1
        # 质量三档。
        ttk.Label(form, text="视频质量：").grid(row=row, column=0, sticky="e", pady=3)
        ttk.Combobox(form, textvariable=self.var_quality, state="readonly", width=30,
                     values=["高质量", "标准", "小体积"]).grid(row=row, column=1, sticky="w", pady=3)
        row += 1
        # GPU 加速偏好。
        ttk.Label(form, text="GPU 加速：").grid(row=row, column=0, sticky="e", pady=3)
        ttk.Combobox(form, textvariable=self.var_encoder, state="readonly", width=34,
                     values=["自动（GPU 优先，失败回退 CPU）", "仅 CPU（libx264 / libx265）",
                             "NVIDIA NVENC（失败回退 CPU）", "Intel Quick Sync（失败回退 CPU）",
                             "AMD AMF（失败回退 CPU）"]).grid(row=row, column=1, sticky="w", pady=3)
        row += 1
        # 音频开关；源视频没有音轨时禁用。
        audio = ttk.Checkbutton(form, text="保留原视频声音（原视频无音频时自动忽略）",
                                variable=self.var_audio)
        audio.grid(row=row, column=1, sticky="w", pady=3)
        if not media.has_audio:
            audio.state(["disabled"])
        row += 1
        # 背景填充开关。
        ttk.Checkbutton(form, text="背景颜色填充", variable=self.var_fill).grid(
            row=row, column=1, sticky="w", pady=3)
        row += 1
        # 信息区：源分辨率/时长/输出布局/预计帧数，随列数、帧率变化实时刷新。
        self.info_label = ttk.Label(form, text="", justify="left")
        self.info_label.grid(row=row, column=0, columnspan=2, sticky="w", pady=(6, 2))
        row += 1
        # ffmpeg 状态：没有时提示随包分发或手动定位。
        ffmpeg = xu_ffmpeg.find_ffmpeg()
        status = ("FFmpeg：" + ffmpeg) if ffmpeg else (
            "未找到 ffmpeg：程序会优先使用与程序同目录的 ffmpeg 文件夹；"
            "如果电脑上没有，请把 ffmpeg.exe 放进去后重新打开本窗口。")
        ttk.Label(form, text=status, wraplength=520, foreground=("#333" if ffmpeg else "#c62828")).grid(
            row=row, column=0, columnspan=2, sticky="w", pady=(2, 6))
        row += 1
        # 底部按钮区：开始导出 / 取消。
        btns = ttk.Frame(form)
        btns.grid(row=row, column=0, columnspan=2, sticky="e", pady=(6, 0))
        ttk.Button(btns, text="开始导出", command=self._accept).pack(side="right", padx=(6, 0))
        ttk.Button(btns, text="取消", command=self.destroy).pack(side="right")
        # 参数联动刷新信息。
        for var in (self.var_columns, self.var_fps, self.var_container, self.var_codec):
            var.trace_add("write", lambda *_: self._update_info())
        self._update_info()
        self.protocol("WM_DELETE_WINDOW", self.destroy)

    def _browse(self) -> None:
        """选择输出文件；扩展名跟随封装格式。"""
        ext = ".mkv" if self.var_container.get() == "MKV" else ".mp4"
        path = filedialog.asksaveasfilename(
            parent=self, title="导出字符视频", defaultextension=ext,
            filetypes=[("Matroska 视频", "*.mkv")] if ext == ".mkv" else [("MP4 视频", "*.mp4")],
            initialdir=os.path.dirname(self.var_output.get()) or ".")
        if path:
            # 强制扩展名与封装格式一致，避免 mp4 内容写成 .mkv。
            self.var_output.set(os.path.splitext(path)[0] + ext)

    def _update_info(self) -> None:
        """刷新源/输出信息，让用户在导出前确认分辨率和帧数。"""
        try:
            # 下拉框值转内部编号。
            quality = {"高质量": 0, "标准": 1, "小体积": 2}[self.var_quality.get()]
            encoder = {"自动（GPU 优先，失败回退 CPU）": "auto",
                       "仅 CPU（libx264 / libx265）": "cpu",
                       "NVIDIA NVENC（失败回退 CPU）": "nvenc",
                       "Intel Quick Sync（失败回退 CPU）": "qsv",
                       "AMD AMF（失败回退 CPU）": "amf"}[self.var_encoder.get()]
            columns = int(self.var_columns.get())
            fps = int(self.var_fps.get())
        except (KeyError, ValueError, tk.TclError):
            return
        rows = xu_ascii.row_count(self.media.width, self.media.height, columns)
        text = (f"源视频 {self.media.width}×{self.media.height} · {self.media.duration:.1f} 秒"
                f"{' · 含音频' if self.media.has_audio else ' · 无音频'}\n"
                f"输出 {columns} 列 × {rows} 行 · {columns * 4}×{rows * 8} px · {fps} fps")
        if self.media.duration > 0:
            text += f" · 约 {max(1, round(self.media.duration * fps))} 帧"
        self.info_label.configure(text=text)
        # 保存内部值供 accept 使用（避免重复解析中文下拉框）。
        self._quality = quality
        self._encoder = encoder

    def _accept(self) -> None:
        """校验并生成导出配置；不在这里启动导出，由主窗口统一管理进度。"""
        path = self.var_output.get().strip().strip('"')
        if not path:
            messagebox.showwarning("导出字符视频", "请先选择输出文件。", parent=self)
            return
        directory = os.path.dirname(os.path.abspath(path))
        if not os.path.isdir(directory):
            messagebox.showwarning("导出字符视频", f"输出目录不存在：{directory}", parent=self)
            return
        if os.path.abspath(path).lower() == os.path.abspath(self.source).lower():
            messagebox.showwarning("导出字符视频", "输出文件不能与原视频相同，请换一个文件名。", parent=self)
            return
        if not xu_ffmpeg.find_ffmpeg():
            messagebox.showwarning("导出字符视频", "未找到 ffmpeg，无法导出视频。", parent=self)
            return
        # 组装配置；保存时再统一避免重名。
        self.result = xu_ffmpeg.ExportConfig(
            input_path=self.source,
            output_path=path,
            columns=int(self.var_columns.get()),
            fps=int(self.var_fps.get()),
            encoder_preference=self._encoder,
            hevc=self.var_codec.get().startswith("HEVC"),
            quality=self._quality,
            fill_background=bool(self.var_fill.get()),
            matroska=self.var_container.get() == "MKV",
            include_audio=bool(self.var_audio.get()),
        )
        # 关闭对话框，主窗口读取 result。
        self.destroy()


class XuMouApp(tk.Tk if not _DND_OK else TkinterDnD.Tk):
    """主窗口：菜单 + 字符画布 + 控制面板 + 状态栏。"""

    def __init__(self) -> None:
        super().__init__()
        # 窗口标题署名徐某，与原版一致。
        self.title("V6 字符视频·跨平台·视频/TXT导出 - 徐某")
        self.geometry("1500x900")
        self.minsize(900, 560)
        # 深色画布，字符画在黑底上观看效果最好。
        self.configure(bg="#060709")
        # 播放引擎。
        self.engine = xu_ffmpeg.PlaybackEngine()
        # 当前源帧（RGB numpy）、渲染结果、待渲染帧序号。
        self.source_rgb: np.ndarray | None = None
        self.current_art: np.ndarray | None = None
        self.last_seq = -1
        # 当前文件路径与是否视频。
        self.current_path = ""
        self.is_video = False
        # 画布上的 PhotoImage 引用（必须保留，否则会被 GC 掉显示空白）。
        self._photo = None
        # 暂停位置。
        self._pause_pos = 0.0
        # 导出线程与取消事件。
        self.export_thread: threading.Thread | None = None
        self.export_cancel = threading.Event()
        self.progress_queue: queue.Queue = queue.Queue()
        # 构建界面。
        self._build_ui()
        # 启动定时刷新（每 15ms 检查新帧；帧率由引擎的 ffmpeg -r 控制）。
        self.after(15, self._tick)
        # 状态栏欢迎信息。
        self._status("把视频直接拖入窗口即可播放；默认 300 列、24 fps；列数只能拖动滑块调整（10-800）")
        # 窗口图标（存在才设置，避免开发环境无图标时报错）。
        self._set_icon()

    # ---------------- 界面构建 ----------------
    def _set_icon(self) -> None:
        """设置窗口图标：优先 assets/App.ico（Windows 支持 ico）。"""
        base = xu_ffmpeg.app_dir()
        for rel in ("assets/App.ico", "App.ico", "../assets/App.ico"):
            p = os.path.join(base, rel)
            if os.path.isfile(p):
                try:
                    self.iconbitmap(p)
                    return
                except tk.TclError:
                    pass

    def _build_ui(self) -> None:
        """搭建菜单、工具栏、画布、右侧面板与状态栏。"""
        # --- 菜单栏 ---
        menubar = tk.Menu(self)
        file_menu = tk.Menu(menubar, tearoff=0)
        file_menu.add_command(label="打开视频(O)...", accelerator="Ctrl+O", command=self.open_video_dialog)
        file_menu.add_command(label="保存当前字符画(S)...", accelerator="Ctrl+S", command=self.save_png)
        file_menu.add_command(label="导出字符视频(E)...", accelerator="Ctrl+E", command=self.export_video)
        file_menu.add_command(label="导出当前为 TXT(X)...", accelerator="Ctrl+T", command=self.export_text)
        file_menu.add_separator()
        file_menu.add_command(label="退出(Q)", accelerator="Ctrl+Q", command=self.destroy)
        menubar.add_cascade(label="文件(F)", menu=file_menu)
        play_menu = tk.Menu(menubar, tearoff=0)
        play_menu.add_command(label="播放 / 暂停(P)", accelerator="Space", command=self.toggle_play)
        play_menu.add_command(label="停止(T)", command=self.stop_play)
        menubar.add_cascade(label="播放(P)", menu=play_menu)
        view_menu = tk.Menu(menubar, tearoff=0)
        # 控制面板显隐：用 BooleanVar 记录勾选状态。
        self.panel_visible = tk.BooleanVar(value=True)
        view_menu.add_checkbutton(label="播放控制与导出(D)", variable=self.panel_visible,
                                  command=self._toggle_panel)
        menubar.add_cascade(label="视图(V)", menu=view_menu)
        help_menu = tk.Menu(menubar, tearoff=0)
        help_menu.add_command(label="关于(A)", command=self.show_about)
        menubar.add_cascade(label="帮助(H)", menu=help_menu)
        self.configure(menu=menubar)
        # 快捷键绑定（与原版一致）。
        self.bind_all("<Control-o>", lambda e: self.open_video_dialog())
        self.bind_all("<Control-s>", lambda e: self.save_png())
        self.bind_all("<Control-e>", lambda e: self.export_video())
        self.bind_all("<Control-t>", lambda e: self.export_text())
        self.bind_all("<Control-q>", lambda e: self.destroy())
        self.bind_all("<space>", lambda e: self.toggle_play())

        # --- 主区域：左画布 + 右面板 ---
        body = tk.Frame(self, bg="#060709")
        body.pack(fill="both", expand=True)
        self.canvas = tk.Canvas(body, bg="#060709", highlightthickness=0, bd=0)
        self.canvas.pack(side="left", fill="both", expand=True)
        self.canvas.bind("<Configure>", lambda e: self._redraw())
        # 右面板固定宽度 300，使用系统默认控件。
        self.panel = tk.Frame(body, width=300, padx=10, pady=8)
        self.panel.pack(side="right", fill="y")
        self.panel.pack_propagate(False)

        def add_button(text, command):
            """统一按钮样式：纵向填满、左右留白，保持整齐。"""
            b = tk.Button(self.panel, text=text, command=command)
            b.pack(fill="x", pady=2)
            return b

        add_button("打开视频", self.open_video_dialog)
        add_button("播放 / 暂停", self.toggle_play)
        add_button("停止", self.stop_play)
        add_button("保存当前字符画 PNG", self.save_png)
        add_button("导出字符视频...", self.export_video)
        add_button("导出当前为 TXT", self.export_text)
        ttk.Separator(self.panel).pack(fill="x", pady=6)
        # 列数滑块。
        tk.Label(self.panel, text="字符列数（10-800，默认 300）：", anchor="w").pack(fill="x")
        col_row = tk.Frame(self.panel)
        col_row.pack(fill="x")
        self.columns_var = tk.IntVar(value=300)
        self.columns_scale = tk.Scale(col_row, from_=10, to=800, orient="horizontal",
                                      showvalue=False, resolution=1, command=self._on_columns)
        self.columns_scale.set(300)
        self.columns_scale.pack(side="left", fill="x", expand=True)
        self.columns_label = tk.Label(col_row, text="300", width=4, anchor="e")
        self.columns_label.pack(side="right")
        # 帧率。
        tk.Label(self.panel, text="播放帧率（默认 24）：", anchor="w").pack(fill="x", pady=(6, 0))
        fps_row = tk.Frame(self.panel)
        fps_row.pack(fill="x")
        self.fps_var = tk.IntVar(value=24)
        tk.Spinbox(fps_row, from_=1, to=60, textvariable=self.fps_var, width=8,
                   command=self._on_fps).pack(side="left")
        tk.Label(fps_row, text="fps").pack(side="left", padx=4)
        self.fps_var.trace_add("write", lambda *_: self._on_fps())
        # 音量。
        tk.Label(self.panel, text="音量（默认 50）：", anchor="w").pack(fill="x", pady=(6, 0))
        self.volume_var = tk.IntVar(value=50)
        tk.Scale(self.panel, from_=0, to=100, orient="horizontal", variable=self.volume_var,
                 showvalue=True, command=self._on_volume).pack(fill="x")
        # 背景填充。
        self.fill_var = tk.BooleanVar(value=True)
        tk.Checkbutton(self.panel, text="背景颜色填充", variable=self.fill_var,
                       command=self._rerender).pack(anchor="w", pady=(4, 0))
        # 版本说明。
        tk.Label(self.panel, text=xu_ascii.style_detail(), justify="left", anchor="w",
                 wraplength=280).pack(fill="x", pady=(8, 4))
        tk.Label(self.panel, text="提示：视频可直接拖入窗口播放；Ctrl+O 打开，空格播放 / 暂停，"
                                  "Ctrl+S 保存 PNG，Ctrl+E 导出字符视频，Ctrl+T 导出 TXT。"
                                  "拖动列数滑块实时重绘，画面自动等比填满窗口。",
                 justify="left", anchor="w", wraplength=280, foreground="#555").pack(fill="x", side="bottom")

        # --- 状态栏 ---
        status = tk.Frame(self, bd=1, relief="sunken")
        status.pack(side="bottom", fill="x")
        self.status_text = tk.Label(status, text="", anchor="w")
        self.status_text.pack(side="left", padx=6)
        self.size_text = tk.Label(status, text="", anchor="e")
        self.size_text.pack(side="right", padx=6)
        tk.Label(status, text="徐某", anchor="e").pack(side="right", padx=6)

        # --- 拖拽支持 ---
        if _DND_OK:
            # tkinterdnd2：跨平台，直接注册拖放目标。
            self.drop_target_register(DND_FILES)
            self.dnd_bind("<<Drop>>", self._on_drop)
        elif os.name == "nt":
            # 没有 tkinterdnd2 时用 Windows 原生 WM_DROPFILES（仅 Windows）。
            try:
                import ctypes
                ctypes.windll.shell32.DragAcceptFiles(self.winfo_id(), True)
                # Tk 没有暴露 WM_DROPFILES，退化为提示用户使用“打开视频”。
            except Exception:
                pass

    def _toggle_panel(self) -> None:
        """菜单“视图”控制右侧面板显隐。"""
        if self.panel_visible.get():
            self.panel.pack(side="right", fill="y")
            self.panel.pack_propagate(False)
            self.panel.configure(width=300)
        else:
            self.panel.pack_forget()

    def _on_drop(self, event) -> None:
        """处理拖入的文件：图片转静态预览，其余当视频打开。"""
        # tkinterdnd2 用 {} 包裹含空格的路径，需要按 Tcl 列表解析。
        raw = self.tk.splitlist(event.data)
        for path in raw:
            path = path.strip("{}")
            if os.path.isfile(path):
                self.open_any(path)
                return

    # ---------------- 打开/播放 ----------------
    def open_any(self, path: str) -> None:
        """按扩展名分派：图片走静态预览，其余走视频播放。"""
        ext = os.path.splitext(path)[1].lower()
        if ext in IMAGE_EXTS:
            self.open_image(path)
        else:
            self.open_video(path)

    def open_video_dialog(self) -> None:
        """文件对话框选择视频。"""
        path = filedialog.askopenfilename(
            title="打开视频",
            filetypes=[("视频文件", "*.mp4 *.avi *.mkv *.mov *.wmv *.flv *.webm *.m4v"),
                       ("所有文件", "*.*")])
        if path:
            self.open_video(path)

    def open_video(self, path: str) -> None:
        """打开视频：停止旧的播放，读取媒体信息，开始播放。"""
        if not os.path.isfile(path):
            self._status(f"文件不存在：{path}")
            return
        self.stop_play(silent=True)
        self.current_path = os.path.abspath(path)
        self.is_video = True
        self.source_rgb = None
        self.current_art = None
        self.last_seq = -1
        info = self.engine.open(self.current_path, self.columns_var.get(),
                                self.fps_var.get(), self.volume_var.get())
        if info.width <= 0:
            messagebox.showwarning("打开视频", f"无法播放该视频：{info.error or '未知错误'}")
            return
        self.title(f"{os.path.basename(path)} | {xu_ascii.style_name()} - 徐某")
        # 从当前位置开始播放。
        if not self.engine.start(0.0):
            messagebox.showwarning("打开视频", "无法启动 ffmpeg 解码器。")
            return
        self._status(f"正在播放：{os.path.basename(path)} · 内置 ffmpeg 解码 · {self.fps_var.get()} fps")

    def open_image(self, path: str) -> None:
        """打开静态图片：停止播放，读取一帧后渲染。"""
        self.stop_play(silent=True)
        rgb = xu_ascii.load_image_rgb(path)
        if rgb.size == 0:
            self._status(f"无法读取图片：{path}")
            return
        self.current_path = os.path.abspath(path)
        self.is_video = False
        self.source_rgb = rgb
        self.title(f"{os.path.basename(path)} | {xu_ascii.style_name()} - 徐某")
        self._rerender()
        self._status(f"静态图片预览：{os.path.basename(path)}")

    def toggle_play(self) -> None:
        """播放/暂停切换；暂停通过停止解码并记录位置实现，恢复时从该位置重新解码。"""
        if not self.is_video or not self.current_path:
            self.open_video_dialog()
            return
        if self.engine.playing:
            self._pause_pos = self.engine.pause()
            self._status(f"已暂停：{os.path.basename(self.current_path)}")
        else:
            if not self.engine.start(self._pause_pos):
                self._status("无法继续播放")
            else:
                self._status(f"正在播放：{os.path.basename(self.current_path)}")

    def stop_play(self, silent: bool = False) -> None:
        """停止播放并清空画面（与 Qt 版行为一致）。"""
        self.engine.stop()
        self._pause_pos = 0.0
        self.source_rgb = None
        self.current_art = None
        self.last_seq = -1
        self._photo = None
        self.canvas.delete("all")
        self.size_text.configure(text="")
        if not silent:
            self._status("已停止播放")

    # ---------------- 参数联动 ----------------
    def _on_columns(self, value) -> None:
        """列数滑块变化：更新数值标签、按 45ms 节流重建播放管线并重绘。"""
        columns = int(float(value))
        self.columns_label.configure(text=str(columns))
        # 若正在播放，列数变化需要重建解码管线（缩放发生在 ffmpeg 侧）。
        if self.is_video and self.current_path:
            pos = self.engine.position()
            self.engine.columns = columns
            if self.engine.playing:
                self.engine.start(pos)
        elif self.source_rgb is not None:
            # 静态图直接重绘，节流避免拖动时卡顿。
            self.after(45, self._rerender)

    def _on_fps(self) -> None:
        """帧率变化：更新解码帧率并重启播放（从当前位置继续）。"""
        try:
            fps = int(self.fps_var.get())
        except (ValueError, tk.TclError):
            return
        fps = max(1, min(60, fps))
        if self.engine.fps == fps:
            return
        self.engine.fps = fps
        self._status(f"字符画帧率：{fps} fps")
        if self.engine.playing:
            pos = self.engine.position()
            self.engine.start(pos)

    def _on_volume(self, value) -> None:
        """音量变化：传给播放引擎，下次播放/重启音频时生效。"""
        try:
            self.engine.set_volume(int(float(value)))
        except (ValueError, tk.TclError):
            pass

    def _rerender(self) -> None:
        """用当前源帧按最新参数重绘。"""
        if self.source_rgb is None:
            return
        columns = self.columns_var.get()
        if self.source_rgb.shape[1] == columns:
            # 播放/导出得到的源是“列×行”网格，必须按网格渲染，不能再按宽高比缩放。
            art = xu_ascii.render_grid(self.source_rgb, columns, self.source_rgb.shape[0],
                                       xu_ascii.CELL_W, xu_ascii.CELL_H, self.fill_var.get())
        else:
            # 静态图片是完整分辨率，按宽高比缩放渲染。
            art = xu_ascii.render(self.source_rgb, columns,
                                  xu_ascii.CELL_W, xu_ascii.CELL_H, self.fill_var.get())
        if art.size == 0:
            return
        self.current_art = art
        self._redraw()
        rows = art.shape[0] // xu_ascii.CELL_H
        self.size_text.configure(
            text=f"{columns} 列 × {rows} 行 · 字符 {xu_ascii.CELL_W}×{xu_ascii.CELL_H} px · "
                 f"{art.shape[1]}×{art.shape[0]} px")

    # ---------------- 定时刷新 ----------------
    def _tick(self) -> None:
        """主线程定时器：取最新解码帧 → 渲染 → 画布；无新帧则跳过。"""
        if self.engine.playing or self.engine.path:
            frame, seq = self.engine.latest()
            if frame is not None and seq != self.last_seq:
                self.last_seq = seq
                # 播放帧本身就是“列×行”网格，必须用 render_grid，避免再次按宽高比缩放。
                self.source_rgb = frame
                art = xu_ascii.render_grid(frame, self.columns_var.get(), frame.shape[0],
                                           xu_ascii.CELL_W, xu_ascii.CELL_H, self.fill_var.get())
                if art.size:
                    self.current_art = art
                    self._redraw()
                    rows = art.shape[0] // xu_ascii.CELL_H
                    self.size_text.configure(
                        text=f"{self.columns_var.get()} 列 × {rows} 行 · "
                             f"字符 {xu_ascii.CELL_W}×{xu_ascii.CELL_H} px · "
                             f"{art.shape[1]}×{art.shape[0]} px")
        # 继续下一次检查（15ms 足够 60fps，且不会空转太多）。
        self.after(15, self._tick)

    def _redraw(self) -> None:
        """把 current_art 等比缩放后画到画布中央；窗口缩放时也调用。"""
        cw, ch = max(1, self.canvas.winfo_width()), max(1, self.canvas.winfo_height())
        self.canvas.delete("all")
        if self.current_art is None or self.current_art.size == 0:
            # 空状态提示，和原版 AsciiView 一致。
            self.canvas.create_text(cw // 2, ch // 2, fill="#6e7682", justify="center",
                                    text="请打开一个视频文件\n可直接把视频拖入窗口，或菜单“文件→打开视频”")
            return
        h, w = self.current_art.shape[:2]
        # 等比缩放系数：取宽高缩放比的较小值，保证完整显示。
        scale = min(cw / w, ch / h)
        nw, nh = max(1, int(w * scale)), max(1, int(h * scale))
        # 用 Pillow 做高质量缩放，再转 PhotoImage。
        img = Image.fromarray(self.current_art, mode="RGB").resize((nw, nh), Image.BILINEAR)
        self._photo = ImageTk.PhotoImage(img)
        self.canvas.create_image(cw // 2, ch // 2, image=self._photo, anchor="center")

    # ---------------- 保存/导出 ----------------
    def save_png(self) -> None:
        """保存当前字符画为 PNG/JPEG。"""
        if self.current_art is None:
            messagebox.showinfo("保存字符画", "当前还没有可保存的字符画。")
            return
        base = os.path.splitext(os.path.basename(self.current_path))[0] or "ascii"
        path = filedialog.asksaveasfilename(
            title="保存字符画", defaultextension=".png", initialfile=base + ".png",
            filetypes=[("PNG 图片", "*.png"), ("JPEG 图片", "*.jpg *.jpeg")])
        if not path:
            return
        if xu_ascii.save_png(self.current_art, path):
            self._status(f"已保存：{os.path.basename(path)}")
        else:
            messagebox.showwarning("保存字符画", f"保存失败：{path}")

    def export_text(self) -> None:
        """把当前源帧导出为 TXT 字符画。"""
        if self.source_rgb is None:
            messagebox.showinfo("导出 TXT", "当前还没有可导出的字符画。")
            return
        base = os.path.splitext(os.path.basename(self.current_path))[0] or "ascii"
        path = filedialog.asksaveasfilename(
            title="导出当前字符画为 TXT", defaultextension=".txt",
            initialfile=base + ".txt", filetypes=[("文本文件", "*.txt")])
        if not path:
            return
        text = xu_ascii.text_art(self.source_rgb, self.columns_var.get())
        if self.is_video and self.source_rgb.shape[1] == self.columns_var.get():
            # 播放帧已经是网格尺寸，直接用 text_art_grid，行列数才正确。
            text = xu_ascii.text_art_grid(self.source_rgb, self.columns_var.get(),
                                          self.source_rgb.shape[0])
        if not text:
            messagebox.showwarning("导出 TXT", "生成字符文本失败。")
            return
        try:
            # 用二进制写入并检查字节数，防止磁盘满时“看起来成功”。
            data = text.encode("utf-8")
            with open(path, "wb") as f:
                written = f.write(data)
            if written != len(data):
                raise OSError("写入不完整")
            self._status(f"已导出 TXT：{os.path.basename(path)}")
        except OSError as e:
            messagebox.showwarning("导出 TXT", f"无法写入文件：{path}\n{e}")

    def export_video(self) -> None:
        """打开导出对话框，确认后在后台线程执行导出。"""
        if self.export_thread is not None:
            self._status("正在导出字符视频，请稍候...")
            return
        if not self.is_video or not self.current_path or not os.path.isfile(self.current_path):
            messagebox.showinfo("导出字符视频", "请先打开或拖入一个视频文件，再导出字符视频。")
            return
        info = self.engine.info if self.engine.info.width > 0 else xu_ffmpeg.probe_media(self.current_path)
        if info.width <= 0:
            messagebox.showwarning("导出字符视频", f"无法读取视频信息：{info.error}")
            return
        dialog = XuMouExportDialog(self, info, self.columns_var.get(), self.fps_var.get(),
                                   self.fill_var.get(), self.current_path)
        self.wait_window(dialog)
        if dialog.result is None:
            return
        cfg = dialog.result
        # 导出时暂停播放，避免两个 ffmpeg 抢磁盘/CPU。
        was_playing = self.engine.playing
        if was_playing:
            self._pause_pos = self.engine.pause()
        # 进度窗口。
        progress = tk.Toplevel(self)
        progress.title("导出字符视频")
        progress.transient(self)
        progress.resizable(False, False)
        progress.grab_set()
        label = tk.Label(progress, text="正在准备导出字符视频...", anchor="w", width=52)
        label.pack(fill="x", padx=12, pady=(12, 4))
        bar = ttk.Progressbar(progress, mode="determinate", maximum=100)
        bar.pack(fill="x", padx=12)
        detail = tk.Label(progress, text="", anchor="w", foreground="#555")
        detail.pack(fill="x", padx=12, pady=(2, 8))
        cancel_btn = tk.Button(progress, text="取消",
                               command=lambda: (self.export_cancel.set(), label.configure(text="正在取消导出...")))
        cancel_btn.pack(pady=(0, 12))
        self.export_cancel = threading.Event()

        def progress_cb(current: int, total: int, message: str) -> None:
            """导出线程回调：只入队，Tk 控件由主线程更新。"""
            self.progress_queue.put((current, total, message))

        def worker() -> None:
            """后台导出线程。"""
            try:
                encoder, frames = xu_ffmpeg.export_video(cfg, progress_cb, self.export_cancel)
                self.progress_queue.put(("done", encoder, frames))
            except xu_ffmpeg.Cancelled:
                self.progress_queue.put(("cancelled", "", 0))
            except Exception as e:  # 任何异常都要回报给用户，不能静默
                self.progress_queue.put(("error", str(e), 0))

        self.export_thread = threading.Thread(target=worker, daemon=True)
        self.export_thread.start()

        def poll() -> None:
            """主线程轮询进度队列，刷新进度条与提示。"""
            try:
                while True:
                    item = self.progress_queue.get_nowait()
                    if item[0] == "done":
                        progress.destroy()
                        self.export_thread = None
                        _, encoder, frames = item
                        messagebox.showinfo(
                            "导出字符视频",
                            f"字符视频已导出：{cfg.output_path}\n编码器：{encoder}\n共 {frames} 帧")
                        self._status("字符视频导出完成")
                        return
                    if item[0] == "cancelled":
                        progress.destroy()
                        self.export_thread = None
                        self._status("已取消导出")
                        return
                    if item[0] == "error":
                        progress.destroy()
                        self.export_thread = None
                        messagebox.showwarning("导出字符视频", str(item[1]))
                        self._status("字符视频导出失败")
                        return
                    current, total, message = item
                    if total > 0:
                        bar.configure(mode="determinate", maximum=total, value=min(current, total))
                    label.configure(text=message)
                    detail.configure(text=f"已渲染 {current} / {total if total > 0 else '?'} 帧")
            except queue.Empty:
                pass
            # 100ms 后再查一次。
            self.after(100, poll)

        poll()

    # ---------------- 帮助/状态 ----------------
    def show_about(self) -> None:
        """关于对话框：版本说明 + 作者署名 + 运行环境。"""
        messagebox.showinfo(
            "关于",
            f"{xu_ascii.style_name()}\n\n作者：徐某\n\n{xu_ascii.style_detail()}\n\n"
            f"开发环境：Python {__import__('sys').version.split()[0]} / Tk {self.tk.call('info', 'patchlevel')}")

    def _status(self, text: str, timeout_ms: int = 6000) -> None:
        """更新状态栏左侧提示，并在 timeout 后恢复默认提示。"""
        self.status_text.configure(text=text)
        # 记录 after id，连续调用时取消旧定时器，避免提示被提前清空。
        if getattr(self, "_status_job", None):
            try:
                self.after_cancel(self._status_job)
            except Exception:
                pass
        self._status_job = self.after(timeout_ms, lambda: self.status_text.configure(
            text="就绪 · 打开视频或拖入文件开始"))


def run_gui(open_path: str | None = None) -> None:
    """启动 GUI；可选直接打开一个文件（命令行传参）。"""
    app = XuMouApp()
    if open_path:
        # 延迟 100ms，等窗口完成布局后再打开，便于截图模式。
        app.after(100, lambda: app.open_any(open_path))
    app.mainloop()
