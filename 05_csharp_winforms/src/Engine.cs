// 徐某 ASCII 视频工坊 · C# 核心引擎
// 负责：FFmpeg 定位与内置释放、媒体探测、字符画渲染、文本导出、健壮的字符视频导出。
// 与 Python / Node / Java / C 版本共用同一套 48 级字符梯度与 4x8 字符格算法。
using System; // 基础类型
using System.Collections.Generic; // 集合
using System.Diagnostics; // Process
using System.Drawing; // Bitmap
using System.Drawing.Imaging; // PixelFormat
using System.Globalization; // 数字解析
using System.IO; // 文件与流
using System.IO.Compression; // GZip 解压内置 FFmpeg
using System.Linq; // 便捷查询
using System.Reflection; // 读取嵌入资源
using System.Runtime.InteropServices; // Marshal 拷贝像素
using System.Text; // 编码
using System.Text.Json; // 解析 ffprobe JSON
using System.Text.RegularExpressions; // 解析 ffmpeg 文本
using System.Threading; // 取消标志

namespace XyxAscii // 命名空间（徐某）
{
    /// <summary>视频元信息。</summary>
    public sealed class MediaInfo // 元信息
    {
        public int Width; // 显示宽（已修正旋转）
        public int Height; // 显示高
        public double Duration; // 时长（秒）
        public bool HasAudio; // 是否含音频
        public string Error = ""; // 失败原因
    }

    /// <summary>导出参数。</summary>
    public sealed class ExportConfig // 配置
    {
        public string Input = ""; // 源视频
        public string Output = ""; // 目标视频
        public string Ffmpeg = ""; // ffmpeg 路径
        public int Columns = 300; // 列数
        public int Fps = 24; // 帧率
        public string Encoder = "auto"; // auto/nvenc/qsv/amf/cpu
        public bool Hevc; // 是否 HEVC
        public int Quality = 1; // 0 高 / 1 标准 / 2 小体积
        public bool Fill = true; // 是否填充背景
        public bool Mkv; // 是否 MKV
        public bool Audio = true; // 是否保留音频
    }

    /// <summary>徐某 ASCII 引擎：所有版本共享同一套算法。</summary>
    public static class XuEngine // 核心类
    {
        public const int CellW = 4; // 字符格宽
        public const int CellH = 8; // 字符格高
        public const int MinCols = 10, MaxCols = 800; // 列数范围
        public const int MinFps = 1, MaxFps = 60; // 帧率范围

        /// <summary>exe 所在目录。</summary>
        public static string AppDir // 程序目录
        {
            get { return Path.GetDirectoryName(Process.GetCurrentProcess().MainModule.FileName) ?? AppContext.BaseDirectory; } // 取进程路径
        }

        /// <summary>内置工具释放目录（exe 同级、固定名字）。</summary>
        public static string RuntimeDir // 运行时目录
        {
            get
            {
                string d = Path.Combine(AppDir, "XyxAscii_csharp_runtime"); // 唯一名字
                Directory.CreateDirectory(d); // 不存在就建
                return d; // 返回
            }
        }

        /// <summary>把内嵌的 ffmpeg/ffplay 解压到运行时目录（只做一次）。</summary>
        public static void EnsureBundledTools() // 自举
        {
            foreach (string name in new[] { "ffmpeg", "ffplay" }) // 两个工具
            {
                string target = Path.Combine(RuntimeDir, name + ".exe"); // 目标
                if (File.Exists(target) && new FileInfo(target).Length > 1024 * 1024) continue; // 已存在就跳过
                try // 解压可能失败
                {
                    Assembly asm = Assembly.GetExecutingAssembly(); // 当前程序集
                    using (Stream s = asm.GetManifestResourceStream(name + ".gz")) // 读嵌入资源
                    {
                        if (s == null) continue; // 没有内置则跳过（退化为系统 ffmpeg）
                        using (var gz = new GZipStream(s, CompressionMode.Decompress)) // 解压流
                        using (var fs = new FileStream(target, FileMode.Create, FileAccess.Write, FileShare.None)) // 输出文件
                        {
                            gz.CopyTo(fs); // 拷贝
                        }
                    }
                }
                catch { /* 释放失败不阻塞，后面还能用系统 ffmpeg */ }
            }
        }

        /// <summary>定位 ffmpeg：环境变量 → 内置目录 → exe 目录 → 常见目录 → PATH。</summary>
        public static string FindFfmpeg() // 查找
        {
            string env = (Environment.GetEnvironmentVariable("XYX_FFMPEG") ?? "").Trim().Trim('"'); // 环境变量
            if (File.Exists(env)) return env; // 有效
            EnsureBundledTools(); // 尝试释放内置
            var cands = new List<string> // 候选
            {
                Path.Combine(RuntimeDir, "ffmpeg.exe"), // 内置
                Path.Combine(AppDir, "ffmpeg.exe"), // 同级
                Path.Combine(AppDir, "ffmpeg", "bin", "ffmpeg.exe"), // 绿色包
                @"C:\ffmpeg\bin\ffmpeg.exe", // 常见安装
            };
            foreach (string c in cands) if (File.Exists(c)) return c; // 命中
            string pathVar = Environment.GetEnvironmentVariable("PATH") ?? ""; // PATH
            foreach (string dir in pathVar.Split(Path.PathSeparator)) // 遍历
            {
                try { string p = Path.Combine(dir.Trim(), "ffmpeg.exe"); if (File.Exists(p)) return p; } catch { } // 命中
            }
            return ""; // 未找到
        }

        /// <summary>查找 ffprobe（可选工具）。</summary>
        public static string FindFfprobe() // 查找
        {
            string ff = FindFfmpeg(); // 先有 ffmpeg
            if (ff.Length > 0) { string sib = Path.Combine(Path.GetDirectoryName(ff) ?? "", "ffprobe.exe"); if (File.Exists(sib)) return sib; } // 同目录
            string pathVar = Environment.GetEnvironmentVariable("PATH") ?? ""; // PATH
            foreach (string dir in pathVar.Split(Path.PathSeparator)) // 遍历
            {
                try { string p = Path.Combine(dir.Trim(), "ffprobe.exe"); if (File.Exists(p)) return p; } catch { } // 命中
            }
            return ""; // 没有
        }

        /// <summary>查找 ffplay（音频播放）。</summary>
        public static string FindFfplay() // 查找
        {
            EnsureBundledTools(); // 释放内置
            string p = Path.Combine(RuntimeDir, "ffplay.exe"); // 内置
            if (File.Exists(p)) return p; // 命中
            string ff = FindFfmpeg(); // 同目录
            if (ff.Length > 0) { string sib = Path.Combine(Path.GetDirectoryName(ff) ?? "", "ffplay.exe"); if (File.Exists(sib)) return sib; }
            return ""; // 没有
        }

        /// <summary>启动进程并收集输出（探测专用）。</summary>
        static (int code, string stdout, string stderr) Run(string exe, IEnumerable<string> args, int timeoutMs) // 运行
        {
            var psi = new ProcessStartInfo(exe) // 启动信息
            {
                UseShellExecute = false, // 不用 shell
                CreateNoWindow = true, // 不弹窗
                RedirectStandardOutput = true, // 收 stdout
                RedirectStandardError = true, // 收 stderr
                StandardOutputEncoding = Encoding.UTF8, // 编码
                StandardErrorEncoding = Encoding.UTF8, // 编码
            };
            foreach (string a in args) psi.ArgumentList.Add(a); // 逐个参数（避免转义问题）
            try // 启动可能失败
            {
                using (Process p = Process.Start(psi)) // 启动
                {
                    string o = p.StandardOutput.ReadToEnd(); // 读输出
                    string e = p.StandardError.ReadToEnd(); // 读错误
                    if (!p.WaitForExit(timeoutMs)) { try { p.Kill(true); } catch { } } // 超时强杀
                    return (p.HasExited ? p.ExitCode : -1, o, e); // 返回
                }
            }
            catch (Exception ex) { return (-1, "", ex.Message); } // 失败
        }

        /// <summary>读取媒体信息：ffprobe 优先，缺失时解析 ffmpeg -i。</summary>
        public static MediaInfo Probe(string file) // 探测
        {
            var info = new MediaInfo(); // 结果
            string ffprobe = FindFfprobe(); // ffprobe
            string ffmpeg = FindFfmpeg(); // ffmpeg
            if (ffprobe.Length > 0) // 有 ffprobe
            {
                var r = Run(ffprobe, new[] { "-v", "error", "-show_entries",
                    "stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration",
                    "-of", "json", file }, 25000); // 调用
                if (r.code == 0) // 成功
                {
                    try // 解析可能失败
                    {
                        using (JsonDocument doc = JsonDocument.Parse(r.stdout)) // JSON
                        {
                            int rot = 0; // 旋转角
                            if (doc.RootElement.TryGetProperty("streams", out JsonElement streams)) // 流数组
                            {
                                foreach (JsonElement s in streams.EnumerateArray()) // 遍历
                                {
                                    string type = s.TryGetProperty("codec_type", out JsonElement t) ? t.GetString() : ""; // 类型
                                    if (type == "audio") info.HasAudio = true; // 音频
                                    else if (type == "video" && info.Width == 0) // 第一条视频
                                    {
                                        info.Width = s.TryGetProperty("width", out JsonElement w) ? w.GetInt32() : 0; // 宽
                                        info.Height = s.TryGetProperty("height", out JsonElement h) ? h.GetInt32() : 0; // 高
                                        if (s.TryGetProperty("duration", out JsonElement d) && double.TryParse(d.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out double dd)) info.Duration = dd; // 流时长
                                        if (s.TryGetProperty("tags", out JsonElement tags) && tags.TryGetProperty("rotate", out JsonElement rt) && int.TryParse(rt.GetString(), out int rr)) rot = rr; // 老式旋转
                                        if (s.TryGetProperty("side_data_list", out JsonElement sd)) // 新式旋转
                                            foreach (JsonElement one in sd.EnumerateArray()) if (one.TryGetProperty("rotation", out JsonElement rv)) rot = (int)Math.Round(rv.GetDouble()); // 记录
                                    }
                                }
                            }
                            if (doc.RootElement.TryGetProperty("format", out JsonElement fmt) && fmt.TryGetProperty("duration", out JsonElement fd) && double.TryParse(fd.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out double fdd)) info.Duration = fdd; // 容器时长
                            if (info.Width > 0 && Math.Abs(rot) % 180 != 0) { int tmp = info.Width; info.Width = info.Height; info.Height = tmp; } // 90/270 交换
                            if (info.Width > 0) return info; // 成功
                        }
                    }
                    catch { /* 继续用 ffmpeg */ }
                }
            }
            if (ffmpeg.Length == 0) { info.Error = "未找到 ffmpeg / ffprobe"; return info; } // 无工具
            var rr2 = Run(ffmpeg, new[] { "-hide_banner", "-nostdin", "-i", file }, 25000); // 只读探测
            string text = rr2.stderr + rr2.stdout; // 信息在 stderr
            Match dm = Regex.Match(text, @"Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)"); // 时长
            if (dm.Success) info.Duration = int.Parse(dm.Groups[1].Value) * 3600 + int.Parse(dm.Groups[2].Value) * 60 + double.Parse(dm.Groups[3].Value.Replace(',', '.'), CultureInfo.InvariantCulture); // 秒
            info.HasAudio = text.Contains("Audio:"); // 音频
            foreach (string line in text.Split('\n')) // 找视频流
            {
                if (line.Contains("Video:") && !line.Contains("attached pic")) // 跳过封面
                {
                    Match sm = Regex.Match(line, @"(\d{2,5})x(\d{2,5})(?=[\s,\[(]|$)"); // 分辨率
                    if (sm.Success) { info.Width = int.Parse(sm.Groups[1].Value); info.Height = int.Parse(sm.Groups[2].Value); break; } // 记录
                }
            }
            Match rm = Regex.Match(text, @"rotation\s+of\s+(-?\d+(?:\.\d+)?)\s+degrees"); // 旋转
            if (rm.Success && (int)Math.Round(double.Parse(rm.Groups[1].Value, CultureInfo.InvariantCulture)) % 180 != 0) { int tmp = info.Width; info.Width = info.Height; info.Height = tmp; } // 交换
            if (info.Width <= 0) info.Error = "文件中没有可用的视频流"; // 失败
            return info; // 返回
        }

        /// <summary>按原视频宽高比计算字符行数。</summary>
        public static int CellRows(int srcW, int srcH, int cols) // 行数
        {
            srcW = Math.Max(1, srcW); srcH = Math.Max(1, srcH); // 防零
            cols = Math.Max(MinCols, Math.Min(MaxCols, cols)); // 夹紧
            return Math.Max(1, (int)Math.Round(cols * (double)srcH * CellW / (srcW * (double)CellH))); // 公式
        }

        /// <summary>保持色相缩放到目标亮度。</summary>
        static void ScaleColor(int r, int g, int b, double targetY, out int or, out int og, out int ob) // 颜色缩放
        {
            double y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0; // 亮度
            if (y < 1e-6) { or = og = ob = 0; return; } // 纯黑
            double s = targetY / y; // 系数
            double rr = r * s, gg = g * s, bb = b * s; // 缩放
            double peak = Math.Max(rr, Math.Max(gg, bb)); // 峰值
            if (peak > 255) { double k = 255.0 / peak; rr *= k; gg *= k; bb *= k; } // 压回
            or = Math.Max(0, Math.Min(255, (int)Math.Round(rr))); // 取整
            og = Math.Max(0, Math.Min(255, (int)Math.Round(gg))); // 取整
            ob = Math.Max(0, Math.Min(255, (int)Math.Round(bb))); // 取整
        }

        /// <summary>把 rows×cols 的 RGB 网格渲染成 (rows*8)×(cols*4) 位图。</summary>
        public static Bitmap Render(byte[] rgb, int cols, int rows, bool fill) // 渲染
        {
            int W = cols * CellW, H = rows * CellH; // 输出尺寸
            var bmp = new Bitmap(W, H, PixelFormat.Format32bppRgb); // 32 位位图
            var data = bmp.LockBits(new Rectangle(0, 0, W, H), ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb); // 锁定
            int[] px = new int[W * H]; // 像素缓冲（0x00RRGGBB）
            for (int cy = 0; cy < rows; cy++) // 逐字符行
            {
                for (int cx = 0; cx < cols; cx++) // 逐字符列
                {
                    int si = (cy * cols + cx) * 3; // 源下标
                    int r = rgb[si], g = rgb[si + 1], b = rgb[si + 2]; // 源颜色
                    double y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0; // 亮度
                    int lum = Math.Max(0, Math.Min(255, (int)Math.Round(y * 255))); // 量化
                    int gi = XuFont.Lut[lum]; // 梯度下标
                    double cov = XuFont.Cover[gi]; // 覆盖率
                    double fgY = Math.Min(1.0, y + 0.26); // 前景亮度
                    ScaleColor(r, g, b, fgY, out int fr, out int fg, out int fb); // 前景色
                    int br = 0, bg = 0, bb = 0; // 背景
                    if (fill) // 需要填充
                    {
                        double bgY = (y - cov * fgY) / Math.Max(1e-6, 1.0 - cov); // 反推
                        bgY = Math.Max(0.0, Math.Min(1.0, bgY)); // 夹紧
                        ScaleColor(r, g, b, bgY, out br, out bg, out bb); // 背景色
                    }
                    int baseIdx = gi * 32; // 字形起点
                    for (int py = 0; py < CellH; py++) // 格内行
                    {
                        int rowOff = (cy * CellH + py) * W + cx * CellW; // 目标行
                        for (int pxi = 0; pxi < CellW; pxi++) // 格内列
                        {
                            double a = XuFont.Glyphs[baseIdx + py * CellW + pxi] / 255.0; // 透明度
                            int orr = (int)Math.Round(br + (fr - br) * a); // R
                            int ogg = (int)Math.Round(bg + (fg - bg) * a); // G
                            int obb = (int)Math.Round(bb + (fb - bb) * a); // B
                            px[rowOff + pxi] = (orr << 16) | (ogg << 8) | obb; // 合成
                        }
                    }
                }
            }
            Marshal.Copy(px, 0, data.Scan0, px.Length); // 拷入位图
            bmp.UnlockBits(data); // 解锁
            return bmp; // 返回
        }

        /// <summary>把网格转成纯文本字符画。</summary>
        public static string TextArt(byte[] rgb, int cols, int rows) // 文本
        {
            var sb = new StringBuilder((cols + 1) * rows); // 预估容量
            for (int y = 0; y < rows; y++) // 逐行
            {
                for (int x = 0; x < cols; x++) // 逐列
                {
                    int i = (y * cols + x) * 3; // 下标
                    int lum = Math.Max(0, Math.Min(255, (int)Math.Round(0.2126 * rgb[i] + 0.7152 * rgb[i + 1] + 0.0722 * rgb[i + 2]))); // 亮度
                    sb.Append(XuFont.Ramp[XuFont.Lut[lum]]); // 字符
                }
                sb.Append('\n'); // 换行
            }
            return sb.ToString(); // 返回
        }

        /// <summary>解码一帧并缩放到网格（静态图片/截图）。</summary>
        public static byte[] DecodeFrame(string file, int cols, int rows, double seek) // 单帧
        {
            string ff = FindFfmpeg(); // ffmpeg
            if (ff.Length == 0) throw new InvalidOperationException("未找到 ffmpeg"); // 必须
            var args = new List<string> { "-hide_banner", "-nostdin", "-v", "error" }; // 基础
            if (seek > 0) { args.Add("-ss"); args.Add(seek.ToString("F3", CultureInfo.InvariantCulture)); } // 跳转
            args.AddRange(new[] { "-i", file, "-map", "0:v:0", "-frames:v", "1", "-vf", $"scale={cols}:{rows}:flags=lanczos", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1" }); // 一帧
            var psi = new ProcessStartInfo(ff) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true }; // 启动信息
            foreach (string a in args) psi.ArgumentList.Add(a); // 参数
            using (Process p = Process.Start(psi)) // 启动
            {
                using (var ms = new MemoryStream()) { p.StandardOutput.BaseStream.CopyTo(ms); byte[] all = ms.ToArray(); int need = cols * rows * 3; if (all.Length < need) throw new InvalidOperationException(p.StandardError.ReadToEnd().Trim()); byte[] frame = new byte[need]; Array.Copy(all, frame, need); return frame; } // 返回
            }
        }

        /// <summary>生成不覆盖已有文件的路径。</summary>
        public static string UniqueOutput(string path) // 唯一名
        {
            if (!File.Exists(path)) return path; // 不存在
            string dir = Path.GetDirectoryName(path) ?? "."; // 目录
            string stem = Path.GetFileNameWithoutExtension(path); // 主名
            string ext = Path.GetExtension(path); // 扩展
            for (int i = 1; i < 10000; i++) { string c = Path.Combine(dir, $"{stem} ({i}){ext}"); if (!File.Exists(c)) return c; } // 找空位
            return Path.Combine(dir, $"{stem}-{DateTime.Now.Ticks}{ext}"); // 兜底
        }

        /// <summary>质量参数。</summary>
        static void AddQuality(List<string> args, string enc, int q) // 质量
        {
            q = Math.Max(0, Math.Min(2, q)); // 夹紧
            if (enc.StartsWith("libx")) { int crf = enc == "libx265" ? new[] { 20, 26, 30 }[q] : new[] { 18, 23, 28 }[q]; args.AddRange(new[] { "-preset", "medium", "-crf", crf.ToString() }); return; } // 软编码
            if (enc == "mpeg4") { args.AddRange(new[] { "-q:v", new[] { "2", "4", "6" }[q] }); return; } // 原生
            args.AddRange(new[] { "-b:v", new[] { "10M", "6M", "3M" }[q] }); // 硬件
        }

        /// <summary>编码器候选。</summary>
        public static List<string> EncoderCandidates(string pref, bool hevc) // 候选
        {
            pref = (pref ?? "auto").ToLowerInvariant(); // 归一化
            string p = hevc ? "hevc_" : "h264_"; // 前缀
            var list = new List<string>(); // 结果
            if (pref != "cpu") { if (pref == "auto" || pref == "nvenc") list.Add(p + "nvenc"); if (pref == "auto" || pref == "qsv") list.Add(p + "qsv"); if (pref == "auto" || pref == "amf") list.Add(p + "amf"); } // 硬件
            list.Add(hevc ? "libx265" : "libx264"); // 软编码
            list.Add("mpeg4"); // 兜底
            return list.Distinct().ToList(); // 去重
        }

        /// <summary>探测编码器是否可用。</summary>
        static bool ProbeEncoder(string ff, string enc, int w, int h) // 探测
        {
            string size = $"{Math.Max(2, w)}x{Math.Max(2, h)}"; // 尺寸
            var r = Run(ff, new[] { "-hide_banner", "-v", "error", "-f", "lavfi", "-i", $"color=c=black:s={size}:r=1:d=0.1", "-frames:v", "1", "-c:v", enc, "-pix_fmt", "yuv420p", "-f", "null", "-" }, 15000); // 一帧
            return r.code == 0; // 是否可用
        }

        /// <summary>读取日志尾部。</summary>
        static string Tail(string file, int n = 400) // 日志
        {
            try { string s = File.ReadAllText(file).Trim(); return s.Length > n ? s.Substring(s.Length - n) : s; } catch { return ""; } // 尾部
        }

        /// <summary>导出字符视频（修复版：apad 补音频、帧数校验、绝不覆盖）。</summary>
        public static (bool ok, string message, int frames) Export(ExportConfig cfg, Action<int, int, string> progress, CancellationToken cancel) // 导出
        {
            progress = progress ?? ((a, b, c) => { }); // 默认回调
            string ff = cfg.Ffmpeg.Length > 0 ? cfg.Ffmpeg : FindFfmpeg(); // ffmpeg
            if (ff.Length == 0) return (false, "未找到 ffmpeg", 0); // 没工具
            if (!File.Exists(cfg.Input)) return (false, "输入视频不存在：" + cfg.Input, 0); // 源缺失
            MediaInfo info = Probe(cfg.Input); // 探测
            if (info.Width <= 0) return (false, "无法读取视频信息：" + info.Error, 0); // 失败
            int cols = Math.Max(MinCols, Math.Min(MaxCols, cfg.Columns)); // 列
            int rows = CellRows(info.Width, info.Height, cols); // 行
            int W = cols * CellW, H = rows * CellH; // 尺寸
            int fps = Math.Max(MinFps, Math.Min(MaxFps, cfg.Fps)); // 帧率
            int frameBytes = cols * rows * 3; // 帧字节
            int expected = info.Duration > 0 ? (int)Math.Round(info.Duration * fps) : 0; // 期望帧数
            string target = UniqueOutput(cfg.Output); // 不覆盖
            string ext = cfg.Mkv ? ".mkv" : ".mp4"; // 扩展
            string temp = Path.Combine(Path.GetDirectoryName(target) ?? ".", "." + Path.GetFileNameWithoutExtension(target) + "-ascii-" + Guid.NewGuid().ToString("N").Substring(0, 8) + ext); // 临时
            string decLog = Path.Combine(Path.GetTempPath(), "xyx-dec-" + Guid.NewGuid().ToString("N").Substring(0, 8) + ".log"); // 日志
            string encLog = Path.Combine(Path.GetTempPath(), "xyx-enc-" + Guid.NewGuid().ToString("N").Substring(0, 8) + ".log"); // 日志
            bool withAudio = cfg.Audio && info.HasAudio; // 音频
            var failures = new List<string>(); // 失败记录
            foreach (string enc in EncoderCandidates(cfg.Encoder, cfg.Hevc)) // 逐个尝试
            {
                if (cancel.IsCancellationRequested) return (false, "已取消导出", 0); // 取消
                progress(0, Math.Max(1, expected), $"正在检测编码器 {enc}"); // 提示
                if (!ProbeEncoder(ff, enc, W, H)) { failures.Add(enc + " 不可用"); continue; } // 不可用
                progress(0, Math.Max(1, expected), $"使用 {enc} 导出（{cols} 列 × {rows} 行）"); // 提示
                var decArgs = new List<string> { "-hide_banner", "-nostdin", "-v", "error", "-i", cfg.Input, "-map", "0:v:0", "-an", "-vf", $"scale={cols}:{rows}:flags=lanczos,fps={fps}", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1" }; // 解码
                var encArgs = new List<string> { "-hide_banner", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", $"{W}x{H}", "-r", fps.ToString(), "-i", "pipe:0" }; // 编码
                if (withAudio) encArgs.AddRange(new[] { "-i", cfg.Input, "-map", "0:v:0", "-map", "1:a:0?", "-c:a", "aac", "-b:a", "192k", "-af", "apad", "-shortest" }); // 关键修复：apad
                else encArgs.AddRange(new[] { "-map", "0:v:0" }); // 无音频
                encArgs.AddRange(new[] { "-c:v", enc }); AddQuality(encArgs, enc, cfg.Quality); // 编码器
                encArgs.AddRange(new[] { "-pix_fmt", "yuv420p" }); // 像素格式
                if (cfg.Hevc && !cfg.Mkv) encArgs.AddRange(new[] { "-tag:v", "hvc1" }); // 标签
                if (!cfg.Mkv) encArgs.AddRange(new[] { "-movflags", "+faststart" }); // 快启
                encArgs.AddRange(new[] { "-f", cfg.Mkv ? "matroska" : "mp4", temp }); // 输出
                Process dec = null, encp = null; // 进程
                try // 全流程保护
                {
                    var psiD = new ProcessStartInfo(ff) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true }; // 解码
                    var psiE = new ProcessStartInfo(ff) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardError = true }; // 编码
                    foreach (string a in decArgs) psiD.ArgumentList.Add(a); // 参数
                    foreach (string a in encArgs) psiE.ArgumentList.Add(a); // 参数
                    dec = Process.Start(psiD); // 启动
                    encp = Process.Start(psiE); // 启动
                    var decLogWriter = new StreamWriter(decLog); // 日志
                    var encLogWriter = new StreamWriter(encLog); // 日志
                    dec.ErrorDataReceived += (s, e) => { if (e.Data != null) decLogWriter.WriteLine(e.Data); }; // 收集
                    encp.ErrorDataReceived += (s, e) => { if (e.Data != null) encLogWriter.WriteLine(e.Data); }; // 收集
                    dec.BeginErrorReadLine(); encp.BeginErrorReadLine(); // 异步读
                    byte[] frame = new byte[frameBytes]; // 帧缓冲
                    int frames = 0; // 计数
                    var last = DateTime.Now; // 上次进度
                    while (true) // 逐帧
                    {
                        if (cancel.IsCancellationRequested) throw new OperationCanceledException(); // 取消
                        int got = 0; // 已读
                        while (got < frameBytes) // 读满
                        {
                            int n = dec.StandardOutput.BaseStream.Read(frame, got, frameBytes - got); // 读
                            if (n <= 0) break; // 结束
                            got += n; // 累加
                        }
                        if (got < frameBytes) break; // 残帧结束
                        using (Bitmap art = Render(frame, cols, rows, cfg.Fill)) // 渲染
                        {
                            BitmapData bd = art.LockBits(new Rectangle(0, 0, W, H), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb); // 锁定
                            byte[] line = new byte[W * 4]; // 一行
                            var rgbLine = new byte[W * 3]; // 转成 RGB24
                            for (int yy = 0; yy < H; yy++) // 逐行
                            {
                                Marshal.Copy(IntPtr.Add(bd.Scan0, yy * bd.Stride), line, 0, W * 4); // 取一行 BGRA
                                for (int xx = 0; xx < W; xx++) { rgbLine[xx * 3] = line[xx * 4 + 2]; rgbLine[xx * 3 + 1] = line[xx * 4 + 1]; rgbLine[xx * 3 + 2] = line[xx * 4]; } // 转 RGB
                                encp.StandardInput.BaseStream.Write(rgbLine, 0, rgbLine.Length); // 写编码器
                            }
                            art.UnlockBits(bd); // 解锁
                        }
                        frames++; // 计数
                        if ((DateTime.Now - last).TotalMilliseconds > 400) { progress(frames, Math.Max(1, expected == 0 ? frames : expected), $"正在渲染第 {frames} 帧"); last = DateTime.Now; } // 进度
                    }
                    encp.StandardInput.Close(); // 关闭输入
                    dec.WaitForExit(60000); // 等解码
                    if (dec.ExitCode != 0) throw new Exception("视频解码失败：" + Tail(decLog)); // 失败
                    int waitMs = Math.Max(120000, Math.Min(7200000, (int)(frames / (double)Math.Max(1, fps) * 6000 + 60000))); // 编码预算
                    if (!encp.WaitForExit(waitMs)) throw new Exception("等待编码器完成超时"); // 超时
                    if (encp.ExitCode != 0) throw new Exception("视频编码失败：" + Tail(encLog)); // 失败
                    if (!File.Exists(temp) || new FileInfo(temp).Length < 1024) throw new Exception("编码器没有生成有效文件"); // 无效
                    if (expected > 0 && frames < expected * 0.98) throw new Exception($"画面只导出了 {frames}/{expected} 帧，已中止，避免假报完成"); // 关键校验
                    File.Move(temp, target); // 原子改名（目标不存在）
                    progress(Math.Max(frames, expected), Math.Max(frames, expected), $"导出完成，共 {frames} 帧"); // 完成
                    return (true, $"导出成功：{target}（{enc}，{frames} 帧）", frames); // 成功
                }
                catch (Exception ex) // 失败
                {
                    failures.Add(enc + " 失败：" + ex.Message); // 记录
                    try { if (dec != null) dec.Kill(true); } catch { } // 清理
                    try { if (encp != null) encp.Kill(true); } catch { } // 清理
                    try { if (File.Exists(temp)) File.Delete(temp); } catch { } // 删半成品
                    if (cancel.IsCancellationRequested) return (false, "已取消导出", 0); // 取消
                }
                finally // 收尾
                {
                    try { if (File.Exists(decLog)) File.Delete(decLog); } catch { } // 删日志
                    try { if (File.Exists(encLog)) File.Delete(encLog); } catch { } // 删日志
                }
            }
            return (false, "所有编码器均失败：\n" + string.Join("\n", failures), 0); // 全失败
        }
    }
}
