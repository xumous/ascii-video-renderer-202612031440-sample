//go:build windows

// 徐某 ASCII 视频渲染器（Go 桌面版）—— Win32 原生绑定层。
//
// 这一层的目的：不使用 cgo、不引用任何第三方 GUI 库，直接用 Go 自带的 syscall 包
// 调用 user32.dll / gdi32.dll / comctl32.dll / comdlg32.dll / shell32.dll 里的导出函数。
// 知识点：Go 的 syscall.NewLazyDLL 可以在运行时按名字取 DLL，LazyProc.Call 用 uintptr
// 传参，正好对应 Win32 的 stdcall/x64 调用约定；x64 上 Win32 只有一个调用约定，
// 所以不用再区分 stdcall / cdecl，这一点比 32 位省心。
// 难度：中等偏难，难点全在“结构体内存布局必须和 C 头文件一模一样”，
// 一旦对不齐，函数会写坏栈或返回垃圾值，所以下面每个结构体都标了字段偏移。
package main

import (
	"syscall"
	"unsafe"
)

// ---------------------------------------------------------------------------
// 一、DLL 句柄：LazyDLL 在第一次 Call 时才真正 LoadLibrary，省启动时间。
// ---------------------------------------------------------------------------
var (
	xuUser32   = syscall.NewLazyDLL("user32.dll")   // 窗口、消息、菜单、控件都在这里
	xuGdi32    = syscall.NewLazyDLL("gdi32.dll")    // 画布绘制（StretchDIBits 等）
	xuKernel32 = syscall.NewLazyDLL("kernel32.dll") // 取模块句柄、等待进程
	xuComctl32 = syscall.NewLazyDLL("comctl32.dll") // 通用控件（滑块、进度条、状态栏）
	xuComdlg32 = syscall.NewLazyDLL("comdlg32.dll") // 打开/保存文件对话框
	xuShell32  = syscall.NewLazyDLL("shell32.dll")  // 拖放（DragAcceptFiles）
)

// ---------------------------------------------------------------------------
// 二、逐个声明要用的导出函数。命名统一加 xu 前缀，避免和标准库撞名。
// ---------------------------------------------------------------------------
var (
	// ---- user32：窗口生命周期 ----
	xuProcRegisterClassExW = xuUser32.NewProc("RegisterClassExW")     // 注册窗口类
	xuProcCreateWindowExW  = xuUser32.NewProc("CreateWindowExW")      // 创建窗口（宽字符版）
	xuProcDefWindowProcW   = xuUser32.NewProc("DefWindowProcW")       // 默认窗口过程
	xuProcDestroyWindow    = xuUser32.NewProc("DestroyWindow")        // 销毁窗口
	xuProcShowWindow       = xuUser32.NewProc("ShowWindow")           // 显示/隐藏窗口
	xuProcUpdateWindow     = xuUser32.NewProc("UpdateWindow")         // 立即重绘
	xuProcGetMessageW      = xuUser32.NewProc("GetMessageW")          // 取消息（阻塞）
	xuProcTranslateMessage = xuUser32.NewProc("TranslateMessage")     // 翻译按键消息
	xuProcDispatchMessageW = xuUser32.NewProc("DispatchMessageW")     // 派发消息给窗口过程
	xuProcPostQuitMessage  = xuUser32.NewProc("PostQuitMessage")      // 结束消息循环
	xuProcPostMessageW     = xuUser32.NewProc("PostMessageW")         // 异步投递消息（跨线程安全）
	xuProcSendMessageW     = xuUser32.NewProc("SendMessageW")         // 同步发消息
	xuProcSetWindowTextW   = xuUser32.NewProc("SetWindowTextW")       // 改窗口/控件文字
	xuProcGetWindowTextW   = xuUser32.NewProc("GetWindowTextW")       // 读窗口/控件文字
	xuProcGetWindowTextLen = xuUser32.NewProc("GetWindowTextLengthW") // 取文字长度

	// ---- user32：布局与绘制 ----
	xuProcMoveWindow     = xuUser32.NewProc("MoveWindow")     // 移动/缩放子窗口
	xuProcGetClientRect  = xuUser32.NewProc("GetClientRect")  // 取客户区矩形
	xuProcGetWindowRect  = xuUser32.NewProc("GetWindowRect")  // 取窗口屏幕矩形
	xuProcInvalidateRect = xuUser32.NewProc("InvalidateRect") // 标记需要重绘
	xuProcBeginPaint     = xuUser32.NewProc("BeginPaint")     // 开始绘制
	xuProcEndPaint       = xuUser32.NewProc("EndPaint")       // 结束绘制
	xuProcFillRect       = xuUser32.NewProc("FillRect")       // 用画刷填充矩形
	xuProcGetDC          = xuUser32.NewProc("GetDC")          // 取窗口设备上下文
	xuProcReleaseDC      = xuUser32.NewProc("ReleaseDC")      // 释放设备上下文
	xuProcRedrawWindow   = xuUser32.NewProc("RedrawWindow")   // 强制立即重绘（截图前刷新）

	// ---- user32：菜单 ----
	xuProcCreateMenu      = xuUser32.NewProc("CreateMenu")      // 创建顶层菜单
	xuProcCreatePopupMenu = xuUser32.NewProc("CreatePopupMenu") // 创建下拉菜单
	xuProcAppendMenuW     = xuUser32.NewProc("AppendMenuW")     // 追加菜单项
	xuProcSetMenu         = xuUser32.NewProc("SetMenu")         // 给窗口装菜单
	xuProcDrawMenuBar     = xuUser32.NewProc("DrawMenuBar")     // 重画菜单栏

	// ---- user32：杂项 ----
	xuProcSetTimer           = xuUser32.NewProc("SetTimer")           // 定时器
	xuProcKillTimer          = xuUser32.NewProc("KillTimer")          // 取消定时器
	xuProcMessageBoxW        = xuUser32.NewProc("MessageBoxW")        // 消息框
	xuProcEnableWindow       = xuUser32.NewProc("EnableWindow")       // 启用/禁用控件
	xuProcSetFocus           = xuUser32.NewProc("SetFocus")           // 设置焦点
	xuProcGetFocus           = xuUser32.NewProc("GetFocus")           // 取当前焦点窗口
	xuProcGetClassNameW      = xuUser32.NewProc("GetClassNameW")      // 取窗口类名
	xuProcGetSystemMetrics   = xuUser32.NewProc("GetSystemMetrics")   // 取系统度量（屏幕尺寸）
	xuProcSetProcessDPIAware = xuUser32.NewProc("SetProcessDPIAware") // 声明 DPI 感知，避免位图拉伸模糊
	xuProcLoadImageW         = xuUser32.NewProc("LoadImageW")         // 从文件加载图标
	xuProcDestroyIcon        = xuUser32.NewProc("DestroyIcon")        // 释放图标
	xuProcGetKeyState        = xuUser32.NewProc("GetKeyState")        // 取修饰键状态
	xuProcSetWindowPos       = xuUser32.NewProc("SetWindowPos")       // 改变 Z 序/位置
	xuProcLoadCursorW        = xuUser32.NewProc("LoadCursorW")        // 加载标准光标

	// ---- gdi32 ----
	xuProcCreateSolidBrush    = xuGdi32.NewProc("CreateSolidBrush")       // 实心画刷
	xuProcDeleteObject        = xuGdi32.NewProc("DeleteObject")           // 删除 GDI 对象
	xuProcSetBkMode           = xuGdi32.NewProc("SetBkMode")              // 文字背景模式（透明）
	xuProcSetTextColor        = xuGdi32.NewProc("SetTextColor")           // 文字颜色
	xuProcTextOutW            = xuGdi32.NewProc("TextOutW")               // 输出文字
	xuProcCreateFontW         = xuGdi32.NewProc("CreateFontW")            // 创建字体
	xuProcSelectObject        = xuGdi32.NewProc("SelectObject")           // 选入 GDI 对象
	xuProcCreateCompatibleDC  = xuGdi32.NewProc("CreateCompatibleDC")     // 内存 DC
	xuProcCreateCompatibleBmp = xuGdi32.NewProc("CreateCompatibleBitmap") // 兼容位图
	xuProcCreateDIBSection    = xuGdi32.NewProc("CreateDIBSection")       // 与设备无关位图
	xuProcDeleteDC            = xuGdi32.NewProc("DeleteDC")               // 删除 DC
	xuProcStretchDIBits       = xuGdi32.NewProc("StretchDIBits")          // 把内存位图拉伸画到 DC
	xuProcBitBlt              = xuGdi32.NewProc("BitBlt")                 // 位块传输（截图用）
	xuProcGetDIBits           = xuGdi32.NewProc("GetDIBits")              // 从位图取像素（截图用）
	xuProcSetStretchBltMode   = xuGdi32.NewProc("SetStretchBltMode")      // 拉伸模式
	xuProcGetDeviceCaps       = xuGdi32.NewProc("GetDeviceCaps")          // 设备能力（取 DPI）
	xuProcGetStockObject      = xuGdi32.NewProc("GetStockObject")         // 取系统预置对象
	// 注意：GetTextExtentPoint32W 在 gdi32.dll 里（不在 user32），放错 DLL 会 panic。
	xuProcGetTextExtent = xuGdi32.NewProc("GetTextExtentPoint32W") // 量文字宽度（居中用）

	// ---- kernel32 ----
	xuProcGetModuleHandleW = xuKernel32.NewProc("GetModuleHandleW") // 取本进程模块句柄（注册窗口类要用）

	// ---- comctl32 / comdlg32 / shell32 ----
	xuProcInitCommonControls = xuComctl32.NewProc("InitCommonControls") // 初始化通用控件
	xuProcGetOpenFileNameW   = xuComdlg32.NewProc("GetOpenFileNameW")   // 打开文件对话框
	xuProcGetSaveFileNameW   = xuComdlg32.NewProc("GetSaveFileNameW")   // 保存文件对话框
	xuProcDragAcceptFiles    = xuShell32.NewProc("DragAcceptFiles")     // 接受拖放
	xuProcDragQueryFileW     = xuShell32.NewProc("DragQueryFileW")      // 取拖入的文件名
	xuProcDragFinish         = xuShell32.NewProc("DragFinish")          // 结束拖放
	xuProcShellExecuteW      = xuShell32.NewProc("ShellExecuteW")       // 打开目录/文件
)

// ---------------------------------------------------------------------------
// 三、消息、样式、通知码常量（值直接来自 windows.h，注释里给出宏名方便对照）。
// ---------------------------------------------------------------------------
const (
	xuWMNull         = 0x0000 // WM_NULL
	xuWMCreate       = 0x0001 // WM_CREATE
	xuWMDestroy      = 0x0002 // WM_DESTROY
	xuWMSize         = 0x0005 // WM_SIZE
	xuWMPaint        = 0x000F // WM_PAINT
	xuWMClose        = 0x0010 // WM_CLOSE
	xuWMEraseBkgnd   = 0x0014 // WM_ERASEBKGND
	xuWMSetText      = 0x000C // WM_SETTEXT
	xuWMGetText      = 0x000D // WM_GETTEXT
	xuWMSetFont      = 0x0030 // WM_SETFONT
	xuWMGetMinMax    = 0x0024 // WM_GETMINMAXINFO
	xuWMKeyDown      = 0x0100 // WM_KEYDOWN
	xuWMCommand      = 0x0111 // WM_COMMAND
	xuWMTimer        = 0x0113 // WM_TIMER
	xuWMHScroll      = 0x0114 // WM_HSCROLL
	xuWMDropFiles    = 0x0233 // WM_DROPFILES（拖放）
	xuWMAppFrame     = 0x8001 // WM_APP+1，自定义：播放器有新帧
	xuWMAppLoop      = 0x8002 // WM_APP+2，自定义：播放到结尾，请求循环
	xuWMAppExport    = 0x8003 // WM_APP+3，自定义：导出进度
	xuWMAppExportEnd = 0x8004 // WM_APP+4，自定义：导出结束
)

// 窗口样式（WS_*）
const (
	xuWSOverlappedWindow = 0x00CF0000 // WS_OVERLAPPEDWINDOW：有标题栏/边框/最大化最小化
	xuWSChild            = 0x40000000 // WS_CHILD
	xuWSVisible          = 0x10000000 // WS_VISIBLE
	xuWSTabStop          = 0x00010000 // WS_TABSTOP：可 Tab 切换
	xuWSClipChildren     = 0x02000000 // WS_CLIPCHILDREN：子窗口区域不重复绘制，减闪烁
	xuWSBorder           = 0x00800000 // WS_BORDER
	xuWSVScroll          = 0x00200000 // WS_VSCROLL
	xuWSDisabled         = 0x08000000 // WS_DISABLED
)

// 控件样式
const (
	xuBSAutoCheckBox  = 0x00000003 // BS_AUTOCHECKBOX
	xuBSGroupBox      = 0x00000007 // BS_GROUPBOX
	xuSSLeft          = 0x00000000 // SS_LEFT
	xuSSRight         = 0x00000002 // SS_RIGHT：右对齐（状态栏右段用）
	xuSSNoPrefix      = 0x00000080 // SS_NOPREFIX：不把 & 当助记符
	xuSSLeftNoWrap    = 0x0000000C // SS_LEFTNOWORDWRAP（左对齐不换行）
	xuSSEtechedHorz   = 0x00000010 // SS_ETCHEDHORZ（水平分隔线）
	xuSSSunken        = 0x00001000 // SS_SUNKEN
	xuESAutoHScroll   = 0x00000080 // ES_AUTOHSCROLL
	xuESNumber        = 0x00002000 // ES_NUMBER：只允许数字
	xuCBSDropDownList = 0x00000003 // CBS_DROPDOWNLIST
	xuTBSHorz         = 0x00000000 // TBS_HORZ
	xuTBSAutoTicks    = 0x00000001 // TBS_AUTOTICKS
	xuTBSNoTicks      = 0x00000010 // TBS_NOTICKS
	xuPBSSmooth       = 0x00000001 // PBS_SMOOTH
	xuSBARSSizeGrip   = 0x00000100 // SBARS_SIZEGRIP
)

// 菜单标志（MF_*）
const (
	xuMFString    = 0x00000000 // MF_STRING
	xuMFPopup     = 0x00000010 // MF_POPUP：挂子菜单
	xuMFSeparator = 0x00000800 // MF_SEPARATOR
	xuMFChecked   = 0x00000008 // MF_CHECKED
)

// 显示/定时/消息框等其余常量
const (
	xuSWHide           = 0          // SW_HIDE
	xuSWShow           = 5          // SW_SHOW
	xuMBOk             = 0x00000000 // MB_OK
	xuMBIconInfo       = 0x00000040 // MB_ICONINFORMATION
	xuMBIconWarn       = 0x00000030 // MB_ICONWARNING
	xuMBIconErr        = 0x00000010 // MB_ICONERROR
	xuMBYesNo          = 0x00000004 // MB_YESNO
	xuIDYes            = 6          // IDYES
	xuIDOK             = 1          // IDOK
	xuSBSetParts       = 0x0404     // SB_SETPARTS
	xuSBSetTextW       = 0x040B     // SB_SETTEXTW
	xuSBGetRect        = 0x0406     // SB_GETRECT
	xuPBMSetRange      = 0x0401     // PBM_SETRANGE
	xuPBMSetPos        = 0x0402     // PBM_SETPOS
	xuPBMSetRange32    = 0x0406     // PBM_SETRANGE32
	xuTBMSetRange      = 0x0406     // TBM_SETRANGE
	xuTBMSetPos        = 0x0405     // TBM_SETPOS
	xuTBMGetPos        = 0x0400     // TBM_GETPOS
	xuTBMSetTicFreq    = 0x0414     // TBM_SETTICFREQ
	xuTBMSetLineSize   = 0x0417     // TBM_SETLINESIZE
	xuTBMSetPageSize   = 0x0415     // TBM_SETPAGESIZE
	xuCBAddString      = 0x0143     // CB_ADDSTRING
	xuCBSetCurSel      = 0x014E     // CB_SETCURSEL
	xuCBGetCurSel      = 0x0147     // CB_GETCURSEL
	xuBMGetCheck       = 0x00F0     // BM_GETCHECK
	xuBMSetCheck       = 0x00F1     // BM_SETCHECK
	xuBSTChecked       = 1          // BST_CHECKED
	xuWMUser           = 0x0400     // WM_USER：通用控件消息起点
	xuDIBRGBColors     = 0          // DIB_RGB_COLORS
	xuSRCCOPY          = 0x00CC0020 // SRCCOPY：直接复制像素
	xuHalftone         = 4          // HALFTONE：平滑拉伸
	xuColorOnColor     = 3          // COLORONCOLOR：删像素拉伸（字符画要“硬”边）
	xuTransparent      = 1          // TRANSPARENT：文字背景透明
	xuColorWindow      = 5          // COLOR_WINDOW 系统色索引
	xuColorBtnFace     = 15         // COLOR_BTNFACE 系统色索引
	xuDefaultGUIFont   = 17         // DEFAULT_GUI_FONT 系统字体对象
	xuIDCArrow         = 32512      // IDC_ARROW：标准箭头光标
	xuLRLoadFromFile   = 0x0010     // LR_LOADFROMFILE
	xuImageIcon        = 1          // IMAGE_ICON
	xuOFNOverwrite     = 0x00000002 // OFN_OVERWRITEPROMPT（本程序不会真的覆盖，仅提示）
	xuOFNPathMustExist = 0x00000800 // OFN_PATHMUSTEXIST
	xuOFNFileMustExist = 0x00001000 // OFN_FILEMUSTEXIST
	xuOFNExplorer      = 0x00080000 // OFN_EXPLORER
	xuOFNNoChangeDir   = 0x00000008 // OFN_NOCHANGEDIR：不改变当前目录
	xuVKControl        = 0x11       // VK_CONTROL
	xuSWPNoZOrder      = 0x0004     // SWP_NOZORDER
	xuSWPNoActivate    = 0x0010     // SWP_NOACTIVATE
)

// ---------------------------------------------------------------------------
// 四、结构体：字段顺序/大小必须与 C 完全一致（注释里是 x64 下的字节偏移）。
// ---------------------------------------------------------------------------
type xuPoint struct {
	X int32 // +0
	Y int32 // +4
}

type xuRect struct {
	Left   int32 // +0
	Top    int32 // +4
	Right  int32 // +8
	Bottom int32 // +12
}

// xuMsg 对应 MSG：hwnd(8) message(4,padding4) wParam(8) lParam(8) time(4) pt(8) lPrivate(4) = 48 字节
type xuMsg struct {
	Hwnd     uintptr // 目标窗口
	Message  uint32  // 消息号
	WParam   uintptr // 附加参数 1
	LParam   uintptr // 附加参数 2
	Time     uint32  // 消息产生时间
	Pt       xuPoint // 鼠标位置
	LPrivate uint32  // 系统私有
}

// xuWndClassExW 对应 WNDCLASSEXW，x64 下 80 字节。
type xuWndClassExW struct {
	CbSize        uint32  // 结构体大小（必须填 unsafe.Sizeof）
	Style         uint32  // 类风格
	LpfnWndProc   uintptr // 窗口过程函数指针（syscall.NewCallback 得到）
	CbClsExtra    int32   // 类额外字节
	CbWndExtra    int32   // 窗口额外字节
	HInstance     uintptr // 模块句柄
	HIcon         uintptr // 大图标
	HCursor       uintptr // 鼠标光标
	HbrBackground uintptr // 背景画刷
	LpszMenuName  *uint16 // 菜单资源名（这里用 SetMenu 动态装，填 nil）
	LpszClassName *uint16 // 类名
	HIconSm       uintptr // 小图标
}

// xuPaintStruct 对应 PAINTSTRUCT，x64 下 72 字节。
type xuPaintStruct struct {
	Hdc         uintptr  // 本次绘制的 DC
	FErase      int32    // 是否已擦除背景
	RcPaint     xuRect   // 需要重绘的矩形
	FRestore    int32    // 内部用
	FIncUpdate  int32    // 内部用
	RgbReserved [32]byte // 系统保留
}

// xuBitmapInfoHeader 对应 BITMAPINFOHEADER（40 字节）。
type xuBitmapInfoHeader struct {
	Size          uint32 // 结构体大小 = 40
	Width         int32  // 宽
	Height        int32  // 高（负数表示自上而下存储，本程序用负数省一次翻转）
	Planes        uint16 // 恒为 1
	BitCount      uint16 // 每像素位数（这里用 32）
	Compression   uint32 // 压缩方式（0 = BI_RGB）
	SizeImage     uint32 // 像素数据长度
	XPelsPerMeter int32  // 横向 DPI
	YPelsPerMeter int32  // 纵向 DPI
	ClrUsed       uint32 // 调色板颜色数
	ClrImportant  uint32 // 重要颜色数
}

// xuBitmapInfo 对应 BITMAPINFO：头 + 1 个调色板项（32bpp 时不使用调色板）。
type xuBitmapInfo struct {
	Header xuBitmapInfoHeader
	Colors [1]uint32
}

// xuOpenFileNameW 对应 OPENFILENAMEW，x64 下 152 字节；Go 会自动补齐对齐空隙。
type xuOpenFileNameW struct {
	StructSize        uint32  // = sizeof(OPENFILENAMEW)
	HwndOwner         uintptr // 父窗口
	HInstance         uintptr // 通常 nil
	LpstrFilter       *uint16 // 过滤器（双 \0 结尾）
	LpstrCustomFilter *uint16 // 自定义过滤器
	NMaxCustFilter    uint32  // 自定义过滤器长度
	NFilterIndex      uint32  // 当前过滤器序号（从 1 开始）
	LpstrFile         *uint16 // 文件名缓冲（输入默认名、输出完整路径）
	NMaxFile          uint32  // 文件名缓冲字符数
	LpstrFileTitle    *uint16 // 只含文件名的缓冲
	NMaxFileTitle     uint32  // 文件名缓冲字符数
	LpstrInitialDir   *uint16 // 初始目录
	LpstrTitle        *uint16 // 对话框标题
	Flags             uint32  // OFN_* 标志
	NFileOffset       uint16  // 输出：文件名在缓冲中的偏移
	NFileExtension    uint16  // 输出：扩展名偏移
	LpstrDefExt       *uint16 // 默认扩展名
	LCustData         uintptr // 自定义数据
	LpfnHook          uintptr // 钩子
	LpTemplateName    *uint16 // 模板名
	PvReserved        uintptr // 保留
	DwReserved        uint32  // 保留
	FlagsEx           uint32  // 扩展标志
}

// ---------------------------------------------------------------------------
// 五、小工具函数：字符串转 UTF16、各 API 的薄封装（让上层代码可读）。
// ---------------------------------------------------------------------------

// xuU16 把 Go 字符串转成 Win32 需要的 UTF16 宽字符指针；失败返回 nil（只会因含非法 UTF-8 失败）。
func xuU16(s string) *uint16 {
	p, err := syscall.UTF16PtrFromString(s)
	if err != nil {
		return nil
	}
	return p
}

// xuUTF16Slice 把 Go 字符串转成 UTF16 切片，用于需要缓冲区的地方（如窗口类名比较）。
func xuUTF16Slice(s string) []uint16 {
	v, _ := syscall.UTF16FromString(s)
	return v
}

// xuLoword / xuHiword 取 32 位参数的低/高 16 位；WM_COMMAND 的控件 ID 和通知码就是这样拆的。
func xuLoword(v uintptr) uint16 { return uint16(v & 0xFFFF) }
func xuHiword(v uintptr) uint16 { return uint16((v >> 16) & 0xFFFF) }

// xuMakeLong 把两个 16 位值拼成 32 位（用于 TBM_SETRANGE 之类的 lParam）。
func xuMakeLong(lo, hi uint16) uintptr {
	return uintptr(uint32(lo) | uint32(hi)<<16)
}

// xuRGB 把 R/G/B 组成 Win32 的 COLORREF（0x00BBGGRR，注意顺序和 RGB 相反）。
func xuRGB(r, g, b byte) uint32 {
	return uint32(r) | uint32(g)<<8 | uint32(b)<<16
}

// ---- user32 薄封装 ----

// xuRegisterClassEx 注册窗口类，返回 ATOM（0 表示失败）。
func xuRegisterClassEx(wc *xuWndClassExW) uintptr {
	wc.CbSize = uint32(unsafe.Sizeof(*wc))
	r, _, _ := xuProcRegisterClassExW.Call(uintptr(unsafe.Pointer(wc)))
	return r
}

// xuCreateWindowEx 创建窗口或控件；class 用系统类名（如 "BUTTON"）或自己注册的类名。
func xuCreateWindowEx(exStyle uint32, class, title string, style uint32,
	x, y, w, h int32, parent uintptr, id uintptr) uintptr {
	r, _, _ := xuProcCreateWindowExW.Call(
		uintptr(exStyle), uintptr(unsafe.Pointer(xuU16(class))), uintptr(unsafe.Pointer(xuU16(title))),
		uintptr(style), uintptr(x), uintptr(y), uintptr(w), uintptr(h),
		parent, id, 0, 0)
	return r
}

// xuDefWindowProc 交给系统默认处理，必须对未处理的消息调用，否则窗口无法正常工作。
func xuDefWindowProc(hwnd, msg, wparam, lparam uintptr) uintptr {
	r, _, _ := xuProcDefWindowProcW.Call(hwnd, msg, wparam, lparam)
	return r
}

// xuSendMessage 同步发送消息并等返回（跨线程时注意不要给别的窗口发阻塞消息）。
func xuSendMessage(hwnd uintptr, msg uint32, w, l uintptr) uintptr {
	r, _, _ := xuProcSendMessageW.Call(hwnd, uintptr(msg), w, l)
	return r
}

// xuPostMessage 异步投递消息，可安全从工作线程调用（本程序用它把“有新帧”通知界面线程）。
func xuPostMessage(hwnd uintptr, msg uint32, w, l uintptr) bool {
	r, _, _ := xuProcPostMessageW.Call(hwnd, uintptr(msg), w, l)
	return r != 0
}

// xuSetWindowText 设置窗口/控件文字。
func xuSetWindowText(hwnd uintptr, s string) {
	p := xuU16(s)
	xuSendMessage(hwnd, xuWMSetText, 0, uintptr(unsafe.Pointer(p)))
}

// xuGetWindowText 读取控件文字（EDIT 控件内容）。
func xuGetWindowText(hwnd uintptr) string {
	n, _, _ := xuProcGetWindowTextLen.Call(hwnd)
	if int32(n) <= 0 {
		return ""
	}
	buf := make([]uint16, n+1)
	xuSendMessage(hwnd, xuWMGetText, n+1, uintptr(unsafe.Pointer(&buf[0])))
	return syscall.UTF16ToString(buf)
}

// xuMoveWindow 设置子窗口位置与大小（repaint=true 让它立即重画）。
func xuMoveWindow(hwnd uintptr, x, y, w, h int32) {
	xuProcMoveWindow.Call(hwnd, uintptr(x), uintptr(y), uintptr(w), uintptr(h), 1)
}

// xuGetClientRect 取客户区宽高（不含标题栏/菜单）。
func xuGetClientRect(hwnd uintptr) (int32, int32) {
	var rc xuRect
	xuProcGetClientRect.Call(hwnd, uintptr(unsafe.Pointer(&rc)))
	return rc.Right - rc.Left, rc.Bottom - rc.Top
}

// xuInvalidate 标记整窗需要重绘（bErase=false：背景我们自己画，避免闪烁）。
func xuInvalidate(hwnd uintptr) {
	xuProcInvalidateRect.Call(hwnd, 0, 0)
}

// xuShowWindow 显示/隐藏控件或窗口。
func xuShowWindow(hwnd uintptr, cmd int32) {
	xuProcShowWindow.Call(hwnd, uintptr(cmd))
}

// xuEnableWindow 启用/禁用控件（导出时禁用面板，防止用户改参数）。
func xuEnableWindow(hwnd uintptr, enable bool) {
	v := uintptr(0)
	if enable {
		v = 1
	}
	xuProcEnableWindow.Call(hwnd, v)
}

// xuCheckBoxSet 设置复选框勾选状态。
func xuCheckBoxSet(hwnd uintptr, checked bool) {
	v := uintptr(0)
	if checked {
		v = xuBSTChecked
	}
	xuSendMessage(hwnd, xuBMSetCheck, v, 0)
}

// xuCheckBoxGet 读取复选框是否勾选。
func xuCheckBoxGet(hwnd uintptr) bool {
	return xuSendMessage(hwnd, xuBMGetCheck, 0, 0) == xuBSTChecked
}

// xuComboAdd 往下拉框追加一项。
func xuComboAdd(hwnd uintptr, s string) {
	xuSendMessage(hwnd, xuCBAddString, 0, uintptr(unsafe.Pointer(xuU16(s))))
}

// xuComboSetSel 设置下拉框当前选中项（从 0 开始）。
func xuComboSetSel(hwnd uintptr, idx int) {
	xuSendMessage(hwnd, xuCBSetCurSel, uintptr(idx), 0)
}

// xuComboGetSel 取下拉框当前选中项；未选中返回 0。
func xuComboGetSel(hwnd uintptr) int {
	r := int32(xuSendMessage(hwnd, xuCBGetCurSel, 0, 0))
	if r < 0 {
		return 0
	}
	return int(r)
}

// xuSetFont 给控件设置字体（WM_SETFONT 第二个参数 redraw=TRUE）。
func xuSetFont(hwnd, hfont uintptr) {
	xuSendMessage(hwnd, xuWMSetFont, hfont, 1)
}

// xuCreateFont 创建字体：高度为负表示“字符高度”而不是“单元格高度”，中文界面常用 9pt。
func xuCreateFont(pxHeight int32, bold bool) uintptr {
	weight := uintptr(400) // FW_NORMAL
	if bold {
		weight = 700 // FW_BOLD
	}
	// 参数顺序：高、宽、字符倾斜、基线倾斜、粗细、斜体、下划线、删除线、字符集(1=默认)、
	// 输出精度、裁剪精度、质量(5=CLEARTYPE)、字距族、字体名。
	r, _, _ := xuProcCreateFontW.Call(
		uintptr(pxHeight), 0, 0, 0, weight, 0, 0, 0,
		1, 0, 0, 5, 0, uintptr(unsafe.Pointer(xuU16("Microsoft YaHei UI"))))
	return r
}

// xuFillRectColor 用纯色填充矩形（画布清黑底）。
func xuFillRectColor(hdc uintptr, rc *xuRect, color uint32) {
	brush, _, _ := xuProcCreateSolidBrush.Call(uintptr(color))
	xuProcFillRect.Call(hdc, uintptr(unsafe.Pointer(rc)), brush)
	xuProcDeleteObject.Call(brush) // 画刷用完立刻删，避免 GDI 句柄泄漏
}

// xuDrawText 在 DC 上画一行文字（透明背景）。
func xuDrawText(hdc uintptr, s string, x, y int32, color uint32) {
	xuProcSetBkMode.Call(hdc, xuTransparent)
	xuProcSetTextColor.Call(hdc, uintptr(color))
	u := xuUTF16Slice(s)
	if len(u) == 0 {
		return
	}
	xuProcTextOutW.Call(hdc, uintptr(x), uintptr(y), uintptr(unsafe.Pointer(&u[0])), uintptr(len(u)-1))
}

// xuMessageBox 弹系统消息框（关于、错误提示都用它）。
func xuMessageBox(hwnd uintptr, text, caption string, flags uint32) int32 {
	r, _, _ := xuProcMessageBoxW.Call(hwnd,
		uintptr(unsafe.Pointer(xuU16(text))), uintptr(unsafe.Pointer(xuU16(caption))), uintptr(flags))
	return int32(r)
}

// xuDpiScale 取系统 DPI 缩放比例（96 DPI = 1.0）。高 DPI 下控件尺寸要乘这个系数，否则字会挤在一起。
func xuDpiScale() float64 {
	hdc, _, _ := xuProcGetDC.Call(0) // 0 = 整个屏幕的 DC
	if hdc == 0 {
		return 1.0
	}
	dpi, _, _ := xuProcGetDeviceCaps.Call(hdc, 90) // 90 = LOGPIXELSY
	xuProcReleaseDC.Call(0, hdc)
	if int32(dpi) <= 0 {
		return 1.0
	}
	return float64(dpi) / 96.0
}

// xuClassName 取窗口类名（用于判断当前焦点是不是输入框，决定空格键是否触发播放）。
func xuClassName(hwnd uintptr) string {
	buf := make([]uint16, 128)
	n, _, _ := xuProcGetClassNameW.Call(hwnd, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
	if int32(n) <= 0 {
		return ""
	}
	return syscall.UTF16ToString(buf[:n])
}

// xuCtrlKeyDown 判断 Ctrl 是否按下（GetKeyState 的最高位为 1 表示按下）。
func xuCtrlKeyDown() bool {
	r, _, _ := xuProcGetKeyState.Call(xuVKControl)
	return int16(r) < 0
}

// xuShellOpen 用系统默认程序打开一个目录或文件（“打开输出目录”按钮用）。
func xuShellOpen(path string) {
	xuProcShellExecuteW.Call(0,
		uintptr(unsafe.Pointer(xuU16("open"))), uintptr(unsafe.Pointer(xuU16(path))),
		0, 0, 1) // 1 = SW_SHOWNORMAL
}

// xuSize 对应 Win32 的 SIZE 结构（GetTextExtentPoint32W 的输出）。
type xuSize struct {
	Cx int32 // 宽
	Cy int32 // 高
}

// xuLoadArrowCursor 取标准箭头光标；CreateWindowEx 之前注册窗口类要用。
func xuLoadArrowCursor() uintptr {
	r, _, _ := xuProcLoadCursorW.Call(0, xuIDCArrow)
	return r
}

// xuModuleHandle 取当前进程的模块句柄（等价 GetModuleHandle(NULL)）。
func xuModuleHandle() uintptr {
	r, _, _ := xuProcGetModuleHandleW.Call(0)
	return r
}

// xuTextWidth 量一段文字在指定 DC 下的像素宽度（用于把空状态提示居中）。
func xuTextWidth(hdc uintptr, s string) int32 {
	u := xuUTF16Slice(s)
	if len(u) == 0 {
		return 0
	}
	var sz xuSize
	xuProcGetTextExtent.Call(hdc, uintptr(unsafe.Pointer(&u[0])), uintptr(len(u)-1), uintptr(unsafe.Pointer(&sz)))
	return sz.Cx
}
