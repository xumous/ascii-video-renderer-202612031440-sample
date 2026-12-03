//! Win32 图形界面：主窗口 + 字符画画布 + 右侧控制面板 + 状态栏 + 导出对话框。
//!
//! 设计原则（对照 SPEC 第 5 节）：
//!   * 默认系统样式，不花哨：按钮/滑块/复选框/状态栏全部用系统控件；
//!   * 中文标签、标题、关于与状态栏署名“徐某”；
//!   * 拖拽文件到窗口即打开；Ctrl+O/S/E/T、空格、Ctrl+Q 快捷键；
//!   * 画布黑底等比最大填充，空状态提示拖入视频；
//!   * 导出对话框带进度与取消，导出在线程里跑，界面不卡。
//!
//! 实现方式：纯 Win32 FFI（见 ffi.rs），不依赖任何 GUI crate。
//! 每个窗口的 WndProc 都是 `unsafe extern "system" fn`，通过全局 `APP` 指针
//! 访问程序状态（UI 单线程，且不会在 WndProc 里嵌套拿到同一份可变借用）。
use crate::engine::{self, Atlas};
use crate::export::{self, ExportConfig, ExportOutcome};
use crate::ffi::{self, *};
use crate::imgio;
use crate::media::Tools;
use crate::player::Player;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::{Arc, Mutex};

// ============================================================================
// 常量
// ============================================================================

/// 主窗口类名。
const CLS_MAIN: &str = "XuMouAsciiMainWnd";
/// 画布类名。
const CLS_CANVAS: &str = "XuMouAsciiCanvasWnd";
/// 导出对话框类名。
const CLS_EXPORT: &str = "XuMouAsciiExportWnd";
/// 右侧面板宽度。
const PANEL_W: i32 = 320;
/// 状态栏高度。
const STATUS_H: i32 = 26;
/// 菜单命令 ID。
const IDM_OPEN_VIDEO: usize = 1001;
const IDM_OPEN_IMAGE: usize = 1002;
const IDM_SAVE_PNG: usize = 1003;
const IDM_EXPORT_TXT: usize = 1004;
const IDM_EXPORT_VIDEO: usize = 1005;
const IDM_EXIT: usize = 1006;
const IDM_PLAY: usize = 1011;
const IDM_STOP: usize = 1012;
const IDM_PANEL: usize = 1021;
const IDM_ABOUT: usize = 1031;
/// 控件 ID。
const IDC_OPEN_VIDEO: i32 = 2001;
const IDC_OPEN_IMAGE: i32 = 2002;
const IDC_PLAY: i32 = 2003;
const IDC_STOP: i32 = 2004;
const IDC_SAVE_PNG: i32 = 2005;
const IDC_EXPORT_TXT: i32 = 2006;
const IDC_EXPORT_VIDEO: i32 = 2007;
const IDC_LABEL_COLS: i32 = 2008;
const IDC_SLIDER_COLS: i32 = 2010;
const IDC_LABEL_FPS: i32 = 2012;
const IDC_SLIDER_FPS: i32 = 2013;
const IDC_LABEL_VOL: i32 = 2015;
const IDC_SLIDER_VOL: i32 = 2016;
const IDC_FILL: i32 = 2018;
const IDC_DETAIL: i32 = 2019;
/// 导出对话框控件 ID。
const IDC_E_PATH: i32 = 3001;
const IDC_E_BROWSE: i32 = 3002;
const IDC_E_ENC: i32 = 3003;
const IDC_E_FORM: i32 = 3004;
const IDC_E_QUAL: i32 = 3005;
const IDC_E_GPU: i32 = 3006;
const IDC_E_COLS: i32 = 3007;
const IDC_E_FPS: i32 = 3008;
const IDC_E_AUDIO: i32 = 3009;
const IDC_E_FILL: i32 = 3010;
const IDC_E_PROGRESS: i32 = 3011;
const IDC_E_STATUS: i32 = 3012;
const IDC_E_START: i32 = 3013;
const IDC_E_CANCEL: i32 = 3014;
const IDC_E_CLOSE: i32 = 3015;
const IDC_E_INFO: i32 = 3016;

/// 自定义消息：导出线程 → 对话框（进度 / 完成）。
const WM_EXPORT_PROGRESS: u32 = WM_APP + 1;
const WM_EXPORT_DONE: u32 = WM_APP + 2;

/// CreateWindowEx 的默认位置常量。
const CW_USEDEFAULT: i32 = -2147483648i32;
/// 按钮/编辑框/静态文本的样式常量。
const BS_PUSHBUTTON: u32 = 0x0000_0000;
const BS_AUTOCHECKBOX: u32 = 0x0000_0003;
const ES_AUTOHSCROLL: u32 = 0x0000_0080;
const SS_LEFT: u32 = 0x0000_0000;
/// 系统颜色：窗口背景。
const COLOR_WINDOW_BRUSH: i32 = 5;

// ============================================================================
// 全局状态
// ============================================================================

/// 程序状态（UI 单线程访问；导出线程只通过消息回传）。
struct App {
    hwnd: HWND,
    hcanvas: HWND,
    hstatus: HWND,
    hmenu: HMENU,
    /// 统一字体（微软雅黑 9 号）。
    hfont: HFONT,
    /// 画布提示文字字体（大一号）。
    hfont_hint: HFONT,
    /// 图集与工具路径。
    atlas: Atlas,
    tools: Tools,
    /// 界面参数。
    columns: i32,
    fps: i32,
    volume: i32,
    fill_bg: bool,
    /// 播放器。
    player: Player,
    /// 静态图片源（打开图片时使用）。
    image: Option<imgio::RgbImage>,
    /// 是否处于视频模式。
    video_mode: bool,
    /// 最近一帧网格（视频模式导出 TXT 用）。
    last_grid: Option<Vec<u8>>,
    /// 当前字符画位图。
    art: Vec<u8>,
    art_w: i32,
    art_h: i32,
    /// 已渲染的帧序号（避免重复渲染）。
    last_seq: u64,
    /// 面板是否可见。
    panel_visible: bool,
    /// 面板上的所有控件（显隐切换用）。
    panel_controls: Vec<HWND>,
    /// 截图模式：(输入图片, 输出 png)。
    snapshot: Option<(String, String)>,
    /// 截图是否已保存。
    snapshot_saved: bool,
}

/// 全局状态指针（裸指针避免 static mut 引用告警；只在 UI 线程解引用）。
static mut APP: *mut App = std::ptr::null_mut();

/// 取全局状态的便捷函数。
fn app<'a>() -> &'a mut App {
    unsafe { &mut *APP }
}

/// UTF-8 → UTF-16 的简写。
fn w(s: &str) -> Vec<u16> {
    ffi::to_wide(s)
}

/// 创建子控件的辅助函数（统一设置字体与初始尺寸）。
unsafe fn create_child(parent: HWND, class: &str, text: &str, style: u32, ex: u32, id: i32, hfont: HFONT) -> HWND {
    let hinst = GetModuleHandleW(std::ptr::null());
    // 类名/文本都是临时 UTF-16，必须绑定到局部变量保证生命周期覆盖调用。
    let cls = w(class);
    let txt = w(text);
    let h = CreateWindowExW(ex, cls.as_ptr(), txt.as_ptr(), WS_CHILD | WS_VISIBLE | style, 0, 0, 10, 10, parent, id as usize as HMENU, hinst, std::ptr::null_mut());
    // 设置字体（TRUE 表示立即重画）。
    if !hfont.is_null() {
        SendMessageW(h, WM_SETFONT, hfont as usize, 1);
    }
    h
}

// ============================================================================
// 菜单
// ============================================================================

/// 构建菜单栏。
unsafe fn build_menu() -> HMENU {
    // 文件菜单。
    let file = CreatePopupMenu();
    AppendMenuW(file, MF_STRING, IDM_OPEN_VIDEO, w("打开视频(&O)...\tCtrl+O").as_ptr());
    AppendMenuW(file, MF_STRING, IDM_OPEN_IMAGE, w("打开图片(&I)...").as_ptr());
    AppendMenuW(file, MF_SEPARATOR, 0, std::ptr::null());
    AppendMenuW(file, MF_STRING, IDM_SAVE_PNG, w("保存字符画 PNG(&S)...\tCtrl+S").as_ptr());
    AppendMenuW(file, MF_STRING, IDM_EXPORT_TXT, w("导出 TXT 字符画(&T)...\tCtrl+T").as_ptr());
    AppendMenuW(file, MF_STRING, IDM_EXPORT_VIDEO, w("导出字符视频(&E)...\tCtrl+E").as_ptr());
    AppendMenuW(file, MF_SEPARATOR, 0, std::ptr::null());
    AppendMenuW(file, MF_STRING, IDM_EXIT, w("退出(&Q)\tCtrl+Q").as_ptr());
    // 播放菜单。
    let play = CreatePopupMenu();
    AppendMenuW(play, MF_STRING, IDM_PLAY, w("播放 / 暂停(&P)\t空格").as_ptr());
    AppendMenuW(play, MF_STRING, IDM_STOP, w("停止(&S)").as_ptr());
    // 视图菜单。
    let view = CreatePopupMenu();
    AppendMenuW(view, MF_STRING | MF_CHECKED, IDM_PANEL, w("显示控制面板(&C)").as_ptr());
    // 帮助菜单。
    let help = CreatePopupMenu();
    AppendMenuW(help, MF_STRING, IDM_ABOUT, w("关于(&A)...").as_ptr());
    // 主菜单栏：用 MF_POPUP 挂四个子菜单。
    let bar = CreateMenu();
    AppendMenuW(bar, MF_POPUP, file as usize, w("文件(&F)").as_ptr());
    AppendMenuW(bar, MF_POPUP, play as usize, w("播放(&P)").as_ptr());
    AppendMenuW(bar, MF_POPUP, view as usize, w("视图(&V)").as_ptr());
    AppendMenuW(bar, MF_POPUP, help as usize, w("帮助(&H)").as_ptr());
    bar
}

// ============================================================================
// 界面动作
// ============================================================================

/// 更新状态栏：左=操作提示，右=尺寸/列数/署名。
fn update_status(app: &App, left: &str) {
    // 左侧提示。
    let l = w(left);
    unsafe { SendMessageW(app.hstatus, SB_SETTEXT, 0, l.as_ptr() as isize) };
    // 右侧汇总信息。
    let (rows, cols) = if app.art_w > 0 && app.art_h > 0 { (app.art_h / engine::CELL_H, app.art_w / engine::CELL_W) } else { (0, 0) };
    let right = if app.art_w > 0 {
        format!("列×行 {}×{} · 字符 4×8 px · 输出 {}×{} · 徐某", cols, rows, app.art_w, app.art_h)
    } else {
        "未打开文件 · 字符 4×8 px · 徐某".to_string()
    };
    let r = w(&right);
    unsafe { SendMessageW(app.hstatus, SB_SETTEXT, 1, r.as_ptr() as isize) };
}

/// 重新渲染静态图片（列数/填充变化时调用）。
fn render_image(app: &mut App) -> bool {
    // 没有图片时不做任何事。
    let Some(img) = app.image.as_ref() else { return false };
    // 克隆像素，避免同时借用 app.image 与 app.art。
    let (iw, ih, data) = (img.w, img.h, img.data.clone());
    let (art, aw, ah) = engine::render_frame(&app.atlas, &data, iw, ih, app.columns, engine::CELL_W, engine::CELL_H, app.fill_bg);
    if art.is_empty() {
        return false;
    }
    app.art = art;
    app.art_w = aw;
    app.art_h = ah;
    // 重绘画布。
    unsafe { InvalidateRect(app.hcanvas, std::ptr::null(), 0) };
    true
}

/// 把一帧网格渲染成字符画并重绘画布（视频播放时调用）。
fn render_grid_frame(app: &mut App, grid: &[u8]) {
    let rows = app.player.rows();
    if rows <= 0 {
        return;
    }
    let art = engine::render_grid(&app.atlas, grid, app.columns, rows, engine::CELL_W, engine::CELL_H, app.fill_bg);
    if art.is_empty() {
        return;
    }
    app.art = art;
    app.art_w = app.columns * engine::CELL_W;
    app.art_h = rows * engine::CELL_H;
    // 记录网格，导出 TXT 时直接复用（不重新解码）。
    app.last_grid = Some(grid.to_vec());
    unsafe { InvalidateRect(app.hcanvas, std::ptr::null(), 0) };
}

/// 打开视频（并自动开始播放）。
fn open_video(app: &mut App, path: &str) {
    // 先切到视频模式：清掉静态图片。
    app.image = None;
    app.video_mode = true;
    app.art.clear();
    app.art_w = 0;
    app.art_h = 0;
    app.last_grid = None;
    // 探测并打开。
    let info = app.player.open(&app.tools, path, app.columns, app.fps, app.volume);
    if info.width <= 0 || info.height <= 0 {
        let msg = format!("无法打开视频：\n{}\n{}", path, info.error);
        unsafe { MessageBoxW(app.hwnd, w(&msg).as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONERROR) };
        return;
    }
    // 开始播放（ffmpeg 解码 + ffplay 原声）。
    let started = app.player.start(&app.tools, 0.0);
    let left = if started {
        format!("正在播放：{}（{}×{}，{:.1} 秒）", ffi::basename(path), info.width, info.height, info.duration)
    } else {
        "打开失败：未找到可用的 ffmpeg".to_string()
    };
    update_status(app, &left);
}

/// 打开静态图片。
fn open_image(app: &mut App, path: &str) {
    // 停止任何播放。
    app.player.close();
    app.video_mode = false;
    app.last_grid = None;
    match imgio::load_image(path) {
        Some(img) => {
            let (iw, ih) = (img.w, img.h);
            app.image = Some(img);
            if render_image(app) {
                update_status(app, &format!("已打开图片：{}（{}×{}）", ffi::basename(path), iw, ih));
            } else {
                update_status(app, "图片渲染失败");
            }
        }
        None => {
            let msg = format!("无法读取图片：\n{}", path);
            unsafe { MessageBoxW(app.hwnd, w(&msg).as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONERROR) };
        }
    }
}

/// 打开文件的通用对话框；返回选中路径。
unsafe fn file_dialog(owner: HWND, title: &str, filter: &str, def_ext: &str, save: bool, def_name: &str) -> Option<String> {
    // 过滤器：用 '|' 分隔各项，转成 UTF-16 的双 0 结尾格式。
    let mut filt: Vec<u16> = Vec::new();
    for part in filter.split('|') {
        for c in part.encode_utf16() {
            filt.push(c);
        }
        filt.push(0);
    }
    filt.push(0);
    // 文件名缓冲区（对话框会写回用户选择）。
    let mut file_buf: Vec<u16> = vec![0; 1024];
    if !def_name.is_empty() {
        let n = def_name.encode_utf16().collect::<Vec<u16>>();
        let cnt = n.len().min(1023);
        file_buf[..cnt].copy_from_slice(&n[..cnt]);
    }
    let title_w = w(title);
    let ext_w = w(def_ext);
    // OFN 结构必须把 lStructSize 填成实际大小，否则对话框直接失败。
    let mut ofn: OPENFILENAMEW = std::mem::zeroed();
    ofn.l_struct_size = std::mem::size_of::<OPENFILENAMEW>() as u32;
    ofn.hwnd_owner = owner;
    ofn.lpstr_filter = filt.as_ptr();
    ofn.n_filter_index = 1;
    ofn.lpstr_file = file_buf.as_mut_ptr();
    ofn.n_max_file = file_buf.len() as u32;
    ofn.lpstr_title = title_w.as_ptr();
    ofn.lpstr_def_ext = ext_w.as_ptr();
    ofn.flags = OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST | OFN_HIDEREADONLY | if save { OFN_OVERWRITEPROMPT } else { OFN_FILEMUSTEXIST };
    // 调系统对话框。
    let ok = if save { GetSaveFileNameW(&mut ofn) } else { GetOpenFileNameW(&mut ofn) };
    if ok == 0 {
        return None;
    }
    let s = ffi::from_wide(&file_buf);
    if s.trim().is_empty() {
        None
    } else {
        Some(s)
    }
}

/// 保存当前字符画 PNG。
fn save_png_dialog(app: &mut App) {
    if app.art.is_empty() {
        unsafe { MessageBoxW(app.hwnd, w("当前没有字符画可保存。\n请先打开视频或图片。").as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONWARNING) };
        return;
    }
    // 默认文件名带时间戳，避免覆盖。
    let def = format!("ascii_{}.png", ffi::random_tag());
    let path = unsafe { file_dialog(app.hwnd, "保存字符画", "PNG 图片|*.png|JPEG 图片|*.jpg|所有文件|*.*", "png", true, &def) };
    let Some(path) = path else { return };
    if imgio::save_image(&path, &app.art, app.art_w, app.art_h) {
        let sz = ffi::file_size(&path);
        update_status(app, &format!("已保存字符画：{}（{} 字节）", path, sz));
    } else {
        let msg = format!("保存失败：{}", path);
        unsafe { MessageBoxW(app.hwnd, w(&msg).as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONERROR) };
    }
}

/// 导出当前画面为 TXT。
fn export_txt_dialog(app: &mut App) {
    // 视频模式用最近一帧网格，图片模式重新算一遍。
    let text = if app.video_mode {
        match app.last_grid.as_ref() {
            Some(grid) => {
                let rows = app.player.rows();
                engine::text_art_grid(&app.atlas, grid, app.columns, rows)
            }
            None => String::new(),
        }
    } else if let Some(img) = app.image.as_ref() {
        engine::text_art(&app.atlas, &img.data, img.w, img.h, app.columns)
    } else {
        String::new()
    };
    if text.is_empty() {
        unsafe { MessageBoxW(app.hwnd, w("当前没有字符画可导出。\n请先打开视频或图片。").as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONWARNING) };
        return;
    }
    let def = format!("ascii_{}.txt", ffi::random_tag());
    let path = unsafe { file_dialog(app.hwnd, "导出 TXT 字符画", "文本文件|*.txt|所有文件|*.*", "txt", true, &def) };
    let Some(path) = path else { return };
    if std::fs::write(&path, text.as_bytes()).is_ok() {
        update_status(app, &format!("已导出 TXT：{}（{} 字符）", path, text.chars().count()));
    } else {
        let msg = format!("导出 TXT 失败：{}", path);
        unsafe { MessageBoxW(app.hwnd, w(&msg).as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONERROR) };
    }
}

/// 播放/暂停切换。
fn toggle_play(app: &mut App) {
    if !app.video_mode || app.player.path.is_empty() {
        return;
    }
    if app.player.playing {
        let pos = app.player.pause();
        update_status(app, &format!("已暂停（{:.1} 秒）", pos));
    } else {
        let pos = app.player.position();
        if app.player.start(&app.tools, pos) {
            update_status(app, &format!("继续播放（{:.1} 秒）", pos));
        }
    }
}

/// 停止播放（回到起点）。
fn stop_play(app: &mut App) {
    if app.video_mode {
        app.player.stop();
        app.player.start(&app.tools, 0.0);
        update_status(app, "已停止，从头播放");
    }
}

/// 显示“关于”对话框。
fn show_about(app: &App) {
    let text = format!(
        "徐某 ASCII 字符视频渲染器\n{}\n\n{}\n\n技术：Rust + Win32 FFI（零第三方依赖）\n图集：95 字符 × 4×8 蒙版，内嵌 3391 字节\n{}",
        engine::style_name(),
        engine::style_detail(),
        app.tools.describe()
    );
    unsafe { MessageBoxW(app.hwnd, w(&text).as_ptr(), w("关于 · 徐某").as_ptr(), MB_OK | MB_ICONINFORMATION) };
}

// ============================================================================
// 导出对话框
// ============================================================================

/// 导出对话框状态。
struct ExportDlg {
    hwnd: HWND,
    /// 默认输入（视频路径）。
    input: String,
    /// 控件。
    hpath: HWND,
    hcombo_enc: HWND,
    hcombo_form: HWND,
    hcombo_qual: HWND,
    hcombo_gpu: HWND,
    hcols: HWND,
    hfps: HWND,
    haudio: HWND,
    hfill: HWND,
    hprogress: HWND,
    hstatus: HWND,
    hinfo: HWND,
    hstart: HWND,
    hcancel: HWND,
    hclose: HWND,
    /// 左侧的文字标签（布局时按顺序定位，避免用 GetDlgItem(-1) 拿到同一个控件）。
    labels: Vec<HWND>,
    /// 打开时的默认参数（用于预填输入框）。
    def_columns: i32,
    def_fps: i32,
    def_fill: bool,
    /// 取消标志（工作线程轮询）。
    cancel: Arc<AtomicBool>,
    /// 进度共享区：（已写帧, 期望帧, 文字）。
    progress: Arc<Mutex<(u64, u64, String)>>,
    /// 完成状态：0 运行中 / 1 成功 / 2 取消 / 3 失败。
    done: Arc<AtomicI32>,
    /// 完成消息（成功=输出路径，失败=原因）。
    message: Arc<Mutex<String>>,
    /// 是否正在导出。
    running: bool,
}

impl ExportDlg {
    /// 构造（控件在 WM_CREATE 里创建）。
    fn new(input: &str, columns: i32, fps: i32, fill_bg: bool) -> Self {
        // 默认输出：源文件同目录、同名 + _ascii.mp4。
        let dir = ffi::dirname(input);
        let base = ffi::strip_ext(&ffi::basename(input));
        let out = ffi::join(&dir, &format!("{}_ascii.mp4", base));
        Self {
            hwnd: std::ptr::null_mut(),
            input: input.to_string(),
            hpath: std::ptr::null_mut(),
            hcombo_enc: std::ptr::null_mut(),
            hcombo_form: std::ptr::null_mut(),
            hcombo_qual: std::ptr::null_mut(),
            hcombo_gpu: std::ptr::null_mut(),
            hcols: std::ptr::null_mut(),
            hfps: std::ptr::null_mut(),
            haudio: std::ptr::null_mut(),
            hfill: std::ptr::null_mut(),
            hprogress: std::ptr::null_mut(),
            hstatus: std::ptr::null_mut(),
            hinfo: std::ptr::null_mut(),
            hstart: std::ptr::null_mut(),
            hcancel: std::ptr::null_mut(),
            hclose: std::ptr::null_mut(),
            labels: Vec::new(),
            def_columns: columns,
            def_fps: fps,
            def_fill: fill_bg,
            cancel: Arc::new(AtomicBool::new(false)),
            progress: Arc::new(Mutex::new((0, 0, "等待开始".to_string()))),
            done: Arc::new(AtomicI32::new(0)),
            message: Arc::new(Mutex::new(out)),
            running: false,
        }
    }
}

/// 填组合框的辅助函数。
unsafe fn fill_combo(h: HWND, items: &[&str], sel: usize) {
    for it in items {
        SendMessageW(h, CB_ADDSTRING, 0, w(it).as_ptr() as isize);
    }
    SendMessageW(h, CB_SETCURSEL, sel, 0);
}

/// 导出对话框的窗口过程。
unsafe extern "system" fn export_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // 取窗口状态指针。
    let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut ExportDlg;
    match msg {
        WM_CREATE => {
            // lpParam 就是 Box::into_raw 出来的指针。
            let p = lp as *mut ExportDlg;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, p as isize);
            let dlg = &mut *p;
            dlg.hwnd = hwnd;
            let hf = app().hfont;
            // 左侧标签逐个创建并记录句柄（布局按顺序使用）。
            let mut mk_label = |text: &str, id: i32| {
                let h = create_child(hwnd, "STATIC", text, SS_LEFT, 0, id, hf);
                dlg.labels.push(h);
                h
            };
            // 第一列：标签与输入控件。
            mk_label("输出文件：", 3100);
            dlg.hpath = create_child(hwnd, "EDIT", "", WS_BORDER | ES_AUTOHSCROLL, WS_EX_CLIENTEDGE, IDC_E_PATH, hf);
            let cur = dlg.message.lock().unwrap().clone();
            set_window_text(dlg.hpath, &cur);
            create_child(hwnd, "BUTTON", "浏览...", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_E_BROWSE, hf);
            // 编码/封装/质量/加速四个下拉框。
            mk_label("编码格式：", 3101);
            dlg.hcombo_enc = create_child(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST | WS_VSCROLL, 0, IDC_E_ENC, hf);
            fill_combo(dlg.hcombo_enc, &["H.264 (AVC)", "HEVC (H.265)"], 0);
            mk_label("封装格式：", 3102);
            dlg.hcombo_form = create_child(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST | WS_VSCROLL, 0, IDC_E_FORM, hf);
            fill_combo(dlg.hcombo_form, &["MP4", "MKV"], 0);
            mk_label("质量：", 3103);
            dlg.hcombo_qual = create_child(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST | WS_VSCROLL, 0, IDC_E_QUAL, hf);
            fill_combo(dlg.hcombo_qual, &["高（CRF 小 / 10M）", "中（默认）", "低（体积小）"], 1);
            mk_label("GPU 加速：", 3104);
            dlg.hcombo_gpu = create_child(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST | WS_VSCROLL, 0, IDC_E_GPU, hf);
            fill_combo(dlg.hcombo_gpu, &["自动（NVENC/QSV/AMF → CPU）", "仅 CPU", "NVIDIA NVENC", "Intel QSV", "AMD AMF"], 0);
            // 列数 / 帧率输入框。
            mk_label("列数（10~800）：", 3105);
            dlg.hcols = create_child(hwnd, "EDIT", "300", WS_BORDER | ES_AUTOHSCROLL, WS_EX_CLIENTEDGE, IDC_E_COLS, hf);
            set_window_text(dlg.hcols, &format!("{}", dlg.def_columns));
            mk_label("帧率（1~60）：", 3106);
            dlg.hfps = create_child(hwnd, "EDIT", "24", WS_BORDER | ES_AUTOHSCROLL, WS_EX_CLIENTEDGE, IDC_E_FPS, hf);
            set_window_text(dlg.hfps, &format!("{}", dlg.def_fps));
            // 复选框。
            dlg.haudio = create_child(hwnd, "BUTTON", "保留音频（apad + shortest 防截断）", BS_AUTOCHECKBOX | WS_TABSTOP, 0, IDC_E_AUDIO, hf);
            dlg.hfill = create_child(hwnd, "BUTTON", "背景颜色填充", BS_AUTOCHECKBOX | WS_TABSTOP, 0, IDC_E_FILL, hf);
            SendMessageW(dlg.haudio, BM_SETCHECK, BST_CHECKED as usize, 0);
            // 背景填充沿用主界面当前设置。
            SendMessageW(dlg.hfill, BM_SETCHECK, if dlg.def_fill { BST_CHECKED as usize } else { 0 }, 0);
            // 源信息。
            dlg.hinfo = create_child(hwnd, "STATIC", "", SS_LEFT, 0, IDC_E_INFO, hf);
            // 进度条与状态文字。
            dlg.hprogress = create_child(hwnd, "msctls_progress32", "", 0, 0, IDC_E_PROGRESS, hf);
            SendMessageW(dlg.hprogress, PBM_SETRANGE32, 0, 100);
            dlg.hstatus = create_child(hwnd, "STATIC", "等待开始", SS_LEFT, 0, IDC_E_STATUS, hf);
            // 三个按钮。
            dlg.hstart = create_child(hwnd, "BUTTON", "开始导出", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_E_START, hf);
            dlg.hcancel = create_child(hwnd, "BUTTON", "取消导出", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_E_CANCEL, hf);
            dlg.hclose = create_child(hwnd, "BUTTON", "关闭", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_E_CLOSE, hf);
            EnableWindow(dlg.hcancel, 0);
            0
        }
        WM_SIZE => {
            if ptr.is_null() {
                return 0;
            }
            let dlg = &*ptr;
            let mut rc = RECT::default();
            GetClientRect(hwnd, &mut rc);
            let cw = rc.right;
            let pad = 14;
            let label_w = 96;
            let field_x = pad + label_w;
            let field_w = cw - field_x - pad;
            // 标签按创建顺序定位（0=输出文件 1=编码 2=封装 3=质量 4=GPU 5=列数 6=帧率）。
            let lab = |i: usize| dlg.labels.get(i).copied().unwrap_or(std::ptr::null_mut());
            // 行高与纵向游标。
            let mut y = 12;
            // 输出路径行。
            MoveWindow(lab(0), pad, y + 4, label_w, 20, 1);
            MoveWindow(dlg.hpath, field_x, y, field_w - 100, 26, 1);
            MoveWindow(GetDlgItem(hwnd, IDC_E_BROWSE), cw - pad - 90, y, 90, 26, 1);
            y += 36;
            // 四个下拉框各占一行。
            let half = (field_w - 14) / 2;
            MoveWindow(lab(1), pad, y + 4, label_w, 20, 1);
            MoveWindow(dlg.hcombo_enc, field_x, y, half, 200, 1);
            y += 32;
            MoveWindow(lab(2), pad, y + 4, label_w, 20, 1);
            MoveWindow(dlg.hcombo_form, field_x, y, half, 200, 1);
            y += 32;
            MoveWindow(lab(3), pad, y + 4, label_w, 20, 1);
            MoveWindow(dlg.hcombo_qual, field_x, y, half, 200, 1);
            y += 32;
            MoveWindow(lab(4), pad, y + 4, label_w, 20, 1);
            MoveWindow(dlg.hcombo_gpu, field_x, y, half, 200, 1);
            y += 36;
            // 列数/帧率：横向并排。
            MoveWindow(lab(5), pad, y + 4, 110, 20, 1);
            MoveWindow(dlg.hcols, pad + 112, y, 70, 24, 1);
            MoveWindow(lab(6), pad + 200, y + 4, 100, 20, 1);
            MoveWindow(dlg.hfps, pad + 302, y, 70, 24, 1);
            y += 34;
            // 复选框。
            MoveWindow(dlg.haudio, pad, y, field_w, 22, 1);
            y += 26;
            MoveWindow(dlg.hfill, pad, y, field_w, 22, 1);
            y += 28;
            // 源信息（多行）。
            MoveWindow(dlg.hinfo, pad, y, field_w, 44, 1);
            y += 48;
            // 进度条与状态。
            MoveWindow(dlg.hprogress, pad, y, field_w, 22, 1);
            y += 26;
            MoveWindow(dlg.hstatus, pad, y, field_w, 40, 1);
            // 按钮贴底。
            let by = rc.bottom - 44;
            MoveWindow(dlg.hstart, pad, by, 110, 30, 1);
            MoveWindow(dlg.hcancel, pad + 120, by, 110, 30, 1);
            MoveWindow(dlg.hclose, cw - pad - 90, by, 90, 30, 1);
            0
        }
        WM_COMMAND => {
            if ptr.is_null() {
                return 0;
            }
            let id = (wp & 0xFFFF) as i32;
            let dlg = &mut *ptr;
            match id {
                IDC_E_BROWSE => {
                    // 选输出文件。
                    let cur = ffi::get_window_text(dlg.hpath);
                    if let Some(p) = file_dialog(hwnd, "导出字符视频", "MP4 视频|*.mp4|Matroska 视频|*.mkv|所有文件|*.*", "mp4", true, &ffi::basename(&cur)) {
                        set_window_text(dlg.hpath, &p);
                    }
                }
                IDC_E_START => {
                    if dlg.running {
                        return 0;
                    }
                    // 读取界面参数。
                    let out = ffi::get_window_text(dlg.hpath);
                    if out.trim().is_empty() {
                        MessageBoxW(hwnd, w("请先指定输出文件路径。").as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONWARNING);
                        return 0;
                    }
                    let enc_idx = SendMessageW(dlg.hcombo_enc, CB_GETCURSEL, 0, 0);
                    let form_idx = SendMessageW(dlg.hcombo_form, CB_GETCURSEL, 0, 0);
                    let qual_idx = SendMessageW(dlg.hcombo_qual, CB_GETCURSEL, 0, 0);
                    let gpu_idx = SendMessageW(dlg.hcombo_gpu, CB_GETCURSEL, 0, 0);
                    let columns = ffi::get_window_text(dlg.hcols).trim().parse::<i32>().unwrap_or(app().columns).clamp(engine::MIN_COLUMNS, engine::MAX_COLUMNS);
                    let fps = ffi::get_window_text(dlg.hfps).trim().parse::<i32>().unwrap_or(app().fps).clamp(1, 60);
                    let audio = SendMessageW(dlg.haudio, BM_GETCHECK, 0, 0) == BST_CHECKED;
                    let fill = SendMessageW(dlg.hfill, BM_GETCHECK, 0, 0) == BST_CHECKED;
                    let matroska = form_idx == 1;
                    // 输出扩展名与封装保持一致，避免 mp4 里塞 matroska。
                    let mut out_path = out.trim().to_string();
                    let ext = ffi::ext_lower(&out_path);
                    if matroska && ext != "mkv" {
                        out_path = format!("{}.mkv", ffi::strip_ext(&out_path));
                    } else if !matroska && ext != "mp4" {
                        out_path = format!("{}.mp4", ffi::strip_ext(&out_path));
                    }
                    set_window_text(dlg.hpath, &out_path);
                    // 组装配置。
                    let cfg = ExportConfig {
                        input: dlg.input.clone(),
                        output: out_path.clone(),
                        columns,
                        fps,
                        encoder_pref: match gpu_idx {
                            1 => "cpu".to_string(),
                            2 => "nvenc".to_string(),
                            3 => "qsv".to_string(),
                            4 => "amf".to_string(),
                            _ => "auto".to_string(),
                        },
                        hevc: enc_idx == 1,
                        quality: qual_idx as i32,
                        fill_bg: fill,
                        matroska,
                        include_audio: audio,
                    };
                    // 重置状态并禁用/启用按钮。
                    dlg.cancel.store(false, Ordering::Relaxed);
                    dlg.done.store(0, Ordering::Relaxed);
                    *dlg.progress.lock().unwrap() = (0, 0, "正在准备…".to_string());
                    SendMessageW(dlg.hprogress, PBM_SETPOS, 0, 0);
                    set_window_text(dlg.hstatus, "正在准备…");
                    EnableWindow(dlg.hstart, 0);
                    EnableWindow(dlg.hcancel, 1);
                    dlg.running = true;
                    // 工作线程：导出全部在后台跑，界面继续响应消息。
                    let hw: usize = hwnd as usize;
                    let cancel = dlg.cancel.clone();
                    let progress = dlg.progress.clone();
                    let done = dlg.done.clone();
                    let message = dlg.message.clone();
                    std::thread::spawn(move || {
                        // 线程内自己找工具与图集（都不大，避免跨线程共享可变状态）。
                        let tools = Tools::find();
                        let atlas = Atlas::new();
                        let mut prog = |frames: u64, expected: u64, msg: &str| {
                            if let Ok(mut g) = progress.lock() {
                                *g = (frames, expected, msg.to_string());
                            }
                            unsafe { PostMessageW(hw as HWND, WM_EXPORT_PROGRESS, 0, 0) };
                        };
                        let outcome = export::export_video(&atlas, &tools, &cfg, &mut prog, &cancel);
                        // 结果文字统一放进 message（WM_EXPORT_DONE 里读取），这里只需要状态码。
                        let code = match outcome {
                            ExportOutcome::Ok(res) => {
                                *message.lock().unwrap() = format!("导出完成：{}\n编码器 {}，共 {} 帧", res.output, res.encoder, res.frames);
                                1
                            }
                            ExportOutcome::Cancelled => {
                                *message.lock().unwrap() = "已取消导出，临时文件已删除。".to_string();
                                2
                            }
                            ExportOutcome::Failed(e) => {
                                *message.lock().unwrap() = e;
                                3
                            }
                        };
                        done.store(code, Ordering::Relaxed);
                        unsafe { PostMessageW(hw as HWND, WM_EXPORT_DONE, code as usize, 0) };
                    });
                }
                IDC_E_CANCEL => {
                    // 只有正在导出时才有效。
                    if dlg.running {
                        dlg.cancel.store(true, Ordering::Relaxed);
                        set_window_text(dlg.hstatus, "正在取消…（等待子进程结束）");
                        EnableWindow(dlg.hcancel, 0);
                    }
                }
                IDC_E_CLOSE => {
                    // 运行中不允许关闭，避免线程操作已释放的窗口。
                    if dlg.running {
                        MessageBoxW(hwnd, w("正在导出，请先点击“取消导出”等待结束。").as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONWARNING);
                    } else {
                        DestroyWindow(hwnd);
                    }
                }
                _ => {}
            }
            0
        }
        WM_EXPORT_PROGRESS => {
            if ptr.is_null() {
                return 0;
            }
            let dlg = &*ptr;
            let (frames, expected, msg) = {
                let g = dlg.progress.lock().unwrap();
                (g.0, g.1, g.2.clone())
            };
            // 进度百分比：期望帧数未知时用不确定态（0）。
            let percent = if expected > 0 { ((frames as f64 / expected as f64) * 100.0).min(100.0) as usize } else { 0 };
            SendMessageW(dlg.hprogress, PBM_SETPOS, percent, 0);
            set_window_text(dlg.hstatus, &msg);
            0
        }
        WM_EXPORT_DONE => {
            if ptr.is_null() {
                return 0;
            }
            let dlg = &mut *ptr;
            let code = wp as i32;
            dlg.running = false;
            EnableWindow(dlg.hstart, 1);
            EnableWindow(dlg.hcancel, 0);
            let text = dlg.message.lock().unwrap().clone();
            let (title, icon, show) = match code {
                1 => ("导出完成", MB_ICONINFORMATION, format!("导出完成：\n{}", text)),
                2 => ("已取消", MB_ICONWARNING, "已取消导出，临时文件已删除。".to_string()),
                _ => ("导出失败", MB_ICONERROR, text),
            };
            SendMessageW(dlg.hprogress, PBM_SETPOS, if code == 1 { 100 } else { 0 }, 0);
            set_window_text(dlg.hstatus, &show);
            MessageBoxW(hwnd, w(&show).as_ptr(), w(&format!("徐某 ASCII · {}", title)).as_ptr(), MB_OK | icon);
            // 主窗口状态栏同步一下。
            update_status(app(), &format!("{}：{}", title, show.replace('\n', " ")));
            0
        }
        WM_CLOSE => {
            // 运行中拒绝关闭（等同“关闭”按钮的处理）。
            if !ptr.is_null() && (*ptr).running {
                MessageBoxW(hwnd, w("正在导出，请先点击“取消导出”等待结束。").as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONWARNING);
                return 0;
            }
            DestroyWindow(hwnd);
            0
        }
        WM_DESTROY => 0,
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}

/// 打开导出对话框（模态：禁用主窗口 + 自己的消息循环）。
fn open_export_dialog(app: &mut App) {
    // 没有视频时给出提示（导出视频需要源视频）。
    if !app.video_mode || app.player.path.is_empty() {
        unsafe { MessageBoxW(app.hwnd, w("请先打开一个视频，再导出字符视频。").as_ptr(), w("徐某 ASCII").as_ptr(), MB_OK | MB_ICONWARNING) };
        return;
    }
    unsafe {
        // 状态对象放进堆里，指针通过 lpParam 传给 WM_CREATE。
        let boxed = Box::new(ExportDlg::new(&app.player.path, app.columns, app.fps, app.fill_bg));
        let ptr = Box::into_raw(boxed);
        let hinst = GetModuleHandleW(std::ptr::null());
        // 屏幕居中。
        let sw = GetSystemMetrics(SM_CXSCREEN);
        let sh = GetSystemMetrics(SM_CYSCREEN);
        let dw = 640;
        let dh = 620;
        let hwnd = CreateWindowExW(
            WS_EX_DLGMODALFRAME,
            w(CLS_EXPORT).as_ptr(),
            w("导出字符视频 · 徐某 ASCII").as_ptr(),
            WS_POPUP | WS_CAPTION | WS_SYSMENU,
            (sw - dw) / 2,
            (sh - dh) / 2,
            dw,
            dh,
            app.hwnd,
            std::ptr::null_mut(),
            hinst,
            ptr as *mut std::ffi::c_void,
        );
        if hwnd.is_null() {
            // 创建失败：回收内存。
            drop(Box::from_raw(ptr));
            return;
        }
        // 禁用主窗口，形成模态效果。
        EnableWindow(app.hwnd, 0);
        ShowWindow(hwnd, SW_SHOW);
        UpdateWindow(hwnd);
        // 模态消息循环：直到对话框被销毁。
        let mut msg: MSG = std::mem::zeroed();
        loop {
            let r = GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0);
            if r == 0 {
                // 收到 WM_QUIT（主窗口退出了）：把退出消息重新投递，交给外层循环收尾。
                PostQuitMessage(msg.w_param as i32);
                break;
            }
            if r < 0 {
                break;
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
            // 对话框已销毁 → 结束模态循环。
            if IsWindow(hwnd) == 0 {
                break;
            }
        }
        // 恢复主窗口并释放对话框状态。
        EnableWindow(app.hwnd, 1);
        drop(Box::from_raw(ptr));
    }
}

// ============================================================================
// 窗口过程
// ============================================================================

/// 画布窗口过程：黑底 + 等比居中绘制字符画，空状态画提示文字。
unsafe extern "system" fn canvas_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_PAINT => {
            let mut ps: PAINTSTRUCT = std::mem::zeroed();
            let hdc = BeginPaint(hwnd, &mut ps);
            let mut rc = RECT::default();
            GetClientRect(hwnd, &mut rc);
            // 黑底（用系统画刷临时创建，画完立刻删）。
            let black = CreateSolidBrush(0x0000_0000);
            FillRect(hdc, &rc, black);
            DeleteObject(black);
            let a = app();
            if !a.art.is_empty() && a.art_w > 0 && a.art_h > 0 {
                // 等比最大填充：取宽高缩放比的较小值。
                let sx = rc.right as f64 / a.art_w as f64;
                let sy = rc.bottom as f64 / a.art_h as f64;
                let s = sx.min(sy).max(0.01);
                let dw = (a.art_w as f64 * s) as i32;
                let dh = (a.art_h as f64 * s) as i32;
                let dx = (rc.right - dw) / 2;
                let dy = (rc.bottom - dh) / 2;
                // 24bpp 位图信息：高度为负表示自上而下存储。
                let bmi = BITMAPINFO {
                    bmi_header: BITMAPINFOHEADER {
                        bi_size: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                        bi_width: a.art_w,
                        bi_height: -a.art_h,
                        bi_planes: 1,
                        bi_bit_count: 24,
                        bi_compression: BI_RGB,
                        bi_size_image: 0,
                        bi_x_pels_per_meter: 0,
                        bi_y_pels_per_meter: 0,
                        bi_clr_used: 0,
                        bi_clr_important: 0,
                    },
                    bmi_colors: [0; 3],
                };
                SetStretchBltMode(hdc, COLORONCOLOR);
                StretchDIBits(hdc, dx, dy, dw, dh, 0, 0, a.art_w, a.art_h, a.art.as_ptr(), &bmi, DIB_RGB_COLORS, SRCCOPY);
            } else {
                // 空状态提示。
                SetBkMode(hdc, TRANSPARENT);
                SetTextColor(hdc, 0x0090_9090);
                let hint = w("拖入视频或图片，或点击右侧“打开视频”开始\n字符格 4×8 px · 列数可调 10~800 · 徐某");
                let mut tr = rc;
                DrawTextW(hdc, hint.as_ptr(), -1, &mut tr, DT_CENTER | DT_VCENTER | DT_WORDBREAK);
            }
            EndPaint(hwnd, &ps);
            0
        }
        WM_ERASEBKGND => 1,
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}

/// 主窗口过程。
unsafe extern "system" fn main_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_CREATE => {
            let a = app();
            a.hwnd = hwnd;
            let hinst = GetModuleHandleW(std::ptr::null());
            // 统一字体：微软雅黑 9 号（系统中文字体，保证中文标签不糊）。
            a.hfont = CreateFontW(-15, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET as u32, 0, 0, 0, VARIABLE_PITCH as u32, w("Microsoft YaHei").as_ptr());
            a.hfont_hint = CreateFontW(-22, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET as u32, 0, 0, 0, VARIABLE_PITCH as u32, w("Microsoft YaHei").as_ptr());
            // 画布。
            let canvas_cls = w(CLS_CANVAS);
            a.hcanvas = CreateWindowExW(0, canvas_cls.as_ptr(), w("").as_ptr(), WS_CHILD | WS_VISIBLE | WS_CLIPCHILDREN, 0, 0, 10, 10, hwnd, std::ptr::null_mut(), hinst, std::ptr::null_mut());
            // 状态栏（两段：左提示、右信息）。
            let sb_cls = w("msctls_statusbar32");
            a.hstatus = CreateWindowExW(0, sb_cls.as_ptr(), w("").as_ptr(), WS_CHILD | WS_VISIBLE, 0, 0, 10, 10, hwnd, 1 as usize as HMENU, hinst, std::ptr::null_mut());
            SendMessageW(a.hstatus, WM_SETFONT, a.hfont as usize, 1);
            // 右侧面板控件。
            let hf = a.hfont;
            let mut pc: Vec<HWND> = Vec::new();
            pc.push(create_child(hwnd, "BUTTON", "打开视频", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_OPEN_VIDEO, hf));
            pc.push(create_child(hwnd, "BUTTON", "打开图片", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_OPEN_IMAGE, hf));
            pc.push(create_child(hwnd, "BUTTON", "播放 / 暂停", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_PLAY, hf));
            pc.push(create_child(hwnd, "BUTTON", "停止", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_STOP, hf));
            pc.push(create_child(hwnd, "BUTTON", "保存字符画 PNG", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_SAVE_PNG, hf));
            pc.push(create_child(hwnd, "BUTTON", "导出 TXT 字符画", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_EXPORT_TXT, hf));
            pc.push(create_child(hwnd, "BUTTON", "导出字符视频...", BS_PUSHBUTTON | WS_TABSTOP, 0, IDC_EXPORT_VIDEO, hf));
            pc.push(create_child(hwnd, "STATIC", &format!("字符列数：{}", a.columns), SS_LEFT, 0, IDC_LABEL_COLS, hf));
            let sl = create_child(hwnd, "msctls_trackbar32", "", TBS_HORZ | TBS_AUTOTICKS | WS_TABSTOP, 0, IDC_SLIDER_COLS, hf);
            SendMessageW(sl, TBM_SETRANGE, 1, ((engine::MAX_COLUMNS as isize) << 16) | (engine::MIN_COLUMNS as isize));
            SendMessageW(sl, TBM_SETPOS, 1, a.columns as isize);
            pc.push(sl);
            pc.push(create_child(hwnd, "STATIC", &format!("字符帧率：{} fps", a.fps), SS_LEFT, 0, IDC_LABEL_FPS, hf));
            let sf = create_child(hwnd, "msctls_trackbar32", "", TBS_HORZ | TBS_AUTOTICKS | WS_TABSTOP, 0, IDC_SLIDER_FPS, hf);
            SendMessageW(sf, TBM_SETRANGE, 1, (60isize << 16) | 1isize);
            SendMessageW(sf, TBM_SETPOS, 1, a.fps as isize);
            pc.push(sf);
            pc.push(create_child(hwnd, "STATIC", &format!("音量：{}", a.volume), SS_LEFT, 0, IDC_LABEL_VOL, hf));
            let sv = create_child(hwnd, "msctls_trackbar32", "", TBS_HORZ | TBS_AUTOTICKS | WS_TABSTOP, 0, IDC_SLIDER_VOL, hf);
            SendMessageW(sv, TBM_SETRANGE, 1, (100isize << 16) | 0isize);
            SendMessageW(sv, TBM_SETPOS, 1, a.volume as isize);
            pc.push(sv);
            let chk = create_child(hwnd, "BUTTON", "背景颜色填充", BS_AUTOCHECKBOX | WS_TABSTOP, 0, IDC_FILL, hf);
            SendMessageW(chk, BM_SETCHECK, BST_CHECKED as usize, 0);
            pc.push(chk);
            pc.push(create_child(hwnd, "STATIC", "V6 字符视频导出器 · Rust 桌面版\n拖入视频或图片即可打开。\n长视频修复：apad + shortest、\n帧数与时长双重校验、同名 _1 不覆盖。\n署名：徐某", SS_LEFT, 0, IDC_DETAIL, hf));
            a.panel_controls = pc;
            // 菜单与拖拽。
            a.hmenu = build_menu();
            SetMenu(hwnd, a.hmenu);
            DragAcceptFiles(hwnd, 1);
            // 定时器：30ms 拉一次最新帧（约 33fps，渲染跟不上自动丢帧）。
            SetTimer(hwnd, 1, 30, std::ptr::null_mut());
            0
        }
        WM_SIZE => {
            let a = app();
            let mut rc = RECT::default();
            GetClientRect(hwnd, &mut rc);
            let cw = rc.right;
            let ch = rc.bottom;
            // 状态栏贴底。
            MoveWindow(a.hstatus, 0, ch - STATUS_H, cw, STATUS_H, 1);
            let mut parts: [i32; 2] = [cw - 400, -1];
            SendMessageW(a.hstatus, SB_SETPARTS, 2, parts.as_mut_ptr() as isize);
            // 画布占左侧剩余区域。
            let canvas_w = if a.panel_visible { (cw - PANEL_W).max(80) } else { cw };
            MoveWindow(a.hcanvas, 0, 0, canvas_w, ch - STATUS_H, 1);
            // 面板逐个控件定位（紧凑的固定布局，窗口变高时说明文字自动下移）。
            if a.panel_visible {
                let px = canvas_w + 14;
                let pw = PANEL_W - 28;
                let h = |id: i32| GetDlgItem(hwnd, id);
                let mut y = 12;
                MoveWindow(h(IDC_OPEN_VIDEO), px, y, (pw - 8) / 2, 32, 1);
                MoveWindow(h(IDC_OPEN_IMAGE), px + (pw - 8) / 2 + 8, y, (pw - 8) / 2, 32, 1);
                y += 40;
                MoveWindow(h(IDC_PLAY), px, y, (pw - 8) / 2, 32, 1);
                MoveWindow(h(IDC_STOP), px + (pw - 8) / 2 + 8, y, (pw - 8) / 2, 32, 1);
                y += 40;
                MoveWindow(h(IDC_SAVE_PNG), px, y, pw, 32, 1);
                y += 38;
                MoveWindow(h(IDC_EXPORT_TXT), px, y, pw, 32, 1);
                y += 38;
                MoveWindow(h(IDC_EXPORT_VIDEO), px, y, pw, 34, 1);
                y += 46;
                MoveWindow(h(IDC_LABEL_COLS), px, y, pw, 20, 1);
                y += 20;
                MoveWindow(h(IDC_SLIDER_COLS), px, y, pw, 32, 1);
                y += 38;
                MoveWindow(h(IDC_LABEL_FPS), px, y, pw, 20, 1);
                y += 20;
                MoveWindow(h(IDC_SLIDER_FPS), px, y, pw, 32, 1);
                y += 38;
                MoveWindow(h(IDC_LABEL_VOL), px, y, pw, 20, 1);
                y += 20;
                MoveWindow(h(IDC_SLIDER_VOL), px, y, pw, 32, 1);
                y += 40;
                MoveWindow(h(IDC_FILL), px, y, pw, 24, 1);
                y += 32;
                // 说明文字占到底。
                let detail_h = (ch - STATUS_H - y - 8).max(60);
                MoveWindow(h(IDC_DETAIL), px, y, pw, detail_h, 1);
            }
            // 面板显隐：统一设置控件可见性。
            for &c in a.panel_controls.iter() {
                ShowWindow(c, if a.panel_visible { SW_SHOW } else { SW_HIDE });
            }
            InvalidateRect(a.hcanvas, std::ptr::null(), 1);
            0
        }
        WM_TIMER => {
            let a = app();
            if wp == 1 {
                // 播放中：取最新一帧渲染。
                if a.video_mode && a.player.playing {
                    let seq = a.player.seq();
                    if seq != a.last_seq {
                        if let Some(grid) = a.player.take_frame() {
                            a.last_seq = seq;
                            render_grid_frame(a, &grid);
                            let pos = a.player.position();
                            let left = format!("正在播放：{}（{:.1} 秒）", ffi::basename(&a.player.path), pos);
                            update_status(a, &left);
                        }
                    }
                }
            } else if wp == 2 {
                // 截图模式：保存整个客户区后退出。
                let (path_opt, output) = match a.snapshot.as_ref() {
                    Some((_, out)) => (true, out.clone()),
                    None => (false, String::new()),
                };
                if path_opt {
                    a.snapshot_saved = capture_window(hwnd, &output);
                    KillTimer(hwnd, 2);
                    PostQuitMessage(0);
                }
            }
            0
        }
        WM_HSCROLL => {
            let a = app();
            let ctrl = lp as HWND;
            // 判断是哪个滑块发来的。
            if ctrl == GetDlgItem(hwnd, IDC_SLIDER_COLS) {
                let v = SendMessageW(ctrl, TBM_GETPOS, 0, 0) as i32;
                if v != a.columns {
                    a.columns = v.clamp(engine::MIN_COLUMNS, engine::MAX_COLUMNS);
                    set_window_text(GetDlgItem(hwnd, IDC_LABEL_COLS), &format!("字符列数：{}", a.columns));
                    if a.video_mode {
                        // 视频模式：按当前位置重新解码（列数变了网格尺寸也变了）。
                        if a.player.playing {
                            let pos = a.player.position();
                            a.player.start(&a.tools, pos);
                        }
                    } else {
                        render_image(a);
                    }
                    update_status(a, "列数已调整");
                }
            } else if ctrl == GetDlgItem(hwnd, IDC_SLIDER_FPS) {
                let v = SendMessageW(ctrl, TBM_GETPOS, 0, 0) as i32;
                if v != a.fps {
                    a.fps = v.clamp(1, 60);
                    set_window_text(GetDlgItem(hwnd, IDC_LABEL_FPS), &format!("字符帧率：{} fps", a.fps));
                    if a.video_mode && a.player.playing {
                        let pos = a.player.position();
                        a.player.fps = a.fps;
                        a.player.start(&a.tools, pos);
                    }
                    update_status(a, "帧率已调整");
                }
            } else if ctrl == GetDlgItem(hwnd, IDC_SLIDER_VOL) {
                let v = SendMessageW(ctrl, TBM_GETPOS, 0, 0) as i32;
                if v != a.volume {
                    a.volume = v.clamp(0, 100);
                    set_window_text(GetDlgItem(hwnd, IDC_LABEL_VOL), &format!("音量：{}", a.volume));
                    if a.video_mode {
                        a.player.set_volume(&a.tools, a.volume);
                    }
                    update_status(a, &format!("音量：{}", a.volume));
                }
            }
            0
        }
        WM_COMMAND => {
            let a = app();
            let id = (wp & 0xFFFF) as i32;
            match id {
                x if x as usize == IDM_OPEN_VIDEO || x == IDC_OPEN_VIDEO => {
                    if let Some(p) = file_dialog(hwnd, "打开视频", "视频文件|*.mp4;*.avi;*.mkv;*.mov;*.wmv;*.flv;*.webm;*.m4v;*.mpg;*.mpeg|所有文件|*.*", "mp4", false, "") {
                        open_video(a, &p);
                    }
                }
                x if x as usize == IDM_OPEN_IMAGE || x == IDC_OPEN_IMAGE => {
                    if let Some(p) = file_dialog(hwnd, "打开图片", "图片文件|*.bmp;*.png;*.jpg;*.jpeg;*.gif;*.webp|所有文件|*.*", "png", false, "") {
                        open_image(a, &p);
                    }
                }
                x if x as usize == IDM_SAVE_PNG || x == IDC_SAVE_PNG => save_png_dialog(a),
                x if x as usize == IDM_EXPORT_TXT || x == IDC_EXPORT_TXT => export_txt_dialog(a),
                x if x as usize == IDM_EXPORT_VIDEO || x == IDC_EXPORT_VIDEO => open_export_dialog(a),
                x if x as usize == IDM_PLAY || x == IDC_PLAY => toggle_play(a),
                x if x as usize == IDM_STOP || x == IDC_STOP => stop_play(a),
                x if x as usize == IDM_PANEL => {
                    // 控制面板显隐切换（菜单勾选状态同步）。
                    a.panel_visible = !a.panel_visible;
                    CheckMenuItem(a.hmenu, IDM_PANEL as u32, MF_BYCOMMAND | if a.panel_visible { MF_CHECKED } else { MF_UNCHECKED });
                    // 触发一次 WM_SIZE 重新布局。
                    let mut rc = RECT::default();
                    GetClientRect(hwnd, &mut rc);
                    SendMessageW(hwnd, WM_SIZE, 0, ((rc.bottom as isize) << 16) | (rc.right as isize & 0xFFFF));
                }
                x if x as usize == IDM_ABOUT => show_about(a),
                x if x as usize == IDM_EXIT => {
                    DestroyWindow(hwnd);
                }
                x if x == IDC_FILL => {
                    // 背景填充复选框。
                    a.fill_bg = SendMessageW(GetDlgItem(hwnd, IDC_FILL), BM_GETCHECK, 0, 0) == BST_CHECKED;
                    if a.video_mode {
                        // 视频模式用上一帧网格重渲染（不重新解码）。
                        if let Some(grid) = a.last_grid.clone() {
                            render_grid_frame(a, &grid);
                        }
                    } else {
                        render_image(a);
                    }
                    update_status(a, if a.fill_bg { "背景颜色填充：开" } else { "背景颜色填充：关" });
                }
                _ => {}
            }
            0
        }
        WM_KEYDOWN => {
            let a = app();
            // 只有主窗口有焦点时才处理（编辑框等控件不拦截）。
            let ctrl_down = GetKeyState(VK_CONTROL) < 0;
            let vk = wp as i32;
            if vk == VK_SPACE {
                toggle_play(a);
                return 0;
            }
            if ctrl_down {
                match vk {
                    VK_O => {
                        if let Some(p) = file_dialog(hwnd, "打开视频", "视频文件|*.mp4;*.avi;*.mkv;*.mov;*.wmv;*.flv;*.webm;*.m4v|所有文件|*.*", "mp4", false, "") {
                            open_video(a, &p);
                        }
                    }
                    VK_S => save_png_dialog(a),
                    VK_E => open_export_dialog(a),
                    VK_T => export_txt_dialog(a),
                    VK_Q => {
                        DestroyWindow(hwnd);
                    }
                    _ => {}
                }
            }
            0
        }
        WM_DROPFILES => {
            // 拖入文件：取第一个路径，按扩展名决定视频还是图片。
            let a = app();
            let drop = wp as HANDLE;
            let mut buf: Vec<u16> = vec![0; 1024];
            let n = DragQueryFileW(drop, 0, buf.as_mut_ptr(), 1024);
            DragFinish(drop);
            if n > 0 {
                let path = ffi::from_wide(&buf);
                let ext = ffi::ext_lower(&path);
                // 常见图片扩展名走图片分支，其它当视频。
                if ["bmp", "png", "jpg", "jpeg", "gif", "webp"].contains(&ext.as_str()) {
                    open_image(a, &path);
                } else {
                    open_video(a, &path);
                }
            }
            0
        }
        WM_PAINT => {
            // 主窗口本身只需要验证重绘区域（背景由系统画刷填充）。
            let mut ps: PAINTSTRUCT = std::mem::zeroed();
            let hdc = BeginPaint(hwnd, &mut ps);
            EndPaint(hwnd, &ps);
            let _ = hdc;
            0
        }
        WM_CLOSE => {
            DestroyWindow(hwnd);
            0
        }
        WM_DESTROY => {
            // 停止播放、关闭定时器、退出消息循环。
            let a = app();
            a.player.close();
            KillTimer(hwnd, 1);
            KillTimer(hwnd, 2);
            PostQuitMessage(0);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}

// ============================================================================
// 截图
// ============================================================================

/// 把窗口客户区抓成 PNG（BitBlt 到 DIB，再转 RGB 存盘）。
unsafe fn capture_window(hwnd: HWND, path: &str) -> bool {
    let mut rc = RECT::default();
    GetClientRect(hwnd, &mut rc);
    let (cw, ch) = (rc.right, rc.bottom);
    if cw <= 0 || ch <= 0 {
        return false;
    }
    // 屏幕 DC 与内存 DC。
    let src = GetDC(hwnd);
    let mem = CreateCompatibleDC(src);
    // 32bpp 自上而下 DIB。
    let bmi = BITMAPINFO {
        bmi_header: BITMAPINFOHEADER {
            bi_size: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            bi_width: cw,
            bi_height: -ch,
            bi_planes: 1,
            bi_bit_count: 32,
            bi_compression: BI_RGB,
            bi_size_image: 0,
            bi_x_pels_per_meter: 0,
            bi_y_pels_per_meter: 0,
            bi_clr_used: 0,
            bi_clr_important: 0,
        },
        bmi_colors: [0; 3],
    };
    let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
    let bmp = CreateDIBSection(mem, &bmi, DIB_RGB_COLORS, &mut bits, std::ptr::null_mut(), 0);
    if bmp.is_null() || bits.is_null() {
        DeleteDC(mem);
        ReleaseDC(hwnd, src);
        return false;
    }
    let old = SelectObject(mem, bmp);
    BitBlt(mem, 0, 0, cw, ch, src, 0, 0, SRCCOPY);
    // BGRA → RGB。
    let px = bits as *const u8;
    let mut rgb = vec![0u8; (cw as usize) * (ch as usize) * 3];
    for y in 0..ch as usize {
        for x in 0..cw as usize {
            let s = (y * cw as usize + x) * 4;
            let d = (y * cw as usize + x) * 3;
            rgb[d] = *px.add(s + 2);
            rgb[d + 1] = *px.add(s + 1);
            rgb[d + 2] = *px.add(s);
        }
    }
    // 释放 GDI 对象。
    SelectObject(mem, old);
    DeleteObject(bmp);
    DeleteDC(mem);
    ReleaseDC(hwnd, src);
    imgio::save_image(path, &rgb, cw, ch)
}

// ============================================================================
// 入口
// ============================================================================

/// 注册窗口类（主窗口 + 画布 + 导出对话框）。
unsafe fn register_classes(hinst: HINSTANCE) -> bool {
    // 画布背景刷：黑色。
    let black = CreateSolidBrush(0x0000_0000);
    // 主窗口。
    let mut wc: WNDCLASSEXW = std::mem::zeroed();
    wc.cb_size = std::mem::size_of::<WNDCLASSEXW>() as u32;
    wc.style = 0x0002; // CS_HREDRAW | CS_VREDRAW
    wc.lpfn_wnd_proc = Some(main_proc);
    wc.h_instance = hinst;
    wc.h_icon = LoadImageW(hinst, 1 as *const u16, IMAGE_ICON, 0, 0, LR_DEFAULTSIZE | LR_SHARED) as HICON;
    if wc.h_icon.is_null() {
        // 资源里没有图标（没编 .rc）时用系统默认图标。
        wc.h_icon = LoadIconW(std::ptr::null_mut(), IDI_APPLICATION);
    }
    wc.h_cursor = LoadImageW(std::ptr::null_mut(), IDC_ARROW, 2, 0, 0, LR_SHARED) as HCURSOR;
    wc.hbr_background = (COLOR_WINDOW_BRUSH + 1) as HBRUSH;
    // 类名必须先绑定成变量，保证指针在 RegisterClassExW 期间有效（临时量会在语句结束释放）。
    let name_main = w(CLS_MAIN);
    wc.lpsz_class_name = name_main.as_ptr();
    if RegisterClassExW(&wc) == 0 {
        return false;
    }
    // 画布窗口（黑底，自定义绘制）。
    let mut cc: WNDCLASSEXW = std::mem::zeroed();
    cc.cb_size = std::mem::size_of::<WNDCLASSEXW>() as u32;
    cc.style = 0x0003;
    cc.lpfn_wnd_proc = Some(canvas_proc);
    cc.h_instance = hinst;
    cc.h_cursor = wc.h_cursor;
    cc.hbr_background = black;
    let name_canvas = w(CLS_CANVAS);
    cc.lpsz_class_name = name_canvas.as_ptr();
    if RegisterClassExW(&cc) == 0 {
        return false;
    }
    // 导出对话框。
    let mut ec: WNDCLASSEXW = std::mem::zeroed();
    ec.cb_size = std::mem::size_of::<WNDCLASSEXW>() as u32;
    ec.style = 0x0003;
    ec.lpfn_wnd_proc = Some(export_proc);
    ec.h_instance = hinst;
    ec.h_cursor = wc.h_cursor;
    ec.hbr_background = (COLOR_WINDOW_BRUSH + 1) as HBRUSH;
    let name_export = w(CLS_EXPORT);
    ec.lpsz_class_name = name_export.as_ptr();
    RegisterClassExW(&ec) != 0
}

/// 创建窗口并跑消息循环。`snapshot` 为截图模式的 (输入, 输出png, 列数)；
/// `open_path` 为命令行直接指定的媒体文件（拖动 exe 图标/“打开方式”时用）。
unsafe fn run_impl(snapshot: Option<(String, String, i32)>, open_path: Option<String>) -> i32 {
    // 高 DPI 适配（避免字体模糊）。
    SetProcessDPIAware();
    // 初始化公共控件（状态栏/进度条/滑块）。
    let icc = INITCOMMONCONTROLSEX { dw_size: std::mem::size_of::<INITCOMMONCONTROLSEX>() as u32, dw_icc: ICC_BAR_CLASSES };
    InitCommonControlsEx(&icc);
    // GDI+ 初始化（读图用）。
    imgio::gdiplus_init();
    let hinst = GetModuleHandleW(std::ptr::null());
    if !register_classes(hinst) {
        return 1;
    }
    // 先构造程序状态，再建窗口（WM_CREATE 里会用到）。
    let mut state = Box::new(App {
        hwnd: std::ptr::null_mut(),
        hcanvas: std::ptr::null_mut(),
        hstatus: std::ptr::null_mut(),
        hmenu: std::ptr::null_mut(),
        hfont: std::ptr::null_mut(),
        hfont_hint: std::ptr::null_mut(),
        atlas: Atlas::new(),
        tools: Tools::find(),
        columns: 300,
        fps: 24,
        volume: 50,
        fill_bg: true,
        player: Player::new(),
        image: None,
        video_mode: false,
        last_grid: None,
        art: Vec::new(),
        art_w: 0,
        art_h: 0,
        last_seq: 0,
        panel_visible: true,
        panel_controls: Vec::new(),
        snapshot: None,
        snapshot_saved: false,
    });
    // 截图模式：预置参数。
    if let Some((input, output, columns)) = snapshot.clone() {
        state.columns = columns.clamp(engine::MIN_COLUMNS, engine::MAX_COLUMNS);
        state.snapshot = Some((input.clone(), output));
    }
    // 把 Box 的生命周期延长到程序结束，并把指针写进全局。
    let raw = Box::into_raw(state);
    APP = raw;
    // 启动时要打开的文件：截图模式取截图输入，否则用命令行给的路径。
    let startup_file: Option<String> = snapshot.as_ref().map(|s| s.0.clone()).or(open_path);
    // 创建主窗口。
    let hwnd = CreateWindowExW(
        0,
        w(CLS_MAIN).as_ptr(),
        w(&format!("徐某 ASCII 字符视频渲染器 · Rust 桌面版 · {}", engine::style_name())).as_ptr(),
        WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT,
        CW_USEDEFAULT,
        1180,
        780,
        std::ptr::null_mut(),
        std::ptr::null_mut(),
        hinst,
        std::ptr::null_mut(),
    );
    if hwnd.is_null() {
        return 1;
    }
    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);
    // 打开启动文件（图片走静态渲染，视频走解码播放）。
    if let Some(input) = startup_file {
        let ext = ffi::ext_lower(&input);
        let is_image = ["bmp", "png", "jpg", "jpeg", "gif", "webp"].contains(&ext.as_str());
        if is_image {
            open_image(&mut *raw, &input);
        } else {
            open_video(&mut *raw, &input);
        }
        InvalidateRect((*raw).hcanvas, std::ptr::null(), 1);
        UpdateWindow((*raw).hcanvas);
        // 截图模式：图片 600ms、视频 3 秒（留出解码与首帧渲染时间）后截图。
        if (*raw).snapshot.is_some() {
            SetTimer(hwnd, 2, if is_image { 600 } else { 3000 }, std::ptr::null_mut());
        }
    }
    // 消息循环。
    let mut msg: MSG = std::mem::zeroed();
    while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    // 退出码取 WM_QUIT 的 wParam（通常是 0）。
    let mut rc = msg.w_param as i32;
    // 截图模式：只要文件写成功就返回 0。
    if (*raw).snapshot.is_some() {
        rc = if (*raw).snapshot_saved { 0 } else { 1 };
    }
    // 销毁全局状态（进程即将退出，这里只是为了不留悬垂指针）。
    drop(Box::from_raw(raw));
    APP = std::ptr::null_mut();
    rc
}

/// 启动 GUI 主函数。
pub fn run() -> i32 {
    unsafe { run_impl(None, None) }
}

/// 带一个媒体文件启动 GUI（命令行参数是文件路径时）。
pub fn run_with(path: &str) -> i32 {
    unsafe { run_impl(None, Some(path.to_string())) }
}

/// `--ui-snapshot`：打开窗口渲染图片/视频并截图（用于自动化验证界面）。
pub fn snapshot(input: &str, output: &str, columns: i32) -> i32 {
    unsafe { run_impl(Some((input.to_string(), output.to_string(), columns)), None) }
}
