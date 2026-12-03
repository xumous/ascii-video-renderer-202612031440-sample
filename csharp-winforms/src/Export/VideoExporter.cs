// 徐某字符视频导出器（C# 版）——本项目的核心，也是“长视频被截断”bug 的修复点。
// 数据流：ffmpeg 解码进程（缩到 cols×rows、按 fps 重采样、rawvideo RGB24）
//         → 本程序逐帧渲染成字符画 → 写进第二个 ffmpeg 的 stdin 编码 → 临时文件 → 校验 → 原子改名。
// 强制修复（SPEC 第 3 节，逐条对应）：
//   1. 音频用 `-af apad` 无限补静音 + `-shortest`，让“视频流结束”决定输出长度，
//      绝不允许较短的音轨把视频砍断（原版 bug 的根因 1）；
//   2. 先写同目录临时文件，成功后才原子改名；目标同名自动加 _1/_2，绝不覆盖（根因 2）；
//   3. 逐帧计数（long），解码退出码必须为 0，且 实际帧数 ≥ 期望帧数×0.98，否则报“导出中断”并删临时文件；
//   4. 完成后再用 ffprobe 读产物时长，与源时长比对（容差 1.5%），不一致同样判失败并删除；
//   5. 写管道形成背压，捕获 BrokenPipe；异常/取消立刻杀两个子进程并清理；
//   6. 全程流式，不缓存整段视频，长视频内存恒定在一个网格帧的量级。
// 用到的知识：管道背压（写入阻塞等编码器消费）、进程 stderr 必须异步读（否则缓冲区满会死锁）、
// File.Move 同卷改名是原子操作、ffprobe 时长校验。

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using XuMouAscii.Engine;
using XuMouAscii.Media;

namespace XuMouAscii.Export
{
    /// <summary>导出参数，字段与原版 AsciiExportConfig / Python ExportConfig 一一对应。</summary>
    public sealed class ExportConfig
    {
        // 输入视频绝对路径。
        public string InputPath { get; set; } = string.Empty;
        // 输出文件路径（存在时自动加序号，不会覆盖）。
        public string OutputPath { get; set; } = string.Empty;
        // 字符列数（10~800）。
        public int Columns { get; set; } = 300;
        // 字符画帧率（1~60）。
        public int Fps { get; set; } = 24;
        // 编码器偏好：auto / cpu / nvenc / qsv / amf。
        public string EncoderPreference { get; set; } = "auto";
        // 是否 HEVC（H.265）；否则 H.264。
        public bool Hevc { get; set; }
        // 质量档 0=高 1=中 2=低。
        public int Quality { get; set; } = 1;
        // 是否填充字符格背景色。
        public bool FillBackground { get; set; } = true;
        // 是否封装为 MKV（否则 MP4）。
        public bool Matroska { get; set; }
        // 是否保留音频。
        public bool IncludeAudio { get; set; } = true;

        /// <summary>按封装格式给出扩展名。</summary>
        public string Extension => Matroska ? "mkv" : "mp4";
    }

    /// <summary>导出成功后的结果。</summary>
    public sealed class ExportResult
    {
        // 实际使用的编码器（可能已从 GPU 回退到 CPU）。
        public string Encoder { get; set; } = string.Empty;
        // 写入的总帧数。
        public long Frames { get; set; }
        // 最终文件名（可能带 _1 后缀）。
        public string TargetPath { get; set; } = string.Empty;
    }

    /// <summary>用户取消导出（界面提示“已取消”，不算失败）。</summary>
    public sealed class ExportCancelledException : Exception
    {
        public ExportCancelledException() : base("导出已取消") { }
    }

    /// <summary>导出失败（含长视频截断校验失败）。</summary>
    public sealed class ExportFailedException : Exception
    {
        public ExportFailedException(string message) : base(message) { }
    }

    /// <summary>字符视频导出器（静态类，无状态；所有状态都在单次 Export 调用内部）。</summary>
    public static class VideoExporter
    {
        /// <summary>
        /// 目标文件已存在时自动追加 _1/_2…；绝不覆盖已有文件（修复“再次同名导出把上一次覆盖”的问题）。
        /// </summary>
        public static string UniquePath(string path)
        {
            // 不存在直接可用。
            if (!File.Exists(path)) return path;
            // 拆出主名与扩展名。
            string dir = Path.GetDirectoryName(Path.GetFullPath(path)) ?? ".";
            string name = Path.GetFileNameWithoutExtension(path);
            string ext = Path.GetExtension(path);
            // 最多尝试 9999 个序号。
            for (int i = 1; i < 10000; i++)
            {
                string cand = Path.Combine(dir, $"{name}_{i}{ext}");
                if (!File.Exists(cand)) return cand;                   // 找到空位
            }
            // 极端情况用时间戳兜底，保证不覆盖。
            return Path.Combine(dir, $"{name}_{DateTime.Now:yyyyMMddHHmmssfff}{ext}");
        }

        /// <summary>
        /// 导出字符视频。progress(已写帧数, 期望帧数, 提示文字) 会被高频调用（约每 0.4 秒）。
        /// 成功返回结果；取消抛 ExportCancelledException；失败抛 ExportFailedException。
        /// </summary>
        public static ExportResult Export(ExportConfig cfg, Action<long, long, string>? progress,
                                          CancellationToken cancel)
        {
            // —— 第一步：参数与前置条件校验 ——
            if (string.IsNullOrWhiteSpace(cfg.InputPath) || !File.Exists(cfg.InputPath))
            {
                throw new ExportFailedException("输入视频不存在：" + cfg.InputPath);
            }
            if (string.IsNullOrWhiteSpace(cfg.OutputPath))
            {
                throw new ExportFailedException("输出文件路径为空");
            }
            // 输出不能就是输入本身（否则后面的临时文件改名会把源视频搞坏）。
            if (string.Equals(Path.GetFullPath(cfg.InputPath), Path.GetFullPath(cfg.OutputPath),
                              StringComparison.OrdinalIgnoreCase))
            {
                throw new ExportFailedException("输出文件不能与原视频相同");
            }
            // 定位 ffmpeg。
            string ffmpeg = FfmpegTools.FindFfmpeg();
            if (ffmpeg.Length == 0)
            {
                throw new ExportFailedException("未找到 ffmpeg，无法导出视频");
            }
            // 读源信息（分辨率决定行数，时长决定期望帧数）。
            MediaInfo info = MediaProbe.Probe(cfg.InputPath);
            if (!info.Ok)
            {
                throw new ExportFailedException("无法读取视频信息：" + info.Error);
            }
            // 列数钳制到 10~800，行数按源宽高比换算，保证画面不变形。
            int columns = XuMouAsciiEngine.ClampColumns(cfg.Columns);
            int rows = XuMouAsciiEngine.Shared.RowCount(info.Width, info.Height, columns);
            if (rows <= 0) throw new ExportFailedException("源视频分辨率非法，无法计算字符行数");
            // 输出尺寸：列×4 宽、行×8 高。
            int width = columns * XuMouAsciiEngine.CellW;
            int height = rows * XuMouAsciiEngine.CellH;
            // 帧率钳制到 1~60。
            int fps = cfg.Fps < 1 ? 1 : (cfg.Fps > 60 ? 60 : cfg.Fps);
            // 期望帧数（64 位）：时长未知时为 0，此时跳过比例校验（无法判断是否截断）。
            long expected = info.Duration > 0 ? (long)Math.Round(info.Duration * fps) : 0;
            // 每帧网格字节数。
            int gridBytes = columns * rows * 3;
            // 只有源真的有音轨且用户勾选时才保留音频。
            bool withAudio = cfg.IncludeAudio && info.HasAudio;
            // 输出目录必须存在（不自动创建，避免用户写错路径时文件悄悄落到奇怪位置）。
            string outAbs = Path.GetFullPath(cfg.OutputPath);
            string outDir = Path.GetDirectoryName(outAbs) ?? ".";
            if (!Directory.Exists(outDir))
            {
                throw new ExportFailedException("输出目录不存在：" + outDir);
            }
            // 临时文件与目标同目录：同一磁盘卷才能用 File.Move 做原子改名。
            // 名字形如 “.原文件名-ascii-1a2b3c4d.mp4”，前缀点号让它在资源管理器里不显眼。
            string tempName = "." + Path.GetFileNameWithoutExtension(outAbs) + "-ascii-"
                              + Guid.NewGuid().ToString("N").Substring(0, 8) + "." + cfg.Extension;
            string tempPath = Path.Combine(outDir, tempName);
            // 编码器候选：自动模式先试 GPU，失败回退 CPU。
            List<string> candidates = MediaProbe.EncoderCandidates(cfg.EncoderPreference, cfg.Hevc);
            // 收集每个编码器的失败原因，全部失败时一次性展示。
            var failures = new List<string>();

            try
            {
                // —— 第二步：逐个编码器尝试 ——
                foreach (string encoder in candidates)
                {
                    // 每次尝试前检查取消（用户可能刚点了取消）。
                    if (cancel.IsCancellationRequested) throw new ExportCancelledException();
                    // 报告“正在检测编码器”，让用户知道自动回退是正常的。
                    progress?.Invoke(0, Math.Max(1, expected), $"正在检测编码器 {encoder}（GPU 不可用会自动回退 CPU）");
                    // 实测编码器：真编 1 帧黑画面，失败就换下一个。
                    if (!MediaProbe.ProbeEncoder(ffmpeg, encoder, width, height))
                    {
                        failures.Add(encoder + " 不可用");             // 记录原因
                        continue;                                      // 换下一个候选
                    }
                    // 走到这里说明这个编码器真的能用，开始正式导出。
                    try
                    {
                        ExportResult r = RunOneEncoder(ffmpeg, cfg, encoder, info, expected,
                                                      columns, rows, width, height, fps,
                                                      gridBytes, withAudio, tempPath, progress, cancel);
                        return r;                                      // 成功直接返回
                    }
                    catch (ExportCancelledException)
                    {
                        throw;                                         // 取消不再尝试其它编码器
                    }
                    catch (ExportFailedException e)
                    {
                        // “导出中断 / 时长异常”是内容问题，换编码器也没用，直接抛给用户。
                        if (e.Message.Contains("导出中断") || e.Message.Contains("时长异常"))
                        {
                            throw;
                        }
                        failures.Add(encoder + " 失败：" + e.Message);   // 其它原因：记录后换下一个
                    }
                }
                // 所有编码器都失败。
                throw new ExportFailedException("所有编码器均失败：\n" + string.Join("\n", failures));
            }
            finally
            {
                // 无论成功/失败/取消，临时文件都必须清掉（成功时它已被改名，这里等于没文件）。
                try
                {
                    if (File.Exists(tempPath)) File.Delete(tempPath);
                }
                catch (Exception)
                {
                    // 删不掉（被占用）也不影响结果上报。
                }
            }
        }

        /// <summary>用指定编码器跑一次完整的“解码→渲染→编码”流水线。</summary>
        private static ExportResult RunOneEncoder(string ffmpeg, ExportConfig cfg, string encoder,
                                                  MediaInfo info, long expected, int columns, int rows,
                                                  int width, int height, int fps, int gridBytes,
                                                  bool withAudio, string tempPath,
                                                  Action<long, long, string>? progress,
                                                  CancellationToken cancel)
        {
            // 解码参数：源 → cols×rows 网格，按 fps 重采样，输出 RGB24 原始帧。
            var decArgs = new List<string>(MediaProbe.BaseFlags)
            {
                "-v", "error",                                          // 只要错误日志（长视频日志量极小）
                "-nostats",                                             // 不打印进度统计
                "-i", Path.GetFullPath(cfg.InputPath),                  // 输入视频
                "-map", "0:v:0",                                        // 只取第一条视频流
                "-an",                                                  // 解码端不需要音频
                "-vf", $"scale={columns}:{rows}:flags=lanczos,fps={fps}", // 缩放到字符网格（Lanczos 高质量）
                "-f", "rawvideo",                                       // 原始帧
                "-pix_fmt", "rgb24",                                    // 三通道 8 位
                "pipe:1",                                               // 写 stdout 交给本程序
            };
            // 编码参数：stdin 收原始帧，另一个输入取原视频音频。
            var encArgs = new List<string>
            {
                "-hide_banner",                                         // 不打印版本信息
                "-v", "error",                                          // 只报错
                "-y",                                                   // 覆盖“临时文件”（临时名唯一，不会覆盖用户文件）
                "-f", "rawvideo",                                       // stdin 是原始帧
                "-pix_fmt", "rgb24",                                    // 三通道
                "-s", $"{width}x{height}",                              // 字符画位图尺寸
                "-r", fps.ToString(),                                    // 输入帧率
                "-i", "pipe:0",                                         // 从 stdin 读
            };
            if (withAudio)
            {
                // 关键修复 1：apad 无限补静音 + shortest，输出长度由视频流决定，绝不被短音轨截断。
                encArgs.AddRange(new[]
                {
                    "-i", Path.GetFullPath(cfg.InputPath),              // 第二路输入：原视频（要它的音轨）
                    "-map", "0:v:0",                                    // 视频来自字符画管道
                    "-map", "1:a:0?",                                   // 音频来自原视频（? 表示没有也不报错）
                    "-c:a", "aac",                                      // AAC 兼容性最好
                    "-b:a", "192k",                                     // 192kbps 足够
                    "-af", "apad",                                      // 音频无限补静音
                    "-shortest",                                        // 由视频结束收尾
                });
            }
            else
            {
                // 不保留音频：只映射视频，避免封面图之类的附加流混进来。
                encArgs.AddRange(new[] { "-map", "0:v:0" });
            }
            // 视频编码器与质量参数。
            encArgs.Add("-c:v");
            encArgs.Add(encoder);
            encArgs.AddRange(MediaProbe.QualityArgs(encoder, cfg.Quality));
            // 统一 4:2:0 8 位，兼容性最好（H.264/H.265 硬解都支持）。
            encArgs.AddRange(new[] { "-pix_fmt", "yuv420p" });
            if (cfg.Hevc && !cfg.Matroska)
            {
                // MP4 里的 HEVC 打 hvc1 标签，QuickTime/Safari 才能识别。
                encArgs.AddRange(new[] { "-tag:v", "hvc1" });
            }
            if (!cfg.Matroska)
            {
                // faststart：把 moov 索引移到文件头，网页/播放器可以边下边播。
                encArgs.AddRange(new[] { "-movflags", "+faststart" });
            }
            // 输出容器与临时文件路径。
            encArgs.AddRange(new[] { "-f", cfg.Matroska ? "matroska" : "mp4", tempPath });

            Process? decoder = null;                                   // 解码进程
            Process? encoderProc = null;                               // 编码进程
            Task<string>? decErrTask = null;                           // 解码 stderr 异步读取任务
            Task<string>? encErrTask = null;                           // 编码 stderr 异步读取任务
            long frames = 0;                                           // 已写帧数（64 位，长视频不溢出）
            try
            {
                progress?.Invoke(0, Math.Max(1, expected), $"使用 {encoder} 导出");
                // 启动解码进程。
                decoder = Process.Start(FfmpegTools.CreateStartInfo(ffmpeg, decArgs))
                          ?? throw new ExportFailedException("无法启动解码进程");
                // 启动编码进程。
                encoderProc = Process.Start(FfmpegTools.CreateStartInfo(ffmpeg, encArgs))
                              ?? throw new ExportFailedException("无法启动编码进程");
                // stderr 必须异步读走：管道缓冲区只有 4KB，没人读就会把 ffmpeg 卡死（经典死锁）。
                decErrTask = decoder.StandardError.ReadToEndAsync();
                encErrTask = encoderProc.StandardError.ReadToEndAsync();
                // 取流句柄。
                Stream decOut = decoder.StandardOutput.BaseStream;      // 原始帧来源
                Stream encIn = encoderProc.StandardInput.BaseStream;    // 字符画写入口
                var frame = new byte[gridBytes];                        // 复用读缓冲（长视频不反复分配）
                double lastReport = 0;                                  // 上次报进度的时间戳
                Stopwatch sw = Stopwatch.StartNew();                    // 计时器
                while (true)
                {
                    // 用户取消：立刻抛异常，由外层清理。
                    if (cancel.IsCancellationRequested) throw new ExportCancelledException();
                    // 读满一帧网格；读不满说明解码器 EOF（正常结束）或被中断。
                    if (!ReadExact(decOut, frame, gridBytes)) break;
                    // 编码器提前退出（参数错误/磁盘满）必须立刻发现，否则会一直往死管道写。
                    if (encoderProc.HasExited)
                    {
                        throw new ExportFailedException("编码器提前退出：" + TailOf(encErrTask));
                    }
                    // 渲染这一帧（ffmpeg 已缩好网格，直接格子渲染，不再做缩放）。
                    // 之所以拿 RGB 字节而不是 Bitmap：编码器要的就是 RGB24，省掉位图往返更省 CPU。
                    byte[]? art = XuMouAsciiEngine.Shared.RenderGridRgb(frame, columns, rows, cfg.FillBackground);
                    // 渲染失败（理论上不会发生，参数已校验）按失败处理，避免写出坏帧。
                    // 注意：一帧字符画的字节数是“位图尺寸” width*height*3，而不是网格的 cols*rows*3。
                    if (art == null || art.Length != width * height * 3)
                    {
                        throw new ExportFailedException("字符画渲染失败（输出尺寸不匹配）");
                    }
                    try
                    {
                        // 阻塞写入 = 背压：管道满时自动等待编码器消费，不会无限吃内存。
                        encIn.Write(art, 0, art.Length);
                        // 每 8 帧 flush 一次，减少系统调用又不至于让编码器饿死。
                        if ((frames & 7) == 0) encIn.Flush();
                    }
                    catch (IOException)
                    {
                        // 编码器被杀/崩溃时写管道会抛 IO 异常（BrokenPipe 的托管表现）。
                        throw new ExportFailedException("写入编码器失败：" + TailOf(encErrTask));
                    }
                    frames++;                                           // 帧计数
                    // 每 0.4 秒报一次进度，避免 UI 消息队列被刷爆。
                    double now = sw.Elapsed.TotalSeconds;
                    if (now - lastReport > 0.4)
                    {
                        lastReport = now;
                        progress?.Invoke(frames, Math.Max(1, expected),
                                         $"正在渲染第 {frames} / {(expected > 0 ? expected.ToString() : "?")} 帧");
                    }
                }
                // —— 校验 1：解码器必须正常退出（提前 EOF 会体现在退出码或帧数上）——
                if (!decoder.WaitForExit(120000))
                {
                    throw new ExportFailedException("解码进程无响应（120 秒未退出）");
                }
                if (decoder.ExitCode != 0)
                {
                    throw new ExportFailedException("视频解码失败：" + TailOf(decErrTask));
                }
                // —— 校验 2：帧数必须接近期望值（长视频截断的核心防线）——
                if (expected > 0 && frames < expected * 0.98)
                {
                    throw new ExportFailedException(
                        $"导出中断：只得到 {frames} 帧，期望约 {expected} 帧（视频未导出完整）");
                }
                if (frames <= 0)
                {
                    throw new ExportFailedException("解码器没有输出任何视频帧");
                }
                // 关闭编码器 stdin，通知它“没有更多帧了”，让它冲洗缓冲并写索引。
                try { encIn.Flush(); encIn.Close(); } catch (Exception) { }
                // 等编码器收尾（长视频最后一次 flush 可能较慢，给 30 分钟）。
                if (!encoderProc.WaitForExit(1800000))
                {
                    throw new ExportFailedException("编码进程超时未完成");
                }
                if (encoderProc.ExitCode != 0)
                {
                    throw new ExportFailedException("视频编码失败：" + TailOf(encErrTask));
                }
                // —— 校验 3：文件必须真的写出来了且不是空壳 ——
                if (!File.Exists(tempPath) || new FileInfo(tempPath).Length < 1024)
                {
                    throw new ExportFailedException("编码器没有生成有效的输出文件");
                }
                // —— 校验 4：再读一次产物时长，与源时长比对（容差 1.5%，至少 0.5 秒）——
                MediaInfo produced = MediaProbe.Probe(tempPath);
                double want = frames / (double)fps;                     // 按写入帧数算的应有长度
                if (produced.Duration > 0)
                {
                    double tol = Math.Max(0.5, want * 0.015);           // 容差
                    if (Math.Abs(produced.Duration - want) > tol)
                    {
                        throw new ExportFailedException(
                            $"导出结果时长异常：{produced.Duration:0.00}s，应为 {want:0.00}s");
                    }
                }
                if (info.Duration > 0 && produced.Duration > 0)
                {
                    // 与源视频时长比对：源 60 分钟只导出 20 分钟这类问题一定会被抓到。
                    double tol = Math.Max(0.75, info.Duration * 0.015);
                    if (Math.Abs(produced.Duration - info.Duration) > tol)
                    {
                        throw new ExportFailedException(
                            $"导出结果与源视频时长不一致：产物 {produced.Duration:0.00}s，源 {info.Duration:0.00}s");
                    }
                }
                // —— 校验 5：原子改名到目标名；同名自动加序号，绝不覆盖 ——
                string target = UniquePath(Path.GetFullPath(cfg.OutputPath));
                File.Move(tempPath, target);                            // 同卷改名是原子操作
                // 报 100% 完成。
                progress?.Invoke(frames, Math.Max(1, frames), $"导出完成，共 {frames} 帧");
                return new ExportResult { Encoder = encoder, Frames = frames, TargetPath = target };
            }
            catch (ExportCancelledException)
            {
                // 取消：杀两个子进程（临时文件由外层 finally 删除）。
                FfmpegTools.Kill(decoder);
                FfmpegTools.Kill(encoderProc);
                throw;
            }
            catch (ExportFailedException)
            {
                // 失败：杀进程并删除残缺临时文件，绝不把半成品留在磁盘上。
                FfmpegTools.Kill(decoder);
                FfmpegTools.Kill(encoderProc);
                TryDelete(tempPath);
                throw;
            }
            finally
            {
                // 无论如何都回收进程，避免 ffmpeg 残留占 CPU。
                FfmpegTools.Kill(encoderProc);
                FfmpegTools.Kill(decoder);
            }
        }

        /// <summary>从流里精确读取 count 字节；EOF 返回 false（说明解码器结束了）。</summary>
        private static bool ReadExact(Stream stream, byte[] buf, int count)
        {
            int off = 0;                                                // 已读字节
            while (off < count)
            {
                int n;                                                  // 本次读到的字节数
                try
                {
                    n = stream.Read(buf, off, count - off);             // 阻塞读
                }
                catch (IOException)
                {
                    return false;                                       // 进程被杀导致管道断开
                }
                if (n <= 0) return false;                              // EOF
                off += n;                                              // 累加
            }
            return true;                                                // 读满一帧
        }

        /// <summary>读异步 stderr 任务的末尾内容，作为错误详情。</summary>
        private static string TailOf(Task<string>? task, int limit = 600)
        {
            try
            {
                // 任务已完成才能取结果（未完成时给个通用描述）。
                if (task == null || !task.IsCompleted) return "无详细信息";
                string text = task.GetAwaiter().GetResult().Trim();     // 取全部
                if (text.Length == 0) return "无详细信息";               // 空
                // 只取末尾 limit 个字符。
                return text.Length <= limit ? text : text.Substring(text.Length - limit);
            }
            catch (Exception)
            {
                return "无详细信息";                                     // 读取失败也不影响主错误
            }
        }

        /// <summary>删除文件，任何异常都吞掉（清理失败不应掩盖真正的错误）。</summary>
        private static void TryDelete(string path)
        {
            try
            {
                if (File.Exists(path)) File.Delete(path);               // 存在才删
            }
            catch (Exception)
            {
                // 文件被占用时删不掉，留给用户手动清理。
            }
        }
    }
}
