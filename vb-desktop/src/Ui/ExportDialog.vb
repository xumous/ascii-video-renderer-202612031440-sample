' 徐某导出对话框 + 导出进度对话框（VB.NET 版）。
' 职责：收集用户的导出参数（输出路径、编码、封装、帧率、列数、质量、GPU、音频、背景填充），
' 并在导出过程中显示进度、允许取消（SPEC 第 5 节）。
' 为什么单独一个文件：导出参数组合多、界面较长，和主窗体的播放逻辑放一起会互相干扰阅读。
' 用到的知识：Form 模态对话框 + DialogResult、NumericUpDown 取值钳制、
' ComboBox 项与编码器偏好的映射、ProgressBar 千分比、跨线程更新控件必须用 BeginInvoke。

Imports System
Imports System.Drawing
Imports System.Globalization
Imports System.IO
Imports System.Threading
Imports System.Windows.Forms

Namespace XuMouAscii.Ui

    ''' <summary>导出设置对话框：点“开始导出”返回 DialogResult.OK，参数从 Config 取。</summary>
    Public NotInheritable Class ExportDialog
        Inherits Form

        ' 导出参数对象（点“开始导出”后由主窗体读取）。
        Private ReadOnly _config As New Export.ExportConfig()
        ' 输出主名（不含扩展名），切换 MP4/MKV 时用它重建路径。
        Private ReadOnly _baseName As String

        ' 输出路径输入框。
        Private ReadOnly _outputBox As New TextBox()
        ' 编码单选：H.264。
        Private ReadOnly _h264 As New RadioButton()
        ' 编码单选：HEVC。
        Private ReadOnly _hevc As New RadioButton()
        ' 封装单选：MP4。
        Private ReadOnly _mp4 As New RadioButton()
        ' 封装单选：MKV。
        Private ReadOnly _mkv As New RadioButton()
        ' 帧率（1~60）。
        Private ReadOnly _fps As New NumericUpDown()
        ' 列数（10~800）。
        Private ReadOnly _columns As New NumericUpDown()
        ' 质量三档。
        Private ReadOnly _quality As New ComboBox()
        ' GPU 编码偏好。
        Private ReadOnly _gpu As New ComboBox()
        ' 保留音频。
        Private ReadOnly _audio As New CheckBox()
        ' 背景填充。
        Private ReadOnly _fill As New CheckBox()
        ' 源信息显示。
        Private ReadOnly _sourceLabel As New Label()
        ' ffmpeg 状态显示。
        Private ReadOnly _ffmpegLabel As New Label()

        ''' <summary>导出参数（只读属性，内部对象可被主窗体继续使用）。</summary>
        Public ReadOnly Property Config As Export.ExportConfig
            Get
                ' 返回构造函数里组装好的参数对象。
                Return _config
            End Get
        End Property

        ''' <summary>构造函数：按默认值搭好界面。</summary>
        Public Sub New(inputPath As String, columns As Integer, fps As Integer,
                       fillBackground As Boolean, hasAudio As Boolean)
            ' 取源视频所在目录（默认输出放到它旁边，用户最容易找到）。
            Dim dir As String = System.IO.Path.GetDirectoryName(System.IO.Path.GetFullPath(inputPath))
            ' 目录取不到时退化到当前目录。
            If String.IsNullOrEmpty(dir) Then dir = "."
            ' 源文件名（不含扩展名）。
            Dim name As String = System.IO.Path.GetFileNameWithoutExtension(inputPath)
            ' 记录输出主名，供切换封装时同步扩展名。
            _baseName = System.IO.Path.Combine(dir, name & "_ascii")
            ' 组装基础配置：输出默认放在源视频同目录，名字加 _ascii。
            _config.InputPath = inputPath
            ' 默认输出路径。
            _config.OutputPath = System.IO.Path.Combine(dir, name & "_ascii.mp4")
            ' 默认列数取主界面当前值。
            _config.Columns = columns
            ' 默认帧率取主界面当前值。
            _config.Fps = fps
            ' 默认背景填充与主界面一致。
            _config.FillBackground = fillBackground
            ' 源没音轨就默认不保留音频。
            _config.IncludeAudio = hasAudio
            ' 质量默认“中”。
            _config.Quality = 1
            ' 编码加速默认自动。
            _config.EncoderPreference = "auto"
            ' 默认 H.264。
            _config.Hevc = False
            ' 默认 MP4。
            _config.Matroska = False

            ' 窗口标题。
            Text = "导出字符视频 · 徐某 ASCII"
            ' 固定大小对话框。
            FormBorderStyle = FormBorderStyle.FixedDialog
            ' 禁止最大化。
            MaximizeBox = False
            ' 禁止最小化。
            MinimizeBox = False
            ' 居中于主窗体。
            StartPosition = FormStartPosition.CenterParent
            ' 客户区尺寸。
            ClientSize = New Size(620, 480)
            ' 白底。
            BackColor = Color.White
            ' 统一字体。
            Font = New Font("Microsoft YaHei UI", 9.0F)

            ' —— 输出路径 ——
            AddLabel("输出文件：", 18, 16)
            ' 输入框位置。
            _outputBox.Location = New Point(96, 13)
            ' 输入框宽度。
            _outputBox.Size = New Size(410, 24)
            ' 默认路径。
            _outputBox.Text = _config.OutputPath
            ' 加入窗体。
            Controls.Add(_outputBox)
            ' 浏览按钮。
            Dim browse As New Button()
            ' 按钮文字。
            browse.Text = "浏览…"
            ' 位置。
            browse.Location = New Point(514, 12)
            ' 尺寸。
            browse.Size = New Size(88, 26)
            ' 点击打开保存对话框。
            AddHandler browse.Click, Sub(s, e) BrowseOutput()
            ' 加入窗体。
            Controls.Add(browse)

            ' —— 视频编码 ——（两个单选放进独立 Panel，才能与封装格式分成两组）
            AddLabel("视频编码：", 18, 56)
            ' 编码组容器。
            Dim encGroup As New Panel()
            ' 位置。
            encGroup.Location = New Point(96, 54)
            ' 尺寸（够放两个单选）。
            encGroup.Size = New Size(460, 26)
            ' 透明背景（继承窗体白色底）。
            encGroup.BackColor = Color.Transparent
            ' H.264 文字。
            _h264.Text = "H.264（兼容性最好）"
            ' 位置（相对 Panel）。
            _h264.Location = New Point(0, 2)
            ' 自动宽度。
            _h264.AutoSize = True
            ' 默认选中。
            _h264.Checked = True
            ' HEVC 文字。
            _hevc.Text = "HEVC / H.265（同画质更小）"
            ' 位置。
            _hevc.Location = New Point(190, 2)
            ' 自动宽度。
            _hevc.AutoSize = True
            ' 加入组容器。
            encGroup.Controls.Add(_h264)
            ' 加入组容器。
            encGroup.Controls.Add(_hevc)
            ' 组容器加入窗体。
            Controls.Add(encGroup)
            ' 切换编码时保持输出扩展名一致（编码本身不影响容器，这里只做体验同步）。
            AddHandler _hevc.CheckedChanged, Sub(s, e) SyncExtension()

            ' —— 封装格式 ——
            AddLabel("封装格式：", 18, 88)
            ' 封装组容器（同样独立分组）。
            Dim muxGroup As New Panel()
            ' 位置。
            muxGroup.Location = New Point(96, 86)
            ' 尺寸。
            muxGroup.Size = New Size(460, 26)
            ' 透明背景。
            muxGroup.BackColor = Color.Transparent
            ' MP4 文字。
            _mp4.Text = "MP4"
            ' 位置。
            _mp4.Location = New Point(0, 2)
            ' 自动宽度。
            _mp4.AutoSize = True
            ' 默认选中。
            _mp4.Checked = True
            ' MKV 文字。
            _mkv.Text = "MKV"
            ' 位置。
            _mkv.Location = New Point(110, 2)
            ' 自动宽度。
            _mkv.AutoSize = True
            ' 加入组容器。
            muxGroup.Controls.Add(_mp4)
            ' 加入组容器。
            muxGroup.Controls.Add(_mkv)
            ' 组容器加入窗体。
            Controls.Add(muxGroup)
            ' 切换封装时同步输出扩展名。
            AddHandler _mkv.CheckedChanged, Sub(s, e) SyncExtension()
            ' MP4 切回来时也同步。
            AddHandler _mp4.CheckedChanged, Sub(s, e) SyncExtension()

            ' —— 帧率 ——
            AddLabel("帧率 (fps)：", 18, 120)
            ' 位置。
            _fps.Location = New Point(96, 117)
            ' 尺寸。
            _fps.Size = New Size(80, 24)
            ' 下限 1。
            _fps.Minimum = 1
            ' 上限 60（SPEC 规定）。
            _fps.Maximum = 60
            ' 默认取界面当前帧率并钳制。
            _fps.Value = Math.Max(1, Math.Min(60, fps))
            ' 加入窗体。
            Controls.Add(_fps)

            ' —— 列数 ——
            AddLabel("字符列数：", 210, 120)
            ' 位置。
            _columns.Location = New Point(288, 117)
            ' 尺寸。
            _columns.Size = New Size(80, 24)
            ' 下限 10。
            _columns.Minimum = Engine.XuMouAsciiEngine.MinColumns
            ' 上限 800。
            _columns.Maximum = Engine.XuMouAsciiEngine.MaxColumns
            ' 默认取界面当前列数并钳制。
            _columns.Value = Math.Max(_columns.Minimum, Math.Min(_columns.Maximum, columns))
            ' 加入窗体。
            Controls.Add(_columns)
            ' 行列联动提示：让用户知道输出分辨率是怎么来的。
            Dim sizeHint As New Label()
            ' 提示文字。
            sizeHint.Text = "字符格 4×8 像素，行数按比例自动计算"
            ' 位置。
            sizeHint.Location = New Point(378, 120)
            ' 尺寸。
            sizeHint.Size = New Size(220, 20)
            ' 灰色文字。
            sizeHint.ForeColor = Color.FromArgb(120, 120, 120)
            ' 加入窗体。
            Controls.Add(sizeHint)

            ' —— 质量 ——
            AddLabel("质量档位：", 18, 154)
            ' 位置。
            _quality.Location = New Point(96, 151)
            ' 尺寸。
            _quality.Size = New Size(170, 24)
            ' 只能选不能输入。
            _quality.DropDownStyle = ComboBoxStyle.DropDownList
            ' 三个质量档（下标即质量值 0/1/2）。
            _quality.Items.AddRange(New Object() {"高（体积大）", "中（推荐）", "低（体积小）"})
            ' 默认“中”。
            _quality.SelectedIndex = 1
            ' 加入窗体。
            Controls.Add(_quality)

            ' —— GPU 加速 ——
            AddLabel("编码加速：", 290, 154)
            ' 位置。
            _gpu.Location = New Point(368, 151)
            ' 尺寸。
            _gpu.Size = New Size(230, 24)
            ' 只能选不能输入。
            _gpu.DropDownStyle = ComboBoxStyle.DropDownList
            ' 五个选项对应 auto / cpu / nvenc / qsv / amf。
            _gpu.Items.AddRange(New Object() {
                "自动（GPU 失败回退 CPU）", "只用 CPU", "NVENC (NVIDIA)", "QSV (Intel)", "AMF (AMD)"
            })
            ' 默认自动。
            _gpu.SelectedIndex = 0
            ' 加入窗体。
            Controls.Add(_gpu)

            ' —— 音频 / 背景填充 ——
            ' 音频复选框文字（强调 apad 修复）。
            _audio.Text = "保留原视频音频（apad 补静音，不截断视频）"
            ' 位置。
            _audio.Location = New Point(18, 190)
            ' 尺寸。
            _audio.Size = New Size(380, 24)
            ' 源有音轨才默认勾选。
            _audio.Checked = hasAudio
            ' 源没音轨时禁用（勾了也没用）。
            _audio.Enabled = hasAudio
            ' 加入窗体。
            Controls.Add(_audio)

            ' 背景填充文字。
            _fill.Text = "背景颜色填充"
            ' 位置。
            _fill.Location = New Point(18, 218)
            ' 尺寸。
            _fill.Size = New Size(200, 24)
            ' 与主界面保持一致。
            _fill.Checked = fillBackground
            ' 加入窗体。
            Controls.Add(_fill)

            ' —— 源信息 ——
            Dim info As Media.MediaInfo = Media.MediaProbe.Probe(inputPath)
            ' 位置。
            _sourceLabel.Location = New Point(18, 252)
            ' 尺寸。
            _sourceLabel.Size = New Size(580, 40)
            ' 第一行固定是文件名。
            Dim srcText As String = "源视频：" & System.IO.Path.GetFileName(inputPath) & vbCrLf
            ' 第二行根据探测结果给出分辨率 / 时长 / 音轨。
            If info.Ok Then
                ' 音轨描述。
                Dim audioDesc As String = If(info.HasAudio, "含音轨", "无音轨")
                ' 拼一行摘要。
                srcText &= $"分辨率 {info.Width}×{info.Height} · 时长 {info.Duration:0.00}s · {audioDesc}"
            Else
                ' 探测失败时给出原因。
                srcText &= "无法读取源信息：" & info.ErrorMessage
            End If
            ' 写入标签。
            _sourceLabel.Text = srcText
            ' 成功用深灰，失败用砖红。
            _sourceLabel.ForeColor = If(info.Ok, Color.FromArgb(40, 40, 40), Color.Firebrick)
            ' 加入窗体。
            Controls.Add(_sourceLabel)

            ' —— ffmpeg 状态 + 定位按钮 ——
            ' 位置。
            _ffmpegLabel.Location = New Point(18, 300)
            ' 尺寸。
            _ffmpegLabel.Size = New Size(470, 40)
            ' 状态文字（含版本首行）。
            _ffmpegLabel.Text = "ffmpeg：" & DescribeFfmpeg()
            ' 有 ffmpeg 绿色，没有砖红。
            _ffmpegLabel.ForeColor = If(Media.FfmpegTools.FindFfmpeg().Length > 0,
                                        Color.FromArgb(30, 120, 60), Color.Firebrick)
            ' 加入窗体。
            Controls.Add(_ffmpegLabel)
            ' 定位按钮：自动查找失败时让用户手动指定 ffmpeg.exe。
            Dim locate As New Button()
            ' 按钮文字。
            locate.Text = "定位 ffmpeg…"
            ' 位置。
            locate.Location = New Point(496, 300)
            ' 尺寸。
            locate.Size = New Size(106, 28)
            ' 点击事件。
            AddHandler locate.Click, Sub(s, e) LocateFfmpeg()
            ' 加入窗体。
            Controls.Add(locate)

            ' —— 长视频保障说明 ——
            Dim note As New Label()
            ' 说明文字（把修复要点直接写在界面上，用户能看懂为什么不会截断）。
            note.Text = "长视频保障：音频用 apad 补静音后再 -shortest，由视频长度收尾；逐帧计数与产物时长双重校验，" &
                        "帧数不足或时长偏差超过 1.5% 会报「导出中断」并删除临时文件；同名文件自动加 _1/_2，绝不覆盖。"
            ' 位置。
            note.Location = New Point(18, 344)
            ' 尺寸。
            note.Size = New Size(584, 70)
            ' 灰色文字。
            note.ForeColor = Color.FromArgb(110, 110, 110)
            ' 加入窗体。
            Controls.Add(note)

            ' —— 开始 / 取消 ——
            Dim start As New Button()
            ' 按钮文字。
            start.Text = "开始导出"
            ' 位置。
            start.Location = New Point(400, 430)
            ' 尺寸。
            start.Size = New Size(100, 32)
            ' 点击：收集参数 → 校验 → 关窗。
            AddHandler start.Click, Sub(s, e) CollectAndClose()
            ' 加入窗体。
            Controls.Add(start)
            ' 取消按钮。
            Dim cancel As New Button()
            ' 按钮文字。
            cancel.Text = "取消"
            ' 位置。
            cancel.Location = New Point(508, 430)
            ' 尺寸。
            cancel.Size = New Size(94, 32)
            ' 取消直接关窗（DialogResult.Cancel）。
            cancel.DialogResult = DialogResult.Cancel
            ' 加入窗体。
            Controls.Add(cancel)
            ' 回车 = 开始导出。
            AcceptButton = start
            ' ESC = 取消。
            CancelButton = cancel
        End Sub

        ''' <summary>加一个说明标签（灰色小字，自动宽度）。</summary>
        Private Sub AddLabel(text As String, x As Integer, y As Integer)
            ' 新建标签。
            Dim label As New Label()
            ' 文字。
            label.Text = text
            ' 位置。
            label.Location = New Point(x, y)
            ' 自动宽度（不同 DPI 下也不会被截断）。
            label.AutoSize = True
            ' 加入窗体。
            Controls.Add(label)
        End Sub

        ''' <summary>切换 MP4/MKV 时把输出扩展名同步过去（避免用户忘了改）。</summary>
        Private Sub SyncExtension()
            ' 目标扩展名由封装格式决定。
            Dim ext As String = If(_mkv.Checked, ".mkv", ".mp4")
            ' 当前输入框里的路径。
            Dim currentPath As String = _outputBox.Text.Trim()
            ' 路径为空时直接用默认主名。
            Dim stem As String
            ' 有路径就保留目录部分与主名。
            If currentPath.Length > 0 Then
                ' 取目录（可能为空 → 当前目录）。
                Dim curDir As String = System.IO.Path.GetDirectoryName(currentPath)
                ' 取主名。
                Dim curName As String = System.IO.Path.GetFileNameWithoutExtension(currentPath)
                ' 拼成新的主名（不含扩展名）。
                stem = System.IO.Path.Combine(If(String.IsNullOrEmpty(curDir), ".", curDir), curName)
            Else
                ' 空路径用默认主名。
                stem = _baseName
            End If
            ' 写回输入框。
            _outputBox.Text = stem & ext
        End Sub

        ''' <summary>浏览输出文件（保存对话框）。</summary>
        Private Sub BrowseOutput()
            ' 保存对话框（按当前封装格式给过滤器）。
            Using dlg As New SaveFileDialog()
                ' 标题。
                dlg.Title = "选择输出文件"
                ' 过滤器随封装格式变化。
                dlg.Filter = If(_mkv.Checked, "Matroska 视频 (*.mkv)|*.mkv", "MP4 视频 (*.mp4)|*.mp4")
                ' 预填当前文件名。
                dlg.FileName = System.IO.Path.GetFileName(_outputBox.Text)
                ' 本程序绝不覆盖，不需要系统的覆盖提示。
                dlg.OverwritePrompt = False
                ' 用户点了确定才写回输入框。
                If dlg.ShowDialog(Me) = DialogResult.OK Then _outputBox.Text = dlg.FileName
            End Using
        End Sub

        ''' <summary>收集界面上的所有参数，做最后校验，然后关闭对话框。</summary>
        Private Sub CollectAndClose()
            ' 输出路径不能为空。
            Dim outPath As String = _outputBox.Text.Trim()
            ' 空路径提示后不关窗。
            If outPath.Length = 0 Then
                ' 提示。
                MessageBox.Show(Me, "请填写输出文件路径。", "提示")
                ' 保留窗口让用户继续填。
                Return
            End If
            ' 输出目录必须存在。
            Dim dir As String = System.IO.Path.GetDirectoryName(System.IO.Path.GetFullPath(outPath))
            ' 目录不存在就提示。
            If String.IsNullOrEmpty(dir) OrElse Not Directory.Exists(dir) Then
                ' 提示具体目录。
                MessageBox.Show(Me, "输出目录不存在：" & dir, "提示")
                ' 不关窗。
                Return
            End If
            ' 输出不能就是源文件。
            If String.Equals(System.IO.Path.GetFullPath(outPath), System.IO.Path.GetFullPath(_config.InputPath),
                             StringComparison.OrdinalIgnoreCase) Then
                ' 提示。
                MessageBox.Show(Me, "输出文件不能与原视频相同。", "提示")
                ' 不关窗。
                Return
            End If
            ' ffmpeg 缺失时不允许导出。
            If Media.FfmpegTools.FindFfmpeg().Length = 0 Then
                ' 提示用户先定位。
                MessageBox.Show(Me, "未找到 ffmpeg，请先点击「定位 ffmpeg…」指定。", "提示")
                ' 不关窗。
                Return
            End If
            ' 把界面值写回参数对象。
            _config.OutputPath = System.IO.Path.GetFullPath(outPath)
            ' 编码：HEVC 还是 H.264。
            _config.Hevc = _hevc.Checked
            ' 封装：MKV 还是 MP4。
            _config.Matroska = _mkv.Checked
            ' 帧率。
            _config.Fps = CInt(_fps.Value)
            ' 列数。
            _config.Columns = CInt(_columns.Value)
            ' 质量档（未选中时按“中”）。
            _config.Quality = If(_quality.SelectedIndex < 0, 1, _quality.SelectedIndex)
            ' 背景填充。
            _config.FillBackground = _fill.Checked
            ' 是否保留音频。
            _config.IncludeAudio = _audio.Checked
            ' 编码器偏好映射（下拉下标 → 引擎关键字）。
            Select Case _gpu.SelectedIndex
                Case 1
                    ' 只用 CPU。
                    _config.EncoderPreference = "cpu"
                Case 2
                    ' NVIDIA NVENC。
                    _config.EncoderPreference = "nvenc"
                Case 3
                    ' Intel QuickSync。
                    _config.EncoderPreference = "qsv"
                Case 4
                    ' AMD AMF。
                    _config.EncoderPreference = "amf"
                Case Else
                    ' 自动（GPU 失败回退 CPU）。
                    _config.EncoderPreference = "auto"
            End Select
            ' 通知主窗体开始导出。
            DialogResult = DialogResult.OK
            ' 关窗。
            Close()
        End Sub

        ''' <summary>定位 ffmpeg：让用户选 exe，跑一次 -version 校验后记住。</summary>
        Private Sub LocateFfmpeg()
            ' 打开文件对话框。
            Using dlg As New OpenFileDialog()
                ' 标题。
                dlg.Title = "请选择 ffmpeg.exe"
                ' 过滤器（默认只显示 ffmpeg.exe）。
                dlg.Filter = "ffmpeg (ffmpeg.exe)|ffmpeg.exe|可执行文件 (*.exe)|*.exe"
                ' 用户取消就返回。
                If dlg.ShowDialog(Me) <> DialogResult.OK Then Return
                ' 校验能不能跑起来（能不能输出版本信息）。
                Dim r = Media.FfmpegTools.Run(dlg.FileName, {"-version"}, 15000)
                ' 退出码 0 且输出里有版本关键字才算有效。
                Dim ok As Boolean = (r.Code = 0 AndAlso r.StdOut.Contains("ffmpeg version"))
                ' 无效直接提示，不记住。
                If Not ok Then
                    ' 提示。
                    MessageBox.Show(Me, "该文件不是可用的 ffmpeg.exe。", "校验失败")
                    ' 结束。
                    Return
                End If
                ' 记住路径（下次启动直接用它）。
                Media.FfmpegTools.Remember(dlg.FileName)
                ' 刷新界面显示。
                _ffmpegLabel.Text = "ffmpeg：" & dlg.FileName
                ' 变成绿色（表示可用）。
                _ffmpegLabel.ForeColor = Color.FromArgb(30, 120, 60)
            End Using
        End Sub

        ''' <summary>生成 ffmpeg 描述文字（路径 + 版本首行）。</summary>
        Private Shared Function DescribeFfmpeg() As String
            ' 定位 ffmpeg。
            Dim p As String = Media.FfmpegTools.FindFfmpeg()
            ' 找不到时给出放置提示。
            If p.Length = 0 Then Return "未找到（请把 ffmpeg.exe 放到程序目录 ffmpeg\ 下，或点右侧按钮指定）"
            ' 顺手带出版本号第一行，便于确认版本。
            Dim r = Media.FfmpegTools.Run(p, {"-version"}, 15000)
            ' 版本首行（默认空）。
            Dim first As String = String.Empty
            ' 正常退出且有输出才解析。
            If r.Code = 0 AndAlso r.StdOut.Length > 0 Then
                ' 找第一个换行。
                Dim nl As Integer = r.StdOut.IndexOf(ChrW(10))
                ' 有换行取前面一段，没有就取全部。
                first = (If(nl > 0, r.StdOut.Substring(0, nl), r.StdOut)).Trim()
            End If
            ' 拼成“路径 + 换行 + 版本”。
            Return p & If(first.Length > 0, vbCrLf & first, String.Empty)
        End Function

    End Class

    ''' <summary>导出进度对话框：进度条 + 文字 + 取消；跨线程安全。</summary>
    Public NotInheritable Class ExportProgressDialog
        Inherits Form

        ' 进度条。
        Private ReadOnly _bar As New ProgressBar()
        ' 进度文字。
        Private ReadOnly _label As New Label()
        ' 取消按钮。
        Private ReadOnly _cancel As New Button()
        ' 取消信号源（传给导出流水线）。
        Private ReadOnly _cts As New CancellationTokenSource()

        ''' <summary>用户是否点了取消（主窗体据此显示“已取消”而不是“失败”）。</summary>
        Public Property CancelRequested As Boolean = False

        ''' <summary>取消令牌，导出线程据此判断是否需要中止。</summary>
        Public ReadOnly Property Token As CancellationToken
            Get
                ' 取内部信号源的令牌。
                Return _cts.Token
            End Get
        End Property

        ''' <summary>构造函数：搭进度界面。</summary>
        Public Sub New()
            ' 标题。
            Text = "正在导出字符视频…"
            ' 固定大小对话框。
            FormBorderStyle = FormBorderStyle.FixedDialog
            ' 没有关闭按钮（只能用“取消”），避免用户误关导致导出线程残留。
            ControlBox = False
            ' 居中于父窗口。
            StartPosition = FormStartPosition.CenterParent
            ' 尺寸。
            ClientSize = New Size(480, 150)
            ' 白底。
            BackColor = Color.White
            ' 统一字体。
            Font = New Font("Microsoft YaHei UI", 9.0F)

            ' 说明文字位置。
            _label.Location = New Point(16, 14)
            ' 说明文字尺寸。
            _label.Size = New Size(448, 46)
            ' 初始文字。
            _label.Text = "正在准备导出…"
            ' 加入窗体。
            Controls.Add(_label)

            ' 进度条位置。
            _bar.Location = New Point(16, 66)
            ' 进度条尺寸。
            _bar.Size = New Size(448, 20)
            ' 进度下限。
            _bar.Minimum = 0
            ' 上限用 1000（千分比，比 100 更细腻）。
            _bar.Maximum = 1000
            ' 加入窗体。
            Controls.Add(_bar)

            ' 取消按钮文字。
            _cancel.Text = "取消"
            ' 位置。
            _cancel.Location = New Point(374, 104)
            ' 尺寸。
            _cancel.Size = New Size(90, 30)
            ' 点击取消。
            AddHandler _cancel.Click, Sub(s, e) RequestCancel()
            ' 加入窗体。
            Controls.Add(_cancel)
        End Sub

        ''' <summary>请求取消：只置标志并发信号，真正的进程回收由导出线程做。</summary>
        Private Sub RequestCancel()
            ' 已经请求过就不重复处理。
            If CancelRequested Then Return
            ' 记录已请求。
            CancelRequested = True
            ' 按钮置灰，防止重复点击。
            _cancel.Enabled = False
            ' 更新提示文字。
            _label.Text = "正在取消…（等待 ffmpeg 回收并删除临时文件）"
            ' 发出取消信号（导出循环每一帧都会检查）。
            _cts.Cancel()
        End Sub

        ''' <summary>进度回调（可能来自工作线程，必须切回 UI 线程更新控件）。</summary>
        Public Sub Report(frames As Long, expected As Long, message As String)
            ' 窗口已释放或句柄还没创建时直接忽略（导出收尾时可能还会回调一次）。
            If IsDisposed OrElse Not IsHandleCreated Then Return
            ' 窗口正在关闭时 BeginInvoke 可能抛异常，忽略即可。
            Try
                ' BeginInvoke 异步排队，不阻塞导出线程（同步 Invoke 在取消时会死锁）。
                BeginInvoke(New Action(
                    Sub()
                        ' 二次保护：排队期间窗口可能已经被释放。
                        If IsDisposed Then Return
                        ' 更新说明文字。
                        _label.Text = message
                        ' 期望帧数已知时更新进度条（千分比）。
                        If expected > 0 Then
                            ' 换算成千分比并封顶 1000。
                            Dim v As Integer = CInt(Math.Min(1000L, frames * 1000 \ expected))
                            ' 设置进度。
                            _bar.Value = v
                        End If
                    End Sub))
            Catch ex As Exception
                ' 窗口关闭过程中的异常忽略。
            End Try
        End Sub

    End Class

End Namespace
