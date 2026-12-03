//! Win32 / GDI+ 的裸 FFI 绑定（只写本程序真正用到的那一小部分）。
//!
//! 为什么不用 `windows` / `eframe` 这类第三方 crate：
//!   1. 本版本的目标是“零第三方依赖 → 离线可构建、单文件静态 exe”，
//!      只要调用系统自带的 user32/gdi32/comctl32/shell32/gdiplus 就够；
//!   2. 手写声明文件体积小、无版本漂移，构建时间只有几秒；
//!   3. 与 c-win32 版本结构一一对应，方便跨语言对照排查。
//!
//! 注意：这里的函数全部是 `extern "system"`（Win64 只有一种调用约定，
//! 但写 system 才能保证 32 位编译时也正确）。字符串一律用 UTF-16（w 后缀）。
#![allow(non_snake_case, non_camel_case_types, dead_code)]

use std::ffi::c_void;

// ============================================================================
// 一、基础类型别名（与 Windows SDK 的 typedef 一一对应）
// ============================================================================

/// 句柄的通用类型：所有 Win32 对象的句柄在 ABI 上都是指针宽度。
pub type HANDLE = *mut c_void;
/// 模块实例句柄（exe 自身）。
pub type HINSTANCE = *mut c_void;
/// 窗口句柄。
pub type HWND = *mut c_void;
/// 菜单句柄。
pub type HMENU = *mut c_void;
/// 设备上下文句柄（画图用）。
pub type HDC = *mut c_void;
/// GDI 对象通用句柄（画笔/画刷/字体/位图）。
pub type HGDIOBJ = *mut c_void;
/// 画刷句柄。
pub type HBRUSH = *mut c_void;
/// 图标句柄。
pub type HICON = *mut c_void;
/// 光标句柄。
pub type HCURSOR = *mut c_void;
/// 位图句柄。
pub type HBITMAP = *mut c_void;
/// 字体句柄。
pub type HFONT = *mut c_void;
/// 消息处理返回值（x64 下是 64 位整数）。
pub type LRESULT = isize;
/// 消息参数（都是指针宽度）。
pub type WPARAM = usize;
/// 消息参数（有符号，部分消息把指针塞在这里）。
pub type LPARAM = isize;
/// 布尔值：Win32 用 4 字节 int，0=false / 非 0=true。
pub type BOOL = i32;

/// 矩形：左上右下，注意 right/bottom 是开区间。
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct RECT {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl RECT {
    /// 便捷构造：GUI 布局里到处都要算矩形，写个构造函数省事。
    pub fn new(l: i32, t: i32, r: i32, b: i32) -> Self {
        Self { left: l, top: t, right: r, bottom: b }
    }
}

/// 点。
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct POINT {
    pub x: i32,
    pub y: i32,
}

/// 窗口消息结构（GetMessageW / DispatchMessageW 用）。
#[repr(C)]
pub struct MSG {
    pub hwnd: HWND,
    pub message: u32,
    pub w_param: WPARAM,
    pub l_param: LPARAM,
    pub time: u32,
    pub pt: POINT,
    pub l_private: u32,
}

/// 窗口类注册结构（WNDCLASSEXW）。
#[repr(C)]
pub struct WNDCLASSEXW {
    pub cb_size: u32,
    pub style: u32,
    pub lpfn_wnd_proc: Option<unsafe extern "system" fn(HWND, u32, WPARAM, LPARAM) -> LRESULT>,
    pub cb_cls_extra: i32,
    pub cb_wnd_extra: i32,
    pub h_instance: HINSTANCE,
    pub h_icon: HICON,
    pub h_cursor: HCURSOR,
    pub hbr_background: HBRUSH,
    pub lpsz_menu_name: *const u16,
    pub lpsz_class_name: *const u16,
    pub h_icon_sm: HICON,
}

/// WM_PAINT 用的绘制结构；`rgb_reserved` 必须保留 32 字节，否则布局会错。
#[repr(C)]
pub struct PAINTSTRUCT {
    pub hdc: HDC,
    pub f_erase: i32,
    pub rc_paint: RECT,
    pub f_restore: i32,
    pub f_inc_update: i32,
    pub rgb_reserved: [u8; 32],
}

/// 继承句柄安全属性。
#[repr(C)]
pub struct SECURITY_ATTRIBUTES {
    pub n_length: u32,
    pub lp_security_descriptor: *mut c_void,
    pub b_inherit_handle: BOOL,
}

/// 创建进程的启动参数（大小必须 104 字节，cb 字段填结构体大小）。
#[repr(C)]
pub struct STARTUPINFOW {
    pub cb: u32,
    pub lp_reserved: *mut u16,
    pub lp_desktop: *mut u16,
    pub lp_title: *mut u16,
    pub dw_x: u32,
    pub dw_y: u32,
    pub dw_x_size: u32,
    pub dw_y_size: u32,
    pub dw_x_count_chars: u32,
    pub dw_y_count_chars: u32,
    pub dw_fill_attribute: u32,
    pub dw_flags: u32,
    pub w_show_window: u16,
    pub cb_reserved2: u16,
    pub lp_reserved2: *mut u8,
    pub h_std_input: HANDLE,
    pub h_std_output: HANDLE,
    pub h_std_error: HANDLE,
}

/// 新进程信息。
#[repr(C)]
pub struct PROCESS_INFORMATION {
    pub h_process: HANDLE,
    pub h_thread: HANDLE,
    pub dw_process_id: u32,
    pub dw_thread_id: u32,
}

/// 位图信息头（24 位 RGB 用不到调色板，所以 bmiColors 只留最小占位）。
#[repr(C)]
pub struct BITMAPINFOHEADER {
    pub bi_size: u32,
    pub bi_width: i32,
    pub bi_height: i32,
    pub bi_planes: u16,
    pub bi_bit_count: u16,
    pub bi_compression: u32,
    pub bi_size_image: u32,
    pub bi_x_pels_per_meter: i32,
    pub bi_y_pels_per_meter: i32,
    pub bi_clr_used: u32,
    pub bi_clr_important: u32,
}

/// BITMAPINFO = 头 + 调色板占位。
#[repr(C)]
pub struct BITMAPINFO {
    pub bmi_header: BITMAPINFOHEADER,
    pub bmi_colors: [u32; 3],
}

/// 公共控件初始化结构（msctls_trackbar / progress / status 需要）。
#[repr(C)]
pub struct INITCOMMONCONTROLSEX {
    pub dw_size: u32,
    pub dw_icc: u32,
}

/// 通用对话框结构（GetOpenFileNameW / GetSaveFileNameW）。
#[repr(C)]
pub struct OPENFILENAMEW {
    pub l_struct_size: u32,
    pub hwnd_owner: HWND,
    pub h_instance: HINSTANCE,
    pub lpstr_filter: *const u16,
    pub lpstr_custom_filter: *mut u16,
    pub n_max_cust_filter: u32,
    pub n_filter_index: u32,
    pub lpstr_file: *mut u16,
    pub n_max_file: u32,
    pub lpstr_file_title: *mut u16,
    pub n_max_file_title: u32,
    pub lpstr_initial_dir: *const u16,
    pub lpstr_title: *const u16,
    pub flags: u32,
    pub n_file_offset: u16,
    pub n_file_extension: u16,
    pub lpstr_def_ext: *const u16,
    pub l_cust_data: LPARAM,
    pub lpfn_hook: *mut c_void,
    pub lp_template_name: *const u16,
    pub pv_reserved: *mut c_void,
    pub dw_reserved: u32,
    pub flags_ex: u32,
}

/// GDI+ 启动参数。
#[repr(C)]
pub struct GdiplusStartupInput {
    pub gdiplus_version: u32,
    pub debug_event_callback: *mut c_void,
    pub suppress_background_thread: BOOL,
    pub suppress_external_codecs: BOOL,
}

/// GDI+ 位图锁定后的像素描述（Scan0 是首行指针，stride 可能为负）。
#[repr(C)]
pub struct BitmapData {
    pub width: u32,
    pub height: u32,
    pub stride: i32,
    pub pixel_format: i32,
    pub scan0: *mut u8,
    pub reserved: usize,
}

/// GUID（CLSID），GDI+ 保存图片时要指定编码器 CLSID。
#[repr(C)]
#[derive(Clone, Copy)]
pub struct GUID {
    pub data1: u32,
    pub data2: u16,
    pub data3: u16,
    pub data4: [u8; 8],
}

// ============================================================================
// 二、常量（只挑本程序用到的，数值全部来自 Windows SDK 头文件）
// ============================================================================

// —— 窗口样式 ——
pub const WS_OVERLAPPEDWINDOW: u32 = 0x00CF_0000; // 标准可缩放主窗口
pub const WS_CHILD: u32 = 0x4000_0000; // 子窗口
pub const WS_VISIBLE: u32 = 0x1000_0000; // 创建后可见
pub const WS_POPUP: u32 = 0x8000_0000; // 弹出窗口（导出对话框）
pub const WS_CAPTION: u32 = 0x00C0_0000; // 标题栏
pub const WS_SYSMENU: u32 = 0x0008_0000; // 系统菜单（关闭按钮）
pub const WS_BORDER: u32 = 0x0080_0000; // 单线边框
pub const WS_TABSTOP: u32 = 0x0001_0000; // Tab 键可聚焦
pub const WS_VSCROLL: u32 = 0x0020_0000; // 垂直滚动条
pub const WS_CLIPCHILDREN: u32 = 0x0200_0000; // 绘制时不覆盖子控件
pub const WS_GROUP: u32 = 0x0002_0000; // 控件分组（单选语义）
pub const WS_EX_CLIENTEDGE: u32 = 0x0000_0200; // 凹陷边框（编辑框好看）
pub const WS_EX_DLGMODALFRAME: u32 = 0x0000_0001; // 对话框风格边框

// —— GetWindowLongPtr 索引 ——
pub const GWLP_USERDATA: i32 = -21; // 窗口附加的用户数据
pub const GWLP_WNDPROC: i32 = -4; // 窗口过程（子类化用）

// —— ShowWindow ——
pub const SW_SHOW: i32 = 5;
pub const SW_HIDE: i32 = 0;
pub const SW_SHOWNORMAL: i32 = 1;

// —— 系统度量 ——
pub const SM_CXSCREEN: i32 = 0;
pub const SM_CYSCREEN: i32 = 1;

// —— 光标/图标资源 ——
pub const IDC_ARROW: *const u16 = 32512 as *const u16; // MAKEINTRESOURCE(32512)
pub const IDI_APPLICATION: *const u16 = 32512 as *const u16;
pub const IMAGE_ICON: u32 = 1;
pub const LR_SHARED: u32 = 0x0000_8000;
pub const LR_DEFAULTSIZE: u32 = 0x0000_0040;

// —— 窗口消息 ——
pub const WM_CREATE: u32 = 0x0001;
pub const WM_DESTROY: u32 = 0x0002;
pub const WM_SIZE: u32 = 0x0005;
pub const WM_PAINT: u32 = 0x000F;
pub const WM_CLOSE: u32 = 0x0010;
pub const WM_QUIT: u32 = 0x0012;
pub const WM_COMMAND: u32 = 0x0111;
pub const WM_TIMER: u32 = 0x0113;
pub const WM_HSCROLL: u32 = 0x0114;
pub const WM_KEYDOWN: u32 = 0x0100;
pub const WM_GETMINMAXINFO: u32 = 0x0024;
pub const WM_DROPFILES: u32 = 0x0233;
pub const WM_INITDIALOG: u32 = 0x0110;
pub const WM_APP: u32 = 0x8000; // 自定义消息起点
pub const WM_SETTEXT: u32 = 0x000C;
pub const WM_GETTEXT: u32 = 0x000D;
pub const WM_GETTEXTLENGTH: u32 = 0x000E;
pub const WM_CTLCOLORSTATIC: u32 = 0x0138;
pub const WM_CTLCOLORBTN: u32 = 0x0135;
pub const WM_ERASEBKGND: u32 = 0x0014;
pub const WM_GETFONT: u32 = 0x0031;
pub const WM_SETFONT: u32 = 0x0030;
pub const WM_NCLBUTTONDBLCLK: u32 = 0x00A3;

// —— 按钮消息 ——
pub const BM_SETCHECK: u32 = 0x00F1;
pub const BM_GETCHECK: u32 = 0x00F0;
pub const BM_CLICK: u32 = 0x00F5;
pub const BST_CHECKED: isize = 1;

// —— 组合框消息 ——
pub const CB_ADDSTRING: u32 = 0x0143;
pub const CB_SETCURSEL: u32 = 0x014E;
pub const CB_GETCURSEL: u32 = 0x0147;
pub const CB_RESETCONTENT: u32 = 0x014B;
pub const CBS_DROPDOWNLIST: u32 = 0x0003;

// —— 滑块（trackbar）消息 ——
pub const TBM_SETRANGE: u32 = 0x0406; // WM_USER+6
pub const TBM_SETPOS: u32 = 0x0405; // WM_USER+5
pub const TBM_GETPOS: u32 = 0x0400; // WM_USER
pub const TBM_SETPAGESIZE: u32 = 0x0415;
pub const TBS_AUTOTICKS: u32 = 0x0001;
pub const TBS_HORZ: u32 = 0x0000;

// —— 状态栏消息 ——
pub const SB_SETPARTS: u32 = 0x0404; // WM_USER+4
/// 注意：必须用 W 版消息号（WM_USER+11）。WM_USER+1 是 ANSI 版，
/// 非清单程序加载的 comctl32 v5 会把 UTF-16 缓冲当成本地代码页字符串，中文会乱码。
pub const SB_SETTEXT: u32 = 0x040B; // WM_USER+11 = SB_SETTEXTW
pub const SB_GETTEXTLENGTH: u32 = 0x040D; // WM_USER+13 = SB_GETTEXTLENGTHW

// —— 进度条消息 ——
pub const PBM_SETPOS: u32 = 0x0402; // WM_USER+2
pub const PBM_SETRANGE32: u32 = 0x0406; // WM_USER+6

// —— 菜单标志 ——
pub const MF_STRING: u32 = 0x0000;
pub const MF_POPUP: u32 = 0x0010;
pub const MF_SEPARATOR: u32 = 0x0800;
pub const MF_CHECKED: u32 = 0x0008;
pub const MF_UNCHECKED: u32 = 0x0000;
pub const MF_BYCOMMAND: u32 = 0x0000;
pub const MF_GRAYED: u32 = 0x0001;

// —— 消息框类型 ——
pub const MB_OK: u32 = 0x0000;
pub const MB_ICONERROR: u32 = 0x0010;
pub const MB_ICONINFORMATION: u32 = 0x0040;
pub const MB_ICONWARNING: u32 = 0x0030;
pub const MB_YESNO: u32 = 0x0004;
pub const IDYES: i32 = 6;
pub const IDOK: i32 = 1;

// —— 常用控件初始化标志 ——
pub const ICC_BAR_CLASSES: u32 = 0x0000_0004; // 状态栏/进度条/工具条

// —— 进程创建 ——
pub const CREATE_NO_WINDOW: u32 = 0x0800_0000;
pub const STARTF_USESTDHANDLES: u32 = 0x0000_0100;
pub const STARTF_USESHOWWINDOW: u32 = 0x0000_0001;
pub const SW_HIDE_U16: u16 = 0;
pub const INFINITE: u32 = 0xFFFF_FFFF;
pub const WAIT_OBJECT_0: u32 = 0;

// —— 文件 ——
pub const GENERIC_READ: u32 = 0x8000_0000;
pub const GENERIC_WRITE: u32 = 0x4000_0000;
pub const FILE_SHARE_READ: u32 = 0x0000_0001;
pub const FILE_SHARE_WRITE: u32 = 0x0000_0002;
pub const OPEN_EXISTING: u32 = 3;
pub const CREATE_ALWAYS: u32 = 2;
pub const FILE_ATTRIBUTE_NORMAL: u32 = 0x0000_0080;
pub const INVALID_HANDLE_VALUE: HANDLE = -1isize as HANDLE;
pub const HANDLE_FLAG_INHERIT: u32 = 0x0000_0001;
pub const FILE_TYPE_CHAR: u32 = 0x0002;
pub const STD_OUTPUT_HANDLE: u32 = -11i32 as u32;
pub const STD_INPUT_HANDLE: u32 = -10i32 as u32;
pub const ATTACH_PARENT_PROCESS: u32 = -1i32 as u32;

// —— 绘图 ——
pub const DIB_RGB_COLORS: u32 = 0;
pub const SRCCOPY: u32 = 0x00CC_0020;
pub const BI_RGB: u32 = 0;
pub const COLORONCOLOR: i32 = 3;
pub const TRANSPARENT: i32 = 1;
pub const DT_CENTER: u32 = 0x0000_0001;
pub const DT_VCENTER: u32 = 0x0000_0004;
pub const DT_SINGLELINE: u32 = 0x0000_0020;
pub const DT_WORDBREAK: u32 = 0x0000_0010;
pub const FW_NORMAL: i32 = 400;
pub const DEFAULT_CHARSET: u32 = 1;
pub const VARIABLE_PITCH: u32 = 2;

// —— 打开/保存文件对话框 ——
pub const OFN_OVERWRITEPROMPT: u32 = 0x0000_0002;
pub const OFN_PATHMUSTEXIST: u32 = 0x0000_0800;
pub const OFN_FILEMUSTEXIST: u32 = 0x0000_1000;
pub const OFN_HIDEREADONLY: u32 = 0x0000_0004;
pub const OFN_EXPLORER: u32 = 0x0008_0000;
pub const OFN_NOCHANGEDIR: u32 = 0x0000_0008;

// —— 键盘 ——
pub const VK_CONTROL: i32 = 0x11;
pub const VK_SPACE: i32 = 0x20;
pub const VK_ESCAPE: i32 = 0x1B;
pub const VK_RETURN: i32 = 0x0D;
pub const VK_O: i32 = 0x4F;
pub const VK_S: i32 = 0x53;
pub const VK_E: i32 = 0x45;
pub const VK_T: i32 = 0x54;
pub const VK_Q: i32 = 0x51;

// —— GDI+ 像素格式 ——
pub const PIXEL_FORMAT_32BPP_ARGB: i32 = 0x0026_200A; // 32bpp ARGB
pub const PIXEL_FORMAT_24BPP_RGB: i32 = 0x0002_1808; // 24bpp RGB
pub const IMAGE_LOCK_MODE_READ: u32 = 1;

/// GDI+ 内置 JPEG 编码器 CLSID {557CF401-1A04-11D3-9A73-0000F81EF32E}。
pub const CLSID_JPEG: GUID = GUID {
    data1: 0x557C_F401,
    data2: 0x1A04,
    data3: 0x11D3,
    data4: [0x9A, 0x73, 0x00, 0x00, 0xF8, 0x1E, 0xF3, 0x2E],
};

// ============================================================================
// 三、外部函数声明（按 DLL 分组；缺哪一个系统库里都有）
// ============================================================================

#[link(name = "kernel32")]
extern "system" {
    pub fn GetModuleHandleW(name: *const u16) -> HINSTANCE;
    pub fn GetModuleFileNameW(hmod: HINSTANCE, buf: *mut u16, size: u32) -> u32;
    pub fn GetLastError() -> u32;
    pub fn GetTickCount64() -> u64;
    pub fn Sleep(ms: u32);
    pub fn CreateProcessW(
        app: *const u16,
        cmd: *mut u16,
        pa: *const SECURITY_ATTRIBUTES,
        ta: *const SECURITY_ATTRIBUTES,
        inherit: BOOL,
        flags: u32,
        env: *mut c_void,
        cwd: *const u16,
        si: *const STARTUPINFOW,
        pi: *mut PROCESS_INFORMATION,
    ) -> BOOL;
    pub fn CloseHandle(h: HANDLE) -> BOOL;
    pub fn CreatePipe(read: *mut HANDLE, write: *mut HANDLE, sa: *const SECURITY_ATTRIBUTES, size: u32) -> BOOL;
    pub fn SetHandleInformation(h: HANDLE, mask: u32, flags: u32) -> BOOL;
    pub fn ReadFile(h: HANDLE, buf: *mut u8, n: u32, got: *mut u32, ov: *mut c_void) -> BOOL;
    pub fn WriteFile(h: HANDLE, buf: *const u8, n: u32, wrote: *mut u32, ov: *mut c_void) -> BOOL;
    pub fn WaitForSingleObject(h: HANDLE, ms: u32) -> u32;
    pub fn GetExitCodeProcess(h: HANDLE, code: *mut u32) -> BOOL;
    pub fn TerminateProcess(h: HANDLE, code: u32) -> BOOL;
    pub fn CreateFileW(
        name: *const u16,
        access: u32,
        share: u32,
        sa: *const SECURITY_ATTRIBUTES,
        disposition: u32,
        flags: u32,
        template: HANDLE,
    ) -> HANDLE;
    pub fn GetFileSizeEx(h: HANDLE, size: *mut i64) -> BOOL;
    pub fn DeleteFileW(name: *const u16) -> BOOL;
    pub fn MoveFileW(from: *const u16, to: *const u16) -> BOOL;
    pub fn GetTempPathW(n: u32, buf: *mut u16) -> u32;
    pub fn GetFileAttributesW(name: *const u16) -> u32;
    pub fn CreateDirectoryW(name: *const u16, sa: *const SECURITY_ATTRIBUTES) -> BOOL;
    pub fn MultiByteToWideChar(cp: u32, flags: u32, s: *const u8, n: i32, out: *mut u16, cap: i32) -> i32;
    pub fn WideCharToMultiByte(
        cp: u32,
        flags: u32,
        s: *const u16,
        n: i32,
        out: *mut u8,
        cap: i32,
        def: *const u8,
        used: *mut i32,
    ) -> i32;
    pub fn GetStdHandle(which: u32) -> HANDLE;
    pub fn GetFileType(h: HANDLE) -> u32;
    pub fn AttachConsole(pid: u32) -> BOOL;
    pub fn AllocConsole() -> BOOL;
    pub fn FreeConsole() -> BOOL;
    pub fn GetConsoleOutputCP() -> u32;
}

#[link(name = "user32")]
extern "system" {
    pub fn RegisterClassExW(wc: *const WNDCLASSEXW) -> u16;
    pub fn CreateWindowExW(
        ex: u32,
        class: *const u16,
        title: *const u16,
        style: u32,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        parent: HWND,
        menu: HMENU,
        inst: HINSTANCE,
        param: *mut c_void,
    ) -> HWND;
    pub fn DestroyWindow(hwnd: HWND) -> BOOL;
    pub fn DefWindowProcW(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT;
    pub fn ShowWindow(hwnd: HWND, cmd: i32) -> BOOL;
    pub fn UpdateWindow(hwnd: HWND) -> BOOL;
    pub fn GetMessageW(msg: *mut MSG, hwnd: HWND, min: u32, max: u32) -> BOOL;
    pub fn TranslateMessage(msg: *const MSG) -> BOOL;
    pub fn DispatchMessageW(msg: *const MSG) -> LRESULT;
    pub fn PostQuitMessage(code: i32);
    pub fn PostMessageW(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> BOOL;
    pub fn SendMessageW(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT;
    pub fn SetWindowTextW(hwnd: HWND, text: *const u16) -> BOOL;
    pub fn GetWindowTextW(hwnd: HWND, buf: *mut u16, cap: i32) -> i32;
    pub fn GetWindowTextLengthW(hwnd: HWND) -> i32;
    pub fn GetDlgItem(hwnd: HWND, id: i32) -> HWND;
    pub fn EnableWindow(hwnd: HWND, enable: BOOL) -> BOOL;
    pub fn MoveWindow(hwnd: HWND, x: i32, y: i32, w: i32, h: i32, repaint: BOOL) -> BOOL;
    pub fn GetClientRect(hwnd: HWND, rect: *mut RECT) -> BOOL;
    pub fn InvalidateRect(hwnd: HWND, rect: *const RECT, erase: BOOL) -> BOOL;
    pub fn BeginPaint(hwnd: HWND, ps: *mut PAINTSTRUCT) -> HDC;
    pub fn EndPaint(hwnd: HWND, ps: *const PAINTSTRUCT) -> BOOL;
    pub fn GetDC(hwnd: HWND) -> HDC;
    pub fn ReleaseDC(hwnd: HWND, hdc: HDC) -> i32;
    pub fn LoadImageW(inst: HINSTANCE, name: *const u16, typ: u32, cx: i32, cy: i32, flags: u32) -> HANDLE;
    pub fn LoadIconW(inst: HINSTANCE, name: *const u16) -> HICON;
    pub fn SetTimer(hwnd: HWND, id: usize, elapse: u32, cb: *mut c_void) -> usize;
    pub fn KillTimer(hwnd: HWND, id: usize) -> BOOL;
    pub fn MessageBoxW(hwnd: HWND, text: *const u16, caption: *const u16, typ: u32) -> i32;
    pub fn IsWindowVisible(hwnd: HWND) -> BOOL;
    pub fn GetSystemMetrics(index: i32) -> i32;
    pub fn SetWindowPos(hwnd: HWND, after: HWND, x: i32, y: i32, cx: i32, cy: i32, flags: u32) -> BOOL;
    pub fn DrawTextW(hdc: HDC, text: *const u16, len: i32, rect: *mut RECT, flags: u32) -> i32;
    pub fn FillRect(hdc: HDC, rect: *const RECT, brush: HBRUSH) -> i32;
    pub fn CreateSolidBrush(color: u32) -> HBRUSH;
    pub fn SetTextColor(hdc: HDC, color: u32) -> u32;
    pub fn SetBkMode(hdc: HDC, mode: i32) -> i32;
    pub fn TextOutW(hdc: HDC, x: i32, y: i32, text: *const u16, len: i32) -> BOOL;
    pub fn SetFocus(hwnd: HWND) -> HWND;
    pub fn GetFocus() -> HWND;
    pub fn SetWindowLongPtrW(hwnd: HWND, index: i32, value: isize) -> isize;
    pub fn GetWindowLongPtrW(hwnd: HWND, index: i32) -> isize;
    pub fn GetKeyState(vk: i32) -> i16;
    pub fn GetSysColor(index: i32) -> u32;
    pub fn SetProcessDPIAware() -> BOOL;
    pub fn CreateMenu() -> HMENU;
    pub fn CreatePopupMenu() -> HMENU;
    pub fn AppendMenuW(menu: HMENU, flags: u32, id: usize, text: *const u16) -> BOOL;
    pub fn SetMenu(hwnd: HWND, menu: HMENU) -> BOOL;
    pub fn CheckMenuItem(menu: HMENU, id: u32, flags: u32) -> u32;
    pub fn DrawMenuBar(hwnd: HWND) -> BOOL;
    pub fn GetParent(hwnd: HWND) -> HWND;
    pub fn IsWindow(hwnd: HWND) -> BOOL;
}

#[link(name = "gdi32")]
extern "system" {
    pub fn CreateCompatibleDC(hdc: HDC) -> HDC;
    pub fn DeleteDC(hdc: HDC) -> BOOL;
    pub fn CreateDIBSection(
        hdc: HDC,
        bmi: *const BITMAPINFO,
        usage: u32,
        bits: *mut *mut c_void,
        section: HANDLE,
        offset: u32,
    ) -> HBITMAP;
    pub fn SelectObject(hdc: HDC, obj: HGDIOBJ) -> HGDIOBJ;
    pub fn DeleteObject(obj: HGDIOBJ) -> BOOL;
    pub fn StretchDIBits(
        hdc: HDC,
        x_dst: i32,
        y_dst: i32,
        w_dst: i32,
        h_dst: i32,
        x_src: i32,
        y_src: i32,
        w_src: i32,
        h_src: i32,
        bits: *const u8,
        bmi: *const BITMAPINFO,
        usage: u32,
        rop: u32,
    ) -> i32;
    pub fn SetStretchBltMode(hdc: HDC, mode: i32) -> i32;
    pub fn BitBlt(hdc: HDC, x: i32, y: i32, w: i32, h: i32, src: HDC, sx: i32, sy: i32, rop: u32) -> BOOL;
    pub fn CreateFontW(
        height: i32,
        width: i32,
        esc: i32,
        orient: i32,
        weight: i32,
        italic: u32,
        underline: u32,
        strike: u32,
        charset: u32,
        out_precision: u32,
        clip_precision: u32,
        quality: u32,
        pitch: u32,
        face: *const u16,
    ) -> HFONT;
    pub fn GetStockObject(i: i32) -> HGDIOBJ;
}

#[link(name = "comctl32")]
extern "system" {
    pub fn InitCommonControlsEx(icc: *const INITCOMMONCONTROLSEX) -> BOOL;
}

#[link(name = "comdlg32")]
extern "system" {
    /// 打开/保存文件对话框（实现在 comdlg32.dll，不在 user32）。
    pub fn GetOpenFileNameW(ofn: *mut OPENFILENAMEW) -> BOOL;
    pub fn GetSaveFileNameW(ofn: *mut OPENFILENAMEW) -> BOOL;
}

#[link(name = "shell32")]
extern "system" {
    pub fn DragAcceptFiles(hwnd: HWND, accept: BOOL);
    pub fn DragQueryFileW(drop: HANDLE, index: u32, buf: *mut u16, cap: u32) -> u32;
    pub fn DragFinish(drop: HANDLE);
}

#[link(name = "gdiplus")]
extern "system" {
    pub fn GdiplusStartup(token: *mut usize, input: *const GdiplusStartupInput, output: *mut c_void) -> i32;
    pub fn GdiplusShutdown(token: usize);
    pub fn GdipCreateBitmapFromFile(path: *const u16, bmp: *mut *mut c_void) -> i32;
    pub fn GdipGetImageWidth(img: *mut c_void, w: *mut u32) -> i32;
    pub fn GdipGetImageHeight(img: *mut c_void, h: *mut u32) -> i32;
    pub fn GdipCreateBitmapFromScan0(
        w: i32,
        h: i32,
        stride: i32,
        format: i32,
        scan0: *mut u8,
        bmp: *mut *mut c_void,
    ) -> i32;
    pub fn GdipGetImageGraphicsContext(img: *mut c_void, g: *mut *mut c_void) -> i32;
    pub fn GdipDrawImageRectI(g: *mut c_void, img: *mut c_void, x: i32, y: i32, w: i32, h: i32) -> i32;
    pub fn GdipBitmapLockBits(
        bmp: *mut c_void,
        rect: *const RECT,
        flags: u32,
        format: i32,
        data: *mut BitmapData,
    ) -> i32;
    pub fn GdipBitmapUnlockBits(bmp: *mut c_void, data: *mut BitmapData) -> i32;
    pub fn GdipDisposeImage(img: *mut c_void) -> i32;
    pub fn GdipDeleteGraphics(g: *mut c_void) -> i32;
    pub fn GdipSaveImageToFile(img: *mut c_void, filename: *const u16, clsid: *const GUID, params: *mut c_void) -> i32;
}

// ============================================================================
// 四、字符串与工具函数
// ============================================================================

/// UTF-8 → UTF-16（带结尾 0）。所有 Win32 W 接口都需要这种格式。
pub fn to_wide(s: &str) -> Vec<u16> {
    // encode_utf16 逐个码点转换，最后补 0 作为 C 字符串结尾。
    let mut v: Vec<u16> = s.encode_utf16().collect();
    v.push(0);
    v
}

/// UTF-16（不带长度）→ String，遇到 0 或非法码点就用替换字符。
pub fn from_wide(buf: &[u16]) -> String {
    // 找到第一个 0，截断成有效部分。
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    // from_utf16_lossy 不会因为孤立代理项而失败。
    String::from_utf16_lossy(&buf[..end])
}

/// 取当前 exe 所在目录（末尾不带反斜杠）。找不到时返回 "."。
pub fn exe_dir() -> String {
    // 先用 260 字符缓冲，路径过长时逐步扩大（Windows 支持长路径）。
    let mut cap: usize = 512;
    loop {
        let mut buf: Vec<u16> = vec![0; cap];
        // 传入 NULL 表示“当前模块”。
        let n = unsafe { GetModuleFileNameW(std::ptr::null_mut(), buf.as_mut_ptr(), cap as u32) };
        if n == 0 {
            return ".".to_string();
        }
        if (n as usize) < cap - 1 {
            let full = from_wide(&buf[..n as usize]);
            // 去掉文件名部分，只保留目录。
            if let Some(pos) = full.rfind(['\\', '/']) {
                return full[..pos].to_string();
            }
            return ".".to_string();
        }
        // 缓冲不够：翻倍重试，最多到 32768。
        cap *= 2;
        if cap > 32768 {
            return ".".to_string();
        }
    }
}

/// 文件是否存在（目录不算）。
pub fn file_exists(path: &str) -> bool {
    // GetFileAttributesW 返回 INVALID(0xFFFFFFFF) 表示不存在。
    let w = to_wide(path);
    let attr = unsafe { GetFileAttributesW(w.as_ptr()) };
    attr != 0xFFFF_FFFF && attr != 0
}

/// 文件字节数；不存在返回 0。
pub fn file_size(path: &str) -> i64 {
    let w = to_wide(path);
    // 只读打开。
    let h = unsafe { CreateFileW(w.as_ptr(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, std::ptr::null(), OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, std::ptr::null_mut()) };
    if h == INVALID_HANDLE_VALUE {
        return 0;
    }
    let mut size: i64 = 0;
    // GetFileSizeEx 填 i64。
    let ok = unsafe { GetFileSizeEx(h, &mut size) };
    unsafe { CloseHandle(h) };
    if ok == 0 {
        0
    } else {
        size
    }
}

/// 删除文件（不存在也算成功，调用方不必判空）。
pub fn delete_file(path: &str) {
    let w = to_wide(path);
    unsafe { DeleteFileW(w.as_ptr()) };
}

/// 原子改名（同卷上是 MoveFile 的原子语义）。
pub fn move_file(from: &str, to: &str) -> bool {
    let a = to_wide(from);
    let b = to_wide(to);
    unsafe { MoveFileW(a.as_ptr(), b.as_ptr()) != 0 }
}

/// 取系统临时目录（带结尾反斜杠），失败返回 ".\\"。
pub fn temp_dir() -> String {
    let mut buf: Vec<u16> = vec![0; 1024];
    let n = unsafe { GetTempPathW(1024, buf.as_mut_ptr()) };
    if n == 0 || n as usize >= 1024 {
        return ".\\".to_string();
    }
    from_wide(&buf[..n as usize])
}

/// 路径拼接（自动补反斜杠）。
pub fn join(dir: &str, name: &str) -> String {
    if dir.ends_with('\\') || dir.ends_with('/') {
        format!("{}{}", dir, name)
    } else {
        format!("{}\\{}", dir, name)
    }
}

/// 取路径的目录部分；没有分隔符时返回 "."。
pub fn dirname(path: &str) -> String {
    match path.rfind(['\\', '/']) {
        Some(pos) if pos > 2 => path[..pos].to_string(),
        Some(pos) => path[..pos.max(1)].to_string(),
        None => ".".to_string(),
    }
}

/// 取路径的文件名部分（含扩展名）。
pub fn basename(path: &str) -> String {
    match path.rfind(['\\', '/']) {
        Some(pos) => path[pos + 1..].to_string(),
        None => path.to_string(),
    }
}

/// 取扩展名（不含点，小写）。
pub fn ext_lower(path: &str) -> String {
    let name = basename(path);
    match name.rfind('.') {
        Some(pos) => name[pos + 1..].to_lowercase(),
        None => String::new(),
    }
}

/// 去掉扩展名后的路径（保留目录）。
pub fn strip_ext(path: &str) -> String {
    match path.rfind('.') {
        Some(pos) if pos > path.rfind(['\\', '/']).map(|p| p + 1).unwrap_or(0) => path[..pos].to_string(),
        _ => path.to_string(),
    }
}

/// 生成 8 位随机标记（用 tick 计数 + 地址熵，够避免并发撞名）。
pub fn random_tag() -> String {
    // 取高精度计时器保证同毫秒内多次调用也不同。
    let t = unsafe { GetTickCount64() };
    // 再混入栈上地址，跨进程/线程也有区分度。
    let p = &t as *const u64 as u64;
    // 简单 xorshift 混淆，避免出现连续递增的名字。
    let mut x = t ^ (p << 7) ^ 0x9E37_79B9_7F4A_7C15;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    format!("{:08x}", (x & 0xFFFF_FFFF) as u32)
}

/// 目标已存在时自动追加 _1/_2…，绝不覆盖已有文件（长视频修复规范第 2 条）。
pub fn unique_path(path: &str) -> String {
    if !file_exists(path) {
        return path.to_string();
    }
    let base = strip_ext(path);
    let ext = ext_lower(path);
    for i in 1..10000 {
        let cand = if ext.is_empty() {
            format!("{}_{}", base, i)
        } else {
            format!("{}_{}.{}", base, i, ext)
        };
        if !file_exists(&cand) {
            return cand;
        }
    }
    // 极端情况用随机码兜底。
    format!("{}_{}.{}", base, random_tag(), ext)
}

/// 进程睡眠若干毫秒（导出循环里做节流时用）。
pub fn sleep_ms(ms: u64) {
    unsafe { Sleep(ms as u32) };
}

/// 取当前 tick（毫秒）。
pub fn tick_ms() -> u64 {
    unsafe { GetTickCount64() }
}

/// 命令行输出器：延迟初始化 stdout 句柄，兼容控制台与重定向两种情况。
/// 句柄用 isize 保存（裸句柄不是 Send/Sync，而导出线程也要打印进度）。
struct ConsoleOut {
    handle: isize,
    is_console: bool,
}

/// 全局输出状态：用 Mutex 保证多线程（导出进度）打印不交错。
static CONSOLE: std::sync::Mutex<Option<ConsoleOut>> = std::sync::Mutex::new(None);

/// 为 GUI 子系统的程序附加到启动它的控制台（CLI 模式入口调用一次）。
pub fn attach_console() {
    unsafe {
        // 先看父进程是否已经给了标准输出（重定向时有效）。
        let mut out = GetStdHandle(STD_OUTPUT_HANDLE);
        if out.is_null() || out == INVALID_HANDLE_VALUE {
            // 没有句柄就附加到父控制台；双击运行没有父控制台时自己开一个。
            if AttachConsole(ATTACH_PARENT_PROCESS) == 0 {
                AllocConsole();
            }
            out = GetStdHandle(STD_OUTPUT_HANDLE);
            if out.is_null() || out == INVALID_HANDLE_VALUE {
                // 极少数情况（-mwindows 且控制台刚建好）直接打开 CONOUT$。
                let name = to_wide("CONOUT$");
                out = CreateFileW(name.as_ptr(), GENERIC_WRITE, FILE_SHARE_WRITE, std::ptr::null(), OPEN_EXISTING, 0, std::ptr::null_mut());
            }
        } else {
            // 已有句柄时也附加一次，保证输出能回到 PowerShell/cmd 窗口。
            AttachConsole(ATTACH_PARENT_PROCESS);
        }
        // 字符设备 = 控制台（需要按控制台代码页编码），否则是管道/文件（用 UTF-8）。
        let is_console = !out.is_null() && out != INVALID_HANDLE_VALUE && GetFileType(out) == FILE_TYPE_CHAR;
        let mut guard = CONSOLE.lock().unwrap();
        *guard = Some(ConsoleOut { handle: out as isize, is_console });
    }
}

/// 输出一行文本（等价于 C 版的 xu_cli_print，只是不做可变参数）。
pub fn print_line(s: &str) {
    // 未初始化时先初始化，容错（正常情况下 main 已经调用过 attach_console）。
    {
        let guard = CONSOLE.lock().unwrap();
        if guard.is_none() {
            drop(guard);
            attach_console();
        }
    }
    let guard = CONSOLE.lock().unwrap();
    let Some(ctx) = guard.as_ref() else { return };
    // 句柄以 isize 保存，用前转回 HANDLE。
    let handle = ctx.handle as HANDLE;
    if handle.is_null() || handle == INVALID_HANDLE_VALUE {
        return;
    }
    // 控制台用当前输出代码页（中文 GBK 控制台也能正常显示），管道/文件统一 UTF-8。
    let cp: u32 = if ctx.is_console {
        let c = unsafe { GetConsoleOutputCP() };
        if c == 0 {
            65001
        } else {
            c
        }
    } else {
        65001
    };
    // 先转成目标代码页字节。
    let utf16: Vec<u16> = s.encode_utf16().collect();
    if utf16.is_empty() {
        return;
    }
    let need = unsafe { WideCharToMultiByte(cp, 0, utf16.as_ptr(), utf16.len() as i32, std::ptr::null_mut(), 0, std::ptr::null(), std::ptr::null_mut()) };
    if need <= 0 {
        return;
    }
    let mut bytes: Vec<u8> = vec![0; need as usize];
    let got = unsafe { WideCharToMultiByte(cp, 0, utf16.as_ptr(), utf16.len() as i32, bytes.as_mut_ptr(), need, std::ptr::null(), std::ptr::null_mut()) };
    if got <= 0 {
        return;
    }
    bytes.truncate(got as usize);
    // 补一个换行。
    bytes.push(b'\n');
    let mut wrote: u32 = 0;
    unsafe {
        WriteFile(handle, bytes.as_ptr(), bytes.len() as u32, &mut wrote, std::ptr::null_mut());
    }
}

/// 把 UTF-16 缓冲安全转字符串的辅助函数（对话框读文本用）。
pub fn get_window_text(hwnd: HWND) -> String {
    let len = unsafe { GetWindowTextLengthW(hwnd) };
    if len <= 0 {
        return String::new();
    }
    let mut buf: Vec<u16> = vec![0; (len + 1) as usize];
    let n = unsafe { GetWindowTextW(hwnd, buf.as_mut_ptr(), len + 1) };
    if n <= 0 {
        return String::new();
    }
    from_wide(&buf[..n as usize])
}

/// 设置窗口文本（自动转 UTF-16）。
pub fn set_window_text(hwnd: HWND, s: &str) {
    let w = to_wide(s);
    unsafe { SetWindowTextW(hwnd, w.as_ptr()) };
}
