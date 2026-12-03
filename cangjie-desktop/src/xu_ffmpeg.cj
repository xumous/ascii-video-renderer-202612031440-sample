// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— ffmpeg 工具层
// 文件名：xu_ffmpeg.cj
// 作用：定位随包分发的 ffmpeg/ffprobe/ffplay，探测媒体信息，解码图片/视频帧，
//       实测硬件编码器是否可用，以及保存 JPEG（PNG 由 xu_png.cj 自己写）。
// 知识点：路径优先级搜索、ffprobe CSV 输出、lavfi 测试源、编码器可用性实测。
// 难度：中等 —— 主要是“找不到工具时怎么兜底”的工程细节。
// ==========================================================================

// 环境变量读取。
import std.env.*

// 整数/浮点解析。
import std.convert.*

// 动态数组。
import std.collection.*

// 文件读写（配置文件）。
import std.fs.*

// 取当前 exe 的完整路径（后面推目录用）。
foreign func GetModuleFileNameW(hmod: CPointer<Unit>, buf: CPointer<UInt16>, size: UInt32): UInt32

// 媒体信息：duration=0 表示未知。
class XuMediaInfo {
    // 视频宽。
    var width: Int64 = 0
    // 视频高。
    var height: Int64 = 0
    // 时长（秒）。
    var duration: Float64 = 0.0
    // 是否有音轨。
    var hasAudio: Bool = false
    // 错误说明（成功时为空串）。
    var error: String = ""
}

// 取当前 exe 所在目录（末尾不带反斜杠）。
func xuExeDir(): String {
    // 1024 个宽字符的缓冲，足够容纳长路径。
    let buf = Array<UInt16>(1024, repeat: 0u16)
    // 固定数组取指针。
    let handle = unsafe { acquireArrayRawData(buf) }
    // 调用 API。
    let n = unsafe { GetModuleFileNameW(CPointer<Unit>(), handle.pointer, 1024u32) }
    // 解除固定。
    unsafe { releaseArrayRawData(handle) }
    // 长度为 0 说明失败，退化为当前目录。
    if (n == 0u32) {
        return "."
    }
    // 取有效部分并转字符串。
    let full = xuFromWideArray(buf, Int64(n))
    // 找最后一个反斜杠。
    let pos = xuLastIndexOf(full, 92u8)
    // 没有反斜杠（相对路径）就返回 "."。
    if (pos < 0) {
        return "."
    }
    // 截取目录部分。
    full[0..pos]
}

// UTF-16 数组（不含结尾 0）→ UTF-8 字符串。
func xuFromWideArray(buf: Array<UInt16>, n: Int64): String {
    // 长度为 0 返回空串。
    if (n <= 0) {
        return ""
    }
    // 先问需要多少 UTF-8 字节。
    let need = unsafe {
        let handle = acquireArrayRawData(buf)
        let r = WideCharToMultiByte(65001u32, 0u32, handle.pointer, Int32(n), CPointer<UInt8>(), 0,
                                    CPointer<UInt8>(), CPointer<Int32>())
        releaseArrayRawData(handle)
        r
    }
    // 分配输出。
    let out = Array<UInt8>(Int64(need), repeat: 0u8)
    // 转换。
    unsafe {
        let h2 = acquireArrayRawData(buf)
        let h3 = acquireArrayRawData(out)
        WideCharToMultiByte(65001u32, 0u32, h2.pointer, Int32(n), h3.pointer, need,
                            CPointer<UInt8>(), CPointer<Int32>())
        releaseArrayRawData(h2)
        releaseArrayRawData(h3)
    }
    // 转成字符串。
    String.fromUtf8(out)
}

// 在字符串里找最后一个指定字符，返回下标（找不到返回 -1）。
func xuLastIndexOf(s: String, ch: UInt8): Int64 {
    // 从后往前找。
    var i = s.size - 1
    // 逐个比较。
    while (i >= 0) {
        // 命中就返回。
        if (s[i] == ch) {
            return i
        }
        i = i - 1
    }
    // 没找到。
    -1
}

// 在字符串里找第一个子串，返回下标（找不到返回 -1）。
func xuIndexOf(s: String, sub: String): Int64 {
    // 子串比原串长，直接失败。
    if (sub.size == 0 || sub.size > s.size) {
        return -1
    }
    // 逐个起点比较（规模很小，O(n*m) 完全够用）。
    for (i in 0..=(s.size - sub.size)) {
        // 先假设匹配。
        var same = true
        // 逐字符比较。
        for (k in 0..sub.size) {
            // 一旦不同就跳出内层。
            if (s[i + k] != sub[k]) {
                same = false
                break
            }
        }
        // 完全匹配返回起点。
        if (same) {
            return i
        }
    }
    // 不存在。
    -1
}

// 拼接目录与文件名（自动补反斜杠）。
func xuJoin(dir: String, name: String): String {
    // 目录为空直接返回文件名。
    if (dir.size == 0) {
        return name
    }
    // 目录已带分隔符。
    if (dir[dir.size - 1] == 92u8 || dir[dir.size - 1] == 47u8) {
        return dir + name
    }
    // 补一个反斜杠。
    dir + "\\" + name
}

// 取路径的目录部分。
func xuPathDir(path: String): String {
    // 先找反斜杠，再找正斜杠，取较大者。
    let a = xuLastIndexOf(path, 92u8)
    // 正斜杠位置。
    let b = xuLastIndexOf(path, 47u8)
    // 取较大值。
    let pos = if (a > b) { a } else { b }
    // 没有分隔符返回空串（当前目录）。
    if (pos < 0) {
        return ""
    }
    // 截取（根目录 "C:\" 时返回 "C:"，够用）。
    path[0..pos]
}

// 取文件名（不含目录）。
func xuPathFileName(path: String): String {
    // 目录长度。
    let d = xuPathDir(path)
    // 目录为空说明整个就是文件名。
    if (d.size == 0) {
        return path
    }
    // 跳过目录 + 分隔符。
    path[d.size + 1..path.size]
}

// 取扩展名（含点，小写）。
func xuPathExt(path: String): String {
    // 取文件名后再找最后一个点。
    let name = xuPathFileName(path)
    // 位置。
    let pos = xuLastIndexOf(name, 46u8)
    // 没有扩展名。
    if (pos < 0) {
        return ""
    }
    // 返回小写扩展名。
    name[pos..name.size].toAsciiLower()
}

// 去掉扩展名。
func xuPathStem(path: String): String {
    // 取文件名。
    let name = xuPathFileName(path)
    // 找点。
    let pos = xuLastIndexOf(name, 46u8)
    // 没有点就是全部。
    if (pos <= 0) {
        return name
    }
    // 截断。
    name[0..pos]
}

// 判断是不是视频扩展名。
func xuIsVideoExt(path: String): Bool {
    // 支持的视频容器（与原版一致）。
    let ext = xuPathExt(path)
    // 逐个比较。
    ext == ".mp4" || ext == ".avi" || ext == ".mkv" || ext == ".mov" || ext == ".wmv" ||
    ext == ".flv" || ext == ".webm" || ext == ".m4v" || ext == ".mpg" || ext == ".mpeg" ||
    ext == ".ts" || ext == ".3gp"
}

// 判断是不是图片扩展名。
func xuIsImageExt(path: String): Bool {
    // 支持的图片格式。
    let ext = xuPathExt(path)
    // 逐个比较。
    ext == ".bmp" || ext == ".png" || ext == ".jpg" || ext == ".jpeg" || ext == ".gif" ||
    ext == ".webp" || ext == ".tif" || ext == ".tiff"
}

// 取程序目录里可能存放 ffmpeg 的候选目录列表。
func xuFfmpegCandidates(): ArrayList<String> {
    // 结果列表。
    let list = ArrayList<String>()
    // 1) 环境变量优先：XU_FFMPEG 可以指向目录，也可以直接指向 ffmpeg.exe。
    let env = getVariable("XU_FFMPEG")
    // 有环境变量就加进来。
    if (env.isSome()) {
        // 取字符串。
        let v = env.getOrThrow()
        // 指向文件时取目录。
        if (xuPathExt(v) == ".exe") {
            list.add(xuPathDir(v))
        } else {
            list.add(v)
        }
    }
    // 2) exe 同级 ffmpeg 目录（打包后的标准位置）。
    let exeDir = xuExeDir()
    list.add(xuJoin(exeDir, "ffmpeg"))
    // 3) exe 同级。
    list.add(exeDir)
    // 4) exe 同级 bin。
    list.add(xuJoin(exeDir, "bin"))
    // 5) 开发态：上一级目录的 ffmpeg（cangjie-desktop/ffmpeg）。
    list.add(xuJoin(xuPathDir(exeDir), "ffmpeg"))
    // 6) 再上一级（项目根 shared/ffmpeg/bin，便于未打包时直接调试）。
    list.add(xuJoin(xuPathDir(xuPathDir(exeDir)), "shared\\ffmpeg\\bin"))
    // 7) 常见安装位置。
    list.add("C:\\ffmpeg\\bin")
    list.add("C:\\Program Files\\ffmpeg\\bin")
    // 返回。
    list
}

// 在候选目录里找指定 exe，找不到返回空串。
func xuFindTool(name: String, extraDir: String): String {
    // 先查额外指定的目录（用户记忆的路径）。
    if (extraDir.size > 0) {
        // 可能是 exe 本身。
        if (xuPathExt(extraDir) == ".exe" && xuExists(extraDir)) {
            return extraDir
        }
        // 也可能是目录。
        let p = xuJoin(extraDir, name)
        if (xuExists(p)) {
            return p
        }
    }
    // 遍历候选目录。
    let dirs = xuFfmpegCandidates()
    for (i in 0..dirs.size) {
        // 拼路径。
        let p = xuJoin(dirs[i], name)
        // 命中就返回。
        if (xuExists(p)) {
            return p
        }
    }
    // 最后查 PATH：逐个目录试。
    let pathVar = getVariable("PATH")
    if (pathVar.isSome()) {
        // 用分号切分。
        let parts = pathVar.getOrThrow().split(";")
        for (i in 0..parts.size) {
            // 跳过空项。
            if (parts[i].size == 0) {
                continue
            }
            // 拼路径。
            let p = xuJoin(parts[i], name)
            // 命中返回。
            if (xuExists(p)) {
                return p
            }
        }
    }
    // 没找到。
    ""
}

// 定位 ffmpeg.exe。
func xuFindFfmpeg(): String {
    // 先读用户记忆的路径。
    let saved = xuLoadSetting("ffmpeg")
    // 查工具。
    xuFindTool("ffmpeg.exe", saved)
}

// 定位 ffprobe.exe：优先与 ffmpeg 同目录，保证版本匹配。
func xuFindFfprobe(ffmpeg: String): String {
    // ffmpeg 路径有效时先看同目录。
    if (ffmpeg.size > 0) {
        // 同目录的 ffprobe。
        let p = xuJoin(xuPathDir(ffmpeg), "ffprobe.exe")
        // 存在就返回。
        if (xuExists(p)) {
            return p
        }
    }
    // 再按常规搜索。
    xuFindTool("ffprobe.exe", "")
}

// 定位 ffplay.exe（只用于播放原视频声音）。
func xuFindFfplay(ffmpeg: String): String {
    // 同目录优先。
    if (ffmpeg.size > 0) {
        // 同目录的 ffplay。
        let p = xuJoin(xuPathDir(ffmpeg), "ffplay.exe")
        // 存在就返回。
        if (xuExists(p)) {
            return p
        }
    }
    // 常规搜索。
    xuFindTool("ffplay.exe", "")
}

// 配置文件路径：优先 exe 同级，写不进去就退回临时目录。
func xuConfigPath(): String {
    // exe 同级路径（写不进去时保存会失败，但读取永远是安全的）。
    xuJoin(xuExeDir(), "xu-ascii-cangjie.ini")
}

// 读配置项（key=value 每行一条），不存在返回空串。
func xuLoadSetting(key: String): String {
    // 读配置文件。
    let text = xuReadTextFile(xuConfigPath(), 65536)
    // 逐行扫描。
    let lines = text.split("\n")
    for (i in 0..lines.size) {
        // 去掉行尾回车。
        var line = lines[i].trimAscii()
        // 找等号。
        let pos = xuIndexOf(line, "=")
        // 没有等号跳过。
        if (pos <= 0) {
            continue
        }
        // 匹配键名。
        if (line[0..pos] == key) {
            return line[pos + 1..line.size]
        }
    }
    // 没找到。
    ""
}

// 保存配置项（简单覆盖写，只保存 ffmpeg 路径）。
func xuSaveSetting(key: String, value: String): Unit {
    // 组装一行。
    let line = key + "=" + value + "\r\n"
    // 写文件。
    try {
        File.writeTo(xuConfigPath(), line.toArray())
    } catch (e: Exception) {
        // 写失败忽略（不影响主流程）。
    }
}

// 用 ffprobe 读一个数值条目，失败返回空串。
func xuProbeEntry(ffprobe: String, args: Array<String>): String {
    // 临时日志路径（stderr）。
    let log = xuJoin(xuTempDir(), "xu-ffprobe-" + xuRandomTag() + ".log")
    // 运行。
    let r = xuProcRun(ffprobe, args, log)
    // 删除日志。
    xuDeleteFile(log)
    // 退出码非 0 视为失败。
    if (r[0] != 0) {
        return ""
    }
    // 去掉首尾空白。
    r[1].trimAscii()
}

// 取临时目录。
func xuTempDir(): String {
    // 优先 TEMP 环境变量。
    let t = getVariable("TEMP")
    // 有就用。
    if (t.isSome()) {
        return t.getOrThrow()
    }
    // 其次 TMP。
    let t2 = getVariable("TMP")
    // 有就用。
    if (t2.isSome()) {
        return t2.getOrThrow()
    }
    // 兜底当前目录。
    "."
}

// 生成一个短随机标签（临时文件名用），避免并发导出互相覆盖。
func xuRandomTag(): String {
    // 用毫秒计时 + 进程 ID 混出一个数，足够区分同一台机器上的并发任务。
    let t = unsafe { GetTickCount64() }
    // 进程 ID。
    let pid = unsafe { GetCurrentProcessId() }
    // 混合后转 16 进制字符串。
    let v = t ^ (UInt64(pid) << 32)
    // 只取低 32 位，够用。
    xuToHex(UInt32(v & 0xFFFFFFFFu64))
}

// 无符号整数转 8 位十六进制字符串。
func xuToHex(v: UInt32): String {
    // 字符表（按字节访问，所以用 String 的字节下标）。
    let digits = "0123456789abcdef"
    // 结果字节缓冲：固定 8 个字符。
    let out = Array<UInt8>(8, repeat: 0u8)
    // 从高到低 8 个半字节。
    for (i in 0..8) {
        // 计算移位量。
        let shift = (7 - i) * 4
        // 取半字节。
        let nib = Int64((v >> UInt32(shift)) & 0xFu32)
        // 取对应字符的字节。
        out[i] = digits[nib]
    }
    // 字节缓冲转字符串返回。
    String.fromUtf8(out)
}

// 探测媒体信息：优先 ffprobe，失败再用 ffmpeg -i 的文本兜底。
func xuProbeMedia(path: String): XuMediaInfo {
    // 结果对象。
    let info = XuMediaInfo()
    // 定位工具。
    let ffmpeg = xuFindFfmpeg()
    // ffprobe 与 ffmpeg 同目录。
    let ffprobe = xuFindFfprobe(ffmpeg)
    // 有 ffprobe 时走精确路径。
    if (ffprobe.size > 0) {
        // 取第一条视频流的分辨率（CSV："1920,1080"）。
        let wh = xuProbeEntry(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_entries",
                                        "stream=width,height", "-of", "csv=p=0", path])
        // 解析分辨率。
        if (wh.size > 0) {
            // 逗号切分。
            let parts = wh.split(",")
            // 至少两段。
            if (parts.size >= 2) {
                // 宽。
                let w = Int64.tryParse(parts[0].trimAscii())
                // 高。
                let h = Int64.tryParse(parts[1].trimAscii())
                // 都解析成功才赋值。
                if (w.isSome() && h.isSome()) {
                    info.width = w.getOrThrow()
                    info.height = h.getOrThrow()
                }
            }
        }
        // 取时长。
        let dur = xuProbeEntry(ffprobe, ["-v", "error", "-show_entries", "format=duration",
                                         "-of", "default=nw=1:nk=1", path])
        // 解析浮点。
        let d = Float64.tryParse(dur)
        // 成功则赋值。
        if (d.isSome()) {
            info.duration = d.getOrThrow()
        }
        // 取音频流序号，非空说明有音轨。
        let au = xuProbeEntry(ffprobe, ["-v", "error", "-select_streams", "a:0", "-show_entries",
                                       "stream=index", "-of", "csv=p=0", path])
        // 有输出就有音轨。
        info.hasAudio = au.size > 0
        // 分辨率有效就返回。
        if (info.width > 0 && info.height > 0) {
            return info
        }
    }
    // ffmpeg 兜底：解析 `ffmpeg -i` 的输出文本。
    if (ffmpeg.size > 0) {
        // 日志文件。
        let log = xuJoin(xuTempDir(), "xu-ffinfo-" + xuRandomTag() + ".log")
        // 运行（只读输入时退出码非 0 是正常现象，关键是文本）。
        let r = xuProcRun(ffmpeg, ["-hide_banner", "-nostdin", "-i", path], log)
        // 合并 stdout/stderr 文本。
        let text = r[1] + xuReadTextFile(log, 65536)
        // 删除日志。
        xuDeleteFile(log)
        // 解析分辨率。
        if (info.width <= 0) {
            let pos = xuIndexOf(text, "Video:")
            // 找到 Video 行后在其后 200 字符里找 数字x数字。
            if (pos >= 0) {
                let tail = text[pos..(if (pos + 200 < text.size) { pos + 200 } else { text.size })]
                // 逐字符扫描。
                let dim = xuScanDimension(tail)
                // 有效就赋值。
                if (dim[0] > 0 && dim[1] > 0) {
                    info.width = dim[0]
                    info.height = dim[1]
                }
            }
        }
        // 解析时长 "Duration: 00:00:30.00"。
        if (info.duration <= 0.0) {
            info.duration = xuScanDuration(text)
        }
        // 判断音轨。
        if (!info.hasAudio) {
            info.hasAudio = xuIndexOf(text, "Audio:") >= 0
        }
    }
    // 分辨率仍然无效：给出错误说明。
    if (info.width <= 0 || info.height <= 0) {
        info.error = if (ffmpeg.size == 0) { "未找到可用的 ffmpeg / ffprobe" } else { "无法解析媒体信息" }
    }
    // 返回。
    info
}

// 从一段文本里扫描“数字x数字”形式的分辨率。
func xuScanDimension(text: String): Array<Int64> {
    // 结果：宽、高。
    var w: Int64 = 0
    // 高。
    var h: Int64 = 0
    // 遍历每个位置，找 'x' 前后都是数字的情况。
    for (i in 0..text.size) {
        // 必须是 x 或 X。
        if (text[i] != 120u8 && text[i] != 88u8) {
            continue
        }
        // 向前找连续数字。
        var a = i
        // 至少一位。
        while (a > 0 && xuIsDigit(text[a - 1])) {
            a = a - 1
        }
        // 向后找连续数字。
        var b = i + 1
        // 至少一位。
        while (b < text.size && xuIsDigit(text[b])) {
            b = b + 1
        }
        // 前后都要有数字，且长度合理（2~5 位）。
        if (a < i && b > i + 1 && i - a >= 2 && i - a <= 5 && b - i - 1 >= 2 && b - i - 1 <= 5) {
            // 解析宽。
            let pw = Int64.tryParse(text[a..i])
            // 解析高。
            let ph = Int64.tryParse(text[i + 1..b])
            // 成功就记录并结束。
            if (pw.isSome() && ph.isSome()) {
                w = pw.getOrThrow()
                h = ph.getOrThrow()
                break
            }
        }
    }
    // 返回 [宽, 高]。
    [w, h]
}

// 判断字符是否是 0~9。
func xuIsDigit(c: UInt8): Bool {
    // 直接用区间比较。
    c >= 48u8 && c <= 57u8
}

// 从 ffmpeg 文本里扫描 "Duration: HH:MM:SS.ss"。
func xuScanDuration(text: String): Float64 {
    // 找标记。
    let pos = xuIndexOf(text, "Duration:")
    // 没有就是未知。
    if (pos < 0) {
        return 0.0
    }
    // 从冒号后开始找形如 00:00:30.00 的片段。
    var i = pos + 9
    // 一直找到文本结束前 11 个字符。
    while (i + 11 <= text.size) {
        // 检查模式：两位数字 + ':' 。
        if (xuIsDigit(text[i]) && xuIsDigit(text[i + 1]) && text[i + 2] == 58u8 &&
            xuIsDigit(text[i + 3]) && xuIsDigit(text[i + 4]) && text[i + 5] == 58u8 &&
            xuIsDigit(text[i + 6]) && xuIsDigit(text[i + 7])) {
            // 解析时/分/秒。
            let hh = Int64.tryParse(text[i..i + 2])
            // 分。
            let mm = Int64.tryParse(text[i + 3..i + 5])
            // 秒（可能带小数）。
            var secText = text[i + 6..i + 8]
            // 有小点时补上。
            if (i + 9 < text.size && (text[i + 8] == 46u8 || text[i + 8] == 44u8)) {
                var j = i + 9
                // 继续吃数字。
                while (j < text.size && xuIsDigit(text[j])) {
                    j = j + 1
                }
                // 截取。
                secText = text[i + 6..j].replace(",", ".")
            }
            // 解析秒。
            let ss = Float64.tryParse(secText)
            // 全部成功才算数。
            if (hh.isSome() && mm.isSome() && ss.isSome()) {
                return Float64(hh.getOrThrow() * 3600 + mm.getOrThrow() * 60) + ss.getOrThrow()
            }
        }
        // 继续往后找。
        i = i + 1
    }
    // 没找到。
    0.0
}

// 用 ffmpeg 把一段视频/图片解码成 cols×rows 的 RGB 网格（一帧）。
// 返回长度 cols*rows*3 的数组，失败返回空数组。
func xuDecodeGrid(ffmpeg: String, path: String, cols: Int64, rows: Int64): Array<UInt8> {
    // 参数校验。
    if (ffmpeg.size == 0 || cols <= 0 || rows <= 0) {
        return Array<UInt8>(0, repeat: 0u8)
    }
    // 需要的字节数。
    let need = cols * rows * 3
    // stderr 日志。
    let log = xuJoin(xuTempDir(), "xu-dec-" + xuRandomTag() + ".log")
    // 启动 ffmpeg：缩放到网格尺寸，输出一帧 RGB24。
    let maybe = xuProcStart(ffmpeg, ["-hide_banner", "-v", "error", "-nostdin", "-i", path,
                                     "-map", "0:v:0", "-an", "-frames:v", "1",
                                     "-vf", "scale=" + cols.toString() + ":" + rows.toString() +
                                     ":flags=lanczos",
                                     "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"], false, true, log)
    // 启动失败。
    if (maybe.isNone()) {
        xuDeleteFile(log)
        return Array<UInt8>(0, repeat: 0u8)
    }
    // 取对象。
    let p = maybe.getOrThrow()
    // 结果缓冲。
    let out = Array<UInt8>(need, repeat: 0u8)
    // 已读字节。
    var got: Int64 = 0
    // 循环读满一帧。
    while (got < need) {
        // 从剩余位置开始读。
        let n = p.read(out[got..need])
        // EOF 提前结束。
        if (n <= 0) {
            break
        }
        // 累加。
        got = got + n
    }
    // 等进程退出。
    p.wait()
    // 清理。
    p.closeAll()
    // 删日志。
    xuDeleteFile(log)
    // 没读满说明解码失败。
    if (got < need) {
        return Array<UInt8>(0, repeat: 0u8)
    }
    // 返回网格。
    out
}

// 用 ffmpeg 测试某个编码器在当前机器上是否真的可用（比查 -encoders 列表可靠）。
func xuProbeEncoder(ffmpeg: String, encoder: String, w: Int64, h: Int64): Bool {
    // 工具必须存在。
    if (ffmpeg.size == 0) {
        return false
    }
    // 日志。
    let log = xuJoin(xuTempDir(), "xu-enc-" + xuRandomTag() + ".log")
    // 用 lavfi 造 1 帧黑画面，编码到 null 输出。
    let r = xuProcRun(ffmpeg, ["-hide_banner", "-v", "error", "-f", "lavfi", "-i",
                               "color=c=black:s=" + w.toString() + "x" + h.toString() + ":r=1:d=0.1",
                               "-frames:v", "1", "-c:v", encoder, "-pix_fmt", "yuv420p",
                               "-f", "null", "-"], log)
    // 删日志。
    xuDeleteFile(log)
    // 退出码 0 表示真的能用。
    r[0] == 0
}

// 按“用户偏好 → 显卡 → CPU”给出编码器候选顺序。
func xuEncoderCandidates(pref: String, hevc: Bool): Array<String> {
    // 前缀：H.264 还是 HEVC。
    let prefix = if (hevc) { "hevc_" } else { "h264_" }
    // CPU 兜底编码器。
    let cpu = if (hevc) { "libx265" } else { "libx264" }
    // 归一化用户选择。
    let p = pref.trimAscii().toAsciiLower()
    // 结果列表。
    let out = ArrayList<String>()
    // 用户没选 CPU 时，先尝试显卡编码。
    if (p != "cpu") {
        // auto 表示三种都试。
        if (p == "auto" || p == "nvenc") {
            out.add(prefix + "nvenc")
        }
        // QSV。
        if (p == "auto" || p == "qsv") {
            out.add(prefix + "qsv")
        }
        // AMF。
        if (p == "auto" || p == "amf") {
            out.add(prefix + "amf")
        }
    }
    // 最后一定是 CPU。
    out.add(cpu)
    // 转数组返回。
    out.toArray()
}

// 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。
func xuQualityArgs(encoder: String, quality: Int64): Array<String> {
    // 质量裁剪到 0..2。
    let q = if (quality < 0) { 0 } else { if (quality > 2) { 2 } else { quality } }
    // CPU 编码器用 CRF；H.265 同画质 CRF 比 H.264 高一点。
    if (encoder.startsWith("libx")) {
        // 三档取值。
        let crf = if (encoder == "libx265") {
            if (q == 0) { 24 } else { if (q == 1) { 28 } else { 32 } }
        } else {
            if (q == 0) { 18 } else { if (q == 1) { 23 } else { 28 } }
        }
        // preset medium 兼顾速度与体积。
        return ["-preset", "medium", "-crf", crf.toString()]
    }
    // 显卡编码器统一用码率，兼容性最好。
    let br = if (q == 0) { "10M" } else { if (q == 1) { "6M" } else { "3M" } }
    // 返回参数。
    ["-b:v", br]
}

// 把 RGB 位图写成 JPEG（交给 ffmpeg 编码，避免自己实现 DCT）。
func xuSaveJpeg(ffmpeg: String, path: String, w: Int64, h: Int64, rgb: Array<UInt8>): Bool {
    // 工具缺失直接失败。
    if (ffmpeg.size == 0) {
        return false
    }
    // 日志。
    let log = xuJoin(xuTempDir(), "xu-jpg-" + xuRandomTag() + ".log")
    // 启动编码进程：从 stdin 读原始帧。
    let maybe = xuProcStart(ffmpeg, ["-hide_banner", "-v", "error", "-y", "-f", "rawvideo",
                                     "-pix_fmt", "rgb24", "-s", w.toString() + "x" + h.toString(),
                                     "-i", "pipe:0", "-frames:v", "1", "-q:v", "2", path],
                            true, false, log)
    // 启动失败。
    if (maybe.isNone()) {
        xuDeleteFile(log)
        return false
    }
    // 取对象。
    let p = maybe.getOrThrow()
    // 写入像素。
    let ok = p.writeAll(rgb)
    // 关闭 stdin，ffmpeg 才会收尾。
    p.closeStdin()
    // 等退出。
    let code = p.wait()
    // 清理。
    p.closeAll()
    // 删日志。
    xuDeleteFile(log)
    // 既写成功、退出码又是 0 才算成功。
    ok && code == 0 && xuExists(path)
}

// 在目录里生成不与已有文件冲突的路径：同名自动追加 _1、_2…
func xuUniquePath(path: String): String {
    // 不存在就直接用。
    if (!xuExists(path)) {
        return path
    }
    // 拆目录、文件名、扩展名。
    let dir = xuPathDir(path)
    // 文件名（不含扩展名）。
    let stem = xuPathStem(path)
    // 扩展名。
    let ext = xuPathExt(path)
    // 从 1 开始试。
    for (i in 1..10000) {
        // 拼候选名。
        let cand = xuJoin(dir, stem + "_" + i.toString() + ext)
        // 不存在就用它。
        if (!xuExists(cand)) {
            return cand
        }
    }
    // 极端情况用随机后缀兜底。
    xuJoin(dir, stem + "_" + xuRandomTag() + ext)
}
