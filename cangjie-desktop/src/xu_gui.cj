// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— 主窗口 GUI
// 文件名：xu_gui.cj
// 作用：Win32 自绘界面（不依赖任何 UI 框架），负责菜单、字符画画布、控制面板、
//       播放/暂停/停止、保存 PNG、导出 TXT、打开导出对话框、拖拽打开文件、状态栏。
// 为什么自绘：仓颉没有官方 Windows GUI 框架，直接用 GDI 画最稳定，
//             同时避免大量子窗口控件带来的消息与字体适配工作。
// 知识点：WndProc 消息循环、GDI 双缓冲、DIB 位图、阻塞式解码线程 + 定时器刷新。
// 难度：高 —— 自绘布局、命中测试、线程安全都要自己保证。
// ==========================================================================

// 原子量（播放/导出的跨线程标志）。
import std.sync.*

// 文件写入（导出 TXT 用）。
import std.fs.*

// ---------------- 界面颜色（0x00BBGGRR，与 COLORREF 一致） -------------

// 纯黑：画布底色。
const XU_C_BLACK: UInt32 = 0x000000

// 窗口背景（深灰）。
const XU_C_BG: UInt32 = 0x001E1E1E

// 控制面板背景。
const XU_C_PANEL: UInt32 = 0x00252526

// 主文字色（浅灰白）。
const XU_C_TEXT: UInt32 = 0x00E8E8E8

// 次要文字色。
const XU_C_SUB: UInt32 = 0x009A9A9A

// 主题色（蓝）。
const XU_C_ACCENT: UInt32 = 0x00F59B3A

// 按钮底色。
const XU_C_BTN: UInt32 = 0x00333334

// 按钮悬停色。
const XU_C_BTN_HOT: UInt32 = 0x00404042

// 按钮边框。
const XU_C_BORDER: UInt32 = 0x00505052

// 状态栏背景。
const XU_C_STATUS: UInt32 = 0x0019191A

// ---------------- 控件 ID（按钮数组下标 / 菜单命令） -------------

// 面板按钮：打开视频。
const XU_BTN_OPEN: Int64 = 0
// 播放/暂停。
const XU_BTN_PLAY: Int64 = 1
// 停止。
const XU_BTN_STOP: Int64 = 2
// 保存 PNG。
const XU_BTN_SAVE: Int64 = 3
// 导出视频。
const XU_BTN_EXPORT: Int64 = 4
// 导出 TXT。
const XU_BTN_TXT: Int64 = 5
// 按钮总数。
const XU_BTN_COUNT: Int64 = 6

// 菜单命令：文件。
const XU_CMD_OPEN: Int64 = 1001
// 保存当前字符画。
const XU_CMD_SAVE: Int64 = 1002
// 导出字符视频。
const XU_CMD_EXPORT: Int64 = 1003
// 导出 TXT。
const XU_CMD_TXT: Int64 = 1004
// 退出。
const XU_CMD_QUIT: Int64 = 1005
// 播放/暂停。
const XU_CMD_PLAY: Int64 = 2001
// 停止。
const XU_CMD_STOP: Int64 = 2002
// 控制面板显隐。
const XU_CMD_PANEL: Int64 = 3001
// 关于。
const XU_CMD_ABOUT: Int64 = 4001

// 滑块 ID：列数、帧率、音量。
const XU_SLIDER_COLS: Int64 = 0
// 帧率滑块。
const XU_SLIDER_FPS: Int64 = 1
// 音量滑块。
const XU_SLIDER_VOL: Int64 = 2

// 窗口类名（宽字符常量用普通字符串，创建时再转）。
const XU_MAIN_CLASS: String = "XuMouAsciiMain"

// 窗口标题。
const XU_WINDOW_TITLE: String = "徐某 ASCII 视频渲染器 · 仓颉版"

// 控制面板宽度。
const XU_PANEL_W: Int32 = 344

// 状态栏高度。
const XU_STATUS_H: Int32 = 30

// ---------------- 播放引擎 -------------

// 播放引擎：后台线程不断读取 ffmpeg 的 rawvideo，只保留最新一帧。
class XuPlayer {
    // 解码进程。
    var proc: ?XuProc = None
    // 音频进程（ffplay），没有 ffplay 或没有音轨时为 None。
    var audio: ?XuProc = None
    // 保护 latest/seq/frames 的互斥量。
    var lock: Mutex = Mutex()
    // 最新一帧的网格数据（cols*rows*3）。
    var latest: Array<UInt8> = Array<UInt8>(0, repeat: 0u8)
    // 帧序号，界面靠它判断有没有新帧。
    var seq: Int64 = 0
    // 已解码帧数。
    var frames: Int64 = 0
    // 停止标志。
    var stopFlag: AtomicBool = AtomicBool(false)
    // 解码参数。
    var path: String = ""
    // 列数。
    var cols: Int64 = 0
    // 行数。
    var rows: Int64 = 0
    // 帧率。
    var fps: Int64 = 24
    // 起始偏移（秒）。
    var startOffset: Float64 = 0.0
    // 是否正在运行。
    var running: Bool = false
}

// 播放线程主体：读满一帧就覆盖 latest。
func xuPlayerLoop(p: XuPlayer): Unit {
    // 一帧字节数。
    let frameBytes = p.cols * p.rows * 3
    // 取解码进程。
    let maybe = p.proc
    // 没进程直接退出。
    if (maybe.isNone()) {
        return
    }
    // 取对象。
    let proc = maybe.getOrThrow()
    // 缓冲。
    let buf = Array<UInt8>(frameBytes, repeat: 0u8)
    // 循环读。
    while (!p.stopFlag.load()) {
        // 已读字节。
        var got: Int64 = 0
        // 读满一帧。
        while (got < frameBytes) {
            // 读剩余部分。
            let n = proc.readRange(buf, got, frameBytes - got)
            // EOF/被杀。
            if (n <= 0) {
                got = -1
                break
            }
            // 累加。
            got = got + n
        }
        // 结束条件。
        if (got < 0) {
            break
        }
        // 拷贝一份放进共享区（必须 copy，否则下一帧会覆盖）。
        let copy = Array<UInt8>(frameBytes, repeat: 0u8)
        for (i in 0..frameBytes) {
            copy[i] = buf[i]
        }
        // 加锁更新。
        synchronized(p.lock) {
            p.latest = copy
            p.seq = p.seq + 1
            p.frames = p.frames + 1
        }
    }
    // 标记结束。
    p.running = false
}

// 取最新帧（序号, 数据）；没有帧时序号为 0。
func xuPlayerLatest(p: XuPlayer): (Int64, Array<UInt8>) {
    // 加锁读。
    synchronized(p.lock) {
        // 返回序号与数据。
        (p.seq, p.latest)
    }
}

// ---------------- 应用状态 -------------

// 全局 UI 状态：窗口句柄、控件矩形、当前媒资、参数等。
class XuApp {
    // 主窗口句柄。
    var hwnd: CPointer<Unit> = CPointer<Unit>()
    // 实例句柄。
    var hInstance: CPointer<Unit> = CPointer<Unit>()
    // 字体：标题、正文、小字、粗体。
    var fontTitle: CPointer<Unit> = CPointer<Unit>()
    // 正文字体。
    var fontUI: CPointer<Unit> = CPointer<Unit>()
    // 小号字体。
    var fontSmall: CPointer<Unit> = CPointer<Unit>()
    // 粗体（按钮）。
    var fontBold: CPointer<Unit> = CPointer<Unit>()
    // 画布 DIB 的 DC。
    var dibDc: CPointer<Unit> = CPointer<Unit>()
    // 画布 DIB 的位图句柄。
    var dibBmp: CPointer<Unit> = CPointer<Unit>()
    // DIB 旧位图（恢复用）。
    var dibOld: CPointer<Unit> = CPointer<Unit>()
    // DIB 像素指针。
    var dibBits: CPointer<UInt8> = CPointer<UInt8>()
    // DIB 宽高。
    var dibW: Int64 = 0
    // DIB 高。
    var dibH: Int64 = 0
    // 当前字符画（RGB24）。
    var art: Array<UInt8> = Array<UInt8>(0, repeat: 0u8)
    // 字符画宽。
    var artW: Int64 = 0
    // 字符画高。
    var artH: Int64 = 0
    // 当前媒体路径。
    var srcPath: String = ""
    // 是否是视频（否则是图片）。
    var srcIsVideo: Bool = false
    // 媒体信息。
    var info: XuMediaInfo = XuMediaInfo()
    // 列数（10~800）。
    var columns: Int64 = 300
    // 帧率（1~60）。
    var fps: Int64 = 24
    // 音量（0~100）。
    var volume: Int64 = 50
    // 背景填充开关。
    var fill: Bool = true
    // 控制面板是否可见。
    var panel: Bool = true
    // 状态栏左侧提示。
    var status: String = "拖入视频或图片，或点击“打开视频”"
    // 左下角提示（导出中等）。
    var hint: String = ""
    // 画面行数。
    var rows: Int64 = 0
    // 播放引擎。
    var player: XuPlayer = XuPlayer()
    // 播放状态。
    var playing: Bool = false
    // 暂停位置（秒）。
    var position: Float64 = 0.0
    // 最近绘制的帧序号。
    var lastSeq: Int64 = 0
    // 鼠标悬停的按钮（-1 表示无）。
    var hover: Int64 = -1
    // 正在拖动的滑块（-1 表示无）。
    var drag: Int64 = -1
    // 布局矩形缓存：按钮。
    var btnRects: Array<XuRect> = Array<XuRect>(XU_BTN_COUNT, repeat: XuRect())
    // 滑块矩形。
    var sliderRects: Array<XuRect> = Array<XuRect>(3, repeat: XuRect())
    // 复选框矩形。
    var checkRect: XuRect = XuRect()
    // 画布矩形。
    var canvasRect: XuRect = XuRect()
    // 控制面板矩形。
    var panelRect: XuRect = XuRect()
    // 状态栏矩形。
    var statusRect: XuRect = XuRect()
    // 导出控制（非导出时为 None）。
    var exportCtl: ?XuExportControl = None
    // 是否正在导出。
    var exporting: Bool = false
    // 导出进度百分比（0~100）。
    var exportPercent: AtomicInt64 = AtomicInt64(0)
    // 导出状态文字（加锁读写）。
    var exportText: String = ""
    // 导出文字锁。
    var exportLock: Mutex = Mutex()
    // 导出结果提示。
    var exportResult: String = ""
    // 首帧是否已经渲染过（决定空状态提示）。
    var hasArt: Bool = false
}

// 全局唯一应用对象（@C 窗口过程只能访问全局量，不能捕获闭包）。
let xuApp: XuApp = XuApp()

// RGB 组装成 COLORREF。
func xuColor(r: UInt32, g: UInt32, b: UInt32): UInt32 {
    // Windows 的 COLORREF 是 0x00BBGGRR。
    (b << 16) | (g << 8) | r
}

// 创建字体：negative height 表示字符高度。
func xuMakeFont(height: Int32, bold: Bool): CPointer<Unit> {
    // 字体名转宽字符。
    let face = xuWide(XU_FONT_FACE)
    // 创建字体（charset 0=ANSI，用微软雅黑本身支持中文）。
    let f = unsafe {
        CreateFontW(-height, 0, 0, 0, if (bold) { 700 } else { 400 }, 0u32, 0u32, 0u32, 0u32,
                    0u32, 0u32, 5u32, 0u32, face)
    }
    // 释放字体名内存。
    xuFreeWide(face)
    // 返回句柄。
    f
}

// 重建画布 DIB（尺寸变化时调用）。
func xuEnsureDib(a: XuApp, w: Int64, h: Int64): Unit {
    // 尺寸没变就直接返回。
    if (w == a.dibW && h == a.dibH && !a.dibBmp.isNull()) {
        return
    }
    // 释放旧资源。
    if (!a.dibBmp.isNull()) {
        unsafe {
            SelectObject(a.dibDc, a.dibOld)
            DeleteObject(a.dibBmp)
            DeleteDC(a.dibDc)
        }
        a.dibBmp = CPointer<Unit>()
        a.dibDc = CPointer<Unit>()
    }
    // 创建内存 DC。
    a.dibDc = unsafe { CreateCompatibleDC(CPointer<Unit>()) }
    // 位图信息头。
    var bi = XuBitmapInfoHeader()
    // 结构体大小 40。
    bi.biSize = 40u32
    // 宽。
    bi.biWidth = Int32(w)
    // 高度取负值表示“自上而下”的像素排列，和我们的渲染顺序一致。
    bi.biHeight = -Int32(h)
    // 平面数固定 1。
    bi.biPlanes = 1u16
    // 32 位 BGRA。
    bi.biBitCount = 32u16
    // 不压缩。
    bi.biCompression = XU_BI_RGB
    // 像素字节数。
    bi.biSizeImage = UInt32(w * h * 4)
    // 放堆上调用。
    let pbi = unsafe { LibC.malloc<XuBitmapInfoHeader>(count: 1) }
    // 写值。
    unsafe { pbi.write(bi) }
    // 像素指针输出。
    let pbits = unsafe { LibC.malloc<CPointer<UInt8>>(count: 1) }
    // 创建 DIB。
    a.dibBmp = unsafe {
        CreateDIBSection(a.dibDc, pbi, XU_DIB_RGB_COLORS, pbits, CPointer<Unit>(), 0u32)
    }
    // 读像素指针。
    a.dibBits = unsafe { pbits.read() }
    // 选进 DC。
    a.dibOld = unsafe { SelectObject(a.dibDc, a.dibBmp) }
    // 释放临时内存。
    unsafe {
        LibC.free(pbi)
        LibC.free(pbits)
    }
    // 记录尺寸。
    a.dibW = w
    a.dibH = h
}

// 把当前字符画上传到 DIB。
func xuUploadArt(a: XuApp): Unit {
    // 没有内容直接返回。
    if (a.artW <= 0 || a.artH <= 0 || a.art.size == 0) {
        return
    }
    // 确保 DIB 尺寸正确。
    xuEnsureDib(a, a.artW, a.artH)
    // RGB → BGRA。
    let bgra = xuRgbToBgra(a.art, a.artW, a.artH)
    // 固定数组并整块拷贝。
    let handle = unsafe { acquireArrayRawData(bgra) }
    unsafe {
        memcpy(a.dibBits, handle.pointer, UIntNative(bgra.size))
        releaseArrayRawData(handle)
    }
}

// 重新渲染当前网格（列数/填充变化时用）。
func xuRerender(a: XuApp, grid: Array<UInt8>): Unit {
    // 行数。
    let rows = a.rows
    // 参数非法直接返回。
    if (a.columns <= 0 || rows <= 0 || grid.size == 0) {
        return
    }
    // 渲染。
    a.art = xuRenderGrid(grid, a.columns, rows, a.fill)
    // 尺寸。
    a.artW = a.columns * XU_CELL_W
    a.artH = rows * XU_CELL_H
    // 上传。
    xuUploadArt(a)
    // 标记有内容。
    a.hasArt = true
}

// ---------------- 布局 -------------

// 计算界面布局：画布、面板、按钮、滑块。
func xuLayout(a: XuApp, w: Int32, h: Int32): Unit {
    // 状态栏在底部。
    a.statusRect = xuRect(0, h - XU_STATUS_H, w, h)
    // 面板宽度：窗口太窄时不显示面板。
    let showPanel = a.panel && w > 900
    // 面板矩形。
    a.panelRect = if (showPanel) { xuRect(w - XU_PANEL_W, 0, w, h - XU_STATUS_H) } else {
        xuRect(w, 0, w, h - XU_STATUS_H)
    }
    // 画布区域。
    a.canvasRect = xuRect(0, 0, if (showPanel) { w - XU_PANEL_W } else { w }, h - XU_STATUS_H)
    // 面板内边距。
    let left = w - XU_PANEL_W + 18
    // 面板可用宽度。
    let right = w - 18
    // 两列按钮宽度（中间留 10 像素）。
    let bw = (right - left - 10) / 2
    // 按钮高度。
    let bh: Int32 = 38
    // 第一行按钮：打开视频 / 播放暂停。
    a.btnRects[XU_BTN_OPEN] = xuRect(left, 52, left + bw, 52 + bh)
    a.btnRects[XU_BTN_PLAY] = xuRect(right - bw, 52, right, 52 + bh)
    // 第二行：停止 / 保存 PNG。
    a.btnRects[XU_BTN_STOP] = xuRect(left, 96, left + bw, 96 + bh)
    a.btnRects[XU_BTN_SAVE] = xuRect(right - bw, 96, right, 96 + bh)
    // 第三行：导出视频 / 导出 TXT。
    a.btnRects[XU_BTN_EXPORT] = xuRect(left, 140, left + bw, 140 + bh)
    a.btnRects[XU_BTN_TXT] = xuRect(right - bw, 140, right, 140 + bh)
    // 三个滑块的位置（y 与绘制顺序对应）。
    a.sliderRects[XU_SLIDER_COLS] = xuRect(left, 232, right, 244)
    a.sliderRects[XU_SLIDER_FPS] = xuRect(left, 300, right, 312)
    a.sliderRects[XU_SLIDER_VOL] = xuRect(left, 368, right, 380)
    // 复选框（背景填充）。
    a.checkRect = xuRect(left, 412, right, 442)
}

// 滑块 0~1 比例按值换算。
func xuSliderRatio(id: Int64, a: XuApp): Float64 {
    // 列数：10~800。
    if (id == XU_SLIDER_COLS) {
        return Float64(a.columns - XU_MIN_COLUMNS) / Float64(XU_MAX_COLUMNS - XU_MIN_COLUMNS)
    }
    // 帧率：1~60。
    if (id == XU_SLIDER_FPS) {
        return Float64(a.fps - 1) / 59.0
    }
    // 音量：0~100。
    Float64(a.volume) / 100.0
}

// 把鼠标 x 坐标换算成滑块值。
func xuSliderApply(id: Int64, a: XuApp, x: Int32): Unit {
    // 取轨道矩形。
    let r = a.sliderRects[id]
    // 有效宽度。
    let span = r.right - r.left
    // 比例裁剪到 0~1。
    var t = Float64(x - r.left) / Float64(if (span > 0) { span } else { Int32(1) })
    // 下界。
    if (t < 0.0) {
        t = 0.0
    }
    // 上界。
    if (t > 1.0) {
        t = 1.0
    }
    // 列数。
    if (id == XU_SLIDER_COLS) {
        // 直接换算出列数并夹范围。
        var v = Int64(Float64(XU_MIN_COLUMNS) + t * Float64(XU_MAX_COLUMNS - XU_MIN_COLUMNS) + 0.5)
        // 至少 10。
        if (v < XU_MIN_COLUMNS) {
            v = XU_MIN_COLUMNS
        }
        // 最多 800。
        if (v > XU_MAX_COLUMNS) {
            v = XU_MAX_COLUMNS
        }
        // 值变化才需要重开解码器。
        if (v != a.columns) {
            a.columns = v
            // 更新状态提示。
            a.status = "列数 " + v.toString()
        }
    } else if (id == XU_SLIDER_FPS) {
        // 帧率 1~60。
        var v = Int64(1.0 + t * 59.0 + 0.5)
        // 夹范围。
        if (v < 1) {
            v = 1
        }
        // 上限。
        if (v > 60) {
            v = 60
        }
        // 赋值。
        a.fps = v
        // 提示。
        a.status = "帧率 " + v.toString() + " fps"
    } else {
        // 音量 0~100。
        var v = Int64(t * 100.0 + 0.5)
        // 夹范围。
        if (v < 0) {
            v = 0
        }
        // 上限。
        if (v > 100) {
            v = 100
        }
        // 赋值。
        a.volume = v
        // 提示。
        a.status = "音量 " + v.toString()
    }
}

// ---------------- 播放控制 -------------

// 停止播放（释放解码与音频进程）。
func xuStopPlayback(a: XuApp): Unit {
    // 置停止标志。
    a.player.stopFlag.store(true)
    // 取解码进程。
    if (a.player.proc.isSome()) {
        // 终止。
        a.player.proc.getOrThrow().terminate()
    }
    // 清空。
    a.player.proc = None
    // 取音频进程。
    if (a.player.audio.isSome()) {
        // 终止。
        a.player.audio.getOrThrow().terminate()
    }
    // 清空。
    a.player.audio = None
    // 状态复位。
    a.playing = false
}

// 从指定位置开始播放。
func xuStartPlayback(a: XuApp, from: Float64): Unit {
    // 先停掉旧的。
    xuStopPlayback(a)
    // 没有视频、不是视频文件、或者信息无效时不能播放。
    if (a.srcPath.size == 0 || !a.srcIsVideo || a.info.width <= 0) {
        a.status = "请先打开视频文件"
        return
    }
    // 找 ffmpeg。
    let ffmpeg = xuFindFfmpeg()
    // 缺失提示。
    if (ffmpeg.size == 0) {
        a.status = "未找到 ffmpeg，无法播放"
        return
    }
    // 计算行数。
    let rows = xuRowCount(a.info.width, a.info.height, a.columns)
    // 行数无效。
    if (rows <= 0) {
        return
    }
    // 记录行数。
    a.rows = rows
    // 解码参数：-ss 放在 -i 前是快速定位，-re 保证按原始速度读。
    let args = ["-hide_banner", "-v", "error", "-nostdin", "-ss", xuFormatFloat(from, 3),
                "-re", "-i", a.srcPath, "-map", "0:v:0", "-an",
                "-vf", "scale=" + a.columns.toString() + ":" + rows.toString() +
                ":flags=bilinear,fps=" + a.fps.toString(),
                "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]
    // 启动解码进程（stderr 丢弃）。
    let maybe = xuProcStart(ffmpeg, args, false, true, "")
    // 启动失败。
    if (maybe.isNone()) {
        a.status = "启动解码器失败"
        return
    }
    // 取对象。
    let proc = maybe.getOrThrow()
    // 重置播放器状态。
    a.player.stopFlag.store(false)
    // 路径。
    a.player.path = a.srcPath
    // 列数。
    a.player.cols = a.columns
    // 行数。
    a.player.rows = rows
    // 帧率。
    a.player.fps = a.fps
    // 起始偏移。
    a.player.startOffset = from
    // 帧计数清零。
    a.player.frames = 0
    // 序号清零。
    a.player.seq = 0
    // 保存进程。
    a.player.proc = Some(proc)
    // 标记运行中。
    a.player.running = true
    // 有音轨时用 ffplay 播原声（独立进程，音画不同步也无所谓，字符画是主体）。
    if (a.info.hasAudio) {
        // 找 ffplay。
        let ffplay = xuFindFfplay(ffmpeg)
        // 找到才播。
        if (ffplay.size > 0) {
            // 音量参数 0~100。
            let aargs = ["-nodisp", "-autoexit", "-loglevel", "error", "-ss",
                         xuFormatFloat(from, 3), "-volume", a.volume.toString(), a.srcPath]
            // 启动。
            a.player.audio = xuProcStart(ffplay, aargs, false, false, "")
        }
    }
    // 后台线程读帧。
    spawn {
        xuPlayerLoop(a.player)
    }
    // 状态。
    a.playing = true
    // 记录起点。
    a.position = from
    // 状态栏。
    a.status = "正在播放：" + xuPathFileName(a.srcPath)
}

// ---------------- 打开媒体 -------------

// 打开一个媒体路径（视频或图片）。
func xuOpenPath(a: XuApp, path: String): Unit {
    // 空路径忽略。
    if (path.size == 0) {
        return
    }
    // 先停止播放。
    xuStopPlayback(a)
    // 探测。
    let info = xuProbeMedia(path)
    // 探测失败提示。
    if (info.width <= 0 || info.height <= 0) {
        a.status = "无法打开：" + xuPathFileName(path) + "（" + info.error + "）"
        xuMsgBox(a.hwnd, "无法打开该文件：\n" + path + "\n\n" + info.error, "徐某 ASCII", XU_MB_OK | XU_MB_ICONERROR)
        return
    }
    // 保存信息。
    a.info = info
    // 保存路径。
    a.srcPath = path
    // 判断类型。
    a.srcIsVideo = xuIsVideoExt(path)
    // 计算行数。
    a.rows = xuRowCount(info.width, info.height, a.columns)
    // 图片：直接解码一帧并渲染。
    if (!a.srcIsVideo) {
        // 找 ffmpeg。
        let ffmpeg = xuFindFfmpeg()
        // 缺失提示。
        if (ffmpeg.size == 0) {
            a.status = "未找到 ffmpeg，无法解码图片"
            return
        }
        // 解码。
        let grid = xuDecodeGrid(ffmpeg, path, a.columns, a.rows)
        // 失败提示。
        if (grid.size == 0) {
            a.status = "图片解码失败"
            return
        }
        // 渲染。
        xuRerender(a, grid)
        // 重绘。
        xuInvalidate(a)
        // 状态栏。
        a.status = "图片：" + xuPathFileName(path)
        // 结束。
        return
    }
    // 视频：从 0 开始播放。
    a.position = 0.0
    // 先解码一帧作为封面（避免黑屏等待）。
    let ffmpeg = xuFindFfmpeg()
    // 有 ffmpeg 才解码。
    if (ffmpeg.size > 0) {
        // 解码首帧。
        let grid = xuDecodeGrid(ffmpeg, path, a.columns, a.rows)
        // 成功就渲染。
        if (grid.size > 0) {
            xuRerender(a, grid)
        }
    }
    // 开始播放。
    xuStartPlayback(a, 0.0)
    // 重绘。
    xuInvalidate(a)
}

// 重绘整个窗口。
func xuInvalidate(a: XuApp): Unit {
    // 空句柄忽略。
    if (!a.hwnd.isNull()) {
        unsafe { InvalidateRect(a.hwnd, CPointer<XuRect>(), 0) }
    }
}

// 弹出消息框。
func xuMsgBox(hwnd: CPointer<Unit>, text: String, caption: String, utype: UInt32): Int32 {
    // 正文/标题转宽字符。
    let w1 = xuWide(text)
    // 标题。
    let w2 = xuWide(caption)
    // 调用。
    let r = unsafe { MessageBoxW(hwnd, w1, w2, utype) }
    // 释放。
    xuFreeWide(w1)
    // 释放。
    xuFreeWide(w2)
    // 返回用户选择。
    r
}

// ---------------- 绘制 -------------

// 画一个按钮。
func xuDrawButton(a: XuApp, hdc: CPointer<Unit>, id: Int64, text: String): Unit {
    // 矩形。
    let r = a.btnRects[id]
    // 背景色：悬停时更亮。
    let bg = if (a.hover == id) { XU_C_BTN_HOT } else { XU_C_BTN }
    // 填充。
    xuFillColor(hdc, r, bg)
    // 边框。
    xuFrameColor(hdc, r, XU_C_BORDER)
    // 文字居中。
    xuDrawText(hdc, a.fontBold, text, r, XU_C_TEXT, XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
}

// 画一个滑块（轨道 + 已选部分 + 滑块头）。
func xuDrawSlider(a: XuApp, hdc: CPointer<Unit>, id: Int64, label: String, value: String): Unit {
    // 轨道矩形。
    let r = a.sliderRects[id]
    // 标签文字区域。
    let lr = xuRect(r.left, r.top - 30, r.right, r.top - 8)
    // 标签。
    xuDrawText(hdc, a.fontUI, label, lr, XU_C_SUB, XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 数值右对齐。
    xuDrawText(hdc, a.fontUI, value, lr, XU_C_TEXT, XU_DT_RIGHT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 轨道背景（高度 6，垂直居中）。
    let track = xuRect(r.left, r.top, r.right, r.top + 6)
    xuFillColor(hdc, track, XU_C_BTN)
    // 已选比例。
    let t = xuSliderRatio(id, a)
    // 已选宽度。
    let fillW = Int32(Float64(r.right - r.left) * t)
    // 已选部分。
    xuFillColor(hdc, xuRect(r.left, r.top, r.left + fillW, r.top + 6), XU_C_ACCENT)
    // 滑块头（12×12 圆角方块，用两个矩形近似）。
    let hx = r.left + fillW
    // 头矩形。
    xuFillColor(hdc, xuRect(hx - 6, r.top - 3, hx + 6, r.top + 9), XU_C_TEXT)
}

// 绘制整个界面。
func xuPaint(a: XuApp): Unit {
    // 开始绘制。
    let ps = unsafe { LibC.malloc<XuPaintStruct>(count: 1) }
    // 初始化。
    unsafe { ps.write(XuPaintStruct()) }
    // 取 DC。
    let hdc = unsafe { BeginPaint(a.hwnd, ps) }
    // 取客户区尺寸。
    let rc = unsafe { LibC.malloc<XuRect>(count: 1) }
    // 初始化。
    unsafe { rc.write(XuRect()) }
    // 查询。
    unsafe { GetClientRect(a.hwnd, rc) }
    // 读回。
    let cr = unsafe { rc.read() }
    // 释放。
    unsafe { LibC.free(rc) }
    // 重新布局。
    xuLayout(a, cr.right, cr.bottom)
    // 背景填充。
    xuFillColor(hdc, xuRect(0, 0, cr.right, cr.bottom), XU_C_BG)
    // 画布区域刷黑。
    xuFillColor(hdc, a.canvasRect, XU_C_BLACK)
    // 有字符画就等比贴图。
    if (a.hasArt && a.artW > 0 && a.artH > 0) {
        // 画布宽高。
        let cw = a.canvasRect.right - a.canvasRect.left
        // 高。
        let ch = a.canvasRect.bottom - a.canvasRect.top
        // 等比缩放系数（取较小者，保证完整显示）。
        let sw = Float64(cw) / Float64(a.artW)
        // 高方向系数。
        let sh = Float64(ch) / Float64(a.artH)
        // 取较小值。
        let s = if (sw < sh) { sw } else { sh }
        // 目标宽。
        let dw = Int32(Float64(a.artW) * s)
        // 目标高。
        let dh = Int32(Float64(a.artH) * s)
        // 居中偏移。
        let dx = a.canvasRect.left + (cw - dw) / 2
        // 垂直居中。
        let dy = a.canvasRect.top + (ch - dh) / 2
        // 贴图（带缩放）。
        unsafe {
            StretchBlt(hdc, dx, dy, dw, dh, a.dibDc, 0, 0, Int32(a.artW), Int32(a.artH), XU_SRCCOPY)
        }
    } else {
        // 空状态提示。
        let tip = xuRect(a.canvasRect.left, a.canvasRect.top, a.canvasRect.right, a.canvasRect.bottom)
        xuDrawText(hdc, a.fontTitle, "拖入视频或图片开始", tip, XU_C_SUB,
                   XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
        // 第二行提示。
        let tip2 = xuRect(a.canvasRect.left, a.canvasRect.top + 44, a.canvasRect.right,
                          a.canvasRect.bottom + 44)
        xuDrawText(hdc, a.fontSmall, "支持 mp4 / mkv / avi / mov / png / jpg / bmp 等", tip2,
                   XU_C_BTN_HOT, XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
    }
    // 面板可见时绘制控件。
    if (a.panelRect.right > a.panelRect.left) {
        // 面板背景。
        xuFillColor(hdc, a.panelRect, XU_C_PANEL)
        // 标题。
        let tr = xuRect(a.panelRect.left + 18, 12, a.panelRect.right - 18, 44)
        xuDrawText(hdc, a.fontTitle, "控制面板", tr, XU_C_TEXT, XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
        // 六个按钮。
        xuDrawButton(a, hdc, XU_BTN_OPEN, "打开视频")
        // 播放按钮文字随状态变化。
        xuDrawButton(a, hdc, XU_BTN_PLAY, if (a.playing) { "暂停" } else { "播放" })
        // 停止。
        xuDrawButton(a, hdc, XU_BTN_STOP, "停止")
        // 保存 PNG。
        xuDrawButton(a, hdc, XU_BTN_SAVE, "保存 PNG")
        // 导出视频。
        xuDrawButton(a, hdc, XU_BTN_EXPORT, "导出视频")
        // 导出 TXT。
        xuDrawButton(a, hdc, XU_BTN_TXT, "导出 TXT")
        // 三个滑块。
        xuDrawSlider(a, hdc, XU_SLIDER_COLS, "字符列数", a.columns.toString())
        // 帧率。
        xuDrawSlider(a, hdc, XU_SLIDER_FPS, "播放帧率", a.fps.toString() + " fps")
        // 音量。
        xuDrawSlider(a, hdc, XU_SLIDER_VOL, "音量", a.volume.toString())
        // 复选框：背景颜色填充。
        let box = xuRect(a.checkRect.left, a.checkRect.top + 6, a.checkRect.left + 18,
                         a.checkRect.top + 24)
        // 底框。
        xuFillColor(hdc, box, if (a.fill) { XU_C_ACCENT } else { XU_C_BTN })
        // 边框。
        xuFrameColor(hdc, box, XU_C_BORDER)
        // 勾选时画一个勾（两条短线用矩形近似不好看，这里用文字字符代替）。
        if (a.fill) {
            xuDrawText(hdc, a.fontBold, "√", box, XU_C_TEXT,
                       XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
        }
        // 文字。
        xuDrawText(hdc, a.fontUI, "背景颜色填充", xuRect(box.right + 10, a.checkRect.top,
                                                      a.checkRect.right, a.checkRect.bottom),
                   XU_C_TEXT, XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
        // 版本说明（多行）。
        let ver = xuRect(a.panelRect.left + 18, 452, a.panelRect.right - 18, 640)
        xuDrawText(hdc, a.fontSmall,
                   "导出视频时自动尝试 NVENC / QSV / AMF 显卡加速，\n" +
                   "不可用会回退 libx264 / libx265。\n" +
                   "长视频导出带帧数与时长双重校验，\n" +
                   "残缺文件不会提示“已完成”，\n" +
                   "同名导出自动追加 _1，绝不覆盖。",
                   ver, XU_C_SUB, XU_DT_LEFT | XU_DT_WORDBREAK)
        // 署名。
        let sign = xuRect(a.panelRect.left + 18, 648, a.panelRect.right - 18, 680)
        xuDrawText(hdc, a.fontSmall, "作者：徐某", sign, XU_C_BTN_HOT,
                   XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    }
    // 状态栏。
    xuFillColor(hdc, a.statusRect, XU_C_STATUS)
    // 左：操作提示。
    let left = xuRect(12, a.statusRect.top, a.statusRect.right - 460, a.statusRect.bottom)
    xuDrawText(hdc, a.fontSmall, a.status, left, XU_C_TEXT,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE | XU_DT_END_ELLIPSIS)
    // 右：尺寸信息 + 署名。
    let right = xuRect(a.statusRect.right - 460, a.statusRect.top, a.statusRect.right - 12,
                       a.statusRect.bottom)
    // 组装信息文本。
    let dims = if (a.hasArt) {
        a.columns.toString() + "×" + a.rows.toString() + " · 字符 4×8 px · 输出 " +
        a.artW.toString() + "×" + a.artH.toString() + " · 徐某"
    } else {
        "徐某 ASCII 视频渲染器 · 仓颉版"
    }
    // 绘制。
    xuDrawText(hdc, a.fontSmall, dims, right, XU_C_SUB,
               XU_DT_RIGHT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 结束绘制。
    unsafe { EndPaint(a.hwnd, ps) }
    // 释放。
    unsafe { LibC.free(ps) }
}

// 键盘/菜单动作分发。
func xuCommand(a: XuApp, id: Int64): Unit {
    // 打开。
    if (id == XU_CMD_OPEN || id == XU_BTN_OPEN) {
        // 弹选择框。
        let p = xuPickOpenFile(a.hwnd)
        // 选择后打开。
        if (p.size > 0) {
            xuOpenPath(a, p)
        }
        return
    }
    // 播放/暂停。
    if (id == XU_CMD_PLAY || id == XU_BTN_PLAY) {
        // 正在播放：暂停（保存位置）。
        if (a.playing) {
            // 当前位置 = 起点 + 已播帧/帧率。
            // 计算时间。
            a.position = a.player.startOffset + Float64(a.player.frames) / Float64(a.fps)
            // 停止。
            xuStopPlayback(a)
            // 状态。
            a.status = "已暂停"
        } else {
            // 播放（从暂停位置继续）。
            xuStartPlayback(a, a.position)
        }
        // 重绘。
        xuInvalidate(a)
        return
    }
    // 停止。
    if (id == XU_CMD_STOP || id == XU_BTN_STOP) {
        // 停止并回到开头。
        xuStopPlayback(a)
        // 位置归零。
        a.position = 0.0
        // 状态。
        a.status = "已停止"
        // 重绘。
        xuInvalidate(a)
        return
    }
    // 保存当前字符画。
    if (id == XU_CMD_SAVE || id == XU_BTN_SAVE) {
        // 没有内容提示。
        if (!a.hasArt) {
            xuMsgBox(a.hwnd, "还没有可以保存的字符画，请先打开视频或图片。", "徐某 ASCII",
                     XU_MB_OK | XU_MB_ICONINFORMATION)
            return
        }
        // 默认文件名。
        let base = if (a.srcPath.size > 0) { xuPathStem(a.srcPath) } else { "xu-ascii" }
        // 弹保存框。
        let p = xuPickSaveFile(a.hwnd, "保存当前字符画", base + ".png",
                               "PNG 图片\0*.png\0JPEG 图片\0*.jpg\0")
        // 取消。
        if (p.size == 0) {
            return
        }
        // 扩展名是 jpg/jpeg 时交给 ffmpeg 编码。
        let ext = xuPathExt(p)
        // 结果标记。
        var ok = false
        // PNG：自己写。
        if (ext == ".jpg" || ext == ".jpeg") {
            ok = xuSaveJpeg(xuFindFfmpeg(), p, a.artW, a.artH, a.art)
        } else {
            ok = xuSavePng(p, a.artW, a.artH, a.art)
        }
        // 结果提示。
        if (ok) {
            a.status = "已保存：" + p
        } else {
            a.status = "保存失败：" + p
            xuMsgBox(a.hwnd, "保存失败：\n" + p, "徐某 ASCII", XU_MB_OK | XU_MB_ICONERROR)
        }
        // 重绘状态栏。
        xuInvalidate(a)
        return
    }
    // 导出 TXT。
    if (id == XU_CMD_TXT || id == XU_BTN_TXT) {
        // 需要先有字符画。
        if (!a.hasArt) {
            xuMsgBox(a.hwnd, "还没有可以导出的字符画，请先打开视频或图片。", "徐某 ASCII",
                     XU_MB_OK | XU_MB_ICONINFORMATION)
            return
        }
        // 默认文件名。
        let base = if (a.srcPath.size > 0) { xuPathStem(a.srcPath) } else { "xu-ascii" }
        // 弹保存框。
        let p = xuPickSaveFile(a.hwnd, "导出 TXT 字符画", base + ".txt", "文本文件\0*.txt\0")
        // 取消。
        if (p.size == 0) {
            return
        }
        // 生成文本：把当前 art 反推成字符（重新查表，不依赖网格缓存）。
        let text = xuTextFromArt(a.art, a.artW, a.artH, a.columns, a.rows)
        // 写入。
        try {
            File.writeTo(p, text.toArray())
            a.status = "已导出：" + p
        } catch (e: Exception) {
            a.status = "导出 TXT 失败：" + p
        }
        // 重绘。
        xuInvalidate(a)
        return
    }
    // 导出视频。
    if (id == XU_CMD_EXPORT || id == XU_BTN_EXPORT) {
        // 只有视频能导出（与原版一致）。
        if (a.srcPath.size == 0 || !a.srcIsVideo) {
            xuMsgBox(a.hwnd, "请先打开一个视频文件，再导出字符视频。", "徐某 ASCII",
                     XU_MB_OK | XU_MB_ICONINFORMATION)
            return
        }
        // 打开导出对话框。
        xuShowExportDialog(a.hwnd)
        // 返回后刷新界面。
        xuInvalidate(a)
        return
    }
    // 面板显隐。
    if (id == XU_CMD_PANEL) {
        a.panel = !a.panel
        // 重绘。
        xuInvalidate(a)
        return
    }
    // 关于。
    if (id == XU_CMD_ABOUT) {
        xuMsgBox(a.hwnd, xuStyleName() + "\n\n" + xuStyleDetail() + "\n\n作者：徐某\n构建：仓颉 SDK 1.2.1（cjnative, x86_64-w64-mingw32）",
                 "关于", XU_MB_OK | XU_MB_ICONINFORMATION)
        return
    }
    // 退出。
    if (id == XU_CMD_QUIT) {
        unsafe { DestroyWindow(a.hwnd) }
        return
    }
}

// 把渲染后的位图反推成文本字符画：按 4×8 取格心像素亮度查表。
func xuTextFromArt(art: Array<UInt8>, w: Int64, h: Int64, cols: Int64, rows: Int64): String {
    // 参数校验。
    if (w <= 0 || h <= 0 || cols <= 0 || rows <= 0 || art.size != w * h * 3) {
        return ""
    }
    // 每个字符格的输出宽高。
    let cw = w / cols
    // 格高。
    let chh = h / rows
    // 输出缓冲。
    let out = Array<UInt8>((cols + 1) * rows, repeat: 10u8)
    // 字符表。
    let order = xuAtlas.order.toArray()
    // 逐行。
    for (y in 0..rows) {
        // 逐列。
        for (x in 0..cols) {
            // 取格心像素（字符笔画最粗的地方）。
            let px = x * cw + cw / 2
            // 格心 y。
            let py = y * chh + chh / 2
            // 源下标。
            let si = (py * w + px) * 3
            // 亮度。
            var li = Int64(xuLuma(Int64(art[si]), Int64(art[si + 1]), Int64(art[si + 2])) * 255.0 + 0.5)
            // 裁剪。
            if (li < 0) {
                li = 0
            }
            // 裁剪。
            if (li > 255) {
                li = 255
            }
            // 查表写字符。
            out[y * (cols + 1) + x] = order[Int64(xuAtlas.lookup[li])]
        }
        // 换行。
        out[y * (cols + 1) + cols] = 10u8
    }
    // 转字符串。
    String.fromUtf8(out)
}

// ---------------- 窗口过程 -------------

// 主窗口过程：所有消息的处理入口。
@C
func xuMainProc(hwnd: CPointer<Unit>, msg: UInt32, wParam: UIntNative, lParam: IntNative): IntNative {
    // 应用对象。
    let a = xuApp
    // 创建窗口。
    if (msg == 0x0001) {
        // 保存句柄。
        a.hwnd = hwnd
        // 实例句柄。
        a.hInstance = unsafe { GetModuleHandleW(CPointer<UInt16>()) }
        // 创建字体。
        a.fontTitle = xuMakeFont(22, true)
        // 正文。
        a.fontUI = xuMakeFont(15, false)
        // 小字。
        a.fontSmall = xuMakeFont(13, false)
        // 按钮粗体。
        a.fontBold = xuMakeFont(15, true)
        // 允许拖拽文件。
        unsafe { DragAcceptFiles(hwnd, 1) }
        // 启动界面定时器（约 30ms 一帧）。
        unsafe { SetTimer(hwnd, XU_TIMER_UI, 33u32, CPointer<Unit>()) }
        // 创建完成。
        return 0
    }
    // 销毁窗口。
    if (msg == XU_WM_DESTROY) {
        // 先停止播放。
        xuStopPlayback(a)
        // 结束定时器。
        unsafe { KillTimer(hwnd, XU_TIMER_UI) }
        // 删除字体。
        unsafe {
            DeleteObject(a.fontTitle)
            DeleteObject(a.fontUI)
            DeleteObject(a.fontSmall)
            DeleteObject(a.fontBold)
        }
        // 释放 DIB。
        if (!a.dibBmp.isNull()) {
            unsafe {
                SelectObject(a.dibDc, a.dibOld)
                DeleteObject(a.dibBmp)
                DeleteDC(a.dibDc)
            }
            a.dibBmp = CPointer<Unit>()
        }
        // 退出消息循环。
        unsafe { PostQuitMessage(0) }
        // 返回。
        return 0
    }
    // 关闭：交给 DestroyWindow。
    if (msg == XU_WM_CLOSE) {
        // 销毁窗口。
        unsafe { DestroyWindow(hwnd) }
        // 返回。
        return 0
    }
    // 绘制。
    if (msg == XU_WM_PAINT) {
        // 整个界面重绘。
        xuPaint(a)
        // 返回。
        return 0
    }
    // 擦除背景：我们已经自绘，返回 1 避免闪烁。
    if (msg == XU_WM_ERASEBKGND) {
        return 1
    }
    // 尺寸变化：重绘。
    if (msg == XU_WM_SIZE) {
        // 触发重绘。
        xuInvalidate(a)
        // 返回。
        return 0
    }
    // 定时器：播放刷新。
    if (msg == XU_WM_TIMER) {
        // 播放中且有新帧。
        if (a.playing) {
            // 取序号与数据（元组用下标访问）。
            let pair = xuPlayerLatest(a.player)
            // 序号变过才重新渲染。
            if (pair[0] != a.lastSeq && pair[1].size > 0) {
                // 记录序号。
                a.lastSeq = pair[0]
                // 渲染这一帧。
                xuRerender(a, pair[1])
                // 触发重绘。
                xuInvalidate(a)
            }
        }
        // 导出中：刷新进度。
        if (a.exporting) {
            // 取状态文字（后台线程只写字符串，读一次足够）。
            let text = a.exportText
            // 更新状态栏。
            a.status = text
            // 重绘。
            xuInvalidate(a)
        }
        // 返回。
        return 0
    }
    // 鼠标移动：处理悬停与拖动。
    if (msg == XU_WM_MOUSEMOVE) {
        // 坐标（低 16 位 x，高 16 位 y，需要按有符号展开）。
        let x = xuLoWord(wParam)
        // y。
        let y = xuHiWord(wParam)
        // 正在拖动滑块。
        if (a.drag >= 0) {
            // 更新值。
            xuSliderApply(a.drag, a, x)
            // 重绘。
            xuInvalidate(a)
            // 返回。
            return 0
        }
        // 计算悬停按钮。
        var hover: Int64 = -1
        // 遍历按钮。
        for (i in 0..XU_BTN_COUNT) {
            // 命中就记录。
            if (xuHit(a.btnRects[i], x, y)) {
                hover = i
            }
        }
        // 悬停状态变化才重绘，避免无谓刷新。
        if (hover != a.hover) {
            // 更新。
            a.hover = hover
            // 重绘。
            xuInvalidate(a)
        }
        // 返回。
        return 0
    }
    // 左键按下。
    if (msg == XU_WM_LBUTTONDOWN) {
        // 坐标。
        let x = xuLoWord(wParam)
        // y。
        let y = xuHiWord(wParam)
        // 先判按钮。
        for (i in 0..XU_BTN_COUNT) {
            // 命中就执行并返回。
            if (xuHit(a.btnRects[i], x, y)) {
                // 捕获鼠标，保证抬起事件能收到。
                unsafe { SetCapture(hwnd) }
                // 执行命令。
                xuCommand(a, i)
                // 释放捕获。
                unsafe { ReleaseCapture() }
                // 返回。
                return 0
            }
        }
        // 判三个滑块。
        for (i in 0..3) {
            // 命中区域上下各放宽 12 像素，方便点击。
            let r = a.sliderRects[i]
            // 扩展矩形。
            let hitRect = xuRect(r.left - 6, r.top - 12, r.right + 6, r.top + 18)
            // 命中。
            if (xuHit(hitRect, x, y)) {
                // 记录拖动目标。
                a.drag = i
                // 捕获鼠标。
                unsafe { SetCapture(hwnd) }
                // 立刻应用一次。
                xuSliderApply(i, a, x)
                // 重绘。
                xuInvalidate(a)
                // 返回。
                return 0
            }
        }
        // 判复选框。
        if (xuHit(a.checkRect, x, y)) {
            // 切换。
            a.fill = !a.fill
            // 重绘当前帧（用最新网格再渲染一次）。
            if (a.playing) {
                // 播放中：下一帧自动应用。
                a.status = if (a.fill) { "背景填充：开" } else { "背景填充：关" }
            } else if (a.hasArt) {
                // 静止时：直接按新设置重绘（用当前位图无法反推网格，这里只改提示）。
                a.status = if (a.fill) { "背景填充：开（下一帧生效）" } else { "背景填充：关（下一帧生效）" }
            }
            // 重绘。
            xuInvalidate(a)
            // 返回。
            return 0
        }
        // 返回。
        return 0
    }
    // 左键抬起：结束拖动。
    if (msg == XU_WM_LBUTTONUP) {
        // 有拖动就结束。
        if (a.drag >= 0) {
            // 拖动结束。
            a.drag = -1
            // 释放捕获。
            unsafe { ReleaseCapture() }
            // 参数变化后需要重启解码（列数/帧率/音量）。
            if (a.playing) {
                // 记录位置。
                a.position = a.player.startOffset + Float64(a.player.frames) / Float64(a.fps)
                // 重开解码。
                xuStartPlayback(a, a.position)
            } else if (a.hasArt && a.srcPath.size > 0) {
                // 静止状态：重新解码一帧，让新列数立即生效。
                let ffmpeg = xuFindFfmpeg()
                // 重新算行数。
                a.rows = xuRowCount(a.info.width, a.info.height, a.columns)
                // 解码。
                if (ffmpeg.size > 0 && a.rows > 0) {
                    // 取一帧。
                    let grid = xuDecodeGrid(ffmpeg, a.srcPath, a.columns, a.rows)
                    // 成功就重渲染。
                    if (grid.size > 0) {
                        xuRerender(a, grid)
                    }
                }
            }
            // 重绘。
            xuInvalidate(a)
        }
        // 返回。
        return 0
    }
    // 键盘：快捷键。
    if (msg == XU_WM_KEYDOWN) {
        // 虚拟键码。
        let vk = Int32(wParam & UIntNative(0xFFFF))
        // Ctrl 是否按下（最高位为 1 表示按下）。
        let ctrl = unsafe { GetKeyState(XU_VK_CONTROL) } < 0
        // 空格：播放/暂停。
        if (vk == XU_VK_SPACE) {
            xuCommand(a, XU_CMD_PLAY)
            return 0
        }
        // Ctrl 组合键。
        if (ctrl) {
            // 打开。
            if (vk == XU_VK_O) {
                xuCommand(a, XU_CMD_OPEN)
                return 0
            }
            // 保存。
            if (vk == XU_VK_S) {
                xuCommand(a, XU_CMD_SAVE)
                return 0
            }
            // 导出视频。
            if (vk == XU_VK_E) {
                xuCommand(a, XU_CMD_EXPORT)
                return 0
            }
            // 导出 TXT。
            if (vk == XU_VK_T) {
                xuCommand(a, XU_CMD_TXT)
                return 0
            }
            // 退出。
            if (vk == XU_VK_Q) {
                xuCommand(a, XU_CMD_QUIT)
                return 0
            }
        }
        // 其它交给默认处理。
        return unsafe { DefWindowProcW(hwnd, msg, wParam, lParam) }
    }
    // 菜单命令。
    if (msg == XU_WM_COMMAND) {
        // 低 16 位是命令 ID。
        let id = Int64(wParam & UIntNative(0xFFFF))
        // 分发。
        xuCommand(a, id)
        // 返回。
        return 0
    }
    // 拖拽文件。
    if (msg == XU_WM_DROPFILES) {
        // 文件句柄就是 wParam（UIntNative 与句柄 ABI 等价）。
        let drop = wParam
        // 取文件个数。
        let count = unsafe { DragQueryFileW(drop, 0xFFFFFFFFu32, CPointer<UInt16>(), 0u32) }
        // 有文件才处理（只打开第一个）。
        if (count > 0u32) {
            // 分配路径缓冲。
            let buf = Array<UInt16>(1024, repeat: 0u16)
            // 固定。
            let handle = unsafe { acquireArrayRawData(buf) }
            // 取路径。
            let n = unsafe { DragQueryFileW(drop, 0u32, handle.pointer, 1024u32) }
            // 解除固定。
            unsafe { releaseArrayRawData(handle) }
            // 转字符串。
            if (n > 0u32) {
                // 打开。
                xuOpenPath(a, xuFromWideArray(buf, Int64(n)))
            }
        }
        // 结束拖拽。
        unsafe { DragFinish(drop) }
        // 返回。
        return 0
    }
    // 其它消息交给默认窗口过程。
    unsafe { DefWindowProcW(hwnd, msg, wParam, lParam) }
}

// 注册窗口类并创建主窗口。
func xuCreateMainWindow(title: String): CPointer<Unit> {
    // 实例句柄。
    let hinst = unsafe { GetModuleHandleW(CPointer<UInt16>()) }
    // 类名宽字符。
    let cls = xuWide(XU_MAIN_CLASS)
    // 窗口类对象。
    let pwc = unsafe { LibC.malloc<XuWndClassEx>(count: 1) }
    // 构造。
    var wc = XuWndClassEx(xuMainProc)
    // 结构体大小 80。
    wc.cbSize = 80u32
    // 实例。
    wc.hInstance = hinst
    // 类名。
    wc.lpszClassName = cls
    // 背景画刷（COLOR_WINDOW+1 = 6 号系统画刷，实际由我们自绘覆盖）。
    wc.hbrBackground = unsafe { GetSysColorBrush(6) }
    // 写值。
    unsafe { pwc.write(wc) }
    // 注册。
    unsafe { RegisterClassExW(pwc) }
    // 释放结构体内存（类已注册，字符串内存保留到进程结束）。
    unsafe { LibC.free(pwc) }
    // 标题宽字符。
    let wtitle = xuWide(title)
    // 创建窗口：1280×820，居中偏左上。
    let hwnd = unsafe {
        CreateWindowExW(0u32, cls, wtitle, XU_WS_OVERLAPPEDWINDOW, 80, 60, 1280, 820,
                        CPointer<Unit>(), CPointer<Unit>(), hinst, CPointer<Unit>())
    }
    // 释放标题内存（CreateWindowExW 已复制）。
    xuFreeWide(wtitle)
    // 返回句柄。
    hwnd
}

// 追加一个普通菜单项。
func xuAppendItem(menu: UIntNative, id: Int64, text: String): Unit {
    // 文本转宽字符。
    let w = xuWide(text)
    // MF_STRING = 0，id 作为命令号。
    unsafe { AppendMenuW(menu, 0u32, UIntNative(id), w) }
    // 释放文本内存。
    xuFreeWide(w)
}

// 追加一条分隔线（MF_SEPARATOR = 0x800）。
func xuAppendSeparator(menu: UIntNative): Unit {
    // 分隔线的 id 和文本都为空。
    unsafe { AppendMenuW(menu, 0x800u32, UIntNative(0), CPointer<UInt16>()) }
}

// 追加子菜单（MF_POPUP = 0x10，id 位置传子菜单句柄）。
func xuAppendPopup(menu: UIntNative, sub: UIntNative, text: String): Unit {
    // 文本转宽字符。
    let w = xuWide(text)
    // 子菜单句柄直接当 UIntNative 传。
    unsafe { AppendMenuW(menu, 0x10u32, sub, w) }
    // 释放文本内存。
    xuFreeWide(w)
}

// 创建并挂上菜单栏：文件 / 播放 / 视图 / 帮助。
func xuAttachMenus(hwnd: CPointer<Unit>): Unit {
    // 文件菜单。
    let file = unsafe { CreatePopupMenu() }
    // 打开视频。
    xuAppendItem(file, XU_CMD_OPEN, "打开视频(&O)...\tCtrl+O")
    // 分隔线。
    xuAppendSeparator(file)
    // 保存当前字符画。
    xuAppendItem(file, XU_CMD_SAVE, "保存当前字符画(&S)...\tCtrl+S")
    // 导出字符视频。
    xuAppendItem(file, XU_CMD_EXPORT, "导出字符视频(&E)...\tCtrl+E")
    // 导出 TXT。
    xuAppendItem(file, XU_CMD_TXT, "导出 TXT(&T)...\tCtrl+T")
    // 分隔线。
    xuAppendSeparator(file)
    // 退出。
    xuAppendItem(file, XU_CMD_QUIT, "退出(&Q)\tCtrl+Q")
    // 播放菜单。
    let play = unsafe { CreatePopupMenu() }
    // 播放/暂停。
    xuAppendItem(play, XU_CMD_PLAY, "播放 / 暂停\t空格")
    // 停止。
    xuAppendItem(play, XU_CMD_STOP, "停止")
    // 视图菜单。
    let view = unsafe { CreatePopupMenu() }
    // 控制面板显隐。
    xuAppendItem(view, XU_CMD_PANEL, "显示 / 隐藏控制面板")
    // 帮助菜单。
    let help = unsafe { CreatePopupMenu() }
    // 关于。
    xuAppendItem(help, XU_CMD_ABOUT, "关于(&A)")
    // 主菜单。
    let menu = unsafe { CreateMenu() }
    // 依次挂上四个子菜单。
    xuAppendPopup(menu, file, "文件(&F)")
    // 播放。
    xuAppendPopup(menu, play, "播放(&P)")
    // 视图。
    xuAppendPopup(menu, view, "视图(&V)")
    // 帮助。
    xuAppendPopup(menu, help, "帮助(&H)")
    // 设置到窗口。
    unsafe { SetMenu(hwnd, menu) }
    // 立即绘制菜单栏。
    unsafe { DrawMenuBar(hwnd) }
}

// 运行 GUI 主循环；path 非空时先打开该文件。
func xuRunGui(path: String): Int64 {
    // 高 DPI 感知。
    unsafe { SetProcessDPIAware() }
    // 创建窗口。
    let hwnd = xuCreateMainWindow(XU_WINDOW_TITLE)
    // 创建失败返回错误码。
    if (hwnd.isNull()) {
        xuErr("创建窗口失败")
        return 3
    }
    // 创建菜单。
    xuAttachMenus(hwnd)
    // 显示。
    unsafe {
        ShowWindow(hwnd, 1)
        UpdateWindow(hwnd)
    }
    // 有初始文件就打开。
    if (path.size > 0) {
        xuOpenPath(xuApp, path)
    }
    // 消息循环。
    let pm = unsafe { LibC.malloc<XuMsg>(count: 1) }
    // 初始化。
    unsafe { pm.write(XuMsg()) }
    // 循环。
    while (true) {
        // 取消息。
        let r = unsafe { GetMessageW(pm, CPointer<Unit>(), 0u32, 0u32) }
        // 0 表示退出。
        if (r <= 0) {
            break
        }
        // 翻译（快捷键）。
        unsafe { TranslateMessage(pm) }
        // 分发。
        unsafe { DispatchMessageW(pm) }
    }
    // 释放。
    unsafe { LibC.free(pm) }
    // 正常退出。
    0
}
