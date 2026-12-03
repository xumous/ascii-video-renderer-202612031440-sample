//go:build windows

// 徐某 ASCII 视频渲染器 —— 主界面（纯 Win32 原生控件 + GDI 自绘画布）。
//
// 界面对齐 SPEC 第 5 节：
//   - 顶部菜单：文件 / 播放 / 视图 / 帮助；
//   - 左侧画布：黑底、等比最大填充、空状态提示、支持拖入文件；
//   - 右侧控制面板：打开、播放/暂停、停止、保存 PNG、导出视频、导出 TXT、
//     列数滑块(10~800)、帧率(1~60)、音量(0~100)、背景填充、循环、版本说明、提示；
//   - 底部状态栏：左=操作提示，右=“列×行 · 字符 4×8 px · 输出 W×H · 徐某”。
//
// 全部控件都是 Windows 自带类（BUTTON / STATIC / EDIT / COMBOBOX /
// msctls_trackbar32 / msctls_progress32 / msctls_statusbar32），默认系统样式。
package main

import (
	"fmt"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// 控件与菜单 ID：WM_COMMAND 的低 16 位就是这个 ID。
const (
	xuIDOpen        = 1001 // 打开视频/图片
	xuIDPlay        = 1002 // 播放/暂停
	xuIDStop        = 1003 // 停止
	xuIDSavePNG     = 1004 // 保存当前字符画
	xuIDExportVideo = 1005 // 导出字符视频
	xuIDExportText  = 1006 // 导出 TXT
	xuIDColumns     = 1010 // 列数滑块
	xuIDColumnsText = 1011 // 列数数值标签
	xuIDFps         = 1012 // 帧率滑块
	xuIDFpsText     = 1013 // 帧率标签
	xuIDVolume      = 1014 // 音量滑块
	xuIDVolumeText  = 1015 // 音量标签
	xuIDFill        = 1016 // 背景颜色填充复选框
	xuIDLoop        = 1017 // 循环播放复选框
	xuIDVersion     = 1018 // 版本说明
	xuIDHint        = 1019 // 操作提示
	xuIDDivider     = 1020 // 分隔线
	xuIDStatusLeft  = 1021 // 状态栏左段（操作提示）
	xuIDStatusRight = 1022 // 状态栏右段（列×行 · 输出尺寸 · 徐某）
	xuIDCanvas      = 1030 // 画布

	xuIDMenuOpen        = 2001 // 文件-打开
	xuIDMenuSavePNG     = 2002 // 文件-保存当前字符画
	xuIDMenuExportVideo = 2003 // 文件-导出字符视频
	xuIDMenuExportText  = 2004 // 文件-导出 TXT
	xuIDMenuExit        = 2005 // 文件-退出
	xuIDMenuPlay        = 2010 // 播放-播放/暂停
	xuIDMenuStop        = 2011 // 播放-停止
	xuIDMenuPanel       = 2020 // 视图-控制面板显隐
	xuIDMenuAbout       = 2030 // 帮助-关于

	xuIDTimerReload = 1  // 定时器：列数改变后延迟重启解码
	xuIDSnapTimer   = 99 // 定时器：--ui-snapshot 截图用
)

// xuSnapRequest 是 --ui-snapshot 的截图请求（界面起来后按这个路径存 PNG）。
type xuSnapRequest struct {
	outPath string // 输出 PNG 路径
	columns int    // 截图时使用的列数
}

// xuSnapPending 非 nil 表示当前是“截图模式”，窗口画好后截图并自动退出。
var xuSnapPending *xuSnapRequest

// 布局尺寸（96 DPI 下的逻辑像素，真正创建控件时乘 DPI 系数）。
const (
	xuPanelWidth   = 268 // 右侧控制面板宽度
	xuPanelPad     = 12  // 面板内边距
	xuButtonH      = 32  // 普通按钮高度
	xuRowGap       = 8   // 行间距
	xuBlockGap     = 12  // 段落间距
	xuStatusHeight = 26  // 状态栏高度
)

// 两个窗口过程回调必须保存在全局变量里，否则会被 GC 回收导致窗口过程变成野指针。
var (
	xuMainWndProcPtr   = syscall.NewCallback(xuMainWndProc)
	xuCanvasWndProcPtr = syscall.NewCallback(xuCanvasWndProc)
)

// xuGui 是全局唯一的应用实例（Win32 窗口过程是 C 回调，拿不到 Go 的闭包上下文，只能走全局）。
var xuGui *xuApp

// xuApp 保存整个界面状态。
type xuApp struct {
	hwnd           uintptr // 主窗口
	hCanvas        uintptr // 画布子窗口
	hStatusL       uintptr // 状态栏左段
	hStatusR       uintptr // 状态栏右段
	hStatusBarLine uintptr // 状态栏上方的分隔线
	// 字体：普通 9pt、加粗 9pt（标题）。
	hFont     uintptr
	hFontBold uintptr
	// 右侧面板控件。
	hOpen, hPlay, hStop, hSave, hExport, hText uintptr
	hCols, hColsText                           uintptr
	hFps, hFpsText                             uintptr
	hVol, hVolText                             uintptr
	hFill, hLoop, hVersion, hHint, hDivider    uintptr
	// 业务状态。
	columns        int          // 字符列数
	fps            int          // 帧率
	volume         int          // 音量
	fillBackground bool         // 背景颜色填充
	loopEnabled    bool         // 循环播放
	panelVisible   bool         // 控制面板是否显示
	player         *xuPlayer    // 播放引擎
	mediaPath      string       // 当前视频路径（导出视频用）
	info           xuMediaInfo  // 当前媒体信息
	imagePath      string       // 当前图片路径
	imagePix       []byte       // 当前图片的 RGB 像素（导出 TXT 时重新排版用）
	imageW, imageH int          // 图片尺寸
	lastGrid       []byte       // 最近一次渲染用的字符网格（TXT 导出用）
	gridCols       int          // 上面网格的列数
	gridRows       int          // 上面网格的行数
	pausedPos      float64      // 暂停时的播放位置（秒），继续播放从这里开始
	streamCols     int          // 当前解码流使用的列数
	streamFps      int          // 当前解码流使用的帧率
	scale          float64      // DPI 缩放系数
	statusLeft     string       // 状态栏左侧文字
	exportDlg      *xuExportDlg // 导出对话框（同一时刻只允许一个）
	// 画布位图（BGRA，给 StretchDIBits 用）。用互斥锁保护：写帧在工作线程，画图在界面线程。
	mu       sync.Mutex
	bgra     []byte
	bmpW     int
	bmpH     int
	hasFrame bool
	// 最近一帧的 RGB 原始像素（保存 PNG 时直接写它，避免再从 BGRA 转回去）。
	lastRGB []byte
	lastW   int
	lastH   int
}

// xuRunGui 创建窗口并进入消息循环；返回进程退出码。
func xuRunGui(startPath string) int {
	// 0) 关键一步：把当前 goroutine 绑定到固定的 OS 线程。
	// 为什么必须有这一行：Win32 的窗口有“线程亲和性”——窗口由哪个线程创建，它的消息就
	// 只能由那个线程处理。Go 的 goroutine 默认会在线程间迁移，一旦迁移，SendMessage 给
	// 自己创建的控件就会一直等原线程处理消息（原线程又不在跑消息循环），表现为界面假死。
	// 这是 Go 写 Win32 界面最经典的坑，必须一开始就 LockOSThread。
	runtime.LockOSThread()
	// 1) 先解码图集，出错要第一时间告诉用户（否则画面全花）。
	xuInitAtlas()
	if xuAtlasErr != nil {
		xuMessageBox(0, "字符图集加载失败："+xuAtlasErr.Error(), xuAppTitle, xuMBOk|xuMBIconErr)
		return 1
	}
	// 2) 声明 DPI 感知，避免高 DPI 下整窗被系统拉伸变模糊。
	xuProcSetProcessDPIAware.Call()
	// 3) 初始化通用控件（滑块、进度条、状态栏都在 comctl32 里）。
	xuProcInitCommonControls.Call()
	// 4) 注册窗口类。
	if err := xuRegisterClasses(); err != nil {
		xuMessageBox(0, err.Error(), xuAppTitle, xuMBOk|xuMBIconErr)
		return 1
	}
	// 5) 建应用对象。
	a := &xuApp{
		columns:        300,  // 默认 300 列，与原版一致
		fps:            24,   // 默认 24 fps
		volume:         50,   // 默认音量 50
		fillBackground: true, // 默认开启背景颜色填充
		loopEnabled:    true, // 默认循环播放
		panelVisible:   true,
		scale:          1.0,
	}
	xuGui = a
	// 6) 按 DPI 创建字体：高度为负表示“字符高度”，9pt ≈ 12px。
	a.scale = xuDpiScale()
	px := int32(math.Round(-12 * a.scale))
	a.hFont = xuCreateFont(px, false)
	a.hFontBold = xuCreateFont(px, true)
	// 7) 建主窗口：初始 1360x880（按 DPI 放大），居中显示。
	//    为什么窗口尺寸也要乘 DPI：控件尺寸和字体都按 DPI 放大了，窗口若还按 96DPI 的
	//    1360x880 创建，150% 缩放下右侧面板就会装不下、文字被裁掉。
	sw, _, _ := xuProcGetSystemMetrics.Call(0) // SM_CXSCREEN
	sh, _, _ := xuProcGetSystemMetrics.Call(1) // SM_CYSCREEN
	winW := int32(math.Round(1360 * a.scale))
	winH := int32(math.Round(880 * a.scale))
	// 但要保证不超出屏幕：小屏/高 DPI 下按屏幕的 92% 收口。
	if maxW := int32(float64(sw) * 0.92); winW > maxW {
		winW = maxW
	}
	if maxH := int32(float64(sh) * 0.90); winH > maxH {
		winH = maxH
	}
	x := (int32(sw) - winW) / 2
	y := (int32(sh) - winH) / 2
	a.hwnd = xuCreateWindowEx(0, "xuMainWindowClass", xuAppTitle,
		xuWSOverlappedWindow|xuWSClipChildren,
		x, y, winW, winH, 0, 0)
	if a.hwnd == 0 {
		xuMessageBox(0, "主窗口创建失败", xuAppTitle, xuMBOk|xuMBIconErr)
		return 1
	}
	// 8) 播放引擎：帧回调里渲染字符画，结束回调里做循环播放。
	a.player = xuNewPlayer(a.onPlayerFrame, a.onPlayerEnd)
	// 9) 菜单与子控件。
	a.createMenu()
	a.createControls()
	// 10) 允许拖放：主窗口和画布都要设，否则拖到画布上没反应。
	xuProcDragAcceptFiles.Call(a.hwnd, 1)
	xuProcDragAcceptFiles.Call(a.hCanvas, 1)
	// 11) 显示窗口并做第一次布局。
	xuShowWindow(a.hwnd, xuSWShow)
	xuProcUpdateWindow.Call(a.hwnd)
	a.layout()
	a.updateStatus()
	// 12) 命令行带了文件就直接打开（双击关联文件的场景）。
	if startPath != "" {
		a.openPath(startPath)
	}
	// 12.1) 截图模式：先按请求的列数重排，再挂一个 1.2 秒定时器（等界面画稳）后抓图退出。
	if xuSnapPending != nil {
		if xuSnapPending.columns > 0 {
			a.columns = xuClampStdColumns(xuSnapPending.columns)
			xuSendMessage(a.hCols, xuTBMSetPos, 1, uintptr(a.columns))
			xuSetWindowText(a.hColsText, fmt.Sprintf("字符列数：%d", a.columns))
			a.rerenderCurrent()
			a.updateStatus()
		}
		xuProcSetTimer.Call(a.hwnd, uintptr(xuIDSnapTimer), 1200, 0)
	}
	// 13) 消息循环：GetMessage 返回 0 表示收到 WM_QUIT。
	var msg xuMsg
	for {
		r, _, _ := xuProcGetMessageW.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
		if int32(r) <= 0 {
			break
		}
		// 快捷键在派发前拦截：菜单加速键表要额外建资源，这里用消息循环判断更直接。
		if msg.Message == xuWMKeyDown && a.handleKey(uintptr(msg.WParam)) {
			continue
		}
		xuProcTranslateMessage.Call(uintptr(unsafe.Pointer(&msg)))
		xuProcDispatchMessageW.Call(uintptr(unsafe.Pointer(&msg)))
	}
	return 0
}

// xuRegisterClasses 注册主窗口与画布两个窗口类。
func xuRegisterClasses() error {
	hInst := xuModuleHandle()
	cursor := xuLoadArrowCursor()
	// 主窗口类：背景用系统“按钮面”色，子控件区域由 WS_CLIPCHILDREN 裁掉，减少闪烁。
	wc := xuWndClassExW{
		LpfnWndProc:   xuMainWndProcPtr,
		HInstance:     hInst,
		HCursor:       cursor,
		HbrBackground: xuColorBtnFace + 1, // 系统色索引 +1 表示“用系统画刷”
		LpszClassName: xuU16("xuMainWindowClass"),
	}
	if xuRegisterClassEx(&wc) == 0 {
		return fmt.Errorf("注册主窗口类失败")
	}
	// 画布类：背景我们自己填黑，所以 hbrBackground 留空并在 WM_ERASEBKGND 里返回 1。
	wc2 := xuWndClassExW{
		LpfnWndProc:   xuCanvasWndProcPtr,
		HInstance:     hInst,
		HCursor:       cursor,
		HbrBackground: 0,
		LpszClassName: xuU16("xuCanvasClass"),
	}
	if xuRegisterClassEx(&wc2) == 0 {
		return fmt.Errorf("注册画布窗口类失败")
	}
	return nil
}

// createMenu 建立顶部菜单栏（文件 / 播放 / 视图 / 帮助）。
func (a *xuApp) createMenu() {
	mainMenu, _, _ := xuProcCreateMenu.Call()
	// ---- 文件 ----
	fileMenu, _, _ := xuProcCreatePopupMenu.Call()
	xuAppendMenu(fileMenu, xuMFString, xuIDMenuOpen, "打开视频/图片(&O)\tCtrl+O")
	xuAppendMenu(fileMenu, xuMFString, xuIDMenuSavePNG, "保存当前字符画(&S)\tCtrl+S")
	xuAppendMenu(fileMenu, xuMFString, xuIDMenuExportVideo, "导出字符视频(&E)\tCtrl+E")
	xuAppendMenu(fileMenu, xuMFString, xuIDMenuExportText, "导出 TXT(&T)\tCtrl+T")
	xuAppendMenu(fileMenu, xuMFSeparator, 0, "")
	xuAppendMenu(fileMenu, xuMFString, xuIDMenuExit, "退出(&Q)\tCtrl+Q")
	xuAppendMenu(mainMenu, xuMFPopup, fileMenu, "文件(&F)")
	// ---- 播放 ----
	playMenu, _, _ := xuProcCreatePopupMenu.Call()
	xuAppendMenu(playMenu, xuMFString, xuIDMenuPlay, "播放/暂停\t空格")
	xuAppendMenu(playMenu, xuMFString, xuIDMenuStop, "停止")
	xuAppendMenu(mainMenu, xuMFPopup, playMenu, "播放(&P)")
	// ---- 视图 ----
	viewMenu, _, _ := xuProcCreatePopupMenu.Call()
	xuAppendMenu(viewMenu, xuMFString|xuMFChecked, xuIDMenuPanel, "控制面板")
	xuAppendMenu(mainMenu, xuMFPopup, viewMenu, "视图(&V)")
	// ---- 帮助 ----
	helpMenu, _, _ := xuProcCreatePopupMenu.Call()
	xuAppendMenu(helpMenu, xuMFString, xuIDMenuAbout, "关于(&A)")
	xuAppendMenu(mainMenu, xuMFPopup, helpMenu, "帮助(&H)")
	// 把菜单装到窗口上并重画菜单栏。
	xuProcSetMenu.Call(a.hwnd, mainMenu)
	xuProcDrawMenuBar.Call(a.hwnd)
}

// xuAppendMenu 追加菜单项；text 为 nil 表示分隔线。
func xuAppendMenu(menu uintptr, flags uint32, id uintptr, text string) {
	var p *uint16
	if text != "" {
		p = xuU16(text)
	}
	xuProcAppendMenuW.Call(menu, uintptr(flags), id, uintptr(unsafe.Pointer(p)))
}

// createControls 创建全部子控件（画布、面板控件、状态栏）。
func (a *xuApp) createControls() {
	s := a.scale
	// sc 把逻辑像素换算成当前 DPI 下的实际像素。
	sc := func(v int) int32 { return int32(math.Round(float64(v) * s)) }
	// 画布：自绘窗口，位置在 layout() 里算。
	a.hCanvas = xuCreateWindowEx(0, "xuCanvasClass", "",
		xuWSChild|xuWSVisible, 0, 0, 10, 10, a.hwnd, xuIDCanvas)
	// ---- 右侧面板按钮 ----
	a.hOpen = a.newButton("打开视频 / 图片", xuIDOpen, 0, 0, 10, xuButtonH)
	a.hPlay = a.newButton("播放", xuIDPlay, 0, 0, 10, xuButtonH)
	a.hStop = a.newButton("停止", xuIDStop, 0, 0, 10, xuButtonH)
	a.hSave = a.newButton("保存 PNG", xuIDSavePNG, 0, 0, 10, xuButtonH)
	a.hText = a.newButton("导出 TXT", xuIDExportText, 0, 0, 10, xuButtonH)
	a.hExport = a.newButton("导出字符视频…", xuIDExportVideo, 0, 0, 10, xuButtonH+2)
	// ---- 分隔线 ----
	a.hDivider = xuCreateWindowEx(0, "STATIC", "", xuWSChild|xuWSVisible|xuSSEtechedHorz,
		0, 0, 10, 2, a.hwnd, xuIDDivider)
	// ---- 列数 ----
	a.hColsText = a.newLabel("字符列数：300", xuIDColumnsText, false)
	a.hCols = xuCreateWindowEx(0, "msctls_trackbar32", "",
		xuWSChild|xuWSVisible|xuWSTabStop|xuTBSHorz|xuTBSAutoTicks,
		0, 0, 10, sc(28), a.hwnd, xuIDColumns)
	xuSetFont(a.hCols, a.hFont)
	xuSendMessage(a.hCols, xuTBMSetRange, 1, xuMakeLong(xuMinColumns, xuMaxColumns))
	xuSendMessage(a.hCols, xuTBMSetTicFreq, 50, 0) // 每 50 列一个刻度
	xuSendMessage(a.hCols, xuTBMSetLineSize, 5, 0)
	xuSendMessage(a.hCols, xuTBMSetPageSize, 50, 0)
	xuSendMessage(a.hCols, xuTBMSetPos, 1, uintptr(a.columns))
	// ---- 帧率 ----
	a.hFpsText = a.newLabel("帧率 fps：24", xuIDFpsText, false)
	a.hFps = xuCreateWindowEx(0, "msctls_trackbar32", "",
		xuWSChild|xuWSVisible|xuWSTabStop|xuTBSHorz|xuTBSAutoTicks,
		0, 0, 10, sc(28), a.hwnd, xuIDFps)
	xuSetFont(a.hFps, a.hFont)
	xuSendMessage(a.hFps, xuTBMSetRange, 1, xuMakeLong(1, 60))
	xuSendMessage(a.hFps, xuTBMSetTicFreq, 10, 0)
	xuSendMessage(a.hFps, xuTBMSetPos, 1, uintptr(a.fps))
	// ---- 音量 ----
	a.hVolText = a.newLabel("音量：50", xuIDVolumeText, false)
	a.hVol = xuCreateWindowEx(0, "msctls_trackbar32", "",
		xuWSChild|xuWSVisible|xuWSTabStop|xuTBSHorz|xuTBSAutoTicks,
		0, 0, 10, sc(28), a.hwnd, xuIDVolume)
	xuSetFont(a.hVol, a.hFont)
	xuSendMessage(a.hVol, xuTBMSetRange, 1, xuMakeLong(0, 100))
	xuSendMessage(a.hVol, xuTBMSetTicFreq, 20, 0)
	xuSendMessage(a.hVol, xuTBMSetPos, 1, uintptr(a.volume))
	// ---- 复选框 ----
	a.hFill = xuCreateWindowEx(0, "BUTTON", "背景颜色填充",
		xuWSChild|xuWSVisible|xuWSTabStop|xuBSAutoCheckBox,
		0, 0, 10, sc(22), a.hwnd, xuIDFill)
	xuSetFont(a.hFill, a.hFont)
	xuCheckBoxSet(a.hFill, a.fillBackground)
	a.hLoop = xuCreateWindowEx(0, "BUTTON", "循环播放",
		xuWSChild|xuWSVisible|xuWSTabStop|xuBSAutoCheckBox,
		0, 0, 10, sc(22), a.hwnd, xuIDLoop)
	xuSetFont(a.hLoop, a.hFont)
	xuCheckBoxSet(a.hLoop, a.loopEnabled)
	// ---- 版本说明与提示 ----
	a.hVersion = a.newLabel("版本："+xuVersionName+"\n逐帧 ffmpeg 解码 · 视频/TXT 导出\n长视频帧数 + 时长双重校验\n作者：徐某", xuIDVersion, false)
	a.hHint = a.newLabel("提示：拖入视频或图片即可打开\nCtrl+O 打开 · 空格 播放/暂停", xuIDHint, false)
	// ---- 状态栏：两段静态文本（左=操作提示，右=列×行 · 输出尺寸 · 徐某）----
	// 为什么不用 msctls_statusbar32：通用状态栏在“消息循环尚未开始”时被 SendMessage 设文字
	// 会卡住主线程；两个 STATIC 只用 WM_SETTEXT，最稳，视觉上也完全符合系统样式。
	a.hStatusBarLine = xuCreateWindowEx(0, "STATIC", "", xuWSChild|xuWSVisible|xuSSEtechedHorz,
		0, 0, 10, 2, a.hwnd, xuIDStatusRight+100)
	a.hStatusL = xuCreateWindowEx(0, "STATIC", "就绪",
		xuWSChild|xuWSVisible|xuSSLeft|xuSSNoPrefix, 0, 0, 10, 10, a.hwnd, xuIDStatusLeft)
	xuSetFont(a.hStatusL, a.hFont)
	a.hStatusR = xuCreateWindowEx(0, "STATIC", "徐某",
		xuWSChild|xuWSVisible|xuSSRight|xuSSNoPrefix, 0, 0, 10, 10, a.hwnd, xuIDStatusRight)
	xuSetFont(a.hStatusR, a.hFont)
}

// newButton 创建一个按钮控件并设置字体。
func (a *xuApp) newButton(text string, id uintptr, x, y, w, h int) uintptr {
	hh := xuCreateWindowEx(0, "BUTTON", text,
		xuWSChild|xuWSVisible|xuWSTabStop, int32(x), int32(y),
		int32(math.Round(float64(w)*a.scale)), int32(math.Round(float64(h)*a.scale)), a.hwnd, id)
	xuSetFont(hh, a.hFont)
	return hh
}

// newLabel 创建一个静态文本标签（SS_LEFT 会自动换行，多行说明文字正好用它）。
func (a *xuApp) newLabel(text string, id uintptr, bold bool) uintptr {
	hh := xuCreateWindowEx(0, "STATIC", text,
		xuWSChild|xuWSVisible|xuSSLeft, 0, 0, 10, 10, a.hwnd, id)
	if bold {
		xuSetFont(hh, a.hFontBold)
	} else {
		xuSetFont(hh, a.hFont)
	}
	return hh
}

// layout 按当前客户区大小重新摆放所有控件（窗口缩放时调用）。
func (a *xuApp) layout() {
	if a.hwnd == 0 || a.hCanvas == 0 {
		return
	}
	sc := func(v int) int32 { return int32(math.Round(float64(v) * a.scale)) }
	cw, ch := xuGetClientRect(a.hwnd)
	if cw <= 0 || ch <= 0 {
		return
	}
	// 状态栏占底部一条，画布与面板占剩下的高度。
	sbH := sc(xuStatusHeight)
	bodyH := ch - sbH
	if bodyH < 10 {
		bodyH = 10
	}
	// 状态栏：上方一条 1px 分隔线，下面两段文字（左提示、右信息）。
	xuMoveWindow(a.hStatusBarLine, 0, bodyH, cw, sc(2))
	textH := sbH - sc(4)
	textY := bodyH + sc(3)
	leftW := int32(float64(cw) * 0.62)
	xuMoveWindow(a.hStatusL, sc(8), textY, leftW-sc(8), textH)
	xuMoveWindow(a.hStatusR, leftW, textY, cw-leftW-sc(8), textH)
	// 面板宽度：隐藏时为 0，画布铺满。
	panelW := int32(0)
	if a.panelVisible {
		panelW = sc(xuPanelWidth)
	}
	canvasW := cw - panelW
	if canvasW < 10 {
		canvasW = 10
	}
	xuMoveWindow(a.hCanvas, 0, 0, canvasW, bodyH)
	if !a.panelVisible {
		return
	}
	// 面板内控件统一从右往左排：px 是面板左边界的 x 坐标。
	px := cw - panelW + sc(xuPanelPad)
	pw := panelW - sc(xuPanelPad)*2
	y := int32(sc(10))
	// 打开
	xuMoveWindow(a.hOpen, px, y, pw, sc(xuButtonH))
	y += sc(xuButtonH) + sc(xuRowGap)
	// 播放 / 停止（各占一半）
	half := (pw - sc(8)) / 2
	xuMoveWindow(a.hPlay, px, y, half, sc(xuButtonH))
	xuMoveWindow(a.hStop, px+half+sc(8), y, half, sc(xuButtonH))
	y += sc(xuButtonH) + sc(xuRowGap)
	// 保存 PNG / 导出 TXT
	xuMoveWindow(a.hSave, px, y, half, sc(xuButtonH))
	xuMoveWindow(a.hText, px+half+sc(8), y, half, sc(xuButtonH))
	y += sc(xuButtonH) + sc(xuRowGap)
	// 导出视频（整行，稍高一点更醒目）
	xuMoveWindow(a.hExport, px, y, pw, sc(xuButtonH+2))
	y += sc(xuButtonH+2) + sc(xuBlockGap)
	// 分隔线
	xuMoveWindow(a.hDivider, px, y, pw, sc(2))
	y += sc(2) + sc(xuBlockGap)
	// 列数
	xuMoveWindow(a.hColsText, px, y, pw, sc(20))
	y += sc(20)
	xuMoveWindow(a.hCols, px, y, pw, sc(28))
	y += sc(28) + sc(2)
	// 帧率
	xuMoveWindow(a.hFpsText, px, y, pw, sc(20))
	y += sc(20)
	xuMoveWindow(a.hFps, px, y, pw, sc(28))
	y += sc(28) + sc(2)
	// 音量
	xuMoveWindow(a.hVolText, px, y, pw, sc(20))
	y += sc(20)
	xuMoveWindow(a.hVol, px, y, pw, sc(28))
	y += sc(28) + sc(xuBlockGap)
	// 复选框
	xuMoveWindow(a.hFill, px, y, pw/2, sc(22))
	xuMoveWindow(a.hLoop, px+pw/2, y, pw/2, sc(22))
	y += sc(22) + sc(xuBlockGap)
	// 版本说明：多行 STATIC，高度给足；剩余空间越大越好。
	xuMoveWindow(a.hVersion, px, y, pw, sc(100))
	y += sc(100) + sc(xuBlockGap)
	// 提示文字紧跟在版本说明下方：STATIC 的文字有垂直居中，靠底部锚定容易被状态栏盖住，
	// 所以这里用“顺序排布 + 越界兜底”的方式，保证任何窗口高度下都完整可见。
	hintH := sc(54)
	hintY := y
	if hintY+hintH > bodyH-sc(4) {
		hintY = bodyH - hintH - sc(4)
	}
	if hintY < y {
		hintY = y
	}
	xuMoveWindow(a.hHint, px, hintY, pw, hintH)
}

// updateStatus 刷新状态栏两段文字。
func (a *xuApp) updateStatus() {
	if a.hStatusL == 0 || a.hStatusR == 0 {
		return
	}
	left := a.statusLeft
	if left == "" {
		left = "就绪：把视频或图片拖入窗口，或点击右侧“打开视频 / 图片”"
	}
	xuSetWindowText(a.hStatusL, left)
	// 右段：列×行 · 字符 4×8 px · 输出 W×H · 徐某
	rows := 0
	if a.info.Width > 0 {
		rows = xuRowCount(a.info.Width, a.info.Height, a.columns, xuCellW, xuCellH)
	}
	right := fmt.Sprintf("%d 列 × %d 行 · 字符 4×8 px", a.columns, rows)
	a.mu.Lock()
	bw, bh, has := a.bmpW, a.bmpH, a.hasFrame
	a.mu.Unlock()
	if has {
		right = fmt.Sprintf("%d 列 × %d 行 · 字符 4×8 px · 输出 %d×%d · 徐某", a.columns, rows, bw, bh)
	} else {
		right += " · 徐某"
	}
	xuSetWindowText(a.hStatusR, right)
}

// xuMainWndProc 主窗口过程。
func xuMainWndProc(hwnd, msg, wparam, lparam uintptr) uintptr {
	a := xuGui
	switch msg {
	case xuWMSize:
		// 窗口改变大小时重新摆放控件。
		if a != nil {
			a.layout()
		}
		return 0
	case xuWMEraseBkgnd:
		// 主窗口必须让系统用“窗口类背景画刷”擦除：否则控件之间的缝隙会残留桌面壁纸
		// （自己返回 1 又没真的填背景，就会出现脏影）。
		return xuDefWindowProc(hwnd, msg, wparam, lparam)
	case xuWMPaint:
		// 主窗口自身没有内容，只需要把背景刷成系统面色，然后结束绘制。
		var ps xuPaintStruct
		xuProcBeginPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
		xuFillRectColor(ps.Hdc, &ps.RcPaint, xuRGB(240, 240, 240))
		xuProcEndPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
		return 0
	case xuWMCommand:
		if a != nil {
			a.onCommand(xuLoword(wparam), xuHiword(wparam))
		}
		return 0
	case xuWMHScroll:
		// 三个滑块共用这个处理：直接重新读取三个值即可。
		if a != nil {
			a.onHScroll()
		}
		return 0
	case xuWMTimer:
		if a != nil {
			switch wparam {
			case xuIDTimerReload:
				a.applyPendingColumns()
			case xuIDSnapTimer:
				a.doTimerSnapshot()
			}
		}
		return 0
	case xuWMDropFiles:
		if a != nil {
			a.onDrop(wparam)
		}
		return 0
	case xuWMAppLoop:
		// 播放到结尾：按“循环播放”开关决定是否重头再来。
		if a != nil {
			a.onPlayerEndLoop()
		}
		return 0
	case xuWMClose:
		if a != nil {
			a.shutdown()
		}
		xuProcDestroyWindow.Call(hwnd)
		return 0
	case xuWMDestroy:
		xuProcPostQuitMessage.Call(0)
		return 0
	}
	return xuDefWindowProc(hwnd, msg, wparam, lparam)
}

// xuCanvasWndProc 画布窗口过程：只负责画和收帧通知。
func xuCanvasWndProc(hwnd, msg, wparam, lparam uintptr) uintptr {
	switch msg {
	case xuWMPaint:
		var ps xuPaintStruct
		xuProcBeginPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
		if xuGui != nil {
			xuGui.paintCanvas(ps.Hdc)
		}
		xuProcEndPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
		return 0
	case xuWMEraseBkgnd:
		// 画布底色自己填，返回 1 防闪烁。
		return 1
	case xuWMAppFrame:
		// 工作线程只是“通知”有新帧，真正的重绘必须发生在界面线程。
		xuInvalidate(hwnd)
		return 0
	case xuWMDropFiles:
		if xuGui != nil {
			xuGui.onDrop(wparam)
		}
		return 0
	}
	return xuDefWindowProc(hwnd, msg, wparam, lparam)
}

// paintCanvas 把当前字符画等比最大填充画到画布中央；没有内容时画提示文字。
func (a *xuApp) paintCanvas(hdc uintptr) {
	cw, ch := xuGetClientRect(a.hCanvas)
	if cw <= 0 || ch <= 0 || hdc == 0 {
		return
	}
	// 1) 先铺纯黑底（原版就是黑底）。
	rc := xuRect{Left: 0, Top: 0, Right: cw, Bottom: ch}
	xuFillRectColor(hdc, &rc, 0x00000000)
	// 2) 取当前帧（拷贝引用即可，长度不会变；写帧时会整块替换切片，锁内拿到的是稳定快照）。
	a.mu.Lock()
	bgra, bw, bh, has := a.bgra, a.bmpW, a.bmpH, a.hasFrame
	a.mu.Unlock()
	if !has || len(bgra) == 0 || bw <= 0 || bh <= 0 {
		// 空状态：两行居中提示。
		line1 := "把视频或图片拖到这里，或点击右侧“打开视频 / 图片”"
		line2 := "徐某 ASCII 视频渲染器 · 字符 4×8 px · 支持 MP4/MKV/AVI/MOV/WMV/FLV/WEBM"
		tw1 := xuTextWidth(hdc, line1)
		tw2 := xuTextWidth(hdc, line2)
		midY := ch / 2
		xuDrawText(hdc, line1, (cw-tw1)/2, midY-24, xuRGB(200, 200, 200))
		xuDrawText(hdc, line2, (cw-tw2)/2, midY+4, xuRGB(120, 120, 120))
		return
	}
	// 3) 等比缩放到最大填充（不拉伸变形）。
	scale := math.Min(float64(cw)/float64(bw), float64(ch)/float64(bh))
	dw := int32(math.Round(float64(bw) * scale))
	dh := int32(math.Round(float64(bh) * scale))
	dx := (cw - dw) / 2
	dy := (ch - dh) / 2
	// 4) 用 StretchDIBits 直接画内存里的 32 位 BGRA 位图（不需要额外位图对象，最省内存）。
	bmi := xuBitmapInfo{
		Header: xuBitmapInfoHeader{
			Size:        uint32(unsafe.Sizeof(xuBitmapInfoHeader{})),
			Width:       int32(bw),
			Height:      -int32(bh), // 负高度 = 自上而下存储，正好对应 Go 切片的行序
			Planes:      1,
			BitCount:    32,
			Compression: 0, // BI_RGB
			SizeImage:   uint32(len(bgra)),
		},
	}
	// COLORONCOLOR：字符画的每个字符格都是硬边，用最近邻式拉伸最清晰，不会糊成一片。
	xuProcSetStretchBltMode.Call(hdc, xuColorOnColor)
	xuProcStretchDIBits.Call(hdc,
		uintptr(dx), uintptr(dy), uintptr(dw), uintptr(dh),
		0, 0, uintptr(bw), uintptr(bh),
		uintptr(unsafe.Pointer(&bgra[0])),
		uintptr(unsafe.Pointer(&bmi)),
		xuDIBRGBColors, xuSRCCOPY)
}

// setFrame 把一帧 RGB 字符画转成 BGRA 存进画布缓冲，并通知界面重绘。
func (a *xuApp) setFrame(rgb []byte, w, h int) {
	if len(rgb) < w*h*3 || w <= 0 || h <= 0 {
		return
	}
	a.mu.Lock()
	// 复用缓冲，避免每帧申请 6MB 造成 GC 抖动。
	a.bgra = xuRGBToBGRA(rgb, w, h, a.bgra)
	a.bmpW, a.bmpH, a.hasFrame = w, h, true
	// 保存一份 RGB 原始数据：保存 PNG 时直接用它，不用再从 BGRA 反算。
	a.lastRGB = rgb
	a.lastW, a.lastH = w, h
	a.mu.Unlock()
	// 通知画布重绘（跨线程必须用 PostMessage）。
	xuPostMessage(a.hCanvas, xuWMAppFrame, 0, 0)
	// 状态栏右段显示最新的输出尺寸。
	a.updateStatus()
}

// onPlayerFrame 播放线程的帧回调：把 ffmpeg 给的“列×行”网格渲染成字符画。
// 注意：这个函数在工作线程里跑，只能碰加锁的数据和 PostMessage。
func (a *xuApp) onPlayerFrame(grid []byte, cols, rows int) {
	// 记下网格，TXT 导出要用到（加锁保护）。
	a.mu.Lock()
	a.lastGrid = grid
	a.gridCols, a.gridRows = cols, rows
	fill := a.fillBackground
	a.mu.Unlock()
	// 渲染成 RGB 位图。
	pix := xuRenderGrid(grid, cols, rows, fill)
	if pix == nil {
		return
	}
	a.setFrame(pix, cols*xuCellW, rows*xuCellH)
}

// onPlayerEnd 播放线程的“自然结束”回调：请求界面线程决定是否循环。
func (a *xuApp) onPlayerEnd() {
	xuPostMessage(a.hwnd, xuWMAppLoop, 0, 0)
}

// onPlayerEndLoop 界面线程里的循环播放处理。
func (a *xuApp) onPlayerEndLoop() {
	if !a.loopEnabled || a.mediaPath == "" {
		return
	}
	a.statusLeft = "播放结束，循环重新开始 · 徐某"
	a.updateStatus()
	a.player.xuStart(0)
	a.streamCols, a.streamFps = a.columns, a.fps
	a.playButtonText(true)
}

// playButtonText 同步“播放/暂停”按钮上的文字。
func (a *xuApp) playButtonText(playing bool) {
	if a.hPlay == 0 {
		return
	}
	if playing {
		xuSetWindowText(a.hPlay, "暂停")
	} else {
		xuSetWindowText(a.hPlay, "播放")
	}
}

// onCommand 处理菜单与按钮命令。
func (a *xuApp) onCommand(id uint16, notify uint16) {
	// 按钮只关心 BN_CLICKED（0），菜单命令的 notify 也是 0，可以统一处理。
	if notify != 0 && notify != 1 { // 1 = CBN_SELCHANGE，本程序下拉框在导出对话框里单独处理
		return
	}
	switch id {
	case xuIDOpen, xuIDMenuOpen:
		a.cmdOpen()
	case xuIDPlay, xuIDMenuPlay:
		a.cmdTogglePlay()
	case xuIDStop, xuIDMenuStop:
		a.cmdStop()
	case xuIDSavePNG, xuIDMenuSavePNG:
		a.cmdSavePNG()
	case xuIDExportText, xuIDMenuExportText:
		a.cmdExportText()
	case xuIDExportVideo, xuIDMenuExportVideo:
		a.cmdExportVideo()
	case xuIDMenuExit:
		xuPostMessage(a.hwnd, xuWMClose, 0, 0)
	case xuIDMenuPanel:
		a.cmdTogglePanel()
	case xuIDMenuAbout:
		xuMessageBox(a.hwnd, xuAppTitle+"\n版本："+xuVersionName+"\n\n"+xuVersionDetail+
			"\n\nffmpeg："+xuPathOrMissing(xuFindFfmpeg())+"\n\n作者：徐某",
			"关于 · 徐某", xuMBOk|xuMBIconInfo)
	case xuIDFill:
		a.fillBackground = xuCheckBoxGet(a.hFill)
		a.rerenderCurrent()
	case xuIDLoop:
		a.loopEnabled = xuCheckBoxGet(a.hLoop)
	}
}

// xuPathOrMissing 把路径或“未找到”统一成一行提示。
func xuPathOrMissing(p string) string {
	if p == "" {
		return "未找到（请把 ffmpeg.exe 放到程序目录 ffmpeg\\ 下）"
	}
	return p
}

// cmdOpen 打开文件对话框并加载选中的视频/图片。
func (a *xuApp) cmdOpen() {
	p := xuOpenFileDialog(a.hwnd, "打开视频或图片",
		"视频/图片|*.mp4;*.mkv;*.avi;*.mov;*.wmv;*.flv;*.webm;*.m4v;*.mpg;*.mpeg;*.ts;*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.webp|视频文件|*.mp4;*.mkv;*.avi;*.mov;*.wmv;*.flv;*.webm;*.m4v|图片文件|*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.webp|所有文件|*.*|")
	if p != "" {
		a.openPath(p)
	}
}

// openPath 按扩展名决定走图片还是视频。
func (a *xuApp) openPath(path string) {
	if path == "" {
		return
	}
	if xuIsImagePath(path) {
		a.openImage(path)
		return
	}
	a.openVideo(path)
}

// openVideo 打开视频并开始播放。
func (a *xuApp) openVideo(path string) {
	a.imagePath = ""
	a.imagePix = nil
	a.mediaPath = path
	a.pausedPos = 0
	info := a.player.xuOpen(path, a.columns, a.fps, a.volume)
	a.info = info
	if info.Width <= 0 {
		a.statusLeft = "打开失败：" + info.Err
		a.updateStatus()
		xuMessageBox(a.hwnd, "无法打开视频：\n"+info.Err, xuAppTitle, xuMBOk|xuMBIconWarn)
		return
	}
	// 清掉旧画面与旧网格，避免 TXT 导出拿到上一个视频的内容。
	a.mu.Lock()
	a.lastGrid = nil
	a.gridCols, a.gridRows = 0, 0
	a.mu.Unlock()
	a.statusLeft = fmt.Sprintf("已打开：%s（%d×%d，%.1f 秒，%s）",
		filepath.Base(path), info.Width, info.Height, info.Duration, xuAudioDesc(info.HasAudio))
	a.updateStatus()
	if a.player.xuStart(0) {
		a.streamCols, a.streamFps = a.columns, a.fps
		a.playButtonText(true)
	} else {
		a.statusLeft = "打开成功，但视频解码启动失败（检查 ffmpeg 是否可用）"
		a.updateStatus()
	}
}

// xuAudioDesc 把“是否有音频”转成中文描述。
func xuAudioDesc(has bool) string {
	if has {
		return "含音频"
	}
	return "无音频"
}

// openImage 打开静态图片并渲染成字符画。
func (a *xuApp) openImage(path string) {
	// 先停掉正在播放的视频，避免两个画面互相覆盖。
	a.player.xuStop()
	a.playButtonText(false)
	pix, w, h, err := xuLoadImageRGB(path)
	if err != nil {
		a.statusLeft = "打开失败：" + err.Error()
		a.updateStatus()
		xuMessageBox(a.hwnd, "无法打开图片：\n"+err.Error(), xuAppTitle, xuMBOk|xuMBIconWarn)
		return
	}
	a.imagePath = path
	a.imagePix = pix
	a.imageW, a.imageH = w, h
	a.mediaPath = ""
	// 媒体信息用于状态栏显示行列数。
	a.info = xuMediaInfo{Width: w, Height: h}
	// 按当前列数渲染（图片没有帧率概念）。
	a.mu.Lock()
	fill := a.fillBackground
	a.mu.Unlock()
	out, ow, oh := xuRender(pix, w, h, a.columns, xuCellW, xuCellH, fill)
	if out == nil {
		a.statusLeft = "渲染失败：图片尺寸异常"
		a.updateStatus()
		return
	}
	// 图片路径没有网格，TXT 导出时会重新按列数排版。
	a.mu.Lock()
	a.lastGrid = nil
	a.gridCols, a.gridRows = 0, 0
	a.mu.Unlock()
	a.setFrame(out, ow, oh)
	a.updateStatus()
	a.statusLeft = fmt.Sprintf("已打开图片：%s（%d×%d，%d 列）", filepath.Base(path), w, h, a.columns)
	a.updateStatus()
}

// rerenderCurrent 列数/背景填充变化后重画当前内容（不重启解码）。
func (a *xuApp) rerenderCurrent() {
	// 图片：直接重新渲染原图。
	a.mu.Lock()
	pix, iw, ih := a.imagePix, a.imageW, a.imageH
	grid := a.lastGrid
	cols, rows := a.gridCols, a.gridRows
	fill := a.fillBackground
	a.mu.Unlock()
	if pix != nil {
		if out, ow, oh := xuRender(pix, iw, ih, a.columns, xuCellW, xuCellH, fill); out != nil {
			a.setFrame(out, ow, oh)
		}
		return
	}
	// 视频：用最近一帧的网格重画（列数变了网格尺寸对不上，就等下一帧）。
	if grid != nil && cols == a.columns {
		if out := xuRenderGrid(grid, cols, rows, fill); out != nil {
			a.setFrame(out, cols*xuCellW, rows*xuCellH)
		}
	}
}

// cmdTogglePlay 播放 / 暂停切换。
func (a *xuApp) cmdTogglePlay() {
	// 图片没有播放概念，直接提示。
	if a.imagePath != "" {
		a.statusLeft = "当前是静态图片，无需播放"
		a.updateStatus()
		return
	}
	if a.mediaPath == "" {
		a.cmdOpen()
		return
	}
	if a.player.xuIsPlaying() {
		// 暂停：记住位置，下次从这里继续。
		a.pausedPos = a.player.xuPause()
		a.playButtonText(false)
		a.statusLeft = fmt.Sprintf("已暂停在 %.2f 秒", a.pausedPos)
		a.updateStatus()
		return
	}
	// 播放：从暂停位置继续（第一次是 0）。
	if a.player.xuStart(a.pausedPos) {
		a.streamCols, a.streamFps = a.columns, a.fps
		a.playButtonText(true)
		a.statusLeft = fmt.Sprintf("播放中：从 %.2f 秒开始", a.pausedPos)
		a.updateStatus()
	} else {
		a.statusLeft = "播放失败：检查 ffmpeg 是否可用"
		a.updateStatus()
	}
}

// cmdStop 停止播放并把位置归零。
func (a *xuApp) cmdStop() {
	a.player.xuStop()
	a.pausedPos = 0
	a.playButtonText(false)
	a.statusLeft = "已停止"
	a.updateStatus()
}

// cmdTogglePanel 显示/隐藏右侧控制面板（视图菜单）。
func (a *xuApp) cmdTogglePanel() {
	a.panelVisible = !a.panelVisible
	for _, h := range a.panelControlHandles() {
		if h != 0 {
			if a.panelVisible {
				xuShowWindow(h, xuSWShow)
			} else {
				xuShowWindow(h, xuSWHide)
			}
		}
	}
	a.layout()
	a.updateStatus()
}

// panelControlHandles 返回面板里所有控件的句柄，供显隐切换用。
func (a *xuApp) panelControlHandles() []uintptr {
	return []uintptr{
		a.hOpen, a.hPlay, a.hStop, a.hSave, a.hText, a.hExport,
		a.hDivider, a.hCols, a.hColsText, a.hFps, a.hFpsText, a.hVol, a.hVolText,
		a.hFill, a.hLoop, a.hVersion, a.hHint,
	}
}

// onHScroll 处理三个滑块的变化。
func (a *xuApp) onHScroll() {
	// 直接读控件的真实位置，比自己算滚动量可靠（键盘、点击、拖动都能覆盖）。
	newCols := int(int32(xuSendMessage(a.hCols, xuTBMGetPos, 1, 0)))
	newFps := int(int32(xuSendMessage(a.hFps, xuTBMGetPos, 1, 0)))
	newVol := int(int32(xuSendMessage(a.hVol, xuTBMGetPos, 1, 0)))
	// 夹到合法范围，防止越界。
	newCols = xuClampStdColumns(newCols)
	if newFps < 1 {
		newFps = 1
	}
	if newFps > 60 {
		newFps = 60
	}
	if newVol < 0 {
		newVol = 0
	}
	if newVol > 100 {
		newVol = 100
	}
	// 更新标签文字。
	xuSetWindowText(a.hColsText, fmt.Sprintf("字符列数：%d", newCols))
	xuSetWindowText(a.hFpsText, fmt.Sprintf("帧率 fps：%d", newFps))
	xuSetWindowText(a.hVolText, fmt.Sprintf("音量：%d", newVol))
	// 音量立即记下（下次 start 生效）。
	a.player.xuSetVolume(newVol)
	a.volume = newVol
	fpsChanged := newFps != a.fps
	colsChanged := newCols != a.columns
	a.fps = newFps
	a.columns = newCols
	if fpsChanged {
		// 帧率只影响下一次播放/导出。
		a.statusLeft = fmt.Sprintf("帧率已改为 %d fps（下一次播放生效）", newFps)
		a.updateStatus()
	}
	if colsChanged {
		// 列数变化：先重画当前画面，再延迟 350ms 重启解码，避免拖动时反复重启进程。
		a.rerenderCurrent()
		a.updateStatus()
		if a.player.xuIsPlaying() {
			// 用定时器去抖：拖动过程中不断重置，松手 350ms 后才真正重启。
			xuProcSetTimer.Call(a.hwnd, uintptr(xuIDTimerReload), 350, 0)
		}
	}
}

// applyPendingColumns 列数去抖定时器到点：按新列数重启解码，并从当前位置继续。
func (a *xuApp) applyPendingColumns() {
	xuProcKillTimer.Call(a.hwnd, uintptr(xuIDTimerReload))
	if !a.player.xuIsPlaying() {
		return
	}
	if a.columns == a.streamCols && a.fps == a.streamFps {
		return
	}
	// 记住当前位置，重启后接着播。
	pos := a.player.xuPosition()
	if a.player.xuStart(pos) {
		a.streamCols, a.streamFps = a.columns, a.fps
		a.statusLeft = fmt.Sprintf("列数已改为 %d，已从 %.2f 秒继续播放", a.columns, pos)
	} else {
		a.statusLeft = "按新列数重启播放失败"
	}
	a.updateStatus()
}

// onDrop 处理 WM_DROPFILES 拖放：取第一个文件并打开。
func (a *xuApp) onDrop(hDrop uintptr) {
	// DragQueryFileW(hDrop, 0xFFFFFFFF, nil, 0) 返回文件个数。
	n, _, _ := xuProcDragQueryFileW.Call(hDrop, 0xFFFFFFFF, 0, 0)
	if int32(n) > 0 {
		buf := make([]uint16, 1024)
		r, _, _ := xuProcDragQueryFileW.Call(hDrop, 0, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
		if int32(r) > 0 {
			path := syscall.UTF16ToString(buf[:r])
			// 必须先 DragFinish 再打开文件：拖放句柄占着内存，且打开文件可能耗时较久。
			xuProcDragFinish.Call(hDrop)
			a.openPath(path)
			return
		}
	}
	// 没有文件（例如拖了个快捷方式）也要释放句柄。
	xuProcDragFinish.Call(hDrop)
}

// handleKey 处理快捷键；返回 true 表示已消费该按键。
func (a *xuApp) handleKey(vk uintptr) bool {
	if xuCtrlKeyDown() {
		switch vk {
		case 'O': // Ctrl+O 打开
			a.cmdOpen()
			return true
		case 'S': // Ctrl+S 保存 PNG
			a.cmdSavePNG()
			return true
		case 'E': // Ctrl+E 导出视频
			a.cmdExportVideo()
			return true
		case 'T': // Ctrl+T 导出 TXT
			a.cmdExportText()
			return true
		case 'Q': // Ctrl+Q 退出
			xuPostMessage(a.hwnd, xuWMClose, 0, 0)
			return true
		}
		return false
	}
	// 空格：播放/暂停。焦点在输入框里时不拦截，否则用户打不出空格。
	if vk == 0x20 {
		focus, _, _ := xuProcGetFocus.Call()
		if focus != 0 {
			cls := xuClassName(focus)
			if cls == "Edit" || cls == "ComboBox" || cls == "ComboBoxEx32" {
				return false
			}
		}
		a.cmdTogglePlay()
		return true
	}
	return false
}

// cmdSavePNG 把当前字符画保存为 PNG（用标准库 image/png）。
func (a *xuApp) cmdSavePNG() {
	a.mu.Lock()
	rgb := a.lastRGB
	w, h := a.lastW, a.lastH
	a.mu.Unlock()
	if len(rgb) == 0 {
		xuMessageBox(a.hwnd, "当前没有可保存的字符画，请先打开视频或图片。", xuAppTitle, xuMBOk|xuMBIconWarn)
		return
	}
	// 默认文件名带序号习惯：字符画_时间戳.png，避免覆盖。
	def := fmt.Sprintf("字符画_%d.png", timeNowUnix())
	p := xuSaveFileDialog(a.hwnd, "保存字符画", "PNG 图片|*.png|所有文件|*.*|", "png", def)
	if p == "" {
		return
	}
	if err := xuSavePNG(rgb, w, h, p); err != nil {
		a.statusLeft = "保存失败：" + err.Error()
		a.updateStatus()
		xuMessageBox(a.hwnd, "保存 PNG 失败：\n"+err.Error(), xuAppTitle, xuMBOk|xuMBIconErr)
		return
	}
	a.statusLeft = "已保存字符画：" + p
	a.updateStatus()
}

// cmdExportText 把当前画面导出为 TXT 字符画。
func (a *xuApp) cmdExportText() {
	// 优先用视频的最后一帧网格；没有网格就用图片重新排版。
	a.mu.Lock()
	grid := a.lastGrid
	cols, rows := a.gridCols, a.gridRows
	pix, iw, ih := a.imagePix, a.imageW, a.imageH
	a.mu.Unlock()
	var text string
	if grid != nil && cols > 0 {
		text = xuTextArtGrid(grid, cols, rows)
	} else if pix != nil {
		text = xuTextArt(pix, iw, ih, a.columns)
	}
	if text == "" {
		xuMessageBox(a.hwnd, "当前没有可导出的字符画，请先打开视频或图片。", xuAppTitle, xuMBOk|xuMBIconWarn)
		return
	}
	def := fmt.Sprintf("字符画_%d.txt", timeNowUnix())
	p := xuSaveFileDialog(a.hwnd, "导出 TXT 字符画", "文本文件|*.txt|所有文件|*.*|", "txt", def)
	if p == "" {
		return
	}
	// 二进制写入并校验字节数，避免编码/磁盘问题造成静默截断。
	if err := writeAllBytes(p, []byte(text)); err != nil {
		a.statusLeft = "导出 TXT 失败：" + err.Error()
		a.updateStatus()
		xuMessageBox(a.hwnd, "导出 TXT 失败：\n"+err.Error(), xuAppTitle, xuMBOk|xuMBIconErr)
		return
	}
	a.statusLeft = fmt.Sprintf("已导出 TXT：%s（%d 字符）", p, len(text))
	a.updateStatus()
}

// writeAllBytes 把数据完整写入文件（先写临时文件再改名，避免半个文件）。
func writeAllBytes(path string, data []byte) error {
	tmp := path + ".part"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// cmdExportVideo 打开导出对话框；没有视频时先提示。
func (a *xuApp) cmdExportVideo() {
	if a.mediaPath == "" {
		xuMessageBox(a.hwnd, "请先打开一个视频再导出字符视频（静态图片只能导出 PNG/TXT）。",
			xuAppTitle, xuMBOk|xuMBIconWarn)
		return
	}
	if xuFindFfmpeg() == "" {
		xuMessageBox(a.hwnd, "未找到 ffmpeg，无法导出视频。\n请把 ffmpeg.exe / ffprobe.exe / ffplay.exe 放到程序目录的 ffmpeg\\ 子目录。",
			xuAppTitle, xuMBOk|xuMBIconErr)
		return
	}
	a.showExportDialog()
}

// shutdown 关闭程序前的清理：停播放、杀子进程。
func (a *xuApp) shutdown() {
	if a.player != nil {
		a.player.xuStop()
	}
}

// doTimerSnapshot 截图定时器到点：抓窗口客户区存 PNG，然后关窗退出。
func (a *xuApp) doTimerSnapshot() {
	xuProcKillTimer.Call(a.hwnd, uintptr(xuIDSnapTimer))
	req := xuSnapPending
	if req == nil {
		return
	}
	if err := xuCaptureWindowToPNG(a.hwnd, req.outPath); err != nil {
		xuPrintErr("截图失败：%v", err)
	} else {
		cw, ch := xuGetClientRect(a.hwnd)
		fmt.Printf("snapshot %s %dx%d\n", req.outPath, cw, ch)
	}
	xuSnapPending = nil
	// 用 WM_CLOSE 走正常关闭流程（会停播放并退出消息循环）。
	xuPostMessage(a.hwnd, xuWMClose, 0, 0)
}

// timeNowUnix 返回秒级时间戳（默认文件名用）。
func timeNowUnix() int64 {
	return time.Now().Unix()
}
