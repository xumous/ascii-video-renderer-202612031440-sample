//! ffmpeg / ffprobe / ffplay 工具层：定位、探测、进程管道、日志。
//!
//! 与 python-tk/src/xu_ffmpeg.py、c-win32/src/xu_common.c 保持同一套行为：
//!   1. 定位顺序：环境变量 XU_FFMPEG → 程序目录\ffmpeg → 程序目录\ffmpeg\bin
//!      → 程序目录 → 程序目录\bin → 开发态上级目录 → PATH；
//!   2. 探测优先 ffprobe（JSON），失败再用 `ffmpeg -i` 文本兜底；
//!   3. 子进程全部 CreatePipe + STARTF_USESTDHANDLES，隐藏窗口（CREATE_NO_WINDOW），
//!      长视频导出的 ffmpeg stderr 直接写日志文件，避免管道塞满导致卡死。
use crate::ffi::*;

/// 媒体信息；duration=0 表示未知（例如流式输入）。
#[derive(Clone, Default)]
pub struct MediaInfo {
    pub width: i32,
    pub height: i32,
    pub duration: f64,
    pub has_audio: bool,
    pub error: String,
}

/// 工具路径集合；ok=false 表示至少 ffmpeg 没找到。
pub struct Tools {
    pub ffmpeg: String,
    pub ffprobe: String,
    pub ffplay: String,
    pub ok: bool,
}

/// 把路径包成命令行参数（加双引号，防止空格被拆开）。
pub fn quote(path: &str) -> String {
    format!("\"{}\"", path)
}

/// 取 PATH 环境变量并拆成目录列表。
fn path_dirs() -> Vec<String> {
    // std::env 已经处理好编码（Windows 上是 UTF-16 → UTF-8 的 lossy 转换）。
    let mut out = Vec::new();
    if let Some(p) = std::env::var_os("PATH") {
        for d in std::env::split_paths(&p) {
            // 只保留能转成 UTF-8 的部分，转换失败的直接跳过。
            if let Some(s) = d.to_str() {
                out.push(s.to_string());
            }
        }
    }
    out
}

/// 在候选目录 + PATH 中查找某个 exe，返回绝对路径（空串表示没找到）。
fn find_tool(name: &str) -> String {
    // Windows 下 exe 必须带后缀。
    let file = format!("{}.exe", name);
    // 程序所在目录（单文件解包后的入口 exe 目录）。
    let base = exe_dir();
    // 开发态：target\release → 上两级是工程目录，再上两级是仓库根。
    let up1 = dirname(&base);
    let up2 = dirname(&up1);
    let up3 = dirname(&up2);
    // 候选目录按优先级排列：自带的永远优先于系统安装。
    let mut dirs: Vec<String> = Vec::new();
    // 环境变量 XU_FFMPEG 可能指向目录，也可能直接指向 exe。
    if let Ok(env) = std::env::var("XU_FFMPEG") {
        if !env.is_empty() {
            if file_exists(&env) {
                // 直接指向 ffmpeg.exe：取它所在目录并立刻返回同名工具。
                let d = dirname(&env);
                let cand = join(&d, &file);
                if file_exists(&cand) {
                    return cand;
                }
                dirs.insert(0, d);
            } else {
                dirs.insert(0, env);
            }
        }
    }
    // 随包分发的目录。
    dirs.push(join(&base, "ffmpeg"));
    dirs.push(join(&join(&base, "ffmpeg"), "bin"));
    dirs.push(join(&up1, "ffmpeg"));
    dirs.push(join(&up3, "ffmpeg"));
    // 程序同级与 bin 子目录。
    dirs.push(base.clone());
    dirs.push(join(&base, "bin"));
    // 常见安装位置。
    dirs.push("C:\\ffmpeg\\bin".to_string());
    dirs.push("C:\\Program Files\\ffmpeg\\bin".to_string());
    // 逐个检查文件是否存在。
    for d in &dirs {
        let cand = join(d, &file);
        if file_exists(&cand) {
            return cand;
        }
    }
    // 最后查 PATH，保证系统已安装 ffmpeg 的用户不用手动定位。
    for d in path_dirs() {
        let cand = join(&d, &file);
        if file_exists(&cand) {
            return cand;
        }
    }
    String::new()
}

impl Tools {
    /// 定位三个工具；ffprobe/ffplay 优先与 ffmpeg 同目录，保证版本匹配。
    pub fn find() -> Tools {
        let ffmpeg = find_tool("ffmpeg");
        // ffprobe：先看 ffmpeg 同目录。
        let mut ffprobe = String::new();
        let mut ffplay = String::new();
        if !ffmpeg.is_empty() {
            let d = dirname(&ffmpeg);
            let p = join(&d, "ffprobe.exe");
            if file_exists(&p) {
                ffprobe = p;
            }
            let q = join(&d, "ffplay.exe");
            if file_exists(&q) {
                ffplay = q;
            }
        }
        if ffprobe.is_empty() {
            ffprobe = find_tool("ffprobe");
        }
        if ffplay.is_empty() {
            ffplay = find_tool("ffplay");
        }
        let ok = !ffmpeg.is_empty();
        Tools { ffmpeg, ffprobe, ffplay, ok }
    }

    /// 当前状态描述，界面/日志里用。
    pub fn describe(&self) -> String {
        if !self.ok {
            "未找到 ffmpeg（请把 ffmpeg.exe 放到程序目录\\ffmpeg\\ 或设置 XU_FFMPEG）".to_string()
        } else {
            format!("ffmpeg: {}", self.ffmpeg)
        }
    }
}

// ============================================================================
// 子进程管道封装
// ============================================================================

/// 子进程句柄集合：进程、线程、可写的 stdin、可读的 stdout。
pub struct Proc {
    pub pi: PROCESS_INFORMATION,
    pub in_write: HANDLE,
    pub out_read: HANDLE,
}

// 句柄本质是内核对象引用，跨线程使用是安全的（Windows 句柄本身线程无关）。
unsafe impl Send for Proc {}

impl Proc {
    /// 启动一个子进程。`stdin_pipe`/`stdout_pipe` 决定是否建立对应管道，
    /// `log_path` 给出时把 stderr 重定向到该文件（长视频导出必备）。
    pub fn spawn(cmd_line: &str, stdin_pipe: bool, stdout_pipe: bool, log_path: Option<&str>) -> Option<Proc> {
        // 可继承句柄的安全属性：只有显式继承的句柄才会传给子进程。
        let sa = SECURITY_ATTRIBUTES { n_length: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32, lp_security_descriptor: std::ptr::null_mut(), b_inherit_handle: 1 };
        // 打开 NUL 设备：没有管道的一端用它，避免子进程继承我们的控制台/文件句柄。
        let nul_name = to_wide("NUL");
        let nul = unsafe { CreateFileW(nul_name.as_ptr(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, std::ptr::null_mut()) };
        // 管道句柄。
        let mut in_read: HANDLE = std::ptr::null_mut();
        let mut in_write: HANDLE = std::ptr::null_mut();
        let mut out_read: HANDLE = std::ptr::null_mut();
        let mut out_write: HANDLE = std::ptr::null_mut();
        if stdin_pipe {
            // 子进程读 in_read，父进程写 in_write。
            if unsafe { CreatePipe(&mut in_read, &mut in_write, &sa, 0) } == 0 {
                unsafe { CloseHandle(nul) };
                return None;
            }
            // 父进程这一端不能被继承，否则子进程退出后仍有人持有写端，读端永远读不到 EOF。
            unsafe { SetHandleInformation(in_write, HANDLE_FLAG_INHERIT, 0) };
        }
        if stdout_pipe {
            // 子进程写 out_write，父进程读 out_read。
            if unsafe { CreatePipe(&mut out_read, &mut out_write, &sa, 0) } == 0 {
                unsafe {
                    if !in_read.is_null() {
                        CloseHandle(in_read);
                    }
                    if !in_write.is_null() {
                        CloseHandle(in_write);
                    }
                    CloseHandle(nul);
                }
                return None;
            }
            unsafe { SetHandleInformation(out_read, HANDLE_FLAG_INHERIT, 0) };
        }
        // stderr 目标：日志文件优先，其次是 stdout 管道，最后 NUL。
        let mut log_handle: HANDLE = std::ptr::null_mut();
        if let Some(path) = log_path {
            let w = to_wide(path);
            log_handle = unsafe { CreateFileW(w.as_ptr(), GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, std::ptr::null_mut()) };
        }
        // 启动信息：三个标准句柄全部显式指定。
        let mut si: STARTUPINFOW = unsafe { std::mem::zeroed() };
        si.cb = std::mem::size_of::<STARTUPINFOW>() as u32;
        si.dw_flags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
        si.w_show_window = SW_HIDE_U16;
        si.h_std_input = if stdin_pipe { in_read } else { nul };
        si.h_std_output = if stdout_pipe { out_write } else { nul };
        si.h_std_error = if log_handle.is_null() { nul } else { log_handle };
        // 命令行必须是可写缓冲（CreateProcessW 可能原地修改）。
        let mut cmd: Vec<u16> = cmd_line.encode_utf16().collect();
        cmd.push(0);
        let mut pi: PROCESS_INFORMATION = unsafe { std::mem::zeroed() };
        // 允许继承句柄 + 不弹控制台窗口。
        let ok = unsafe { CreateProcessW(std::ptr::null(), cmd.as_mut_ptr(), std::ptr::null(), std::ptr::null(), 1, CREATE_NO_WINDOW, std::ptr::null_mut(), std::ptr::null(), &si, &mut pi) };
        // 父进程不需要子进程那几端，立刻关闭，否则管道 EOF 行为不对。
        unsafe {
            if !in_read.is_null() {
                CloseHandle(in_read);
            }
            if !out_write.is_null() {
                CloseHandle(out_write);
            }
            if !log_handle.is_null() {
                CloseHandle(log_handle);
            }
            CloseHandle(nul);
        }
        if ok == 0 {
            // 启动失败：把父进程端的管道也关掉，避免泄漏。
            unsafe {
                if !in_write.is_null() {
                    CloseHandle(in_write);
                }
                if !out_read.is_null() {
                    CloseHandle(out_read);
                }
            }
            return None;
        }
        // 关闭线程句柄（我们只关心进程）。
        unsafe { CloseHandle(pi.h_thread) };
        Some(Proc { pi, in_write, out_read })
    }

    /// 等待进程结束；`ms` 为超时（毫秒）。返回 (是否在超时内结束, 退出码)。
    pub fn wait(&self, ms: u32) -> (bool, u32) {
        // WaitForSingleObject 返回 WAIT_OBJECT_0 表示已结束。
        let r = unsafe { WaitForSingleObject(self.pi.h_process, ms) };
        let mut code: u32 = 0;
        unsafe { GetExitCodeProcess(self.pi.h_process, &mut code) };
        (r == WAIT_OBJECT_0, code)
    }

    /// 进程是否已退出（非阻塞）。
    pub fn exited(&self) -> bool {
        let r = unsafe { WaitForSingleObject(self.pi.h_process, 0) };
        r == WAIT_OBJECT_0
    }

    /// 强制结束进程（先给 1 秒体面退出的机会由调用方决定，这里直接 Terminate）。
    pub fn kill(&mut self) {
        if !self.pi.h_process.is_null() {
            unsafe { TerminateProcess(self.pi.h_process, 1) };
        }
    }

    /// 关闭 stdin（通知编码器“没有更多帧”）。
    pub fn close_stdin(&mut self) {
        if !self.in_write.is_null() {
            unsafe { CloseHandle(self.in_write) };
            self.in_write = std::ptr::null_mut();
        }
    }

    /// 回收所有句柄。
    pub fn close(&mut self) {
        self.close_stdin();
        if !self.out_read.is_null() {
            unsafe { CloseHandle(self.out_read) };
            self.out_read = std::ptr::null_mut();
        }
        if !self.pi.h_process.is_null() {
            unsafe { CloseHandle(self.pi.h_process) };
            self.pi.h_process = std::ptr::null_mut();
        }
    }
}

impl Drop for Proc {
    fn drop(&mut self) {
        // 忘记 close 时也不会泄漏句柄。
        self.close();
    }
}

/// 读满 n 字节（管道可能短读）；返回实际读到的字节数，< n 表示 EOF。
pub fn read_full(h: HANDLE, buf: &mut [u8]) -> usize {
    let mut done = 0usize;
    while done < buf.len() {
        let mut got: u32 = 0;
        // 单次最多读 1MB，避免超大帧占满内核缓冲造成长时间阻塞。
        let want = ((buf.len() - done).min(1024 * 1024)) as u32;
        let ok = unsafe { ReadFile(h, buf[done..].as_mut_ptr(), want, &mut got, std::ptr::null_mut()) };
        if ok == 0 || got == 0 {
            break;
        }
        done += got as usize;
    }
    done
}

/// 写满全部字节（管道可能短写）；返回 false 表示对端已关闭。
pub fn write_full(h: HANDLE, data: &[u8]) -> bool {
    let mut done = 0usize;
    while done < data.len() {
        let mut wrote: u32 = 0;
        let want = ((data.len() - done).min(1024 * 1024)) as u32;
        let ok = unsafe { WriteFile(h, data[done..].as_ptr(), want, &mut wrote, std::ptr::null_mut()) };
        if ok == 0 || wrote == 0 {
            return false;
        }
        done += wrote as usize;
    }
    true
}

/// 同步执行命令并捕获输出（stdout+stderr 合并），返回 (退出码, 文本)。
pub fn run_capture(exe: &str, args: &str, timeout_ms: u32) -> (u32, String) {
    // 命令行 = "exe" + 参数。
    let cmd = format!("{} {}", quote(exe), args);
    // 建立输出管道；stderr 也导到同一个管道（顺序可能与控制台略有差异，但足够解析）。
    let sa = SECURITY_ATTRIBUTES { n_length: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32, lp_security_descriptor: std::ptr::null_mut(), b_inherit_handle: 1 };
    let mut out_read: HANDLE = std::ptr::null_mut();
    let mut out_write: HANDLE = std::ptr::null_mut();
    if unsafe { CreatePipe(&mut out_read, &mut out_write, &sa, 0) } == 0 {
        return (1, String::new());
    }
    unsafe { SetHandleInformation(out_read, HANDLE_FLAG_INHERIT, 0) };
    // stdin 用 NUL，防止 ffmpeg 等待按键。
    let nul_name = to_wide("NUL");
    let nul = unsafe { CreateFileW(nul_name.as_ptr(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, std::ptr::null_mut()) };
    let mut si: STARTUPINFOW = unsafe { std::mem::zeroed() };
    si.cb = std::mem::size_of::<STARTUPINFOW>() as u32;
    si.dw_flags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
    si.w_show_window = SW_HIDE_U16;
    si.h_std_input = nul;
    si.h_std_output = out_write;
    si.h_std_error = out_write;
    let mut cmdw: Vec<u16> = cmd.encode_utf16().collect();
    cmdw.push(0);
    let mut pi: PROCESS_INFORMATION = unsafe { std::mem::zeroed() };
    let ok = unsafe { CreateProcessW(std::ptr::null(), cmdw.as_mut_ptr(), std::ptr::null(), std::ptr::null(), 1, CREATE_NO_WINDOW, std::ptr::null_mut(), std::ptr::null(), &si, &mut pi) };
    unsafe {
        CloseHandle(out_write);
        CloseHandle(nul);
    }
    if ok == 0 {
        unsafe { CloseHandle(out_read) };
        return (1, String::new());
    }
    unsafe { CloseHandle(pi.h_thread) };
    // 读满整个管道（进程退出时写端关闭 → EOF）。
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = vec![0u8; 65536];
    loop {
        let mut got: u32 = 0;
        let r = unsafe { ReadFile(out_read, chunk.as_mut_ptr(), chunk.len() as u32, &mut got, std::ptr::null_mut()) };
        if r == 0 || got == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..got as usize]);
    }
    unsafe { CloseHandle(out_read) };
    // 等进程退出；超时就强杀。
    let r = unsafe { WaitForSingleObject(pi.h_process, timeout_ms) };
    if r != WAIT_OBJECT_0 {
        unsafe { TerminateProcess(pi.h_process, 1) };
        unsafe { WaitForSingleObject(pi.h_process, 2000) };
    }
    // 取退出码并回收句柄。
    let mut code: u32 = 0;
    unsafe { GetExitCodeProcess(pi.h_process, &mut code) };
    unsafe { CloseHandle(pi.h_process) };
    (code, String::from_utf8_lossy(&buf).to_string())
}

/// 读取日志文件末尾若干字节（显示 ffmpeg 真实报错）。
pub fn read_log_tail(path: &str, limit: usize) -> String {
    // 直接读整个文件再取尾部：日志量不大，实现最简单。
    match std::fs::read(path) {
        Ok(data) => {
            let start = data.len().saturating_sub(limit);
            let tail = String::from_utf8_lossy(&data[start..]).trim().to_string();
            if tail.is_empty() {
                "无详细信息".to_string()
            } else {
                tail
            }
        }
        Err(_) => "无详细信息".to_string(),
    }
}

// ============================================================================
// 媒体探测
// ============================================================================

/// 从 `"key": value` 形式的一行 JSON 里取值（ffprobe 的 -of json 是逐行缩进格式）。
fn json_value<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    // 构造 `"key"` 片段，用 contains 定位。
    let pat = format!("\"{}\"", key);
    if !line.contains(&pat) {
        return None;
    }
    // 取冒号后面的部分。
    let rest = line.splitn(2, ':').nth(1)?;
    // 去掉两边空白、逗号与引号。
    Some(rest.trim().trim_end_matches(',').trim_matches('"'))
}

/// 解析 ffprobe 的 JSON 文本（不引第三方 JSON 库，按行扫描足够稳定）。
fn parse_ffprobe_json(text: &str) -> MediaInfo {
    let mut info = MediaInfo::default();
    // 是否已经抓到第一条视频流；抓到之后就忽略后续（封面图等）。
    let mut video_done = false;
    // 当前是否处于“第一条视频流”的对象里。
    let mut in_video = false;
    for line in text.lines() {
        let t = line.trim();
        // codec_type 决定后续字段属于哪条流。
        if let Some(v) = json_value(t, "codec_type") {
            if v == "audio" {
                info.has_audio = true;
                in_video = false;
            } else if v == "video" {
                if !video_done {
                    video_done = true;
                    in_video = true;
                } else {
                    in_video = false;
                }
            }
        }
        // 宽高只在第一条视频流里取。
        if in_video {
            if let Some(v) = json_value(t, "width") {
                if let Ok(n) = v.parse::<i32>() {
                    info.width = n;
                }
            }
            if let Some(v) = json_value(t, "height") {
                if let Ok(n) = v.parse::<i32>() {
                    info.height = n;
                }
            }
        }
        // 时长：流与 format 都有，取最大值（format 是整段时长）。
        if let Some(v) = json_value(t, "duration") {
            if let Ok(d) = v.parse::<f64>() {
                if d > info.duration {
                    info.duration = d;
                }
            }
        }
        // 旋转：手机竖拍视频常见 90/270，需要交换宽高。
        if let Some(v) = json_value(t, "rotation") {
            if let Ok(deg) = v.parse::<f64>() {
                let d = (deg.round() as i32).rem_euclid(360);
                if d == 90 || d == 270 {
                    std::mem::swap(&mut info.width, &mut info.height);
                }
            }
        }
    }
    if info.width <= 0 || info.height <= 0 {
        info.error = "文件中没有可用的视频流".to_string();
    }
    info
}

/// 没有 ffprobe 时的兜底：解析 `ffmpeg -i` 的文本输出。
fn parse_ffmpeg_info(text: &str) -> MediaInfo {
    let mut info = MediaInfo::default();
    // Duration: 00:01:23.45
    for line in text.lines() {
        if let Some(pos) = line.find("Duration:") {
            let rest = &line[pos + 9..];
            let parts: Vec<&str> = rest.trim().split(':').collect();
            if parts.len() >= 3 {
                let h = parts[0].trim().parse::<f64>().unwrap_or(0.0);
                let m = parts[1].trim().parse::<f64>().unwrap_or(0.0);
                // 秒里可能是逗号小数点（某些本地化版本）。
                let s = parts[2].trim().split(',').next().unwrap_or("0").split(' ').next().unwrap_or("0").parse::<f64>().unwrap_or(0.0);
                info.duration = h * 3600.0 + m * 60.0 + s;
            }
        }
        if line.contains("Audio:") {
            info.has_audio = true;
        }
        // 第一条 Video 流（跳过 attached pic 封面）。
        if info.width <= 0 && line.contains("Video:") && !line.contains("attached pic") {
            // 分辨率形如 1920x1080。
            if let Some(xpos) = line.find('x') {
                // 向左取数字。
                let bytes = line.as_bytes();
                let mut l = xpos;
                while l > 0 && bytes[l - 1].is_ascii_digit() {
                    l -= 1;
                }
                // 向右取数字。
                let mut r = xpos + 1;
                while r < bytes.len() && bytes[r].is_ascii_digit() {
                    r += 1;
                }
                if l < xpos && r > xpos + 1 {
                    let w = line[l..xpos].parse::<i32>().unwrap_or(0);
                    let h = line[xpos + 1..r].parse::<i32>().unwrap_or(0);
                    // 过滤掉 “yuv420p” 之类误判：宽高都得大于 16。
                    if w > 16 && h > 16 {
                        info.width = w;
                        info.height = h;
                    }
                }
            }
        }
        // rotation of -90
        if let Some(pos) = line.find("rotation of") {
            let rest = line[pos + 11..].trim();
            let num: String = rest.chars().take_while(|c| c.is_ascii_digit() || *c == '-').collect();
            if let Ok(deg) = num.parse::<i32>() {
                let d = deg.rem_euclid(360);
                if d == 90 || d == 270 {
                    std::mem::swap(&mut info.width, &mut info.height);
                }
            }
        }
    }
    if info.width <= 0 || info.height <= 0 {
        info.error = "文件中没有可用的视频流".to_string();
    }
    info
}

/// 读取媒体信息：优先 ffprobe，失败再 ffmpeg -i 兜底。
pub fn probe_media(tools: &Tools, path: &str) -> MediaInfo {
    // ffprobe 路径：字段齐全、解析稳定。
    if !tools.ffprobe.is_empty() {
        let args = format!("-v error -show_entries stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration -of json {}", quote(path));
        let (rc, out) = run_capture(&tools.ffprobe, &args, 30000);
        if rc == 0 && !out.trim().is_empty() {
            let info = parse_ffprobe_json(&out);
            if info.width > 0 && info.height > 0 {
                return info;
            }
        }
    }
    // ffmpeg -i 兜底：只读输入时退出码非 0 是正常的，能否解析出信息才是判据。
    if !tools.ffmpeg.is_empty() {
        let args = format!("-hide_banner -nostdin -v info -i {}", quote(path));
        let (_, out) = run_capture(&tools.ffmpeg, &args, 30000);
        let info = parse_ffmpeg_info(&out);
        if info.width > 0 && info.height > 0 {
            return info;
        }
        if info.error.is_empty() {
            let mut info = info;
            info.error = "无法解析视频信息".to_string();
            return info;
        }
        return info;
    }
    MediaInfo { error: "未找到可用的 ffmpeg / ffprobe".to_string(), ..Default::default() }
}

/// 实测编码器是否真的可用（比查 -encoders 列表可靠，驱动不匹配时列表里有但初始化会失败）。
pub fn probe_encoder(tools: &Tools, encoder: &str, width: i32, height: i32) -> bool {
    let args = format!(
        "-hide_banner -nostdin -v error -f lavfi -i color=c=black:s={}x{}:r=1:d=0.1 -frames:v 1 -c:v {} -pix_fmt yuv420p -f null -",
        width.max(2),
        height.max(2),
        encoder
    );
    let (rc, _) = run_capture(&tools.ffmpeg, &args, 20000);
    rc == 0
}

/// 按“用户偏好 → 显卡 → CPU”的顺序给出候选编码器列表。
pub fn encoder_candidates(pref: &str, hevc: bool) -> Vec<String> {
    // 硬件编码器的前缀。
    let prefix = if hevc { "hevc_" } else { "h264_" };
    // CPU 兜底。
    let cpu = if hevc { "libx265" } else { "libx264" };
    let p = pref.trim().to_lowercase();
    let mut out: Vec<String> = Vec::new();
    if p != "cpu" {
        if p == "auto" || p == "nvenc" {
            out.push(format!("{}nvenc", prefix));
        }
        if p == "auto" || p == "qsv" {
            out.push(format!("{}qsv", prefix));
        }
        if p == "auto" || p == "amf" {
            out.push(format!("{}amf", prefix));
        }
    }
    out.push(cpu.to_string());
    out
}

/// 把质量档位（0 高 / 1 中 / 2 低）翻译成 ffmpeg 参数。
pub fn quality_args(encoder: &str, quality: i32) -> String {
    // 档位钳到 0~2。
    let q = quality.clamp(0, 2) as usize;
    if encoder.starts_with("libx") {
        // H.265 同画质 CRF 比 H.264 高 2~5。
        let crf_h264 = [18, 23, 28];
        let crf_h265 = [20, 26, 30];
        let crf = if encoder == "libx265" { crf_h265[q] } else { crf_h264[q] };
        return format!("-preset medium -crf {}", crf);
    }
    // 硬件编码器统一用码率，兼容性最好。
    let bps = ["10M", "6M", "3M"];
    format!("-b:v {}", bps[q])
}

// （模块结束：所有辅助函数都在上方，未使用项由编译器按需裁剪。）
