' 徐某 ffmpeg 工具定位与子进程封装（VB.NET 版）。
' 职责：找到随包的 ffmpeg / ffprobe / ffplay，记住用户手动指定的路径，安全地启动与回收子进程。
' 为什么需要这一层：目标机器不允许安装任何运行库，所有媒体能力都必须来自程序目录里的 exe；
' 同时 GUI 到处都要“跑一下命令看结果”，统一封装可以避免黑框弹出、卡死、僵尸进程。
' 用到的知识：Windows 子进程隐藏控制台的 CREATE_NO_WINDOW、进程管道重定向、
' 以及“程序目录优先”的查找顺序（保证不被用户机器上的旧版 ffmpeg 干扰）。

Imports System
Imports System.Collections.Generic
Imports System.Diagnostics
Imports System.IO
Imports System.Text

Namespace XuMouAscii.Media

    ''' <summary>ffmpeg 工具集定位器：模块级（静态）成员，全进程共用一份“记忆路径”。</summary>
    Public NotInheritable Class FfmpegTools

        ' 私有构造：纯静态工具类，禁止实例化。
        Private Sub New()
        End Sub

        ' Windows 下隐藏黑框的进程创建标志（CreateNoWindow 对某些 ffmpeg 版本不够，再加这个更保险）。
        Public Const CreateNoWindowFlag As Integer = &H8000000

        ''' <summary>记忆路径文件：%APPDATA%\XuMouAscii\ffmpeg.txt，只存一行绝对路径。</summary>
        Private Shared ReadOnly Property SettingsFile As String
            Get
                ' ApplicationData 就是 %APPDATA%（漫游配置目录），每用户一份互不干扰。
                Dim appData As String = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData)
                ' 拼成 %APPDATA%\XuMouAscii\ffmpeg.txt。
                Return System.IO.Path.Combine(appData, "XuMouAscii", "ffmpeg.txt")
            End Get
        End Property

        ''' <summary>程序所在目录：单文件发布时是 exe 所在目录，开发时是 bin\Debug\net8.0-windows。</summary>
        Public Shared ReadOnly Property AppDir As String
            Get
                ' AppContext.BaseDirectory 以反斜杠结尾。
                Dim d As String = AppContext.BaseDirectory
                ' 去掉结尾的目录分隔符，避免拼出“\\ffmpeg”这种双斜杠。
                Return d.TrimEnd(System.IO.Path.DirectorySeparatorChar, System.IO.Path.AltDirectorySeparatorChar)
            End Get
        End Property

        ''' <summary>用户上次手动指定的 ffmpeg 路径；没有记忆或文件已不存在时返回空串。</summary>
        Public Shared ReadOnly Property RememberedPath As String
            Get
                ' 任何读盘异常都当成“没有记忆”，不影响启动。
                Try
                    ' 设置文件不存在 → 没有记忆。
                    If Not File.Exists(SettingsFile) Then Return String.Empty
                    ' 读取第一行（可能有 BOM，用 Trim 去掉首尾空白）。
                    Dim p As String = File.ReadAllLines(SettingsFile, Encoding.UTF8)(0).Trim()
                    ' 记忆的路径可能已被用户删除，只有存在才算有效。
                    If File.Exists(p) Then Return p
                    ' 文件不存在 → 视为没有记忆。
                    Return String.Empty
                Catch ex As Exception
                    ' 读盘失败（权限/编码异常）→ 当作没有记忆。
                    Return String.Empty
                End Try
            End Get
        End Property

        ''' <summary>记住用户手动定位到的 ffmpeg（调用方需先校验它能跑起来）。</summary>
        Public Shared Function Remember(ffmpegExe As String) As Boolean
            ' 路径为空或文件不存在直接失败。
            If String.IsNullOrWhiteSpace(ffmpegExe) OrElse Not File.Exists(ffmpegExe) Then Return False
            ' 写盘异常（只读目录）不影响本次使用，只是记不住而已。
            Try
                ' 取设置文件的目录（首次运行 %APPDATA%\XuMouAscii 不存在）。
                Dim dir As String = System.IO.Path.GetDirectoryName(SettingsFile)
                ' 创建目录（已存在时什么都不做）。
                Directory.CreateDirectory(dir)
                ' 写入绝对路径，单行 UTF-8。
                File.WriteAllText(SettingsFile, System.IO.Path.GetFullPath(ffmpegExe), Encoding.UTF8)
                ' 记忆成功。
                Return True
            Catch ex As Exception
                ' 无写权限等异常：记忆失败。
                Return False
            End Try
        End Function

        ''' <summary>按优先级列出可能存放 ffmpeg 的目录（越靠前越优先）。</summary>
        Private Shared Function CandidateDirs() As List(Of String)
            ' 程序目录（随包分发的位置，优先级最高）。
            Dim baseDir As String = AppDir
            ' 开发/调试时 ffmpeg 在工程根目录，所以父目录也纳入候选。
            Dim parent As String = System.IO.Path.GetDirectoryName(baseDir)
            ' 父目录取不到时退化成自己，避免 System.IO.Path.Combine(Nothing) 抛异常。
            If parent Is Nothing Then parent = baseDir
            ' 候选目录表（按 SPEC 第 1 节第 11 条的顺序）。
            Dim dirs As New List(Of String)
            ' 随包：<程序目录>\ffmpeg（构建脚本把三个 exe 放这里）。
            dirs.Add(System.IO.Path.Combine(baseDir, "ffmpeg"))
            ' 有些发行包多一层 bin。
            dirs.Add(System.IO.Path.Combine(baseDir, "ffmpeg", "bin"))
            ' 与 exe 同级。
            dirs.Add(baseDir)
            ' <程序目录>\bin。
            dirs.Add(System.IO.Path.Combine(baseDir, "bin"))
            ' 开发态：工程根\ffmpeg（从 bin\Debug\net8.0-windows 上溯两级）。
            dirs.Add(System.IO.Path.Combine(parent, "ffmpeg"))
            ' 环境变量 XU_FFMPEG：便于批处理 / 自动化临时指定（可指向目录或 exe）。
            Dim env As String = Environment.GetEnvironmentVariable("XU_FFMPEG")
            ' 只有非空才插入。
            If Not String.IsNullOrEmpty(env) Then
                ' 指向目录就用目录，指向文件就取它所在目录。
                If Directory.Exists(env) Then
                    ' 目录直接插到最前面。
                    dirs.Insert(0, env)
                Else
                    ' 取文件所在目录（可能为空，插入空串后面会被跳过）。
                    Dim envDir As String = System.IO.Path.GetDirectoryName(env)
                    ' 只有拿到目录才插入。
                    If Not String.IsNullOrEmpty(envDir) Then dirs.Insert(0, envDir)
                End If
            End If
            ' 用户记忆路径（“自动定位失败后手动指定”的产物）优先级最高。
            Dim remembered As String = RememberedPath
            ' 记忆有效时把它所在目录插到最前面。
            If Not String.IsNullOrEmpty(remembered) Then dirs.Insert(0, System.IO.Path.GetDirectoryName(remembered))
            ' 常见安装位置（作者/运维手工装过 ffmpeg 的机器）。
            dirs.Add("C:\ffmpeg\bin")
            ' 第二个常见位置。
            dirs.Add("C:\Program Files\ffmpeg\bin")
            ' Chocolatey 安装位置。
            dirs.Add("C:\ProgramData\chocolatey\bin")
            ' 返回候选列表。
            Return dirs
        End Function

        ''' <summary>在候选目录和 PATH 中查找指定工具，返回绝对路径或空串。</summary>
        Public Shared Function FindTool(name As String) As String
            ' 拼上 Windows 的可执行后缀（已带 .exe 就不重复加）。
            Dim exe As String = If(name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase), name, name & ".exe")
            ' 第 1 步：候选目录逐个尝试。
            For Each d As String In CandidateDirs()
                ' 空目录项跳过（环境变量给了空串的情况）。
                If String.IsNullOrWhiteSpace(d) Then Continue For
                ' 拼出完整路径（路径非法时跳过，不让异常打断整个查找）。
                Dim p As String = Nothing
                Try
                    ' 目录 + 文件名。
                    p = System.IO.Path.Combine(d, exe)
                Catch ex As ArgumentException
                    ' 含非法字符的目录直接跳过。
                    Continue For
                End Try
                ' 文件存在即命中。
                If File.Exists(p) Then Return System.IO.Path.GetFullPath(p)
            Next
            ' 第 2 步：系统 PATH（兼容机器上已经装过 ffmpeg 的情况）。
            Dim pathVar As String = Environment.GetEnvironmentVariable("PATH")
            ' 只有 PATH 非空才扫描。
            If Not String.IsNullOrEmpty(pathVar) Then
                ' Windows 的 PATH 以分号分隔。
                For Each d As String In pathVar.Split(";"c)
                    ' 跳过空项。
                    If String.IsNullOrWhiteSpace(d) Then Continue For
                    ' 拼接候选路径（PATH 里偶尔有非法字符，需要捕获）。
                    Dim p As String = Nothing
                    Try
                        ' 去首尾空白再拼。
                        p = System.IO.Path.Combine(d.Trim(), exe)
                    Catch ex As ArgumentException
                        ' 非法目录跳过。
                        Continue For
                    End Try
                    ' 命中即返回绝对路径。
                    If File.Exists(p) Then Return System.IO.Path.GetFullPath(p)
                Next
            End If
            ' 都没找到，返回空串（界面据此提示用户手动指定）。
            Return String.Empty
        End Function

        ''' <summary>定位 ffmpeg（空串表示没找到，界面会引导手动指定）。</summary>
        Public Shared Function FindFfmpeg() As String
            ' 走通用查找。
            Return FindTool("ffmpeg")
        End Function

        ''' <summary>定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配。</summary>
        Public Shared Function FindFfprobe(ffmpegPath As String) As String
            ' ffmpeg 已定位到，就先看它旁边的 ffprobe。
            If Not String.IsNullOrEmpty(ffmpegPath) Then
                ' 取 ffmpeg 所在目录。
                Dim dir As String = System.IO.Path.GetDirectoryName(ffmpegPath)
                ' 目录有效才拼路径。
                If Not String.IsNullOrEmpty(dir) Then
                    ' 同目录下的 ffprobe.exe。
                    Dim p As String = System.IO.Path.Combine(dir, "ffprobe.exe")
                    ' 存在即命中。
                    If File.Exists(p) Then Return System.IO.Path.GetFullPath(p)
                End If
            End If
            ' 再走通用查找。
            Return FindTool("ffprobe")
        End Function

        ''' <summary>定位 ffplay（只用来播放原视频声音）。</summary>
        Public Shared Function FindFfplay(ffmpegPath As String) As String
            ' 同上：优先同目录，保证与 ffmpeg 版本一致。
            If Not String.IsNullOrEmpty(ffmpegPath) Then
                ' 取 ffmpeg 所在目录。
                Dim dir As String = System.IO.Path.GetDirectoryName(ffmpegPath)
                ' 目录有效才拼路径。
                If Not String.IsNullOrEmpty(dir) Then
                    ' 同目录下的 ffplay.exe。
                    Dim p As String = System.IO.Path.Combine(dir, "ffplay.exe")
                    ' 存在即命中。
                    If File.Exists(p) Then Return System.IO.Path.GetFullPath(p)
                End If
            End If
            ' 再走通用查找。
            Return FindTool("ffplay")
        End Function

        ''' <summary>构造统一的子进程启动参数：重定向输入输出、隐藏窗口、不弹黑框。</summary>
        Public Shared Function CreateStartInfo(exe As String, args As IEnumerable(Of String)) As ProcessStartInfo
            ' FileName 用绝对路径，避免 PATH 里同名程序抢占。
            Dim psi As New ProcessStartInfo(exe)
            ' UseShellExecute 必须 False 才能重定向标准流。
            psi.UseShellExecute = False
            ' 不创建控制台窗口（否则每次跑 ffmpeg 都会闪一下黑框）。
            psi.CreateNoWindow = True
            ' 编码器要从 stdin 收原始帧。
            psi.RedirectStandardInput = True
            ' 解码器要把原始帧写 stdout。
            psi.RedirectStandardOutput = True
            ' ffmpeg 的日志走 stderr。
            psi.RedirectStandardError = True
            ' 输出按 UTF-8 解析（文本模式用；二进制流走 BaseStream 不受影响）。
            psi.StandardOutputEncoding = Encoding.UTF8
            ' 错误按 UTF-8 解析。
            psi.StandardErrorEncoding = Encoding.UTF8
            ' 逐个追加参数：ArgumentList 会自动处理引号与空格（路径带中文/空格也不会坏）。
            For Each a As String In args
                ' 追加一项。
                psi.ArgumentList.Add(a)
            Next
            ' 返回启动参数对象。
            Return psi
        End Function

        ''' <summary>同步执行一个命令，返回 (退出码, stdout, stderr)；超时返回 -1。</summary>
        Public Shared Function Run(exe As String, args As IEnumerable(Of String),
                                   Optional timeoutMs As Integer = 30000) _
                                   As (Code As Integer, StdOut As String, StdErr As String)
            ' 工具不存在时立刻返回 -1，避免抛 Win32 异常打断流程。
            If String.IsNullOrEmpty(exe) OrElse Not File.Exists(exe) Then
                ' 明确告诉调用方“找不到可执行文件”。
                Return (-1, String.Empty, "找不到可执行文件：" & exe)
            End If
            ' 启动与读流的异常统一兜住，返回 -1 + 消息。
            Try
                ' 组装启动参数（隐藏窗口 + 重定向）。
                Dim psi As ProcessStartInfo = CreateStartInfo(exe, args)
                ' 同步执行不需要 stdin（不关会被 ffmpeg 当成等待输入）。
                psi.RedirectStandardInput = False
                ' 启动进程。
                Using p As Process = Process.Start(psi)
                    ' 启动失败（极少见）直接返回。
                    If p Is Nothing Then Return (-1, String.Empty, "进程启动失败")
                    ' 先异步读 stderr：管道缓冲区只有 4KB，没人读会把 ffmpeg 卡死（经典死锁）。
                    Dim errTask As Threading.Tasks.Task(Of String) = p.StandardError.ReadToEndAsync()
                    ' 同步读 stdout（读完后管道关闭，进程才能退出）。
                    Dim stdout As String = p.StandardOutput.ReadToEnd()
                    ' 等待退出，超时就杀进程。
                    If Not p.WaitForExit(timeoutMs) Then
                        ' 杀整个进程树（ffmpeg 可能还有子进程）。
                        Try
                            ' Kill(True) = 连子进程一起杀。
                            p.Kill(True)
                        Catch ex As Exception
                            ' 进程刚好已退出时会抛异常，忽略。
                        End Try
                        ' 返回超时。
                        Return (-1, stdout, "执行超时")
                    End If
                    ' 取 stderr 内容（此时任务一定已完成）。
                    Dim stderr As String = errTask.GetAwaiter().GetResult()
                    ' 返回三元组结果。
                    Return (p.ExitCode, stdout, stderr)
                End Using
            Catch e As Exception
                ' 可执行文件损坏、权限不足等异常。
                Return (-1, String.Empty, e.Message)
            End Try
        End Function

        ''' <summary>安全终止子进程：先 Kill(整树)，再等 2 秒，任何异常都吞掉。</summary>
        Public Shared Sub Kill(p As Process)
            ' 空引用直接返回（很多调用点允许进程不存在）。
            If p Is Nothing Then Return
            ' 已退出或已释放的进程忽略异常。
            Try
                ' 已经退出就不用管了。
                If p.HasExited Then Return
                ' Kill(True)：连同子进程一起杀，避免 ffmpeg 残留占 CPU。
                p.Kill(True)
                ' 最多等 2 秒回收，超时也不阻塞界面。
                p.WaitForExit(2000)
            Catch ex As Exception
                ' 进程刚好自行退出或已释放，忽略即可。
            End Try
        End Sub

        ''' <summary>读取日志文件末尾若干字符，作为错误详情显示给用户。</summary>
        Public Shared Function TailOfFile(path As String, Optional limit As Integer = 600) As String
            ' 读取失败不影响主错误信息。
            Try
                ' 文件不存在说明还没写日志。
                If Not File.Exists(path) Then Return "无详细信息"
                ' 一次性读完（ffmpeg 的 error 级日志通常很短）。
                Dim text As String = File.ReadAllText(path, Encoding.UTF8).Trim()
                ' 空文件同样当成无信息。
                If text.Length = 0 Then Return "无详细信息"
                ' 只取末尾 limit 个字符，避免把整段日志塞进消息框。
                If text.Length <= limit Then Return text
                ' 截取末尾。
                Return text.Substring(text.Length - limit)
            Catch ex As Exception
                ' 读取失败时给通用描述。
                Return "无详细信息"
            End Try
        End Function

    End Class

End Namespace
