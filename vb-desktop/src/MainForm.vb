' 徐某 ASCII 视频渲染器主窗体（VB.NET WinForms 版）。
' 职责：把“菜单 + 字符画画布 + 右侧控制面板 + 状态栏”组装起来，串起打开 / 播放 / 暂停 / 停止、
' 列数 / 帧率 / 音量调节、背景填充、保存 PNG、导出 TXT、导出整段字符视频，以及拖拽与快捷键。
' 为什么主窗体单独一个文件：它是唯一持有 UI 线程与播放引擎引用的地方，
' 渲染算法（Engine）、媒体探测（Media）、导出流水线（Export）都通过公开方法被它调用，职责边界清楚。
' 用到的知识：WinForms 布局与事件、Timer 轮询“最新帧”（渲染跟不上时自然丢帧）、
' 自绘画布（等比居中 + 最近邻放大）、跨线程更新进度、DialogResult 串联导出对话框、Async/Await 跑后台导出。

Imports System
Imports System.Collections.Generic
Imports System.Drawing
Imports System.Drawing.Imaging
Imports System.IO
Imports System.Reflection
Imports System.Threading.Tasks
Imports System.Windows.Forms
Imports XuMouAscii.Engine
Imports XuMouAscii.Export
Imports XuMouAscii.Media
Imports XuMouAscii.Ui

Namespace XuMouAscii

    ''' <summary>主窗口：徐某 ASCII 视频渲染器的全部交互入口。</summary>
    Public NotInheritable Class MainForm
        Inherits Form

        ' 渲染引擎单例（图集只解码一次，全进程共用）。
        Private ReadOnly _engine As XuMouAsciiEngine = XuMouAsciiEngine.Instance
        ' 播放引擎（ffmpeg 解码 + ffplay 声音）。
        Private ReadOnly _player As New PlaybackEngine()
        ' 字符画画布。
        Private ReadOnly _canvas As New AsciiCanvas()
        ' 状态栏左侧提示。
        Private ReadOnly _statusLeft As New ToolStripStatusLabel()
        ' 状态栏右侧尺寸信息。
        Private ReadOnly _statusRight As New ToolStripStatusLabel()
        ' 列数滑块。
        Private ReadOnly _colBar As New TrackBar()
        ' 列数数值标签。
        Private ReadOnly _colValue As New Label()
        ' 帧率滑块。
        Private ReadOnly _fpsBar As New TrackBar()
        ' 帧率数值标签。
        Private ReadOnly _fpsValue As New Label()
        ' 音量滑块。
        Private ReadOnly _volBar As New TrackBar()
        ' 音量数值标签。
        Private ReadOnly _volValue As New Label()
        ' 背景颜色填充开关。
        Private ReadOnly _fillBox As New CheckBox()
        ' 播放 / 暂停按钮（文字随状态变化）。
        Private ReadOnly _playBtn As New Button()
        ' 播放引擎是否处于“播放中”（用于按钮文字与结束检测）。
        Private _playing As Boolean = False
        ' 当前显示的字符画（保存 PNG 用；切换时旧位图要 Dispose，否则长视频会内存泄漏）。
        Private _art As Bitmap = Nothing
        ' 视频模式下的最新一帧网格（导出 TXT 用，避免二次缩放导致比例不一致）。
        Private _lastGrid As Byte() = Nothing
        ' 网格行数。
        Private _gridRows As Integer = 0
        ' 生成 _lastGrid 时使用的列数（导出 TXT 必须用它，否则列数一变网格就对不上）。
        Private _gridCols As Integer = 0
        ' 图片模式下的原图 RGB。
        Private _imageRgb As Byte() = Nothing
        ' 图片宽度。
        Private _imageW As Integer = 0
        ' 图片高度。
        Private _imageH As Integer = 0
        ' 当前是否处于视频模式（否则是图片或空状态）。
        Private _videoMode As Boolean = False
        ' 暂停位置（秒），用于“继续播放”。
        Private _resumeSeconds As Double = 0
        ' 上一次渲染过的帧序号，序号没变就不重绘。
        Private _lastSeq As Long = -1
        ' 轮询“最新帧”的定时器（15ms 一跳，渲染按需进行）。
        Private ReadOnly _tick As New System.Windows.Forms.Timer()
        ' 参数调整防抖定时器（拖动滑块时不要每 1 像素就重启 ffmpeg）。
        Private ReadOnly _debounce As New System.Windows.Forms.Timer()
        ' 右侧控制面板（视图菜单可以隐藏它）。
        Private _sidePanel As Panel = Nothing

        ''' <summary>构造函数：设置窗口属性并搭建全部控件；initialFile 非空时启动后自动打开。</summary>
        Public Sub New(Optional initialFile As String = Nothing)
            ' 标题栏（含署名与版本风格名）。
            Text = "徐某 ASCII 视频渲染器 · V6 字符视频·跨平台·视频/TXT导出"
            ' 初始窗口尺寸，足够显示 300 列字符画。
            ClientSize = New Size(1180, 740)
            ' 最小尺寸，防止布局被挤坏。
            MinimumSize = New Size(900, 600)
            ' 白底 + 系统浅灰，保持“默认系统样式、不花哨”。
            BackColor = Color.FromArgb(245, 245, 245)
            ' 统一字体（中文用微软雅黑 UI）。
            Font = New Font("Microsoft YaHei UI", 9.0F)
            ' 允许把文件拖进窗口。
            AllowDrop = True
            ' 键盘事件先给窗体（空格播放 / 暂停）。
            KeyPreview = True
            ' 从内嵌资源设置窗体图标（任务栏 / 标题栏）。
            TryLoadIcon()

            ' 先放画布（Fill），再放右侧面板（Right），最后是菜单和状态栏（Dock 顺序会影响布局）。
            _canvas.Dock = DockStyle.Fill
            ' 空状态提示文字。
            _canvas.HintText = "把视频或图片拖到这里" & vbCrLf & "或点击右侧「打开视频 / 打开图片」"
            ' 加入窗体。
            Controls.Add(_canvas)

            ' 右侧控制面板（内部构建控件）。
            _sidePanel = BuildSidePanel()
            ' 加入窗体。
            Controls.Add(_sidePanel)

            ' 状态栏：左提示 + 右尺寸信息。
            Dim status As New StatusStrip()
            ' 左侧标签自动占满剩余宽度。
            _statusLeft.Spring = True
            ' 左对齐。
            _statusLeft.TextAlign = ContentAlignment.MiddleLeft
            ' 初始提示。
            _statusLeft.Text = "就绪 · 拖入视频或图片开始"
            ' 右侧右对齐。
            _statusRight.TextAlign = ContentAlignment.MiddleRight
            ' 初始尺寸信息（署名徐某）。
            _statusRight.Text = "无图像 · 字符 4×8 px · 徐某"
            ' 加入左侧标签。
            status.Items.Add(_statusLeft)
            ' 加入右侧标签。
            status.Items.Add(_statusRight)
            ' 状态栏加入窗体。
            Controls.Add(status)

            ' 菜单栏最后加，保证 Dock 顺序正确（贴顶部）。
            Dim menu As MenuStrip = BuildMenu()
            ' 指定主菜单（快捷键才能生效）。
            MainMenuStrip = menu
            ' 菜单加入窗体。
            Controls.Add(menu)

            ' 轮询定时器：15ms 查询一次是否来了新帧。
            _tick.Interval = 15
            ' 每次 Tick 检查最新帧。
            AddHandler _tick.Tick, Sub(s, e) PollFrame()
            ' 启动轮询。
            _tick.Start()

            ' 防抖定时器：滑块停止变动 350ms 后再应用参数。
            _debounce.Interval = 350
            ' Tick 里只执行一次然后停表。
            AddHandler _debounce.Tick, Sub(s, e)
                ' 停表，避免重复触发。
                _debounce.[Stop]()
                ' 应用列数 / 帧率 / 音量。
                ApplySettings()
            End Sub

            ' 拖拽进入：决定鼠标光标。
            AddHandler Me.DragEnter, AddressOf HandleDragEnter
            ' 拖拽放下：打开文件。
            AddHandler Me.DragDrop, AddressOf HandleDragDrop
            ' 关闭时释放资源（停 ffmpeg、释放位图）。
            AddHandler Me.FormClosing, Sub(s, e) Cleanup()
            ' 带文件参数启动时，窗口显示后立刻打开它（等价于拖入）。
            If Not String.IsNullOrWhiteSpace(initialFile) AndAlso File.Exists(initialFile) Then
                ' Shown 事件里打开（此时句柄已创建，能正常弹提示框）。
                AddHandler Me.Shown, Sub(s, e) OpenFile(initialFile)
            End If
        End Sub

        ''' <summary>从内嵌资源加载窗体图标（exe 图标由工程 ApplicationIcon 指定）。</summary>
        Private Sub TryLoadIcon()
            ' 图标缺失不影响功能，异常直接忽略。
            Try
                ' 当前程序集。
                Dim asm As Assembly = Assembly.GetExecutingAssembly()
                ' 取内嵌的 App.ico。
                Dim s As Stream = asm.GetManifestResourceStream("App.ico")
                ' 取到才设置。
                If s IsNot Nothing Then Icon = New Icon(s)
            Catch ex As Exception
                ' 忽略：没有图标也能正常使用。
            End Try
        End Sub

        ''' <summary>构建菜单：文件 / 播放 / 视图 / 帮助（SPEC 第 5 节）。</summary>
        Private Function BuildMenu() As MenuStrip
            ' 菜单栏容器。
            Dim menu As New MenuStrip()

            ' —— 文件 ——
            Dim fileMenu As New ToolStripMenuItem("文件(&F)")
            ' 打开视频（Ctrl+O）。
            fileMenu.DropDownItems.Add(CreateMenuItem("打开视频…(&O)", Keys.Control Or Keys.O, Sub()
                ' 弹打开对话框。
                OpenVideoDialog()
            End Sub))
            ' 打开图片（无快捷键）。
            fileMenu.DropDownItems.Add(CreateMenuItem("打开图片…(&I)", Keys.None, Sub()
                ' 弹打开对话框。
                OpenImageDialog()
            End Sub))
            ' 分隔线。
            fileMenu.DropDownItems.Add(New ToolStripSeparator())
            ' 保存当前字符画（Ctrl+S）。
            fileMenu.DropDownItems.Add(CreateMenuItem("保存当前字符画…(&S)", Keys.Control Or Keys.S, Sub()
                ' 保存 PNG/JPEG。
                SavePng()
            End Sub))
            ' 导出字符视频（Ctrl+E）。
            fileMenu.DropDownItems.Add(CreateMenuItem("导出字符视频…(&E)", Keys.Control Or Keys.E, Sub()
                ' 弹导出对话框并跑后台导出。
                ExportVideoAsync()
            End Sub))
            ' 导出当前画面 TXT（Ctrl+T）。
            fileMenu.DropDownItems.Add(CreateMenuItem("导出当前画面 TXT…(&T)", Keys.Control Or Keys.T, Sub()
                ' 导出 TXT。
                ExportTxt()
            End Sub))
            ' 分隔线。
            fileMenu.DropDownItems.Add(New ToolStripSeparator())
            ' 退出（Ctrl+Q）。
            fileMenu.DropDownItems.Add(CreateMenuItem("退出(&Q)", Keys.Control Or Keys.Q, Sub()
                ' 关窗（会触发 FormClosing → Cleanup）。
                Close()
            End Sub))

            ' —— 播放 ——
            Dim playMenu As New ToolStripMenuItem("播放(&P)")
            ' 播放 / 暂停（空格由 OnKeyDown 处理）。
            playMenu.DropDownItems.Add(CreateMenuItem("播放 / 暂停（空格）", Keys.None, Sub()
                ' 切换播放状态。
                TogglePlay()
            End Sub))
            ' 停止。
            playMenu.DropDownItems.Add(CreateMenuItem("停止(&S)", Keys.None, Sub()
                ' 停止播放并回到起点。
                StopPlayback()
            End Sub))

            ' —— 视图 ——
            Dim viewMenu As New ToolStripMenuItem("视图(&V)")
            ' 控制面板显隐开关。
            Dim togglePanel As New ToolStripMenuItem("显示控制面板(&C)")
            ' 默认显示。
            togglePanel.Checked = True
            ' 点击自动切换勾选状态。
            togglePanel.CheckOnClick = True
            ' 点击时切换可见性。
            AddHandler togglePanel.Click, Sub(s, e) ToggleSidePanel()
            ' 加入视图菜单。
            viewMenu.DropDownItems.Add(togglePanel)

            ' —— 帮助 ——
            Dim helpMenu As New ToolStripMenuItem("帮助(&H)")
            ' 关于对话框。
            helpMenu.DropDownItems.Add(CreateMenuItem("关于(&A)", Keys.None, Sub()
                ' 模态显示关于框。
                Using dlg As New AboutDialog()
                    ' 以本窗体为父窗口。
                    dlg.ShowDialog(Me)
                End Using
            End Sub))

            ' 依次加入四个顶级菜单。
            menu.Items.Add(fileMenu)
            ' 播放菜单。
            menu.Items.Add(playMenu)
            ' 视图菜单。
            menu.Items.Add(viewMenu)
            ' 帮助菜单。
            menu.Items.Add(helpMenu)
            ' 返回菜单栏。
            Return menu
        End Function

        ''' <summary>创建一个菜单项（带快捷键与点击动作）。</summary>
        Private Shared Function CreateMenuItem(text As String, shortcut As Keys, onClick As Action) As ToolStripMenuItem
            ' 新建菜单项。
            Dim item As New ToolStripMenuItem(text)
            ' 非空才设置快捷键。
            If shortcut <> Keys.None Then item.ShortcutKeys = shortcut
            ' 点击时执行传入的动作。
            AddHandler item.Click, Sub(s, e) onClick.Invoke()
            ' 返回菜单项。
            Return item
        End Function

        ''' <summary>构建右侧控制面板（按 SPEC 第 5 节的顺序排列）。</summary>
        Private Function BuildSidePanel() As Panel
            ' 面板本体。
            Dim panel As New Panel()
            ' 贴右侧。
            panel.Dock = DockStyle.Right
            ' 固定宽度（够放 236px 的按钮）。
            panel.Width = 268
            ' 浅灰白背景。
            panel.BackColor = Color.FromArgb(250, 250, 250)
            ' 内边距。
            panel.Padding = New Padding(12)
            ' 内容超高时可滚动。
            panel.AutoScroll = True
            ' 垂直游标（从上往下排控件）。
            Dim y As Integer = 10

            ' 打开视频按钮。
            AddButton(panel, "打开视频 (Ctrl+O)", y, Sub(s, e) OpenVideoDialog())
            ' 打开图片按钮。
            AddButton(panel, "打开图片", y, Sub(s, e) OpenImageDialog())
            ' 播放 / 暂停按钮（文字随状态变化）。
            _playBtn.Text = "播放 / 暂停（空格）"
            ' 位置。
            _playBtn.Location = New Point(12, y)
            ' 尺寸。
            _playBtn.Size = New Size(236, 32)
            ' 点击切换播放。
            AddHandler _playBtn.Click, Sub(s, e) TogglePlay()
            ' 加入面板。
            panel.Controls.Add(_playBtn)
            ' 游标下移一行按钮高度 + 间距。
            y += 38
            ' 停止按钮。
            AddButton(panel, "停止", y, Sub(s, e) StopPlayback())
            ' 保存 PNG 按钮。
            AddButton(panel, "保存字符画 PNG (Ctrl+S)", y, Sub(s, e) SavePng())
            ' 导出视频按钮。
            AddButton(panel, "导出字符视频 (Ctrl+E)", y, Sub(s, e) ExportVideoAsync())
            ' 导出 TXT 按钮。
            AddButton(panel, "导出当前画面 TXT (Ctrl+T)", y, Sub(s, e) ExportTxt())

            ' 分隔线前留一点间距。
            y += 6
            ' 3D 边框细线当分隔符。
            Dim sep As New Label()
            ' 固定 3D 边框。
            sep.BorderStyle = BorderStyle.Fixed3D
            ' 位置。
            sep.Location = New Point(12, y)
            ' 尺寸（2 像素高）。
            sep.Size = New Size(236, 2)
            ' 加入面板。
            panel.Controls.Add(sep)
            ' 游标下移。
            y += 14

            ' 列数滑块：10~800，默认 300。
            y = AddSlider(panel, y, "字符列数", _colBar, 10, 800, 300, _colValue,
                          Function(v As Integer) v.ToString(), Sub(s, e) OnSliderChanged())
            ' 帧率滑块：1~60，默认 24。
            y = AddSlider(panel, y, "帧率 (fps)", _fpsBar, 1, 60, 24, _fpsValue,
                          Function(v As Integer) v.ToString() & " fps", Sub(s, e) OnSliderChanged())
            ' 音量滑块：0~100，默认 50。
            y = AddSlider(panel, y, "音量", _volBar, 0, 100, 50, _volValue,
                          Function(v As Integer) v.ToString(), Sub(s, e) OnSliderChanged())

            ' 背景颜色填充开关。
            _fillBox.Text = "背景颜色填充"
            ' 位置。
            _fillBox.Location = New Point(14, y)
            ' 尺寸。
            _fillBox.Size = New Size(200, 24)
            ' 默认开（与原版一致）。
            _fillBox.Checked = True
            ' 勾选变化立刻重新应用参数。
            AddHandler _fillBox.CheckedChanged, Sub(s, e) ApplySettings()
            ' 加入面板。
            panel.Controls.Add(_fillBox)
            ' 游标下移。
            y += 32

            ' 版本说明标签。
            Dim version As New Label()
            ' 位置。
            version.Location = New Point(12, y)
            ' 尺寸。
            version.Size = New Size(240, 96)
            ' 深灰色。
            version.ForeColor = Color.FromArgb(90, 90, 90)
            ' 版本说明正文。
            version.Text = "版本 6.3" & vbCrLf &
                           "播放：随包 ffmpeg 解码 + ffplay 发声" & vbCrLf &
                           "显示：等比最大填满窗口，字符格 4×8 px" & vbCrLf &
                           "导出：H.264/HEVC、MP4/MKV、GPU 自动回退" & vbCrLf &
                           "长视频：apad + 帧数/时长双校验，绝不截断"
            ' 加入面板。
            panel.Controls.Add(version)
            ' 游标下移。
            y += 104

            ' 提示文字标签。
            Dim tip As New Label()
            ' 位置。
            tip.Location = New Point(12, y)
            ' 尺寸。
            tip.Size = New Size(240, 60)
            ' 暖棕色（提示可读性更好）。
            tip.ForeColor = Color.FromArgb(140, 100, 30)
            ' 提示正文。
            tip.Text = "提示：可把视频/图片直接拖进窗口。" & vbCrLf & "列数越大越清晰，但渲染与导出更慢。"
            ' 加入面板。
            panel.Controls.Add(tip)
            ' 返回面板。
            Return panel
        End Function

        ''' <summary>往面板里加一个整宽按钮（ByRef 游标自动下移）。</summary>
        Private Shared Sub AddButton(panel As Panel, text As String, ByRef y As Integer, onClick As EventHandler)
            ' 新建按钮。
            Dim btn As New Button()
            ' 按钮文字。
            btn.Text = text
            ' 位置。
            btn.Location = New Point(12, y)
            ' 尺寸（面板宽 268 - 左右边距）。
            btn.Size = New Size(236, 32)
            ' 绑定点击事件。
            AddHandler btn.Click, onClick
            ' 加入面板。
            panel.Controls.Add(btn)
            ' 游标下移一行按钮高度 + 6 像素间距。
            y += 38
        End Sub

        ''' <summary>往面板里加一组“标题 + 数值 + 滑块”，返回新的垂直游标。</summary>
        Private Shared Function AddSlider(panel As Panel, y As Integer, title As String, bar As TrackBar,
                                         minValue As Integer, maxValue As Integer, value As Integer,
                                         valueLabel As Label, format As Func(Of Integer, String),
                                         onChanged As EventHandler) As Integer
            ' 标题标签。
            Dim titleLabel As New Label()
            ' 标题文字。
            titleLabel.Text = title
            ' 位置。
            titleLabel.Location = New Point(12, y)
            ' 自动宽度。
            titleLabel.AutoSize = True
            ' 加入面板。
            panel.Controls.Add(titleLabel)
            ' 数值标签（右对齐，跟着滑块实时变化）。
            valueLabel.Text = format(value)
            ' 位置（帖面板右侧）。
            valueLabel.Location = New Point(150, y)
            ' 尺寸。
            valueLabel.Size = New Size(98, 20)
            ' 右对齐。
            valueLabel.TextAlign = ContentAlignment.MiddleRight
            ' 蓝色数字（和标题区分）。
            valueLabel.ForeColor = Color.FromArgb(20, 90, 170)
            ' 加入面板。
            panel.Controls.Add(valueLabel)
            ' 游标移到滑块行（留足行高，避免原生 TrackBar 覆盖标题）。
            y += 24
            ' 滑块下限。
            bar.Minimum = minValue
            ' 滑块上限。
            bar.Maximum = maxValue
            ' 默认值（钳制在合法区间内，否则 TrackBar 会抛异常）。
            bar.Value = Math.Max(minValue, Math.Min(maxValue, value))
            ' 刻度密度：分成 10 段。
            bar.TickFrequency = Math.Max(1, (maxValue - minValue) \ 10)
            ' 滑块位置。
            bar.Location = New Point(8, y)
            ' 滑块尺寸。
            bar.Size = New Size(244, 45)
            ' 方向键步长。
            bar.SmallChange = 1
            ' 翻页步长。
            bar.LargeChange = Math.Max(1, (maxValue - minValue) \ 20)
            ' 值变化时刷新数字并通知外部。
            AddHandler bar.ValueChanged, Sub(s, e)
                ' 更新数值标签。
                valueLabel.Text = format(bar.Value)
                ' 有回调才调用（防止空引用）。
                If onChanged IsNot Nothing Then onChanged.Invoke(s, e)
            End Sub
            ' 加入面板。
            panel.Controls.Add(bar)
            ' 返回新游标（滑块高 45 + 18 像素间隔）。
            Return y + 45 + 18
        End Function

        ''' <summary>滑块变化：图片模式立即重渲染，视频模式交给防抖定时器。</summary>
        Private Sub OnSliderChanged()
            ' 图片模式：静态图，直接重画。
            If Not _videoMode Then
                ' 立即重渲染。
                RenderImage()
                ' 结束。
                Return
            End If
            ' 视频模式：重启播放代价大，等用户松手 350ms 后再处理。
            _debounce.[Stop]()
            ' 重新开始计时。
            _debounce.Start()
        End Sub

        ''' <summary>把当前列数 / 帧率 / 音量 / 填充开关应用到播放引擎与渲染。</summary>
        Private Sub ApplySettings()
            ' 先把参数同步给播放引擎（列数 / 帧率 / 音量）。
            _player.Configure(_colBar.Value, _fpsBar.Value, _volBar.Value)
            ' 视频模式需要按新参数重新解码。
            If _videoMode Then
                ' 正在播放就在原地重启（列数 / 帧率变了必须重新解码；ffplay 音量也只能重启生效）。
                If _playing Then
                    ' 记住当前位置。
                    Dim pos As Double = _player.Pause()
                    ' 强制下一帧重绘。
                    _lastSeq = -1
                    ' 从同一位置继续。
                    _player.StartPlayback(pos)
                Else
                    ' 暂停状态也要让下一帧按新参数重画。
                    _lastSeq = -1
                    ' 提示用户。
                    SetStatus("列数/帧率已修改，点击播放后按新参数渲染")
                End If
                ' 立即用当前帧按新列数重画一次（旧网格尺寸不符时 RenderVideoFrame 会自行跳过）。
                Dim grid As Byte() = _lastGrid
                ' 有网格才重画。
                If grid IsNot Nothing Then RenderVideoFrame(grid)
            Else
                ' 图片模式：重画静态字符画。
                RenderImage()
            End If
            ' 刷新状态栏。
            UpdateStatus()
        End Sub

        ''' <summary>打开视频文件对话框。</summary>
        Private Sub OpenVideoDialog()
            ' 构造打开对话框。
            Using dlg As New OpenFileDialog()
                ' 标题。
                dlg.Title = "打开视频"
                ' 常见视频扩展名。
                dlg.Filter = "视频文件|*.mp4;*.avi;*.mkv;*.mov;*.wmv;*.flv;*.webm;*.m4v;*.ts;*.mpg;*.mpeg|所有文件 (*.*)|*.*"
                ' 用户点确定才打开。
                If dlg.ShowDialog(Me) = DialogResult.OK Then OpenFile(dlg.FileName)
            End Using
        End Sub

        ''' <summary>打开图片文件对话框。</summary>
        Private Sub OpenImageDialog()
            ' 构造打开对话框。
            Using dlg As New OpenFileDialog()
                ' 标题。
                dlg.Title = "打开图片"
                ' 常见图片扩展名。
                dlg.Filter = "图片文件|*.bmp;*.png;*.jpg;*.jpeg;*.gif;*.webp;*.tif;*.tiff|所有文件 (*.*)|*.*"
                ' 用户点确定才打开。
                If dlg.ShowDialog(Me) = DialogResult.OK Then OpenFile(dlg.FileName)
            End Using
        End Sub

        ''' <summary>按扩展名判断是视频还是图片，然后分别打开。</summary>
        Private Sub OpenFile(path As String)
            ' 扩展名转小写便于比较。
            Dim ext As String = System.IO.Path.GetExtension(path).ToLowerInvariant()
            ' 图片扩展名集合。
            Dim imageExts As String() = {".bmp", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".tif", ".tiff"}
            ' 是图片就走图片分支。
            If Array.IndexOf(imageExts, ext) >= 0 Then
                ' 打开图片。
                OpenImage(path)
            Else
                ' 其它一律当视频，交给 ffmpeg 判断。
                OpenVideo(path)
            End If
        End Sub

        ''' <summary>打开图片：读入 RGB 后渲染一张静态字符画。</summary>
        Private Sub OpenImage(path As String)
            ' 先停止正在播放的视频（否则 ffmpeg 还在跑，白占 CPU 和文件句柄）。
            StopPlayback()
            ' 读图（失败时给原因）。
            Dim rgb As Byte() = Nothing
            ' 宽。
            Dim w As Integer = 0
            ' 高。
            Dim h As Integer = 0
            ' 错误描述。
            Dim err As String = String.Empty
            ' 读取失败就提示并保持原状态。
            If Not ImageLoader.LoadRgb(path, rgb, w, h, err) Then
                ' 弹提示。
                MessageBox.Show(Me, "无法打开图片：" & vbCrLf & err, "打开失败",
                                MessageBoxButtons.OK, MessageBoxIcon.Warning)
                ' 结束。
                Return
            End If
            ' 记录图片模式状态。
            _imageRgb = rgb
            ' 记录宽。
            _imageW = w
            ' 记录高。
            _imageH = h
            ' 切到图片模式。
            _videoMode = False
            ' 清掉视频网格（TXT 导出会改用原图重算）。
            _lastGrid = Nothing
            ' 渲染字符画。
            RenderImage()
            ' 状态栏提示。
            SetStatus($"已打开图片：{System.IO.Path.GetFileName(path)}（{w}×{h}）")
        End Sub

        ''' <summary>用当前图片与列数渲染字符画。</summary>
        Private Sub RenderImage()
            ' 取当前图片 RGB（没有就什么都不做）。
            Dim rgb As Byte() = _imageRgb
            ' 没有图片直接返回。
            If rgb Is Nothing Then Return
            ' 记录行数（ByRef）。
            Dim rows As Integer = 0
            ' 渲染成位图。
            Dim art As Bitmap = _engine.RenderFrame(rgb, _imageW, _imageH, _colBar.Value, _fillBox.Checked, rows)
            ' 渲染失败保持原样。
            If art Is Nothing Then Return
            ' 换图并释放旧图。
            ReplaceArt(art)
            ' 记录行数供状态栏显示。
            _gridRows = rows
            ' 刷新状态栏。
            UpdateStatus()
        End Sub

        ''' <summary>打开视频并开始播放。</summary>
        Private Sub OpenVideo(path As String)
            ' 清掉图片模式状态。
            _imageRgb = Nothing
            ' 宽清零。
            _imageW = 0
            ' 高清零。
            _imageH = 0
            ' 清视频网格。
            _lastGrid = Nothing
            ' 打开并探测（顺带同步列数 / 帧率 / 音量）。
            Dim info As MediaInfo = _player.Open(path, _colBar.Value, _fpsBar.Value, _volBar.Value)
            ' 探测失败就回到空状态并提示。
            If Not info.Ok Then
                ' 退出视频模式。
                _videoMode = False
                ' 状态栏提示。
                SetStatus("打开视频失败：" & info.ErrorMessage)
                ' 弹窗告知原因。
                MessageBox.Show(Me, "无法打开该视频：" & vbCrLf & info.ErrorMessage, "打开失败",
                                MessageBoxButtons.OK, MessageBoxIcon.Warning)
                ' 结束。
                Return
            End If
            ' 标记视频模式。
            _videoMode = True
            ' 从头开始。
            _resumeSeconds = 0
            ' 强制首帧渲染。
            _lastSeq = -1
            ' 引擎参数与界面保持同步。
            _player.Configure(_colBar.Value, _fpsBar.Value, _volBar.Value)
            ' 开始播放。
            Dim started As Boolean = _player.StartPlayback(0)
            ' 记录播放状态。
            _playing = started
            ' 更新按钮文字。
            _playBtn.Text = If(started, "暂停（空格）", "播放 / 暂停（空格）")
            ' 状态栏区分“在播放”和“打开了但播不了”。
            If started Then
                ' 播放中的提示。
                SetStatus($"正在播放：{System.IO.Path.GetFileName(path)}（{info.Width}×{info.Height}，{info.Duration:0.0}s）")
            Else
                ' 启动失败的提示（多半是缺 ffmpeg）。
                SetStatus($"已打开：{System.IO.Path.GetFileName(path)}，但播放启动失败（请检查 ffmpeg）")
            End If
            ' 刷新右侧尺寸信息。
            UpdateStatus()
        End Sub

        ''' <summary>播放 / 暂停切换。</summary>
        Private Sub TogglePlay()
            ' 没有视频不能播。
            If Not _videoMode Then
                ' 提示。
                SetStatus("请先打开一个视频")
                ' 结束。
                Return
            End If
            ' 正在播放 → 暂停。
            If _playing Then
                ' 记住位置并杀进程。
                _resumeSeconds = _player.Pause()
                ' 状态改为暂停。
                _playing = False
                ' 按钮文字复位。
                _playBtn.Text = "播放 / 暂停（空格）"
                ' 状态栏显示暂停位置。
                SetStatus($"已暂停在 {_resumeSeconds:0.00}s")
            Else
                ' 暂停 → 继续播放（从暂停位置）。
                _player.Configure(_colBar.Value, _fpsBar.Value, _volBar.Value)
                ' 强制重绘下一帧。
                _lastSeq = -1
                ' 从暂停位置继续。
                _playing = _player.StartPlayback(_resumeSeconds)
                ' 按结果更新按钮文字。
                _playBtn.Text = If(_playing, "暂停（空格）", "播放 / 暂停（空格）")
                ' 状态栏提示。
                SetStatus(If(_playing, $"继续播放（{_resumeSeconds:0.00}s）", "继续播放失败（ffmpeg 未就绪）"))
            End If
            ' 刷新状态栏右侧。
            UpdateStatus()
        End Sub

        ''' <summary>停止播放并回到起点。</summary>
        Private Sub StopPlayback()
            ' 没有视频就没必要停。
            If Not _videoMode Then Return
            ' 杀子进程。
            _player.StopPlayback()
            ' 状态复位。
            _playing = False
            ' 回到起点。
            _resumeSeconds = 0
            ' 强制重绘。
            _lastSeq = -1
            ' 按钮文字复位。
            _playBtn.Text = "播放 / 暂停（空格）"
            ' 状态栏提示。
            SetStatus("已停止")
            ' 刷新状态栏。
            UpdateStatus()
        End Sub

        ''' <summary>轮询最新一帧（定时器回调）：有新帧就渲染，播放到结尾就提示。</summary>
        Private Sub PollFrame()
            ' 图片模式不需要轮询。
            If Not _videoMode Then Return
            ' 取最新帧与序号（元组返回）。
            Dim latest = _player.Latest()
            ' 拆出帧与序号。
            Dim frame As Byte() = latest.Frame
            ' 序号。
            Dim seq As Long = latest.Seq
            ' 有新帧且序号变了才渲染。
            If frame IsNot Nothing AndAlso seq <> _lastSeq Then
                ' 记住已渲染的序号。
                _lastSeq = seq
                ' 渲染这一帧。
                RenderVideoFrame(frame)
            End If
            ' 播放引擎已停止但界面还认为在播：说明播放到结尾了。
            If _playing AndAlso Not _player.Playing AndAlso seq <> 0 AndAlso frame IsNot Nothing Then
                ' 状态改为停止。
                _playing = False
                ' 按钮文字复位。
                _playBtn.Text = "播放 / 暂停（空格）"
                ' 状态栏提示。
                SetStatus("播放结束（点击播放可从头再看）")
            End If
        End Sub

        ''' <summary>把一帧网格渲染成字符画并显示。</summary>
        Private Sub RenderVideoFrame(grid As Byte())
            ' 当前列数。
            Dim cols As Integer = _colBar.Value
            ' 按源分辨率换算行数。
            Dim rows As Integer = _engine.RowCount(_player.Info.Width, _player.Info.Height, cols)
            ' 网格字节数必须与列×行×3 一致，否则说明是旧参数下的帧，丢弃。
            If rows <= 0 OrElse grid.Length < cols * rows * 3 Then
                ' 让下一帧重新尝试。
                _lastSeq = -1
                ' 结束。
                Return
            End If
            ' 渲染这一帧。
            Dim art As Bitmap = _engine.RenderGrid(grid, cols, rows, _fillBox.Checked)
            ' 渲染失败保持原画面。
            If art Is Nothing Then Return
            ' 换图并释放旧图。
            ReplaceArt(art)
            ' 保存网格供导出 TXT（与屏幕像素完全一致）。
            _lastGrid = grid
            ' 记录行数。
            _gridRows = rows
            ' 记录列数（TXT 导出要用同一组行列）。
            _gridCols = cols
            ' 刷新状态栏尺寸。
            UpdateStatus()
        End Sub

        ''' <summary>替换当前字符画位图（旧位图必须释放，否则长视频会内存泄漏）。</summary>
        Private Sub ReplaceArt(art As Bitmap)
            ' 先记住旧位图。
            Dim old As Bitmap = _art
            ' 换新引用。
            _art = art
            ' 画布指向新图。
            _canvas.SetArt(art)
            ' 释放旧图（画布已经不再引用它）。
            If old IsNot Nothing Then old.Dispose()
        End Sub

        ''' <summary>刷新状态栏右侧的尺寸信息。</summary>
        Private Sub UpdateStatus()
            ' 当前列数。
            Dim cols As Integer = _colBar.Value
            ' 行数（默认 0 = 无图像）。
            Dim rows As Integer = 0
            ' 视频模式用播放引擎里的分辨率换算。
            If _videoMode AndAlso _player.Info.Ok Then
                ' 换算行数。
                rows = _engine.RowCount(_player.Info.Width, _player.Info.Height, cols)
            ElseIf _imageRgb IsNot Nothing Then
                ' 图片模式用图片尺寸换算。
                rows = _engine.RowCount(_imageW, _imageH, cols)
            End If
            ' 右侧：列×行 · 字符格 · 输出像素 · 署名（SPEC 第 5 节）。
            If rows > 0 Then
                ' 有图像时给出完整尺寸信息。
                _statusRight.Text = $"{cols}×{rows} · 字符 4×8 px · 输出 {cols * XuMouAsciiEngine.CellW}×{rows * XuMouAsciiEngine.CellH} px · 徐某"
            Else
                ' 空状态也要署名。
                _statusRight.Text = "无图像 · 字符 4×8 px · 徐某"
            End If
        End Sub

        ''' <summary>设置状态栏左侧提示。</summary>
        Private Sub SetStatus(text As String)
            ' 更新文字。
            _statusLeft.Text = text
        End Sub

        ''' <summary>显示 / 隐藏右侧控制面板。</summary>
        Private Sub ToggleSidePanel()
            ' 切换可见性。
            _sidePanel.Visible = Not _sidePanel.Visible
        End Sub

        ''' <summary>保存当前字符画为 PNG/JPEG。</summary>
        Private Sub SavePng()
            ' 没有字符画时提示。
            If _art Is Nothing Then
                ' 提示。
                MessageBox.Show(Me, "当前还没有字符画可保存。", "提示")
                ' 结束。
                Return
            End If
            ' 保存对话框。
            Using dlg As New SaveFileDialog()
                ' 标题。
                dlg.Title = "保存当前字符画"
                ' 两种格式（PNG 无损 / JPEG 体积小）。
                dlg.Filter = "PNG 图片 (*.png)|*.png|JPEG 图片 (*.jpg)|*.jpg"
                ' 默认文件名（含署名）。
                dlg.FileName = "ascii_徐某.png"
                ' 默认扩展名。
                dlg.DefaultExt = "png"
                ' 自动补扩展名。
                dlg.AddExtension = True
                ' 用户取消就返回。
                If dlg.ShowDialog(Me) <> DialogResult.OK Then Return
                ' 取用户选的路径。
                Dim path As String = dlg.FileName
                ' 选了 JPEG 但没写扩展名时补上 .jpg（AddExtension 只会补默认的 .png）。
                If dlg.FilterIndex = 2 AndAlso Not path.EndsWith(".jpg", StringComparison.OrdinalIgnoreCase) Then
                    ' 强制换成 .jpg。
                    path = System.IO.Path.ChangeExtension(path, ".jpg")
                End If
                ' 保存成功与否分别处理。
                If XuMouAsciiEngine.SaveBitmap(_art, path) Then
                    ' 状态栏提示。
                    SetStatus("已保存字符画：" & path)
                Else
                    ' 失败提示。
                    MessageBox.Show(Me, "保存失败，请检查路径与磁盘空间。", "保存失败",
                                    MessageBoxButtons.OK, MessageBoxIcon.Warning)
                End If
            End Using
        End Sub

        ''' <summary>把当前画面导出为 TXT 字符画。</summary>
        Private Sub ExportTxt()
            ' 待导出的文本。
            Dim text As String
            ' 视频模式优先用网格（与屏幕像素完全一致）。
            If _videoMode AndAlso _lastGrid IsNot Nothing Then
                ' 必须用生成该网格时记录的列 / 行，否则列数滑块被拖动过就会对不上。
                text = _engine.TextArtGrid(_lastGrid, _gridCols, _gridRows)
            ElseIf _imageRgb IsNot Nothing Then
                ' 图片模式用原图重新算一遍。
                text = _engine.TextArt(_imageRgb, _imageW, _imageH, _colBar.Value)
            Else
                ' 空状态提示。
                MessageBox.Show(Me, "当前还没有画面可导出。", "提示")
                ' 结束。
                Return
            End If
            ' 文本为空说明计算失败。
            If text.Length = 0 Then
                ' 提示。
                MessageBox.Show(Me, "文本字符画为空，导出失败。", "导出失败")
                ' 结束。
                Return
            End If
            ' 保存对话框。
            Using dlg As New SaveFileDialog()
                ' 标题。
                dlg.Title = "导出当前画面 TXT"
                ' 只支持 txt。
                dlg.Filter = "文本文件 (*.txt)|*.txt"
                ' 默认文件名。
                dlg.FileName = "ascii_徐某.txt"
                ' 默认扩展名。
                dlg.DefaultExt = "txt"
                ' 自动补扩展名。
                dlg.AddExtension = True
                ' 用户取消就返回。
                If dlg.ShowDialog(Me) <> DialogResult.OK Then Return
                ' 写盘成功与否分别处理。
                If ImageLoader.SaveText(dlg.FileName, text) Then
                    ' 状态栏提示。
                    SetStatus("已导出 TXT：" & dlg.FileName)
                Else
                    ' 失败提示。
                    MessageBox.Show(Me, "写入 TXT 失败，请检查路径与权限。", "导出失败")
                End If
            End Using
        End Sub

        ''' <summary>打开导出对话框并在后台线程跑导出流水线。</summary>
        Private Async Sub ExportVideoAsync()
            ' 没有源视频就提示。
            If Not _videoMode OrElse _player.VideoPath.Length = 0 Then
                ' 提示。
                MessageBox.Show(Me, "请先打开一个视频再导出。", "提示")
                ' 结束。
                Return
            End If
            ' 没有 ffmpeg 也不能导出。
            If FfmpegTools.FindFfmpeg().Length = 0 Then
                ' 提示用户放置 ffmpeg。
                MessageBox.Show(Me, "未找到 ffmpeg，无法导出。" & vbCrLf & "请把 ffmpeg.exe 放到程序目录 ffmpeg\ 下。",
                                "缺少 ffmpeg", MessageBoxButtons.OK, MessageBoxIcon.Warning)
                ' 结束。
                Return
            End If
            ' 用户确认后的导出参数。
            Dim cfg As ExportConfig = Nothing
            ' 弹出参数对话框（默认填充当前界面的列数 / 帧率 / 填充开关）。
            Using dlg As New ExportDialog(_player.VideoPath, _colBar.Value, _fpsBar.Value,
                                          _fillBox.Checked, _player.Info.HasAudio)
                ' 用户取消就返回。
                If dlg.ShowDialog(Me) <> DialogResult.OK Then Return
                ' 取出参数（对话框关闭后对象仍可用）。
                cfg = dlg.Config
            End Using
            ' 导出期间暂停播放，避免两个 ffmpeg 抢 CPU 与文件句柄。
            Dim resumeAt As Double = _resumeSeconds
            ' 正在播放就先暂停并记住位置。
            If _playing Then
                ' 记住暂停位置。
                resumeAt = _player.Pause()
                ' 状态改为暂停。
                _playing = False
                ' 按钮文字复位。
                _playBtn.Text = "播放 / 暂停（空格）"
            End If
            ' 状态栏提示。
            SetStatus("正在导出字符视频…")
            ' 进度对话框（无控制框，只能点“取消”）。
            Using progressDlg As New ExportProgressDialog()
                ' 以主窗体为父窗口显示。
                progressDlg.Show(Me)
                ' 导出过程中的任何异常都要转成用户可读的提示。
                Try
                    ' 导出是 CPU / IO 密集的长任务，放线程池执行，UI 线程继续响应取消。
                    Dim result As ExportResult = Await Task.Run(
                        Function() VideoExporter.Export(cfg, AddressOf progressDlg.Report, progressDlg.Token))
                    ' 关闭进度框。
                    progressDlg.Close()
                    ' 实际文件名（可能带 _1）。
                    Dim name As String = System.IO.Path.GetFileName(result.TargetPath)
                    ' 检测是否因同名而自动改名。
                    Dim extra As String = If(name <> System.IO.Path.GetFileName(cfg.OutputPath),
                                             vbCrLf & "（检测到同名文件，已自动另存为新文件）", String.Empty)
                    ' 产物大小（MB）。
                    Dim mb As Double = New FileInfo(result.TargetPath).Length / 1048576.0
                    ' 状态栏提示最终路径。
                    SetStatus("导出完成：" & result.TargetPath)
                    ' 完成提示框（含编码器 / 帧数 / 大小）。
                    MessageBox.Show(Me,
                        "导出完成：" & vbCrLf & result.TargetPath & vbCrLf & vbCrLf &
                        $"编码器：{result.Encoder}（GPU 不可用时自动回退 CPU）" & vbCrLf &
                        $"帧数：{result.Frames} · 大小：{mb:0.00} MB" & extra,
                        "导出完成", MessageBoxButtons.OK, MessageBoxIcon.Information)
                Catch ex As ExportCancelledException
                    ' 用户取消：提示已取消（临时文件已在流水线里删除）。
                    progressDlg.Close()
                    ' 状态栏提示。
                    SetStatus("导出已取消（临时文件已删除）")
                Catch ex As Exception
                    ' 其它失败：把真实原因完整展示给用户。
                    progressDlg.Close()
                    ' 状态栏提示。
                    SetStatus("导出失败：" & ex.Message)
                    ' 失败对话框。
                    MessageBox.Show(Me, "导出失败：" & vbCrLf & ex.Message, "导出失败",
                                    MessageBoxButtons.OK, MessageBoxIcon.Error)
                Finally
                    ' 恢复之前的位置供用户继续看。
                    _resumeSeconds = resumeAt
                End Try
            End Using
        End Sub

        ''' <summary>拖拽进入：只接受文件。</summary>
        Private Sub HandleDragEnter(sender As Object, e As DragEventArgs)
            ' 有文件拖入才显示“可放置”光标。
            If e.Data IsNot Nothing AndAlso e.Data.GetDataPresent(DataFormats.FileDrop) Then
                ' 允许复制（= 打开）。
                e.Effect = DragDropEffects.Copy
            Else
                ' 其它数据类型不接受。
                e.Effect = DragDropEffects.None
            End If
        End Sub

        ''' <summary>拖拽放下：打开第一个文件。</summary>
        Private Sub HandleDragDrop(sender As Object, e As DragEventArgs)
            ' 没有数据直接返回。
            If e.Data Is Nothing Then Return
            ' 取出拖入的文件列表。
            Dim files As String() = TryCast(e.Data.GetData(DataFormats.FileDrop), String())
            ' 至少要有一个文件。
            If files IsNot Nothing AndAlso files.Length > 0 Then
                ' 打开第一个文件。
                OpenFile(files(0))
            End If
        End Sub

        ''' <summary>快捷键：空格播放 / 暂停（Ctrl+O/S/E/T/Q 由菜单快捷键处理）。</summary>
        Protected Overrides Sub OnKeyDown(e As KeyEventArgs)
            ' 先让基类处理（控件导航等）。
            MyBase.OnKeyDown(e)
            ' 空格 = 播放 / 暂停。
            If e.KeyCode = Keys.Space Then
                ' 切换播放状态。
                TogglePlay()
                ' 阻止控件默认处理（否则按钮会被“按下”）。
                e.Handled = True
            End If
        End Sub

        ''' <summary>窗体关闭：停掉 ffmpeg 子进程并释放位图。</summary>
        Private Sub Cleanup()
            ' 退出清理的异常不应阻止窗口关闭。
            Try
                ' 停轮询。
                _tick.[Stop]()
                ' 停防抖。
                _debounce.[Stop]()
                ' 停播放并杀子进程。
                _player.Dispose()
                ' 画布先脱钩（避免访问已释放位图）。
                _canvas.SetArt(Nothing)
                ' 释放当前位图。
                If _art IsNot Nothing Then _art.Dispose()
                ' 清引用。
                _art = Nothing
            Catch ex As Exception
                ' 忽略清理异常。
            End Try
        End Sub

    End Class

End Namespace
