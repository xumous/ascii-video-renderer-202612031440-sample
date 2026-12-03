// 徐某媒体探测与编码器选择（C# 版）。
// 职责：读视频分辨率/时长/有无音轨；实测某个硬件编码器是否真的能初始化；把质量档翻译成参数。
// 为什么需要“实测编码器”：NVENC/QSV/AMF 常常出现在 `ffmpeg -encoders` 列表里，
// 但机器没对应显卡、驱动版本不对时初始化会失败——只有真编一帧才能确定要不要回退 CPU。
// 用到的知识：ffprobe 的 JSON 输出（System.Text.Json）、rotation side_data（手机竖拍视频）、
// 以及 ffmpeg 的 lavfi 虚拟输入（不落盘生成测试帧）。

using System;
using System.Collections.Generic;
using System.Text.Json;

namespace XuMouAscii.Media
{
    /// <summary>视频基本信息；Duration=0 表示未知（例如流式输入），Width/Height=0 表示无视频流。</summary>
    public sealed class MediaInfo
    {
        // 显示宽度（已按旋转角交换过宽高）。
        public int Width { get; set; }
        // 显示高度。
        public int Height { get; set; }
        // 时长（秒），未知为 0。
        public double Duration { get; set; }
        // 是否含音频流（决定导出时要不要保留音频、播放时要不要起 ffplay）。
        public bool HasAudio { get; set; }
        // 错误描述，空串表示成功。
        public string Error { get; set; } = string.Empty;

        /// <summary>是否读取成功（有合法分辨率即视为成功）。</summary>
        public bool Ok => Width > 0 && Height > 0;

        /// <summary>给状态栏用的一行摘要。</summary>
        public string Summary => Ok
            ? $"{Width}×{Height} · {Duration:0.00}s · {(HasAudio ? "含音轨" : "无音轨")}"
            : "无法读取媒体信息：" + Error;
    }

    /// <summary>媒体探测与编码器工具（全部静态方法，无状态）。</summary>
    public static class MediaProbe
    {
        /// <summary>统一的 ffmpeg 静默参数：不打印 banner、不从 stdin 读命令（防止后台等待按键）。</summary>
        public static readonly string[] BaseFlags = { "-hide_banner", "-nostdin" };

        /// <summary>
        /// 探测媒体信息：优先 ffprobe（JSON 稳定），失败再用 `ffmpeg -i` 文本兜底。
        /// </summary>
        public static MediaInfo Probe(string path, double timeoutMs = 30000)
        {
            // 文件不存在直接返回错误，避免 ffmpeg 白跑一趟。
            if (string.IsNullOrWhiteSpace(path) || !System.IO.File.Exists(path))
            {
                return new MediaInfo { Error = "文件不存在：" + path };
            }
            // 定位工具。
            string ffmpeg = FfmpegTools.FindFfmpeg();
            string ffprobe = FfmpegTools.FindFfprobe(ffmpeg);
            if (ffprobe.Length > 0)
            {
                // ffprobe：一次拿到流类型、宽高、时长、旋转 side_data。
                var r = FfmpegTools.Run(ffprobe, new[]
                {
                    "-v", "error",                                   // 只输出错误
                    "-show_entries",
                    "stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration",
                    "-of", "json",                                   // JSON 输出，便于解析
                    System.IO.Path.GetFullPath(path),                // 绝对路径兼容中文/空格
                }, (int)timeoutMs);
                // 退出码 0 且拿到输出才解析。
                if (r.Code == 0 && r.StdOut.Length > 0)
                {
                    MediaInfo? info = ParseFfprobeJson(r.StdOut);
                    if (info != null) return info;                   // 解析成功直接返回
                }
            }
            if (ffmpeg.Length > 0)
            {
                // ffmpeg -i 兜底：只读输入时退出码必然非 0，能不能解析出信息才是判据。
                var r = FfmpegTools.Run(ffmpeg, Combine(BaseFlags, new[]
                {
                    "-v", "info", "-i", System.IO.Path.GetFullPath(path),
                }), (int)timeoutMs);
                // ffmpeg 把媒体信息打印在 stderr 上。
                MediaInfo info = ParseFfmpegInfo(r.StdErr + r.StdOut);
                // 解析到分辨率就算成功。
                if (info.Ok) return info;
                // 没解析到：补上错误描述。
                if (info.Error.Length == 0) info.Error = "无法解析视频信息";
                return info;
            }
            return new MediaInfo { Error = "未找到可用的 ffmpeg / ffprobe" };
        }

        /// <summary>解析 ffprobe 的 JSON；解析失败返回 null（交给 ffmpeg 兜底）。</summary>
        public static MediaInfo? ParseFfprobeJson(string json)
        {
            try
            {
                // JsonDocument 轻量只读，适合一次性解析。
                using JsonDocument doc = JsonDocument.Parse(json);
                var info = new MediaInfo();
                // format.duration 通常最准，优先取它。
                if (doc.RootElement.TryGetProperty("format", out JsonElement fmt) &&
                    fmt.TryGetProperty("duration", out JsonElement fd) &&
                    fd.ValueKind == JsonValueKind.String &&
                    double.TryParse(fd.GetString(), System.Globalization.NumberStyles.Float,
                                    System.Globalization.CultureInfo.InvariantCulture, out double d0))
                {
                    info.Duration = d0;
                }
                // 遍历流，第一条视频流用来看分辨率，任意音频流决定 HasAudio。
                bool foundVideo = false;
                int rotation = 0;
                if (doc.RootElement.TryGetProperty("streams", out JsonElement streams) &&
                    streams.ValueKind == JsonValueKind.Array)
                {
                    foreach (JsonElement s in streams.EnumerateArray())
                    {
                        // 流类型。
                        string type = s.TryGetProperty("codec_type", out JsonElement ct) ? ct.GetString() ?? "" : "";
                        if (type == "audio")
                        {
                            info.HasAudio = true;                     // 有音频流
                            continue;                                 // 音频不做其它处理
                        }
                        if (type != "video" || foundVideo) continue;   // 只看第一条视频流
                        foundVideo = true;                             // 标记已找到
                        // 宽高（整数）。
                        if (s.TryGetProperty("width", out JsonElement w) && w.ValueKind == JsonValueKind.Number)
                        {
                            info.Width = w.GetInt32();
                        }
                        if (s.TryGetProperty("height", out JsonElement h) && h.ValueKind == JsonValueKind.Number)
                        {
                            info.Height = h.GetInt32();
                        }
                        // 流时长：format 里没有时用它补。
                        if (info.Duration <= 0 &&
                            s.TryGetProperty("duration", out JsonElement sd) && sd.ValueKind == JsonValueKind.String &&
                            double.TryParse(sd.GetString(), System.Globalization.NumberStyles.Float,
                                            System.Globalization.CultureInfo.InvariantCulture, out double d1))
                        {
                            info.Duration = d1;
                        }
                        // 旧字段 tags.rotate（手机拍的竖屏视频）。
                        if (s.TryGetProperty("tags", out JsonElement tags) &&
                            tags.TryGetProperty("rotate", out JsonElement rot) &&
                            double.TryParse(rot.GetString(), System.Globalization.NumberStyles.Float,
                                            System.Globalization.CultureInfo.InvariantCulture, out double rv))
                        {
                            rotation = (int)Math.Round(rv);
                        }
                        // 新字段 side_data_list[].rotation（ffmpeg 5+ 用这个）。
                        if (s.TryGetProperty("side_data_list", out JsonElement sides) &&
                            sides.ValueKind == JsonValueKind.Array)
                        {
                            foreach (JsonElement sdItem in sides.EnumerateArray())
                            {
                                if (sdItem.TryGetProperty("rotation", out JsonElement rn) &&
                                    rn.ValueKind == JsonValueKind.Number)
                                {
                                    rotation = (int)Math.Round(rn.GetDouble());
                                }
                            }
                        }
                    }
                }
                // 旋转 90/270 度：显示时宽高互换，否则字符画会横过来。
                if (((rotation % 360) + 360) % 360 == 90 || ((rotation % 360) + 360) % 360 == 270)
                {
                    (info.Width, info.Height) = (info.Height, info.Width);
                }
                // 没有视频流或没有宽高：判为失败。
                if (!foundVideo || info.Width <= 0 || info.Height <= 0)
                {
                    info.Error = "文件中没有可用的视频流";
                }
                return info;                                          // 返回解析结果
            }
            catch (Exception)
            {
                // JSON 结构不符/截断：返回 null 让上层用 ffmpeg 文本兜底。
                return null;
            }
        }

        /// <summary>没有 ffprobe 时，从 `ffmpeg -i` 的文本里解析分辨率、时长、音频。</summary>
        public static MediaInfo ParseFfmpegInfo(string text)
        {
            var info = new MediaInfo();
            // Duration: 00:01:23.45 —— 时:分:秒.百分秒。
            var m = System.Text.RegularExpressions.Regex.Match(
                text, @"Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)");
            if (m.Success)
            {
                // 换算成秒：小时*3600 + 分钟*60 + 秒（逗号小数点兼容某些本地化输出）。
                double sec = double.Parse(m.Groups[3].Value.Replace(',', '.'),
                                          System.Globalization.CultureInfo.InvariantCulture);
                info.Duration = int.Parse(m.Groups[1].Value) * 3600 + int.Parse(m.Groups[2].Value) * 60 + sec;
            }
            // 逐行扫描流信息。
            bool foundVideo = false;
            foreach (string rawLine in text.Split('\n'))
            {
                string line = rawLine.Trim();                          // 去掉首尾空白
                if (line.Contains("Audio:"))
                {
                    info.HasAudio = true;                              // 有音频流
                }
                // 只看第一条非封面图的视频流。
                if (!foundVideo && line.Contains("Video:") && !line.Contains("attached pic"))
                {
                    foundVideo = true;                                 // 标记
                    // 形如 1920x1080 或 3840x2160 [SAR 1:1 DAR 16:9]。
                    var sm = System.Text.RegularExpressions.Regex.Match(line, @"(\d{2,5})x(\d{2,5})");
                    if (sm.Success)
                    {
                        info.Width = int.Parse(sm.Groups[1].Value);     // 宽
                        info.Height = int.Parse(sm.Groups[2].Value);    // 高
                    }
                }
            }
            // 旋转信息：rotation of -90 / 90。
            var rot = System.Text.RegularExpressions.Regex.Match(text, @"rotation\s+of\s+(-?\d+)");
            if (rot.Success)
            {
                int deg = ((int.Parse(rot.Groups[1].Value) % 360) + 360) % 360;
                if (deg == 90 || deg == 270)
                {
                    (info.Width, info.Height) = (info.Height, info.Width); // 竖屏视频交换宽高
                }
            }
            // 没找到视频流时给出错误描述。
            if (!foundVideo || info.Width <= 0 || info.Height <= 0)
            {
                info.Error = "文件中没有可用的视频流";
            }
            return info;                                               // 返回解析结果
        }

        /// <summary>
        /// 用 1 帧黑画面实测编码器是否真的可用（比查 `-encoders` 列表可靠得多）。
        /// 参数 width/height 用真实输出尺寸，某些硬件编码器对分辨率下限/对齐有要求。
        /// </summary>
        public static bool ProbeEncoder(string ffmpeg, string encoder, int width, int height)
        {
            // 编码器名是占位/空则直接失败，避免白跑子进程。
            if (string.IsNullOrEmpty(encoder) || encoder.StartsWith("__", StringComparison.Ordinal)) return false;
            // 分辨率下限 2，且硬件编码器通常要求偶数。
            int w = Math.Max(2, width & ~1);
            int h = Math.Max(2, height & ~1);
            // lavfi 虚拟输入：0.1 秒黑帧，不落盘，编码成功即视为可用。
            var r = FfmpegTools.Run(ffmpeg, Combine(BaseFlags, new[]
            {
                "-v", "error",
                "-f", "lavfi", "-i", $"color=c=black:s={w}x{h}:r=1:d=0.1",
                "-frames:v", "1",
                "-c:v", encoder,
                "-pix_fmt", "yuv420p",
                "-f", "null", "-",
            }), 20000);
            return r.Code == 0;                                        // 退出码 0 = 可用
        }

        /// <summary>按“用户偏好 → 硬件 → CPU”给出编码器候选顺序（自动去重）。</summary>
        public static List<string> EncoderCandidates(string pref, bool hevc)
        {
            // HEVC 用 hevc_ 前缀，H.264 用 h264_ 前缀。
            string prefix = hevc ? "hevc_" : "h264_";
            // CPU 编码器：libx264 / libx265。
            string cpu = hevc ? "libx265" : "libx264";
            // 统一成小写便于比较；空值按 auto 处理。
            string p = (pref ?? "auto").Trim().ToLowerInvariant();
            if (p.Length == 0) p = "auto";
            var list = new List<string>();
            if (p != "cpu")                                            // 用户没强制 CPU 才考虑硬件
            {
                bool auto = p == "auto";                               // 自动模式全部尝试
                if (auto || p == "nvenc") list.Add(prefix + "nvenc");   // NVIDIA
                if (auto || p == "qsv") list.Add(prefix + "qsv");       // Intel QuickSync
                if (auto || p == "amf") list.Add(prefix + "amf");       // AMD AMF
            }
            list.Add(cpu);                                             // 兜底 CPU 一定在最后
            // 去重同时保持顺序。
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var result = new List<string>();
            foreach (string e in list)
            {
                if (seen.Add(e)) result.Add(e);                        // 没出现过才加入
            }
            return result;                                             // 返回候选列表
        }

        /// <summary>把 0/1/2 三档质量翻译成 CRF（CPU）或码率（硬件编码器）参数。</summary>
        public static List<string> QualityArgs(string encoder, int quality)
        {
            // 质量档钳制到 0~2（0 最高、2 最小）。
            int q = quality < 0 ? 0 : (quality > 2 ? 2 : quality);
            var args = new List<string>();
            if (encoder.StartsWith("libx", StringComparison.OrdinalIgnoreCase))
            {
                // CPU：H.265 同画质 CRF 要比 H.264 高一些，这里分别取值（SPEC/参考实现一致）。
                int crf = encoder.Equals("libx265", StringComparison.OrdinalIgnoreCase)
                    ? (new[] { 20, 26, 30 })[q]
                    : (new[] { 18, 23, 28 })[q];
                args.Add("-preset"); args.Add("medium");                // 中等 preset，速度/体积平衡
                args.Add("-crf"); args.Add(crf.ToString());             // 恒定质量
            }
            else
            {
                // 硬件编码器：统一用码率，兼容性最好（不同厂商的 CRF 语义不一致）。
                string br = (new[] { "10M", "6M", "3M" })[q];
                args.Add("-b:v"); args.Add(br);
            }
            return args;                                               // 返回参数列表
        }

        /// <summary>把两个字符串数组拼成一个（用于“基础参数 + 具体参数”）。</summary>
        public static string[] Combine(string[] a, string[] b)
        {
            var r = new string[a.Length + b.Length];                   // 结果数组
            Array.Copy(a, 0, r, 0, a.Length);                          // 前段
            Array.Copy(b, 0, r, a.Length, b.Length);                   // 后段
            return r;                                                  // 返回
        }
    }
}
