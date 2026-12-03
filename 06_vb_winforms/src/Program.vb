' 徐某 ASCII 视频工坊 · VB.NET 入口与命令行
Imports System
Imports System.Drawing.Imaging
Imports System.IO
Imports System.Text
Imports System.Threading
Imports System.Windows.Forms

Namespace XyxAscii ' 命名空间
    Friend Module Program ' 入口
        <STAThread>
        Sub Main(args As String()) ' 主函数（徐某）
            Try : Console.OutputEncoding = Encoding.UTF8 : Catch : End Try ' 控制台 UTF-8
            XuEngine.EnsureBundledTools() ' 释放内置工具
            If args.Length > 0 AndAlso args(0).StartsWith("--") Then ' 命令行
                Environment.Exit(Cli(args)) ' 执行并退出
            End If
            Application.EnableVisualStyles() ' 视觉样式
            Application.SetCompatibleTextRenderingDefault(False) ' 默认渲染
            Application.SetHighDpiMode(HighDpiMode.DpiUnaware) ' 关闭 DPI 感知，避免布局裁切
            Dim f = New MainForm() ' 主窗口
            If args.Length > 0 AndAlso File.Exists(args(0)) Then ' 带文件启动
                AddHandler f.Shown, Sub(s, e) f.OpenPath(args(0)) ' 打开
            End If
            Application.Run(f) ' 消息循环
        End Sub

        ''' <summary>命令行模式。</summary>
        Private Function Cli(a As String()) As Integer ' 命令行
            Try ' 统一异常
                If a(0) = "--probe" AndAlso a.Length >= 2 Then ' 探测
                    Dim info = XuEngine.Probe(a(1)) ' 读取
                    If info.Width <= 0 Then Console.Error.WriteLine("probe failed: " & info.Error) : Return 5 ' 失败
                    Console.WriteLine($"video {info.Width}x{info.Height} duration={info.Duration:F3} audio={If(info.HasAudio, 1, 0)}") ' 输出
                    Return 0 ' 成功
                End If
                If a(0) = "--render" AndAlso a.Length >= 3 Then ' 渲染
                    Dim cols = If(a.Length >= 4, Integer.Parse(a(3)), 300) ' 列
                    Dim info = XuEngine.Probe(a(1)) ' 尺寸
                    Dim w = If(info.Width > 0, info.Width, 1920), h = If(info.Height > 0, info.Height, 1080) ' 兜底
                    Dim rows = XuEngine.CellRows(w, h, cols) ' 行
                    Dim rgb = XuEngine.DecodeFrame(a(1), cols, rows, 0) ' 解码
                    Using bmp = XuEngine.Render(rgb, cols, rows, True) ' 渲染
                        bmp.Save(a(2), ImageFormat.Png) ' 保存
                    End Using
                    Console.WriteLine($"rendered {a(2)} {cols * 4}x{rows * 8}") ' 输出
                    Return 0 ' 成功
                End If
                If a(0) = "--export-text" AndAlso a.Length >= 3 Then ' 文本
                    Dim cols = If(a.Length >= 4, Integer.Parse(a(3)), 300) ' 列
                    Dim info = XuEngine.Probe(a(1)) ' 尺寸
                    Dim w = If(info.Width > 0, info.Width, 1920), h = If(info.Height > 0, info.Height, 1080) ' 兜底
                    Dim rows = XuEngine.CellRows(w, h, cols) ' 行
                    Dim rgb = XuEngine.DecodeFrame(a(1), cols, rows, 0) ' 解码
                    File.WriteAllText(a(2), XuEngine.TextArt(rgb, cols, rows), Encoding.UTF8) ' 写
                    Console.WriteLine("exported " & a(2)) ' 输出
                    Return 0 ' 成功
                End If
                If a(0) = "--export-video" AndAlso a.Length >= 3 Then ' 视频
                    Dim cfg = New ExportConfig With {.Input = a(1), .Output = a(2),
                        .Columns = If(a.Length >= 4, Integer.Parse(a(3)), 300),
                        .Fps = If(a.Length >= 5, Integer.Parse(a(4)), 24),
                        .Encoder = If(a.Length >= 6, a(5), "auto"),
                        .Hevc = a.Length >= 7 AndAlso a(6).Equals("hevc", StringComparison.OrdinalIgnoreCase),
                        .Quality = If(a.Length >= 8, Integer.Parse(a(7)), 1),
                        .Fill = If(a.Length >= 9, a(8) <> "0", True),
                        .Mkv = a.Length >= 10 AndAlso a(9).Equals("mkv", StringComparison.OrdinalIgnoreCase),
                        .Audio = Not (a.Length >= 11 AndAlso a(10) = "0"),
                        .Ffmpeg = XuEngine.FindFfmpeg()} ' 配置
                    Dim r = XuEngine.Export(cfg, Sub(cur, total, msg) Console.Write(vbCr & msg & "   "), CancellationToken.None) ' 导出
                    Console.WriteLine() ' 换行
                    If Not r.Item1 Then Console.Error.WriteLine("export failed: " & r.Item2) : Return 4 ' 失败
                    Console.WriteLine(r.Item2) ' 成功
                    Return 0 ' 成功
                End If
                Console.WriteLine("用法：--probe 文件 | --render 图片 输出 [列数] | --export-text 图片 输出 [列数] | --export-video 输入 输出 [列数 帧率 编码器 hevc 质量 背景 mkv 音频]") ' 帮助
                Return 1 ' 参数错误
            Catch ex As Exception ' 异常
                Console.Error.WriteLine(ex.Message) ' 输出
                Return 3 ' 错误码
            End Try
        End Function
    End Module
End Namespace
