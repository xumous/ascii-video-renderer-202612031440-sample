' 徐某实时播放引擎（VB.NET 版）。
' 职责：用随包 ffmpeg 把视频解码成 cols×rows 的 RGB24 原始帧，用 ffplay 播放原声；
' 后台线程只保留“最新一帧”，主线程渲染慢时自动丢帧，绝不阻塞界面。
' 为什么不用 GUI 自带播放器：WinForms 没有内置解码器，MediaPlayer 又依赖系统编解码包；
' 统一走 ffmpeg 才能保证任何机器行为一致，也天然复用了随包分发的二进制。
' 用到的知识：子进程管道 + 定长读（rawvideo 帧是紧密的，读满 rows*cols*3 就正好一帧）、
' -re 按真实速度读输入（否则 ffmpeg 会瞬间读完整个视频）、
' -ss 放在 -i 之前是快速定位（关键帧级），对“暂停后继续播放”已经足够。

Imports System
Imports System.Diagnostics
Imports System.Globalization
Imports System.IO
Imports System.Threading

Namespace XuMouAscii.Media

    ''' <summary>播放引擎：打开 / 播放 / 暂停 / 停止 / 音量，一帧一帧把 RGB 网格交给界面。</summary>
    Public NotInheritable Class PlaybackEngine
        Implements IDisposable

        ' 当前视频路径（空串 = 没有打开视频）。注意 VB 不区分大小写，名字不能叫 Path（会遮蔽 System.IO.Path）。
        Public Property VideoPath As String = String.Empty
        ' 媒体信息（分辨率、时长、有无音轨）。
        Public Property Info As MediaInfo = New MediaInfo()
        ' 当前列数（改变后下一次启动解码生效）。
        Public Property Columns As Integer = 300
        ' 当前帧率（字符画刷新帧率，1~60）。
        Public Property Fps As Integer = 24
        ' 当前音量 0~100（ffplay 命令行音量，改后下一次启动生效）。
        Public Property Volume As Integer = 50
        ' 是否正在播放（解码线程结束时置 False）。
        Public Property Playing As Boolean = False

        ' ffmpeg 解码进程。
        Private _decoder As Process = Nothing
        ' ffplay 音频进程。
        Private _audio As Process = Nothing
        ' 帧读取线程。
        Private _thread As Thread = Nothing
        ' 停止标志：置位后读线程会在下一帧检查时退出。
        Private ReadOnly _stop As New ManualResetEventSlim(False)
        ' 保护“最新一帧”与序号（读线程写、UI 线程读）。
        Private ReadOnly _lock As New Object()
        ' 最新一帧的 RGB 网格（Nothing 表示还没有帧）。
        Private _latest As Byte() = Nothing
        ' 帧序号：界面发现序号没变就不重绘，避免空转。
        Private _seq As Long = 0
        ' 已解码帧数（64 位，长视频不会溢出）。
        Private _frames As Long = 0
        ' 起始偏移秒数（暂停续播用）。
        Private _startOffset As Double = 0

        ''' <summary>按当前列数与源分辨率计算字符行数；无视频时返回 0。</summary>
        Public ReadOnly Property Rows As Integer
            Get
                ' 没有合法分辨率时返回 0，调用方据此判定不能播放。
                If Not Info.Ok Then Return 0
                ' 交给渲染引擎换算行列比例。
                Return XuMouAscii.Engine.XuMouAsciiEngine.Instance.RowCount(Info.Width, Info.Height, Columns)
            End Get
        End Property

        ''' <summary>一帧网格的字节数 = 列 × 行 × 3；行数为 0 时返回 0。</summary>
        Public ReadOnly Property FrameBytes As Integer
            Get
                ' 行数非法时没有帧大小可言。
                If Rows <= 0 Then Return 0
                ' 列 × 行 × 3 通道。
                Return Columns * Rows * 3
            End Get
        End Property

        ''' <summary>打开视频并读取媒体信息（不自动播放）。</summary>
        Public Function Open(path As String, columns As Integer, fps As Integer, volume As Integer) As MediaInfo
            ' 先清理上一份资源（进程、线程、帧）。
            Close()
            ' 记录路径。
            VideoPath = path
            ' 钳制列数到 10~800。
            Columns = XuMouAscii.Engine.XuMouAsciiEngine.ClampColumns(columns)
            ' 钳制帧率到 1~60。
            Fps = If(fps < 1, 1, If(fps > 60, 60, fps))
            ' 钳制音量到 0~100。
            Volume = If(volume < 0, 0, If(volume > 100, 100, volume))
            ' 探测媒体信息（分辨率 / 时长 / 音轨）。
            Info = MediaProbe.Probe(path)
            ' 返回给调用方展示。
            Return Info
        End Function

        ''' <summary>应用新的列数 / 帧率 / 音量；正在播放时由界面负责先暂停再调用。</summary>
        Public Sub Configure(columns As Integer, fps As Integer, volume As Integer)
            ' 列数钳制。
            Columns = XuMouAscii.Engine.XuMouAsciiEngine.ClampColumns(columns)
            ' 帧率钳制。
            Fps = If(fps < 1, 1, If(fps > 60, 60, fps))
            ' 音量钳制。
            Volume = If(volume < 0, 0, If(volume > 100, 100, volume))
        End Sub

        ''' <summary>从 offset 秒开始播放；返回 False 表示条件不足（无视频 / 无 ffmpeg / 行数为 0）。</summary>
        Public Function StartPlayback(Optional offset As Double = 0.0) As Boolean
            ' 没有视频或没有合法分辨率就不能播。
            If VideoPath.Length = 0 OrElse Not Info.Ok Then Return False
            ' 先停掉旧进程（幂等）。
            StopPlayback()
            ' 加锁清空上一轮残留。
            SyncLock _lock
                ' 清空最新帧。
                _latest = Nothing
                ' 序号归零。
                _seq = 0
            End SyncLock
            ' 帧计数归零。
            _frames = 0
            ' 钳制偏移（负数按 0 处理）。
            _startOffset = If(offset < 0, 0, offset)
            ' 清除停止标志（准备新一轮播放）。
            _stop.Reset()
            ' 定位 ffmpeg；找不到就返回失败，界面提示手动指定。
            Dim ffmpeg As String = FfmpegTools.FindFfmpeg()
            ' 没有 ffmpeg 无法播放。
            If ffmpeg.Length = 0 Then Return False
            ' 当前行数。
            Dim rows As Integer = Rows
            ' 行数非法不能播。
            If rows <= 0 Then Return False
            ' 解码参数：把源视频缩到 cols×rows、按 fps 重采样，输出 RGB24 原始帧到 stdout。
            Dim args As String() = MediaProbe.Combine(MediaProbe.BaseFlags, {
                "-v", "error",
                "-nostats",
                "-ss", _startOffset.ToString("0.000", CultureInfo.InvariantCulture),
                "-re",
                "-i", System.IO.Path.GetFullPath(VideoPath),
                "-map", "0:v:0",
                "-an",
                "-vf", $"scale={Columns}:{rows}:flags=bilinear,fps={Fps}",
                "-f", "rawvideo",
                "-pix_fmt", "rgb24",
                "pipe:1"
            })
            ' 启动解码进程；启动失败时返回 False 由界面提示。
            Try
                ' CreateStartInfo 统一处理隐藏窗口与管道重定向。
                _decoder = Process.Start(FfmpegTools.CreateStartInfo(ffmpeg, args))
            Catch ex As Exception
                ' 启动失败（exe 损坏 / 无权限）。
                _decoder = Nothing
                ' 返回失败。
                Return False
            End Try
            ' 有音轨时同时启动 ffplay 只播声音（-nodisp 不建窗口，-autoexit 播完自退）。
            If Info.HasAudio Then
                ' 定位 ffplay（通常与 ffmpeg 同目录）。
                Dim ffplay As String = FfmpegTools.FindFfplay(ffmpeg)
                ' 找到才启动。
                If ffplay.Length > 0 Then
                    ' 音频参数：只出声、不显示窗口。
                    Dim aargs As String() = {
                        "-nodisp",
                        "-autoexit",
                        "-loglevel", "error",
                        "-ss", _startOffset.ToString("0.000", CultureInfo.InvariantCulture),
                        "-volume", Volume.ToString(CultureInfo.InvariantCulture),
                        System.IO.Path.GetFullPath(VideoPath)
                    }
                    ' 音频进程起不来不影响画面，所以单独捕获异常。
                    Try
                        ' 启动 ffplay。
                        _audio = Process.Start(FfmpegTools.CreateStartInfo(ffplay, aargs))
                    Catch ex As Exception
                        ' 声音失败就当没有声音。
                        _audio = Nothing
                    End Try
                End If
            End If
            ' 后台线程持续读帧；IsBackground = True 保证退出程序时线程不会挂住进程。
            _thread = New Thread(AddressOf ReadLoop)
            ' 后台线程（主窗口关闭时直接丢弃）。
            _thread.IsBackground = True
            ' 线程名便于调试时在 VS 里识别。
            _thread.Name = "xu-frame-reader"
            ' 标记播放中。
            Playing = True
            ' 启动读线程。
            _thread.Start()
            ' 启动成功。
            Return True
        End Function

        ''' <summary>读线程主体：把 stdout 读成定长的 RGB 帧，只保留最新一帧。</summary>
        Private Sub ReadLoop()
            ' 本地快照，避免中途被 StopPlayback 改字段。
            Dim proc As Process = _decoder
            ' 每帧字节数（本地缓存，热路径上不再查属性）。
            Dim frameBytes As Integer = FrameBytes
            ' 条件不足直接退出。
            If proc Is Nothing OrElse frameBytes <= 0 Then
                ' 线程退出即视为停止播放。
                Playing = False
                ' 结束。
                Return
            End If
            ' 复用缓冲，避免每帧分配（GC 压力会拖慢播放）。
            Dim buf As Byte() = New Byte(frameBytes - 1) {}
            ' 管道读 / 进程被杀都会抛 IO 异常，属于正常停止流程。
            Try
                ' 原始字节流（不能用 TextReader）。
                Dim stream As Stream = proc.StandardOutput.BaseStream
                ' 停止标志未置位就一直读。
                While Not _stop.IsSet
                    ' 读满一帧；读不满说明解码器 EOF 或被中断。
                    If Not ReadExact(stream, buf, frameBytes) Then Exit While
                    ' 拷一份给界面（缓冲下一帧会被覆盖）。
                    Dim frame As Byte() = New Byte(frameBytes - 1) {}
                    ' 整块复制。
                    Buffer.BlockCopy(buf, 0, frame, 0, frameBytes)
                    ' 加锁更新共享状态（界面线程同时在读）。
                    SyncLock _lock
                        ' 只保留最新一帧（旧的自动被丢弃 = 自动丢帧）。
                        _latest = frame
                        ' 序号自增，界面据此判断有新帧。
                        _seq += 1
                        ' 帧计数（用于换算播放位置）。
                        _frames += 1
                    End SyncLock
                End While
            Catch ex As Exception
                ' 进程被杀 / 管道关闭都会抛异常，吞掉即可。
            Finally
                ' 线程退出即视为停止播放。
                Playing = False
            End Try
        End Sub

        ''' <summary>从流里精确读取 count 字节；遇到 EOF 返回 False。</summary>
        Private Shared Function ReadExact(stream As Stream, buf As Byte(), count As Integer) As Boolean
            ' 已读字节数。
            Dim off As Integer = 0
            ' 循环直到读满。
            While off < count
                ' 一次 Read 可能只给一部分数据（管道特性）。
                Dim n As Integer = stream.Read(buf, off, count - off)
                ' 读不到说明 EOF：视频结束。
                If n <= 0 Then Return False
                ' 累加。
                off += n
            End While
            ' 读满一帧。
            Return True
        End Function

        ''' <summary>取最新一帧与序号；界面发现序号没变就不重绘。</summary>
        Public Function Latest() As (Frame As Byte(), Seq As Long)
            ' 加锁读取，保证帧引用与序号一致。
            SyncLock _lock
                ' 返回字段引用即可：_latest 每次都是新对象，界面渲染期间不会被改写。
                Return (_latest, _seq)
            End SyncLock
        End Function

        ''' <summary>当前播放位置（秒）= 起始偏移 + 已解码帧数 / 帧率。</summary>
        Public ReadOnly Property Position As Double
            Get
                ' 帧率为 0 时按 1 处理，避免除零。
                Dim effectiveFps As Integer = If(Fps <= 0, 1, Fps)
                ' 偏移 + 帧数换算的秒数。
                Return _startOffset + _frames / CDbl(effectiveFps)
            End Get
        End Property

        ''' <summary>暂停：返回当前位置（供“继续播放”使用）。</summary>
        Public Function Pause() As Double
            ' 先记录位置（StopPlayback 会清进程，但不清帧计数）。
            Dim pos As Double = Position
            ' 再杀进程。
            StopPlayback()
            ' 返回位置。
            Return pos
        End Function

        ''' <summary>停止播放并回收两个子进程（幂等，可重复调用）。</summary>
        Public Sub StopPlayback()
            ' 通知读线程退出。
            _stop.Set()
            ' 杀解码进程（连子进程）。
            FfmpegTools.Kill(_decoder)
            ' 杀音频进程。
            FfmpegTools.Kill(_audio)
            ' 清引用，避免下次误用。
            _decoder = Nothing
            ' 清音频引用。
            _audio = Nothing
            ' 线程会因管道关闭自行结束，不 Join 以免界面卡顿。
            _thread = Nothing
            ' 状态复位。
            Playing = False
        End Sub

        ''' <summary>关闭视频：停止播放并清空状态（供打开新文件用）。</summary>
        Public Sub Close()
            ' 停止播放。
            StopPlayback()
            ' 清路径。
            VideoPath = String.Empty
            ' 清媒体信息。
            Info = New MediaInfo()
            ' 加锁清帧与序号。
            SyncLock _lock
                ' 清最新帧。
                _latest = Nothing
                ' 清序号。
                _seq = 0
            End SyncLock
            ' 清帧计数。
            _frames = 0
            ' 清偏移。
            _startOffset = 0
        End Sub

        ''' <summary>释放资源（窗体关闭时调用）。</summary>
        Public Sub Dispose() Implements IDisposable.Dispose
            ' 关闭即释放（会杀掉所有子进程）。
            Close()
            ' 释放同步原语。
            _stop.Dispose()
        End Sub

    End Class

End Namespace
