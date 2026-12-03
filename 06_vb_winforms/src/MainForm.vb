' 徐某 ASCII 视频工坊 · VB.NET 主窗口
' 功能：打开/拖放、播放（含声音）、实时参数、导出字符视频/PNG/TXT。
Imports System
Imports System.Collections.Generic
Imports System.Diagnostics
Imports System.Drawing
Imports System.Drawing.Imaging
Imports System.IO
Imports System.Linq
Imports System.Text
Imports System.Threading
Imports System.Windows.Forms
Imports Timer = System.Windows.Forms.Timer ' 明确使用 WinForms 定时器

Namespace XyxAscii ' 命名空间
    ''' <summary>主窗体。</summary>
    Public Class MainForm
        Inherits Form ' 继承窗体基类 ' 主窗口
        Private ReadOnly _screen As New PictureBox() ' 画布
        Private ReadOnly _status As New Label() ' 状态
        Private ReadOnly _sign As New Label() ' 署名
        Private ReadOnly _cols As New TrackBar() ' 列数
        Private ReadOnly _fps As New NumericUpDown() ' 帧率
        Private ReadOnly _volume As New TrackBar() ' 音量
        Private ReadOnly _fill As New CheckBox() ' 背景
        Private ReadOnly _encoder As New ComboBox() ' 编码器
        Private ReadOnly _quality As New ComboBox() ' 质量
        Private ReadOnly _mkv As New CheckBox() ' MKV
        Private ReadOnly _hevc As New CheckBox() ' HEVC
        Private ReadOnly _audio As New CheckBox() ' 音频
        Private ReadOnly _seek As New TrackBar() ' 进度
        Private ReadOnly _time As New Label() ' 时间
        Private ReadOnly _colsVal As New Label() ' 列数值
        Private ReadOnly _fpsVal As New Label() ' 帧率数值
        Private ReadOnly _uiTimer As New Timer() ' 换帧定时器
        Private ReadOnly _debounce As New Timer() ' 防抖
        Private ReadOnly _tick As New Timer() ' 进度刷新
        Private ReadOnly _split As New SplitContainer() ' 左右分栏

        Private _decoder As Process ' 解码
        Private _audioProc As Process ' 音频
        Private _reader As Thread ' 读帧线程
        Private _token As Integer ' 会话
        Private _pending As Bitmap ' 待显示
        Private _lastRgb As Byte() ' 最近网格
        Private _lastCols As Integer, _lastRows As Integer ' 最近尺寸
        Private _info As New MediaInfo() ' 元信息
        Private _path As String = "" ' 文件
        Private _isVideo As Boolean ' 类型
        Private _playing As Boolean ' 播放中
        Private _pos As Double ' 位置
        Private _base As Double ' 起点
        Private _t0ms As Long ' 起始毫秒
        Private _seeking As Boolean ' 拖动中
        Private _swapping As Boolean ' 换帧保护

        Public Sub New() ' 构造
            Text = "徐某 ASCII 视频工坊 v1.0" ' 标题
            AutoScaleMode = AutoScaleMode.None ' 关闭自动缩放，防止高 DPI 裁切
            ClientSize = New Size(1280, 800) ' 尺寸
            MinimumSize = New Size(980, 640) ' 最小
            BackColor = Color.FromArgb(16, 18, 22) ' 背景
            ForeColor = Color.Gainsboro ' 文字
            AllowDrop = True ' 允许拖放
            AddHandler DragEnter, Sub(s, e) If e.Data.GetDataPresent(DataFormats.FileDrop) Then e.Effect = DragDropEffects.Copy ' 拖入
            AddHandler DragDrop, Sub(s, e)
                                     Dim f = CType(e.Data.GetData(DataFormats.FileDrop), String())
                                     If f.Length > 0 Then OpenPath(f(0))
                                 End Sub ' 放下
            BuildUi() ' 构建界面
        End Sub

        Protected Overrides Sub OnShown(e As EventArgs) ' 窗口显示后修正分栏位置
            MyBase.OnShown(e) ' 基类
            Try : _split.SplitterDistance = Math.Max(400, _split.Width - 320) : Catch : End Try ' 右栏 320 像素
        End Sub

        Private Sub BuildUi() ' 构建全部控件
            Dim menu = New MenuStrip With {.BackColor = Color.FromArgb(22, 26, 32), .ForeColor = Color.Gainsboro} ' 菜单
            Dim file = New ToolStripMenuItem("文件") ' 文件
            file.DropDownItems.Add(Item("打开…", Sub() OpenDialog())) ' 打开
            file.DropDownItems.Add(Item("导出字符视频…", Sub() ExportDialog())) ' 导出
            file.DropDownItems.Add(Item("导出当前帧 PNG…", Sub() SavePng())) ' PNG
            file.DropDownItems.Add(Item("导出当前帧 TXT…", Sub() SaveTxt())) ' TXT
            file.DropDownItems.Add(New ToolStripSeparator()) ' 分隔
            file.DropDownItems.Add(Item("退出", Sub() Close())) ' 退出
            Dim play = New ToolStripMenuItem("播放") ' 播放
            play.DropDownItems.Add(Item("播放 / 暂停", Sub() TogglePlay())) ' 切换
            play.DropDownItems.Add(Item("停止", Sub() StopPlay())) ' 停止
            Dim help = New ToolStripMenuItem("帮助") ' 帮助
            help.DropDownItems.Add(Item("关于", Sub() About())) ' 关于
            menu.Items.AddRange(New ToolStripItem() {file, play, help}) ' 加入
            MainMenuStrip = menu ' 主菜单

            Dim tool = New ToolStrip With {.BackColor = Color.FromArgb(20, 24, 29), .GripStyle = ToolStripGripStyle.Hidden, .Padding = New Padding(8, 6, 8, 6)} ' 工具条
            tool.Items.Add(Btn("打开", Sub() OpenDialog())) ' 打开
            tool.Items.Add(Btn("播放/暂停", Sub() TogglePlay())) ' 播放
            tool.Items.Add(Btn("停止", Sub() StopPlay())) ' 停止
            tool.Items.Add(Btn("导出视频", Sub() ExportDialog())) ' 导出
            tool.Items.Add(Btn("导出PNG", Sub() SavePng())) ' PNG
            tool.Items.Add(Btn("导出TXT", Sub() SaveTxt())) ' TXT
            tool.Items.Add(New ToolStripLabel("把视频拖入窗口即可播放 · 默认 300 列 / 24 fps") With {.ForeColor = Color.Gray}) ' 提示

            _split.Dock = DockStyle.Fill ' 填充
            _split.FixedPanel = FixedPanel.Panel2 ' 固定右栏
            _split.Panel2MinSize = 300 ' 右栏最小宽度
            _split.BackColor = Color.Black ' 分隔条颜色
            _screen.Dock = DockStyle.Fill ' 画布填充
            _screen.BackColor = Color.Black ' 黑底
            _screen.SizeMode = PictureBoxSizeMode.Zoom ' 等比
            _split.Panel1.Controls.Add(_screen) ' 左
            _split.Panel2.Controls.Add(BuildSidebar()) ' 右
            _split.Panel2.BackColor = Color.FromArgb(20, 24, 29) ' 右背景

            Dim bottom = New Panel With {.Dock = DockStyle.Bottom, .Height = 54, .BackColor = Color.FromArgb(20, 24, 29), .Padding = New Padding(10, 8, 10, 8)} ' 播放控制
            _seek.Dock = DockStyle.Fill ' 进度
            _seek.Minimum = 0 : _seek.Maximum = 1000 : _seek.TickStyle = TickStyle.None ' 范围
            AddHandler _seek.MouseDown, Sub(s, e) _seeking = True ' 开始拖动
            AddHandler _seek.MouseUp, Sub(s, e)
                                          _seeking = False
                                          JumpTo(SeekTarget())
                                      End Sub ' 松开跳转
            AddHandler _seek.Scroll, Sub(s, e) If _seeking Then _time.Text = Fmt(SeekTarget()) & " / " & Fmt(_info.Duration) ' 拖动显示
            Dim right = New FlowLayoutPanel With {.Dock = DockStyle.Right, .Width = 330, .FlowDirection = FlowDirection.LeftToRight, .WrapContents = False} ' 右侧
            _volume.Width = 120 : _volume.Minimum = 0 : _volume.Maximum = 100 : _volume.Value = 80 : _volume.TickStyle = TickStyle.None ' 音量
            AddHandler _volume.Scroll, Sub(s, e) If _playing Then RestartAudio(Position()) ' 立即生效
            _time.AutoSize = False : _time.Width = 120 : _time.TextAlign = ContentAlignment.MiddleRight : _time.ForeColor = Color.Gray : _time.Text = "00:00 / 00:00" ' 时间
            right.Controls.Add(New Label With {.Text = "音量", .AutoSize = True, .ForeColor = Color.Gray, .Margin = New Padding(0, 14, 4, 0)}) ' 标签
            right.Controls.Add(_volume) ' 音量
            right.Controls.Add(_time) ' 时间
            bottom.Controls.Add(_seek) ' 进度
            bottom.Controls.Add(right) ' 右侧

            Dim status = New Panel With {.Dock = DockStyle.Bottom, .Height = 26, .BackColor = Color.FromArgb(14, 17, 20)} ' 状态栏
            _status.Text = "等待打开文件" : _status.ForeColor = Color.Gray : _status.AutoSize = True : _status.Left = 10 : _status.Top = 5 ' 状态
            _sign.Text = "徐某 · 249050433" : _sign.ForeColor = Color.DimGray : _sign.AutoSize = True : _sign.Top = 5 ' 署名
            status.Controls.Add(_status) : status.Controls.Add(_sign) ' 添加
            AddHandler status.Resize, Sub(s, e) _sign.Left = Math.Max(10, status.Width - _sign.Width - 14) ' 右对齐

            Controls.Add(_split) ' 先加填充
            Controls.Add(bottom) ' 再加底部
            Controls.Add(tool) ' 工具条
            Controls.Add(menu) ' 菜单
            Controls.Add(status) ' 状态栏

            _uiTimer.Interval = 40 ' 换帧间隔
            AddHandler _uiTimer.Tick, Sub(s, e) SwapFrame() ' 换帧
            _uiTimer.Start() ' 启动
            _debounce.Interval = 160 ' 防抖间隔
            AddHandler _debounce.Tick, Sub(s, e)
                                           _debounce.Stop()
                                           ApplyColumns()
                                       End Sub ' 防抖
            _tick.Interval = 200 : AddHandler _tick.Tick, Sub(s, e) ' 进度
                If Not _playing Then Return ' 未播放
                _pos = Position() ' 位置
                If _info.Duration > 0 Then _seek.Value = CInt(Math.Min(1000, _pos / _info.Duration * 1000)) ' 进度
                _time.Text = Fmt(_pos) & " / " & Fmt(_info.Duration) ' 时间
            End Sub
            _tick.Start() ' 启动
        End Sub

        Private Function Item(text As String, act As Action) As ToolStripMenuItem ' 菜单项
            Dim it = New ToolStripMenuItem(text) ' 创建
            AddHandler it.Click, Sub(s, e) act() ' 事件
            Return it ' 返回
        End Function

        Private Function Btn(text As String, act As Action) As ToolStripButton ' 工具按钮
            Dim b = New ToolStripButton(text) With {.DisplayStyle = ToolStripItemDisplayStyle.Text, .ForeColor = Color.Gainsboro} ' 创建
            AddHandler b.Click, Sub(s, e) act() ' 事件
            Return b ' 返回
        End Function

        Private Function BuildSidebar() As Control ' 右侧参数
            Dim flow = New FlowLayoutPanel With {.Dock = DockStyle.Fill, .FlowDirection = FlowDirection.TopDown, .WrapContents = False, .AutoScroll = True, .Padding = New Padding(8)} ' 容器
            _cols.Minimum = XuEngine.MinCols : _cols.Maximum = XuEngine.MaxCols : _cols.Value = 300 : _cols.TickStyle = TickStyle.None : _cols.Width = 262 ' 列数
            AddHandler _cols.ValueChanged, Sub(s, e)
                                                _colsVal.Text = _cols.Value.ToString()
                                                _debounce.Stop()
                                                _debounce.Start()
                                            End Sub ' 防抖
            _colsVal.Text = "300" : _colsVal.ForeColor = Color.FromArgb(46, 230, 168) ' 数值
            _fps.Minimum = XuEngine.MinFps : _fps.Maximum = XuEngine.MaxFps : _fps.Value = 24 : _fps.Width = 80 ' 帧率
            AddHandler _fps.ValueChanged, Sub(s, e)
                                               _fpsVal.Text = _fps.Value.ToString()
                                               If _playing Then StartPlay(Position())
                                           End Sub ' 立即生效
            _fpsVal.Text = "24" : _fpsVal.ForeColor = Color.FromArgb(46, 230, 168) ' 数值
            _fill.Text = "填充字符格背景" : _fill.Checked = True : _fill.ForeColor = Color.Gainsboro : _fill.AutoSize = True ' 背景
            AddHandler _fill.CheckedChanged, Sub(s, e) RedrawLast() ' 重绘

            flow.Controls.Add(GroupBox1("字符设置", New Control() {Pair("字符列数", _colsVal), _cols, Pair("刷新帧率", _fpsVal), _fps, _fill})) ' 第一组

            _encoder.Items.AddRange(New Object() {"auto", "nvenc", "qsv", "amf", "cpu"}) : _encoder.SelectedIndex = 0 : _encoder.Width = 262 : _encoder.DropDownStyle = ComboBoxStyle.DropDownList ' 编码器
            _quality.Items.AddRange(New Object() {"高质量", "标准", "小体积"}) : _quality.SelectedIndex = 1 : _quality.Width = 262 : _quality.DropDownStyle = ComboBoxStyle.DropDownList ' 质量
            _mkv.Text = "使用 MKV 封装" : _mkv.ForeColor = Color.Gainsboro : _mkv.AutoSize = True ' MKV
            _hevc.Text = "使用 HEVC(H.265)" : _hevc.ForeColor = Color.Gainsboro : _hevc.AutoSize = True ' HEVC
            _audio.Text = "保留音频" : _audio.ForeColor = Color.Gainsboro : _audio.AutoSize = True : _audio.Checked = True ' 音频
            flow.Controls.Add(GroupBox1("导出设置", New Control() {_encoder, _quality, _mkv, _hevc, _audio})) ' 第二组
            flow.Controls.Add(New Label With {.Text = "长视频导出：音频自动补长，结束时校验帧数；不足会报错，不再假报完成；同名输出自动改名，绝不覆盖旧文件。", .AutoSize = True, .MaximumSize = New Size(268, 0), .ForeColor = Color.Gray}) ' 说明
            Return flow ' 返回
        End Function

        Private Function Pair(text As String, value As Label) As Control ' 标签行
            Dim t = New TableLayoutPanel With {.ColumnCount = 2, .RowCount = 1, .Width = 262, .Height = 24, .Margin = New Padding(0, 8, 0, 0)} ' 两列
            t.ColumnStyles.Add(New ColumnStyle(SizeType.Percent, 65)) ' 左
            t.ColumnStyles.Add(New ColumnStyle(SizeType.Percent, 35)) ' 右
            t.Controls.Add(New Label With {.Text = text, .Dock = DockStyle.Fill, .ForeColor = Color.Gray, .TextAlign = ContentAlignment.MiddleLeft}, 0, 0) ' 标签
            value.Dock = DockStyle.Fill : value.TextAlign = ContentAlignment.MiddleRight ' 数值
            t.Controls.Add(value, 1, 0) ' 右
            Return t ' 返回
        End Function

        Private Function GroupBox1(title As String, children As Control()) As GroupBox ' 分组
            Dim g = New GroupBox With {.Text = title, .ForeColor = Color.FromArgb(46, 230, 168), .Width = 282, .AutoSize = True, .AutoSizeMode = AutoSizeMode.GrowAndShrink, .Margin = New Padding(0, 0, 0, 10), .Padding = New Padding(10, 24, 10, 10)} ' 分组
            Dim f = New FlowLayoutPanel With {.FlowDirection = FlowDirection.TopDown, .WrapContents = False, .AutoSize = True, .AutoSizeMode = AutoSizeMode.GrowAndShrink, .Width = 258, .Location = New Point(10, 24)} ' 内部
            For Each c In children ' 添加
                c.Margin = New Padding(0, 2, 0, 2) ' 边距
                f.Controls.Add(c) ' 加入
            Next
            g.Controls.Add(f) ' 加入
            Return g ' 返回
        End Function

        Private Sub SetStatus(text As String) ' 状态
            If InvokeRequired Then ' 跨线程
                Try
                    BeginInvoke(New Action(Sub() SetStatus(text))) ' 回到 UI
                Catch
                End Try
                Return
            End If
            _status.Text = text ' 设置
        End Sub

        Private Shared Function Fmt(s As Double) As String ' 时间格式
            Dim v = Math.Max(0, CInt(s)) ' 取整
            Return (v \ 60).ToString("00") & ":" & (v Mod 60).ToString("00") ' mm:ss
        End Function

        Private Function Position() As Double ' 当前位置
            If Not _playing Then Return _pos ' 暂停
            Return Math.Min(If(_info.Duration > 0, _info.Duration, 1.0E9), _base + (Environment.TickCount64 - _t0ms) / 1000.0) ' 实时
        End Function

        Private Sub OpenDialog() ' 打开对话框
            Using d = New OpenFileDialog With {.Title = "打开视频或图片", .Filter = "视频/图片|*.mp4;*.mkv;*.avi;*.mov;*.webm;*.flv;*.ts;*.m4v;*.gif;*.png;*.jpg;*.jpeg;*.bmp;*.webp|所有文件|*.*"} ' 对话框
                If d.ShowDialog(Me) = DialogResult.OK Then OpenPath(d.FileName) ' 打开
            End Using
        End Sub

        Public Sub OpenPath(path As String) ' 打开媒体
            Try ' 统一异常
                If Not File.Exists(path) Then MessageBox.Show(Me, "文件不存在：" & vbLf & path, "错误") : Return ' 校验
                StopPlay() ' 先停
                _path = path ' 记录
                _isVideo = Not New String() {".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp"}.Contains(IO.Path.GetExtension(path).ToLowerInvariant()) ' 类型
                Text = IO.Path.GetFileName(path) & " - 徐某 ASCII 视频工坊 v1.0" ' 标题
                _info = XuEngine.Probe(path) ' 探测
                If Not _isVideo Then _info.Duration = 0 ' 图片
                If _info.Width <= 0 Then MessageBox.Show(Me, _info.Error, "无法打开") : Return ' 失败
                _seek.Value = 0 : _pos = 0 : _base = 0 : _time.Text = "00:00 / " & Fmt(_info.Duration) ' 归零
                If _isVideo Then ' 视频
                    StartPlay(0) ' 播放
                    SetStatus($"正在播放 {IO.Path.GetFileName(path)} · {_info.Width}x{_info.Height} · {_cols.Value} 列") ' 状态
                Else ' 图片
                    ShowGrid(XuEngine.DecodeFrame(path, _cols.Value, XuEngine.CellRows(_info.Width, _info.Height, _cols.Value), 0)) ' 解码
                    SetStatus("静态图片：" & IO.Path.GetFileName(path)) ' 状态
                End If
            Catch ex As Exception ' 失败
                MessageBox.Show(Me, ex.Message, "打开失败") ' 提示
            End Try
        End Sub

        Private Function VideoRows() As Integer ' 行数
            Return XuEngine.CellRows(_info.Width, _info.Height, _cols.Value) ' 计算
        End Function

        Private Sub StartPlay(seek As Double) ' 播放
            KillProcs() ' 清旧
            _token += 1 : Dim tk = _token ' 会话
            _playing = True : _base = seek : _t0ms = Environment.TickCount64 : _pos = seek ' 状态
            Dim ff = XuEngine.FindFfmpeg() ' 工具
            If ff.Length = 0 Then MessageBox.Show(Me, "未找到 ffmpeg") : _playing = False : Return ' 无工具
            Dim c = _cols.Value, r = VideoRows(), f = CInt(_fps.Value) ' 参数
            Dim args = New List(Of String) From {"-hide_banner", "-nostdin", "-v", "error"} ' 基础
            If seek > 0 Then args.Add("-ss") : args.Add(seek.ToString("F3", Globalization.CultureInfo.InvariantCulture)) ' 跳转
            args.AddRange(New String() {"-i", _path, "-map", "0:v:0", "-an", "-vf", $"scale={c}:{r}:flags=bilinear,fps={f}", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"}) ' 解码
            Dim psi = New ProcessStartInfo(ff) With {.UseShellExecute = False, .CreateNoWindow = True, .RedirectStandardOutput = True, .RedirectStandardError = True} ' 启动
            For Each a In args : psi.ArgumentList.Add(a) : Next ' 参数
            Try
                _decoder = Process.Start(psi) ' 启动
            Catch ex As Exception
                MessageBox.Show(Me, ex.Message) ' 提示
                _playing = False ' 复位
                Return
            End Try
            StartAudio(seek) ' 音频
            _reader = New Thread(Sub() ReadFrames(tk, c * r * 3, c, r)) With {.IsBackground = True} ' 线程
            _reader.Start() ' 启动
        End Sub

        Private Sub ReadFrames(tk As Integer, frameBytes As Integer, c As Integer, r As Integer) ' 读帧
            Dim p = _decoder ' 进程
            If p Is Nothing Then Return ' 无
            Dim buf(frameBytes - 1) As Byte ' 缓冲
            Try ' 读取
                While _token = tk ' 会话有效
                    Dim got = 0 ' 已读
                    While got < frameBytes ' 读满
                        Dim n = p.StandardOutput.BaseStream.Read(buf, got, frameBytes - got) ' 读
                        If n <= 0 Then Exit While ' 结束
                        got += n ' 累加
                    End While
                    If got < frameBytes Then Exit While ' 结束
                    _lastRgb = CType(buf.Clone(), Byte()) ' 记住
                    _lastCols = c : _lastRows = r ' 尺寸
                    Dim bmp = XuEngine.Render(_lastRgb, c, r, _fill.Checked) ' 渲染
                    Dim old = Interlocked.Exchange(_pending, bmp) ' 替换
                    If old IsNot Nothing Then old.Dispose() ' 释放
                End While
            Catch ' 中断
            End Try
            If _token = tk Then ' 结束
                Try
                    BeginInvoke(New Action(Sub()
                                               _playing = False
                                               SetStatus("播放结束")
                                               KillProcs()
                                           End Sub)) ' 回到 UI
                Catch
                End Try
            End If
        End Sub

        Private Sub StartAudio(seek As Double) ' 音频
            If _volume.Value <= 0 Then Return ' 静音
            Dim fp = XuEngine.FindFfplay() ' ffplay
            If fp.Length = 0 Then Return ' 没有
            Dim args = New List(Of String) From {"-hide_banner", "-v", "error", "-nodisp", "-autoexit", "-volume", _volume.Value.ToString()} ' 基础
            If seek > 0 Then args.Add("-ss") : args.Add(seek.ToString("F3", Globalization.CultureInfo.InvariantCulture)) ' 跳转
            args.Add(_path) ' 文件
            Dim psi = New ProcessStartInfo(fp) With {.UseShellExecute = False, .CreateNoWindow = True, .RedirectStandardOutput = True, .RedirectStandardError = True} ' 启动
            For Each a In args : psi.ArgumentList.Add(a) : Next ' 参数
            Try
                _audioProc = Process.Start(psi) ' 启动
                _audioProc.BeginOutputReadLine() : _audioProc.BeginErrorReadLine() ' 异步读，避免管道塞满
            Catch
                _audioProc = Nothing ' 失败静音
            End Try
        End Sub

        Private Sub RestartAudio(seek As Double) ' 重启音频
            Try
                If _audioProc IsNot Nothing AndAlso Not _audioProc.HasExited Then _audioProc.Kill(True) ' 停旧
            Catch
            End Try
            _audioProc = Nothing ' 清空
            If _playing Then StartAudio(seek) ' 重开
        End Sub

        Private Sub SwapFrame() ' 换帧
            If _swapping Then Return ' 防重入
            Dim bmp = Interlocked.Exchange(_pending, Nothing) ' 取
            If bmp Is Nothing Then Return ' 无
            _swapping = True ' 标记
            Try
                Dim old = _screen.Image ' 旧
                _screen.Image = bmp ' 新
                If old IsNot Nothing Then old.Dispose() ' 释放
            Finally
                _swapping = False ' 复位
            End Try
        End Sub

        Private Sub ShowGrid(rgb As Byte()) ' 显示一帧
            _lastRgb = rgb : _lastCols = _cols.Value : _lastRows = XuEngine.CellRows(_info.Width, _info.Height, _lastCols) ' 记住
            Dim bmp = XuEngine.Render(rgb, _lastCols, _lastRows, _fill.Checked) ' 渲染
            Dim old = _screen.Image : _screen.Image = bmp ' 替换
            If old IsNot Nothing Then old.Dispose() ' 释放
        End Sub

        Private Sub RedrawLast() ' 重绘
            If _lastRgb Is Nothing Then Return ' 没帧
            Try
                Dim bmp = XuEngine.Render(_lastRgb, _lastCols, _lastRows, _fill.Checked) ' 渲染
                Dim old = _screen.Image : _screen.Image = bmp ' 替换
                If old IsNot Nothing Then old.Dispose() ' 释放
            Catch
            End Try
        End Sub

        Private Sub ApplyColumns() ' 应用列数
            If _path.Length = 0 Then Return ' 没文件
            If _playing Then StartPlay(Position()) : Return ' 重启
            Try
                ShowGrid(XuEngine.DecodeFrame(_path, _cols.Value, VideoRows(), If(_isVideo, _pos, 0))) ' 单帧
            Catch
            End Try
        End Sub

        Private Sub TogglePlay() ' 播放/暂停
            If Not _isVideo OrElse _path.Length = 0 Then Return ' 只对视频
            If _playing Then ' 暂停
                _pos = Position() : _playing = False : _token += 1 : KillProcs() ' 停
                SetStatus($"已暂停于 {_pos:F1}s") ' 状态
            Else ' 播放
                StartPlay(_pos) : SetStatus("正在播放") ' 启动
            End If
        End Sub

        Private Sub StopPlay() ' 停止
            _playing = False : _token += 1 : KillProcs() : _pos = 0 : _base = 0 ' 归零
            _seek.Value = 0 : _time.Text = "00:00 / " & Fmt(_info.Duration) ' 界面
            SetStatus("已停止") ' 状态
        End Sub

        Private Sub KillProcs() ' 结束进程
            Try
                If _decoder IsNot Nothing AndAlso Not _decoder.HasExited Then _decoder.Kill(True) ' 解码
            Catch
            End Try
            Try
                If _audioProc IsNot Nothing AndAlso Not _audioProc.HasExited Then _audioProc.Kill(True) ' 音频
            Catch
            End Try
            _decoder = Nothing : _audioProc = Nothing ' 清空
        End Sub

        Private Function SeekTarget() As Double ' 进度时间
            Return _seek.Value / 1000.0 * Math.Max(0.0, _info.Duration) ' 计算
        End Function

        Private Sub JumpTo(t As Double) ' 跳转
            If _path.Length = 0 OrElse Not _isVideo Then Return ' 只对视频
            _pos = t ' 记录
            If _playing Then ' 重启
                StartPlay(t) ' 播放
            Else ' 单帧
                Try
                    ShowGrid(XuEngine.DecodeFrame(_path, _cols.Value, VideoRows(), t)) ' 解码
                Catch
                End Try
            End If
            _time.Text = Fmt(t) & " / " & Fmt(_info.Duration) ' 时间
        End Sub

        Private Sub SavePng() ' 保存 PNG
            If _screen.Image Is Nothing Then MessageBox.Show(Me, "请先打开视频或图片") : Return ' 校验
            Using d = New SaveFileDialog With {.Title = "保存字符画 PNG", .Filter = "PNG 图片|*.png", .FileName = "xyx-ascii.png"} ' 对话框
                If d.ShowDialog(Me) = DialogResult.OK Then ' 保存
                    Try
                        _screen.Image.Save(d.FileName, ImageFormat.Png) ' 写文件
                        SetStatus("已保存：" & d.FileName) ' 状态
                    Catch ex As Exception
                        MessageBox.Show(Me, ex.Message, "保存失败") ' 失败
                    End Try
                End If
            End Using
        End Sub

        Private Sub SaveTxt() ' 保存 TXT
            If _lastRgb Is Nothing Then MessageBox.Show(Me, "请先打开视频或图片") : Return ' 校验
            Using d = New SaveFileDialog With {.Title = "保存字符画 TXT", .Filter = "文本文件|*.txt", .FileName = "xyx-ascii.txt"} ' 对话框
                If d.ShowDialog(Me) = DialogResult.OK Then ' 保存
                    Try
                        File.WriteAllText(d.FileName, XuEngine.TextArt(_lastRgb, _lastCols, _lastRows), Encoding.UTF8) ' 写文件
                        SetStatus("已导出文本：" & d.FileName) ' 状态
                    Catch ex As Exception
                        MessageBox.Show(Me, ex.Message, "保存失败") ' 失败
                    End Try
                End If
            End Using
        End Sub

        Private Sub ExportDialog() ' 导出对话框
            If Not _isVideo OrElse _path.Length = 0 Then MessageBox.Show(Me, "请先打开一个视频文件") : Return ' 校验
            Using dlg = New ExportForm(_path, _cols.Value, CInt(_fps.Value), _fill.Checked) ' 对话框
                If dlg.ShowDialog(Me) = DialogResult.OK Then SetStatus("导出完成：" & dlg.ResultMessage) ' 完成
            End Using
        End Sub

        Private Sub About() ' 关于
            MessageBox.Show(Me, "徐某 ASCII 视频工坊 v1.0" & vbLf & vbLf &
                "把视频/图片实时转成彩色字符画，并用 FFmpeg 导出字符视频。" & vbLf & vbLf &
                "特点：" & vbLf & "· 4x8 字符格 + 48 级抗锯齿梯度" & vbLf &
                "· GPU 编码自动探测，失败回退 CPU" & vbLf &
                "· 长视频导出：音频补帧、帧数校验、绝不覆盖同名文件" & vbLf & vbLf &
                "署名：徐某 · 249050433", "关于") ' 文本
        End Sub
    End Class
End Namespace
