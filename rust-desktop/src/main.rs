//! 徐某 ASCII 字符视频渲染器 —— Rust 桌面版入口。
//!
//! 两种运行模式（与其它 22 个语言版本一致）：
//!   1. 不带参数：打开图形界面（主窗口 + 控制面板 + 画布）；
//!   2. 带参数：命令行模式（--selftest / --render / --export-text / --probe /
//!      --export-video / --ui-snapshot），输出结果后按退出码返回。
//!
//! 为什么用 `windows_subsystem = "windows"`：GUI 程序不该弹出黑框控制台。
//! 命令行模式下由 `ffi::attach_console()` 主动附加到启动它的控制台，
//! 输出依旧能回到 PowerShell/cmd，退出码也照常返回。
#![windows_subsystem = "windows"]

mod atlas;
mod cli;
mod engine;
mod export;
mod ffi;
mod gui;
mod imgio;
mod media;
mod player;
mod png;

fn main() {
    // 取命令行参数（跳过 argv[0]）。
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        // 无参数 → 图形界面。
        std::process::exit(gui::run());
    }
    if args.len() == 1 && !args[0].starts_with("--") {
        // 只给了一个文件路径（拖动图标到 exe / “打开方式”）→ 打开界面并直接播放。
        std::process::exit(gui::run_with(&args[0]));
    }
    // 有参数 → 命令行模式：先附加控制台，保证输出可见。
    ffi::attach_console();
    // 分发子命令并按其返回码退出（--selftest 成功为 0）。
    let rc = cli::dispatch(&args);
    std::process::exit(rc);
}
