' 徐某媒体探测与编码器选择（VB.NET 版）。
' 职责：读视频分辨率 / 时长 / 有无音轨；实测某个硬件编码器是否真的能初始化；把质量档翻译成参数。
' 为什么需要“实测编码器”：NVENC / QSV / AMF 常常出现在 `ffmpeg -encoders` 列表里，
' 但机器没有对应显卡、驱动版本不对时初始化照样失败——只有真编一帧才能确定要不要回退 CPU。
' 用到的知识：ffprobe 的 JSON 输出（System.Text.Json）、rotation side_data（手机竖拍视频）、
' 以及 ffmpeg 的 lavfi 虚拟输入（不落盘生成测试帧）。

Imports System
Imports System.Collections.Generic
Imports System.Globalization
Imports System.IO
Imports System.Text.Json
Imports System.Text.RegularExpressions

Namespace XuMouAscii.Media

    ''' <summary>
    ''' 视频基本信息。Duration = 0 表示时长未知（例如流式输入），
    ''' Width / Height = 0 表示没有可用的视频流。
    ''' </summary>
    Public NotInheritable Class MediaInfo

        ' 显示宽度（已按旋转角交换过宽高）。
        Public Property Width As Integer = 0
        ' 显示高度。
        Public Property Height As Integer = 0
        ' 时长（秒），未知为 0。
        Public Property Duration As Double = 0
        ' 是否含音频流（决定导出时保留音频、播放时是否起 ffplay）。
        Public Property HasAudio As Boolean = False

        ' 错误描述（注意 VB 里 Error 是保留字，所以属性名用 ErrorMessage）。
        Public Property ErrorMessage As String = String.Empty

        ''' <summary>是否读取成功（有合法分辨率即视为成功）。</summary>
        Public ReadOnly Property Ok As Boolean
            Get
                ' 宽高都大于 0 才算有效视频。
                Return Width > 0 AndAlso Height > 0
            End Get
        End Property

        ''' <summary>给状态栏用的一行摘要。</summary>
        Public ReadOnly Property Summary As String
            Get
                ' 成功时给出分辨率 / 时长 / 音轨信息。
                If Ok Then
                    ' 音轨描述。
                    Dim audio As String = If(HasAudio, "含音轨", "无音轨")
                    ' 拼成一行。
                    Return $"{Width}×{Height} · {Duration:0.00}s · {audio}"
                End If
                ' 失败时给出原因。
                Return "无法读取媒体信息：" & ErrorMessage
            End Get
        End Property

    End Class

    ''' <summary>媒体探测与编码器工具（纯静态，无状态）。</summary>
    Public NotInheritable Class MediaProbe

        ' 私有构造：纯静态工具类，禁止实例化。
        Private Sub New()
        End Sub

        ' 统一的 ffmpeg 静默参数：不打印 banner、不从 stdin 读命令（防止后台等待按键）。
        Public Shared ReadOnly BaseFlags As String() = {"-hide_banner", "-nostdin"}

        ''' <summary>探测媒体信息：优先 ffprobe（JSON 稳定），失败再用 `ffmpeg -i` 文本兜底。</summary>
        Public Shared Function Probe(path As String, Optional timeoutMs As Integer = 30000) As MediaInfo
            ' 文件不存在直接返回错误，避免 ffmpeg 白跑一趟。
            If String.IsNullOrWhiteSpace(path) OrElse Not File.Exists(path) Then
                ' 构造失败结果。
                Dim bad As New MediaInfo()
                ' 写入原因。
                bad.ErrorMessage = "文件不存在：" & path
                ' 返回。
                Return bad
            End If
            ' 定位 ffmpeg / ffprobe。
            Dim ffmpeg As String = FfmpegTools.FindFfmpeg()
            ' ffprobe 优先取 ffmpeg 同目录的版本。
            Dim ffprobe As String = FfmpegTools.FindFfprobe(ffmpeg)
            ' ffprobe 可用就走 JSON 路径。
            If ffprobe.Length > 0 Then
                ' 一次拿到流类型、宽高、时长、旋转 side_data。
                Dim r = FfmpegTools.Run(ffprobe, {
                    "-v", "error",
                    "-show_entries",
                    "stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration",
                    "-of", "json",
                    System.IO.Path.GetFullPath(path)
                }, timeoutMs)
                ' 退出码 0 且拿到输出才解析。
                If r.Code = 0 AndAlso r.StdOut.Length > 0 Then
                    ' 解析 JSON（失败返回 Nothing，交给 ffmpeg 兜底）。
                    Dim info As MediaInfo = ParseFfprobeJson(r.StdOut)
                    ' 解析成功直接返回。
                    If info IsNot Nothing Then Return info
                End If
            End If
            ' ffprobe 不可用或解析失败：用 ffmpeg -i 兜底。
            If ffmpeg.Length > 0 Then
                ' 只读输入时退出码必然非 0，能否解析出信息才是判据。
                Dim r = FfmpegTools.Run(ffmpeg, Combine(BaseFlags, {
                    "-v", "info", "-i", System.IO.Path.GetFullPath(path)
                }), timeoutMs)
                ' ffmpeg 把媒体信息打印在 stderr 上（stdout 也拼上，双保险）。
                Dim info As MediaInfo = ParseFfmpegInfo(r.StdErr & r.StdOut)
                ' 解析到分辨率就算成功。
                If info.Ok Then Return info
                ' 没解析到又没错误描述时补一句。
                If info.ErrorMessage.Length = 0 Then info.ErrorMessage = "无法解析视频信息"
                ' 返回失败结果。
                Return info
            End If
            ' 两个工具都没有：明确报错（界面会引导用户手动定位）。
            Dim none As New MediaInfo()
            ' 错误描述。
            none.ErrorMessage = "未找到可用的 ffmpeg / ffprobe"
            ' 返回。
            Return none
        End Function

        ''' <summary>解析 ffprobe 的 JSON；结构不符或解析异常返回 Nothing（交给 ffmpeg 兜底）。</summary>
        Public Shared Function ParseFfprobeJson(json As String) As MediaInfo
            ' 解析异常一律返回 Nothing，让上层走文本兜底。
            Try
                ' JsonDocument 是轻量只读 DOM，适合一次性解析。
                Using doc As JsonDocument = JsonDocument.Parse(json)
                    ' 结果对象。
                    Dim info As New MediaInfo()
                    ' format.duration 通常最准，优先取它。
                    Dim fmt As JsonElement = Nothing
                    ' 先拿到 format 节点。
                    If doc.RootElement.TryGetProperty("format", fmt) Then
                        ' 再取 duration 子节点。
                        Dim fd As JsonElement = Nothing
                        ' duration 可能是字符串（ffprobe 的 JSON 习惯）。
                        If fmt.TryGetProperty("duration", fd) AndAlso fd.ValueKind = JsonValueKind.String Then
                            ' 用不变区域解析，避免中文系统的逗号小数点干扰。
                            Dim d0 As Double = 0
                            ' 解析成功才写入。
                            If Double.TryParse(fd.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, d0) Then
                                ' 记录总时长。
                                info.Duration = d0
                            End If
                        End If
                    End If
                    ' 是否已找到第一条视频流。
                    Dim foundVideo As Boolean = False
                    ' 旋转角度（手机竖拍视频常见）。
                    Dim rotation As Integer = 0
                    ' 流数组节点。
                    Dim streams As JsonElement = Nothing
                    ' 只有 streams 是数组才遍历。
                    If doc.RootElement.TryGetProperty("streams", streams) AndAlso
                       streams.ValueKind = JsonValueKind.Array Then
                        ' 逐条流处理。
                        For Each s As JsonElement In streams.EnumerateArray()
                            ' 取流类型（codec_type）。
                            Dim ct As JsonElement = Nothing
                            ' 类型字段缺失时按空串处理。
                            Dim typeName As String = ""
                            ' 取得到就赋值。
                            If s.TryGetProperty("codec_type", ct) Then typeName = If(ct.GetString(), "")
                            ' 音频流：只标记存在，不做其它处理。
                            If typeName = "audio" Then
                                ' 标记含音轨。
                                info.HasAudio = True
                                ' 继续看下一条。
                                Continue For
                            End If
                            ' 非视频流或已经不是第一条视频流：跳过。
                            If typeName <> "video" OrElse foundVideo Then Continue For
                            ' 标记已找到视频流。
                            foundVideo = True
                            ' 宽（整数）。
                            Dim w As JsonElement = Nothing
                            ' 字段存在且是数字才取。
                            If s.TryGetProperty("width", w) AndAlso w.ValueKind = JsonValueKind.Number Then
                                ' 记录宽。
                                info.Width = w.GetInt32()
                            End If
                            ' 高（整数）。
                            Dim h As JsonElement = Nothing
                            ' 字段存在且是数字才取。
                            If s.TryGetProperty("height", h) AndAlso h.ValueKind = JsonValueKind.Number Then
                                ' 记录高。
                                info.Height = h.GetInt32()
                            End If
                            ' format 里没有时长时，用流时长补。
                            If info.Duration <= 0 Then
                                ' 流时长节点。
                                Dim sd As JsonElement = Nothing
                                ' 只有字符串形态才尝试解析。
                                If s.TryGetProperty("duration", sd) AndAlso sd.ValueKind = JsonValueKind.String Then
                                    ' 解析结果。
                                    Dim d1 As Double = 0
                                    ' 解析成功即写入。
                                    If Double.TryParse(sd.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, d1) Then
                                        ' 记录流时长。
                                        info.Duration = d1
                                    End If
                                End If
                            End If
                            ' 旧字段 tags.rotate（ffmpeg 4 及更早版本）。
                            Dim tags As JsonElement = Nothing
                            ' tags 存在才看。
                            If s.TryGetProperty("tags", tags) Then
                                ' rotate 子节点。
                                Dim rot As JsonElement = Nothing
                                ' 存在且是字符串才解析。
                                If tags.TryGetProperty("rotate", rot) AndAlso rot.ValueKind = JsonValueKind.String Then
                                    ' 解析角度。
                                    Dim rv As Double = 0
                                    ' 成功则四舍五入成整数。
                                    If Double.TryParse(rot.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, rv) Then
                                        ' 记录旋转角。
                                        rotation = CInt(Math.Round(rv))
                                    End If
                                End If
                            End If
                            ' 新字段 side_data_list[].rotation（ffmpeg 5+ 用这个）。
                            Dim sides As JsonElement = Nothing
                            ' 存在且是数组才遍历。
                            If s.TryGetProperty("side_data_list", sides) AndAlso sides.ValueKind = JsonValueKind.Array Then
                                ' 逐条 side_data。
                                For Each sdItem As JsonElement In sides.EnumerateArray()
                                    ' rotation 子节点。
                                    Dim rn As JsonElement = Nothing
                                    ' 数字形态才取（新版 ffprobe 输出的是数字）。
                                    If sdItem.TryGetProperty("rotation", rn) AndAlso rn.ValueKind = JsonValueKind.Number Then
                                        ' 记录旋转角。
                                        rotation = CInt(Math.Round(rn.GetDouble()))
                                    End If
                                Next
                            End If
                        Next
                    End If
                    ' 把角度规整到 0~359。
                    Dim norm As Integer = ((rotation Mod 360) + 360) Mod 360
                    ' 旋转 90/270 度：显示时宽高互换，否则字符画会横过来。
                    If norm = 90 OrElse norm = 270 Then
                        ' 交换宽高。
                        Dim t As Integer = info.Width
                        ' 宽取原来的高。
                        info.Width = info.Height
                        ' 高取原来的宽。
                        info.Height = t
                    End If
                    ' 没有视频流或没有宽高：判为失败。
                    If Not foundVideo OrElse info.Width <= 0 OrElse info.Height <= 0 Then
                        ' 写明原因。
                        info.ErrorMessage = "文件中没有可用的视频流"
                    End If
                    ' 返回解析结果。
                    Return info
                End Using
            Catch ex As Exception
                ' JSON 结构不符 / 截断：返回 Nothing 让上层用 ffmpeg 文本兜底。
                Return Nothing
            End Try
        End Function

        ''' <summary>没有 ffprobe 时，从 `ffmpeg -i` 的文本里解析分辨率、时长、音频。</summary>
        Public Shared Function ParseFfmpegInfo(text As String) As MediaInfo
            ' 结果对象。
            Dim info As New MediaInfo()
            ' Duration: 00:01:23.45 —— 时:分:秒.百分秒。
            Dim m As Match = Regex.Match(text, "Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)")
            ' 匹配成功才换算。
            If m.Success Then
                ' 秒数（兼容某些本地化输出把小数点写成逗号）。
                Dim sec As Double = Double.Parse(m.Groups(3).Value.Replace(","c, "."c), CultureInfo.InvariantCulture)
                ' 总时长 = 小时×3600 + 分钟×60 + 秒。
                info.Duration = Integer.Parse(m.Groups(1).Value) * 3600 + Integer.Parse(m.Groups(2).Value) * 60 + sec
            End If
            ' 是否已找到第一条视频流。
            Dim foundVideo As Boolean = False
            ' 逐行扫描流信息（ffmpeg 的流列表是一行一条）。
            For Each rawLine As String In text.Split(ControlChars.Lf)
                ' 去掉首尾空白。
                Dim line As String = rawLine.Trim()
                ' 出现 Audio: 说明有音轨。
                If line.Contains("Audio:") Then info.HasAudio = True
                ' 只看第一条非封面图的视频流。
                If Not foundVideo AndAlso line.Contains("Video:") AndAlso Not line.Contains("attached pic") Then
                    ' 标记已找到。
                    foundVideo = True
                    ' 形如 1920x1080 或 3840x2160 [SAR 1:1 DAR 16:9]。
                    Dim sm As Match = Regex.Match(line, "(\d{2,5})x(\d{2,5})")
                    ' 匹配成功才取值。
                    If sm.Success Then
                        ' 宽。
                        info.Width = Integer.Parse(sm.Groups(1).Value)
                        ' 高。
                        info.Height = Integer.Parse(sm.Groups(2).Value)
                    End If
                End If
            Next
            ' 旋转信息：rotation of -90 / 90。
            Dim rotM As Match = Regex.Match(text, "rotation\s+of\s+(-?\d+)")
            ' 匹配成功才处理。
            If rotM.Success Then
                ' 规整到 0~359。
                Dim deg As Integer = ((Integer.Parse(rotM.Groups(1).Value) Mod 360) + 360) Mod 360
                ' 90/270 度需要交换宽高。
                If deg = 90 OrElse deg = 270 Then
                    ' 临时保存宽。
                    Dim t As Integer = info.Width
                    ' 宽取高。
                    info.Width = info.Height
                    ' 高取宽。
                    info.Height = t
                End If
            End If
            ' 没找到视频流时给出错误描述。
            If Not foundVideo OrElse info.Width <= 0 OrElse info.Height <= 0 Then
                ' 写明原因。
                info.ErrorMessage = "文件中没有可用的视频流"
            End If
            ' 返回解析结果。
            Return info
        End Function

        ''' <summary>
        ''' 用 1 帧黑画面实测编码器是否真的可用（比查 `-encoders` 列表可靠得多）。
        ''' 参数 width/height 用真实输出尺寸，某些硬件编码器对分辨率下限与偶数对齐有要求。
        ''' </summary>
        Public Shared Function ProbeEncoder(ffmpeg As String, encoder As String,
                                           width As Integer, height As Integer) As Boolean
            ' 编码器名是占位 / 空则直接失败，避免白跑子进程。
            If String.IsNullOrEmpty(encoder) OrElse encoder.StartsWith("__", StringComparison.Ordinal) Then Return False
            ' 分辨率下限 2，且硬件编码器通常要求偶数（& ~1 等于清掉最低位）。
            Dim w As Integer = Math.Max(2, width And Not 1)
            ' 高度同样处理。
            Dim h As Integer = Math.Max(2, height And Not 1)
            ' lavfi 虚拟输入：0.1 秒黑帧，不落盘，编码成功即视为可用。
            Dim r = FfmpegTools.Run(ffmpeg, Combine(BaseFlags, {
                "-v", "error",
                "-f", "lavfi", "-i", $"color=c=black:s={w}x{h}:r=1:d=0.1",
                "-frames:v", "1",
                "-c:v", encoder,
                "-pix_fmt", "yuv420p",
                "-f", "null", "-"
            }), 20000)
            ' 退出码 0 = 可用。
            Return r.Code = 0
        End Function

        ''' <summary>按“用户偏好 → 硬件 → CPU”给出编码器候选顺序（自动去重、保持顺序）。</summary>
        Public Shared Function EncoderCandidates(pref As String, hevc As Boolean) As List(Of String)
            ' HEVC 用 hevc_ 前缀，H.264 用 h264_ 前缀。
            Dim prefix As String = If(hevc, "hevc_", "h264_")
            ' CPU 编码器：libx264 / libx265。
            Dim cpu As String = If(hevc, "libx265", "libx264")
            ' 统一成小写便于比较；空值按 auto 处理。
            Dim p As String = If(pref, "auto").Trim().ToLowerInvariant()
            ' 空串也当 auto。
            If p.Length = 0 Then p = "auto"
            ' 候选列表。
            Dim list As New List(Of String)
            ' 用户没强制 CPU 才考虑硬件。
            If p <> "cpu" Then
                ' 自动模式全部尝试。
                Dim autoMode As Boolean = (p = "auto")
                ' NVIDIA NVENC。
                If autoMode OrElse p = "nvenc" Then list.Add(prefix & "nvenc")
                ' Intel QuickSync。
                If autoMode OrElse p = "qsv" Then list.Add(prefix & "qsv")
                ' AMD AMF。
                If autoMode OrElse p = "amf" Then list.Add(prefix & "amf")
            End If
            ' 兜底 CPU 一定在最后（GPU 全都不可用时仍能导出）。
            list.Add(cpu)
            ' 已出现过的编码器（忽略大小写）。
            Dim seen As New HashSet(Of String)(StringComparer.OrdinalIgnoreCase)
            ' 去重后的结果。
            Dim result As New List(Of String)
            ' 逐个检查。
            For Each e As String In list
                ' 没出现过才加入。
                If seen.Add(e) Then result.Add(e)
            Next
            ' 返回候选列表。
            Return result
        End Function

        ''' <summary>把 0/1/2 三档质量翻译成 CRF（CPU）或码率（硬件编码器）参数。</summary>
        Public Shared Function QualityArgs(encoder As String, quality As Integer) As List(Of String)
            ' 质量档钳制到 0~2（0 最高，2 最小）。
            Dim q As Integer = quality
            ' 下限钳制。
            If q < 0 Then q = 0
            ' 上限钳制。
            If q > 2 Then q = 2
            ' 参数列表。
            Dim args As New List(Of String)
            ' CPU 编码器（libx264 / libx265）用恒定质量 CRF。
            If encoder.StartsWith("libx", StringComparison.OrdinalIgnoreCase) Then
                ' H.265 同画质 CRF 要比 H.264 高一些，这里分别取值。
                Dim crf As Integer
                ' 判断具体编码器。
                If encoder.Equals("libx265", StringComparison.OrdinalIgnoreCase) Then
                    ' libx265 的三档 CRF 表（0 高画质 / 1 中等 / 2 小体积）。
                    Dim crf265 As Integer() = {20, 26, 30}
                    ' 按质量档取值。
                    crf = crf265(q)
                Else
                    ' libx264 的三档 CRF 表（H.264 同画质数值要比 H.265 低 2~5）。
                    Dim crf264 As Integer() = {18, 23, 28}
                    ' 按质量档取值。
                    crf = crf264(q)
                End If
                ' 中等 preset：速度与体积平衡（长视频也不至于太慢）。
                args.Add("-preset")
                ' preset 值。
                args.Add("medium")
                ' CRF 参数名。
                args.Add("-crf")
                ' CRF 数值。
                args.Add(crf.ToString(CultureInfo.InvariantCulture))
            Else
                ' 硬件编码器统一用码率，兼容性最好（不同厂商的 CRF 语义不一致）。
                Dim bitrates As String() = {"10M", "6M", "3M"}
                ' 按质量档取码率。
                Dim br As String = bitrates(q)
                ' 码率参数名。
                args.Add("-b:v")
                ' 码率值。
                args.Add(br)
            End If
            ' 返回参数列表。
            Return args
        End Function

        ''' <summary>把两个字符串数组合并成一个（“基础参数 + 具体参数”）。</summary>
        Public Shared Function Combine(a As String(), b As String()) As String()
            ' 结果数组长度为两段之和。
            Dim r As String() = New String(a.Length + b.Length - 1) {}
            ' 拷前段。
            Array.Copy(a, 0, r, 0, a.Length)
            ' 拷后段。
            Array.Copy(b, 0, r, a.Length, b.Length)
            ' 返回合并结果。
            Return r
        End Function

    End Class

End Namespace
