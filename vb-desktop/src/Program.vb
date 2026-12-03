' 徐某 ASCII 视频渲染器（VB.NET WinForms 版）程序入口。
' 职责：区分“命令行模式”和“图形界面模式”。
'   * 带参数启动（--selftest / --render / --export-text / --probe / --export-video / --ui-snapshot）
'     → 因为工程是 WinExe（GUI 子系统，双击不弹黑框），需要 AttachConsole 把输出接回父控制台，
'       这样才能给自动化脚本返回文字与退出码；
'   * 不带参数 → 正常打开主窗口。
' 用到的知识：Win32 AttachConsole(ATTACH_PARENT_PROCESS) 把 GUI 进程的输出挂到调用者控制台；
' 进程退出码作为自动化判据；<STAThread> 是 WinForms 对话框 / 剪贴板的硬性要求。

Imports System
Imports System.Drawing
Imports System.IO
Imports System.Runtime.InteropServices
Imports System.Windows.Forms
Imports XuMouAscii.Engine
Imports XuMouAscii.Export
Imports XuMouAscii.Media

Namespace XuMouAscii

    ''' <summary>程序入口与命令行分发（VB 模块 = 只含共享成员的静态类）。</summary>
    Friend Module Program

        ' ATTACH_PARENT_PROCESS：挂到启动我们的那个控制台（cmd / PowerShell）。
        Private Const AttachParentProcess As Integer = -1

        ' kernel32 的 AttachConsole：让 GUI 进程也能往父控制台写字。
        <DllImport("kernel32.dll", SetLastError:=True)>
        Private Function AttachConsole(dwProcessId As Integer) As Boolean
        End Function

        ''' <summary>入口方法：返回 Integer 作为进程退出码（0 成功）。</summary>
        <STAThread>
        Public Function Main(args As String()) As Integer
            ' 有参数 → 命令行模式。
            If args.Length > 0 Then
                ' 特例：只给了一个“存在的文件路径”参数 → 直接开界面并打开它（方便拖到 exe 上运行）。
                If args.Length = 1 AndAlso File.Exists(args(0)) Then
                    ' 启动图形界面并打开该文件。
                    Return RunGui(args(0))
                End If
                ' 接管父控制台输出（否则 GUI 进程写字没人看得见）。
                SetupConsole()
                ' 分发到具体命令。
                Return RunCommandLine(args)
            End If
            ' 无参数 → 图形界面模式。
            Return RunGui(Nothing)
        End Function

        ''' <summary>启动图形界面；initialFile 非空时窗口显示后立即打开该文件。</summary>
        Private Function RunGui(initialFile As String) As Integer
            ' 启动级异常（例如图集损坏）必须弹窗告知，不能静默退出。
            Try
                ' 高 DPI 感知：4K 屏下字符画和控件都不模糊。
                Application.SetHighDpiMode(HighDpiMode.PerMonitorV2)
                ' 使用系统视觉样式（按钮 / 滚动条外观跟系统一致，不花哨）。
                Application.EnableVisualStyles()
                ' 文本渲染用 GDI（WinForms 默认推荐设置）。
                Application.SetCompatibleTextRenderingDefault(False)
                ' 运行主窗体；Using 保证退出时 Dispose，从而停掉 ffmpeg 子进程。
                Using form As New MainForm(initialFile)
                    ' 进入消息循环，窗口关闭后返回。
                    Application.Run(form)
                End Using
            Catch e As Exception
                ' 弹窗告知启动失败原因。
                MessageBox.Show("程序启动失败：" & vbCrLf & e.Message, "徐某 ASCII 视频渲染器",
                                MessageBoxButtons.OK, MessageBoxIcon.Error)
                ' 失败退出码。
                Return 1
            End Try
            ' 正常退出。
            Return 0
        End Function

        ''' <summary>
        ''' 把当前进程的输出挂到父控制台；没有父控制台（自解压壳启动、双击运行）时
        ''' 退化成写程序目录下的 console.log，保证自动化验收也能拿到文字结果。
        ''' </summary>
        Private Sub SetupConsole()
            ' 先尝试挂父控制台（最常见的自动化场景）。
            Try
                ' 挂上了就把标准输出 / 错误流重新绑定到控制台。
                If AttachConsole(AttachParentProcess) Then
                    ' 标准输出：StreamWriter 自动 flush，保证进程被强杀时日志也在。
                    Dim stdout As New StreamWriter(Console.OpenStandardOutput()) With {.AutoFlush = True}
                    ' 重新绑定，否则 Console.WriteLine 仍然写到空设备。
                    Console.SetOut(stdout)
                    ' 标准错误同样绑定。
                    Dim stderr As New StreamWriter(Console.OpenStandardError()) With {.AutoFlush = True}
                    ' 设置错误流。
                    Console.SetError(stderr)
                    ' 接管成功，直接返回。
                    Return
                End If
            Catch ex As Exception
                ' 从资源管理器双击启动时没有父控制台，属于正常情况。
            End Try
            ' 兜底：输出写文件（UTF-8 无 BOM），路径 <程序目录>\console.log。
            Try
                ' 日志文件路径。
                Dim logPath As String = System.IO.Path.Combine(FfmpegTools.AppDir, "console.log")
                ' 覆盖写、每行立即落盘。
                Dim logFile As New StreamWriter(logPath, False, New System.Text.UTF8Encoding(False)) With {.AutoFlush = True}
                ' 标准输出重定向到文件。
                Console.SetOut(logFile)
                ' 标准错误合并进来（便于一处排查）。
                Console.SetError(logFile)
            Catch ex As Exception
                ' 连文件都写不了（只读目录）就放弃，退出码仍然有效。
            End Try
        End Sub

        ''' <summary>命令行分发：解析第一个参数决定执行哪个子命令。</summary>
        Private Function RunCommandLine(args As String()) As Integer
            ' 命令名统一转小写，兼容大小写混写。
            Dim cmd As String = args(0).ToLowerInvariant()
            ' 任何未捕获异常都转成“失败 + 可读原因”，方便脚本判断。
            Try
                ' 按命令名分发。
                Select Case cmd
                    Case "--selftest"
                        ' 完整自检（渲染 / 文本 / ffmpeg / 长视频修复 / 同名不覆盖）。
                        Return SelfTest.Run()
                    Case "--render"
                        ' 图片 → PNG。
                        Return CmdRender(args, False)
                    Case "--export-text"
                        ' 图片 → TXT。
                        Return CmdRender(args, True)
                    Case "--ui-snapshot"
                        ' 兼容 SPEC：等同 --render（同一套渲染引擎，输出即界面所见）。
                        Return CmdRender(args, False)
                    Case "--probe"
                        ' 探测视频信息。
                        Return CmdProbe(args)
                    Case "--export-video"
                        ' 导出字符视频。
                        Return CmdExportVideo(args)
                    Case "--help", "-h", "/?"
                        ' 打印用法。
                        PrintUsage()
                        ' 帮助算成功。
                        Return 0
                    Case Else
                        ' 未知命令：提示并返回用法错误码。
                        Console.Error.WriteLine("未知命令：" & args(0))
                        ' 打印用法。
                        PrintUsage()
                        ' 用法错误退出码。
                        Return 2
                End Select
            Catch e As Exception
                ' 转成“失败 + 可读原因”。
                Console.Error.WriteLine("错误：" & e.Message)
                ' 失败退出码。
                Return 1
            End Try
        End Function

        ''' <summary>--render / --export-text：读图片 → 渲染 → 写 PNG 或 TXT。</summary>
        Private Function CmdRender(args As String(), useText As Boolean) As Integer
            ' 至少要有输入和输出两个参数。
            If args.Length < 3 Then
                ' 按模式打印对应用法。
                If useText Then
                    ' TXT 用法。
                    Console.Error.WriteLine("用法：--export-text <图片> <输出txt> [列数]")
                Else
                    ' PNG 用法。
                    Console.Error.WriteLine("用法：--render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]")
                End If
                ' 用法错误。
                Return 2
            End If
            ' 输入图片路径。
            Dim input As String = args(1)
            ' 输出文件路径。
            Dim output As String = args(2)
            ' 列数默认 300（与界面默认值一致）。
            Dim columns As Integer = If(args.Length > 3, ParseInt(args(3), 300), 300)
            ' 格宽参数按 SPEC 保留，但算法固定 4×8（图集就是按 4×8 生成的）。
            If args.Length > 4 AndAlso ParseInt(args(4), 4) <> XuMouAsciiEngine.CellW Then
                ' 提示忽略。
                Console.WriteLine("提示：字符格固定 4×8（图集约束），已忽略格宽参数")
            End If
            ' 格高同样处理。
            If args.Length > 5 AndAlso ParseInt(args(5), 8) <> XuMouAsciiEngine.CellH Then
                ' 提示忽略。
                Console.WriteLine("提示：字符格固定 4×8（图集约束），已忽略格高参数")
            End If
            ' 背景填充开关，默认 1（开）。
            Dim fill As Boolean = If(args.Length > 6, ParseInt(args(6), 1) <> 0, True)
            ' 读图片所需的输出参数。
            Dim rgb As Byte() = Nothing
            ' 宽。
            Dim w As Integer = 0
            ' 高。
            Dim h As Integer = 0
            ' 错误描述。
            Dim err As String = String.Empty
            ' 读图失败就报错退出。
            If Not ImageLoader.LoadRgb(input, rgb, w, h, err) Then
                ' 带上路径排查提示。
                Console.Error.WriteLine("读取图片失败：" & err & PathHint(input))
                ' 失败退出码。
                Return 1
            End If
            ' 渲染引擎单例。
            Dim engine As XuMouAsciiEngine = XuMouAsciiEngine.Instance
            ' TXT 模式。
            If useText Then
                ' 生成文本字符画。
                Dim text As String = engine.TextArt(rgb, w, h, columns)
                ' 文本为空或写盘失败都算失败。
                If text.Length = 0 OrElse Not ImageLoader.SaveText(output, text) Then
                    ' 报错。
                    Console.Error.WriteLine("导出 TXT 失败")
                    ' 失败退出码。
                    Return 1
                End If
                ' 打印摘要，便于自动化断言。
                Console.WriteLine($"已导出 TXT：{System.IO.Path.GetFullPath(output)}（{columns} 列 × {engine.RowCount(w, h, columns)} 行）")
                ' 成功。
                Return 0
            End If
            ' PNG 模式：渲染成位图（ByRef 带出行数）。
            Dim rows As Integer = 0
            ' 渲染。
            Using art As Bitmap = engine.RenderFrame(rgb, w, h, columns, fill, rows)
                ' 渲染失败说明参数非法。
                If art Is Nothing Then
                    ' 报错。
                    Console.Error.WriteLine("渲染失败（参数非法）")
                    ' 失败退出码。
                    Return 1
                End If
                ' 保存 PNG / JPEG（按扩展名）。
                If Not XuMouAsciiEngine.SaveBitmap(art, output) Then
                    ' 报错。
                    Console.Error.WriteLine("保存图片失败：" & output)
                    ' 失败退出码。
                    Return 1
                End If
                ' 打印摘要（尺寸 / 行列 / 填充开关）。
                Console.WriteLine($"已渲染：{System.IO.Path.GetFullPath(output)}（{art.Width}×{art.Height}，" &
                                  $"{columns} 列 × {rows} 行，填充={If(fill, "开", "关")}）")
            End Using
            ' 成功。
            Return 0
        End Function

        ''' <summary>--probe：打印视频信息，成功返回 0。</summary>
        Private Function CmdProbe(args As String()) As Integer
            ' 必须有视频路径。
            If args.Length < 2 Then
                ' 打印用法。
                Console.Error.WriteLine("用法：--probe <视频>")
                ' 用法错误。
                Return 2
            End If
            ' 探测媒体信息。
            Dim info As MediaInfo = MediaProbe.Probe(args(1))
            ' 探测失败就报错。
            If Not info.Ok Then
                ' 带上路径提示。
                Console.Error.WriteLine("探测失败：" & info.ErrorMessage & PathHint(args(1)))
                ' 失败退出码。
                Return 1
            End If
            ' 输出机器可读的一行（便于脚本 grep / 断言）。
            Console.WriteLine($"宽={info.Width} 高={info.Height} 时长={info.Duration:0.000} 音频={If(info.HasAudio, 1, 0)}")
            ' 再输出人类可读的详情。
            Console.WriteLine("详情：" & info.Summary)
            ' ffmpeg 的实际路径（空串表示没找到），便于排查零依赖问题。
            Dim ffmpegPath As String = FfmpegTools.FindFfmpeg()
            ' 打印路径。
            Console.WriteLine("ffmpeg：" & If(ffmpegPath.Length > 0, ffmpegPath, "未找到"))
            ' 成功。
            Return 0
        End Function

        ''' <summary>--export-video：命令行导出字符视频。</summary>
        Private Function CmdExportVideo(args As String()) As Integer
            ' 至少输入 + 输出。
            If args.Length < 3 Then
                ' 打印完整用法。
                Console.Error.WriteLine("用法：--export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] " &
                                        "[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]")
                ' 用法错误。
                Return 2
            End If
            ' 逐项解析（缺省值与界面默认一致）。
            Dim cfg As New ExportConfig()
            ' 输入路径。
            cfg.InputPath = args(1)
            ' 输出路径。
            cfg.OutputPath = args(2)
            ' 列数。
            cfg.Columns = If(args.Length > 3, ParseInt(args(3), 300), 300)
            ' 帧率。
            cfg.Fps = If(args.Length > 4, ParseInt(args(4), 24), 24)
            ' 编码器偏好。
            cfg.EncoderPreference = If(args.Length > 5, args(5), "auto")
            ' 编码格式（h264 / hevc）。
            cfg.Hevc = (args.Length > 6 AndAlso args(6).Equals("hevc", StringComparison.OrdinalIgnoreCase))
            ' 质量档。
            cfg.Quality = If(args.Length > 7, ParseInt(args(7), 1), 1)
            ' 背景填充（不传时默认开）。
            cfg.FillBackground = (args.Length <= 8 OrElse ParseInt(args(8), 1) <> 0)
            ' 封装格式（mp4 / mkv）。
            cfg.Matroska = (args.Length > 9 AndAlso args(9).Equals("mkv", StringComparison.OrdinalIgnoreCase))
            ' 命令行导出固定保留音频（SPEC 要求；界面里有开关）。
            cfg.IncludeAudio = True
            ' 打印开始信息。
            Console.WriteLine($"开始导出：{cfg.Columns} 列 · {cfg.Fps}fps · {If(cfg.Hevc, "HEVC", "H.264")} · " &
                              $"{If(cfg.Matroska, "MKV", "MP4")} · 质量档 {cfg.Quality} · 编码器偏好 {cfg.EncoderPreference}")
            ' 上次打印的百分比（每 5% 打一行，避免刷屏）。
            Dim lastPct As Long = -5
            ' 进度回调：命令行模式下节流打印。
            Dim onProgress As Action(Of Long, Long, String) =
                Sub(frames As Long, expected As Long, message As String)
                    ' 换算百分比（期望为 0 时按 0 处理）。
                    Dim pct As Long = If(expected > 0, frames * 100 \ expected, 0)
                    ' 只有比上次多 5% 才打印。
                    If pct >= lastPct + 5 Then
                        ' 记录本次百分比。
                        lastPct = pct
                        ' 打印进度行。
                        Console.WriteLine($"  [{pct,3}%] {message}")
                    End If
                End Sub
            ' 跑导出流水线（命令行下不支持取消）。
            Dim result As ExportResult = VideoExporter.Export(cfg, onProgress, System.Threading.CancellationToken.None)
            ' 打印最终文件名（可能带 _1）。
            Console.WriteLine("导出完成：" & result.TargetPath)
            ' 打印编码器 / 帧数 / 体积。
            Console.WriteLine($"  编码器={result.Encoder} 帧数={result.Frames} " &
                              $"大小={New FileInfo(result.TargetPath).Length / 1048576.0:0.00} MB")
            ' 成功。
            Return 0
        End Function

        ''' <summary>把字符串解析成整数，失败时用默认值（命令行容错）。</summary>
        Private Function ParseInt(text As String, fallback As Integer) As Integer
            ' 解析结果。
            Dim v As Integer = 0
            ' 解析失败就用默认值。
            If Integer.TryParse(text, v) Then Return v
            ' 返回默认值。
            Return fallback
        End Function

        ''' <summary>
        ''' 路径排查提示：自解压版（dist_app 里的 exe）会以“解压目录”为工作目录启动内部程序，
        ''' 因此相对路径会解析到解压目录下；给出这条提示可以省掉一次困惑。
        ''' </summary>
        Private Function PathHint(path As String) As String
            ' 空路径、绝对路径、或文件其实存在（说明不是路径问题）时不提示。
            If String.IsNullOrEmpty(path) OrElse System.IO.Path.IsPathRooted(path) OrElse File.Exists(path) Then Return String.Empty
            ' 给出提示。
            Return "（提示：dist_app 自解压版的命令行请使用绝对路径，因为它的工作目录是解压目录）"
        End Function

        ''' <summary>打印命令行用法。</summary>
        Private Sub PrintUsage()
            ' 程序名与版本。
            Console.WriteLine("徐某 ASCII 视频渲染器（VB.NET WinForms 版）")
            ' 用法标题。
            Console.WriteLine("用法：")
            ' 图形界面。
            Console.WriteLine("  XuMouAscii.exe                       启动图形界面")
            ' 自检。
            Console.WriteLine("  XuMouAscii.exe --selftest           完整自检（渲染/文本/ffmpeg/长视频修复/同名不覆盖）")
            ' 渲染图片。
            Console.WriteLine("  XuMouAscii.exe --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]")
            ' 导出文本。
            Console.WriteLine("  XuMouAscii.exe --export-text <图片> <输出txt> [列数]")
            ' 探测。
            Console.WriteLine("  XuMouAscii.exe --probe <视频>")
            ' 导出视频。
            Console.WriteLine("  XuMouAscii.exe --export-video <输入> <输出> [列数] [fps] " &
                              "[auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]")
            ' 界面快照（等同 --render）。
            Console.WriteLine("  XuMouAscii.exe --ui-snapshot <图片> <输出png> [列数]")
        End Sub

    End Module

End Namespace
