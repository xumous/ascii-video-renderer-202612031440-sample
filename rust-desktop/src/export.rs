//! 字符视频导出：解码进程 → 本程序逐帧渲染 → 编码进程。
//!
//! 数据流（与 c-win32/src/xu_export.c 完全一致）：
//!     ffmpeg 解码 ──(rawvideo rgb24, cols×rows)──▶ 渲染 ──(rawvideo rgb24, cols*4×rows*8)──▶ ffmpeg 编码 ──▶ 临时文件
//!
//! 长视频修复的四道防线（SPEC 第 3 节）：
//!   1. 音频 `-af apad` + `-shortest`：让视频长度决定输出长度，不再被短音频截断；
//!   2. 逐帧 64 位计数，结束帧数 < 期望×0.98 判“导出中断”，绝不报完成；
//!   3. 全程写同目录临时文件，成功才原子改名，同名自动 _1/_2（绝不覆盖）；
//!   4. 完成后二次探测产物时长，与 帧数/帧率 比对，容差 1.5%，不一致判失败并删残片。
//! 另外：stdin 阻塞写形成背压，BrokenPipe 立即失败；取消时杀两个子进程并删临时文件。
use crate::engine::{self, Atlas, CELL_H, CELL_W, MAX_COLUMNS, MIN_COLUMNS};
use crate::ffi;
use crate::media::{self, Proc, Tools};
use std::sync::atomic::{AtomicBool, Ordering};

/// 导出参数（字段与原版 AsciiExportConfig 一一对应）。
#[derive(Clone)]
pub struct ExportConfig {
    pub input: String,
    pub output: String,
    pub columns: i32,
    pub fps: i32,
    pub encoder_pref: String,
    pub hevc: bool,
    pub quality: i32,
    pub fill_bg: bool,
    pub matroska: bool,
    pub include_audio: bool,
}

impl Default for ExportConfig {
    fn default() -> Self {
        Self { input: String::new(), output: String::new(), columns: 300, fps: 24, encoder_pref: "auto".to_string(), hevc: false, quality: 1, fill_bg: true, matroska: false, include_audio: true }
    }
}

/// 导出成功后的结果。
pub struct ExportResult {
    pub encoder: String,
    pub frames: u64,
    pub output: String,
}

/// 导出结果三态。
pub enum ExportOutcome {
    Ok(ExportResult),
    Cancelled,
    Failed(String),
}

/// 一帧字符画最大字节数上限，防止列数/分辨率异常时申请天文数字内存。
const MAX_OUT_BYTES: usize = 64 * 1024 * 1024;

/// 进度回调类型：参数是（已写帧数、期望帧数、提示文字）。
pub type ProgressFn<'a> = dyn FnMut(u64, u64, &str) + 'a;

/// 删除一组临时文件（清理失败不应掩盖真正的错误）。
fn cleanup(paths: &[&str]) {
    for p in paths {
        if !p.is_empty() {
            ffi::delete_file(p);
        }
    }
}

/// 结束两个子进程（先 Terminate，再关闭句柄）。
fn kill_pair(dec: &mut Option<Proc>, enc: &mut Option<Proc>) {
    if let Some(d) = dec.as_mut() {
        d.kill();
        d.close();
    }
    if let Some(e) = enc.as_mut() {
        // 编码器还占着 stdin 时先关掉，避免 Terminate 后管道悬挂。
        e.close_stdin();
        e.kill();
        e.close();
    }
    *dec = None;
    *enc = None;
}

/// 执行保导出，返回三态结果。
pub fn export_video(
    atlas: &Atlas,
    tools: &Tools,
    cfg: &ExportConfig,
    prog: &mut ProgressFn,
    cancel: &AtomicBool,
) -> ExportOutcome {
    // —— 1) 参数校验 ——
    if !tools.ok {
        return ExportOutcome::Failed("未找到 ffmpeg，无法导出视频".to_string());
    }
    if !ffi::file_exists(&cfg.input) {
        return ExportOutcome::Failed(format!("输入视频不存在：{}", cfg.input));
    }
    if cfg.output.trim().is_empty() {
        return ExportOutcome::Failed("输出文件路径为空".to_string());
    }
    // 输出不能覆盖输入（否则解码中途源文件就没了）。
    if cfg.input.to_lowercase() == cfg.output.to_lowercase() {
        return ExportOutcome::Failed("输出文件不能与原视频相同".to_string());
    }
    // 输出目录必须存在。
    let out_dir = ffi::dirname(&cfg.output);
    if !ffi::file_exists(&out_dir) {
        return ExportOutcome::Failed(format!("输出目录不存在：{}", out_dir));
    }
    // —— 2) 探测源视频 ——
    let info = media::probe_media(tools, &cfg.input);
    if info.width <= 0 || info.height <= 0 {
        return ExportOutcome::Failed(format!("无法读取视频信息：{}", info.error));
    }
    // 列数钳制与界面滑块一致。
    let columns = cfg.columns.clamp(MIN_COLUMNS, MAX_COLUMNS);
    // 行数与输出像素尺寸（字符格固定 4×8）。
    let rows = engine::row_count(info.width, info.height, columns, CELL_W, CELL_H);
    if rows <= 0 {
        return ExportOutcome::Failed("无法计算字符行数（源分辨率异常）".to_string());
    }
    let out_w = columns * CELL_W;
    let out_h = rows * CELL_H;
    // 帧率限制 1~60。
    let fps = cfg.fps.clamp(1, 60);
    // 期望帧数（64 位）：时长未知时为 0，跳过比例校验。
    let expected: u64 = if info.duration > 0.0 { (info.duration * fps as f64 + 0.5) as u64 } else { 0 };
    // 解码端一帧网格字节数与编码端一帧字符画字节数。
    let frame_bytes = columns as usize * rows as usize * 3;
    let art_bytes = out_w as usize * out_h as usize * 3;
    if frame_bytes == 0 || art_bytes == 0 || art_bytes > MAX_OUT_BYTES {
        return ExportOutcome::Failed("输出尺寸过大，请减小列数".to_string());
    }
    // 只有源视频真的有音轨且用户勾选时才保留音频。
    let with_audio = cfg.include_audio && info.has_audio;
    // 封装格式与临时文件扩展名。
    let ext = if cfg.matroska { "mkv" } else { "mp4" };
    // —— 3) 临时文件路径 ——
    let base = ffi::strip_ext(&ffi::basename(&cfg.output));
    let tag = ffi::random_tag();
    let temp_path = format!("{}\\.{}-ascii-{}.{}", out_dir, base, tag, ext);
    let temp_dir = ffi::temp_dir();
    let dec_log = format!("{}xu-decode-{}.log", temp_dir, tag);
    let enc_log = format!("{}xu-encode-{}.log", temp_dir, tag);
    // —— 4) 解码命令 ——
    let dec_args = format!(
        "-hide_banner -nostdin -v error -i {} -map 0:v:0 -an -vf scale={}:{}:flags=lanczos,fps={} -f rawvideo -pix_fmt rgb24 pipe:1",
        media::quote(&cfg.input),
        columns,
        rows,
        fps
    );
    // 渲染用的字符画缓冲，整段导出复用一份（逐帧流式，不累积内存）。
    let mut art = vec![0u8; art_bytes];
    // 候选编码器与失败原因汇总。
    let mut failures: Vec<String> = Vec::new();
    for encoder in media::encoder_candidates(&cfg.encoder_pref, cfg.hevc) {
        // 每次尝试前先看用户是否已经点了取消。
        if cancel.load(Ordering::Relaxed) {
            return ExportOutcome::Cancelled;
        }
        // 提示正在检测编码器（GPU 不可用会自动回退 CPU）。
        prog(0, expected, &format!("正在检测编码器 {}（GPU 失败自动回退 CPU）", encoder));
        // 实测编码器可用性：只查列表会误判。
        if !media::probe_encoder(tools, &encoder, out_w, out_h) {
            failures.push(format!("{} 不可用", encoder));
            continue;
        }
        // —— 5) 编码命令 ——
        let mut enc_cmd = format!(
            "{} -hide_banner -nostdin -v error -y -f rawvideo -pix_fmt rgb24 -s {}x{} -r {} -i pipe:0",
            media::quote(&tools.ffmpeg),
            out_w,
            out_h,
            fps
        );
        if with_audio {
            // apad：音频不够长就无限补静音；-shortest：等“视频输入”结束时收尾。
            // 两者配合，输出长度由视频决定 —— 这就是长视频不被截断的关键。
            enc_cmd.push_str(&format!(
                " -i {} -map 0:v:0 -map 1:a:0? -c:a aac -b:a 192k -af apad -shortest",
                media::quote(&cfg.input)
            ));
        } else {
            // 没有音频只映射视频流，避免把封面图之类误当输入。
            enc_cmd.push_str(" -map 0:v:0");
        }
        // 编码器与质量参数。
        enc_cmd.push_str(&format!(" -c:v {} {}", encoder, media::quality_args(&encoder, cfg.quality)));
        // 字符画是 RGB，必须转 yuv420p 才能被绝大多数播放器/硬件解码。
        enc_cmd.push_str(" -pix_fmt yuv420p");
        if cfg.hevc && !cfg.matroska {
            // hvc1 标签让 QuickTime/Safari 也能识别 MP4 里的 HEVC。
            enc_cmd.push_str(" -tag:v hvc1");
        }
        if !cfg.matroska {
            // faststart：索引放文件头，网页/流式播放不用先下完整个文件。
            enc_cmd.push_str(" -movflags +faststart");
        }
        enc_cmd.push_str(&format!(" -f {} {}", if cfg.matroska { "matroska" } else { "mp4" }, media::quote(&temp_path)));
        // 上一轮残留日志先删掉。
        ffi::delete_file(&dec_log);
        ffi::delete_file(&enc_log);
        // —— 6) 启动两个子进程 ——
        let dec_cmd = format!("{} {}", media::quote(&tools.ffmpeg), dec_args);
        let mut dec = Proc::spawn(&dec_cmd, false, true, Some(&dec_log));
        if dec.is_none() {
            cleanup(&[&temp_path]);
            return ExportOutcome::Failed("无法启动解码进程（ffmpeg）".to_string());
        }
        let mut enc = Proc::spawn(&enc_cmd, true, false, Some(&enc_log));
        if enc.is_none() {
            // 编码进程起不来：先杀解码进程，再清理。
            kill_pair(&mut dec, &mut enc);
            cleanup(&[&temp_path]);
            return ExportOutcome::Failed(format!("无法启动编码进程（编码器 {}）", encoder));
        }
        prog(0, expected, &format!("使用 {} 导出（{}x{}，{} 列 × {} 行）", encoder, out_w, out_h, columns, rows));
        // —— 7) 逐帧循环 ——
        let mut frames: u64 = 0;
        let mut err = String::new();
        let mut fatal = false;
        let mut last_report = ffi::tick_ms();
        let mut grid = vec![0u8; frame_bytes];
        loop {
            // 用户取消：立刻收工。
            if cancel.load(Ordering::Relaxed) {
                kill_pair(&mut dec, &mut enc);
                cleanup(&[&temp_path, &dec_log, &enc_log]);
                return ExportOutcome::Cancelled;
            }
            // 阻塞读满一帧；读不满说明解码器 EOF。
            let got = {
                let d = dec.as_ref().unwrap();
                media::read_full(d.out_read, &mut grid)
            };
            if got < frame_bytes {
                break;
            }
            // 编码器提前退出（参数不支持/磁盘满）：立即失败，不要继续空转。
            if enc.as_ref().unwrap().exited() {
                err = format!("编码器提前退出：{}", media::read_log_tail(&enc_log, 400));
                break;
            }
            // 渲染这一帧字符画。
            art = engine::render_grid(atlas, &grid, columns, rows, CELL_W, CELL_H, cfg.fill_bg);
            // 阻塞写入编码器 stdin（管道满时自动等编码器消费 → 天然背压）。
            let ok = {
                let e = enc.as_ref().unwrap();
                media::write_full(e.in_write, &art)
            };
            if !ok {
                err = format!("写入编码器失败：{}", media::read_log_tail(&enc_log, 400));
                break;
            }
            frames += 1;
            // 节流上报进度（每 0.4 秒一次，避免消息队列被刷爆）。
            let now = ffi::tick_ms();
            if now.saturating_sub(last_report) >= 400 {
                last_report = now;
                let msg = if expected > 0 { format!("正在渲染第 {} / {} 帧", frames, expected) } else { format!("正在渲染第 {} 帧", frames) };
                prog(frames, expected, &msg);
            }
        }
        // —— 8) 校验阶段 ——
        if err.is_empty() {
            // 解码器必须正常退出（退出码 0 才代表解码完整）。
            let (_, rc) = dec.as_ref().unwrap().wait(60000);
            if rc != 0 {
                err = format!("视频解码失败（退出码 {}）：{}", rc, media::read_log_tail(&dec_log, 400));
            }
        }
        if err.is_empty() {
            // 帧数校验：长视频截断的核心防线。
            if expected > 0 && (frames as f64) < (expected as f64) * 0.98 {
                err = format!("导出中断：只得到 {} 帧，期望约 {} 帧（视频未导出完整）", frames, expected);
                fatal = true;
            } else if frames == 0 {
                err = "解码器没有输出任何视频帧".to_string();
                fatal = true;
            }
        }
        if err.is_empty() {
            // 关闭编码器 stdin，通知“没有更多帧”，等它冲洗收尾。
            enc.as_mut().unwrap().close_stdin();
            let (_, rc) = enc.as_ref().unwrap().wait(1_800_000);
            if rc != 0 {
                err = format!("视频编码失败（退出码 {}）：{}", rc, media::read_log_tail(&enc_log, 400));
            }
        }
        if err.is_empty() {
            // 产物必须存在且不是空壳。
            let sz = ffi::file_size(&temp_path);
            if sz < 1024 {
                err = format!("编码器没有生成有效的输出文件（{} 字节）", sz);
            }
        }
        if err.is_empty() {
            // 二次探测时长：与“写入帧数/帧率”比对，容差 1.5% 且不少于 0.5 秒。
            let produced = media::probe_media(tools, &temp_path);
            let want = frames as f64 / fps as f64;
            if produced.duration > 0.0 {
                let diff = (produced.duration - want).abs();
                let tol = (want * 0.015).max(0.5);
                if diff > tol {
                    err = format!("导出结果时长异常：{:.2} 秒，应为 {:.2} 秒", produced.duration, want);
                    fatal = true;
                }
            }
        }
        if err.is_empty() {
            // 原子改名：目标同名时自动加 _1，绝不覆盖用户已有文件。
            let target = ffi::unique_path(&cfg.output);
            if !ffi::move_file(&temp_path, &target) {
                err = format!("无法写入目标文件：{}", target);
            } else {
                // 全部成功：回收进程、删日志、回填结果。
                kill_pair(&mut dec, &mut enc);
                ffi::delete_file(&dec_log);
                ffi::delete_file(&enc_log);
                prog(frames, frames, &format!("导出完成，共 {} 帧（{}）", frames, encoder));
                return ExportOutcome::Ok(ExportResult { encoder, frames, output: target });
            }
        }
        // 这次尝试失败：结束子进程、删临时文件与日志。
        kill_pair(&mut dec, &mut enc);
        cleanup(&[&temp_path]);
        failures.push(format!("{} 失败：{}", encoder, err));
        // 致命错误（截断/时长异常）换编码器也没用，直接把真实原因报给用户。
        if fatal {
            ffi::delete_file(&dec_log);
            ffi::delete_file(&enc_log);
            return ExportOutcome::Failed(err);
        }
    }
    // 所有编码器都失败：清理日志并汇总原因。
    cleanup(&[&dec_log, &enc_log]);
    ExportOutcome::Failed(format!("所有编码器均失败：\n{}", failures.join("\n")))
}
