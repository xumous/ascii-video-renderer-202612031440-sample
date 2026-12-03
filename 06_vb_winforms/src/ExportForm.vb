' 徐某 ASCII 视频工坊 · VB.NET 导出对话框
Imports System
Imports System.Drawing
Imports System.IO
Imports System.Threading
Imports System.Threading.Tasks
Imports System.Windows.Forms

Namespace XyxAscii ' 命名空间
    ''' <summary>导出字符视频。</summary>
    Public Class ExportForm
        Inherits Form ' 继承窗体基类 ' 对话框
        Private ReadOnly _input As String ' 源
        Private ReadOnly _cols As New NumericUpDown() ' 列
        Private ReadOnly _fps As New NumericUpDown() ' 帧率
        Private ReadOnly _enc As New ComboBox() ' 编码器
        Private ReadOnly _quality As New ComboBox() ' 质量
        Private ReadOnly _mkv As New CheckBox() ' MKV
        Private ReadOnly _hevc As New CheckBox() ' HEVC
        Private ReadOnly _audio As New CheckBox() ' 音频
        Private ReadOnly _fill As New CheckBox() ' 背景
        Private ReadOnly _out As New TextBox() ' 输出
        Private ReadOnly _bar As New ProgressBar() ' 进度
        Private ReadOnly _msg As New Label() ' 状态
        Private ReadOnly _start As New Button() ' 开始
        Private _cts As CancellationTokenSource ' 取消
        Public Property ResultMessage As String = "" ' 结果

        Public Sub New(input As String, cols As Integer, fps As Integer, fill As Boolean) ' 构造
            _input = input ' 记录
            Text = "导出字符视频" : ClientSize = New Size(480, 430) ' 尺寸
            BackColor = Color.FromArgb(20, 24, 29) : ForeColor = Color.Gainsboro ' 配色
            FormBorderStyle = FormBorderStyle.FixedDialog : MaximizeBox = False : MinimizeBox = False ' 固定
            StartPosition = FormStartPosition.CenterParent : AutoScaleMode = AutoScaleMode.None ' 居中
            Dim y = 14 ' 行位置
            AddRow("字符列数", _cols, y) : _cols.Minimum = XuEngine.MinCols : _cols.Maximum = XuEngine.MaxCols : _cols.Value = cols : _cols.Width = 200 ' 列
            AddRow("帧率", _fps, y) : _fps.Minimum = XuEngine.MinFps : _fps.Maximum = XuEngine.MaxFps : _fps.Value = fps : _fps.Width = 200 ' 帧率
            AddRow("编码器", _enc, y) : _enc.Items.AddRange(New Object() {"auto", "nvenc", "qsv", "amf", "cpu"}) : _enc.SelectedIndex = 0 : _enc.Width = 200 : _enc.DropDownStyle = ComboBoxStyle.DropDownList ' 编码
            AddRow("质量", _quality, y) : _quality.Items.AddRange(New Object() {"高质量", "标准", "小体积"}) : _quality.SelectedIndex = 1 : _quality.Width = 200 : _quality.DropDownStyle = ComboBoxStyle.DropDownList ' 质量

            _mkv.Text = "MKV" : _mkv.ForeColor = Color.Gainsboro : _mkv.AutoSize = True : _mkv.Left = 120 : _mkv.Top = y ' MKV
            _hevc.Text = "HEVC" : _hevc.ForeColor = Color.Gainsboro : _hevc.AutoSize = True : _hevc.Left = 200 : _hevc.Top = y ' HEVC
            _audio.Text = "保留音频" : _audio.ForeColor = Color.Gainsboro : _audio.AutoSize = True : _audio.Checked = True : _audio.Left = 290 : _audio.Top = y ' 音频
            _fill.Text = "填充背景" : _fill.ForeColor = Color.Gainsboro : _fill.AutoSize = True : _fill.Checked = fill : _fill.Left = 380 : _fill.Top = y ' 背景
            Controls.AddRange(New Control() {_mkv, _hevc, _audio, _fill}) : y += 34 ' 添加

            Controls.Add(New Label With {.Text = "输出文件", .Left = 14, .Top = y + 4, .Width = 90, .ForeColor = Color.Gray}) ' 标签
            _out.Left = 110 : _out.Top = y : _out.Width = 260 : _out.Text = IO.Path.Combine(IO.Path.GetDirectoryName(input), IO.Path.GetFileNameWithoutExtension(input) & "_ascii.mp4") ' 默认
            Dim browse = New Button With {.Text = "浏览", .Left = 378, .Top = y - 2, .Width = 84, .FlatStyle = FlatStyle.Flat, .BackColor = Color.FromArgb(32, 40, 48), .ForeColor = Color.Gainsboro} ' 浏览
            AddHandler browse.Click, Sub(s, e)
                                         Using d = New SaveFileDialog With {.Filter = "MP4|*.mp4|MKV|*.mkv", .FileName = IO.Path.GetFileName(_out.Text)}
                                             If d.ShowDialog(Me) = DialogResult.OK Then _out.Text = d.FileName ' 选择
                                         End Using
                                     End Sub
            Controls.AddRange(New Control() {New Label With {.Text = "输出文件", .Left = 14, .Top = y + 4, .Width = 90, .ForeColor = Color.Gray}, _out, browse}) ' 添加
            y += 40 ' 下一行

            _bar.Left = 14 : _bar.Top = y : _bar.Width = 448 : _bar.Height = 18 : _bar.Maximum = 100 ' 进度
            _msg.Left = 14 : _msg.Top = y + 24 : _msg.Width = 448 : _msg.Height = 40 : _msg.ForeColor = Color.Gray : _msg.Text = "准备导出" ' 状态
            Controls.AddRange(New Control() {_bar, _msg}) ' 添加

            _start.Text = "开始导出" : _start.Left = 280 : _start.Top = 392 : _start.Width = 90 : _start.Height = 28 : _start.FlatStyle = FlatStyle.Flat : _start.BackColor = Color.FromArgb(46, 230, 168) : _start.ForeColor = Color.Black ' 开始
            _start.FlatAppearance.BorderSize = 0 ' 无边框
            AddHandler _start.Click, Sub(s, e) StartExport() ' 事件
            Dim closeBtn = New Button With {.Text = "关闭", .Left = 378, .Top = 392, .Width = 84, .Height = 28, .FlatStyle = FlatStyle.Flat, .BackColor = Color.FromArgb(32, 40, 48)} ' 关闭
            AddHandler closeBtn.Click, Sub(s, e)
                                             If _cts IsNot Nothing Then _cts.Cancel()
                                             Close()
                                         End Sub ' 取消
            Controls.AddRange(New Control() {_start, closeBtn}) ' 添加
        End Sub

        Private Sub AddRow(label As String, c As Control, ByRef y As Integer) ' 添加一行
            Controls.Add(New Label With {.Text = label, .Left = 14, .Top = y + 4, .Width = 90, .ForeColor = Color.Gray}) ' 标签
            c.Left = 110 : c.Top = y : c.Width = 200 ' 位置
            Controls.Add(c) ' 添加
            y += 34 ' 下一行
        End Sub

        Private Sub StartExport() ' 开始导出
            _start.Enabled = False ' 防重复
            _cts = New CancellationTokenSource() ' 取消源
            Dim cfg = New ExportConfig With {.Input = _input, .Output = _out.Text, .Columns = CInt(_cols.Value),
                .Fps = CInt(_fps.Value), .Encoder = _enc.SelectedItem.ToString(), .Quality = _quality.SelectedIndex,
                .Mkv = _mkv.Checked, .Hevc = _hevc.Checked, .Audio = _audio.Checked, .Fill = _fill.Checked,
                .Ffmpeg = XuEngine.FindFfmpeg()} ' 配置
            Dim token = _cts.Token ' 令牌
            Task.Run(Sub() ' 后台
                           Dim r = XuEngine.Export(cfg, Sub(a, b, c)
                                                               Try
                                                                   BeginInvoke(New Action(Sub()
                                                                                              _bar.Value = Math.Max(0, Math.Min(100, If(b > 0, CInt(a * 100.0 / b), 0))) ' 进度
                                                                                              _msg.Text = c ' 文字
                                                                                          End Sub))
                                                               Catch
                                                               End Try
                                                           End Sub, token) ' 执行
                           Try
                               BeginInvoke(New Action(Sub()
                                                          _bar.Value = If(r.Item1, 100, 0) ' 进度
                                                          _msg.Text = r.Item2 ' 结果
                                                          _start.Enabled = True ' 恢复
                                                          If r.Item1 Then
                                                              ResultMessage = r.Item2 ' 记录
                                                              MessageBox.Show(Me, r.Item2, "导出完成") ' 成功
                                                              DialogResult = DialogResult.OK ' 关闭
                                                          Else
                                                              MessageBox.Show(Me, r.Item2, "导出失败") ' 失败
                                                          End If
                                                      End Sub))
                           Catch
                           End Try
                       End Sub)
        End Sub
    End Class
End Namespace
