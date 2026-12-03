' 徐某字符视频导出器（VB.NET 版）——本项目核心，也是“长视频被截断”bug 的修复点。
' 数据流：ffmpeg 解码进程（缩到 cols×rows、按 fps 重采样、rawvideo RGB24）
'         → 本程序逐帧渲染成字符画 → 写进第二个 ffmpeg 的 stdin 编码 → 临时文件 → 校验 → 原子改名。
' 强制修复（SPEC 第 3 节，逐条对应）：
'   1. 音频用 `-af apad` 无限补静音 + `-shortest`，让“视频流结束”决定输出长度，
'      绝不允许较短的音轨把视频砍断（原版 bug 的根因 1）；
'   2. 先写同目录临时文件，成功后才原子改名；目标同名自动加 _1/_2，绝不覆盖（根因 2）；
'   3. 逐帧计数（Long），解码退出码必须为 0，且 实际帧数 ≥ 期望帧数×0.98，否则报“导出中断”并删临时文件；
'   4. 完成后再用 ffprobe 读产物时长，与源时长比对（容差 1.5%），不一致同样判失败并删除；
'   5. 写管道形成背压，捕获管道断开；异常 / 取消立刻杀两个子进程并清理；
'   6. 全程流式，不缓存整段视频，长视频内存恒定在一个网格帧的量级。
' 用到的知识：管道背压（写入阻塞等编码器消费）、进程 stderr 必须异步读（否则缓冲区满会死锁）、
' File.Move 在同卷改名是原子操作、ffprobe 时长校验。

Imports System
Imports System.Collections.Generic
Imports System.Diagnostics
Imports System.Globalization
Imports System.IO
Imports System.Threading
Imports System.Threading.Tasks

Namespace XuMouAscii.Export

    ''' <summary>导出参数，字段与原版 AsciiExportConfig / Python ExportConfig 一一对应。</summary>
    Public NotInheritable Class ExportConfig

        ' 输入视频绝对路径。
        Public Property InputPath As String = String.Empty
        ' 输出文件路径（存在时自动加序号，不会覆盖）。
        Public Property OutputPath As String = String.Empty
        ' 字符列数（10~800）。
        Public Property Columns As Integer = 300
        ' 字符画帧率（1~60）。
        Public Property Fps As Integer = 24
        ' 编码器偏好：auto / cpu / nvenc / qsv / amf。
        Public Property EncoderPreference As String = "auto"
        ' 是否 HEVC（H.265）；否则 H.264。
        Public Property Hevc As Boolean = False
        ' 质量档 0=高 1=中 2=低。
        Public Property Quality As Integer = 1
        ' 是否填充字符格背景色。
        Public Property FillBackground As Boolean = True
        ' 是否封装为 MKV（否则 MP4）。
        Public Property Matroska As Boolean = False
        ' 是否保留音频。
        Public Property IncludeAudio As Boolean = True

        ''' <summary>按封装格式给出扩展名（不含点）。</summary>
        Public ReadOnly Property FileExtension As String
            Get
                ' MKV 还是 MP4 由封装字段决定。
                Return If(Matroska, "mkv", "mp4")
            End Get
        End Property

    End Class

    ''' <summary>导出成功后的结果。</summary>
    Public NotInheritable Class ExportResult

        ' 实际使用的编码器（可能已从 GPU 回退到 CPU）。
        Public Property Encoder As String = String.Empty
        ' 写入的总帧数（64 位）。
        Public Property Frames As Long = 0
        ' 最终文件名（可能带 _1 后缀）。
        Public Property TargetPath As String = String.Empty

    End Class

    ''' <summary>用户取消导出（界面提示“已取消”，不算失败）。</summary>
    Public NotInheritable Class ExportCancelledException
        Inherits Exception

        ' 构造函数：固定消息，便于界面区分。
        Public Sub New()
            ' 交给基类保存消息。
            MyBase.New("导出已取消")
        End Sub

    End Class

    ''' <summary>导出失败（含长视频截断校验失败）。</summary>
    Public NotInheritable Class ExportFailedException
        Inherits Exception

        ' 构造函数：把具体原因交给基类。
        Public Sub New(message As String)
            ' 保存错误消息。
            MyBase.New(message)
        End Sub

    End Class

    ''' <summary>字符视频导出器（纯静态；所有状态都在单次 Export 调用内部）。</summary>
    Public NotInheritable Class VideoExporter

        ' 私有构造：纯静态工具类，禁止实例化。
        Private Sub New()
        End Sub

        ''' <summary>
        ''' 目标文件已存在时自动追加 _1/_2…；绝不覆盖已有文件
        ''' （修复“再次同名导出把上一次覆盖”的问题，SPEC 第 3 节第 2 条）。
        ''' </summary>
        Public Shared Function UniquePath(path As String) As String
            ' 不存在直接可用。
            If Not File.Exists(path) Then Return path
            ' 拆出目录、主名、扩展名（先取全路径，保证相对路径也能正确拆分）。
            Dim full As String = System.IO.Path.GetFullPath(path)
            ' 目录部分（取不到时用当前目录）。
            Dim dir As String = System.IO.Path.GetDirectoryName(full)
            ' 主名（不含扩展名）。
            Dim name As String = System.IO.Path.GetFileNameWithoutExtension(path)
            ' 扩展名（含点）。
            Dim ext As String = System.IO.Path.GetExtension(path)
            ' 最多尝试 9999 个序号。
            For i As Integer = 1 To 9999
                ' 候选文件名：原名_序号.扩展名。
                Dim cand As String = System.IO.Path.Combine(dir, $"{name}_{i}{ext}")
                ' 找到第一个不存在的就用它。
                If Not File.Exists(cand) Then Return cand
            Next
            ' 极端情况（同目录已有 9999 个同名文件）用时间戳兜底，仍然不覆盖。
            Return System.IO.Path.Combine(dir, $"{name}_{DateTime.Now:yyyyMMddHHmmssfff}{ext}")
        End Function

        ''' <summary>
        ''' 导出字符视频。progress(已写帧数, 期望帧数, 提示文字) 会被高频调用（约每 0.4 秒一次）。
        ''' 成功返回结果；取消抛 ExportCancelledException；失败抛 ExportFailedException。
        ''' </summary>
        Public Shared Function Export(cfg As ExportConfig, progress As Action(Of Long, Long, String),
                                     cancel As CancellationToken) As ExportResult
            ' —— 第一步：参数与前置条件校验 ——
            ' 输入文件必须存在。
            If String.IsNullOrWhiteSpace(cfg.InputPath) OrElse Not File.Exists(cfg.InputPath) Then
                Throw New ExportFailedException("输入视频不存在：" & cfg.InputPath)
            End If
            ' 输出路径不能为空。
            If String.IsNullOrWhiteSpace(cfg.OutputPath) Then
                Throw New ExportFailedException("输出文件路径为空")
            End If
            ' 输出不能就是输入本身（否则临时文件改名会把源视频搞坏）。
            If String.Equals(System.IO.Path.GetFullPath(cfg.InputPath), System.IO.Path.GetFullPath(cfg.OutputPath),
                             StringComparison.OrdinalIgnoreCase) Then
                Throw New ExportFailedException("输出文件不能与原视频相同")
            End If
            ' 定位 ffmpeg。
            Dim ffmpeg As String = Media.FfmpegTools.FindFfmpeg()
            ' 没有 ffmpeg 无法导出。
            If ffmpeg.Length = 0 Then
                Throw New ExportFailedException("未找到 ffmpeg，无法导出视频")
            End If
            ' 读源信息（分辨率决定行数，时长决定期望帧数）。
            Dim info As Media.MediaInfo = Media.MediaProbe.Probe(cfg.InputPath)
            ' 读不到有效信息就失败。
            If Not info.Ok Then
                Throw New ExportFailedException("无法读取视频信息：" & info.ErrorMessage)
            End If
            ' 列数钳制到 10~800（界面滑块本来就限制，这里防外部调用传错）。
            Dim columns As Integer = Engine.XuMouAsciiEngine.ClampColumns(cfg.Columns)
            ' 行数按源宽高比换算，保证画面不变形。
            Dim rows As Integer = Engine.XuMouAsciiEngine.Instance.RowCount(info.Width, info.Height, columns)
            ' 行数非法说明分辨率有问题。
            If rows <= 0 Then Throw New ExportFailedException("源视频分辨率非法，无法计算字符行数")
            ' 输出位图宽度：列 × 4。
            Dim width As Integer = columns * Engine.XuMouAsciiEngine.CellW
            ' 输出位图高度：行 × 8。
            Dim height As Integer = rows * Engine.XuMouAsciiEngine.CellH
            ' 帧率钳制到 1~60。
            Dim fps As Integer = If(cfg.Fps < 1, 1, If(cfg.Fps > 60, 60, cfg.Fps))
            ' 期望帧数（64 位）：时长未知时为 0，此时跳过比例校验（无法判断是否截断）。
            Dim expected As Long = 0
            ' 时长已知才计算。
            If info.Duration > 0 Then expected = CLng(Math.Round(info.Duration * fps))
            ' 每帧网格字节数。
            Dim gridBytes As Integer = columns * rows * 3
            ' 只有源真的有音轨且用户勾选时才保留音频。
            Dim withAudio As Boolean = cfg.IncludeAudio AndAlso info.HasAudio
            ' 输出目录必须存在（不自动创建，避免用户写错路径时文件悄悄落到奇怪位置）。
            Dim outAbs As String = System.IO.Path.GetFullPath(cfg.OutputPath)
            ' 取输出目录。
            Dim outDir As String = System.IO.Path.GetDirectoryName(outAbs)
            ' 目录不存在直接报错。
            If String.IsNullOrEmpty(outDir) OrElse Not Directory.Exists(outDir) Then
                Throw New ExportFailedException("输出目录不存在：" & outDir)
            End If
            ' 临时文件与目标同目录：同一磁盘卷才能用 File.Move 做原子改名。
            ' 名字形如 “.原文件名-ascii-1a2b3c4d.mp4”，前缀点号让它在资源管理器里不显眼。
            Dim tempName As String = "." & System.IO.Path.GetFileNameWithoutExtension(outAbs) & "-ascii-" &
                                     Guid.NewGuid().ToString("N").Substring(0, 8) & "." & cfg.FileExtension
            ' 临时文件完整路径。
            Dim tempPath As String = System.IO.Path.Combine(outDir, tempName)
            ' 编码器候选：自动模式先试 GPU，失败回退 CPU。
            Dim candidates As List(Of String) = Media.MediaProbe.EncoderCandidates(cfg.EncoderPreference, cfg.Hevc)
            ' 收集每个编码器的失败原因，全部失败时一次性展示。
            Dim failures As New List(Of String)
            ' 无论成功 / 失败 / 取消，临时文件都必须清掉。
            Try
                ' —— 第二步：逐个编码器尝试 ——
                For Each encoder As String In candidates
                    ' 每次尝试前检查取消（用户可能刚点了取消）。
                    If cancel.IsCancellationRequested Then Throw New ExportCancelledException()
                    ' 报告“正在检测编码器”，让用户知道自动回退是正常的。
                    If progress IsNot Nothing Then
                        ' 期望帧数为 0 时用 1 占位，避免进度条除零。
                        progress.Invoke(0, Math.Max(1L, expected), $"正在检测编码器 {encoder}（GPU 不可用会自动回退 CPU）")
                    End If
                    ' 实测编码器：真编 1 帧黑画面，失败就换下一个。
                    If Not Media.MediaProbe.ProbeEncoder(ffmpeg, encoder, width, height) Then
                        ' 记录不可用原因。
                        failures.Add(encoder & " 不可用")
                        ' 换下一个候选。
                        Continue For
                    End If
                    ' 走到这里说明编码器真的能用，开始正式导出。
                    Try
                        ' 跑一次完整流水线，成功就返回。
                        Dim r As ExportResult = RunOneEncoder(ffmpeg, cfg, encoder, info, expected, columns, rows,
                                                              width, height, fps, gridBytes, withAudio, tempPath,
                                                              progress, cancel)
                        ' 成功返回结果。
                        Return r
                    Catch ex As ExportCancelledException
                        ' 取消不再尝试其它编码器。
                        Throw
                    Catch ex As ExportFailedException
                        ' “导出中断 / 时长异常 / 与源时长不一致”是内容问题，换编码器也没用，直接抛给用户。
                        If ex.Message.Contains("导出中断") OrElse ex.Message.Contains("时长异常") OrElse
                           ex.Message.Contains("时长不一致") Then
                            ' 直接上抛真实原因。
                            Throw
                        End If
                        ' 其它原因：记录后换下一个编码器。
                        failures.Add(encoder & " 失败：" & ex.Message)
                    End Try
                Next
                ' 所有编码器都失败。
                Throw New ExportFailedException("所有编码器均失败：" & vbCrLf & String.Join(vbCrLf, failures))
            Finally
                ' 成功时临时文件已被改名，这里等于没有文件；失败 / 取消时这里负责清掉半成品。
                TryDelete(tempPath)
            End Try
        End Function

        ''' <summary>用指定编码器跑一次完整的“解码 → 渲染 → 编码”流水线。</summary>
        Private Shared Function RunOneEncoder(ffmpeg As String, cfg As ExportConfig, encoder As String,
                                             info As Media.MediaInfo, expected As Long, columns As Integer,
                                             rows As Integer, width As Integer, height As Integer, fps As Integer,
                                             gridBytes As Integer, withAudio As Boolean, tempPath As String,
                                             progress As Action(Of Long, Long, String),
                                             cancel As CancellationToken) As ExportResult
            ' 解码参数：源 → cols×rows 网格，按 fps 重采样，输出 RGB24 原始帧。
            Dim decArgs As New List(Of String)(Media.MediaProbe.BaseFlags)
            ' 只要错误日志（长视频的日志量极小，避免 IO 拖慢导出）。
            decArgs.Add("-v")
            ' 日志级别：error。
            decArgs.Add("error")
            ' 不打印进度统计。
            decArgs.Add("-nostats")
            ' 输入参数。
            decArgs.Add("-i")
            ' 输入视频绝对路径（兼容中文 / 空格）。
            decArgs.Add(System.IO.Path.GetFullPath(cfg.InputPath))
            ' 只取第一条视频流。
            decArgs.Add("-map")
            ' 流选择：0:v:0。
            decArgs.Add("0:v:0")
            ' 解码端不需要音频。
            decArgs.Add("-an")
            ' 缩放到字符网格（Lanczos 高质量）并按 fps 重采样。
            decArgs.Add("-vf")
            ' 滤镜串：先 scale 再 fps。
            decArgs.Add($"scale={columns}:{rows}:flags=lanczos,fps={fps}")
            ' 输出格式：原始帧。
            decArgs.Add("-f")
            ' 原始帧格式名。
            decArgs.Add("rawvideo")
            ' 像素格式：三通道 8 位。
            decArgs.Add("-pix_fmt")
            ' rgb24。
            decArgs.Add("rgb24")
            ' 写 stdout 交给本程序。
            decArgs.Add("pipe:1")

            ' 编码参数：stdin 收原始帧，另一个输入取原视频音频。
            Dim encArgs As New List(Of String)
            ' 不打印版本信息。
            encArgs.Add("-hide_banner")
            ' 只报错。
            encArgs.Add("-v")
            ' 日志级别：error。
            encArgs.Add("error")
            ' 覆盖“临时文件”（临时名唯一，绝不会覆盖用户文件）。
            encArgs.Add("-y")
            ' stdin 是原始帧。
            encArgs.Add("-f")
            ' 原始帧格式名。
            encArgs.Add("rawvideo")
            ' 三通道 8 位。
            encArgs.Add("-pix_fmt")
            ' rgb24。
            encArgs.Add("rgb24")
            ' 输入尺寸 = 字符画位图尺寸。
            encArgs.Add("-s")
            ' 宽×高。
            encArgs.Add($"{width}x{height}")
            ' 输入帧率。
            encArgs.Add("-r")
            ' 帧率数值（不变区域格式，避免某些区域写出逗号小数点）。
            encArgs.Add(fps.ToString(CultureInfo.InvariantCulture))
            ' 从 stdin 读。
            encArgs.Add("-i")
            ' 输入源：pipe:0。
            encArgs.Add("pipe:0")
            ' 是否保留音频。
            If withAudio Then
                ' 第二路输入：原视频（要它的音轨）。
                encArgs.Add("-i")
                ' 原视频绝对路径。
                encArgs.Add(System.IO.Path.GetFullPath(cfg.InputPath))
                ' 视频来自字符画管道。
                encArgs.Add("-map")
                ' 0:v:0。
                encArgs.Add("0:v:0")
                ' 音频来自原视频（? 表示没有也不报错）。
                encArgs.Add("-map")
                ' 1:a:0?。
                encArgs.Add("1:a:0?")
                ' AAC 兼容性最好。
                encArgs.Add("-c:a")
                ' 音频编码器。
                encArgs.Add("aac")
                ' 音频码率。
                encArgs.Add("-b:a")
                ' 192kbps 足够（字符视频本身画面信息量更大）。
                encArgs.Add("192k")
                ' 关键修复 1：apad 无限补静音，音频永远不会比视频短。
                encArgs.Add("-af")
                ' apad 滤镜。
                encArgs.Add("apad")
                ' 关键修复 1（后半）：由视频流结束来收尾输出，短音轨再也不会截断视频。
                encArgs.Add("-shortest")
            Else
                ' 不保留音频：只映射视频，避免封面图之类的附加流混进来。
                encArgs.Add("-map")
                ' 0:v:0。
                encArgs.Add("0:v:0")
            End If
            ' 视频编码器参数名。
            encArgs.Add("-c:v")
            ' 编码器名（可能在候选循环里已经确定）。
            encArgs.Add(encoder)
            ' 追加密质参数（CRF 或码率）。
            encArgs.AddRange(Media.MediaProbe.QualityArgs(encoder, cfg.Quality))
            ' 统一 4:2:0 8 位，兼容性最好（H.264 / H.265 硬解都支持）。
            encArgs.Add("-pix_fmt")
            ' 像素格式 yuv420p。
            encArgs.Add("yuv420p")
            ' MP4 里的 HEVC 需要打 hvc1 标签，QuickTime / Safari 才能识别。
            If cfg.Hevc AndAlso Not cfg.Matroska Then
                ' 标签参数名。
                encArgs.Add("-tag:v")
                ' hvc1 标签。
                encArgs.Add("hvc1")
            End If
            ' MP4 需要 faststart：把 moov 索引移到文件头，网页 / 播放器可以边下边播。
            If Not cfg.Matroska Then
                ' movflags 参数名。
                encArgs.Add("-movflags")
                ' 索引前移。
                encArgs.Add("+faststart")
            End If
            ' 输出容器格式（MP4 / Matroska）。
            encArgs.Add("-f")
            ' 容器名。
            encArgs.Add(If(cfg.Matroska, "matroska", "mp4"))
            ' 输出到临时文件（同目录，稍后原子改名）。
            encArgs.Add(tempPath)

            ' 解码进程。
            Dim decoder As Process = Nothing
            ' 编码进程。
            Dim encoderProc As Process = Nothing
            ' 解码 stderr 异步读取任务（必须异步，否则管道满会死锁）。
            Dim decErrTask As Task(Of String) = Nothing
            ' 编码 stderr 异步读取任务。
            Dim encErrTask As Task(Of String) = Nothing
            ' 已写帧数（64 位，长视频不会溢出）。
            Dim frames As Long = 0
            ' 整个流水线包在 Try 里，异常路径必须回收进程。
            Try
                ' 报告“使用某编码器导出”。
                If progress IsNot Nothing Then
                    ' 期望帧数为 0 时用 1 占位。
                    progress.Invoke(0, Math.Max(1L, expected), $"使用 {encoder} 导出")
                End If
                ' 启动解码进程。
                decoder = Process.Start(Media.FfmpegTools.CreateStartInfo(ffmpeg, decArgs))
                ' 启动失败直接报错。
                If decoder Is Nothing Then Throw New ExportFailedException("无法启动解码进程")
                ' 启动编码进程。
                encoderProc = Process.Start(Media.FfmpegTools.CreateStartInfo(ffmpeg, encArgs))
                ' 启动失败直接报错。
                If encoderProc Is Nothing Then Throw New ExportFailedException("无法启动编码进程")
                ' 异步读走解码器 stderr：管道缓冲区只有 4KB，没人读会把 ffmpeg 卡死。
                decErrTask = decoder.StandardError.ReadToEndAsync()
                ' 异步读走编码器 stderr。
                encErrTask = encoderProc.StandardError.ReadToEndAsync()
                ' 原始帧来源流。
                Dim decOut As Stream = decoder.StandardOutput.BaseStream
                ' 字符画写入口。
                Dim encIn As Stream = encoderProc.StandardInput.BaseStream
                ' 复用读缓冲（长视频不反复分配）。
                Dim frame As Byte() = New Byte(gridBytes - 1) {}
                ' 上次报进度的时间戳（秒）。
                Dim lastReport As Double = 0
                ' 计时器：用于限频上报进度。
                Dim sw As Stopwatch = Stopwatch.StartNew()
                ' 逐帧循环。
                While True
                    ' 用户取消：立刻抛异常，由外层清理。
                    If cancel.IsCancellationRequested Then Throw New ExportCancelledException()
                    ' 读满一帧网格；读不满说明解码器 EOF（正常结束）或被中断。
                    If Not ReadExact(decOut, frame, gridBytes) Then Exit While
                    ' 编码器提前退出（参数错误 / 磁盘满）必须立刻发现，否则会一直往死管道写。
                    If encoderProc.HasExited Then
                        ' 带上编码器日志末尾便于定位。
                        Throw New ExportFailedException("编码器提前退出：" & TailOf(encErrTask))
                    End If
                    ' 渲染这一帧（ffmpeg 已缩好网格，直接格子渲染，不再做缩放）。
                    ' 之所以拿 RGB 字节而不是 Bitmap：编码器要的就是 RGB24，省掉位图往返更省 CPU。
                    Dim art As Byte() = Engine.XuMouAsciiEngine.Instance.RenderGridRgb(frame, columns, rows, cfg.FillBackground)
                    ' 渲染失败（理论上不会发生，参数已校验）按失败处理，避免写出坏帧。
                    ' 注意：一帧字符画的字节数是“位图尺寸” width*height*3，而不是网格的 cols*rows*3。
                    If art Is Nothing OrElse art.Length <> width * height * 3 Then
                        ' 尺寸不匹配说明参数算错，必须报错。
                        Throw New ExportFailedException("字符画渲染失败（输出尺寸不匹配）")
                    End If
                    ' 写管道：阻塞写入 = 背压，管道满时自动等待编码器消费，不会无限吃内存。
                    Try
                        ' 写一帧。
                        encIn.Write(art, 0, art.Length)
                        ' 每 8 帧 flush 一次，减少系统调用又不至于让编码器饿死。
                        If (frames And 7L) = 0 Then encIn.Flush()
                    Catch ioEx As IOException
                        ' 编码器被杀 / 崩溃时写管道会抛 IO 异常（BrokenPipe 的托管表现）。
                        Throw New ExportFailedException("写入编码器失败：" & TailOf(encErrTask))
                    End Try
                    ' 帧计数 +1。
                    frames += 1
                    ' 每 0.4 秒报一次进度，避免 UI 消息队列被刷爆。
                    Dim now As Double = sw.Elapsed.TotalSeconds
                    ' 距上次上报超过 0.4 秒才报。
                    If now - lastReport > 0.4 Then
                        ' 记录本次上报时间。
                        lastReport = now
                        ' 期望帧数为 0 时显示 “?”。
                        Dim showExpected As String = If(expected > 0, expected.ToString(CultureInfo.InvariantCulture), "?")
                        ' 上报进度（可能来自工作线程，界面会切回 UI 线程）。
                        If progress IsNot Nothing Then
                            ' 帧数 / 期望 / 提示文字。
                            progress.Invoke(frames, Math.Max(1L, expected), $"正在渲染第 {frames} / {showExpected} 帧")
                        End If
                    End If
                End While
                ' —— 校验 1：解码器必须正常退出 ——
                If Not decoder.WaitForExit(120000) Then
                    ' 120 秒还不退出说明卡死。
                    Throw New ExportFailedException("解码进程无响应（120 秒未退出）")
                End If
                ' 退出码非 0 说明解码中途出错（提前 EOF 也会体现在这里）。
                If decoder.ExitCode <> 0 Then
                    ' 带日志末尾。
                    Throw New ExportFailedException("视频解码失败：" & TailOf(decErrTask))
                End If
                ' —— 校验 2：帧数必须接近期望值（长视频截断的核心防线）——
                If expected > 0 AndAlso frames < expected * 0.98 Then
                    ' 明确报“导出中断”，绝不报“已完成”。
                    Throw New ExportFailedException(
                        $"导出中断：只得到 {frames} 帧，期望约 {expected} 帧（视频未导出完整）")
                End If
                ' 一帧都没有说明解码器完全没工作。
                If frames <= 0 Then
                    ' 报错。
                    Throw New ExportFailedException("解码器没有输出任何视频帧")
                End If
                ' 关闭编码器 stdin，通知它“没有更多帧了”，让它冲洗缓冲并写索引。
                Try
                    ' 先 flush。
                    encIn.Flush()
                    ' 再关闭。
                    encIn.Close()
                Catch ex As Exception
                    ' 关闭失败不影响后续校验（编码器可能已经退出）。
                End Try
                ' 等编码器收尾（长视频最后一次 flush 可能较慢，给 30 分钟）。
                If Not encoderProc.WaitForExit(1800000) Then
                    ' 超时视为失败。
                    Throw New ExportFailedException("编码进程超时未完成")
                End If
                ' 编码器退出码非 0 说明编码失败。
                If encoderProc.ExitCode <> 0 Then
                    ' 带日志末尾。
                    Throw New ExportFailedException("视频编码失败：" & TailOf(encErrTask))
                End If
                ' —— 校验 3：文件必须真的写出来了且不是空壳 ——
                If Not File.Exists(tempPath) OrElse New FileInfo(tempPath).Length < 1024 Then
                    ' 没有有效产物。
                    Throw New ExportFailedException("编码器没有生成有效的输出文件")
                End If
                ' —— 校验 4：再读一次产物时长，与“写入帧数 / 帧率”比对（容差 1.5%，至少 0.5 秒）——
                Dim produced As Media.MediaInfo = Media.MediaProbe.Probe(tempPath)
                ' 按写入帧数算的应有长度（秒）。
                Dim want As Double = frames / CDbl(fps)
                ' 产物时长已知才校验。
                If produced.Duration > 0 Then
                    ' 容差：1.5% 与 0.5 秒取大者（短视频也不会因为容器对齐误差误判）。
                    Dim tol As Double = Math.Max(0.5, want * 0.015)
                    ' 偏差超过容差就判失败。
                    If Math.Abs(produced.Duration - want) > tol Then
                        ' 报“时长异常”，不允许报成功。
                        Throw New ExportFailedException(
                            $"导出结果时长异常：{produced.Duration:0.00}s，应为 {want:0.00}s")
                    End If
                End If
                ' 与源视频时长再比一次（源 60 分钟只导出 20 分钟这类问题一定会被抓到）。
                If info.Duration > 0 AndAlso produced.Duration > 0 Then
                    ' 源时长容差：1.5% 与 0.75 秒取大者。
                    Dim tolSrc As Double = Math.Max(0.75, info.Duration * 0.015)
                    ' 偏差超限即失败。
                    If Math.Abs(produced.Duration - info.Duration) > tolSrc Then
                        ' 报“时长不一致”。
                        Throw New ExportFailedException(
                            $"导出结果与源视频时长不一致：产物 {produced.Duration:0.00}s，源 {info.Duration:0.00}s")
                    End If
                End If
                ' —— 校验 5：原子改名到目标名；同名自动加序号，绝不覆盖 ——
                Dim target As String = UniquePath(System.IO.Path.GetFullPath(cfg.OutputPath))
                ' 同卷改名是原子操作（不会出现“半个文件”的中间状态）。
                File.Move(tempPath, target)
                ' 报 100% 完成。
                If progress IsNot Nothing Then
                    ' 已写帧数 = 期望帧数 = frames。
                    progress.Invoke(frames, Math.Max(1L, frames), $"导出完成，共 {frames} 帧")
                End If
                ' 组装返回结果。
                Dim result As New ExportResult()
                ' 实际使用的编码器。
                result.Encoder = encoder
                ' 帧数。
                result.Frames = frames
                ' 最终路径（可能带 _1）。
                result.TargetPath = target
                ' 返回。
                Return result
            Catch ex As ExportCancelledException
                ' 取消：杀两个子进程（临时文件由外层 Finally 删除）。
                Media.FfmpegTools.Kill(decoder)
                ' 杀编码进程。
                Media.FfmpegTools.Kill(encoderProc)
                ' 继续上抛，界面提示“已取消”。
                Throw
            Catch ex As ExportFailedException
                ' 失败：杀进程并删除残缺临时文件，绝不把半成品留在磁盘上。
                Media.FfmpegTools.Kill(decoder)
                ' 杀编码进程。
                Media.FfmpegTools.Kill(encoderProc)
                ' 删临时文件。
                TryDelete(tempPath)
                ' 上抛真实原因。
                Throw
            Finally
                ' 无论如何都回收进程，避免 ffmpeg 残留占 CPU。
                Media.FfmpegTools.Kill(encoderProc)
                ' 再回收解码进程。
                Media.FfmpegTools.Kill(decoder)
            End Try
        End Function

        ''' <summary>从流里精确读取 count 字节；EOF 返回 False（说明解码器结束了）。</summary>
        Private Shared Function ReadExact(stream As Stream, buf As Byte(), count As Integer) As Boolean
            ' 已读字节数。
            Dim off As Integer = 0
            ' 循环直到读满。
            While off < count
                ' 本次读到的字节数。
                Dim n As Integer
                ' 进程被杀导致管道断开时也会抛 IO 异常，统一按 EOF 处理。
                Try
                    ' 阻塞读。
                    n = stream.Read(buf, off, count - off)
                Catch ioEx As IOException
                    ' 管道断开 → 当作结束。
                    Return False
                End Try
                ' 读不到 → EOF。
                If n <= 0 Then Return False
                ' 累加。
                off += n
            End While
            ' 读满一帧。
            Return True
        End Function

        ''' <summary>读异步 stderr 任务的末尾内容，作为错误详情。</summary>
        Private Shared Function TailOf(task As Task(Of String), Optional limit As Integer = 600) As String
            ' 取结果失败也不影响主错误信息。
            Try
                ' 任务不存在或还没完成时给通用描述（避免卡在这里等）。
                If task Is Nothing OrElse Not task.IsCompleted Then Return "无详细信息"
                ' 取全部文本并去首尾空白。
                Dim text As String = task.GetAwaiter().GetResult().Trim()
                ' 空文本同样当成无信息。
                If text.Length = 0 Then Return "无详细信息"
                ' 只取末尾 limit 个字符。
                If text.Length <= limit Then Return text
                ' 截取末尾。
                Return text.Substring(text.Length - limit)
            Catch ex As Exception
                ' 读取失败。
                Return "无详细信息"
            End Try
        End Function

        ''' <summary>删除文件，任何异常都吞掉（清理失败不应掩盖真正的错误）。</summary>
        Private Shared Sub TryDelete(path As String)
            ' 文件被占用时删不掉，留给用户手动清理。
            Try
                ' 存在才删。
                If Not String.IsNullOrEmpty(path) AndAlso File.Exists(path) Then File.Delete(path)
            Catch ex As Exception
                ' 忽略删除失败。
            End Try
        End Sub

    End Class

End Namespace
