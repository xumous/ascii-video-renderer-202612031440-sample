//! 实时播放引擎：ffmpeg 解码视频帧（rawvideo rgb24）+ ffplay 播放原声。
//!
//! 为什么不用系统播放器：各语言 GUI 的多媒体后端支持格式参差不齐，
//! 统一走随包分发的 ffmpeg/ffplay 才能保证行为一致，也复用同一套二进制。
//!
//! 线程模型（与 Python 版一致）：
//!   * 解码线程：阻塞读 pipe，把“列×行”的小网格塞进 Mutex，只保留最新一帧；
//!   * GUI 定时器：每 30ms 取一次最新网格 → 渲染 → 重绘画布；
//!     渲染跟不上时自动丢帧，绝不阻塞解码，画面也不会越放越慢。
use crate::engine;
use crate::media::{self, MediaInfo, Proc, Tools};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

/// 播放器状态。
pub struct Player {
    /// 当前视频路径（空表示没打开）。
    pub path: String,
    /// 列数/帧率/音量：任何一项变化都要重启解码进程。
    pub columns: i32,
    pub fps: i32,
    pub volume: i32,
    /// 媒体信息。
    pub info: MediaInfo,
    /// 是否正在播放。
    pub playing: bool,
    /// 起始偏移秒数（暂停续播用）。
    start_offset: f64,
    /// 已解码帧数（用于换算当前位置）。
    frames: Arc<AtomicU64>,
    /// 最新一帧网格。
    latest: Arc<Mutex<Option<Vec<u8>>>>,
    /// 帧序号（GUI 用来判断是否有新画面）。
    seq: Arc<AtomicU64>,
    /// 停止标志。
    stop: Arc<AtomicBool>,
    /// 解码进程与音频进程。
    dec: Option<Proc>,
    audio: Option<Proc>,
    /// 解码线程。
    thread: Option<JoinHandle<()>>,
}

impl Player {
    /// 新建空播放器。
    pub fn new() -> Self {
        Self {
            path: String::new(),
            columns: 300,
            fps: 24,
            volume: 50,
            info: MediaInfo::default(),
            playing: false,
            start_offset: 0.0,
            frames: Arc::new(AtomicU64::new(0)),
            latest: Arc::new(Mutex::new(None)),
            seq: Arc::new(AtomicU64::new(0)),
            stop: Arc::new(AtomicBool::new(false)),
            dec: None,
            audio: None,
            thread: None,
        }
    }

    /// 打开视频并读取信息（不自动播放）。
    pub fn open(&mut self, tools: &Tools, path: &str, columns: i32, fps: i32, volume: i32) -> MediaInfo {
        // 先停掉上一段。
        self.stop();
        self.path = path.to_string();
        // 参数钳制，防止界面传 0。
        self.columns = columns.clamp(engine::MIN_COLUMNS, engine::MAX_COLUMNS);
        self.fps = fps.clamp(1, 60);
        self.volume = volume.clamp(0, 100);
        // 探测媒体信息。
        self.info = media::probe_media(tools, path);
        self.start_offset = 0.0;
        self.info.clone()
    }

    /// 当前列数对应的字符行数。
    pub fn rows(&self) -> i32 {
        engine::row_count(self.info.width, self.info.height, self.columns, engine::CELL_W, engine::CELL_H)
    }

    /// 从 offset 秒开始播放；返回 false 表示启动失败。
    pub fn start(&mut self, tools: &Tools, offset: f64) -> bool {
        // 没有视频或没有可用视频流时不能播。
        if self.path.is_empty() || self.info.width <= 0 || self.info.height <= 0 {
            return false;
        }
        // 先清理上一轮。
        self.stop();
        let rows = self.rows();
        if rows <= 0 {
            return false;
        }
        // 清空残留帧。
        *self.latest.lock().unwrap() = None;
        self.seq.store(0, Ordering::Relaxed);
        self.frames.store(0, Ordering::Relaxed);
        self.stop.store(false, Ordering::Relaxed);
        self.start_offset = offset.max(0.0);
        // -ss 放在 -i 前是快速定位（关键帧），对“暂停续播”足够精确；
        // -re 按原始速度读，避免瞬间读完整个视频；fps 滤镜把帧率对齐到界面设定。
        let args = format!(
            "-hide_banner -nostdin -v error -ss {:.3} -re -i {} -map 0:v:0 -an -vf scale={}:{}:flags=bilinear,fps={} -f rawvideo -pix_fmt rgb24 pipe:1",
            self.start_offset,
            media::quote(&self.path),
            self.columns,
            rows,
            self.fps
        );
        let cmd = format!("{} {}", media::quote(&tools.ffmpeg), args);
        let dec = match Proc::spawn(&cmd, false, true, None) {
            Some(p) => p,
            None => return false,
        };
        // 取出读句柄（只保存数值，裸指针不能跨线程 move）。
        let out_handle: usize = dec.out_read as usize;
        self.dec = Some(dec);
        // 原声：ffplay 只播声音，-volume 0~100。
        if self.info.has_audio && !tools.ffplay.is_empty() {
            let aargs = format!("-nodisp -autoexit -loglevel error -ss {:.3} -volume {} {}", self.start_offset, self.volume, media::quote(&self.path));
            let acmd = format!("{} {}", media::quote(&tools.ffplay), aargs);
            self.audio = Proc::spawn(&acmd, false, false, None);
        }
        // 解码线程：把每帧塞进 latest，只覆盖不累积。
        let latest = self.latest.clone();
        let seq = self.seq.clone();
        let frames = self.frames.clone();
        let stop = self.stop.clone();
        let frame_bytes = (self.columns * rows * 3) as usize;
        self.thread = Some(std::thread::spawn(move || {
            let mut buf = vec![0u8; frame_bytes];
            loop {
                // 收到停止信号立刻退出。
                if stop.load(Ordering::Relaxed) {
                    break;
                }
                // 阻塞读满一帧（把数值转回句柄）。
                let got = media::read_full(out_handle as crate::ffi::HANDLE, &mut buf);
                if got < frame_bytes {
                    // 解码结束或管道被关闭。
                    break;
                }
                // 只保留最新一帧：GUI 渲染慢时旧帧自动被丢弃。
                *latest.lock().unwrap() = Some(buf.clone());
                seq.fetch_add(1, Ordering::Relaxed);
                frames.fetch_add(1, Ordering::Relaxed);
            }
        }));
        self.playing = true;
        true
    }

    /// 取最新一帧网格（没有则返回 None）。
    pub fn take_frame(&mut self) -> Option<Vec<u8>> {
        self.latest.lock().unwrap().take()
    }

    /// 当前帧序号。
    pub fn seq(&self) -> u64 {
        self.seq.load(Ordering::Relaxed)
    }

    /// 当前播放位置（秒）。
    pub fn position(&self) -> f64 {
        self.start_offset + self.frames.load(Ordering::Relaxed) as f64 / self.fps.max(1) as f64
    }

    /// 停止播放并回收所有子进程。调整音量；正在播放时按当前位置重启（ffplay 命令行音量无法热改）。
    pub fn set_volume(&mut self, tools: &Tools, v: i32) {
        self.volume = v.clamp(0, 100);
        if self.playing {
            let pos = self.position();
            self.start(tools, pos);
        }
    }

    /// 暂停并返回当前位置。
    pub fn pause(&mut self) -> f64 {
        let pos = self.position();
        self.stop();
        pos
    }

    /// 停止播放并回收所有子进程。
    pub fn stop(&mut self) {
        // 先置停止标志，让解码线程尽快退出循环。
        self.stop.store(true, Ordering::Relaxed);
        if let Some(mut d) = self.dec.take() {
            d.kill();
            d.close();
        }
        if let Some(mut a) = self.audio.take() {
            a.kill();
            a.close();
        }
        // 管道关闭后读取线程会返回短读并自行结束；这里不 join，避免界面卡顿。
        self.thread = None;
        self.playing = false;
    }

    /// 关闭当前视频（停止 + 清空状态）。
    pub fn close(&mut self) {
        self.stop();
        self.path.clear();
        self.info = MediaInfo::default();
        *self.latest.lock().unwrap() = None;
        self.seq.store(0, Ordering::Relaxed);
        self.frames.store(0, Ordering::Relaxed);
        self.start_offset = 0.0;
    }
}
