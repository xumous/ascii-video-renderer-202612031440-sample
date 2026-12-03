' 徐某 ASCII 视频工坊 · Visual Basic .NET 核心引擎
' 职责：FFmpeg 定位与自举、媒体探测、字符画渲染、文本导出、健壮的长视频导出。
' 与其它语言版本共用同一套 4×8 字符格与 48 级梯度算法，画面逐像素一致。
Imports System
Imports System.Collections.Generic
Imports System.Diagnostics
Imports System.Drawing
Imports System.Drawing.Imaging
Imports System.Globalization
Imports System.IO
Imports System.IO.Compression
Imports System.Linq
Imports System.Reflection
Imports System.Runtime.InteropServices
Imports System.Text
Imports System.Text.RegularExpressions
Imports System.Threading

Namespace XyxAscii ' 命名空间（徐某）
    ''' <summary>媒体元信息。</summary>
    Public Class MediaInfo ' 元信息
        Public Width As Integer ' 宽
        Public Height As Integer ' 高
        Public Duration As Double ' 时长
        Public HasAudio As Boolean ' 音频
        Public [Error] As String = "" ' 错误
    End Class

    ''' <summary>导出参数。</summary>
    Public Class ExportConfig ' 配置
        Public Input As String = "" ' 源
        Public Output As String = "" ' 目标
        Public Ffmpeg As String = "" ' 工具
        Public Columns As Integer = 300 ' 列
        Public Fps As Integer = 24 ' 帧率
        Public Encoder As String = "auto" ' 编码器
        Public Hevc As Boolean ' HEVC
        Public Quality As Integer = 1 ' 质量
        Public Fill As Boolean = True ' 背景
        Public Mkv As Boolean ' MKV
        Public Audio As Boolean = True ' 音频
    End Class

    ''' <summary>徐某 ASCII 引擎。</summary>
    Public Module XuEngine ' 核心模块
        Public Const CellW As Integer = 4 ' 字符格宽
        Public Const CellH As Integer = 8 ' 字符格高
        Public Const MinCols As Integer = 10 ' 最少列
        Public Const MaxCols As Integer = 800 ' 最多列
        Public Const MinFps As Integer = 1 ' 最低帧率
        Public Const MaxFps As Integer = 60 ' 最高帧率

        ''' <summary>exe 所在目录。</summary>
        Public ReadOnly Property AppDir As String ' 程序目录
            Get
                Return IO.Path.GetDirectoryName(Process.GetCurrentProcess().MainModule.FileName) ' 进程路径
            End Get
        End Property

        ''' <summary>内置工具释放目录（exe 同级）。</summary>
        Public ReadOnly Property RuntimeDir As String ' 运行时目录
            Get
                Dim d = IO.Path.Combine(AppDir, "XyxAscii_vb_runtime") ' 唯一名
                Directory.CreateDirectory(d) ' 建目录
                Return d ' 返回
            End Get
        End Property

        ''' <summary>把内嵌的 ffmpeg/ffplay 解压到运行时目录。</summary>
        Public Sub EnsureBundledTools() ' 自举
            For Each name In New String() {"ffmpeg", "ffplay"} ' 两个工具
                Dim target = IO.Path.Combine(RuntimeDir, name & ".exe") ' 目标
                If File.Exists(target) AndAlso New FileInfo(target).Length > 1048576 Then Continue For ' 已存在
                Try ' 解压
                    Dim asm = Assembly.GetExecutingAssembly() ' 程序集
                    Using s = asm.GetManifestResourceStream(name & ".gz") ' 资源
                        If s Is Nothing Then Continue For ' 没有内置
                        Using gz = New GZipStream(s, CompressionMode.Decompress) ' 解压
                            Using fs = New FileStream(target, FileMode.Create, FileAccess.Write, FileShare.None) ' 输出
                                gz.CopyTo(fs) ' 拷贝
                            End Using
                        End Using
                    End Using
                Catch ' 忽略解压失败（可退回系统 ffmpeg）
                End Try
            Next
        End Sub

        ''' <summary>定位 ffmpeg。</summary>
        Public Function FindFfmpeg() As String ' 查找
            Dim envPath = If(Environment.GetEnvironmentVariable("XYX_FFMPEG"), "").Trim().Trim(""""c) ' 环境变量
            If File.Exists(envPath) Then Return envPath ' 有效
            EnsureBundledTools() ' 释放内置
            Dim cands = New List(Of String) From {IO.Path.Combine(RuntimeDir, "ffmpeg.exe"), IO.Path.Combine(AppDir, "ffmpeg.exe"),
                IO.Path.Combine(AppDir, "ffmpeg", "bin", "ffmpeg.exe"), "C:\ffmpeg\bin\ffmpeg.exe"} ' 候选
            For Each c In cands ' 遍历
                If File.Exists(c) Then Return c ' 命中
            Next
            Dim pathVar = If(Environment.GetEnvironmentVariable("PATH"), "") ' PATH
            For Each d In pathVar.Split(IO.Path.PathSeparator) ' 遍历
                Try ' 路径可能非法
                    Dim p = IO.Path.Combine(d.Trim(), "ffmpeg.exe") ' 候选
                    If File.Exists(p) Then Return p ' 命中
                Catch
                End Try
            Next
            Return "" ' 未找到
        End Function

        ''' <summary>查找 ffplay。</summary>
        Public Function FindFfplay() As String ' 查找
            EnsureBundledTools() ' 释放
            Dim p = IO.Path.Combine(RuntimeDir, "ffplay.exe") ' 内置
            If File.Exists(p) Then Return p ' 命中
            Dim ff = FindFfmpeg() ' 同目录
            If ff.Length > 0 Then ' 有 ffmpeg
                Dim sib = IO.Path.Combine(IO.Path.GetDirectoryName(ff), "ffplay.exe") ' 同目录
                If File.Exists(sib) Then Return sib ' 命中
            End If
            Return "" ' 没有
        End Function

        ''' <summary>运行进程并收集输出。</summary>
        Private Function Run(exe As String, args As IEnumerable(Of String), timeoutMs As Integer) As Tuple(Of Integer, String, String) ' 运行
            Dim psi = New ProcessStartInfo(exe) With {.UseShellExecute = False, .CreateNoWindow = True,
                .RedirectStandardOutput = True, .RedirectStandardError = True, .StandardOutputEncoding = Encoding.UTF8,
                .StandardErrorEncoding = Encoding.UTF8} ' 启动信息
            For Each a In args ' 参数
                psi.ArgumentList.Add(a) ' 添加
            Next
            Try ' 启动
                Using p = Process.Start(psi) ' 启动
                    Dim o = p.StandardOutput.ReadToEnd() ' 输出
                    Dim e = p.StandardError.ReadToEnd() ' 错误
                    If Not p.WaitForExit(timeoutMs) Then p.Kill(True) ' 超时
                    Return Tuple.Create(If(p.HasExited, p.ExitCode, -1), o, e) ' 返回
                End Using
            Catch ex As Exception ' 失败
                Return Tuple.Create(-1, "", ex.Message) ' 返回
            End Try
        End Function

        ''' <summary>探测媒体（统一用 ffmpeg -i 文本，兼容只有 ffmpeg 的机器）。</summary>
        Public Function Probe(file As String) As MediaInfo ' 探测
            Dim info = New MediaInfo() ' 结果
            Dim ff = FindFfmpeg() ' 工具
            If ff.Length = 0 Then info.Error = "未找到 ffmpeg" : Return info ' 没有工具
            Dim r = Run(ff, New String() {"-hide_banner", "-nostdin", "-i", file}, 25000) ' 只读
            Dim text = r.Item3 ' stderr
            Dim dm = Regex.Match(text, "Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)") ' 时长
            If dm.Success Then ' 解析
                info.Duration = Integer.Parse(dm.Groups(1).Value) * 3600 + Integer.Parse(dm.Groups(2).Value) * 60 +
                    Double.Parse(dm.Groups(3).Value.Replace(","c, "."c), CultureInfo.InvariantCulture) ' 秒
            End If
            info.HasAudio = text.Contains("Audio:") ' 音频
            For Each line In text.Split(ControlChars.Lf) ' 找视频流
                If line.Contains("Video:") AndAlso Not line.Contains("attached pic") Then ' 跳过封面
                    Dim sm = Regex.Match(line, "(\d{2,5})x(\d{2,5})(?=[\s,\[(]|$)") ' 分辨率
                    If sm.Success Then ' 命中
                        info.Width = Integer.Parse(sm.Groups(1).Value) ' 宽
                        info.Height = Integer.Parse(sm.Groups(2).Value) ' 高
                        Exit For ' 只取第一条
                    End If
                End If
            Next
            Dim rm = Regex.Match(text, "rotation\s+of\s+(-?\d+(?:\.\d+)?)\s+degrees") ' 旋转
            If rm.Success AndAlso Math.Abs(Math.Round(Double.Parse(rm.Groups(1).Value, CultureInfo.InvariantCulture))) Mod 180 <> 0 Then ' 90/270
                Dim t = info.Width : info.Width = info.Height : info.Height = t ' 交换
            End If
            If info.Width <= 0 Then info.Error = "文件中没有可用的视频流" ' 失败
            Return info ' 返回
        End Function

        ''' <summary>按比例算行数。</summary>
        Public Function CellRows(w As Integer, h As Integer, cols As Integer) As Integer ' 行数
            w = Math.Max(1, w) : h = Math.Max(1, h) ' 防零
            cols = Math.Max(MinCols, Math.Min(MaxCols, cols)) ' 夹紧
            Return Math.Max(1, CInt(Math.Round(cols * CDbl(h) * CellW / (w * CDbl(CellH))))) ' 公式
        End Function

        ''' <summary>颜色缩放（保持色相）。</summary>
        Private Sub ScaleColor(r As Integer, g As Integer, b As Integer, targetY As Double, ByRef orr As Integer, ByRef ogg As Integer, ByRef obb As Integer) ' 颜色
            Dim y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0 ' 亮度
            If y < 0.000001 Then orr = 0 : ogg = 0 : obb = 0 : Return ' 纯黑
            Dim s = targetY / y ' 系数
            Dim rr = r * s, gg = g * s, bb = b * s ' 缩放
            Dim peak = Math.Max(rr, Math.Max(gg, bb)) ' 峰值
            If peak > 255 Then Dim k = 255.0 / peak : rr *= k : gg *= k : bb *= k ' 压回
            orr = Math.Max(0, Math.Min(255, CInt(Math.Round(rr)))) ' R
            ogg = Math.Max(0, Math.Min(255, CInt(Math.Round(gg)))) ' G
            obb = Math.Max(0, Math.Min(255, CInt(Math.Round(bb)))) ' B
        End Sub

        ''' <summary>渲染网格为位图。</summary>
        Public Function Render(rgb As Byte(), cols As Integer, rows As Integer, fill As Boolean) As Bitmap ' 渲染
            Dim W = cols * CellW, H = rows * CellH ' 尺寸
            Dim bmp = New Bitmap(W, H, PixelFormat.Format32bppRgb) ' 位图
            Dim data = bmp.LockBits(New Rectangle(0, 0, W, H), ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb) ' 锁定
            Dim px(W * H - 1) As Integer ' 像素
            For cy = 0 To rows - 1 ' 逐格行
                For cx = 0 To cols - 1 ' 逐格列
                    Dim si = (cy * cols + cx) * 3 ' 下标
                    Dim r = CInt(rgb(si)), g = CInt(rgb(si + 1)), b = CInt(rgb(si + 2)) ' 源色
                    Dim y = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0 ' 亮度
                    Dim gi = XuFont.Lut(Math.Max(0, Math.Min(255, CInt(Math.Round(y * 255))))) ' 梯度
                    Dim cov = XuFont.Cover(gi) ' 覆盖率
                    Dim fgY = Math.Min(1.0, y + 0.26) ' 前景亮度
                    Dim fr As Integer, fg As Integer, fb As Integer ' 前景
                    ScaleColor(r, g, b, fgY, fr, fg, fb) ' 计算
                    Dim br As Integer = 0, bg As Integer = 0, bb As Integer = 0 ' 背景
                    If fill Then ' 填充
                        Dim bgY = Math.Max(0.0, Math.Min(1.0, (y - cov * fgY) / Math.Max(0.000001, 1.0 - cov))) ' 反推
                        ScaleColor(r, g, b, bgY, br, bg, bb) ' 计算
                    End If
                    Dim baseIdx = gi * 32 ' 字形起点
                    For py = 0 To CellH - 1 ' 格内行
                        Dim rowOff = (cy * CellH + py) * W + cx * CellW ' 目标行
                        For pxi = 0 To CellW - 1 ' 格内列
                            Dim a = XuFont.Glyphs(baseIdx + py * CellW + pxi) / 255.0 ' 透明度
                            Dim rr = CInt(Math.Round(br + (fr - br) * a)) ' R
                            Dim gg = CInt(Math.Round(bg + (fg - bg) * a)) ' G
                            Dim ob = CInt(Math.Round(bb + (fb - bb) * a)) ' B
                            px(rowOff + pxi) = (rr << 16) Or (gg << 8) Or ob ' 合成
                        Next
                    Next
                Next
            Next
            Marshal.Copy(px, 0, data.Scan0, px.Length) ' 拷入
            bmp.UnlockBits(data) ' 解锁
            Return bmp ' 返回
        End Function

        ''' <summary>文本字符画。</summary>
        Public Function TextArt(rgb As Byte(), cols As Integer, rows As Integer) As String ' 文本
            Dim sb = New StringBuilder((cols + 1) * rows) ' 缓冲
            For y = 0 To rows - 1 ' 行
                For x = 0 To cols - 1 ' 列
                    Dim i = (y * cols + x) * 3 ' 下标
                    Dim lum = Math.Max(0, Math.Min(255, CInt(Math.Round(0.2126 * rgb(i) + 0.7152 * rgb(i + 1) + 0.0722 * rgb(i + 2))))) ' 亮度
                    sb.Append(XuFont.Ramp(XuFont.Lut(lum))) ' 字符
                Next
                sb.Append(ControlChars.Lf) ' 换行
            Next
            Return sb.ToString() ' 返回
        End Function

        ''' <summary>解码一帧。</summary>
        Public Function DecodeFrame(file As String, cols As Integer, rows As Integer, seek As Double) As Byte() ' 单帧
            Dim ff = FindFfmpeg() ' 工具
            If ff.Length = 0 Then Throw New InvalidOperationException("未找到 ffmpeg") ' 必须
            Dim args = New List(Of String) From {"-hide_banner", "-nostdin", "-v", "error"} ' 基础
            If seek > 0 Then args.Add("-ss") : args.Add(seek.ToString("F3", CultureInfo.InvariantCulture)) ' 跳转
            args.AddRange(New String() {"-i", file, "-map", "0:v:0", "-frames:v", "1", "-vf", $"scale={cols}:{rows}:flags=lanczos", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"}) ' 一帧
            Dim psi = New ProcessStartInfo(ff) With {.UseShellExecute = False, .CreateNoWindow = True, .RedirectStandardOutput = True, .RedirectStandardError = True} ' 启动
            For Each a In args ' 参数
                psi.ArgumentList.Add(a) ' 添加
            Next
            Using p = Process.Start(psi) ' 启动
                Using ms = New MemoryStream() ' 缓冲
                    p.StandardOutput.BaseStream.CopyTo(ms) ' 读
                    Dim all = ms.ToArray() ' 全部
                    Dim need = cols * rows * 3 ' 需要
                    If all.Length < need Then Throw New InvalidOperationException(p.StandardError.ReadToEnd().Trim()) ' 失败
                    Dim frame(need - 1) As Byte ' 结果
                    Array.Copy(all, frame, need) ' 复制
                    Return frame ' 返回
                End Using
            End Using
        End Function

        ''' <summary>不覆盖已有文件的输出路径。</summary>
        Public Function UniqueOutput(path As String) As String ' 唯一名
            If Not File.Exists(path) Then Return path ' 不存在
            Dim dir = IO.Path.GetDirectoryName(path) ' 目录
            Dim stem = IO.Path.GetFileNameWithoutExtension(path) ' 主名
            Dim ext = IO.Path.GetExtension(path) ' 扩展
            For i = 1 To 9999 ' 找空位
                Dim c = IO.Path.Combine(dir, $"{stem} ({i}){ext}") ' 候选
                If Not File.Exists(c) Then Return c ' 返回
            Next
            Return IO.Path.Combine(dir, stem & "-" & DateTime.Now.Ticks & ext) ' 兜底
        End Function

        ''' <summary>质量参数。</summary>
        Private Sub AddQuality(args As List(Of String), enc As String, q As Integer) ' 质量
            q = Math.Max(0, Math.Min(2, q)) ' 夹紧
            If enc.StartsWith("libx") Then ' 软编码
                Dim crf = If(enc = "libx265", New Integer() {20, 26, 30}(q), New Integer() {18, 23, 28}(q)) ' CRF
                args.AddRange(New String() {"-preset", "medium", "-crf", crf.ToString()}) ' 添加
                Return
            End If
            If enc = "mpeg4" Then args.AddRange(New String() {"-q:v", New String() {"2", "4", "6"}(q)}) : Return ' 原生
            args.AddRange(New String() {"-b:v", New String() {"10M", "6M", "3M"}(q)}) ' 硬件
        End Sub

        ''' <summary>编码器候选。</summary>
        Public Function EncoderCandidates(pref As String, hevc As Boolean) As List(Of String) ' 候选
            pref = If(pref, "auto").ToLowerInvariant() ' 归一化
            Dim p = If(hevc, "hevc_", "h264_") ' 前缀
            Dim list = New List(Of String)() ' 结果
            If pref <> "cpu" Then ' 非强制 CPU
                If pref = "auto" OrElse pref = "nvenc" Then list.Add(p & "nvenc") ' NVIDIA
                If pref = "auto" OrElse pref = "qsv" Then list.Add(p & "qsv") ' Intel
                If pref = "auto" OrElse pref = "amf" Then list.Add(p & "amf") ' AMD
            End If
            list.Add(If(hevc, "libx265", "libx264")) ' 软编码
            list.Add("mpeg4") ' 兜底
            Return list.Distinct().ToList() ' 去重
        End Function

        ''' <summary>探测编码器。</summary>
        Private Function ProbeEncoder(ff As String, enc As String, w As Integer, h As Integer) As Boolean ' 探测
            Dim size = $"{Math.Max(2, w)}x{Math.Max(2, h)}" ' 尺寸
            Dim r = Run(ff, New String() {"-hide_banner", "-v", "error", "-f", "lavfi", "-i", $"color=c=black:s={size}:r=1:d=0.1", "-frames:v", "1", "-c:v", enc, "-pix_fmt", "yuv420p", "-f", "null", "-"}, 15000) ' 一帧
            Return r.Item1 = 0 ' 结果
        End Function

        ''' <summary>读日志尾部。</summary>
        Private Function Tail(path As String, n As Integer) As String ' 日志
            Try ' 读取
                Dim s = File.ReadAllText(path).Trim() ' 全部
                Return If(s.Length > n, s.Substring(s.Length - n), s) ' 尾部
            Catch
                Return "" ' 失败
            End Try
        End Function

        ''' <summary>导出字符视频（修复版）。</summary>
        Public Function Export(cfg As ExportConfig, progress As Action(Of Integer, Integer, String), cancel As CancellationToken) As Tuple(Of Boolean, String, Integer) ' 导出
            If progress Is Nothing Then ' 默认空回调
                progress = Sub(a, b, c)
                           End Sub
            End If
            Dim ff = If(cfg.Ffmpeg.Length > 0, cfg.Ffmpeg, FindFfmpeg()) ' 工具
            If ff.Length = 0 Then Return Tuple.Create(False, "未找到 ffmpeg", 0) ' 无工具
            If Not File.Exists(cfg.Input) Then Return Tuple.Create(False, "输入视频不存在：" & cfg.Input, 0) ' 源缺失
            Dim info = Probe(cfg.Input) ' 探测
            If info.Width <= 0 Then Return Tuple.Create(False, "无法读取视频信息：" & info.Error, 0) ' 失败
            Dim cols = Math.Max(MinCols, Math.Min(MaxCols, cfg.Columns)) ' 列
            Dim rows = CellRows(info.Width, info.Height, cols) ' 行
            Dim W = cols * CellW, H = rows * CellH ' 尺寸
            Dim fps = Math.Max(MinFps, Math.Min(MaxFps, cfg.Fps)) ' 帧率
            Dim frameBytes = cols * rows * 3 ' 帧字节
            Dim expected = If(info.Duration > 0, CInt(Math.Round(info.Duration * fps)), 0) ' 期望
            Dim target = UniqueOutput(cfg.Output) ' 不覆盖
            Dim ext = If(cfg.Mkv, ".mkv", ".mp4") ' 扩展
            Dim temp = IO.Path.Combine(IO.Path.GetDirectoryName(target), "." & IO.Path.GetFileNameWithoutExtension(target) & "-ascii-" & Guid.NewGuid().ToString("N").Substring(0, 8) & ext) ' 临时
            Dim decLog = IO.Path.Combine(IO.Path.GetTempPath(), "xyx-dec-" & Guid.NewGuid().ToString("N").Substring(0, 8) & ".log") ' 日志
            Dim encLog = IO.Path.Combine(IO.Path.GetTempPath(), "xyx-enc-" & Guid.NewGuid().ToString("N").Substring(0, 8) & ".log") ' 日志
            Dim withAudio = cfg.Audio AndAlso info.HasAudio ' 音频
            Dim failures = New List(Of String)() ' 失败
            For Each enc In EncoderCandidates(cfg.Encoder, cfg.Hevc) ' 逐个
                If cancel.IsCancellationRequested Then Return Tuple.Create(False, "已取消导出", 0) ' 取消
                progress(0, Math.Max(1, expected), $"正在检测编码器 {enc}") ' 提示
                If Not ProbeEncoder(ff, enc, W, H) Then failures.Add(enc & " 不可用") : Continue For ' 不可用
                progress(0, Math.Max(1, expected), $"使用 {enc} 导出（{cols} 列 × {rows} 行）") ' 提示
                Dim decArgs = New List(Of String) From {"-hide_banner", "-nostdin", "-v", "error", "-i", cfg.Input, "-map", "0:v:0", "-an", "-vf", $"scale={cols}:{rows}:flags=lanczos,fps={fps}", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"} ' 解码
                Dim encArgs = New List(Of String) From {"-hide_banner", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", $"{W}x{H}", "-r", fps.ToString(), "-i", "pipe:0"} ' 编码
                If withAudio Then ' 音频
                    encArgs.AddRange(New String() {"-i", cfg.Input, "-map", "0:v:0", "-map", "1:a:0?", "-c:a", "aac", "-b:a", "192k", "-af", "apad", "-shortest"}) ' 关键修复：apad
                Else
                    encArgs.AddRange(New String() {"-map", "0:v:0"}) ' 无音频
                End If
                encArgs.AddRange(New String() {"-c:v", enc}) ' 编码器
                AddQuality(encArgs, enc, cfg.Quality) ' 质量
                encArgs.AddRange(New String() {"-pix_fmt", "yuv420p"}) ' 像素格式
                If cfg.Hevc AndAlso Not cfg.Mkv Then encArgs.AddRange(New String() {"-tag:v", "hvc1"}) ' 标签
                If Not cfg.Mkv Then encArgs.AddRange(New String() {"-movflags", "+faststart"}) ' 快启
                encArgs.AddRange(New String() {"-f", If(cfg.Mkv, "matroska", "mp4"), temp}) ' 输出
                Dim dec As Process = Nothing, encp As Process = Nothing ' 进程
                Try ' 全流程
                    Dim pd = New ProcessStartInfo(ff) With {.UseShellExecute = False, .CreateNoWindow = True, .RedirectStandardOutput = True, .RedirectStandardError = True} ' 解码
                    Dim pe = New ProcessStartInfo(ff) With {.UseShellExecute = False, .CreateNoWindow = True, .RedirectStandardInput = True, .RedirectStandardError = True} ' 编码
                    For Each a In decArgs ' 参数
                        pd.ArgumentList.Add(a) ' 添加
                    Next
                    For Each a In encArgs ' 参数
                        pe.ArgumentList.Add(a) ' 添加
                    Next
                    dec = Process.Start(pd) ' 启动
                    encp = Process.Start(pe) ' 启动
                    Dim dw = New StreamWriter(decLog), ew = New StreamWriter(encLog) ' 日志
                    AddHandler dec.ErrorDataReceived, Sub(s, e) If e.Data IsNot Nothing Then dw.WriteLine(e.Data) ' 收集
                    AddHandler encp.ErrorDataReceived, Sub(s, e) If e.Data IsNot Nothing Then ew.WriteLine(e.Data) ' 收集
                    dec.BeginErrorReadLine() : encp.BeginErrorReadLine() ' 异步读
                    Dim frame(frameBytes - 1) As Byte ' 帧
                    Dim frames = 0 ' 计数
                    Dim last = DateTime.Now ' 时间
                    Dim rgbLine(W * 3 - 1) As Byte ' RGB 行
                    Do ' 逐帧
                        If cancel.IsCancellationRequested Then Throw New OperationCanceledException() ' 取消
                        Dim got = 0 ' 已读
                        While got < frameBytes ' 读满
                            Dim n = dec.StandardOutput.BaseStream.Read(frame, got, frameBytes - got) ' 读
                            If n <= 0 Then Exit While ' 结束
                            got += n ' 累加
                        End While
                        If got < frameBytes Then Exit Do ' 残帧
                        Using art = Render(frame, cols, rows, cfg.Fill) ' 渲染
                            Dim bd = art.LockBits(New Rectangle(0, 0, W, H), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb) ' 锁定
                            Dim line(W * 4 - 1) As Byte ' 一行
                            For yy = 0 To H - 1 ' 逐行
                                Marshal.Copy(IntPtr.Add(bd.Scan0, yy * bd.Stride), line, 0, W * 4) ' 取一行
                                For xx = 0 To W - 1 ' 转 RGB
                                    rgbLine(xx * 3) = line(xx * 4 + 2) ' R
                                    rgbLine(xx * 3 + 1) = line(xx * 4 + 1) ' G
                                    rgbLine(xx * 3 + 2) = line(xx * 4) ' B
                                Next
                                encp.StandardInput.BaseStream.Write(rgbLine, 0, rgbLine.Length) ' 写编码器
                            Next
                            art.UnlockBits(bd) ' 解锁
                        End Using
                        frames += 1 ' 计数
                        If (DateTime.Now - last).TotalMilliseconds > 400 Then ' 限频
                            progress(frames, Math.Max(1, If(expected = 0, frames, expected)), $"正在渲染第 {frames} 帧") ' 进度
                            last = DateTime.Now ' 记录
                        End If
                    Loop
                    encp.StandardInput.Close() ' 关闭
                    dec.WaitForExit(60000) ' 等解码
                    If dec.ExitCode <> 0 Then Throw New Exception("视频解码失败：" & Tail(decLog, 400)) ' 失败
                    Dim waitMs = Math.Max(120000, Math.Min(7200000, CInt(frames / CDbl(Math.Max(1, fps)) * 6000 + 60000))) ' 预算
                    If Not encp.WaitForExit(waitMs) Then Throw New Exception("等待编码器完成超时") ' 超时
                    If encp.ExitCode <> 0 Then Throw New Exception("视频编码失败：" & Tail(encLog, 400)) ' 失败
                    If Not File.Exists(temp) OrElse New FileInfo(temp).Length < 1024 Then Throw New Exception("编码器没有生成有效文件") ' 无效
                    If expected > 0 AndAlso frames < expected * 0.98 Then Throw New Exception($"画面只导出了 {frames}/{expected} 帧，已中止，避免假报完成") ' 关键校验
                    File.Move(temp, target) ' 改名
                    progress(Math.Max(frames, expected), Math.Max(frames, expected), $"导出完成，共 {frames} 帧") ' 完成
                    Return Tuple.Create(True, $"导出成功：{target}（{enc}，{frames} 帧）", frames) ' 成功
                Catch ex As Exception ' 失败
                    failures.Add(enc & " 失败：" & ex.Message) ' 记录
                    Try
                        dec?.Kill(True) ' 清理
                    Catch
                    End Try
                    Try
                        encp?.Kill(True) ' 清理
                    Catch
                    End Try
                    Try
                        If File.Exists(temp) Then File.Delete(temp) ' 删半成品
                    Catch
                    End Try
                    If cancel.IsCancellationRequested Then Return Tuple.Create(False, "已取消导出", 0) ' 取消
                Finally ' 收尾
                    Try
                        If File.Exists(decLog) Then File.Delete(decLog) ' 删日志
                    Catch
                    End Try
                    Try
                        If File.Exists(encLog) Then File.Delete(encLog) ' 删日志
                    Catch
                    End Try
                End Try
            Next
            Return Tuple.Create(False, "所有编码器均失败：" & vbLf & String.Join(vbLf, failures), 0) ' 全失败
        End Function
    End Module
End Namespace
