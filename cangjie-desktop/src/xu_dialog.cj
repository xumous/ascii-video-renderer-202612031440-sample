// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— 对话框与截图
// 文件名：xu_dialog.cj
// 作用：实现打开/保存文件对话框、导出设置对话框（含进度与取消）、窗口截图。
// 知识点：OPENFILENAMEW 结构体、模态消息循环、后台导出线程 + 定时器刷新。
// 难度：高 —— 对话框本身是自绘窗口，需要独立的窗口过程与模态消息循环。
// ==========================================================================

// 原子量、互斥量（跨线程进度）。
import std.sync.*

// ---------------- 文件选择对话框 -------------

// 把 '|' 分隔的过滤器字符串转成 Win32 需要的“双 0 结尾、0 分隔”宽字符缓冲。
// 例："PNG 图片|*.png|JPEG 图片|*.jpg|" → "PNG 图片\0*.png\0JPEG 图片\0*.jpg\0\0"
func xuWideFilter(filter: String): CPointer<UInt16> {
    // 用 '|' 切分。
    let parts = filter.split("|")
    // 先算总长度（每段 + 1 个 0），再加结尾 0。
    var total: Int64 = 1
    // 累加。
    for (i in 0..parts.size) {
        // 每段转 UTF-8 字节数作为长度上限（UTF-16 不会超过它 + 段数）。
        total = total + parts[i].size + 1
    }
    // 分配宽字符缓冲（多留余量）。
    let p = unsafe { LibC.malloc<UInt16>(count: total * 2 + 8) }
    // 写指针。
    var off: Int64 = 0
    // 逐段转换。
    for (i in 0..parts.size) {
        // 段转宽字符。
        let w = xuWideArray(parts[i])
        // 拷贝。
        for (k in 0..w.size) {
            unsafe { (p + off).write(w[k]) }
            off = off + 1
        }
        // 段间 0 结尾。
        unsafe { (p + off).write(0u16) }
        off = off + 1
    }
    // 末尾再补一个 0（双 0 结尾）。
    unsafe { (p + off).write(0u16) }
    // 返回。
    p
}

// 通用文件对话框；save=true 走保存框，false 走打开框。
func xuPickFile(parent: CPointer<Unit>, title: String, defName: String, filter: String,
                save: Bool): String {
    // 结构体放堆上。
    let pofn = unsafe { LibC.malloc<XuOpenFileName>(count: 1) }
    // 初始化。
    var ofn = XuOpenFileName()
    // 结构体大小 152 字节（x64 布局）。
    ofn.lStructSize = 152u32
    // 父窗口。
    ofn.hwndOwner = parent
    // 过滤器。
    let pf = xuWideFilter(filter)
    // 赋值。
    ofn.lpstrFilter = pf
    // 文件缓冲 1024 个宽字符。
    let fileBuf = Array<UInt16>(1024, repeat: 0u16)
    // 固定缓冲并写入默认文件名。
    let handle = unsafe { acquireArrayRawData(fileBuf) }
    // 默认文件名转宽字符。
    let wdef = xuWideArray(defName)
    // 拷贝。
    for (i in 0..wdef.size) {
        if (i < 1024) {
            unsafe { (handle.pointer + Int64(i)).write(wdef[i]) }
        }
    }
    // 解除固定（指针已记在 ofn 里，需要重新固定后才能保证有效，
    // 因此这里改为直接赋值指针，并在调用期间保持固定）。
    // 简化：重新获取一次固定指针用于调用，调用后再释放。
    let filePtr = handle.pointer
    // 赋值给结构体。
    ofn.lpstrFile = filePtr
    // 缓冲长度。
    ofn.nMaxFile = 1024u32
    // 标题。
    let wtitle = xuWide(title)
    // 赋值。
    ofn.lpstrTitle = wtitle
    // 标志：路径必须存在 + 文件必须存在（打开时）。
    var flags = XU_OFN_PATHMUSTEXIST | XU_OFN_HIDEREADONLY
    // 打开时要求文件存在。
    if (!save) {
        flags = flags | XU_OFN_FILEMUSTEXIST
    } else {
        // 保存时提示覆盖。
        flags = flags | XU_OFN_OVERWRITEPROMPT
    }
    // 赋值。
    ofn.Flags = flags
    // 写结构体。
    unsafe { pofn.write(ofn) }
    // 调用对话框。
    let ok = if (save) {
        unsafe { GetSaveFileNameW(pofn) }
    } else {
        unsafe { GetOpenFileNameW(pofn) }
    }
    // 结果字符串。
    var result = ""
    // 用户确认才读取路径。
    if (ok != 0) {
        // 重新读取结构体（对话框可能改了字段）。
        let after = unsafe { pofn.read() }
        // 转字符串。
        result = xuFromWide(after.lpstrFile)
    }
    // 释放固定。
    unsafe { releaseArrayRawData(handle) }
    // 释放内存。
    xuFreeWide(wtitle)
    // 释放过滤器。
    xuFreeWide(pf)
    // 释放结构体。
    unsafe { LibC.free(pofn) }
    // 返回路径。
    result
}

// 打开文件对话框（媒体文件）。
func xuPickOpenFile(parent: CPointer<Unit>): String {
    // 过滤器：视频 + 图片 + 所有文件。
    xuPickFile(parent, "打开视频或图片", "",
               "媒体文件|*.mp4;*.mkv;*.avi;*.mov;*.wmv;*.flv;*.webm;*.m4v;*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.webp|" +
               "视频文件|*.mp4;*.mkv;*.avi;*.mov;*.wmv;*.flv;*.webm;*.m4v|" +
               "图片文件|*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.webp|" +
               "所有文件|*.*|", false)
}

// 保存文件对话框。
func xuPickSaveFile(parent: CPointer<Unit>, title: String, defName: String, filter: String): String {
    // 直接复用通用实现。
    xuPickFile(parent, title, defName, filter, true)
}

// ---------------- 导出对话框 -------------

// 对话框内按钮 ID。
const XU_D_BROWSE: Int64 = 0
// 编码 H.264。
const XU_D_H264: Int64 = 1
// 编码 HEVC。
const XU_D_HEVC: Int64 = 2
// 封装 MP4。
const XU_D_MP4: Int64 = 3
// 封装 MKV。
const XU_D_MKV: Int64 = 4
// 质量高。
const XU_D_Q0: Int64 = 5
// 质量中。
const XU_D_Q1: Int64 = 6
// 质量低。
const XU_D_Q2: Int64 = 7
// 加速自动。
const XU_D_GPU_AUTO: Int64 = 8
// 加速 CPU。
const XU_D_GPU_CPU: Int64 = 9
// 加速 NVENC。
const XU_D_GPU_NVENC: Int64 = 10
// 加速 QSV。
const XU_D_GPU_QSV: Int64 = 11
// 加速 AMF。
const XU_D_GPU_AMF: Int64 = 12
// 音频开关。
const XU_D_AUDIO: Int64 = 13
// 填充开关。
const XU_D_FILL: Int64 = 14
// 开始导出。
const XU_D_START: Int64 = 15
// 取消导出。
const XU_D_STOP: Int64 = 16
// 关闭对话框。
const XU_D_CLOSE: Int64 = 17
// 列数减。
const XU_D_COL_MINUS: Int64 = 18
// 列数加。
const XU_D_COL_PLUS: Int64 = 19
// 帧率减。
const XU_D_FPS_MINUS: Int64 = 20
// 帧率加。
const XU_D_FPS_PLUS: Int64 = 21
// 定位 ffmpeg。
const XU_D_LOCATE: Int64 = 22
// 按钮总数。
const XU_D_COUNT: Int64 = 23

// 导出对话框状态。
class XuDlgState {
    // 窗口句柄。
    var hwnd: CPointer<Unit> = CPointer<Unit>()
    // 父窗口。
    var parent: CPointer<Unit> = CPointer<Unit>()
    // 输出路径。
    var path: String = ""
    // 是否 HEVC。
    var hevc: Bool = false
    // 是否 MKV。
    var mkv: Bool = false
    // 列数。
    var columns: Int64 = 300
    // 帧率。
    var fps: Int64 = 24
    // 质量档。
    var quality: Int64 = 1
    // 加速方式。
    var gpu: String = "auto"
    // 保留音频。
    var audio: Bool = true
    // 背景填充。
    var fill: Bool = true
    // 是否正在导出。
    var running: Bool = false
    // 是否已经结束。
    var done: Bool = false
    // 进度百分比。
    var percent: AtomicInt64 = AtomicInt64(0)
    // 状态文字。
    var message: String = ""
    // 状态文字锁。
    var lock: Mutex = Mutex()
    // 导出控制（取消用）。
    var ctl: XuExportControl = XuExportControl()
    // 结果文字（结束后显示）。
    var result: String = ""
    // 按钮矩形。
    var rects: Array<XuRect> = Array<XuRect>(XU_D_COUNT, repeat: XuRect())
    // 是否已经关闭。
    var closed: Bool = false
    // 源信息文字。
    var srcInfo: String = ""
    // 输出信息文字。
    var outInfo: String = ""
}

// 全局对话框状态。
let xuDlg: XuDlgState = XuDlgState()

// 初始化导出对话框的默认值（父窗口、默认输出路径、列数等）。
func xuDlgInit(parent: CPointer<Unit>, a: XuApp): Unit {
    // 保存父窗口。
    xuDlg.parent = parent
    // 默认输出路径：源文件同目录、加 _ascii 后缀。
    let dir = xuPathDir(a.srcPath)
    // 文件名。
    let base = xuPathStem(a.srcPath)
    // 默认 mp4。
    xuDlg.path = xuJoin(dir, base + "_ascii.mp4")
    // 默认 H.264 + MP4。
    xuDlg.hevc = false
    // 不勾选 MKV。
    xuDlg.mkv = false
    // 列数继承主窗口。
    xuDlg.columns = a.columns
    // 帧率继承主窗口。
    xuDlg.fps = a.fps
    // 质量默认中。
    xuDlg.quality = 1
    // 加速默认自动。
    xuDlg.gpu = "auto"
    // 音频默认保留。
    xuDlg.audio = a.info.hasAudio
    // 填充继承。
    xuDlg.fill = a.fill
    // 状态复位。
    xuDlg.running = false
    // 结束标志复位。
    xuDlg.done = false
    // 进度清零。
    xuDlg.percent.store(0)
    // 文字清空。
    xuDlg.message = "准备就绪"
    // 结果清空。
    xuDlg.result = ""
    // 关闭标志。
    xuDlg.closed = false
    // 源信息。
    xuDlg.srcInfo = "源： " + a.info.width.toString() + "×" + a.info.height.toString() +
                    "  " + xuFormatFloat(a.info.duration, 2) + " 秒  " +
                    (if (a.info.hasAudio) { "含音频" } else { "无音频" })
}

// 重新计算对话框里所有按钮的位置。
func xuDlgLayout(): Unit {
    // 左侧起点。
    let left: Int32 = 120
    // 对话框宽度（客户区）。
    let w: Int32 = 720
    // 单行按钮高。
    let bh: Int32 = 30
    // 浏览按钮。
    xuDlg.rects[XU_D_BROWSE] = xuRect(w - 110, 56, w - 20, 56 + bh)
    // 编码按钮。
    xuDlg.rects[XU_D_H264] = xuRect(left, 100, left + 90, 100 + bh)
    xuDlg.rects[XU_D_HEVC] = xuRect(left + 96, 100, left + 186, 100 + bh)
    // 封装按钮。
    xuDlg.rects[XU_D_MP4] = xuRect(left + 300, 100, left + 370, 100 + bh)
    xuDlg.rects[XU_D_MKV] = xuRect(left + 376, 100, left + 446, 100 + bh)
    // 列数 -/+。
    xuDlg.rects[XU_D_COL_MINUS] = xuRect(left, 144, left + 30, 144 + bh)
    xuDlg.rects[XU_D_COL_PLUS] = xuRect(left + 130, 144, left + 160, 144 + bh)
    // 帧率 -/+。
    xuDlg.rects[XU_D_FPS_MINUS] = xuRect(left + 300, 144, left + 330, 144 + bh)
    xuDlg.rects[XU_D_FPS_PLUS] = xuRect(left + 430, 144, left + 460, 144 + bh)
    // 质量三档。
    xuDlg.rects[XU_D_Q0] = xuRect(left, 188, left + 70, 188 + bh)
    xuDlg.rects[XU_D_Q1] = xuRect(left + 76, 188, left + 146, 188 + bh)
    xuDlg.rects[XU_D_Q2] = xuRect(left + 152, 188, left + 222, 188 + bh)
    // 加速五档。
    xuDlg.rects[XU_D_GPU_AUTO] = xuRect(left, 232, left + 76, 232 + bh)
    xuDlg.rects[XU_D_GPU_CPU] = xuRect(left + 82, 232, left + 142, 232 + bh)
    xuDlg.rects[XU_D_GPU_NVENC] = xuRect(left + 148, 232, left + 228, 232 + bh)
    xuDlg.rects[XU_D_GPU_QSV] = xuRect(left + 234, 232, left + 294, 232 + bh)
    xuDlg.rects[XU_D_GPU_AMF] = xuRect(left + 300, 232, left + 360, 232 + bh)
    // 两个复选框。
    xuDlg.rects[XU_D_AUDIO] = xuRect(left, 276, left + 140, 276 + bh)
    xuDlg.rects[XU_D_FILL] = xuRect(left + 160, 276, left + 320, 276 + bh)
    // 定位 ffmpeg。
    xuDlg.rects[XU_D_LOCATE] = xuRect(w - 110, 388, w - 20, 388 + bh)
    // 底部三个按钮。
    xuDlg.rects[XU_D_START] = xuRect(w - 360, 520, w - 250, 520 + 38)
    xuDlg.rects[XU_D_STOP] = xuRect(w - 240, 520, w - 130, 520 + 38)
    xuDlg.rects[XU_D_CLOSE] = xuRect(w - 120, 520, w - 20, 520 + 38)
}

// 画一个对话框内的小按钮，selected 为真时用主题色。
func xuDlgButton(a: XuApp, hdc: CPointer<Unit>, id: Int64, text: String, selected: Bool): Unit {
    // 矩形。
    let r = xuDlg.rects[id]
    // 背景。
    xuFillColor(hdc, r, if (selected) { XU_C_ACCENT } else { XU_C_BTN })
    // 边框。
    xuFrameColor(hdc, r, XU_C_BORDER)
    // 文字。
    xuDrawText(hdc, a.fontUI, text, r, XU_C_TEXT, XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
}

// 绘制整个导出对话框。
func xuDlgPaint(hwnd: CPointer<Unit>): Unit {
    // 主窗口状态（字体都在里面）。
    let a = xuApp
    // 开始绘制。
    let ps = unsafe { LibC.malloc<XuPaintStruct>(count: 1) }
    // 初始化。
    unsafe { ps.write(XuPaintStruct()) }
    // DC。
    let hdc = unsafe { BeginPaint(hwnd, ps) }
    // 背景。
    xuFillColor(hdc, xuRect(0, 0, 720, 580), XU_C_BG)
    // 标题。
    xuDrawText(hdc, a.fontTitle, "导出字符视频", xuRect(20, 14, 400, 44), XU_C_TEXT,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 输出文件标签。
    xuDrawText(hdc, a.fontUI, "输出文件", xuRect(20, 56, 110, 86), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 路径框背景。
    xuFillColor(hdc, xuRect(120, 56, 600, 86), XU_C_PANEL)
    // 路径文字（过长自动省略）。
    xuDrawText(hdc, a.fontUI, xuDlg.path, xuRect(126, 56, 596, 86), XU_C_TEXT,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE | XU_DT_END_ELLIPSIS)
    // 浏览按钮。
    xuDlgButton(a, hdc, XU_D_BROWSE, "浏览...", false)
    // 编码标签。
    xuDrawText(hdc, a.fontUI, "编码", xuRect(20, 100, 110, 130), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // H.264 / HEVC。
    xuDlgButton(a, hdc, XU_D_H264, "H.264", !xuDlg.hevc)
    xuDlgButton(a, hdc, XU_D_HEVC, "HEVC", xuDlg.hevc)
    // 封装标签。
    xuDrawText(hdc, a.fontUI, "封装", xuRect(340, 100, 400, 130), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // MP4 / MKV。
    xuDlgButton(a, hdc, XU_D_MP4, "MP4", !xuDlg.mkv)
    xuDlgButton(a, hdc, XU_D_MKV, "MKV", xuDlg.mkv)
    // 列数标签。
    xuDrawText(hdc, a.fontUI, "列数", xuRect(20, 144, 110, 174), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 列数减/加与数值。
    xuDlgButton(a, hdc, XU_D_COL_MINUS, "-", false)
    xuDrawText(hdc, a.fontUI, xuDlg.columns.toString(), xuRect(152, 144, 280, 174), XU_C_TEXT,
               XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
    xuDlgButton(a, hdc, XU_D_COL_PLUS, "+", false)
    // 帧率标签。
    xuDrawText(hdc, a.fontUI, "帧率", xuRect(340, 144, 400, 174), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 帧率减/加与数值。
    xuDlgButton(a, hdc, XU_D_FPS_MINUS, "-", false)
    xuDrawText(hdc, a.fontUI, xuDlg.fps.toString(), xuRect(330, 144, 430, 174), XU_C_TEXT,
               XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
    xuDlgButton(a, hdc, XU_D_FPS_PLUS, "+", false)
    // 质量标签。
    xuDrawText(hdc, a.fontUI, "质量", xuRect(20, 188, 110, 218), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 三档。
    xuDlgButton(a, hdc, XU_D_Q0, "高", xuDlg.quality == 0)
    xuDlgButton(a, hdc, XU_D_Q1, "中", xuDlg.quality == 1)
    xuDlgButton(a, hdc, XU_D_Q2, "低", xuDlg.quality == 2)
    // 加速标签。
    xuDrawText(hdc, a.fontUI, "加速", xuRect(20, 232, 110, 262), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 五档。
    xuDlgButton(a, hdc, XU_D_GPU_AUTO, "自动", xuDlg.gpu == "auto")
    xuDlgButton(a, hdc, XU_D_GPU_CPU, "CPU", xuDlg.gpu == "cpu")
    xuDlgButton(a, hdc, XU_D_GPU_NVENC, "NVENC", xuDlg.gpu == "nvenc")
    xuDlgButton(a, hdc, XU_D_GPU_QSV, "QSV", xuDlg.gpu == "qsv")
    xuDlgButton(a, hdc, XU_D_GPU_AMF, "AMF", xuDlg.gpu == "amf")
    // 复选框：保留音频。
    let rAud = xuDlg.rects[XU_D_AUDIO]
    // 方框。
    let boxA = xuRect(rAud.left, rAud.top + 6, rAud.left + 18, rAud.top + 24)
    xuFillColor(hdc, boxA, if (xuDlg.audio) { XU_C_ACCENT } else { XU_C_BTN })
    xuFrameColor(hdc, boxA, XU_C_BORDER)
    // 勾。
    if (xuDlg.audio) {
        xuDrawText(hdc, a.fontBold, "√", boxA, XU_C_TEXT, XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
    }
    // 文字。
    xuDrawText(hdc, a.fontUI, "保留音频", xuRect(boxA.right + 8, rAud.top, rAud.right, rAud.bottom),
               XU_C_TEXT, XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 复选框：背景填充。
    let rFill = xuDlg.rects[XU_D_FILL]
    // 方框。
    let boxF = xuRect(rFill.left, rFill.top + 6, rFill.left + 18, rFill.top + 24)
    xuFillColor(hdc, boxF, if (xuDlg.fill) { XU_C_ACCENT } else { XU_C_BTN })
    xuFrameColor(hdc, boxF, XU_C_BORDER)
    // 勾。
    if (xuDlg.fill) {
        xuDrawText(hdc, a.fontBold, "√", boxF, XU_C_TEXT, XU_DT_CENTER | XU_DT_VCENTER | XU_DT_SINGLELINE)
    }
    // 文字。
    xuDrawText(hdc, a.fontUI, "背景填充", xuRect(boxF.right + 8, rFill.top, rFill.right, rFill.bottom),
               XU_C_TEXT, XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 源信息。
    xuDrawText(hdc, a.fontSmall, xuDlg.srcInfo, xuRect(20, 318, 700, 344), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 输出尺寸信息。
    xuDrawText(hdc, a.fontSmall, xuDlg.outInfo, xuRect(20, 344, 700, 370), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // ffmpeg 状态。
    let ff = xuFindFfmpeg()
    // 路径文字。
    let ffText = if (ff.size > 0) { "ffmpeg: " + ff } else { "ffmpeg: 未找到（点击右侧定位）" }
    // 绘制。
    xuDrawText(hdc, a.fontSmall, ffText, xuRect(20, 388, 590, 418), if (ff.size > 0) { XU_C_SUB } else { XU_C_ACCENT },
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE | XU_DT_END_ELLIPSIS)
    // 定位按钮。
    xuDlgButton(a, hdc, XU_D_LOCATE, "定位...", false)
    // 进度条外框。
    let bar = xuRect(20, 436, 700, 460)
    xuFillColor(hdc, bar, XU_C_PANEL)
    // 进度填充。
    let pct = xuDlg.percent.load()
    // 宽度按百分比。
    let fillW = Int32(Float64(bar.right - bar.left) * Float64(pct) / 100.0)
    if (fillW > 0) {
        xuFillColor(hdc, xuRect(bar.left, bar.top, bar.left + fillW, bar.bottom), XU_C_ACCENT)
    }
    // 百分比文字。
    xuDrawText(hdc, a.fontSmall, pct.toString() + "%", xuRect(20, 462, 700, 486), XU_C_SUB,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE)
    // 状态/结果文字（后台线程写字符串，这里直接读）。
    let msg = if (xuDlg.result.size > 0) { xuDlg.result } else { xuDlg.message }
    xuDrawText(hdc, a.fontUI, msg, xuRect(20, 486, 700, 514), XU_C_TEXT,
               XU_DT_LEFT | XU_DT_VCENTER | XU_DT_SINGLELINE | XU_DT_END_ELLIPSIS)
    // 底部按钮。
    xuDlgButton(a, hdc, XU_D_START, "开始导出", false)
    xuDlgButton(a, hdc, XU_D_STOP, "取消", false)
    xuDlgButton(a, hdc, XU_D_CLOSE, "关闭", false)
    // 结束。
    unsafe { EndPaint(hwnd, ps) }
    // 释放。
    unsafe { LibC.free(ps) }
}

// 更新“输出尺寸”文字。
func xuDlgUpdateOutInfo(info: XuMediaInfo): Unit {
    // 行数按列数换算。
    let rows = xuRowCount(info.width, info.height, xuDlg.columns)
    // 组装文字。
    xuDlg.outInfo = "输出： " + (xuDlg.columns * XU_CELL_W).toString() + "×" +
                    (rows * XU_CELL_H).toString() + "  " + xuDlg.columns.toString() + " 列 × " +
                    rows.toString() + " 行  " + xuDlg.fps.toString() + " fps"
}

// 启动导出线程。
func xuDlgStartExport(a: XuApp): Unit {
    // 已经在跑就不重复启动。
    if (xuDlg.running) {
        return
    }
    // 输出路径为空提示。
    if (xuDlg.path.size == 0) {
        xuMsgBox(xuDlg.hwnd, "请先选择输出文件。", "徐某 ASCII", XU_MB_OK | XU_MB_ICONINFORMATION)
        return
    }
    // 组装配置。
    let cfg = XuExportConfig()
    // 输入。
    cfg.inputPath = a.srcPath
    // 输出。
    cfg.outputPath = xuDlg.path
    // 列数。
    cfg.columns = xuDlg.columns
    // 帧率。
    cfg.fps = xuDlg.fps
    // 编码器偏好。
    cfg.encoderPref = xuDlg.gpu
    // HEVC。
    cfg.hevc = xuDlg.hevc
    // 质量。
    cfg.quality = xuDlg.quality
    // 填充。
    cfg.fill = xuDlg.fill
    // 容器。
    cfg.matroska = xuDlg.mkv
    // 音频。
    cfg.includeAudio = xuDlg.audio
    // 状态复位。
    xuDlg.running = true
    // 结束标志复位。
    xuDlg.done = false
    // 进度清零。
    xuDlg.percent.store(0)
    // 结果清空。
    xuDlg.result = ""
    // 取消标志清零。
    xuDlg.ctl.cancel.store(false)
    // 状态文字。
    synchronized(xuDlg.lock) {
        xuDlg.message = "正在准备..."
    }
    // 后台线程跑导出，界面继续响应。
    spawn {
        // 进度回调：只写原子量与受锁保护的字符串，不碰 UI。
        let progress = {
            cur: Int64, total: Int64, msg: String =>
            // 百分比。
            let pct = if (total > 0) { cur * 100 / total } else { 0 }
            // 夹到 0~100。
            xuDlg.percent.store(if (pct > 100) { 100 } else { pct })
            // 更新文字。
            synchronized(xuDlg.lock) {
                xuDlg.message = msg
            }
        }
        // 真正导出。
        let outcome = xuExportVideo(cfg, progress, xuDlg.ctl)
        // 写结果。
        if (outcome.ok) {
            xuDlg.result = "导出完成：" + xuPathFileName(outcome.target) + "（" +
                           outcome.frames.toString() + " 帧，编码器 " + outcome.encoder + "）"
            xuDlg.percent.store(100)
        } else if (outcome.cancelled) {
            xuDlg.result = "已取消导出，临时文件已删除"
        } else {
            xuDlg.result = "导出失败：" + outcome.error
        }
        // 标记结束。
        xuDlg.running = false
        xuDlg.done = true
    }
}

// 对话框窗口过程。
@C
func xuDlgProc(hwnd: CPointer<Unit>, msg: UInt32, wParam: UIntNative, lParam: IntNative): IntNative {
    // 创建。
    if (msg == 0x0001) {
        // 保存句柄。
        xuDlg.hwnd = hwnd
        // 布局。
        xuDlgLayout()
        // 定时刷新进度。
        unsafe { SetTimer(hwnd, XU_TIMER_DIALOG, 100u32, CPointer<Unit>()) }
        // 返回。
        return 0
    }
    // 绘制。
    if (msg == XU_WM_PAINT) {
        xuDlgPaint(hwnd)
        return 0
    }
    // 擦背景。
    if (msg == XU_WM_ERASEBKGND) {
        return 1
    }
    // 定时器：刷新界面。
    if (msg == XU_WM_TIMER) {
        // 有进度变化就重绘。
        unsafe { InvalidateRect(hwnd, CPointer<XuRect>(), 0) }
        // 返回。
        return 0
    }
    // 左键：命中按钮。
    if (msg == XU_WM_LBUTTONDOWN) {
        // 坐标。
        let x = xuLoWord(wParam)
        // y。
        let y = xuHiWord(wParam)
        // 遍历所有按钮。
        for (id in 0..XU_D_COUNT) {
            // 未命中继续。
            if (!xuHit(xuDlg.rects[id], x, y)) {
                continue
            }
            // 浏览。
            if (id == XU_D_BROWSE) {
                // 扩展名跟随封装格式。
                let ext = if (xuDlg.mkv) { ".mkv" } else { ".mp4" }
                // 默认名。
                let name = xuPathStem(xuDlg.path) + ext
                // 弹保存框。
                let p = xuPickSaveFile(hwnd, "选择输出视频", name,
                                       "MP4 视频|*.mp4|MKV 视频|*.mkv|所有文件|*.*|")
                // 选了就更新。
                if (p.size > 0) {
                    xuDlg.path = p
                }
            } else if (id == XU_D_H264) {
                // 编码 H.264。
                xuDlg.hevc = false
            } else if (id == XU_D_HEVC) {
                // 编码 HEVC。
                xuDlg.hevc = true
            } else if (id == XU_D_MP4) {
                // 封装 MP4。
                xuDlg.mkv = false
            } else if (id == XU_D_MKV) {
                // 封装 MKV。
                xuDlg.mkv = true
            } else if (id == XU_D_Q0 || id == XU_D_Q1 || id == XU_D_Q2) {
                // 质量档位。
                xuDlg.quality = id - XU_D_Q0
            } else if (id == XU_D_GPU_AUTO) {
                xuDlg.gpu = "auto"
            } else if (id == XU_D_GPU_CPU) {
                xuDlg.gpu = "cpu"
            } else if (id == XU_D_GPU_NVENC) {
                xuDlg.gpu = "nvenc"
            } else if (id == XU_D_GPU_QSV) {
                xuDlg.gpu = "qsv"
            } else if (id == XU_D_GPU_AMF) {
                xuDlg.gpu = "amf"
            } else if (id == XU_D_AUDIO) {
                // 音频开关。
                xuDlg.audio = !xuDlg.audio
            } else if (id == XU_D_FILL) {
                // 填充开关。
                xuDlg.fill = !xuDlg.fill
            } else if (id == XU_D_COL_MINUS) {
                // 列数减 10。
                xuDlg.columns = if (xuDlg.columns > 20) { xuDlg.columns - 10 } else { 10 }
            } else if (id == XU_D_COL_PLUS) {
                // 列数加 10。
                xuDlg.columns = if (xuDlg.columns < 800) { xuDlg.columns + 10 } else { 800 }
            } else if (id == XU_D_FPS_MINUS) {
                // 帧率减 1。
                xuDlg.fps = if (xuDlg.fps > 1) { xuDlg.fps - 1 } else { 1 }
            } else if (id == XU_D_FPS_PLUS) {
                // 帧率加 1。
                xuDlg.fps = if (xuDlg.fps < 60) { xuDlg.fps + 1 } else { 60 }
            } else if (id == XU_D_LOCATE) {
                // 手动定位 ffmpeg：只允许选 exe。
                let p = xuPickFile(hwnd, "选择 ffmpeg.exe", "",
                                   "ffmpeg 可执行文件|ffmpeg.exe;ffprobe.exe|所有文件|*.*|", false)
                // 选中且是 exe 就记住。
                if (p.size > 0 && xuPathExt(p) == ".exe") {
                    xuSaveSetting("ffmpeg", p)
                }
            } else if (id == XU_D_START) {
                // 开始导出。
                xuDlgStartExport(xuApp)
            } else if (id == XU_D_STOP) {
                // 取消：杀掉子进程。
                if (xuDlg.running) {
                    xuDlg.ctl.killAll()
                    synchronized(xuDlg.lock) {
                        xuDlg.message = "正在取消..."
                    }
                }
            } else if (id == XU_D_CLOSE) {
                // 关闭窗口（导出中先取消）。
                if (xuDlg.running) {
                    xuDlg.ctl.killAll()
                }
                unsafe { DestroyWindow(hwnd) }
            }
            // 更新输出信息后重绘。
            xuDlgUpdateOutInfo(xuApp.info)
            unsafe { InvalidateRect(hwnd, CPointer<XuRect>(), 0) }
            // 已处理，返回。
            return 0
        }
        // 没命中任何按钮。
        return 0
    }
    // 关闭。
    if (msg == XU_WM_CLOSE) {
        // 导出中先取消。
        if (xuDlg.running) {
            xuDlg.ctl.killAll()
        }
        // 销毁。
        unsafe { DestroyWindow(hwnd) }
        // 返回。
        return 0
    }
    // 销毁。
    if (msg == XU_WM_DESTROY) {
        // 停止定时器。
        unsafe { KillTimer(hwnd, XU_TIMER_DIALOG) }
        // 标记关闭，让模态循环退出。
        xuDlg.closed = true
        // 返回。
        return 0
    }
    // 默认处理。
    unsafe { DefWindowProcW(hwnd, msg, wParam, lParam) }
}

// 打开导出对话框并进入模态循环。
func xuShowExportDialog(parent: CPointer<Unit>): Unit {
    // 初始化状态。
    xuDlgInit(parent, xuApp)
    // 注册窗口类（每次注册同名类会失败，但窗口仍可创建，忽略返回值）。
    let hinst = unsafe { GetModuleHandleW(CPointer<UInt16>()) }
    // 类名。
    let cls = xuWide("XuMouAsciiExportDlg")
    // 类对象。
    let pwc = unsafe { LibC.malloc<XuWndClassEx>(count: 1) }
    // 构造。
    var wc = XuWndClassEx(xuDlgProc)
    // 大小。
    wc.cbSize = 80u32
    // 实例。
    wc.hInstance = hinst
    // 类名。
    wc.lpszClassName = cls
    // 背景。
    wc.hbrBackground = unsafe { GetSysColorBrush(6) }
    // 写入。
    unsafe { pwc.write(wc) }
    // 注册。
    unsafe { RegisterClassExW(pwc) }
    // 释放。
    unsafe { LibC.free(pwc) }
    // 标题。
    let wtitle = xuWide("导出字符视频 · 徐某")
    // 计算居中位置。
    let x: Int32 = 260
    // y。
    let y: Int32 = 140
    // 创建窗口（固定大小对话框）。
    let hwnd = unsafe {
        CreateWindowExW(0u32, cls, wtitle, 0x00C00000u32 | 0x80000000u32 | 0x10000000u32,
                        x, y, 736, 620, parent, CPointer<Unit>(), hinst, CPointer<Unit>())
    }
    // 释放标题。
    xuFreeWide(wtitle)
    // 创建失败直接返回。
    if (hwnd.isNull()) {
        return
    }
    // 更新输出信息。
    xuDlgUpdateOutInfo(xuApp.info)
    // 显示。
    unsafe {
        ShowWindow(hwnd, 1)
        UpdateWindow(hwnd)
    }
    // 模态消息循环（自己的窗口消息照常分发，父窗口保持响应但不能再开一个对话框）。
    let pm = unsafe { LibC.malloc<XuMsg>(count: 1) }
    // 初始化。
    unsafe { pm.write(XuMsg()) }
    // 循环直到对话框关闭。
    while (!xuDlg.closed) {
        // 取消息（阻塞）。
        let r = unsafe { GetMessageW(pm, CPointer<Unit>(), 0u32, 0u32) }
        // 退出消息。
        if (r <= 0) {
            break
        }
        // 翻译。
        unsafe { TranslateMessage(pm) }
        // 分发。
        unsafe { DispatchMessageW(pm) }
    }
    // 释放。
    unsafe { LibC.free(pm) }
    // 关闭后把设置带回主窗口（方便下次导出沿用）。
    xuApp.columns = xuDlg.columns
    // 帧率。
    xuApp.fps = xuDlg.fps
    // 填充。
    xuApp.fill = xuDlg.fill
}

// ---------------- 窗口截图（--ui-snapshot） -------------

// 打开窗口、加载图片、截图保存，然后退出（自动化验证界面用）。
func xuUiSnapshot(img: String, out: String, cols: Int64): Int64 {
    // 高 DPI。
    unsafe { SetProcessDPIAware() }
    // 列数夹范围。
    let c = if (cols < XU_MIN_COLUMNS) { XU_MIN_COLUMNS } else {
        if (cols > XU_MAX_COLUMNS) { XU_MAX_COLUMNS } else { cols }
    }
    // 先设置列数，再打开图片（打开时按列数算行数）。
    xuApp.columns = c
    // 创建窗口。
    let hwnd = xuCreateMainWindow(XU_WINDOW_TITLE)
    // 失败。
    if (hwnd.isNull()) {
        return 3
    }
    // 菜单。
    xuAttachMenus(hwnd)
    // 显示。
    unsafe {
        ShowWindow(hwnd, 1)
        UpdateWindow(hwnd)
    }
    // 打开图片。
    xuOpenPath(xuApp, img)
    // 泵消息约 1.2 秒，让界面完成布局与绘制。
    let pm = unsafe { LibC.malloc<XuMsg>(count: 1) }
    // 初始化。
    unsafe { pm.write(XuMsg()) }
    // 开始时间。
    let start = unsafe { GetTickCount64() }
    // 循环。
    while (unsafe { GetTickCount64() } - start < 1200u64) {
        // 非阻塞取消息。
        if (unsafe { PeekMessageW(pm, CPointer<Unit>(), 0u32, 0u32, 1u32) } != 0) {
            // 翻译。
            unsafe { TranslateMessage(pm) }
            // 分发。
            unsafe { DispatchMessageW(pm) }
        } else {
            // 没消息就小睡一会。
            unsafe { Sleep(15u32) }
        }
    }
    // 取客户区尺寸。
    let prc = unsafe { LibC.malloc<XuRect>(count: 1) }
    // 初始化。
    unsafe { prc.write(XuRect()) }
    // 查询。
    unsafe { GetClientRect(hwnd, prc) }
    // 读回。
    let rc = unsafe { prc.read() }
    // 宽。
    let cw = rc.right - rc.left
    // 高。
    let ch = rc.bottom - rc.top
    // 取窗口 DC。
    let wdc = unsafe { GetDC(hwnd) }
    // 内存 DC。
    let mdc = unsafe { CreateCompatibleDC(wdc) }
    // 兼容位图。
    let bmp = unsafe { CreateCompatibleBitmap(wdc, cw, ch) }
    // 选进内存 DC。
    let old = unsafe { SelectObject(mdc, bmp) }
    // 拷贝窗口内容。
    unsafe { BitBlt(mdc, 0, 0, cw, ch, wdc, 0, 0, XU_SRCCOPY) }
    // 位图信息头（32 位，自下而上）。
    var bi = XuBitmapInfoHeader()
    // 大小。
    bi.biSize = 40u32
    // 宽。
    bi.biWidth = cw
    // 高（正数 = 自下而上）。
    bi.biHeight = ch
    // 平面。
    bi.biPlanes = 1u16
    // 32 位。
    bi.biBitCount = 32u16
    // 不压缩。
    bi.biCompression = XU_BI_RGB
    // 像素字节数。
    bi.biSizeImage = UInt32(Int64(cw) * Int64(ch) * 4)
    // 放堆上。
    let pbi = unsafe { LibC.malloc<XuBitmapInfoHeader>(count: 1) }
    // 写值。
    unsafe { pbi.write(bi) }
    // 像素缓冲。
    let pix = Array<UInt8>(Int64(cw) * Int64(ch) * 4, repeat: 0u8)
    // 固定。
    let handle = unsafe { acquireArrayRawData(pix) }
    // 取位图数据。
    unsafe { GetDIBits(mdc, bmp, 0u32, UInt32(ch), handle.pointer, pbi, XU_DIB_RGB_COLORS) }
    // 解除固定。
    unsafe { releaseArrayRawData(handle) }
    // 转换成 RGB（并做上下翻转）。
    // 组装 RGB 缓冲。
    let rgb = Array<UInt8>(Int64(cw) * Int64(ch) * 3, repeat: 0u8)
    // 逐行翻转。
    for (y in 0..Int64(ch)) {
        // 源行（自下而上）。
        let sy = Int64(ch) - 1 - y
        // 逐列。
        for (x in 0..Int64(cw)) {
            // 源下标。
            let s = (sy * Int64(cw) + x) * 4
            // 目标下标。
            let d = (y * Int64(cw) + x) * 3
            // BGRA → RGB。
            rgb[d] = pix[s + 2]
            rgb[d + 1] = pix[s + 1]
            rgb[d + 2] = pix[s]
        }
    }
    // 保存 PNG。
    let ok = xuSavePng(out, Int64(cw), Int64(ch), rgb)
    // 释放 GDI。
    unsafe {
        SelectObject(mdc, old)
        DeleteObject(bmp)
        DeleteDC(mdc)
        ReleaseDC(hwnd, wdc)
        LibC.free(pbi)
        LibC.free(prc)
        LibC.free(pm)
    }
    // 销毁窗口。
    unsafe { DestroyWindow(hwnd) }
    // 结果。
    if (ok) {
        println("snapshot " + out + " " + cw.toString() + "x" + ch.toString())
        return 0
    }
    xuErr("截图保存失败")
    3
}
