// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— Win32 FFI 声明层
// 文件名：xu_win32.cj
// 作用：把 user32 / gdi32 / kernel32 / comdlg32 / shell32 / msvcrt 里用到的
//       Win32 API 与结构体声明出来，供 GUI 与进程封装模块调用。
// 知识点：C 语言 ABI 与结构体内存布局（@C 结构体）、函数指针（CFunc）、
//        UTF-8 ↔ UTF-16 转换、窗口消息机制。
// 难度：偏高 —— 结构体字段顺序/对齐必须与 C 头文件完全一致，错一个字段就会崩溃。
// 说明：所有函数都在 foreign 块里声明，编译时用 -luser32 -lgdi32 ... 链接。
// ==========================================================================

// 集合类（ArrayList 等），UTF-16 读取时用。
// ---------------- 选定的 Win32 常量（数值必须与 SDK 头文件一致） -------------

// 窗口风格：WS_OVERLAPPEDWINDOW = 标题栏 + 可缩放边框 + 最大化/最小化按钮。
const XU_WS_OVERLAPPEDWINDOW: UInt32 = 0x00CF0000

// 子窗口风格：WS_CHILD | WS_VISIBLE（本项目全部自绘，实际只用于示意）。
const XU_WS_CHILD_VISIBLE: UInt32 = 0x50000000

// WM_DESTROY：窗口销毁。
const XU_WM_DESTROY: UInt32 = 0x0002

// WM_CLOSE：点击关闭按钮。
const XU_WM_CLOSE: UInt32 = 0x0010

// WM_PAINT：需要重绘。
const XU_WM_PAINT: UInt32 = 0x000F

// WM_SIZE：窗口尺寸变化。
const XU_WM_SIZE: UInt32 = 0x0005

// WM_TIMER：定时器（播放刷新 / 导出进度）。
const XU_WM_TIMER: UInt32 = 0x0113

// WM_COMMAND：菜单/加速键命令。
const XU_WM_COMMAND: UInt32 = 0x0111

// WM_LBUTTONDOWN / UP / MOUSEMOVE：自绘控件的鼠标交互。
const XU_WM_LBUTTONDOWN: UInt32 = 0x0201
const XU_WM_LBUTTONUP: UInt32 = 0x0202
const XU_WM_MOUSEMOVE: UInt32 = 0x0200

// WM_KEYDOWN：键盘快捷键（空格等）。
const XU_WM_KEYDOWN: UInt32 = 0x0100

// WM_SETCURSOR：设置鼠标指针形状。
const XU_WM_SETCURSOR: UInt32 = 0x0020

// WM_DROPFILES：拖拽文件进窗口。
const XU_WM_DROPFILES: UInt32 = 0x0233

// WM_GETMINMAXINFO：限制窗口最小尺寸。
const XU_WM_GETMINMAXINFO: UInt32 = 0x0024

// WM_ERASEBKGND：擦除背景（我们自绘，直接返回 1 防止闪烁）。
const XU_WM_ERASEBKGND: UInt32 = 0x0014

// WM_APP+1：播放线程/导出线程用来唤醒界面刷新（自定义消息）。
const XU_WM_APP_TICK: UInt32 = 0x8000 + 1

// 定时器 ID：界面刷新（约 30ms 一次）。
const XU_TIMER_UI: UIntNative = 1

// 定时器 ID：导出进度刷新。
const XU_TIMER_EXPORT: UIntNative = 2

// 定时器 ID：导出对话框刷新。
const XU_TIMER_DIALOG: UIntNative = 3

// 绘制相关常量。
const XU_TRANSPARENT: Int32 = 1
const XU_NULL_BRUSH: Int32 = 5
const XU_DEFAULT_GUI_FONT: Int32 = 17
const XU_DT_LEFT: UInt32 = 0x00000000
const XU_DT_CENTER: UInt32 = 0x00000001
const XU_DT_RIGHT: UInt32 = 0x00000002
const XU_DT_VCENTER: UInt32 = 0x00000004
const XU_DT_SINGLELINE: UInt32 = 0x00000020
const XU_DT_END_ELLIPSIS: UInt32 = 0x00008000
const XU_DT_WORDBREAK: UInt32 = 0x00000010

// StretchDIBits 的绘制方式：直接覆盖（SRCCOPY），不做光栅运算。
const XU_SRCCOPY: UInt32 = 0x00CC0020

// BI_RGB：不压缩的位图。
const XU_BI_RGB: UInt32 = 0

// DIB_RGB_COLORS：位图数据里就是 RGB 值。
const XU_DIB_RGB_COLORS: UInt32 = 0

// 虚拟键码。
const XU_VK_CONTROL: Int32 = 0x11
const XU_VK_SPACE: Int32 = 0x20
const XU_VK_O: Int32 = 0x4F
const XU_VK_S: Int32 = 0x53
const XU_VK_E: Int32 = 0x45
const XU_VK_T: Int32 = 0x54
const XU_VK_Q: Int32 = 0x51

// 文件对话框标志：必须存在的文件 / 覆盖提示 / 路径必须存在。
const XU_OFN_FILEMUSTEXIST: UInt32 = 0x00001000
const XU_OFN_OVERWRITEPROMPT: UInt32 = 0x00000002
const XU_OFN_PATHMUSTEXIST: UInt32 = 0x00000800
const XU_OFN_HIDEREADONLY: UInt32 = 0x00000004

// MessageBox 按钮/图标。
const XU_MB_OK: UInt32 = 0x00000000
const XU_MB_ICONERROR: UInt32 = 0x00000010
const XU_MB_ICONINFORMATION: UInt32 = 0x00000040
const XU_MB_ICONQUESTION: UInt32 = 0x00000020
const XU_MB_YESNO: UInt32 = 0x00000004
const XU_IDYES: Int32 = 6

// CreateProcess 标志：不创建控制台窗口（否则 ffmpeg 会闪黑框）。
const XU_CREATE_NO_WINDOW: UInt32 = 0x08000000

// 管道句柄继承标志。
const XU_HANDLE_FLAG_INHERIT: UInt32 = 0x00000001

// 等待返回值。
const XU_WAIT_OBJECT_0: UInt32 = 0
const XU_INFINITE: UInt32 = 0xFFFFFFFF

// 进程访问权限：终止进程。
const XU_PROCESS_TERMINATE: UInt32 = 0x0001

// 文件访问权限（stderr 重定向到日志文件时用）。
const XU_GENERIC_WRITE: UInt32 = 0x40000000
const XU_FILE_SHARE_READ_WRITE: UInt32 = 0x00000003
const XU_CREATE_ALWAYS: UInt32 = 2
const XU_FILE_ATTRIBUTE_NORMAL: UInt32 = 0x00000080
const XU_INVALID_HANDLE: IntNative = -1

// 常用中文界面字体名。
const XU_FONT_FACE: String = "Microsoft YaHei UI"

// ---------------- C 结构体定义（@C 保证内存布局与 C 一致） ----------------

// 点：两个 Int32。
@C
struct XuPoint {
    var x: Int32 = 0
    var y: Int32 = 0
}

// 矩形：左/上/右/下。
@C
struct XuRect {
    var left: Int32 = 0
    var top: Int32 = 0
    var right: Int32 = 0
    var bottom: Int32 = 0
}

// 尺寸：宽/高。
@C
struct XuSize {
    var cx: Int32 = 0
    var cy: Int32 = 0
}

// 消息结构：GetMessage/PeekMessage 的输出。
@C
struct XuMsg {
    var hwnd: CPointer<Unit> = CPointer<Unit>()
    var message: UInt32 = 0
    var wParam: UIntNative = 0
    var lParam: IntNative = 0
    var time: UInt32 = 0
    var pt: XuPoint = XuPoint()
}

// 窗口类：RegisterClassExW 的输入（字段顺序严格按 WNDCLASSEXW）。
@C
struct XuWndClassEx {
    var cbSize: UInt32 = 0
    var style: UInt32 = 0
    // 窗口过程函数指针；用 CFunc 直接指向仓颉写的 @C 函数。
    var lpfnWndProc: CFunc<(CPointer<Unit>, UInt32, UIntNative, IntNative) -> IntNative>
    var cbClsExtra: Int32 = 0
    var cbWndExtra: Int32 = 0
    var hInstance: CPointer<Unit> = CPointer<Unit>()
    var hIcon: CPointer<Unit> = CPointer<Unit>()
    var hCursor: CPointer<Unit> = CPointer<Unit>()
    var hbrBackground: CPointer<Unit> = CPointer<Unit>()
    var lpszMenuName: CPointer<UInt16> = CPointer<UInt16>()
    var lpszClassName: CPointer<UInt16> = CPointer<UInt16>()
    var hIconSm: CPointer<Unit> = CPointer<Unit>()

    // 唯一构造入口：必须传窗口过程。
    init(proc: CFunc<(CPointer<Unit>, UInt32, UIntNative, IntNative) -> IntNative>) {
        lpfnWndProc = proc
    }
}

// 绘制结构：BeginPaint 的输出。
@C
struct XuPaintStruct {
    var hdc: CPointer<Unit> = CPointer<Unit>()
    var fErase: Int32 = 0
    var rcPaint: XuRect = XuRect()
    var fRestore: Int32 = 0
    var fIncUpdate: Int32 = 0
    // 系统保留 32 字节，用 8 个 UInt32 占位保证结构体大小一致。
    var reserved0: UInt32 = 0
    var reserved1: UInt32 = 0
    var reserved2: UInt32 = 0
    var reserved3: UInt32 = 0
    var reserved4: UInt32 = 0
    var reserved5: UInt32 = 0
    var reserved6: UInt32 = 0
    var reserved7: UInt32 = 0
}

// 位图信息头：CreateDIBSection / StretchDIBits 用。
@C
struct XuBitmapInfoHeader {
    var biSize: UInt32 = 0
    var biWidth: Int32 = 0
    var biHeight: Int32 = 0
    var biPlanes: UInt16 = 0
    var biBitCount: UInt16 = 0
    var biCompression: UInt32 = 0
    var biSizeImage: UInt32 = 0
    var biXPelsPerMeter: Int32 = 0
    var biYPelsPerMeter: Int32 = 0
    var biClrUsed: UInt32 = 0
    var biClrImportant: UInt32 = 0
}

// 安全属性：管道句柄允许子进程继承。
@C
struct XuSecurityAttributes {
    var nLength: UInt32 = 0
    var lpSecurityDescriptor: CPointer<Unit> = CPointer<Unit>()
    var bInheritHandle: Int32 = 0
}

// 进程启动信息（STARTUPINFOW，104 字节）。
@C
struct XuStartupInfo {
    var cb: UInt32 = 0
    var lpReserved: CPointer<UInt16> = CPointer<UInt16>()
    var lpDesktop: CPointer<UInt16> = CPointer<UInt16>()
    var lpTitle: CPointer<UInt16> = CPointer<UInt16>()
    var dwX: UInt32 = 0
    var dwY: UInt32 = 0
    var dwXSize: UInt32 = 0
    var dwYSize: UInt32 = 0
    var dwXCountChars: UInt32 = 0
    var dwYCountChars: UInt32 = 0
    var dwFillAttribute: UInt32 = 0
    var dwFlags: UInt32 = 0
    var wShowWindow: UInt16 = 0
    var cbReserved2: UInt16 = 0
    var lpReserved2: CPointer<UInt8> = CPointer<UInt8>()
    var hStdInput: CPointer<Unit> = CPointer<Unit>()
    var hStdOutput: CPointer<Unit> = CPointer<Unit>()
    var hStdError: CPointer<Unit> = CPointer<Unit>()
}

// 进程信息（PROCESS_INFORMATION）。
@C
struct XuProcessInfo {
    var hProcess: CPointer<Unit> = CPointer<Unit>()
    var hThread: CPointer<Unit> = CPointer<Unit>()
    var dwProcessId: UInt32 = 0
    var dwThreadId: UInt32 = 0
}

// 打开/保存文件对话框结构（OPENFILENAMEW，字段顺序严格按 SDK）。
@C
struct XuOpenFileName {
    var lStructSize: UInt32 = 0
    var hwndOwner: CPointer<Unit> = CPointer<Unit>()
    var hInstance: CPointer<Unit> = CPointer<Unit>()
    var lpstrFilter: CPointer<UInt16> = CPointer<UInt16>()
    var lpstrCustomFilter: CPointer<UInt16> = CPointer<UInt16>()
    var nMaxCustFilter: UInt32 = 0
    var nFilterIndex: UInt32 = 0
    var lpstrFile: CPointer<UInt16> = CPointer<UInt16>()
    var nMaxFile: UInt32 = 0
    var lpstrFileTitle: CPointer<UInt16> = CPointer<UInt16>()
    var nMaxFileTitle: UInt32 = 0
    var lpstrInitialDir: CPointer<UInt16> = CPointer<UInt16>()
    var lpstrTitle: CPointer<UInt16> = CPointer<UInt16>()
    var Flags: UInt32 = 0
    var nFileOffset: UInt16 = 0
    var nFileExtension: UInt16 = 0
    var lpstrDefExt: CPointer<UInt16> = CPointer<UInt16>()
    var lCustData: IntNative = 0
    var lpfnHook: CPointer<Unit> = CPointer<Unit>()
    var lpTemplateName: CPointer<UInt16> = CPointer<UInt16>()
    var pvReserved: CPointer<Unit> = CPointer<Unit>()
    var dwReserved: UInt32 = 0
    var FlagsEx: UInt32 = 0
}

// ---------------- foreign 函数声明（按 DLL 分组，便于核对链接库） -------------

// kernel32：模块句柄。
foreign func GetModuleHandleW(name: CPointer<UInt16>): CPointer<Unit>
// kernel32：UTF-8 → UTF-16。
foreign func MultiByteToWideChar(cp: UInt32, flags: UInt32, src: CPointer<UInt8>, cb: Int32,
                                 dst: CPointer<UInt16>, cch: Int32): Int32
// kernel32：UTF-16 → UTF-8。
foreign func WideCharToMultiByte(cp: UInt32, flags: UInt32, src: CPointer<UInt16>, cch: Int32,
                                 dst: CPointer<UInt8>, cb: Int32, defc: CPointer<UInt8>,
                                 used: CPointer<Int32>): Int32
// msvcrt：内存拷贝（把渲染结果批量写进 DIB 显存位图）。
foreign func memcpy(dst: CPointer<UInt8>, src: CPointer<UInt8>, n: UIntNative): CPointer<UInt8>
// kernel32：创建匿名管道。
foreign func CreatePipe(readH: CPointer<CPointer<Unit>>, writeH: CPointer<CPointer<Unit>>,
                        sa: CPointer<XuSecurityAttributes>, size: UInt32): Int32
// kernel32：设置句柄继承属性。
foreign func SetHandleInformation(h: CPointer<Unit>, mask: UInt32, flags: UInt32): Int32
// kernel32：创建进程（宽字符命令行，支持中文路径）。
foreign func CreateProcessW(app: CPointer<UInt16>, cmd: CPointer<UInt16>,
                            pa: CPointer<Unit>, ta: CPointer<Unit>, inherit: Int32,
                            flags: UInt32, env: CPointer<Unit>, cwd: CPointer<UInt16>,
                            si: CPointer<XuStartupInfo>, pi: CPointer<XuProcessInfo>): Int32
// kernel32：等待进程结束。
foreign func WaitForSingleObject(h: CPointer<Unit>, ms: UInt32): UInt32
// kernel32：取进程退出码。
foreign func GetExitCodeProcess(h: CPointer<Unit>, code: CPointer<UInt32>): Int32
// kernel32：强行终止进程。
foreign func TerminateProcess(h: CPointer<Unit>, code: UInt32): Int32
// kernel32：打开已存在进程（取消导出时按 pid 终止）。
foreign func OpenProcess(access: UInt32, inherit: Int32, pid: UInt32): CPointer<Unit>
// kernel32：关闭句柄。
foreign func CloseHandle(h: CPointer<Unit>): Int32
// kernel32：读管道。
foreign func ReadFile(h: CPointer<Unit>, buf: CPointer<UInt8>, n: UInt32,
                      read: CPointer<UInt32>, ov: CPointer<Unit>): Int32
// kernel32：写管道。
foreign func WriteFile(h: CPointer<Unit>, buf: CPointer<UInt8>, n: UInt32,
                       written: CPointer<UInt32>, ov: CPointer<Unit>): Int32
// kernel32：创建/打开文件（stderr 重定向用）。
foreign func CreateFileW(path: CPointer<UInt16>, access: UInt32, share: UInt32,
                         sa: CPointer<XuSecurityAttributes>, disposition: UInt32, attrs: UInt32,
                         template: CPointer<Unit>): CPointer<Unit>
// kernel32：毫秒计时（播放计时/进度节流）。
foreign func GetTickCount64(): UInt64
// kernel32：休眠。
foreign func Sleep(ms: UInt32): Unit
// kernel32：取文件属性（判断文件/目录是否存在）。
foreign func GetFileAttributesW(path: CPointer<UInt16>): UInt32
// kernel32：取最近一次错误码（诊断管道问题用）。
foreign func GetLastError(): UInt32
// kernel32：取当前进程 ID。
foreign func GetCurrentProcessId(): UInt32

// user32：注册窗口类。
foreign func RegisterClassExW(wc: CPointer<XuWndClassEx>): UInt16
// user32：创建窗口。
foreign func CreateWindowExW(exStyle: UInt32, cls: CPointer<UInt16>, title: CPointer<UInt16>,
                             style: UInt32, x: Int32, y: Int32, w: Int32, h: Int32,
                             parent: CPointer<Unit>, menu: CPointer<Unit>,
                             inst: CPointer<Unit>, param: CPointer<Unit>): CPointer<Unit>
// user32：默认窗口过程（未处理的消息都交给它）。
foreign func DefWindowProcW(hwnd: CPointer<Unit>, msg: UInt32, wp: UIntNative, lp: IntNative): IntNative
// user32：销毁窗口。
foreign func DestroyWindow(hwnd: CPointer<Unit>): Int32
// user32：显示窗口。
foreign func ShowWindow(hwnd: CPointer<Unit>, cmd: Int32): Int32
// user32：立即重绘。
foreign func UpdateWindow(hwnd: CPointer<Unit>): Int32
// user32：取消息（阻塞）。
foreign func GetMessageW(msg: CPointer<XuMsg>, hwnd: CPointer<Unit>, min: UInt32, max: UInt32): Int32
// user32：窥探消息（非阻塞，导出时保持界面响应）。
foreign func PeekMessageW(msg: CPointer<XuMsg>, hwnd: CPointer<Unit>, min: UInt32, max: UInt32,
                          remove: UInt32): Int32
// user32：翻译键盘消息。
foreign func TranslateMessage(msg: CPointer<XuMsg>): Int32
// user32：分发消息到窗口过程。
foreign func DispatchMessageW(msg: CPointer<XuMsg>): IntNative
// user32：投递退出消息。
foreign func PostQuitMessage(code: Int32): Unit
// user32：设置定时器。
foreign func SetTimer(hwnd: CPointer<Unit>, id: UIntNative, elapse: UInt32,
                      proc: CPointer<Unit>): UIntNative
// user32：取消定时器。
foreign func KillTimer(hwnd: CPointer<Unit>, id: UIntNative): Int32
// user32：标记区域为无效，触发 WM_PAINT。
foreign func InvalidateRect(hwnd: CPointer<Unit>, rect: CPointer<XuRect>, erase: Int32): Int32
// user32：取客户区矩形。
foreign func GetClientRect(hwnd: CPointer<Unit>, rect: CPointer<XuRect>): Int32
// user32：开始绘制。
foreign func BeginPaint(hwnd: CPointer<Unit>, ps: CPointer<XuPaintStruct>): CPointer<Unit>
// user32：结束绘制。
foreign func EndPaint(hwnd: CPointer<Unit>, ps: CPointer<XuPaintStruct>): Int32
// user32：取窗口 DC（非 WM_PAINT 场合）。
foreign func GetDC(hwnd: CPointer<Unit>): CPointer<Unit>
// user32：释放 DC。
foreign func ReleaseDC(hwnd: CPointer<Unit>, hdc: CPointer<Unit>): Int32
// user32：设置窗口标题。
foreign func SetWindowTextW(hwnd: CPointer<Unit>, text: CPointer<UInt16>): Int32
// user32：消息框。
foreign func MessageBoxW(hwnd: CPointer<Unit>, text: CPointer<UInt16>, caption: CPointer<UInt16>,
                         utype: UInt32): Int32
// user32：创建菜单/子菜单。
// 菜单句柄统一用 UIntNative 表示（ABI 上与指针等价），避免指针与整数互转。
foreign func CreateMenu(): UIntNative
foreign func CreatePopupMenu(): UIntNative
// user32：追加菜单项。
foreign func AppendMenuW(menu: UIntNative, flags: UInt32, id: UIntNative,
                         text: CPointer<UInt16>): Int32
// user32：把菜单挂到窗口。
foreign func SetMenu(hwnd: CPointer<Unit>, menu: UIntNative): Int32
// user32：绘制菜单栏（窗口尺寸变化后必须调用，否则菜单不刷新）。
foreign func DrawMenuBar(hwnd: CPointer<Unit>): Int32
// user32：取系统度量（最小化时算最小窗口尺寸）。
foreign func GetSystemMetrics(index: Int32): Int32
// user32：取系统颜色画刷（背景色）。
foreign func GetSysColorBrush(index: Int32): CPointer<Unit>
// user32：填充矩形。
foreign func FillRect(hdc: CPointer<Unit>, rect: CPointer<XuRect>, brush: CPointer<Unit>): Int32
// user32：画边框。
foreign func FrameRect(hdc: CPointer<Unit>, rect: CPointer<XuRect>, brush: CPointer<Unit>): Int32
// user32：绘制文本（支持对齐/省略号）。
foreign func DrawTextW(hdc: CPointer<Unit>, text: CPointer<UInt16>, count: Int32,
                       rect: CPointer<XuRect>, format: UInt32): Int32
// user32：设置鼠标指针。
foreign func SetCursor(cursor: CPointer<Unit>): CPointer<Unit>
// user32：加载系统指针。
foreign func LoadCursorW(inst: CPointer<Unit>, name: CPointer<UInt16>): CPointer<Unit>
// user32：加载图标（资源/文件）。
foreign func LoadImageW(inst: CPointer<Unit>, name: CPointer<UInt16>, typ: UInt32,
                        cx: Int32, cy: Int32, flags: UInt32): CPointer<Unit>
// user32：键盘状态（判断 Ctrl 是否按下）。
foreign func GetKeyState(vk: Int32): Int16
// user32：取鼠标位置。
foreign func GetCursorPos(pt: CPointer<XuPoint>): Int32
// user32：屏幕坐标 → 客户区坐标。
foreign func ScreenToClient(hwnd: CPointer<Unit>, pt: CPointer<XuPoint>): Int32
// user32：设置键盘焦点。
foreign func SetFocus(hwnd: CPointer<Unit>): CPointer<Unit>
// user32：窗口重定位。
foreign func MoveWindow(hwnd: CPointer<Unit>, x: Int32, y: Int32, w: Int32, h: Int32,
                        repaint: Int32): Int32
// user32：高 DPI 感知（避免系统拉伸导致文字发虚）。
foreign func SetProcessDPIAware(): Int32
// user32：发送消息（同步）。
foreign func SendMessageW(hwnd: CPointer<Unit>, msg: UInt32, wp: UIntNative, lp: IntNative): IntNative
// user32：投递消息（异步，供后台线程唤醒界面）。
foreign func PostMessageW(hwnd: CPointer<Unit>, msg: UInt32, wp: UIntNative, lp: IntNative): Int32
// user32：捕获鼠标（拖动滑块时保证不丢事件）。
foreign func SetCapture(hwnd: CPointer<Unit>): CPointer<Unit>
// user32：释放鼠标捕获。
foreign func ReleaseCapture(): Int32
// user32：启用/禁用窗口。
foreign func EnableWindow(hwnd: CPointer<Unit>, enable: Int32): Int32
// user32：取父窗口（自定义对话框定位）。
foreign func GetParent(hwnd: CPointer<Unit>): CPointer<Unit>
// user32：取窗口矩形。
foreign func GetWindowRect(hwnd: CPointer<Unit>, rect: CPointer<XuRect>): Int32

// gdi32：创建内存 DC。
foreign func CreateCompatibleDC(hdc: CPointer<Unit>): CPointer<Unit>
// gdi32：删除 DC。
foreign func DeleteDC(hdc: CPointer<Unit>): Int32
// gdi32：创建 DIB 位图（可直接写像素）。
foreign func CreateDIBSection(hdc: CPointer<Unit>, info: CPointer<XuBitmapInfoHeader>,
                              usage: UInt32, bits: CPointer<CPointer<UInt8>>,
                              section: CPointer<Unit>, offset: UInt32): CPointer<Unit>
// gdi32：删除 GDI 对象。
foreign func DeleteObject(obj: CPointer<Unit>): Int32
// gdi32：选择 GDI 对象进 DC。
foreign func SelectObject(hdc: CPointer<Unit>, obj: CPointer<Unit>): CPointer<Unit>
// gdi32：位块传送（把 DIB 贴到窗口）。
foreign func BitBlt(dst: CPointer<Unit>, x: Int32, y: Int32, w: Int32, h: Int32,
                    src: CPointer<Unit>, sx: Int32, sy: Int32, rop: UInt32): Int32
// gdi32：带缩放的位块传送（等比最大填充）。
foreign func StretchBlt(dst: CPointer<Unit>, x: Int32, y: Int32, w: Int32, h: Int32,
                        src: CPointer<Unit>, sx: Int32, sy: Int32, sw: Int32, sh: Int32,
                        rop: UInt32): Int32
// gdi32：设置文字颜色。
foreign func SetTextColor(hdc: CPointer<Unit>, color: UInt32): UInt32
// gdi32：设置背景颜色。
foreign func SetBkColor(hdc: CPointer<Unit>, color: UInt32): UInt32
// gdi32：设置背景模式（透明/不透明）。
foreign func SetBkMode(hdc: CPointer<Unit>, mode: Int32): Int32
// gdi32：创建实心画刷。
foreign func CreateSolidBrush(color: UInt32): CPointer<Unit>
// gdi32：创建字体。
foreign func CreateFontW(height: Int32, width: Int32, esc: Int32, orient: Int32, weight: Int32,
                         italic: UInt32, underline: UInt32, strike: UInt32, charset: UInt32,
                         outPrec: UInt32, clipPrec: UInt32, quality: UInt32, pitch: UInt32,
                         face: CPointer<UInt16>): CPointer<Unit>
// gdi32：取文本像素宽度。
foreign func GetTextExtentPoint32W(hdc: CPointer<Unit>, text: CPointer<UInt16>, count: Int32,
                                   size: CPointer<XuSize>): Int32
// gdi32：画矩形（空心）。
foreign func Rectangle(hdc: CPointer<Unit>, l: Int32, t: Int32, r: Int32, b: Int32): Int32
// gdi32：填充区域（不依赖画刷对象）。
foreign func PatBlt(hdc: CPointer<Unit>, x: Int32, y: Int32, w: Int32, h: Int32, rop: UInt32): Int32
// gdi32：创建兼容位图（截图用）。
foreign func CreateCompatibleBitmap(hdc: CPointer<Unit>, w: Int32, h: Int32): CPointer<Unit>
// gdi32：把位图像素读回到内存（截图用）。
foreign func GetDIBits(hdc: CPointer<Unit>, bmp: CPointer<Unit>, start: UInt32, lines: UInt32,
                       bits: CPointer<UInt8>, info: CPointer<XuBitmapInfoHeader>,
                       usage: UInt32): Int32
// gdi32：取标准 GDI 对象。
foreign func GetStockObject(index: Int32): CPointer<Unit>

// comdlg32：保存文件对话框。
foreign func GetSaveFileNameW(ofn: CPointer<XuOpenFileName>): Int32
// comdlg32：打开文件对话框。
foreign func GetOpenFileNameW(ofn: CPointer<XuOpenFileName>): Int32

// shell32：允许拖拽文件。
foreign func DragAcceptFiles(hwnd: CPointer<Unit>, accept: Int32): Unit
// shell32：取拖拽文件个数/路径。
foreign func DragQueryFileW(drop: UIntNative, index: UInt32, path: CPointer<UInt16>,
                            size: UInt32): UInt32
// shell32：结束拖拽。
foreign func DragFinish(drop: UIntNative): Unit

// kernel32：取完整命令行（宽字符，避免中文参数被 ANSI 代码页破坏）。
foreign func GetCommandLineW(): CPointer<UInt16>
// shell32：把命令行拆成参数数组（宽字符版）。
foreign func CommandLineToArgvW(cmd: CPointer<UInt16>, num: CPointer<Int32>): CPointer<CPointer<UInt16>>
// kernel32：释放 LocalAlloc 分配的内存（CommandLineToArgvW 的返回值）。
foreign func LocalFree(p: CPointer<CPointer<UInt16>>): CPointer<CPointer<UInt16>>
// kernel32：把控制台输出代码页设成 UTF-8，命令行里打印中文才不会乱码。
foreign func SetConsoleOutputCP(cp: UInt32): Int32

// 取命令行参数（不含程序名）。
// 为什么不用 main(args)：仓颉运行时的 args 在 Windows 下按 ANSI 代码页解码，
// 中文路径会变成非法 UTF-8 直接抛异常；这里直接读宽字符命令行，最可靠。
func xuCommandLineArgs(): Array<String> {
    // 取完整命令行。
    let cmd = unsafe { GetCommandLineW() }
    // 参数个数输出。
    let pn = unsafe { LibC.malloc<Int32>(count: 1) }
    // 初始 0。
    unsafe { pn.write(0) }
    // 拆分命令行。
    let argv = unsafe { CommandLineToArgvW(cmd, pn) }
    // 参数个数。
    let n = Int64(unsafe { pn.read() })
    // 释放计数内存。
    unsafe { LibC.free(pn) }
    // 拆分失败时返回空数组。
    if (argv.isNull() || n <= 0) {
        return Array<String>(0, repeat: "")
    }
    // 结果：跳过第 0 个（程序自身路径）。
    let out = Array<String>(if (n > 1) { n - 1 } else { 0 }, repeat: "")
    // 逐个转换。
    for (i in 1..n) {
        // 取第 i 个宽字符指针。
        let p = unsafe { (argv + i).read() }
        // 转成 UTF-8 字符串。
        out[i - 1] = xuFromWide(p)
    }
    // 释放参数数组内存。
    unsafe { LocalFree(argv) }
    // 返回。
    out
}

// ---------------- 辅助函数：字符串与颜色 -------------

// UTF-8 字符串 → 以 0 结尾的 UTF-16 内存缓冲（调用方负责 xuFreeWide 释放）。
func xuWide(s: String): CPointer<UInt16> {
    // 先转 UTF-8 字节，并补一个 0 结尾（MultiByteToWideChar 按字节数转换）。
    let b = s.toArray()
    let bb = Array<UInt8>(b.size + 1, repeat: 0u8)
    for (i in 0..b.size) {
        bb[i] = b[i]
    }
    // 先问需要多少个 UTF-16 单元。
    let need = unsafe {
        MultiByteToWideChar(65001u32, 0u32, acquireArrayRawData(bb).pointer, Int32(b.size),
                            CPointer<UInt16>(), 0)
    }
    // 分配 need+1 个 UInt16（多一个放结尾 0），用 LibC.malloc 保证指针稳定。
    let p = unsafe { LibC.malloc<UInt16>(count: Int64(need) + 1) }
    // 真正转换。
    unsafe {
        MultiByteToWideChar(65001u32, 0u32, acquireArrayRawData(bb).pointer, Int32(b.size), p, need)
    }
    // 结尾补 0，C 侧字符串函数靠它判断结束。
    unsafe { (p + Int64(need)).write(0u16) }
    // 返回指针。
    p
}

// 释放 xuWide 分配的内存。
func xuFreeWide(p: CPointer<UInt16>): Unit {
    // 空指针直接跳过，防止重复释放。
    if (!p.isNull()) {
        unsafe { LibC.free(p) }
    }
}

// UTF-16 内存缓冲 → UTF-8 字符串（拖拽/对话框回传路径时用）。
func xuFromWide(p: CPointer<UInt16>): String {
    // 空指针返回空串。
    if (p.isNull()) {
        return ""
    }
    // 先数长度（遇到 0 结束）。
    var n: Int64 = 0
    unsafe {
        while ((p + n).read() != 0u16) {
            n = n + 1
        }
    }
    // 长度为 0 直接返回。
    if (n == 0) {
        return ""
    }
    // 问 UTF-8 需要多少字节。
    let need = unsafe {
        WideCharToMultiByte(65001u32, 0u32, p, Int32(n), CPointer<UInt8>(), 0, CPointer<UInt8>(),
                            CPointer<Int32>())
    }
    // 分配字节缓冲。
    let buf = Array<UInt8>(Int64(need), repeat: 0u8)
    unsafe {
        WideCharToMultiByte(65001u32, 0u32, p, Int32(n), acquireArrayRawData(buf).pointer, need,
                            CPointer<UInt8>(), CPointer<Int32>())
    }
    // 转字符串返回。
    String.fromUtf8(buf)
}

// 把 Array<UInt16>（无结尾 0）转成 UTF-8 字符串，供 DrawTextW 直接用长度绘制。
func xuWideArray(s: String): Array<UInt16> {
    // 先转 UTF-8。
    let b = s.toArray()
    // 补 0 结尾。
    let bb = Array<UInt8>(b.size + 1, repeat: 0u8)
    for (i in 0..b.size) {
        bb[i] = b[i]
    }
    // 问长度。
    let need = unsafe {
        MultiByteToWideChar(65001u32, 0u32, acquireArrayRawData(bb).pointer, Int32(b.size),
                            CPointer<UInt16>(), 0)
    }
    // 分配结果（不含结尾）。
    let out = Array<UInt16>(Int64(need), repeat: 0u16)
    // 转换。
    unsafe {
        MultiByteToWideChar(65001u32, 0u32, acquireArrayRawData(bb).pointer, Int32(b.size),
                            acquireArrayRawData(out).pointer, need)
    }
    // 返回。
    out
}

// 用 GDI 在指定矩形里画一行文字：自绘 UI 的唯一文字入口。
func xuDrawText(hdc: CPointer<Unit>, font: CPointer<Unit>, text: String, rect: XuRect,
                color: UInt32, format: UInt32): Unit {
    // 文字为空就什么都不画。
    if (text.size == 0) {
        return
    }
    // 换字体并保存旧字体。
    let old = unsafe { SelectObject(hdc, font) }
    // 透明背景，避免文字周围出现白块。
    unsafe { SetBkMode(hdc, XU_TRANSPARENT) }
    // 设置文字颜色。
    unsafe { SetTextColor(hdc, color) }
    // 转成 UTF-16 数组。
    let w = xuWideArray(text)
    // 仓颉没有 C 的取地址符，矩形必须放到堆上再传指针。
    let pr = unsafe { LibC.malloc<XuRect>(count: 1) }
    // 固定数组内存，拿到稳定指针。
    let handle = unsafe { acquireArrayRawData(w) }
    unsafe {
        // 把矩形值写进堆内存。
        pr.write(rect)
        // 调用 DrawTextW 绘制（计数用字符个数，不是字节数）。
        DrawTextW(hdc, handle.pointer, Int32(w.size), pr, format)
        // 解除数组固定，允许 GC 回收。
        releaseArrayRawData(handle)
        // 释放矩形内存。
        LibC.free(pr)
    }
    // 恢复旧字体。
    unsafe { SelectObject(hdc, old) }
}

// 取文字像素宽度（布局时算按钮宽度用）。
func xuTextWidth(hdc: CPointer<Unit>, font: CPointer<Unit>, text: String): Int32 {
    // 换字体。
    let old = unsafe { SelectObject(hdc, font) }
    // 转 UTF-16。
    let w = xuWideArray(text)
    // 结果尺寸放到堆上。
    let ps = unsafe { LibC.malloc<XuSize>(count: 1) }
    // 初始化为 0。
    unsafe { ps.write(XuSize()) }
    // 固定数组。
    let handle = unsafe { acquireArrayRawData(w) }
    unsafe {
        // 取宽高。
        GetTextExtentPoint32W(hdc, handle.pointer, Int32(w.size), ps)
        // 解除固定。
        releaseArrayRawData(handle)
    }
    // 读回宽度。
    let cx = unsafe { ps.read().cx }
    // 释放内存。
    unsafe { LibC.free(ps) }
    // 恢复字体。
    unsafe { SelectObject(hdc, old) }
    // 返回宽度。
    cx
}

// 用指定颜色填充矩形（封装 FillRect，省去每次建画刷的样板代码）。
func xuFillColor(hdc: CPointer<Unit>, rect: XuRect, color: UInt32): Unit {
    // 建临时画刷。
    let br = unsafe { CreateSolidBrush(color) }
    // 矩形放堆上。
    let pr = unsafe { LibC.malloc<XuRect>(count: 1) }
    unsafe {
        // 写值。
        pr.write(rect)
        // 填充。
        FillRect(hdc, pr, br)
        // 释放矩形。
        LibC.free(pr)
    }
    // 删除画刷，避免 GDI 句柄泄漏。
    unsafe { DeleteObject(br) }
}

// 画 1 像素边框。
func xuFrameColor(hdc: CPointer<Unit>, rect: XuRect, color: UInt32): Unit {
    // 建临时画刷。
    let br = unsafe { CreateSolidBrush(color) }
    // 矩形放堆上。
    let pr = unsafe { LibC.malloc<XuRect>(count: 1) }
    unsafe {
        // 写值。
        pr.write(rect)
        // 画边框。
        FrameRect(hdc, pr, br)
        // 释放矩形。
        LibC.free(pr)
    }
    // 删除画刷。
    unsafe { DeleteObject(br) }
}

// 取消息 wParam 的低 16 位，按有符号解释（鼠标坐标）。
func xuLoWord(v: UIntNative): Int32 {
    // 先取低 16 位。
    let lo = Int64(v & UIntNative(0xFFFF))
    // 超过 32767 说明是负坐标，减 65536 还原符号。
    if (lo >= 32768) {
        Int32(lo - 65536)
    } else {
        Int32(lo)
    }
}

// 取消息 wParam 的高 16 位，按有符号解释。
func xuHiWord(v: UIntNative): Int32 {
    // 右移 16 位再取低 16 位。
    let hi = Int64((v >> UIntNative(16)) & UIntNative(0xFFFF))
    // 超过 32767 说明是负数。
    if (hi >= 32768) {
        Int32(hi - 65536)
    } else {
        Int32(hi)
    }
}

// 判断点是否落在矩形内（自绘控件命中测试）。
func xuHit(rect: XuRect, x: Int32, y: Int32): Bool {
    // 四个边界同时满足才算命中。
    x >= rect.left && x < rect.right && y >= rect.top && y < rect.bottom
}

// 快捷构造矩形（仓颉结构体不支持 C 风格字面量，这里手动赋值）。
func xuRect(l: Int32, t: Int32, r: Int32, b: Int32): XuRect {
    // 先构造空矩形。
    var rect = XuRect()
    // 逐字段赋值。
    rect.left = l
    // 上边界。
    rect.top = t
    // 右边界。
    rect.right = r
    // 下边界。
    rect.bottom = b
    // 返回。
    rect
}

// 把 RGB 字节流转换成 GDI 需要的 BGRA（32 位，内存自上而下）。
func xuRgbToBgra(rgb: Array<UInt8>, w: Int64, h: Int64): Array<UInt8> {
    // 像素数。
    let n = w * h
    // 输出 4 字节/像素。
    let out = Array<UInt8>(n * 4, repeat: 0u8)
    // 逐像素转换。
    for (i in 0..n) {
        // 源下标。
        let s = i * 3
        // 目标下标。
        let d = i * 4
        // GDI 的 32 位 DIB 是 B,G,R,A 顺序。
        out[d] = rgb[s + 2]
        out[d + 1] = rgb[s + 1]
        out[d + 2] = rgb[s]
        // alpha 固定 255（BitBlt 不混合，写 0 也行，写满更直观）。
        out[d + 3] = 255u8
    }
    // 返回 BGRA 缓冲。
    out
}
