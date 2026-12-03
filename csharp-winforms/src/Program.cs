// 徐某 ASCII 视频渲染器（C# .NET WinForms 版）入口。
// 职责：区分“命令行模式”和“图形界面模式”。
//   * 带参数启动（--selftest / --render / --export-text / --probe / --export-video / --ui-snapshot）
//     → 因为工程是 WinExe（GUI 子系统，双击不弹黑框），需要 AttachConsole 把输出接回父控制台，
//       这样才能给自动化脚本返回文字与退出码；
//   * 不带参数 → 正常打开主窗口。
// 用到的知识：Win32 AttachConsole(ATTACH_PARENT_PROCESS) 把 GUI 进程的输出挂到调用者控制台；
// Environment.ExitCode 作为自动化判据；[STAThread] 是 WinForms 剪贴板/对话框的硬性要求。

using System;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;
using XuMouAscii.Engine;
using XuMouAscii.Export;
using XuMouAscii.Media;

namespace XuMouAscii
{
    /// <summary>程序入口与命令行分发。</summary>
    internal static class Program
    {
        // ATTACH_PARENT_PROCESS：挂到启动我们的那个控制台（cmd/PowerShell）。
        private const int AttachParentProcess = -1;

        // kernel32 的 AttachConsole：让 GUI 进程也能往父控制台写字。
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AttachConsole(int dwProcessId);

        /// <summary>入口方法：返回 int 作为进程退出码（0 成功）。</summary>
        [STAThread]
        private static int Main(string[] args)
        {
            // 有参数 → 命令行模式，先接管控制台再执行。
            if (args.Length > 0)
            {
                // 特例：只给了一个“存在的文件路径”参数 → 直接开界面并打开它（方便双击/拖到 exe 上运行）。
                if (args.Length == 1 && File.Exists(args[0]))
                {
                    return RunGui(args[0]);
                }
                SetupConsole();                                        // 接管父控制台输出
                return RunCommandLine(args);                           // 分发到具体命令
            }
            // 无参数 → 图形界面模式。
            return RunGui(null!);
        }

        /// <summary>启动图形界面；initialFile 非空时在窗口显示后立即打开该文件。</summary>
        private static int RunGui(string? initialFile)
        {
            try
            {
                // 高 DPI 感知：4K 屏下字符画和控件都不模糊。
                Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
                // 使用系统视觉样式（按钮/滚动条外观跟系统一致，不花哨）。
                Application.EnableVisualStyles();
                // 文本渲染用 GDI（WinForms 默认推荐设置）。
                Application.SetCompatibleTextRenderingDefault(false);
                // 运行主窗体；Dispose 由 using 保证，退出时自动停掉 ffmpeg 子进程。
                using var form = new MainForm(initialFile);
                Application.Run(form);
            }
            catch (Exception e)
            {
                // 启动级异常（例如图集损坏）必须弹窗告知，不能静默退出。
                MessageBox.Show("程序启动失败：\r\n" + e.Message, "徐某 ASCII 视频渲染器",
                                MessageBoxButtons.OK, MessageBoxIcon.Error);
                return 1;                                              // 失败退出码
            }
            return 0;                                                  // 正常退出
        }

        /// <summary>
        /// 把当前进程的输出挂到父控制台；没有父控制台（自解压壳启动、双击运行）时
        /// 退化成写程序目录下的 console.log，保证自动化验收也能拿到文字结果。
        /// </summary>
        private static void SetupConsole()
        {
            try
            {
                // 已经挂了控制台就不用重复挂。
                if (AttachConsole(AttachParentProcess))
                {
                    // 重新绑定标准输出流，否则 Console.WriteLine 仍然写到空设备。
                    var stdout = new StreamWriter(Console.OpenStandardOutput()) { AutoFlush = true };
                    Console.SetOut(stdout);
                    // 错误流同样绑定。
                    var stderr = new StreamWriter(Console.OpenStandardError()) { AutoFlush = true };
                    Console.SetError(stderr);
                    return;                                                // 成功接管控制台
                }
            }
            catch (Exception)
            {
                // 从资源管理器双击带参数启动时没有父控制台，属于正常情况。
            }
            try
            {
                // 兜底：输出写文件（UTF-8 无 BOM），路径 <程序目录>\console.log。
                var log = new StreamWriter(Path.Combine(FfmpegTools.AppDir, "console.log"),
                                           false, new System.Text.UTF8Encoding(false))
                {
                    AutoFlush = true,                                      // 每行立即落盘，进程被杀也留得住
                };
                Console.SetOut(log);                                       // 标准输出重定向到文件
                Console.SetError(log);                                     // 标准错误也合并进来
            }
            catch (Exception)
            {
                // 连文件都写不了（只读目录）就放弃，退出码仍然有效。
            }
        }

        /// <summary>命令行分发：解析第一个参数决定执行哪个子命令。</summary>
        private static int RunCommandLine(string[] args)
        {
            // 命令名统一转小写，兼容大小写混写。
            string cmd = args[0].ToLowerInvariant();
            try
            {
                switch (cmd)
                {
                    case "--selftest":
                        return SelfTest.Run();                          // 完整自检
                    case "--render":
                        return CmdRender(args, useText: false);         // 图片 → PNG
                    case "--export-text":
                        return CmdRender(args, useText: true);          // 图片 → TXT
                    case "--ui-snapshot":
                        return CmdRender(args, useText: false);         // 兼容 SPEC：等同 --render
                    case "--probe":
                        return CmdProbe(args);                          // 探测视频信息
                    case "--export-video":
                        return CmdExportVideo(args);                    // 导出字符视频
                    case "--help":
                    case "-h":
                    case "/?":
                        PrintUsage();                                   // 打印用法
                        return 0;                                       // 帮助算成功
                    default:
                        Console.Error.WriteLine("未知命令：" + args[0]);
                        PrintUsage();                                   // 提示正确用法
                        return 2;                                       // 用法错误退出码
                }
            }
            catch (Exception e)
            {
                // 任何未捕获异常都转成“失败 + 可读原因”，方便脚本判断。
                Console.Error.WriteLine("错误：" + e.Message);
                return 1;                                              // 失败退出码
            }
        }

        /// <summary>--render / --export-text：读图片 → 渲染 → 写 PNG 或 TXT。</summary>
        private static int CmdRender(string[] args, bool useText)
        {
            // 至少要有输入和输出两个参数。
            if (args.Length < 3)
            {
                Console.Error.WriteLine(useText
                    ? "用法：--export-text <图片> <输出txt> [列数]"
                    : "用法：--render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]");
                return 2;                                              // 用法错误
            }
            string input = args[1];                                    // 输入图片
            string output = args[2];                                   // 输出文件
            // 列数默认 300，与界面默认值一致。
            int columns = args.Length > 3 ? ParseInt(args[3], 300) : 300;
            // 格宽/格高参数按 SPEC 保留，但算法固定 4×8（图集就是按 4×8 生成的）。
            if (args.Length > 4 && ParseInt(args[4], 4) != XuMouAsciiEngine.CellW)
            {
                Console.WriteLine("提示：字符格固定 4×8（图集约束），已忽略格宽参数");
            }
            if (args.Length > 5 && ParseInt(args[5], 8) != XuMouAsciiEngine.CellH)
            {
                Console.WriteLine("提示：字符格固定 4×8（图集约束），已忽略格高参数");
            }
            // 背景填充开关，默认 1（开）。
            bool fill = args.Length > 6 ? ParseInt(args[6], 1) != 0 : true;
            // 读图片为 RGB。
            if (!ImageLoader.LoadRgb(input, out byte[] rgb, out int w, out int h, out string err))
            {
                Console.Error.WriteLine("读取图片失败：" + err + PathHint(input));
                return 1;                                              // 失败
            }
            XuMouAsciiEngine engine = XuMouAsciiEngine.Shared;          // 渲染引擎
            if (useText)
            {
                // 生成文本字符画并写盘。
                string text = engine.TextArt(rgb, w, h, columns);
                if (text.Length == 0 || !ImageLoader.SaveText(output, text))
                {
                    Console.Error.WriteLine("导出 TXT 失败");
                    return 1;                                          // 失败
                }
                // 打印摘要，便于自动化断言。
                Console.WriteLine($"已导出 TXT：{Path.GetFullPath(output)}（{columns} 列 × {engine.RowCount(w, h, columns)} 行）");
                return 0;                                              // 成功
            }
            // 渲染成位图。
            using Bitmap art = engine.RenderFrame(rgb, w, h, columns, fill, out int rows);
            if (art == null)
            {
                Console.Error.WriteLine("渲染失败（参数非法）");
                return 1;                                              // 失败
            }
            // 保存 PNG/JPEG（按扩展名）。
            if (!XuMouAsciiEngine.SaveBitmap(art, output))
            {
                Console.Error.WriteLine("保存图片失败：" + output);
                return 1;                                              // 失败
            }
            Console.WriteLine($"已渲染：{Path.GetFullPath(output)}（{art.Width}×{art.Height}，" +
                              $"{columns} 列 × {rows} 行，填充={(fill ? "开" : "关")}）");
            return 0;                                                  // 成功
        }

        /// <summary>--probe：打印视频信息，成功返回 0。</summary>
        private static int CmdProbe(string[] args)
        {
            // 必须有视频路径。
            if (args.Length < 2)
            {
                Console.Error.WriteLine("用法：--probe <视频>");
                return 2;                                              // 用法错误
            }
            // 探测。
            MediaInfo info = MediaProbe.Probe(args[1]);
            if (!info.Ok)
            {
                Console.Error.WriteLine("探测失败：" + info.Error + PathHint(args[1]));
                return 1;                                              // 失败
            }
            // 输出机器可读的一行，外加人类可读的详情。
            Console.WriteLine($"宽={info.Width} 高={info.Height} 时长={info.Duration:0.000} 音频={(info.HasAudio ? 1 : 0)}");
            Console.WriteLine("详情：" + info.Summary);
            // ffmpeg 的实际路径（空串表示没找到），便于排查零依赖问题。
            string ffmpegPath = FfmpegTools.FindFfmpeg();
            Console.WriteLine("ffmpeg：" + (ffmpegPath.Length > 0 ? ffmpegPath : "未找到"));
            return 0;                                                  // 成功
        }

        /// <summary>--export-video：命令行导出字符视频。</summary>
        private static int CmdExportVideo(string[] args)
        {
            // 至少输入 + 输出。
            if (args.Length < 3)
            {
                Console.Error.WriteLine("用法：--export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] " +
                                        "[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]");
                return 2;                                              // 用法错误
            }
            // 逐项解析（缺省值与界面默认一致）。
            var cfg = new ExportConfig
            {
                InputPath = args[1],
                OutputPath = args[2],
                Columns = args.Length > 3 ? ParseInt(args[3], 300) : 300,
                Fps = args.Length > 4 ? ParseInt(args[4], 24) : 24,
                EncoderPreference = args.Length > 5 ? args[5] : "auto",
                Hevc = args.Length > 6 && args[6].Equals("hevc", StringComparison.OrdinalIgnoreCase),
                Quality = args.Length > 7 ? ParseInt(args[7], 1) : 1,
                FillBackground = args.Length <= 8 || ParseInt(args[8], 1) != 0,
                Matroska = args.Length > 9 && args[9].Equals("mkv", StringComparison.OrdinalIgnoreCase),
                IncludeAudio = true,
            };
            // 导出视频必须保留音频（SPEC 要求），命令行没有开关时固定为 true。
            Console.WriteLine($"开始导出：{cfg.Columns} 列 · {cfg.Fps}fps · {(cfg.Hevc ? "HEVC" : "H.264")} · " +
                              $"{(cfg.Matroska ? "MKV" : "MP4")} · 质量档 {cfg.Quality} · 编码器偏好 {cfg.EncoderPreference}");
            // 进度回调：命令行下每 5% 打一行，避免刷屏。
            long lastPct = -5;
            var result = VideoExporter.Export(cfg, (frames, expected, msg) =>
            {
                // 换算百分比（期望为 0 时按 0 处理）。
                long pct = expected > 0 ? frames * 100 / expected : 0;
                if (pct >= lastPct + 5)
                {
                    lastPct = pct;
                    Console.WriteLine($"  [{pct,3}%] {msg}");
                }
            }, CancellationToken.None);
            // 打印结果（含最终文件名，可能带 _1）。
            Console.WriteLine($"导出完成：{result.TargetPath}");
            Console.WriteLine($"  编码器={result.Encoder} 帧数={result.Frames} " +
                              $"大小={new FileInfo(result.TargetPath).Length / 1048576.0:0.00} MB");
            return 0;                                                  // 成功
        }

        /// <summary>把字符串解析成整数，失败时用默认值（命令行容错）。</summary>
        private static int ParseInt(string text, int fallback)
        {
            return int.TryParse(text, out int v) ? v : fallback;         // 解析失败就用默认值
        }

        /// <summary>
        /// 路径排查提示：自解压版（dist_app 里的 exe）会以“解压目录”为工作目录启动内部程序，
        /// 因此相对路径会解析到解压目录下；给出这条提示可以省掉一次困惑。
        /// </summary>
        private static string PathHint(string path)
        {
            // 绝对路径、或文件其实存在（说明不是路径问题）时不提示。
            if (string.IsNullOrEmpty(path) || Path.IsPathRooted(path) || File.Exists(path)) return string.Empty;
            return "（提示：dist_app 自解压版的命令行请使用绝对路径，因为它的工作目录是解压目录）";
        }

        /// <summary>打印命令行用法。</summary>
        private static void PrintUsage()
        {
            Console.WriteLine("徐某 ASCII 视频渲染器（C# WinForms 版）");
            Console.WriteLine("用法：");
            Console.WriteLine("  XuMouAscii.exe                       启动图形界面");
            Console.WriteLine("  XuMouAscii.exe --selftest           完整自检（渲染/文本/ffmpeg/长视频修复/同名不覆盖）");
            Console.WriteLine("  XuMouAscii.exe --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]");
            Console.WriteLine("  XuMouAscii.exe --export-text <图片> <输出txt> [列数]");
            Console.WriteLine("  XuMouAscii.exe --probe <视频>");
            Console.WriteLine("  XuMouAscii.exe --export-video <输入> <输出> [列数] [fps] " +
                              "[auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]");
            Console.WriteLine("  XuMouAscii.exe --ui-snapshot <图片> <输出png> [列数]");
        }
    }
}
