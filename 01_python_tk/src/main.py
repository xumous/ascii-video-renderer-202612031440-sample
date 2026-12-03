# -*- coding: utf-8 -*-
"""徐某 ASCII 视频工坊 · Python/Tkinter 桌面版
功能：视频/图片字符画预览、播放（含声音）、列数/帧率/音量/背景实时调节、
      字符视频导出（GPU 优先、长视频不断尾）、当前帧 PNG/TXT 导出、命令行批处理。
署名：徐某（XuMou）
"""
import argparse  # 命令行参数解析
import os  # 平台与路径
import queue  # 播放帧队列、导出进度队列
import subprocess  # 启动 ffmpeg/ffplay
import sys  # 退出码、frozen 判断
import threading  # 后台解码与导出线程
import time  # 播放计时
from pathlib import Path  # 路径
from tkinter import BOTH, END, LEFT, RIGHT, TOP, X, Y, Canvas, Tk, StringVar, IntVar, BooleanVar  # Tk 基础组件
from tkinter import filedialog, messagebox, ttk  # 对话框与主题控件

import numpy as np  # 帧数据处理
from PIL import Image, ImageTk  # 位图转 Tk 可显示对象、缩放

import xyx_core as core  # 核心引擎
from xyx_core import CELL_H, CELL_W, ExportConfig  # 常用常量

APP_TITLE = "徐某 ASCII 视频工坊 v1.0"  # 窗口标题
SIGN = "徐某 · 249050433"  # 署名（与原项目学号风格一致）
IMAGE_EXT = {".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp"}  # 支持的静态图片


class XyxApp(Tk):  # 主窗口：继承 Tk，直接作为应用根对象
    """主界面。所有耗时操作都放到线程里，界面只通过队列拿结果，保证不卡。"""

    def __init__(self):  # 构造
        super().__init__()  # 初始化 Tk
        try:  # 固定 Tk 缩放为 1.0，避免高 DPI 下几何尺寸与控件尺寸不同步
            self.tk.call("tk", "scaling", 1.0)  # 关闭自动缩放
        except Exception:  # 极端环境忽略
            pass  # 继续
        self.title(APP_TITLE)  # 设置标题
        self.geometry("1280x820")  # 默认窗口大小
        self.after(80, self._fix_geometry)  # 布局完成后再次校正窗口尺寸
        self.minsize(960, 640)  # 最小尺寸
        self.configure(bg="#101014")  # 深色背景，突出字符画
        self._set_icon()  # 设置图标

        self.columns = IntVar(value=300)  # 字符列数
        self.fps = IntVar(value=24)  # 播放/导出帧率
        self.volume = IntVar(value=80)  # 音量 0..100
        self.fill_bg = BooleanVar(value=True)  # 背景填充
        self.status = StringVar(value="拖入或打开视频/图片开始；默认 300 列 / 24 fps")  # 状态栏
        self.pos_var = StringVar(value="00:00 / 00:00")  # 时间显示

        self.path = ""  # 当前文件
        self.is_video = False  # 是否视频
        self.info = core.MediaInfo()  # 元信息
        self.playing = False  # 是否正在播放
        self.pos = 0.0  # 当前播放位置（秒）
        self._pos_t0 = 0.0  # 本次播放起点对应的系统时间
        self._play_from = 0.0  # 本次播放从哪一秒开始
        self._token = 0  # 播放会话编号：旧线程发现编号变化就退出
        self._frame_q = queue.Queue(maxsize=2)  # 解码帧队列（最多 2 帧，天然丢帧防积压）
        self._dec_proc = None  # 解码进程
        self._audio_proc = None  # 音频进程
        self._last_small = None  # 最近一帧网格（改列数/背景时重绘）
        self._last_art = None  # 最近一帧字符画（导出 PNG 用）
        self._photo = None  # 防止 PhotoImage 被垃圾回收
        self._export_cancel = None  # 导出取消标志
        self._export_q = queue.Queue()  # 导出进度队列
        self._ended = False  # 播放线程结束标志（线程不直接碰 Tk，避免跨线程崩溃）

        self._build_menu()  # 菜单与顶部按钮（一并创建）
        self._build_body()  # 画布 + 右侧面板
        self._build_status()  # 状态栏
        self.after(30, self._poll_frames)  # 启动帧轮询
        self.after(200, self._tick)  # 启动时间刷新

    def _fix_geometry(self):  # 高 DPI 下强制重新应用几何尺寸，保证控件铺满
        try:  # 某些主题会延迟布局
            self.update_idletasks()  # 先完成布局
            self.geometry("1280x820")  # 再设置一次
            self.update_idletasks()  # 立即生效
        except Exception:  # 忽略
            pass  # 继续

    def _fix_geometry(self):  # 高 DPI 下强制重新应用几何尺寸，保证控件铺满
        try:  # 某些主题会延迟布局
            self.update_idletasks()  # 先完成布局
            self.geometry("1280x820")  # 再设置一次
            self.update_idletasks()  # 立即生效
        except Exception:  # 忽略
            pass  # 继续

    def _set_icon(self):  # 设置窗口图标
        for name in ("App.ico", "app.ico", "App2.ico"):  # 兼容不同大小写
            p = core.app_dir() / name  # 候选路径
            if p.is_file():  # 存在
                try:  # 图标格式可能不被支持
                    self.iconbitmap(default=str(p))  # 设置
                    return  # 成功
                except Exception:  # 忽略
                    pass  # 继续尝试

    def _build_menu(self):  # 构建菜单栏
        bar = ttk.Frame(self)  # 用 Frame 模拟工具条（ttk 菜单在某些平台不统一）
        bar.pack(side=TOP, fill=X, padx=8, pady=6)  # 顶部放置
        buttons = [  # 按钮定义：文字, 回调
            ("打开", self.open_dialog),  # 打开文件
            ("播放/暂停", self.toggle_play),  # 播放暂停
            ("停止", self.stop),  # 停止
            ("导出视频", self.export_dialog),  # 导出视频
            ("导出PNG", self.save_png),  # 当前帧
            ("导出TXT", self.save_txt),  # 文本字符画
            ("关于", self.about),  # 关于
        ]
        for text, cb in buttons:  # 逐个创建
            b = ttk.Button(bar, text=text, command=cb)  # 按钮
            b.pack(side=LEFT, padx=(0, 6))  # 左排
        ttk.Label(bar, text="徐某 ASCII 视频工坊", foreground="#888").pack(side=RIGHT)  # 右侧品牌

    def _build_body(self):  # 画布与右侧控制面板
        body = ttk.Frame(self)  # 主体容器
        body.pack(fill=BOTH, expand=True, padx=8, pady=(0, 6))  # 填充

        self.canvas = Canvas(body, bg="#000000", highlightthickness=0)  # 黑色画布
        self.canvas.pack(side=LEFT, fill=BOTH, expand=True)  # 左侧自适应
        self.canvas.bind("<Configure>", lambda e: self._redraw_last())  # 窗口缩放时重绘最近一帧

        right = ttk.Frame(body, width=280)  # 右侧面板
        right.pack(side=RIGHT, fill=Y, padx=(8, 0))  # 固定宽度
        right.pack_propagate(False)  # 不随子控件收缩

        def group(title):  # 小工具：带标题的分组框
            f = ttk.LabelFrame(right, text=title, padding=8)  # 分组框
            f.pack(fill=X, pady=(0, 8))  # 纵向排列
            return f  # 返回容器

        g = group("字符设置")  # 第一组
        ttk.Label(g, text="字符列数（10-800）").pack(anchor="w")  # 标题
        self.col_label = ttk.Label(g, text="300", foreground="#0a7")  # 数值显示
        self.col_label.pack(anchor="e")  # 右对齐
        sc = ttk.Scale(g, from_=core.MIN_COLS, to=core.MAX_COLS, orient="horizontal",  # 滑块
                       command=self._on_columns)  # 拖动回调
        sc.set(300)  # 初始值
        sc.pack(fill=X)  # 铺满
        self.col_scale = sc  # 保存引用

        row = ttk.Frame(g)  # 帧率行
        row.pack(fill=X, pady=(8, 0))  # 排列
        ttk.Label(row, text="帧率").pack(side=LEFT)  # 标签
        self.fps_spin = ttk.Spinbox(row, from_=core.MIN_FPS, to=core.MAX_FPS, width=6,  # 数字框
                                    textvariable=self.fps, command=self._on_fps)  # 回调
        self.fps_spin.pack(side=RIGHT)  # 右对齐
        ttk.Checkbutton(g, text="填充字符格背景", variable=self.fill_bg,  # 背景开关
                        command=self._on_fill).pack(anchor="w", pady=(6, 0))  # 回调

        g2 = group("播放控制")  # 第二组
        ttk.Label(g2, text="音量").pack(anchor="w")  # 标签
        vs = ttk.Scale(g2, from_=0, to=100, orient="horizontal", command=self._on_volume)  # 音量滑块
        vs.set(80)  # 初始音量
        vs.pack(fill=X)  # 铺满
        self.pos_scale = ttk.Scale(g2, from_=0, to=1, orient="horizontal",  # 进度条
                                   command=self._on_seek_drag)  # 拖动时只更新时间文字
        self.pos_scale.pack(fill=X, pady=(8, 0))  # 铺满
        self.pos_scale.bind("<ButtonRelease-1>", self._on_seek)  # 松开后真正跳转
        ttk.Label(g2, textvariable=self.pos_var).pack(anchor="e")  # 时间文本

        g3 = group("导出设置")  # 第三组：默认值，导出对话框会继承
        ttk.Label(g3, text="编码器").pack(anchor="w")  # 标签
        self.enc_var = StringVar(value="auto")  # 编码器
        ttk.Combobox(g3, textvariable=self.enc_var, state="readonly",  # 只读下拉
                     values=["auto", "nvenc", "qsv", "amf", "cpu"]).pack(fill=X)  # 选项
        ttk.Label(g3, text="质量").pack(anchor="w", pady=(6, 0))  # 标签
        self.quality_var = StringVar(value="标准")  # 质量
        ttk.Combobox(g3, textvariable=self.quality_var, state="readonly",  # 只读
                     values=["高质量", "标准", "小体积"]).pack(fill=X)  # 选项
        ttk.Label(g3, text="封装").pack(anchor="w", pady=(6, 0))  # 标签
        self.mkv_var = BooleanVar(value=False)  # 是否 MKV
        ttk.Checkbutton(g3, text="使用 MKV 封装", variable=self.mkv_var).pack(anchor="w")  # 勾选
        self.hevc_var = BooleanVar(value=False)  # 是否 HEVC
        ttk.Checkbutton(g3, text="使用 HEVC(H.265)", variable=self.hevc_var).pack(anchor="w")  # 勾选
        self.audio_var = BooleanVar(value=True)  # 保留音频
        ttk.Checkbutton(g3, text="保留音频", variable=self.audio_var).pack(anchor="w")  # 勾选

    def _build_status(self):  # 状态栏
        bar = ttk.Frame(self)  # 容器
        bar.pack(side="bottom", fill=X)  # 底部
        ttk.Label(bar, textvariable=self.status, anchor="w").pack(side=LEFT, fill=X, expand=True, padx=8)  # 左状态
        ttk.Label(bar, text=SIGN, foreground="#666").pack(side=RIGHT, padx=8)  # 署名

    def open_dialog(self):  # 打开文件对话框
        p = filedialog.askopenfilename(  # 选择文件
            title="打开视频或图片",  # 标题
            filetypes=[
                ("视频/图片", "*.mp4 *.mkv *.avi *.mov *.webm *.flv *.ts *.m4v *.gif *.png *.jpg *.jpeg *.bmp *.webp"),
                # 过滤
                ("所有文件", "*.*")])  # 兜底
        if p:  # 用户选了
            self.open_path(p)  # 打开

    def open_path(self, path: str):  # 打开视频或图片
        p = Path(path)  # 路径对象
        if not p.is_file():  # 不存在
            messagebox.showerror("错误", f"文件不存在：\n{path}")  # 提示
            return  # 结束
        self.stop(silent=True)  # 先停掉旧播放
        self.path = str(p)  # 记录
        self.is_video = p.suffix.lower() not in IMAGE_EXT  # 扩展名判断类型
        self.title(f"{p.name} - {APP_TITLE}")  # 标题
        self.info = core.probe_media(self.path)  # 视频/图片都先探测真实尺寸（图片也会被 ffmpeg 识别为单帧视频流）
        if self.info.width <= 0:  # 尺寸解析失败
            messagebox.showerror("无法打开", self.info.error or "无法读取媒体信息")  # 提示
            return  # 结束
        if not self.is_video:  # 图片没有时长
            self.info.duration = 0.0  # 归零
        self.pos = 0.0  # 归零
        self.pos_scale.configure(to=max(0.001, self.info.duration), value=0)  # 进度条范围
        self._update_pos_text(0)  # 时间文字
        if self.is_video:  # 视频：立即播放
            self._start_play(0.0)  # 从头播放
            self.status.set(f"正在播放 {p.name} · {self.info.width}x{self.info.height} · {self.columns.get()} 列")  # 状态
        else:  # 图片：解码一帧
            try:  # 解码可能失败
                rows = core.cell_rows(self.info.width, self.info.height, self.columns.get())  # 按真实比例算行数
                small = core.decode_frame(self.path, self.columns.get(), rows)  # 解码一帧
                self._show_small(small)  # 显示
                self.status.set(f"静态图片：{p.name} · {self.info.width}x{self.info.height}")  # 状态
            except Exception as e:  # 失败
                messagebox.showerror("打开失败", str(e))  # 提示

    def _video_rows(self):  # 当前列数下的行数
        return core.cell_rows(self.info.width, self.info.height, self.columns.get())  # 按元信息算

    def _start_play(self, seek: float):  # 从 seek 秒开始播放
        self._kill_procs()  # 结束旧进程
        self._token += 1  # 新会话
        token = self._token  # 保存
        self.playing = True  # 标记
        self._play_from = seek  # 起点
        self._pos_t0 = time.time() - seek  # 让 pos = now - t0
        self.pos = seek  # 当前位置
        ff = core.find_ffmpeg()  # ffmpeg
        if not ff:  # 缺失
            messagebox.showerror("缺少 FFmpeg", "未找到 ffmpeg，无法播放/导出")  # 提示
            self.playing = False  # 复位
            return  # 结束
        rows = self._video_rows()  # 行数
        cols = self.columns.get()  # 列数
        frame_bytes = cols * rows * 3  # 帧大小
        cmd = [ff, "-hide_banner", "-nostdin", "-v", "error"]  # 基础
        if seek > 0:  # 跳转
            cmd += ["-ss", f"{seek:.3f}"]  # 输入侧跳转（快）
        cmd += ["-i", self.path, "-map", "0:v:0", "-an",  # 只要视频
                "-vf", f"scale={cols}:{rows}:flags=bilinear,fps={self.fps.get()}",  # 缩放到网格
                "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]  # 原始输出
        try:  # 启动
            self._dec_proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,  # 管道
                                              creationflags=0x08000000 if os.name == "nt" else 0)  # 隐藏控制台
        except Exception as e:  # 启动失败
            messagebox.showerror("播放失败", str(e))  # 提示
            self.playing = False  # 复位
            return  # 结束
        self._start_audio(seek)  # 同步播放音频
        t = threading.Thread(target=self._read_frames, args=(token, frame_bytes, rows, cols), daemon=True)  # 读帧线程
        t.start()  # 启动

    def _start_audio(self, seek: float):  # 播放原视频声音
        if self.volume.get() <= 0:  # 静音
            return  # 不启动
        ffplay = core.find_tool("ffplay")  # 定位 ffplay
        if not ffplay:  # 没有 ffplay
            return  # 只是没声音，不阻塞
        cmd = [ffplay, "-hide_banner", "-v", "error", "-nodisp", "-autoexit",  # 无窗口
               "-volume", str(self.volume.get())]  # 音量
        if seek > 0:  # 跳转
            cmd += ["-ss", f"{seek:.3f}"]  # 音频跳转
        cmd += [self.path]  # 源文件
        try:  # 启动
            self._audio_proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,  # 静默
                                                creationflags=0x08000000 if os.name == "nt" else 0)  # 隐藏
        except Exception:  # 忽略音频失败
            self._audio_proc = None  # 清空

    def _read_frames(self, token: int, frame_bytes: int, rows: int, cols: int):  # 后台读帧
        proc = self._dec_proc  # 当前解码器
        if not proc or not proc.stdout:  # 没进程
            return  # 结束
        while self._token == token and proc.poll() is None:  # 会话有效且进程还活着
            buf = proc.stdout.read(frame_bytes)  # 读满一帧
            if not buf or len(buf) < frame_bytes:  # 结束/残帧
                break  # 退出
            arr = np.frombuffer(buf, dtype=np.uint8).reshape(rows, cols, 3)  # 网格帧
            try:  # 队列满时丢弃旧帧
                self._frame_q.put_nowait(arr)  # 放入
            except queue.Full:  # 满了
                try:  # 丢掉最旧的一帧
                    self._frame_q.get_nowait()  # 取出
                except queue.Empty:  # 空
                    pass  # 忽略
                try:  # 再放新帧
                    self._frame_q.put_nowait(arr)  # 放入
                except queue.Full:  # 仍满
                    pass  # 放弃这帧
        if self._token == token:  # 自然播放结束
            self._ended = True  # 交给主线程轮询处理（Tk 不是线程安全的）

    def _poll_frames(self):  # 主线程定时取帧显示
        if self._ended:  # 播放线程已结束
            self._ended = False  # 复位
            self._on_play_end()  # 主线程处理
        try:  # 非阻塞取
            arr = self._frame_q.get_nowait()  # 取一帧
            self._show_small(arr)  # 显示
        except queue.Empty:  # 没有新帧
            pass  # 保持上一帧
        self.after(max(5, int(1000 / max(1, self.fps.get()))), self._poll_frames)  # 按帧率轮询

    def _show_small(self, small):  # 渲染并显示网格帧
        self._last_small = small  # 记住，便于改参数重绘
        art = core.render_small(small, self.fill_bg.get())  # 字符画
        self._last_art = art  # 记住，供导出 PNG
        self._redraw_art(art)  # 显示

    def _redraw_art(self, art):  # 把字符画缩放显示到画布
        if art is None:  # 空
            return  # 结束
        cw = max(1, self.canvas.winfo_width())  # 画布宽
        ch = max(1, self.canvas.winfo_height())  # 画布高
        img = Image.fromarray(art, "RGB")  # 转 PIL
        scale = min(cw / img.width, ch / img.height)  # 等比缩放
        tw, th = max(1, int(img.width * scale)), max(1, int(img.height * scale))  # 目标尺寸
        img = img.resize((tw, th), Image.NEAREST)  # 最近邻，保持像素感
        self._photo = ImageTk.PhotoImage(img)  # 转 Tk 图像
        self.canvas.delete("all")  # 清空
        self.canvas.create_image(cw // 2, ch // 2, image=self._photo)  # 居中绘制

    def _redraw_last(self):  # 重新渲染最近一帧（改列数/背景/窗口缩放时用）
        if self._last_small is not None:  # 有缓存
            self._show_small(self._last_small)  # 重绘

    def _on_columns(self, value):  # 列数滑块
        cols = int(float(value))  # 取整
        if cols == self.columns.get():  # 没变化
            return  # 结束
        self.columns.set(cols)  # 更新
        self.col_label.configure(text=str(cols))  # 数值文字
        # 拖动时事件很密集：延迟 140ms 只执行最后一次，避免反复重启解码器
        if getattr(self, "_col_job", None):  # 已有待执行任务
            self.after_cancel(self._col_job)  # 取消
        self._col_job = self.after(140, self._apply_columns)  # 重新排程

    def _apply_columns(self):  # 真正应用列数变化
        self._col_job = None  # 清空任务号
        if not self.path:  # 没有文件
            return  # 结束
        if self.is_video:  # 视频：按当前时间重启解码
            self._start_play(max(0.0, self._current_pos()))  # 重启
        else:  # 图片：按真实比例重新解码
            try:  # 可能读失败
                rows = core.cell_rows(self.info.width, self.info.height, self.columns.get())  # 行数
                self._show_small(core.decode_frame(self.path, self.columns.get(), rows))  # 显示
            except Exception:  # 忽略
                pass  # 保持

    def _on_fps(self):  # 帧率变化
        if self.playing:  # 播放中
            self._start_play(max(0.0, self._current_pos()))  # 重启以生效

    def _on_fill(self):  # 背景填充开关
        self._redraw_last()  # 重绘

    def _on_volume(self, value):  # 音量变化
        if self.playing:  # 播放中重启音频以立即生效
            if self._audio_proc and self._audio_proc.poll() is None:  # 有音频进程
                try:  # 杀掉
                    self._audio_proc.kill()  # 强杀
                except Exception:  # 忽略
                    pass  # 继续
            self._start_audio(max(0.0, self._current_pos()))  # 从当前位置重开

    def _current_pos(self):  # 计算当前播放位置
        if not self.playing:  # 暂停时用记录值
            return self.pos  # 返回
        return min(self.info.duration or 1e9, time.time() - self._pos_t0)  # 实时位置

    def _tick(self):  # 每 200ms 刷新进度
        if self.playing:  # 播放中
            p = self._current_pos()  # 当前位置
            self.pos = p  # 记录
            self._update_pos_text(p)  # 文字
            try:  # 更新滑块（不触发跳转）
                self.pos_scale.set(p)  # 设置
            except Exception:  # 忽略
                pass  # 继续
        self.after(200, self._tick)  # 下次

    def _update_pos_text(self, p):  # 时间文字
        total = self.info.duration or 0  # 总时长

        def fmt(x):  # 秒 -> mm:ss
            x = max(0, int(x))  # 取整
            return f"{x // 60:02d}:{x % 60:02d}"  # 格式

        self.pos_var.set(f"{fmt(p)} / {fmt(total)}")  # 更新

    def _on_seek_drag(self, value):  # 拖动进度条
        if not self.playing:  # 未播放时只更新文字
            self._update_pos_text(float(value))  # 文字

    def _on_seek(self, _event):  # 松开进度条
        v = float(self.pos_scale.get())  # 目标位置
        self.pos = v  # 记录
        if self.playing:  # 播放中重启
            self._start_play(v)  # 跳转
        elif self.is_video and self.path:  # 暂停时显示该时间点的画面
            try:  # 可能失败
                small = core.decode_frame(self.path, self.columns.get(), self._video_rows(), v)  # 解码一帧
                self._show_small(small)  # 显示
            except Exception as e:  # 失败提示
                self.status.set(f"跳转失败：{e}")  # 状态

    def toggle_play(self):  # 播放/暂停
        if not self.path:  # 没打开文件
            return  # 结束
        if not self.is_video:  # 图片无需播放
            return  # 结束
        if self.playing:  # 正在播放 → 暂停
            self.pos = max(0.0, self._current_pos())  # 记住位置
            self._kill_procs()  # 停进程
            self.playing = False  # 标记
            self.status.set(f"已暂停于 {self.pos:.1f}s")  # 状态
        else:  # 暂停 → 播放
            self._start_play(self.pos)  # 从记录位置开始
            self.status.set("正在播放")  # 状态

    def stop(self, silent=False):  # 停止播放
        self._kill_procs()  # 关进程
        self.playing = False  # 标记
        self.pos = 0.0  # 归零
        self._token += 1  # 让旧线程失效
        if not silent:  # 非静默时更新界面
            self._update_pos_text(0)  # 时间
            try:
                self.pos_scale.set(0)  # 进度
            except Exception:  # 忽略
                pass  # 继续
            self.status.set("已停止")  # 状态

    def _kill_procs(self):  # 结束解码/音频进程
        for p in (self._dec_proc, self._audio_proc):  # 两个进程
            if p and p.poll() is None:  # 还活着
                try:  # 强杀
                    p.kill()  # 结束
                except Exception:  # 忽略
                    pass  # 继续
        self._dec_proc = None  # 清空
        self._audio_proc = None  # 清空
        while True:  # 清空帧队列
            try:
                self._frame_q.get_nowait()  # 取
            except queue.Empty:  # 空
                break  # 结束

    def _on_play_end(self):  # 播放到结尾
        self.playing = False  # 标记
        self.pos = self.info.duration or 0  # 位置到结尾
        self._kill_procs()  # 清理
        self.status.set("播放结束")  # 状态

    def save_png(self):  # 导出当前帧 PNG
        if self._last_art is None:  # 没有画面
            messagebox.showinfo("提示", "请先打开视频或图片")  # 提示
            return  # 结束
        p = filedialog.asksaveasfilename(title="保存字符画 PNG", defaultextension=".png",  # 对话框
                                         filetypes=[("PNG 图片", "*.png")])  # 类型
        if not p:  # 取消
            return  # 结束
        try:  # 保存
            Image.fromarray(self._last_art, "RGB").save(p)  # 写文件
            self.status.set(f"已保存：{p}")  # 状态
        except Exception as e:  # 失败
            messagebox.showerror("保存失败", str(e))  # 提示

    def save_txt(self):  # 导出文本字符画
        if self._last_small is None:  # 没有画面
            messagebox.showinfo("提示", "请先打开视频或图片")  # 提示
            return  # 结束
        p = filedialog.asksaveasfilename(title="保存字符画 TXT", defaultextension=".txt",  # 对话框
                                         filetypes=[("文本文件", "*.txt")])  # 类型
        if not p:  # 取消
            return  # 结束
        try:  # 写文件
            Path(p).write_text(core.text_art(self._last_small), encoding="utf-8")  # UTF-8 保证跨平台
            self.status.set(f"已导出文本：{p}")  # 状态
        except Exception as e:  # 失败
            messagebox.showerror("保存失败", str(e))  # 提示

    def export_dialog(self):  # 导出视频对话框
        if not self.path or not self.is_video:  # 必须是视频
            messagebox.showinfo("提示", "请先打开一个视频文件")  # 提示
            return  # 结束
        win = Toplevel(self)  # 子窗口
        win.title("导出字符视频")  # 标题
        win.geometry("460x420")  # 尺寸
        win.transient(self)  # 依附主窗口
        win.grab_set()  # 模态
        frm = ttk.Frame(win, padding=12)  # 内容
        frm.pack(fill=BOTH, expand=True)  # 填充

        cols = IntVar(value=self.columns.get())  # 列数
        fps = IntVar(value=self.fps.get())  # 帧率
        enc = StringVar(value=self.enc_var.get())  # 编码器
        quality = StringVar(value=self.quality_var.get())  # 质量
        mkv = BooleanVar(value=self.mkv_var.get())  # 封装
        hevc = BooleanVar(value=self.hevc_var.get())  # HEVC
        audio = BooleanVar(value=self.audio_var.get())  # 音频
        fill = BooleanVar(value=self.fill_bg.get())  # 背景
        out = StringVar(value=str(Path(self.path).with_name(Path(self.path).stem + "_ascii.mp4")))  # 默认输出

        def row(label, factory):  # 布局小工具：factory 接收父容器并返回控件，保证父子关系正确
            r = ttk.Frame(frm)  # 行
            r.pack(fill=X, pady=3)  # 排列
            ttk.Label(r, text=label, width=10).pack(side=LEFT)  # 标签
            factory(r).pack(side=LEFT, fill=X, expand=True)  # 创建并放置控件

        row("字符列数", lambda p: ttk.Spinbox(p, from_=core.MIN_COLS, to=core.MAX_COLS, textvariable=cols))  # 列数
        row("帧率", lambda p: ttk.Spinbox(p, from_=core.MIN_FPS, to=core.MAX_FPS, textvariable=fps))  # 帧率
        row("编码器", lambda p: ttk.Combobox(p, textvariable=enc, state="readonly",  # 编码器
                                             values=["auto", "nvenc", "qsv", "amf", "cpu"]))  # 选项
        row("质量", lambda p: ttk.Combobox(p, textvariable=quality, state="readonly",  # 质量
                                           values=["高质量", "标准", "小体积"]))  # 选项
        opts = ttk.Frame(frm)  # 勾选项容器
        opts.pack(fill=X, pady=4)  # 排列
        ttk.Checkbutton(opts, text="MKV", variable=mkv).pack(side=LEFT)  # 封装
        ttk.Checkbutton(opts, text="HEVC", variable=hevc).pack(side=LEFT, padx=8)  # 编码
        ttk.Checkbutton(opts, text="保留音频", variable=audio).pack(side=LEFT)  # 音频
        ttk.Checkbutton(opts, text="填充背景", variable=fill).pack(side=LEFT, padx=8)  # 背景
        outrow = ttk.Frame(frm)  # 输出行
        outrow.pack(fill=X, pady=(6, 0))  # 排列
        ttk.Label(outrow, text="输出文件", width=10).pack(side=LEFT)  # 标签
        ttk.Entry(outrow, textvariable=out).pack(side=LEFT, fill=X, expand=True)  # 输入框

        def browse():  # 选择输出
            p = filedialog.asksaveasfilename(title="保存字符视频", defaultextension=".mp4",  # 对话框
                                             filetypes=[("MP4", "*.mp4"), ("MKV", "*.mkv")])  # 类型
            if p:  # 选了
                out.set(p)  # 更新

        ttk.Button(outrow, text="浏览", command=browse).pack(side=LEFT, padx=(4, 0))  # 按钮
        prog = ttk.Progressbar(frm, mode="determinate", maximum=100)  # 进度条
        prog.pack(fill=X, pady=(12, 4))  # 排列
        msg = StringVar(value="准备导出")  # 状态文字
        ttk.Label(frm, textvariable=msg).pack(anchor="w")  # 显示
        btns = ttk.Frame(frm)  # 按钮行
        btns.pack(fill=X, pady=(10, 0))  # 排列
        cancel_flag = threading.Event()  # 取消标志
        start_btn = ttk.Button(btns, text="开始导出")  # 开始按钮
        start_btn.pack(side=RIGHT)  # 右侧
        close_btn = ttk.Button(btns, text="关闭", command=lambda: (cancel_flag.set(), win.destroy()))  # 关闭
        close_btn.pack(side=RIGHT, padx=(0, 8))  # 右侧

        def poll():  # 轮询导出线程消息
            try:  # 非阻塞
                while True:  # 取完为止
                    kind, a, b = self._export_q.get_nowait()  # 消息
                    if kind == "progress":  # 进度
                        total = max(1, b)  # 总数
                        prog.configure(value=min(100, a * 100 / total))  # 百分比
                        msg.set(f"{a}/{b}")  # 文字
                    elif kind == "message":  # 文本
                        msg.set(a)  # 更新
                    elif kind == "done":  # 完成
                        prog.configure(value=100 if a else 0)  # 进度
                        msg.set(b)  # 结果
                        if a:  # 成功
                            messagebox.showinfo("导出完成", b, parent=win)  # 提示
                        else:  # 失败
                            messagebox.showerror("导出失败", b, parent=win)  # 提示
                        start_btn.configure(state="normal")  # 恢复按钮
            except queue.Empty:  # 没消息
                pass  # 继续
            if win.winfo_exists():  # 窗口还在
                win.after(120, poll)  # 继续轮询

        def start():  # 开始导出
            start_btn.configure(state="disabled")  # 防重复点击
            qmap = {"高质量": 0, "标准": 1, "小体积": 2}  # 质量映射
            cfg = ExportConfig(  # 组装配置
                input_path=self.path,  # 源
                output_path=out.get(),  # 目标
                columns=cols.get(),  # 列数
                fps=fps.get(),  # 帧率
                encoder=enc.get(),  # 编码器
                hevc=hevc.get(),  # HEVC
                quality=qmap.get(quality.get(), 1),  # 质量
                fill_background=fill.get(),  # 背景
                matroska=mkv.get(),  # 封装
                include_audio=audio.get(),  # 音频
                ffmpeg=core.find_ffmpeg(),  # ffmpeg
            )

            def work():  # 后台执行
                def prog(cur, total, text):  # 进度回调
                    self._export_q.put(("progress", cur, total))  # 入队
                    self._export_q.put(("message", text, 0))  # 入队

                ok, text, frames = core.export_video(cfg, prog, cancel_flag)  # 执行
                self._export_q.put(("done", ok, text))  # 完成消息

            threading.Thread(target=work, daemon=True).start()  # 启动线程

        start_btn.configure(command=start)  # 绑定
        win.after(120, poll)  # 启动轮询

    def about(self):  # 关于对话框
        messagebox.showinfo("关于", f"{APP_TITLE}\n\n"  # 标题
                                    "徐某 ASCII 视频工坊：把视频/图片实时转成彩色字符画，并用 FFmpeg 导出字符视频。\n\n"  # 说明
                                    "特点：\n"  # 列表
                                    "· 4x8 字符格 + 48 级点阵梯度，画面比例不变\n"  # 特点
                                    "· GPU 编码自动探测，失败回退 CPU\n"  # 特点
                                    "· 长视频导出修复：音频补帧、帧数校验、绝不覆盖同名文件\n\n"  # 关键
                                    f"署名：{SIGN}")  # 署名


def cli(argv):  # 命令行入口（便于自动测试）
    ap = argparse.ArgumentParser(add_help=True)  # 解析器
    ap.add_argument("--render", nargs=2, metavar=("IN", "OUT"))  # 图片转字符画
    ap.add_argument("--export-text", nargs=2, metavar=("IN", "OUT"))  # 图片转 TXT
    ap.add_argument("--probe")  # 探测视频
    ap.add_argument("--export-video", nargs=2, metavar=("IN", "OUT"))  # 导出视频
    ap.add_argument("--columns", type=int, default=300)  # 列数
    ap.add_argument("--fps", type=int, default=24)  # 帧率
    ap.add_argument("--encoder", default="auto")  # 编码器
    ap.add_argument("--hevc", action="store_true")  # HEVC
    ap.add_argument("--quality", type=int, default=1)  # 质量
    ap.add_argument("--no-fill", action="store_true")  # 关闭背景填充
    ap.add_argument("--mkv", action="store_true")  # MKV
    ap.add_argument("--no-audio", action="store_true")  # 不要音频
    ap.add_argument("file", nargs="?")  # 直接打开的文件
    args = ap.parse_args(argv)  # 解析
    if args.probe:  # 探测模式
        info = core.probe_media(args.probe)  # 读取
        if info.width <= 0:  # 失败
            print("probe failed:", info.error, file=sys.stderr)  # 输出
            return 5  # 错误码
        print(f"video {info.width}x{info.height} duration={info.duration:.3f} audio={int(info.has_audio)}")  # 结果
        return 0  # 成功
    if args.render:  # 图片渲染
        src, dst = args.render  # 参数
        info = core.probe_media(src)  # 用 ffmpeg 读图片尺寸
        w, h = (info.width, info.height) if info.width else (1920, 1080)  # 兜底尺寸
        rows = core.cell_rows(w, h, args.columns)  # 行数
        small = core.decode_frame(src, args.columns, rows)  # 解码
        art = core.render_small(small, not args.no_fill)  # 渲染
        Image.fromarray(art, "RGB").save(dst)  # 保存
        print(f"rendered {dst} {art.shape[1]}x{art.shape[0]}")  # 输出
        return 0  # 成功
    if args.export_text:  # 文本导出
        src, dst = args.export_text  # 参数
        info = core.probe_media(src)  # 尺寸
        w, h = (info.width, info.height) if info.width else (1920, 1080)  # 兜底
        rows = core.cell_rows(w, h, args.columns)  # 行数
        small = core.decode_frame(src, args.columns, rows)  # 解码
        Path(dst).write_text(core.text_art(small), encoding="utf-8")  # 写文件
        print(f"exported {dst}")  # 输出
        return 0  # 成功
    if args.export_video:  # 视频导出
        src, dst = args.export_video  # 参数
        cfg = ExportConfig(src, dst, args.columns, args.fps, args.encoder, args.hevc,  # 配置
                           args.quality, not args.no_fill, args.mkv, not args.no_audio,  # 配置
                           core.find_ffmpeg())  # ffmpeg

        def prog(cur, total, text):  # 控制台进度
            print(f"\r{text}   ", end="", flush=True)  # 单行刷新

        ok, text, frames = core.export_video(cfg, prog)  # 执行
        print()  # 换行
        if not ok:  # 失败
            print("export failed:", text, file=sys.stderr)  # 输出
            return 4  # 错误码
        print(text)  # 成功信息
        return 0  # 成功
    app = XyxApp()  # 图形界面
    if args.file:  # 命令行带文件
        app.after(100, lambda: app.open_path(args.file))  # 启动后打开
    app.mainloop()  # 进入事件循环
    return 0  # 正常退出


if __name__ == "__main__":  # 入口
    sys.exit(cli(sys.argv[1:]))  # 运行
