// 徐某 ASCII 视频工坊 · C# 入口与命令行模式
// 图形界面：双击直接运行；命令行：--probe / --render / --export-text / --export-video，
// 便于自动化测试与批处理（与 Python / Node 等版本参数保持一致）。
using System; // 基础
using System.Drawing.Imaging; // 保存 PNG
using System.IO; // 文件
using System.Text; // 编码
using System.Windows.Forms; // WinForms

namespace XyxAscii // 命名空间
{
    internal static class Program // 入口
    {
        [STAThread] // WinForms 需要单线程单元
        static void Main(string[] args) // 主函数（徐某）
        {
            try { Console.OutputEncoding = Encoding.UTF8; } catch { } // 命令行输出统一 UTF-8，避免中文乱码
            XuEngine.EnsureBundledTools(); // 先释放内置 ffmpeg/ffplay
            if (args.Length > 0 && args[0].StartsWith("--")) { Environment.Exit(Cli(args)); return; } // 命令行模式
            Application.EnableVisualStyles(); // 启用视觉样式
            Application.SetCompatibleTextRenderingDefault(false); // 默认文本渲染
            Application.SetHighDpiMode(HighDpiMode.DpiUnaware); // 关闭 DPI 感知：由系统整窗缩放，布局永远按 1:1 像素执行，不会裁切
            var form = new MainForm(); // 主窗口
            if (args.Length > 0 && File.Exists(args[0])) form.Shown += (s, e) => form.OpenPath(args[0]); // 拖入式启动
            Application.Run(form); // 消息循环
        }

        /// <summary>命令行模式，返回进程退出码。</summary>
        static int Cli(string[] a) // 命令行
        {
            try // 统一异常
            {
                if (a[0] == "--probe" && a.Length >= 2) // 探测
                {
                    var info = XuEngine.Probe(a[1]); // 读取
                    if (info.Width <= 0) { Console.Error.WriteLine("probe failed: " + info.Error); return 5; } // 失败
                    Console.WriteLine($"video {info.Width}x{info.Height} duration={info.Duration:F3} audio={(info.HasAudio ? 1 : 0)}"); // 输出
                    return 0; // 成功
                }
                if (a[0] == "--render" && a.Length >= 3) // 图片转字符画
                {
                    int cols = a.Length >= 4 ? int.Parse(a[3]) : 300; // 列数
                    var info = XuEngine.Probe(a[1]); // 尺寸
                    int w = info.Width > 0 ? info.Width : 1920, h = info.Height > 0 ? info.Height : 1080; // 兜底
                    int rows = XuEngine.CellRows(w, h, cols); // 行数
                    byte[] rgb = XuEngine.DecodeFrame(a[1], cols, rows, 0); // 解码
                    using (var bmp = XuEngine.Render(rgb, cols, rows, true)) bmp.Save(a[2], ImageFormat.Png); // 保存
                    Console.WriteLine($"rendered {a[2]} {cols * 4}x{rows * 8}"); // 输出
                    return 0; // 成功
                }
                if (a[0] == "--export-text" && a.Length >= 3) // 文本
                {
                    int cols = a.Length >= 4 ? int.Parse(a[3]) : 300; // 列数
                    var info = XuEngine.Probe(a[1]); // 尺寸
                    int w = info.Width > 0 ? info.Width : 1920, h = info.Height > 0 ? info.Height : 1080; // 兜底
                    int rows = XuEngine.CellRows(w, h, cols); // 行数
                    byte[] rgb = XuEngine.DecodeFrame(a[1], cols, rows, 0); // 解码
                    File.WriteAllText(a[2], XuEngine.TextArt(rgb, cols, rows), Encoding.UTF8); // 写文件
                    Console.WriteLine("exported " + a[2]); // 输出
                    return 0; // 成功
                }
                if (a[0] == "--export-video" && a.Length >= 3) // 视频
                {
                    var cfg = new ExportConfig // 配置
                    {
                        Input = a[1], Output = a[2], // 输入输出
                        Columns = a.Length >= 4 ? int.Parse(a[3]) : 300, // 列
                        Fps = a.Length >= 5 ? int.Parse(a[4]) : 24, // 帧率
                        Encoder = a.Length >= 6 ? a[5] : "auto", // 编码器
                        Hevc = a.Length >= 7 && a[6].Equals("hevc", StringComparison.OrdinalIgnoreCase), // HEVC
                        Quality = a.Length >= 8 ? int.Parse(a[7]) : 1, // 质量
                        Fill = a.Length >= 9 ? a[8] != "0" : true, // 背景
                        Mkv = a.Length >= 10 && a[9].Equals("mkv", StringComparison.OrdinalIgnoreCase), // 封装
                        Audio = !(a.Length >= 11 && a[10] == "0"), // 音频
                        Ffmpeg = XuEngine.FindFfmpeg(), // 工具
                    };
                    var r = XuEngine.Export(cfg, (cur, total, msg) => Console.Write("\r" + msg + "   "), System.Threading.CancellationToken.None); // 导出
                    Console.WriteLine(); // 换行
                    if (!r.ok) { Console.Error.WriteLine("export failed: " + r.message); return 4; } // 失败
                    Console.WriteLine(r.message); // 成功
                    return 0; // 成功
                }
                Console.WriteLine("用法：--probe 文件 | --render 图片 输出 [列数] | --export-text 图片 输出 [列数] | --export-video 输入 输出 [列数 帧率 编码器 hevc 质量 背景 mkv 音频]"); // 帮助
                return 1; // 参数错误
            }
            catch (Exception ex) { Console.Error.WriteLine(ex.Message); return 3; } // 异常
        }
    }
}
