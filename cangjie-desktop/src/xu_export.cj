// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— 字符视频导出
// 文件名：xu_export.cj
// 作用：解码原视频 → 逐帧渲染字符画 → 管道喂给 ffmpeg 编码，并做长视频完整性校验。
// 关键修复（对应 SPEC.md §3，原版 task6_3 的 bug）：
//   1. 音频加 -af apad 再 -shortest：让视频长度决定输出长度，不被短音轨截断；
//   2. 逐帧计数，帧数 < 期望×0.98 判“导出中断”，绝不报完成；
//   3. 写临时文件，成功后才原子改名；同名自动追加 _1，绝不覆盖；
//   4. 完成后探测产物时长，与帧数/帧率比对（容差 1.5%），不一致同样判失败；
//   5. 取消/异常立即终止两个子进程并删除临时文件。
// 知识点：管道背压、64 位帧计数、ffprobe 二次校验、MoveFileEx 原子改名。
// 难度：高 —— 长视频（数小时）下任何一个环节出错都会产生“看起来成功”的残片。
// ==========================================================================

// 动态数组。
import std.collection.*

// 原子布尔（取消标志）。
import std.sync.*

// 文件读写（产物大小校验）。
import std.fs.*

// 原子改名用（MOVEFILE_REPLACE_EXISTING 保证同一磁盘上原子替换）。
foreign func MoveFileExW(oldPath: CPointer<UInt16>, newPath: CPointer<UInt16>, flags: UInt32): Int32

// MOVEFILE_REPLACE_EXISTING = 0x1。
const XU_MOVEFILE_REPLACE_EXISTING: UInt32 = 0x1

// 导出参数：字段与原版 AsciiExportConfig 一一对应。
class XuExportConfig {
    // 输入视频路径。
    var inputPath: String = ""
    // 输出视频路径（实际写入时会自动避让同名文件）。
    var outputPath: String = ""
    // 字符列数。
    var columns: Int64 = 300
    // 帧率。
    var fps: Int64 = 24
    // 编码器偏好：auto/cpu/nvenc/qsv/amf。
    var encoderPref: String = "auto"
    // 是否使用 HEVC。
    var hevc: Bool = false
    // 质量档位 0/1/2。
    var quality: Int64 = 1
    // 是否填充背景。
    var fill: Bool = true
    // 是否使用 MKV 封装。
    var matroska: Bool = false
    // 是否保留音频。
    var includeAudio: Bool = true
}

// 导出结果：成功/取消/失败都放在这里，避免异常跨线程传递麻烦。
class XuExportOutcome {
    // 是否成功。
    var ok: Bool = false
    // 是否被用户取消。
    var cancelled: Bool = false
    // 失败原因（成功时为空）。
    var error: String = ""
    // 最终文件名（自动避让后的真实路径）。
    var target: String = ""
    // 实际使用的编码器名。
    var encoder: String = ""
    // 实际写入帧数（64 位）。
    var frames: Int64 = 0
}

// 导出控制：GUI 在“取消”时要能从界面线程直接杀掉两个子进程。
// 因为读取管道是阻塞的，只置标志位无法立刻唤醒。
class XuExportControl {
    // 当前解码进程。
    var decoder: ?XuProc = None
    // 当前编码进程。
    var encoder: ?XuProc = None
    // 取消标志（后台线程轮询）。
    var cancel: AtomicBool = AtomicBool(false)

    // 立刻终止两个进程（界面线程调用）。
    func killAll(): Unit {
        // 先置取消标志，让循环尽快退出。
        cancel.store(true)
        // 终止解码器。
        if (decoder.isSome()) {
            decoder.getOrThrow().terminate()
        }
        // 终止编码器。
        if (encoder.isSome()) {
            encoder.getOrThrow().terminate()
        }
    }
}

// 判断文件大小是否大于 n 字节（用于确认产物不是 0 字节）。
func xuFileSizeAtLeast(path: String, n: Int64): Bool {
    // 读文件（小文件也读全量，路径只在产物校验时用，开销可接受）。
    try {
        let data = File.readFrom(path)
        return Int64(data.size) >= n
    } catch (e: Exception) {
        return false
    }
}

// 导出字符视频：返回 XuExportOutcome，永不抛异常。
// progress 回调签名：(已写帧数, 期望帧数, 状态文本)。
func xuExportVideo(cfg: XuExportConfig, progress: (Int64, Int64, String) -> Unit,
                   control: XuExportControl): XuExportOutcome {
    // 结果对象。
    let outcome = XuExportOutcome()
    // 输入校验。
    if (cfg.inputPath.size == 0 || !xuExists(cfg.inputPath)) {
        outcome.error = "输入视频不存在：" + cfg.inputPath
        return outcome
    }
    // 输出路径校验。
    if (cfg.outputPath.trimAscii().size == 0) {
        outcome.error = "输出文件路径为空"
        return outcome
    }
    // 找 ffmpeg。
    let ffmpeg = xuFindFfmpeg()
    // 没有 ffmpeg 直接失败。
    if (ffmpeg.size == 0) {
        outcome.error = "未找到 ffmpeg，无法导出视频"
        return outcome
    }
    // 探测源视频。
    let info = xuProbeMedia(cfg.inputPath)
    // 解析不出分辨率就失败。
    if (info.width <= 0 || info.height <= 0) {
        outcome.error = "无法读取视频信息：" + info.error
        return outcome
    }
    // 列数夹到合法范围。
    let cols = if (cfg.columns < XU_MIN_COLUMNS) {
        XU_MIN_COLUMNS
    } else {
        if (cfg.columns > XU_MAX_COLUMNS) { XU_MAX_COLUMNS } else { cfg.columns }
    }
    // 行数按比例换算。
    let rows = xuRowCount(info.width, info.height, cols)
    // 输出像素宽高：字符格 4×8。
    let outW = cols * XU_CELL_W
    // 输出像素高。
    let outH = rows * XU_CELL_H
    // 帧率至少 1。
    let fps = if (cfg.fps < 1) { 1 } else { cfg.fps }
    // 期望帧数 = 时长 × 帧率（时长未知时为 0，跳过比例校验）。
    let expected = if (info.duration > 0.0) { Int64(info.duration * Float64(fps) + 0.5) } else { 0 }
    // 只有源真的有音轨、且用户勾选时才保留音频。
    let withAudio = cfg.includeAudio && info.hasAudio
    // 输出目录。
    let outDir = xuPathDir(cfg.outputPath)
    // 目录不存在直接失败。
    if (outDir.size > 0 && !xuExists(outDir)) {
        outcome.error = "输出目录不存在：" + outDir
        return outcome
    }
    // 容器扩展名。
    let ext = if (cfg.matroska) { ".mkv" } else { ".mp4" }
    // 临时文件与目标同目录，保证最后改名是同一磁盘上的原子操作。
    let tempPath = xuJoin(outDir, "." + xuPathStem(cfg.outputPath) + "-ascii-" + xuRandomTag() + ext)
    // 解码日志。
    let decLog = xuJoin(xuTempDir(), "xu-decode-" + xuRandomTag() + ".log")
    // 编码日志。
    let encLog = xuJoin(xuTempDir(), "xu-encode-" + xuRandomTag() + ".log")
    // 一帧原始网格的字节数。
    let frameBytes = cols * rows * 3
    // 解码参数：把源视频缩放成 cols×rows 的小网格，输出 rgb24 原始流。
    let decArgs = ["-hide_banner", "-v", "error", "-nostdin", "-i", cfg.inputPath,
                   "-map", "0:v:0", "-an",
                   "-vf", "scale=" + cols.toString() + ":" + rows.toString() + ":flags=lanczos,fps=" +
                   fps.toString(),
                   "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]
    // 编码器的候选顺序（显卡优先，CPU 兜底）。
    let candidates = xuEncoderCandidates(cfg.encoderPref, cfg.hevc)
    // 记录每种编码器失败原因，最后统一汇报。
    let failures = ArrayList<String>()
    // 逐个尝试。
    for (ci in 0..candidates.size) {
        // 用户已取消。
        if (control.cancel.load()) {
            outcome.cancelled = true
            return outcome
        }
        // 当前编码器。
        let encoder = candidates[ci]
        // 先实测可用性（显卡驱动不匹配时列表里有但初始化会失败）。
        progress(0, if (expected > 0) { expected } else { 1 }, "正在检测编码器 " + encoder)
        if (!xuProbeEncoder(ffmpeg, encoder, outW, outH)) {
            failures.add(encoder + " 不可用")
            continue
        }
        // 拼编码参数。
        let encArgs = ArrayList<String>()
        // 通用头部。
        encArgs.add("-hide_banner")
        encArgs.add("-v")
        encArgs.add("error")
        encArgs.add("-y")
        // 输入 0：来自 stdin 的原始帧。
        encArgs.add("-f")
        encArgs.add("rawvideo")
        encArgs.add("-pix_fmt")
        encArgs.add("rgb24")
        encArgs.add("-s")
        encArgs.add(outW.toString() + "x" + outH.toString())
        encArgs.add("-r")
        encArgs.add(fps.toString())
        encArgs.add("-i")
        encArgs.add("pipe:0")
        // 有音频时把原视频作为第二个输入。
        if (withAudio) {
            encArgs.add("-i")
            encArgs.add(cfg.inputPath)
            // 只映射第一路视频和第一路音频（可选音频用 ? 让缺失时不报错）。
            encArgs.add("-map")
            encArgs.add("0:v:0")
            encArgs.add("-map")
            encArgs.add("1:a:0?")
            // 音频统一转 AAC 192k。
            encArgs.add("-c:a")
            encArgs.add("aac")
            encArgs.add("-b:a")
            encArgs.add("192k")
            // 关键修复①：apad 无限补静音，配合 -shortest 时由视频决定结束。
            encArgs.add("-af")
            encArgs.add("apad")
            encArgs.add("-shortest")
        } else {
            // 没有音频时只映射视频，避免把封面图等当成输入。
            encArgs.add("-map")
            encArgs.add("0:v:0")
        }
        // 视频编码器。
        encArgs.add("-c:v")
        encArgs.add(encoder)
        // 质量参数（CRF 或码率）。
        let qargs = xuQualityArgs(encoder, cfg.quality)
        for (qi in 0..qargs.size) {
            encArgs.add(qargs[qi])
        }
        // 统一 yuv420p，保证任何播放器都能解。
        encArgs.add("-pix_fmt")
        encArgs.add("yuv420p")
        // HEVC + MP4 时打 hvc1 标签，提高 Safari/QuickTime 兼容性。
        if (cfg.hevc && !cfg.matroska) {
            encArgs.add("-tag:v")
            encArgs.add("hvc1")
        }
        // MP4 时把索引放到文件头，网页可以边下边播。
        if (!cfg.matroska) {
            encArgs.add("-movflags")
            encArgs.add("+faststart")
        }
        // 容器格式 + 临时文件。
        encArgs.add("-f")
        encArgs.add(if (cfg.matroska) { "matroska" } else { "mp4" })
        encArgs.add(tempPath)
        // 报告开始。
        progress(0, if (expected > 0) { expected } else { 1 }, "使用 " + encoder + " 导出")
        // 启动解码器：stdout 走管道。
        let decMaybe = xuProcStart(ffmpeg, decArgs.toArray(), false, true, decLog)
        // 启动失败换下一个编码器。
        if (decMaybe.isNone()) {
            failures.add(encoder + " 启动解码器失败")
            continue
        }
        // 取解码器。
        let dec = decMaybe.getOrThrow()
        // 登记到控制对象，便于界面线程取消时立刻杀掉。
        control.decoder = Some(dec)
        // 启动编码器：stdin 走管道。
        let encMaybe = xuProcStart(ffmpeg, encArgs.toArray(), true, false, encLog)
        // 编码器启动失败：杀掉解码器后换下一个。
        if (encMaybe.isNone()) {
            dec.terminate()
            dec.closeAll()
            control.decoder = None
            failures.add(encoder + " 启动编码器失败")
            continue
        }
        // 取编码器。
        let enc = encMaybe.getOrThrow()
        // 登记。
        control.encoder = Some(enc)
        // 帧计数用 64 位整数，几小时的长视频也不会溢出。
        var frames: Int64 = 0
        // 一帧的读取缓冲。
        let buf = Array<UInt8>(frameBytes, repeat: 0u8)
        // 是否出现致命错误。
        var fatal = false
        // 错误文本。
        var fatalMsg = ""
        // 上次上报时间（节流，避免刷屏）。
        var lastReport: UInt64 = 0
        // 逐帧循环。
        while (true) {
            // 用户取消。
            if (control.cancel.load()) {
                fatal = true
                fatalMsg = ""
                break
            }
            // 读满一帧（ReadFile 可能只返回一部分）。
            var got: Int64 = 0
            // 是否读到 EOF。
            var eof = false
            // 循环读。
            while (got < frameBytes) {
                // 从剩余位置读。
                let n = dec.readRange(buf, got, frameBytes - got)
                // 返回 0 表示解码器结束/被杀。
                if (n <= 0) {
                    eof = true
                    break
                }
                // 累加。
                got = got + n
            }
            // EOF：正常结束。
            if (eof) {
                break
            }
            // 编码器提前退出：写入必然失败，直接报错（不能装作成功）。
            if (control.encoder.isSome() && enc.isDead()) {
                fatal = true
                fatalMsg = "编码器提前退出：" + xuReadTextFile(encLog, 800)
                break
            }
            // 渲染这一帧字符画。
            let art = xuRenderGrid(buf, cols, rows, cfg.fill)
            // 渲染失败属于致命错误。
            if (art.size != outW * outH * 3) {
                fatal = true
                fatalMsg = "字符画渲染失败"
                break
            }
            // 写入编码器（阻塞写入形成背压，管道满时会自动等编码器消费）。
            if (!enc.writeAll(art)) {
                // 取消导致的写失败按“已取消”处理。
                if (control.cancel.load()) {
                    fatal = true
                    fatalMsg = ""
                    break
                }
                // 否则是真的管道断裂。
                fatal = true
                fatalMsg = "写入编码器失败：dead=" + enc.isDead().toString() + " code=" + enc.peekExitCode().toString() + " werr=" + enc.lastWriteError.toString() + " log=" + xuReadTextFile(encLog, 800)
                break
            }
            // 帧计数 +1。
            frames = frames + 1
            // 每 0.4 秒上报一次进度。
            let now = unsafe { GetTickCount64() }
            if (now - lastReport > 400u64) {
                lastReport = now
                // 进度 = 已写帧数 / 期望帧数。
                progress(frames, if (expected > 0) { expected } else { frames },
                         "正在渲染第 " + frames.toString() + " 帧")
            }
        }
        // 取消：杀掉两个进程、删临时文件，返回“已取消”。
        if (control.cancel.load() && fatalMsg.size == 0) {
            dec.terminate()
            enc.terminate()
            dec.closeAll()
            enc.closeAll()
            control.decoder = None
            control.encoder = None
            xuDeleteFile(tempPath)
            xuDeleteFile(decLog)
            xuDeleteFile(encLog)
            outcome.cancelled = true
            return outcome
        }
        // 其它致命错误：清理后决定是否继续尝试下一个编码器。
        if (fatal) {
            dec.terminate()
            enc.terminate()
            dec.closeAll()
            enc.closeAll()
            control.decoder = None
            control.encoder = None
            xuDeleteFile(tempPath)
            failures.add(encoder + " 失败：" + fatalMsg)
            // “导出中断/渲染失败/管道断开”不是编码器能力问题，不再换编码器重试。
            if (fatalMsg.size > 0) {
                outcome.error = fatalMsg
                xuDeleteFile(decLog)
                xuDeleteFile(encLog)
                return outcome
            }
            continue
        }
        // 解码器必须正常退出（退出码 0），否则说明源文件/解码过程异常。
        let decCode = dec.wait()
        // 清理解码器。
        dec.closeAll()
        control.decoder = None
        if (decCode != 0) {
            enc.terminate()
            enc.closeAll()
            control.encoder = None
            xuDeleteFile(tempPath)
            failures.add(encoder + " 失败：视频解码异常（退出码 " + decCode.toString() + "）")
            continue
        }
        // 关键修复②：帧数校验，长视频被截断的最终防线。
        if (expected > 0 && Float64(frames) < Float64(expected) * 0.98) {
            enc.terminate()
            enc.closeAll()
            control.encoder = None
            xuDeleteFile(tempPath)
            xuDeleteFile(decLog)
            xuDeleteFile(encLog)
            outcome.error = "导出中断：只得到 " + frames.toString() + " 帧，期望约 " +
                            expected.toString() + " 帧（视频未导出完整）"
            return outcome
        }
        // 一帧都没有也算失败。
        if (frames <= 0) {
            enc.terminate()
            enc.closeAll()
            control.encoder = None
            xuDeleteFile(tempPath)
            outcome.error = "解码器没有输出任何视频帧"
            return outcome
        }
        // 关闭编码器 stdin，ffmpeg 才会冲洗并正常收尾。
        enc.closeStdin()
        // 等编码器结束（最多 30 分钟，防止异常挂死）。
        var waited: Int64 = 0
        // 轮询等待，期间响应取消。
        while (!enc.isDead()) {
            // 取消：立刻杀掉。
            if (control.cancel.load()) {
                enc.terminate()
                break
            }
            // 每 200ms 检查一次。
            unsafe { Sleep(200u32) }
            waited = waited + 200
            // 超时保护。
            if (waited > 1800000) {
                enc.terminate()
                break
            }
        }
        // 取编码器退出码。
        let encCode = enc.wait()
        // 清理。
        enc.closeAll()
        control.encoder = None
        // 用户在收尾阶段取消。
        if (control.cancel.load()) {
            xuDeleteFile(tempPath)
            xuDeleteFile(decLog)
            xuDeleteFile(encLog)
            outcome.cancelled = true
            return outcome
        }
        // 编码器异常退出。
        if (encCode != 0) {
            xuDeleteFile(tempPath)
            failures.add(encoder + " 失败：视频编码异常（退出码 " + encCode.toString() + "）")
            continue
        }
        // 产物必须存在且有实际内容。
        if (!xuFileSizeAtLeast(tempPath, 1024)) {
            xuDeleteFile(tempPath)
            failures.add(encoder + " 失败：没有生成有效的输出文件")
            continue
        }
        // 关键修复④：二次探测产物时长，与写入帧数/帧率比对。
        let produced = xuProbeMedia(tempPath)
        // 期望时长。
        let want = Float64(frames) / Float64(fps)
        // 容差取 1.5% 与 0.5 秒的较大值。
        let tol = if (want * 0.015 > 0.5) { want * 0.015 } else { 0.5 }
        // 时长明显不符：判定文件残缺。
        if (produced.duration > 0.0 && (if (produced.duration > want) {
                produced.duration - want
            } else {
                want - produced.duration
            }) > tol) {
            xuDeleteFile(tempPath)
            xuDeleteFile(decLog)
            xuDeleteFile(encLog)
            outcome.error = "导出结果时长异常：" + produced.duration.toString() + "s，应为 " +
                            want.toString() + "s"
            return outcome
        }
        // 关键修复③：原子改名到“不冲突”的目标名（同名自动 _1，绝不覆盖）。
        let target = xuUniquePath(cfg.outputPath)
        // 转宽字符准备调用 MoveFileExW。
        let pw1 = xuWide(tempPath)
        // 目标路径。
        let pw2 = xuWide(target)
        // 带 REPLACE_EXISTING 的原子改名（同目录同磁盘）。
        let moved = unsafe { MoveFileExW(pw1, pw2, XU_MOVEFILE_REPLACE_EXISTING) }
        // 释放宽字符。
        xuFreeWide(pw1)
        // 释放宽字符。
        xuFreeWide(pw2)
        // 改名失败也算失败（临时文件保留，便于排查）。
        if (moved == 0) {
            outcome.error = "临时文件改名失败（可能被占用）：" + tempPath
            xuDeleteFile(decLog)
            xuDeleteFile(encLog)
            return outcome
        }
        // 清理日志。
        xuDeleteFile(decLog)
        xuDeleteFile(encLog)
        // 上报完成。
        progress(frames, frames, "导出完成，共 " + frames.toString() + " 帧")
        // 填结果。
        outcome.ok = true
        outcome.target = target
        outcome.encoder = encoder
        outcome.frames = frames
        return outcome
    }
    // 所有编码器都失败。
    outcome.error = "所有编码器均失败：" + failures.toString()
    outcome
}
