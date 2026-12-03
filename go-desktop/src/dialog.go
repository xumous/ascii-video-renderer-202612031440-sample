//go:build windows

// 徐某 ASCII 视频渲染器 —— 对话框层：打开/保存文件、导出视频对话框、界面截图。
//
// 导出视频对话框按 SPEC 第 5 节实现：
//
//	输出路径 + 浏览、H.264/HEVC、MP4/MKV、帧率、列数、质量三档、GPU 加速选择、
//	保留音频、背景填充、源/输出信息、ffmpeg 状态与定位按钮、开始/取消、进度条。
//
// 进度与结果通过 PostMessage 从工作线程回到界面线程，避免跨线程碰控件。
package main

import (
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

// 导出对话框控件 ID。
const (
	xuIDDlgPath      = 3001
	xuIDDlgBrowse    = 3002
	xuIDDlgEnc       = 3003
	xuIDDlgContainer = 3004
	xuIDDlgFps       = 3005
	xuIDDlgCols      = 3006
	xuIDDlgQuality   = 3007
	xuIDDlgGPU       = 3008
	xuIDDlgAudio     = 3009
	xuIDDlgFill      = 3010
	xuIDDlgInfo      = 3011
	xuIDDlgFF        = 3012
	xuIDDlgLocate    = 3013
	xuIDDlgProgress  = 3014
	xuIDDlgState     = 3015
	xuIDDlgStart     = 3016
	xuIDDlgClose     = 3017
	xuIDDlgLabelPath = 3020
	xuIDDlgLabelEnc  = 3021
	xuIDDlgLabelCont = 3022
	xuIDDlgLabelFps  = 3023
	xuIDDlgLabelCols = 3024
	xuIDDlgLabelQual = 3025
	xuIDDlgLabelGPU  = 3026
)

// xuDlgWndProcPtr 导出对话框的窗口过程回调（必须存全局防 GC）。
var xuDlgWndProcPtr = syscall.NewCallback(xuDlgWndProc)

// xuExportDlgInstance 当前打开的导出对话框（同一时刻只允许一个）。
var xuExportDlgInstance *xuExportDlg

// xuExportDlg 保存导出对话框的控件句柄、参数与进度状态。
type xuExportDlg struct {
	hwnd uintptr // 对话框窗口
	app  *xuApp  // 主窗口对象（取当前视频与参数）
	// 控件句柄。
	hPath, hBrowse              uintptr
	hEnc, hContainer            uintptr
	hFps, hCols, hQuality, hGPU uintptr
	hAudio, hFill               uintptr
	hInfo, hFF, hLocate         uintptr
	hProgress, hState           uintptr
	hStart, hClose              uintptr
	cancelFlag                  atomic.Bool // true = 用户点了“取消”
	running                     bool        // 是否正在导出（只在界面线程读写）
	// 工作线程与界面线程共享的结果，用互斥锁保护。
	mu         sync.Mutex
	cur, total int64
	msg        string
	resErr     error
	resPath    string
	resEncoder string
	resFrames  int64
	finished   bool
	scale      float64
}

// xuFileDialogCommon 是打开/保存文件对话框的公共实现。
// filter 用 “说明|通配符|说明|通配符|” 的形式写，内部会转成 Win32 要求的双 \0 分隔串。
func xuFileDialogCommon(owner uintptr, title, filter, defExt, defaultName string, save bool) string {
	// 文件名缓冲：Win32 会直接往里写用户选择的完整路径，1024 个宽字符足够。
	buf := make([]uint16, 1024)
	if defaultName != "" {
		u := xuUTF16Slice(defaultName)
		if len(u) > 1 && len(u)-1 < len(buf) {
			copy(buf, u[:len(u)-1]) // 不带结尾 0，缓冲区本身已是全 0
		}
	}
	ofn := xuOpenFileNameW{
		StructSize:   uint32(unsafe.Sizeof(xuOpenFileNameW{})),
		HwndOwner:    owner,
		LpstrFilter:  xuFilterPtr(filter),
		NFilterIndex: 1,
		LpstrFile:    &buf[0],
		NMaxFile:     uint32(len(buf)),
		LpstrTitle:   xuU16(title),
		// OFN_NOCHANGEDIR：对话框里换目录不会改掉进程的当前目录（否则后续相对路径全乱）。
		Flags:       xuOFNExplorer | xuOFNPathMustExist | xuOFNNoChangeDir,
		LpstrDefExt: xuU16(defExt),
	}
	if save {
		ofn.Flags |= xuOFNOverwrite
	} else {
		ofn.Flags |= xuOFNFileMustExist
	}
	var r uintptr
	if save {
		r, _, _ = xuProcGetSaveFileNameW.Call(uintptr(unsafe.Pointer(&ofn)))
	} else {
		r, _, _ = xuProcGetOpenFileNameW.Call(uintptr(unsafe.Pointer(&ofn)))
	}
	if r == 0 {
		return "" // 用户取消
	}
	return syscall.UTF16ToString(buf)
}

// xuFilterPtr 把 “说明|通配符|…” 转成 Win32 需要的 UTF16 双 \0 结尾串。
func xuFilterPtr(filter string) *uint16 {
	parts := strings.Split(filter, "|")
	// 去掉末尾空串（写法习惯上会多一个 |）。
	for len(parts) > 0 && parts[len(parts)-1] == "" {
		parts = parts[:len(parts)-1]
	}
	u := make([]uint16, 0, 256)
	for _, p := range parts {
		// 逐字符转 UTF16 并补 \0；Win32 的过滤器就是“说明\0通配符\0”成对出现。
		for _, r := range p {
			u = append(u, uint16(r))
		}
		u = append(u, 0)
	}
	// 整个串再补一个 \0 表示结束。
	u = append(u, 0)
	return &u[0]
}

// xuOpenFileDialog 弹“打开”对话框。
func xuOpenFileDialog(owner uintptr, title, filter string) string {
	return xuFileDialogCommon(owner, title, filter, "", "", false)
}

// xuSaveFileDialog 弹“保存”对话框。
func xuSaveFileDialog(owner uintptr, title, filter, defExt, defaultName string) string {
	return xuFileDialogCommon(owner, title, filter, defExt, defaultName, true)
}

// showExportDialog 创建并显示导出视频对话框（非阻塞，主窗口暂时禁用形成模态效果）。
func (a *xuApp) showExportDialog() {
	// 已经开了一个就把它提到前面。
	if xuExportDlgInstance != nil && xuExportDlgInstance.hwnd != 0 {
		xuSetFocus(xuExportDlgInstance.hwnd)
		return
	}
	// 注册窗口类（只注册一次；重复注册返回 0，忽略即可）。
	d := &xuExportDlg{app: a, scale: a.scale}
	wc := xuWndClassExW{
		LpfnWndProc:   xuDlgWndProcPtr,
		HInstance:     xuModuleHandle(),
		HCursor:       xuLoadArrowCursor(),
		HbrBackground: xuColorBtnFace + 1,
		LpszClassName: xuU16("xuExportDlgClass"),
	}
	xuRegisterClassEx(&wc)
	// 固定大小窗口：WS_CAPTION | WS_SYSMENU，不允许拖动缩放，布局就不会错位。
	const dw, dh = 700, 430
	sw, _, _ := xuProcGetSystemMetrics.Call(0)
	sh, _, _ := xuProcGetSystemMetrics.Call(1)
	x := int32((int32(sw) - int32(dw*a.scale)) / 2)
	y := int32((int32(sh) - int32(dh*a.scale)) / 2)
	// 父窗口传主窗口 → 对话框始终浮在主窗口之上，符合模态对话框体验。
	d.hwnd = xuCreateWindowEx(0, "xuExportDlgClass", "导出字符视频 · 徐某",
		0x00C00000|0x00080000|0x02000000, // WS_CAPTION | WS_SYSMENU | WS_CLIPCHILDREN
		x, y, int32(math.Round(dw*a.scale)), int32(math.Round(dh*a.scale)), a.hwnd, 0)
	if d.hwnd == 0 {
		xuMessageBox(a.hwnd, "导出对话框创建失败", xuAppTitle, xuMBOk|xuMBIconErr)
		return
	}
	xuExportDlgInstance = d
	a.exportDlg = d
	d.createControls()
	xuShowWindow(d.hwnd, xuSWShow)
	// 禁用主窗口，形成“必须先处理这个对话框”的模态效果。
	xuEnableWindow(a.hwnd, false)
}

// px 把逻辑像素换算成当前 DPI 下的实际像素。
func (d *xuExportDlg) px(v int) int32 {
	return int32(math.Round(float64(v) * d.scale))
}

// createControls 一次性创建对话框里的全部控件。
func (d *xuExportDlg) createControls() {
	// 各种样式组合，写短一点方便读。
	child := uintptr(xuWSChild | xuWSVisible | xuWSTabStop)
	editStyle := child | xuWSBorder | xuESAutoHScroll
	comboStyle := child | xuWSVScroll | xuCBSDropDownList
	labelStyle := uintptr(xuWSChild | xuWSVisible | xuSSLeft)
	// mkEdit 建一个输入框。
	mkEdit := func(text string, id uintptr, x, y, w, h int) uintptr {
		hh := xuCreateWindowEx(0x00000200, "EDIT", text, uint32(editStyle),
			d.px(x), d.px(y), d.px(w), d.px(h), d.hwnd, id)
		xuSetFont(hh, d.app.hFont)
		return hh
	}
	// mkLabel 建一个文字标签。
	mkLabel := func(text string, id uintptr, x, y, w, h int) uintptr {
		hh := xuCreateWindowEx(0, "STATIC", text, uint32(labelStyle),
			d.px(x), d.px(y), d.px(w), d.px(h), d.hwnd, id)
		xuSetFont(hh, d.app.hFont)
		return hh
	}
	// mkButton 建一个按钮。
	mkButton := func(text string, id uintptr, x, y, w, h int) uintptr {
		hh := xuCreateWindowEx(0, "BUTTON", text, uint32(child),
			d.px(x), d.px(y), d.px(w), d.px(h), d.hwnd, id)
		xuSetFont(hh, d.app.hFont)
		return hh
	}
	// mkCombo 建一个下拉框并加好选项。
	mkCombo := func(items []string, sel int, id uintptr, x, y, w, h int) uintptr {
		hh := xuCreateWindowEx(0, "COMBOBOX", "", uint32(comboStyle),
			d.px(x), d.px(y), d.px(w), d.px(h), d.hwnd, id)
		xuSetFont(hh, d.app.hFont)
		for _, it := range items {
			xuComboAdd(hh, it)
		}
		xuComboSetSel(hh, sel)
		return hh
	}
	// ---- 第一行：输出文件 ----
	mkLabel("输出文件：", xuIDDlgLabelPath, 14, 16, 70, 22)
	// 默认输出路径：与源视频同目录、同名加 _ascii 后缀，扩展名跟封装格式一致。
	src := d.app.mediaPath
	base := strings.TrimSuffix(src, filepath.Ext(src))
	defOut := base + "_ascii.mp4"
	d.hPath = mkEdit(defOut, xuIDDlgPath, 92, 14, 470, 26)
	d.hBrowse = mkButton("浏览…", xuIDDlgBrowse, 572, 13, 110, 28)
	// ---- 第二行：编码 / 封装 ----
	mkLabel("编码：", xuIDDlgLabelEnc, 14, 54, 60, 22)
	d.hEnc = mkCombo([]string{"H.264 (AVC)", "HEVC (H.265)"}, 0, xuIDDlgEnc, 76, 52, 170, 200)
	mkLabel("封装：", xuIDDlgLabelCont, 270, 54, 60, 22)
	d.hContainer = mkCombo([]string{"MP4", "MKV"}, 0, xuIDDlgContainer, 332, 52, 110, 200)
	mkLabel("质量：", xuIDDlgLabelQual, 470, 54, 60, 22)
	d.hQuality = mkCombo([]string{"高", "中", "低"}, 1, xuIDDlgQuality, 532, 52, 150, 200)
	// ---- 第三行：帧率 / 列数 / 硬件加速 ----
	mkLabel("帧率：", xuIDDlgLabelFps, 14, 92, 60, 22)
	d.hFps = mkEdit(strconv.Itoa(d.app.fps), xuIDDlgFps, 76, 90, 70, 26)
	mkLabel("列数：", xuIDDlgLabelCols, 170, 92, 60, 22)
	d.hCols = mkEdit(strconv.Itoa(d.app.columns), xuIDDlgCols, 232, 90, 80, 26)
	mkLabel("硬件加速：", xuIDDlgLabelGPU, 336, 92, 90, 22)
	d.hGPU = mkCombo([]string{"自动（GPU→CPU 回退）", "仅 CPU (libx264/265)", "NVENC (NVIDIA)", "QSV (Intel)", "AMF (AMD)"},
		0, xuIDDlgGPU, 428, 90, 254, 200)
	// ---- 第四行：复选框 ----
	d.hAudio = xuCreateWindowEx(0, "BUTTON", "保留音频",
		uint32(child|xuBSAutoCheckBox), d.px(14), d.px(128), d.px(120), d.px(24), d.hwnd, xuIDDlgAudio)
	xuSetFont(d.hAudio, d.app.hFont)
	xuCheckBoxSet(d.hAudio, d.app.info.HasAudio)
	d.hFill = xuCreateWindowEx(0, "BUTTON", "背景颜色填充",
		uint32(child|xuBSAutoCheckBox), d.px(150), d.px(128), d.px(160), d.px(24), d.hwnd, xuIDDlgFill)
	xuSetFont(d.hFill, d.app.hFont)
	xuCheckBoxSet(d.hFill, d.app.fillBackground)
	// ---- 源/输出信息 ----
	rows := xuRowCount(d.app.info.Width, d.app.info.Height, d.app.columns, xuCellW, xuCellH)
	info := fmt.Sprintf("源视频：%s\n分辨率 %d×%d · 时长 %.2f 秒 · %s\n输出画面：%d 列 × %d 行 → %d×%d 像素（字符格 4×8）",
		filepath.Base(d.app.mediaPath), d.app.info.Width, d.app.info.Height, d.app.info.Duration,
		xuAudioDesc(d.app.info.HasAudio), d.app.columns, rows, d.app.columns*xuCellW, rows*xuCellH)
	d.hInfo = mkLabel(info, xuIDDlgInfo, 14, 162, 668, 54)
	// ---- ffmpeg 状态 ----
	ff := xuFindFfmpeg()
	d.hFF = mkLabel("ffmpeg："+xuPathOrMissing(ff), xuIDDlgFF, 14, 224, 540, 24)
	d.hLocate = mkButton("定位 ffmpeg…", xuIDDlgLocate, 556, 220, 126, 28)
	// ---- 进度条与状态 ----
	d.hProgress = xuCreateWindowEx(0, "msctls_progress32", "",
		uint32(xuWSChild|xuWSVisible|xuPBSSmooth), d.px(14), d.px(260), d.px(668), d.px(24), d.hwnd, xuIDDlgProgress)
	xuSendMessage(d.hProgress, xuPBMSetRange32, 0, 1000) // 千分比，精度足够
	d.hState = mkLabel("就绪：点击“开始导出”。长视频导出会自动校验帧数与时长，残缺文件不会报告完成。",
		xuIDDlgState, 14, 290, 668, 40)
	// ---- 底部按钮 ----
	d.hStart = mkButton("开始导出", xuIDDlgStart, 14, 344, 150, 36)
	d.hClose = mkButton("关闭", xuIDDlgClose, 176, 344, 110, 36)
}

// xuDlgWndProc 导出对话框的窗口过程。
func xuDlgWndProc(hwnd, msg, wparam, lparam uintptr) uintptr {
	d := xuExportDlgInstance
	switch msg {
	case xuWMCommand:
		if d != nil {
			d.onCommand(xuLoword(wparam), xuHiword(wparam))
		}
		return 0
	case xuWMAppExport:
		// 工作线程发来的进度通知：此时在界面线程，可以安全改控件。
		if d != nil {
			d.refreshProgress()
		}
		return 0
	case xuWMAppExportEnd:
		if d != nil {
			d.onFinished()
		}
		return 0
	case xuWMClose:
		if d != nil {
			// 正在导出时先问一句，避免误关把任务丢在半路。
			if d.running {
				r := xuMessageBox(hwnd, "正在导出，确定要取消并关闭吗？", "导出中", xuMBYesNo|xuMBIconWarn)
				if r != xuIDYes {
					return 0
				}
				d.cancelFlag.Store(true)
			}
		}
		xuProcDestroyWindow.Call(hwnd)
		return 0
	case xuWMDestroy:
		// 对话框销毁：恢复主窗口可用，清掉全局引用。
		if d != nil {
			xuEnableWindow(d.app.hwnd, true)
			d.app.exportDlg = nil
			xuExportDlgInstance = nil
		}
		return 0
	}
	return xuDefWindowProc(hwnd, msg, wparam, lparam)
}

// onCommand 处理对话框按钮与下拉框变化。
func (d *xuExportDlg) onCommand(id, notify uint16) {
	switch id {
	case xuIDDlgBrowse:
		// 浏览：默认按当前封装格式给扩展名。
		filter := "MP4 视频|*.mp4|MKV 视频|*.mkv|所有文件|*.*|"
		defExt := "mp4"
		if xuComboGetSel(d.hContainer) == 1 {
			defExt = "mkv"
			filter = "MKV 视频|*.mkv|MP4 视频|*.mp4|所有文件|*.*|"
		}
		def := xuGetWindowText(d.hPath)
		p := xuSaveFileDialog(d.hwnd, "选择输出视频文件", filter, defExt, filepath.Base(def))
		if p != "" {
			xuSetWindowText(d.hPath, p)
		}
	case xuIDDlgLocate:
		d.locateFfmpeg()
	case xuIDDlgStart:
		d.startExport()
	case xuIDDlgClose:
		xuPostMessage(d.hwnd, xuWMClose, 0, 0)
	case xuIDDlgContainer:
		// 封装格式变化时顺手改一下输出扩展名，避免 mkv 内容写成 .mp4。
		if notify == 1 {
			ext := ".mp4"
			if xuComboGetSel(d.hContainer) == 1 {
				ext = ".mkv"
			}
			p := xuGetWindowText(d.hPath)
			old := filepath.Ext(p)
			if old != "" {
				xuSetWindowText(d.hPath, strings.TrimSuffix(p, old)+ext)
			}
		}
	}
}

// locateFfmpeg 引导用户手动指定 ffmpeg.exe，并校验 `ffmpeg -version` 后记住路径。
func (d *xuExportDlg) locateFfmpeg() {
	p := xuOpenFileDialog(d.hwnd, "定位 ffmpeg.exe", "ffmpeg 程序|ffmpeg.exe|可执行文件|*.exe|所有文件|*.*|")
	if p == "" {
		return
	}
	// 校验：能打印版本号才算可用（防止选错文件）。
	code, out, errb := xuRunCapture(15*time.Second, p, "-hide_banner", "-version")
	if code != 0 {
		xuMessageBox(d.hwnd, "该文件不是可用的 ffmpeg：\n"+strings.TrimSpace(string(out)+string(errb)),
			"校验失败", xuMBOk|xuMBIconErr)
		return
	}
	// 校验通过：把所在目录写进配置文件，下次启动直接找到（“记住路径”）。
	dir := filepath.Dir(p)
	if err := xuSaveFfmpegPath(dir); err != nil {
		xuMessageBox(d.hwnd, "已校验通过，但保存路径失败："+err.Error(), "提示", xuMBOk|xuMBIconWarn)
	}
	xuSetWindowText(d.hFF, "ffmpeg："+p+"（已记住）")
	xuMessageBox(d.hwnd, "ffmpeg 校验通过，已记住路径：\n"+dir, "定位成功", xuMBOk|xuMBIconInfo)
}

// xuSaveFfmpegPath 把 ffmpeg 目录写到 exe 同级的 xu_ffmpeg.conf，供下次启动读取。
func xuSaveFfmpegPath(dir string) error {
	conf := filepath.Join(xuAppDir(), "xu_ffmpeg.conf")
	return os.WriteFile(conf, []byte(dir+"\r\n"), 0o644)
}

// startExport 读取界面参数并启动导出工作线程。
func (d *xuExportDlg) startExport() {
	if d.running {
		return
	}
	path := strings.TrimSpace(xuGetWindowText(d.hPath))
	if path == "" {
		xuMessageBox(d.hwnd, "请先填写输出文件路径。", "参数错误", xuMBOk|xuMBIconWarn)
		return
	}
	// 输出目录必须存在，不自动创建（避免用户以为是别的地方）。
	if st, err := os.Stat(filepath.Dir(path)); err != nil || !st.IsDir() {
		xuMessageBox(d.hwnd, "输出目录不存在：\n"+filepath.Dir(path), "参数错误", xuMBOk|xuMBIconWarn)
		return
	}
	// 帧率与列数：非法值直接拦，不带病运行。
	fps, err1 := strconv.Atoi(strings.TrimSpace(xuGetWindowText(d.hFps)))
	cols, err2 := strconv.Atoi(strings.TrimSpace(xuGetWindowText(d.hCols)))
	if err1 != nil || err2 != nil {
		xuMessageBox(d.hwnd, "帧率与列数必须是数字。", "参数错误", xuMBOk|xuMBIconWarn)
		return
	}
	if fps < 1 || fps > 60 {
		xuMessageBox(d.hwnd, "帧率必须在 1~60 之间。", "参数错误", xuMBOk|xuMBIconWarn)
		return
	}
	if cols < xuMinColumns || cols > xuMaxColumns {
		xuMessageBox(d.hwnd, "列数必须在 10~800 之间。", "参数错误", xuMBOk|xuMBIconWarn)
		return
	}
	// 把下拉框选项翻译成导出参数。
	gpu := "auto"
	switch xuComboGetSel(d.hGPU) {
	case 1:
		gpu = "cpu"
	case 2:
		gpu = "nvenc"
	case 3:
		gpu = "qsv"
	case 4:
		gpu = "amf"
	}
	cfg := xuExportConfig{
		InputPath:      d.app.mediaPath,
		OutputPath:     path,
		Columns:        cols,
		FPS:            fps,
		EncoderPref:    gpu,
		HEVC:           xuComboGetSel(d.hEnc) == 1,
		Quality:        xuComboGetSel(d.hQuality),
		FillBackground: xuCheckBoxGet(d.hFill),
		Matroska:       xuComboGetSel(d.hContainer) == 1,
		IncludeAudio:   xuCheckBoxGet(d.hAudio),
	}
	// 进入“导出中”状态：禁用输入，改按钮文字。
	d.running = true
	d.cancelFlag.Store(false)
	d.mu.Lock()
	d.finished = false
	d.resErr = nil
	d.cur, d.total = 0, 1
	d.msg = "准备中…"
	d.mu.Unlock()
	xuEnableWindow(d.hStart, false)
	xuEnableWindow(d.hPath, false)
	xuEnableWindow(d.hBrowse, false)
	xuEnableWindow(d.hEnc, false)
	xuEnableWindow(d.hContainer, false)
	xuEnableWindow(d.hFps, false)
	xuEnableWindow(d.hCols, false)
	xuEnableWindow(d.hQuality, false)
	xuEnableWindow(d.hGPU, false)
	xuEnableWindow(d.hAudio, false)
	xuEnableWindow(d.hFill, false)
	xuEnableWindow(d.hLocate, false)
	xuSetWindowText(d.hStart, "导出中…")
	xuSetWindowText(d.hClose, "取消导出")
	xuSetWindowText(d.hState, "开始导出…")
	// 工作线程：导出期间不能阻塞界面线程，否则窗口会“未响应”。
	go func() {
		res, err := xuExportVideo(cfg, func(cur, total int64, msg string) {
			// 进度回调在工作线程：只写共享状态 + PostMessage，绝不直接碰控件。
			d.mu.Lock()
			d.cur, d.total, d.msg = cur, total, msg
			d.mu.Unlock()
			xuPostMessage(d.hwnd, xuWMAppExport, 0, 0)
		}, &d.cancelFlag)
		d.mu.Lock()
		d.resErr, d.resEncoder, d.resFrames = err, res.Encoder, res.Frames
		// 成功时 res.Path 是改名后的真实路径；失败时保留用户输入的路径用于提示。
		d.resPath = res.Path
		if d.resPath == "" {
			d.resPath = path
		}
		d.finished = true
		d.mu.Unlock()
		xuPostMessage(d.hwnd, xuWMAppExportEnd, 0, 0)
	}()
}

// refreshProgress 在界面线程刷新进度条与状态文字。
func (d *xuExportDlg) refreshProgress() {
	d.mu.Lock()
	cur, total, msg := d.cur, d.total, d.msg
	d.mu.Unlock()
	// 进度条用千分比，避免 16 位上限问题。
	permille := int64(0)
	if total > 0 {
		permille = cur * 1000 / total
	}
	if permille > 1000 {
		permille = 1000
	}
	xuSendMessage(d.hProgress, xuPBMSetPos, uintptr(permille), 0)
	xuSetWindowText(d.hState, msg)
}

// onFinished 导出结束：恢复控件、弹结果提示。
func (d *xuExportDlg) onFinished() {
	d.mu.Lock()
	err := d.resErr
	enc, frames, path := d.resEncoder, d.resFrames, d.resPath
	d.mu.Unlock()
	d.running = false
	// 恢复控件可用性。
	xuEnableWindow(d.hStart, true)
	xuEnableWindow(d.hPath, true)
	xuEnableWindow(d.hBrowse, true)
	xuEnableWindow(d.hEnc, true)
	xuEnableWindow(d.hContainer, true)
	xuEnableWindow(d.hFps, true)
	xuEnableWindow(d.hCols, true)
	xuEnableWindow(d.hQuality, true)
	xuEnableWindow(d.hGPU, true)
	xuEnableWindow(d.hAudio, true)
	xuEnableWindow(d.hFill, true)
	xuEnableWindow(d.hLocate, true)
	xuSetWindowText(d.hStart, "开始导出")
	xuSetWindowText(d.hClose, "关闭")
	switch {
	case err == nil:
		// 成功：进度条拉满，提示实际文件名（可能因为防覆盖加了 _1）。
		xuSendMessage(d.hProgress, xuPBMSetPos, 1000, 0)
		final := path
		xuSetWindowText(d.hState, fmt.Sprintf("导出完成：%s（%d 帧，编码器 %s）", filepath.Base(final), frames, enc))
		xuMessageBox(d.hwnd, fmt.Sprintf("导出完成。\n文件：%s\n帧数：%d\n编码器：%s\n\n（如果同名文件已存在，程序已自动改名，绝不会覆盖旧文件。）",
			final, frames, enc), "导出完成", xuMBOk|xuMBIconInfo)
	case err == xuErrCancelled:
		xuSetWindowText(d.hState, "已取消导出，临时文件已清理。")
		xuMessageBox(d.hwnd, "已取消导出。\n临时文件与半成品已清理，目标目录不会留下残缺视频。",
			"已取消", xuMBOk|xuMBIconInfo)
	default:
		xuSetWindowText(d.hState, "导出失败："+err.Error())
		xuMessageBox(d.hwnd, "导出失败：\n"+err.Error()+"\n\n提示：长视频导出会校验帧数与时长，任何不完整的结果都会被判失败并删除，不会报告“已完成”。",
			"导出失败", xuMBOk|xuMBIconErr)
	}
}

// xuSetFocus 是 SetFocus 的封装（返回旧焦点，忽略）。
func xuSetFocus(hwnd uintptr) {
	xuProcSetFocus.Call(hwnd)
}

// xuCaptureWindowToPNG 抓取主窗口客户区并保存 PNG（--ui-snapshot 用，也方便核对界面）。
func xuCaptureWindowToPNG(hwnd uintptr, path string) error {
	cw, ch := xuGetClientRect(hwnd)
	if cw <= 0 || ch <= 0 {
		return fmt.Errorf("窗口尺寸异常")
	}
	// 0) 先强制“无效 + 立即重绘所有子窗口”，否则 BitBlt 可能抓到刚被覆盖的旧像素（画面撕裂）。
	//    RDW_INVALIDATE(0x1) | RDW_ALLCHILDREN(0x80) | RDW_UPDATENOW(0x100)。
	xuProcRedrawWindow.Call(hwnd, 0, 0, uintptr(0x0001|0x0080|0x0100))
	// 给 DWM 一点时间把这一帧合成好，再抓图。
	time.Sleep(120 * time.Millisecond)
	// 1) 取窗口 DC，建兼容内存 DC 与位图，把画面 BitBlt 过来。
	srcDC, _, _ := xuProcGetDC.Call(hwnd)
	if srcDC == 0 {
		return fmt.Errorf("无法获取窗口 DC")
	}
	memDC, _, _ := xuProcCreateCompatibleDC.Call(srcDC)
	bmp, _, _ := xuProcCreateCompatibleBmp.Call(srcDC, uintptr(cw), uintptr(ch))
	xuProcSelectObject.Call(memDC, bmp)
	xuProcBitBlt.Call(memDC, 0, 0, uintptr(cw), uintptr(ch), srcDC, 0, 0, xuSRCCOPY)
	// 2) 用 GetDIBits 把位图取成 32 位 BGRA（负高度 = 自上而下）。
	bmi := xuBitmapInfo{Header: xuBitmapInfoHeader{
		Size: uint32(unsafe.Sizeof(xuBitmapInfoHeader{})), Width: cw, Height: -ch,
		Planes: 1, BitCount: 32, Compression: 0, SizeImage: uint32(cw * ch * 4),
	}}
	buf := make([]byte, cw*ch*4)
	xuProcGetDIBits.Call(memDC, bmp, 0, uintptr(ch), uintptr(unsafe.Pointer(&buf[0])),
		uintptr(unsafe.Pointer(&bmi)), xuDIBRGBColors)
	// 3) 释放 GDI 对象（顺序：先恢复原对象再删，避免泄漏）。
	xuProcDeleteDC.Call(memDC)
	xuProcDeleteObject.Call(bmp)
	xuProcReleaseDC.Call(hwnd, srcDC)
	// 4) BGRA → RGB 后存 PNG。
	pix := make([]byte, cw*ch*3)
	n := int(cw * ch)
	for i := 0; i < n; i++ {
		pix[i*3] = buf[i*4+2]
		pix[i*3+1] = buf[i*4+1]
		pix[i*3+2] = buf[i*4]
	}
	return xuSavePNG(pix, int(cw), int(ch), path)
}
