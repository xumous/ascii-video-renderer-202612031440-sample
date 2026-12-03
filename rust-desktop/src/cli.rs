//! 命令行子命令（含自检），与 SPEC 第 7 节、其它语言版本完全对齐。
//!
//! 退出码约定（便于批处理统一判断）：
//!   0 成功 / 1 内部失败 / 2 参数错误 / 3 渲染或保存失败 / 4 导出失败 / 5 探测失败
//! 输出的结果行（rendered / exported / video …）与 Python、C、C# 版本一致，
//! 这样同一套脚本可以直接比对 23 个版本的产物。
use crate::engine::{self, Atlas};
use crate::export::{self, ExportConfig, ExportOutcome};
use crate::ffi;
use crate::imgio;
use crate::media::{self, Tools};
use crate::player;
use std::sync::atomic::AtomicBool;

/// 把参数转成整数，失败返回缺省值。
fn arg_int(args: &[String], idx: usize, def: i32) -> i32 {
    args.get(idx).and_then(|s| s.trim().parse::<i32>().ok()).unwrap_or(def)
}

/// 写文本文件（二进制写，保证 \n 不被转成 \r\n，跨平台比对一致）。
fn write_text_file(path: &str, text: &str) -> bool {
    std::fs::write(path, text.as_bytes()).is_ok()
}

/// 生成渐变测试图：R 沿 x、G 沿 y、B 取平均，三通道都有梯度。
fn make_gradient(w: i32, h: i32) -> Vec<u8> {
    let mut data = vec![0u8; (w * h * 3) as usize];
    for y in 0..h {
        for x in 0..w {
            let p = ((y * w + x) * 3) as usize;
            // 归一化到 0~255。
            let r = (x * 255 / (w - 1).max(1)) as u8;
            let g = (y * 255 / (h - 1).max(1)) as u8;
            data[p] = r;
            data[p + 1] = g;
            data[p + 2] = ((r as i32 + g as i32) / 2) as u8;
        }
    }
    data
}

/// `--render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]`
fn cmd_render(args: &[String]) -> i32 {
    if args.len() < 2 {
        ffi::print_line("用法：--render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]");
        return 2;
    }
    let columns = arg_int(args, 2, 300);
    let cw = arg_int(args, 3, engine::CELL_W);
    let ch = arg_int(args, 4, engine::CELL_H);
    let fill = args.get(5).map(|s| s != "0").unwrap_or(true);
    // 图集（渲染必需）。
    let atlas = Atlas::new();
    if !atlas.is_ready() {
        ffi::print_line("图集加载失败");
        return 3;
    }
    // 读源图。
    let Some(img) = imgio::load_image(&args[0]) else {
        ffi::print_line(&format!("无法读取图片：{}", args[0]));
        return 2;
    };
    // 渲染。
    let (art, aw, ah) = engine::render_frame(&atlas, &img.data, img.w, img.h, columns, cw, ch, fill);
    if art.is_empty() {
        ffi::print_line(&format!("渲染失败：{}", args[0]));
        return 3;
    }
    // 保存（按扩展名决定 PNG/JPEG）。
    if !imgio::save_image(&args[1], &art, aw, ah) {
        ffi::print_line(&format!("保存失败：{}", args[1]));
        return 3;
    }
    ffi::print_line(&format!("rendered {} {}x{}", args[1], aw, ah));
    0
}

/// `--export-text 输入图片 输出txt [列数]`
fn cmd_export_text(args: &[String]) -> i32 {
    if args.len() < 2 {
        ffi::print_line("用法：--export-text 输入图片 输出txt [列数]");
        return 2;
    }
    let columns = arg_int(args, 2, 300);
    let atlas = Atlas::new();
    if !atlas.is_ready() {
        ffi::print_line("图集加载失败");
        return 3;
    }
    let Some(img) = imgio::load_image(&args[0]) else {
        ffi::print_line(&format!("无法读取图片：{}", args[0]));
        return 2;
    };
    let text = engine::text_art(&atlas, &img.data, img.w, img.h, columns);
    if text.is_empty() {
        ffi::print_line("生成字符文本失败");
        return 3;
    }
    if !write_text_file(&args[1], &text) {
        ffi::print_line(&format!("导出 TXT 失败：{}", args[1]));
        return 3;
    }
    ffi::print_line(&format!("exported {} ({} chars)", args[1], text.chars().count()));
    0
}

/// `--probe 输入视频`
fn cmd_probe(args: &[String]) -> i32 {
    if args.is_empty() {
        ffi::print_line("用法：--probe 输入视频");
        return 2;
    }
    let tools = Tools::find();
    if !tools.ok {
        ffi::print_line("未找到可用的 ffmpeg/ffprobe");
        return 5;
    }
    let info = media::probe_media(&tools, &args[0]);
    if info.width <= 0 || info.height <= 0 {
        ffi::print_line(&format!("读取视频信息失败：{}", info.error));
        return 5;
    }
    ffi::print_line(&format!("video {}x{} duration={:.3} audio={}", info.width, info.height, info.duration, if info.has_audio { 1 } else { 0 }));
    0
}

/// `--export-video 输入 输出 [列数] [帧率] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]`
fn cmd_export_video(args: &[String]) -> i32 {
    if args.len() < 2 {
        ffi::print_line("用法：--export-video 输入 输出 [列数] [帧率] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]");
        return 2;
    }
    let mut cfg = ExportConfig::default();
    cfg.input = args[0].clone();
    cfg.output = args[1].clone();
    cfg.columns = arg_int(args, 2, 300);
    cfg.fps = arg_int(args, 3, 24);
    // 编码器偏好：未知值一律当 auto。
    cfg.encoder_pref = args.get(4).map(|s| s.to_lowercase()).unwrap_or_else(|| "auto".to_string());
    if !["auto", "cpu", "nvenc", "qsv", "amf"].contains(&cfg.encoder_pref.as_str()) {
        cfg.encoder_pref = "auto".to_string();
    }
    // 编码格式、质量、填充、封装。
    cfg.hevc = args.get(5).map(|s| s.eq_ignore_ascii_case("hevc")).unwrap_or(false);
    cfg.quality = arg_int(args, 6, 1);
    cfg.fill_bg = args.get(7).map(|s| s != "0").unwrap_or(true);
    cfg.matroska = args.get(8).map(|s| s.eq_ignore_ascii_case("mkv")).unwrap_or(false);
    // CLI 模式默认保留音频（与其它版本一致）。
    cfg.include_audio = true;
    let tools = Tools::find();
    if !tools.ok {
        ffi::print_line("未找到 ffmpeg");
        return 4;
    }
    let atlas = Atlas::new();
    // CLI 进度直接打印（节流由 export 内部负责）。
    let mut prog = |frames: u64, expected: u64, msg: &str| {
        // 只在有进度意义时打印，避免刷屏。
        if expected == 0 || frames == 0 || frames == expected {
            ffi::print_line(&format!("[{}] {}", frames, msg));
        }
    };
    let cancel = AtomicBool::new(false);
    match export::export_video(&atlas, &tools, &cfg, &mut prog, &cancel) {
        ExportOutcome::Ok(res) => {
            ffi::print_line(&format!("exported {} encoder={} frames={}", res.output, res.encoder, res.frames));
            0
        }
        ExportOutcome::Cancelled => {
            ffi::print_line("已取消");
            4
        }
        ExportOutcome::Failed(e) => {
            ffi::print_line(&format!("导出失败：{}", e));
            4
        }
    }
}

/// `--ui-snapshot 输入图片 输出png [列数]`：打开真实窗口并截图。
fn cmd_ui_snapshot(args: &[String]) -> i32 {
    if args.len() < 2 {
        ffi::print_line("用法：--ui-snapshot 输入图片 输出png [列数]");
        return 2;
    }
    let columns = arg_int(args, 2, 300);
    let rc = crate::gui::snapshot(&args[0], &args[1], columns);
    ffi::print_line(&format!("snapshot {}", args[1]));
    rc
}

/// 自检：把“图集 / 渲染 / TXT / PNG / 错误路径 / 长视频 + 短音频 / 同名 _1”全跑一遍。
pub fn selftest() -> i32 {
    ffi::print_line("== 徐某 ASCII 自检开始 ==");
    // —— 1) 图集 ——
    let atlas = Atlas::new();
    if !atlas.is_ready() {
        ffi::print_line("[fail] 图集加载失败");
        return 1;
    }
    if atlas.first_char() != b' ' {
        ffi::print_line("[fail] 图集字符顺序异常（首字符不是空格）");
        return 1;
    }
    ffi::print_line("[ok] 图集加载（95 字符 × 4×8 蒙版 + 256 项查找表）");
    // —— 2) 渲染 ——
    let (iw, ih) = (640, 360);
    let grad = make_gradient(iw, ih);
    let (art, aw, ah) = engine::render_frame(&atlas, &grad, iw, ih, 120, engine::CELL_W, engine::CELL_H, true);
    let rows = engine::row_count(iw, ih, 120, engine::CELL_W, engine::CELL_H);
    if aw != 120 * engine::CELL_W || ah != rows * engine::CELL_H {
        ffi::print_line(&format!("[fail] 渲染尺寸异常：{}x{}，应为 {}x{}", aw, ah, 120 * engine::CELL_W, rows * engine::CELL_H));
        return 1;
    }
    // 采样若干像素确认不是全黑。
    let mut nonzero = 0;
    let mut i = 0usize;
    while i < art.len() {
        if art[i] != 0 {
            nonzero += 1;
        }
        i += 997;
    }
    if nonzero == 0 {
        ffi::print_line("[fail] 渲染结果全黑");
        return 1;
    }
    ffi::print_line(&format!("[ok] 渲染 {}x{}（120 列 × {} 行）", aw, ah, rows));
    // —— 3) TXT ——
    let text = engine::text_art(&atlas, &grad, iw, ih, 80);
    let lines = text.matches('\n').count() as i32;
    let want_rows = engine::row_count(iw, ih, 80, engine::CELL_W, engine::CELL_H);
    if lines != want_rows {
        ffi::print_line(&format!("[fail] TXT 行数 {}，应为 {}", lines, want_rows));
        return 1;
    }
    ffi::print_line(&format!("[ok] TXT 字符画 {} 字符 / {} 行", text.len(), lines));
    // —— 4) 临时目录 ——
    let dir = format!("{}xu-rust-selftest-{}", ffi::temp_dir(), ffi::random_tag());
    let dw = ffi::to_wide(&dir);
    unsafe { ffi::CreateDirectoryW(dw.as_ptr(), std::ptr::null()) };
    // —— 5) PNG 保存 ——
    let png = format!("{}\\render.png", dir);
    if !imgio::save_image(&png, &art, aw, ah) || ffi::file_size(&png) <= 0 {
        ffi::print_line(&format!("[fail] PNG 保存失败：{}", png));
        return 1;
    }
    ffi::print_line(&format!("[ok] PNG 保存 {} 字节", ffi::file_size(&png)));
    // —— 6) 错误路径：不存在的图片必须返回失败而不是崩溃 ——
    let missing = format!("{}\\不存在.png", dir);
    if imgio::load_image(&missing).is_some() {
        ffi::print_line("[fail] 读取不存在的图片竟然成功");
        return 1;
    }
    ffi::print_line("[ok] 错误路径处理（不存在的图片返回失败）");
    // —— 7) 长视频 / 短音频导出验证 ——
    let tools = Tools::find();
    if !tools.ok {
        ffi::print_line("[warn] 未找到 ffmpeg，跳过导出自检");
        std::fs::remove_dir_all(&dir).ok();
        return 0;
    }
    let src_video = format!("{}\\long.mp4", dir);
    let out_video = format!("{}\\out.mp4", dir);
    // 用 lavfi 造素材：testsrc2 4 秒视频 + sine 1 秒音频（音频比视频短，正是原版被截断的场景）。
    let gen_args = format!(
        "-hide_banner -nostdin -v error -y -f lavfi -i testsrc2=size=320x240:rate=10:duration=4 -f lavfi -i sine=frequency=440:duration=1 -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac {}",
        media::quote(&src_video)
    );
    let (rc, out) = media::run_capture(&tools.ffmpeg, &gen_args, 120000);
    if rc != 0 {
        ffi::print_line(&format!("[warn] 生成测试视频失败，跳过导出自检：{}", out));
        std::fs::remove_dir_all(&dir).ok();
        return 0;
    }
    // 探测素材：宽 320 且必须有音轨。
    let src_info = media::probe_media(&tools, &src_video);
    if src_info.width != 320 || !src_info.has_audio {
        ffi::print_line(&format!("[fail] 测试视频信息异常：{}x{} audio={}", src_info.width, src_info.height, src_info.has_audio));
        std::fs::remove_dir_all(&dir).ok();
        return 1;
    }
    // 导出配置：80 列、10fps、CPU 编码、保留音频。
    let mut cfg = ExportConfig::default();
    cfg.input = src_video.clone();
    cfg.output = out_video.clone();
    cfg.columns = 80;
    cfg.fps = 10;
    cfg.encoder_pref = "cpu".to_string();
    cfg.quality = 2;
    cfg.fill_bg = true;
    cfg.matroska = false;
    cfg.include_audio = true;
    let cancel = AtomicBool::new(false);
    let mut quiet = |_f: u64, _e: u64, _m: &str| {};
    let first = match export::export_video(&atlas, &tools, &cfg, &mut quiet, &cancel) {
        ExportOutcome::Ok(r) => r,
        ExportOutcome::Cancelled => {
            ffi::print_line("[fail] 导出被意外取消");
            std::fs::remove_dir_all(&dir).ok();
            return 1;
        }
        ExportOutcome::Failed(e) => {
            ffi::print_line(&format!("[fail] 导出失败：{}", e));
            std::fs::remove_dir_all(&dir).ok();
            return 1;
        }
    };
    // 关键断言：输出时长必须接近视频的 4 秒，而不是音频的 1 秒。
    let out_info = media::probe_media(&tools, &first.output);
    if out_info.duration <= 0.0 || (out_info.duration - 4.0).abs() >= 0.5 {
        ffi::print_line(&format!("[fail] 长视频被截断：输出 {:.2} 秒，应为约 4.0 秒", out_info.duration));
        std::fs::remove_dir_all(&dir).ok();
        return 1;
    }
    ffi::print_line(&format!("[ok] 长视频/短音频导出 {:.2} 秒，{} 帧，编码器 {}", out_info.duration, first.frames, first.encoder));
    // 记录第一次产物，用于验证“没被覆盖”。
    let first_path = first.output.clone();
    let first_size = ffi::file_size(&first_path);
    // —— 8) 同名导出必须自动变 _1 ——
    let second = match export::export_video(&atlas, &tools, &cfg, &mut quiet, &cancel) {
        ExportOutcome::Ok(r) => r,
        _ => {
            ffi::print_line("[fail] 第二次导出失败");
            std::fs::remove_dir_all(&dir).ok();
            return 1;
        }
    };
    if !ffi::file_exists(&first_path) || ffi::file_size(&first_path) != first_size {
        ffi::print_line("[fail] 原输出被覆盖或删除");
        std::fs::remove_dir_all(&dir).ok();
        return 1;
    }
    let expect1 = format!("{}\\out_1.mp4", dir);
    if !ffi::file_exists(&expect1) || second.output.to_lowercase() != expect1.to_lowercase() {
        ffi::print_line(&format!("[fail] 同名导出没有生成 _1 文件（实际：{}）", second.output));
        std::fs::remove_dir_all(&dir).ok();
        return 1;
    }
    ffi::print_line("[ok] 同名导出自动改名为 _1，未覆盖旧文件");
    // —— 9) 收尾：删除本次自检生成的所有文件 ——
    ffi::delete_file(&png);
    ffi::delete_file(&src_video);
    ffi::delete_file(&first_path);
    ffi::delete_file(&expect1);
    ffi::delete_file(&second.output);
    std::fs::remove_dir_all(&dir).ok();
    ffi::print_line("== 自检全部通过 ==");
    0
}

/// 打印用法（未知子命令时）。
fn usage() -> i32 {
    ffi::print_line("徐某 ASCII 字符视频渲染器（Rust 桌面版）—— 命令行用法");
    ffi::print_line("  --selftest                                       自检");
    ffi::print_line("  --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]");
    ffi::print_line("  --export-text <图片> <输出txt> [列数]");
    ffi::print_line("  --probe <视频>");
    ffi::print_line("  --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]");
    ffi::print_line("  --ui-snapshot <图片> <输出png> [列数]");
    2
}

/// 入口分发：args[0] 是子命令。
pub fn dispatch(args: &[String]) -> i32 {
    if args.is_empty() {
        return usage();
    }
    match args[0].as_str() {
        "--selftest" => selftest(),
        "--render" => cmd_render(&args[1..]),
        "--export-text" => cmd_export_text(&args[1..]),
        "--probe" => cmd_probe(&args[1..]),
        "--export-video" => cmd_export_video(&args[1..]),
        "--ui-snapshot" => cmd_ui_snapshot(&args[1..]),
        _ => usage(),
    }
}

/// 抑制未使用导入告警：player 模块的探测辅助在 GUI 侧使用。
const _: fn() -> player::Player = player::Player::new;
