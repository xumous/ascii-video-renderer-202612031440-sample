// 徐某命令行自检（--selftest）。
// 目的：用一条命令验证“渲染引擎 + 文本导出 + ffmpeg 探测 + 长视频截断修复 + 同名不覆盖”五件事，
// 方便 CI 或人工在目标机器上零依赖验收（SPEC 第 7 节）。
// 自检内容：
//   1. 生成一张渐变测试图，渲染成 PNG，校验输出尺寸 = 列数×4 × 行数×8、内容非空；
//   2. 同一张图导出 TXT，校验列数/行数与非空；
//   3. 错误路径：不存在的文件必须被判定为失败；
//   4. 用 ffmpeg lavfi 造一个“4 秒视频 + 1 秒音频”的源，导出字符视频后断言产物约 4 秒
//      —— 这正是原版 bug 的表现（旧代码会被 1 秒音轨截断成 1 秒）；
//   5. 同名再导出一次，断言自动生成 _1 且旧文件仍在（绝不覆盖）。
// 用到的知识：lavfi 虚拟输入（testsrc/sine）不落盘造测试素材、ffprobe 时长校验、
// 位图 LockBits 抽样统计像素、进程退出码作为自动化判据。

using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Threading;
using XuMouAscii.Engine;
using XuMouAscii.Export;
using XuMouAscii.Media;

namespace XuMouAscii
{
    /// <summary>自检执行器：所有步骤顺序执行，任一步失败最终退出码为 1。</summary>
    public static class SelfTest
    {
        // 失败计数：0 表示全部通过。
        private static int _failed;

        /// <summary>跑完整套自检，返回进程退出码（0 成功 / 1 失败）。</summary>
        public static int Run()
        {
            _failed = 0;                                               // 重置失败计数
            Console.WriteLine("=== 徐某 ASCII 视频渲染器 · 自检开始 ===");
            // 临时工作目录：自检产生的文件都放这里，结束时整体删除。
            string work = Path.Combine(Path.GetTempPath(), "xu-selftest-" + Guid.NewGuid().ToString("N").Substring(0, 8));
            Directory.CreateDirectory(work);                           // 创建工作目录
            Console.WriteLine("工作目录：" + work);
            try
            {
                // 0) 图集/引擎自检：能构造单例即说明 3391 字节图集解码正确。
                XuMouAsciiEngine engine = XuMouAsciiEngine.Shared;
                Check(engine.RowCount(1920, 1080, 300) == 84, $"行数换算 1920×1080/300列 应为 84，实际 {engine.RowCount(1920, 1080, 300)}");

                // 1) 生成渐变测试图。
                string gradient = Path.Combine(work, "gradient.png");   // 测试图路径
                MakeGradient(gradient, 640, 360);                        // 画一张 640×360 渐变
                Check(File.Exists(gradient) && new FileInfo(gradient).Length > 1000, "渐变测试图已生成且非空");

                // 2) 渲染成字符画 PNG 并校验尺寸/内容。
                TestRender(engine, gradient, work);
                // 3) 导出 TXT 并校验行列。
                TestText(engine, gradient, work);
                // 4) 错误路径。
                TestErrors(work);
                // 5) ffmpeg 与长视频修复。
                TestExportLongVideo(work);
            }
            catch (Exception e)
            {
                // 未预料的异常也要算失败，并打印堆栈方便定位。
                Check(false, "自检过程抛出异常：" + e);
            }
            finally
            {
                // 全部通过就清理临时目录；失败时保留现场，方便用户把文件发回来分析。
                if (_failed == 0)
                {
                    TryDeleteDir(work);
                }
                else
                {
                    Console.WriteLine("自检失败，现场保留在：" + work);
                }
            }
            // 打印最终结论。
            if (_failed == 0)
            {
                Console.WriteLine("=== 自检通过（0 项失败）===");
                return 0;                                              // 成功退出码
            }
            Console.WriteLine($"=== 自检失败（{_failed} 项）===");
            return 1;                                                  // 失败退出码
        }

        /// <summary>断言辅助：条件成立打印 PASS，否则打印 FAIL 并累加失败计数。</summary>
        private static void Check(bool ok, string message)
        {
            if (ok)
            {
                Console.WriteLine("[PASS] " + message);                 // 通过
            }
            else
            {
                _failed++;                                              // 记录失败
                Console.WriteLine("[FAIL] " + message);                 // 失败详情
            }
        }

        /// <summary>
        /// 删除自检临时目录：刚导出完时 ffmpeg/ffprobe 可能还持有文件句柄，
        /// 直接删会失败，所以最多重试 3 次（每次间隔 400ms），仍失败只提示、不影响结论。
        /// </summary>
        private static void TryDeleteDir(string dir)
        {
            for (int i = 0; i < 3; i++)                                 // 最多三次
            {
                try
                {
                    Directory.Delete(dir, true);                        // 递归删除
                    return;                                             // 成功即返回
                }
                catch (Exception)
                {
                    Thread.Sleep(400);                                  // 等子进程彻底释放句柄
                }
            }
            Console.WriteLine("提示：临时目录未能立即清理（可手动删除）：" + dir);
        }

        /// <summary>画一张对角线渐变图（左黑右亮、上暗下亮），保证每个字符格亮度都不同。</summary>
        private static void MakeGradient(string path, int width, int height)
        {
            // 24bpp 位图，避免 alpha 干扰。
            using var bmp = new Bitmap(width, height, PixelFormat.Format24bppRgb);
            using (Graphics g = Graphics.FromImage(bmp))
            {
                // 线性渐变画刷：从左上角的深蓝到右下角的暖白，覆盖足够多的亮度区间。
                using var brush = new LinearGradientBrush(new Rectangle(0, 0, width, height),
                    Color.FromArgb(0, 0, 0), Color.FromArgb(255, 240, 200), LinearGradientMode.ForwardDiagonal);
                g.FillRectangle(brush, 0, 0, width, height);            // 填满整幅
                // 再叠一块彩色矩形，保证不是纯灰度（能测出彩色字符画）。
                using var brush2 = new LinearGradientBrush(new Rectangle(0, 0, width, height / 2),
                    Color.FromArgb(0, 120, 255), Color.FromArgb(255, 40, 0), LinearGradientMode.Horizontal);
                g.FillRectangle(brush2, 0, 0, width, height / 2);       // 上半部分压彩色
            }
            bmp.Save(path, ImageFormat.Png);                            // 存成 PNG
        }

        /// <summary>渲染测试：读图 → 渲染 → 校验尺寸/非空/黑底开关差异。</summary>
        private static void TestRender(XuMouAsciiEngine engine, string image, string work)
        {
            // 读图片为 RGB。
            bool loaded = ImageLoader.LoadRgb(image, out byte[] rgb, out int w, out int h, out string err);
            Check(loaded, "读取渐变图成功（原因：" + err + "）");
            if (!loaded) return;                                        // 读不到就没法继续
            // 用 120 列渲染，验证尺寸公式。
            int cols = 120;
            using Bitmap art = engine.RenderFrame(rgb, w, h, cols, true, out int rows);
            Check(art != null, "渲染结果非空");
            if (art == null) return;
            // 期望宽 = 列数×4，期望高 = 行数×8。
            int wantW = cols * XuMouAsciiEngine.CellW;
            int wantH = rows * XuMouAsciiEngine.CellH;
            Check(art.Width == wantW && art.Height == wantH,
                  $"渲染尺寸正确（期望 {wantW}×{wantH}，实际 {art.Width}×{art.Height}）");
            // 统计像素：既要有非黑像素（内容非空），也要有多个不同颜色（渐变没被抹平）。
            int nonBlack = 0;                                          // 非黑像素数
            var colors = new System.Collections.Generic.HashSet<int>(); // 不同颜色数
            BitmapData bd = art.LockBits(new Rectangle(0, 0, art.Width, art.Height),
                                         ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            try
            {
                var row = new byte[art.Width * 4];                      // 单行缓冲
                for (int y = 0; y < art.Height; y += 3)                 // 每 3 行抽样一次（够用且快）
                {
                    System.Runtime.InteropServices.Marshal.Copy(
                        IntPtr.Add(bd.Scan0, y * bd.Stride), row, 0, row.Length);
                    for (int x = 0; x < art.Width; x += 3)              // 每 3 列抽样
                    {
                        int b = row[x * 4], g = row[x * 4 + 1], r = row[x * 4 + 2];
                        if (r + g + b > 12) nonBlack++;                 // 亮度阈值判非黑
                        colors.Add((r << 16) | (g << 8) | b);           // 记录颜色
                    }
                }
            }
            finally
            {
                art.UnlockBits(bd);                                     // 解锁
            }
            Check(nonBlack > 50, $"渲染结果有内容（非黑抽样像素 {nonBlack}，期望 >50）");
            Check(colors.Count > 20, $"渲染结果颜色丰富（{colors.Count} 种，期望 >20）");
            // 保存一份 PNG，验证落盘路径也通。
            string png = Path.Combine(work, "render.png");
            Check(XuMouAsciiEngine.SaveBitmap(art, png) && new FileInfo(png).Length > 1000, "保存渲染 PNG 成功");
            // 关掉背景填充：应该出现大量纯黑像素（只留彩色笔画）。
            using Bitmap noFill = engine.RenderFrame(rgb, w, h, cols, false, out _);
            Check(noFill != null && CountBlack(noFill) > CountBlack(art), "关闭背景填充后黑色像素明显增多");
        }

        /// <summary>统计位图里近乎纯黑的像素数（用于验证背景填充开关）。</summary>
        private static int CountBlack(Bitmap bmp)
        {
            int count = 0;                                              // 计数
            BitmapData bd = bmp.LockBits(new Rectangle(0, 0, bmp.Width, bmp.Height),
                                         ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            try
            {
                var row = new byte[bmp.Width * 4];                      // 单行缓冲
                for (int y = 0; y < bmp.Height; y += 2)                 // 隔行抽样
                {
                    System.Runtime.InteropServices.Marshal.Copy(
                        IntPtr.Add(bd.Scan0, y * bd.Stride), row, 0, row.Length);
                    for (int x = 0; x < bmp.Width; x += 2)              // 隔列抽样
                    {
                        // 三通道都接近 0 才算黑。
                        if (row[x * 4] < 6 && row[x * 4 + 1] < 6 && row[x * 4 + 2] < 6) count++;
                    }
                }
            }
            finally
            {
                bmp.UnlockBits(bd);                                     // 解锁
            }
            return count;                                               // 返回黑像素数
        }

        /// <summary>TXT 测试：行数/列数必须与渲染一致，且内容非空。</summary>
        private static void TestText(XuMouAsciiEngine engine, string image, string work)
        {
            // 读图。
            bool loaded = ImageLoader.LoadRgb(image, out byte[] rgb, out int w, out int h, out _);
            if (!loaded) { Check(false, "TXT 测试读图成功"); return; }
            int cols = 80;                                              // 用 80 列做文本测试
            int rows = engine.RowCount(w, h, cols);                      // 期望行数
            string text = engine.TextArt(rgb, w, h, cols);               // 生成文本
            Check(text.Length > 0, "文本字符画非空");
            string[] lines = text.Split('\n');                           // 拆行（末尾换行会产生一个空项）
            Check(lines.Length >= rows && lines[0].Length == cols,
                  $"文本行列数正确（行 {lines.Length - 1}/{rows}，首行列数 {lines[0].Length}/{cols}）");
            string txt = Path.Combine(work, "render.txt");               // 落盘路径
            Check(ImageLoader.SaveText(txt, text) && new FileInfo(txt).Length > 100, "保存 TXT 成功");
            Console.WriteLine("  文本字符画前两行：" + (lines.Length > 1 ? lines[0] : "").Substring(0, Math.Min(40, lines[0].Length)));
        }

        /// <summary>错误路径测试：不存在的文件必须被判失败（避免“静默成功”）。</summary>
        private static void TestErrors(string work)
        {
            // 读不存在的图片。
            bool ok = ImageLoader.LoadRgb(Path.Combine(work, "nope.png"), out _, out _, out _, out string err);
            Check(!ok && err.Length > 0, "读取不存在的图片正确失败并给出原因");
            // 探测不存在的视频。
            MediaInfo info = MediaProbe.Probe(Path.Combine(work, "nope.mp4"));
            Check(!info.Ok, "探测不存在的视频正确失败");
            // 导出不存在的视频应抛异常。
            try
            {
                VideoExporter.Export(new ExportConfig
                {
                    InputPath = Path.Combine(work, "nope.mp4"),
                    OutputPath = Path.Combine(work, "nope_out.mp4"),
                }, null, CancellationToken.None);
                Check(false, "导出不存在的视频应抛出异常（但它静默返回了）");
            }
            catch (ExportFailedException)
            {
                Check(true, "导出不存在的视频正确抛出 ExportFailedException");
            }
        }

        /// <summary>
        /// 长视频修复测试：造“4 秒视频 + 1 秒音频”，导出后必须约 4 秒；
        /// 同名再导出必须生成 _1，且旧文件不被覆盖。
        /// </summary>
        private static void TestExportLongVideo(string work)
        {
            string ffmpeg = FfmpegTools.FindFfmpeg();                    // 定位 ffmpeg
            Check(ffmpeg.Length > 0, "已找到 ffmpeg（自检需要随包 ffmpeg/ffmpeg.exe）");
            if (ffmpeg.Length == 0) return;
            // 源视频：视频 4 秒、音频只有 1 秒 —— 正是会触发原版截断 bug 的素材。
            string src = Path.Combine(work, "src4s.mp4");
            var genArgs = new[]
            {
                "-hide_banner", "-v", "error", "-y",                    // 静默覆盖
                "-f", "lavfi", "-i", "testsrc=size=320x240:rate=25:duration=4", // 4 秒测试图案
                "-f", "lavfi", "-i", "sine=frequency=440:duration=1",   // 只有 1 秒的音频
                "-map", "0:v", "-map", "1:a",                           // 两路都要
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", // 编码参数
                "-c:a", "aac", "-b:a", "96k",                           // 音频参数
                src,                                                    // 输出
            };
            var r = FfmpegTools.Run(ffmpeg, genArgs, 120000);
            Check(File.Exists(src) && new FileInfo(src).Length > 1000,
                  "已生成 4 秒测试视频（错误：" + r.StdErr.Trim() + "）");
            if (!File.Exists(src)) return;
            // 校验素材：视频约 4 秒、有音轨。
            MediaInfo srcInfo = MediaProbe.Probe(src);
            Check(srcInfo.Ok && srcInfo.Duration > 3.5 && srcInfo.HasAudio,
                  $"测试素材正确：{srcInfo.Summary}");
            // 导出参数：列数 40 足够小、fps 10 让自检快（4 秒 = 40 帧）。
            string outPath = Path.Combine(work, "ascii4s.mp4");
            var cfg = new ExportConfig
            {
                InputPath = src,
                OutputPath = outPath,
                Columns = 40,
                Fps = 10,
                EncoderPreference = "cpu",                              // 自检不依赖显卡
                Hevc = false,
                Quality = 2,
                FillBackground = true,
                Matroska = false,
                IncludeAudio = true,
            };
            ExportResult first;
            try
            {
                first = VideoExporter.Export(cfg, null, CancellationToken.None);
            }
            catch (Exception e)
            {
                Check(false, "导出字符视频失败：" + e.Message);
                return;
            }
            Check(File.Exists(first.TargetPath), "导出结果文件存在");
            Console.WriteLine($"  导出完成：{first.TargetPath}（{first.Frames} 帧，编码器 {first.Encoder}）");
            // —— 关键断言：时长必须约 4 秒（修复前会被 1 秒音轨砍成 1 秒）——
            MediaInfo produced = MediaProbe.Probe(first.TargetPath);
            Check(produced.Duration >= 3.9 && produced.Duration <= 4.4,
                  $"截断修复验证通过：产物时长 {produced.Duration:0.00}s（应约 4.00s）");
            // —— 同名再导出：必须生成 _1，且旧文件仍在 ——
            ExportResult? second = null;
            try
            {
                second = VideoExporter.Export(cfg, null, CancellationToken.None);
            }
            catch (Exception e)
            {
                Check(false, "同名再次导出失败：" + e.Message);
            }
            if (second != null)
            {
                Check(File.Exists(first.TargetPath), "同名再导出后原文件仍存在");
                Check(!string.Equals(first.TargetPath, second.TargetPath, StringComparison.OrdinalIgnoreCase),
                      "同名再导出生成了新文件（不是覆盖旧文件）");
                Check(second.TargetPath.EndsWith("_1.mp4", StringComparison.OrdinalIgnoreCase),
                      "同名再导出的文件名带 _1 后缀（实际：" + Path.GetFileName(second.TargetPath) + "）");
            }
        }
    }
}
