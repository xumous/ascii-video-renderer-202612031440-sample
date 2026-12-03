// 徐某 ASCII 视频工坊 · 导出对话框
// 负责收集导出参数、显示进度、支持取消，并把结果回传给主窗口。
using System; // 基础
using System.Drawing; // 尺寸
using System.IO; // 路径
using System.Threading; // 取消
using System.Threading.Tasks; // 后台任务
using System.Windows.Forms; // WinForms

namespace XyxAscii // 命名空间
{
    /// <summary>导出字符视频的窗口。</summary>
    public sealed class ExportForm : Form // 对话框
    {
        readonly string _input; // 源视频
        readonly NumericUpDown _cols = new NumericUpDown(); // 列数
        readonly NumericUpDown _fps = new NumericUpDown(); // 帧率
        readonly ComboBox _encoder = new ComboBox(); // 编码器
        readonly ComboBox _quality = new ComboBox(); // 质量
        readonly CheckBox _mkv = new CheckBox(); // MKV
        readonly CheckBox _hevc = new CheckBox(); // HEVC
        readonly CheckBox _audio = new CheckBox(); // 音频
        readonly CheckBox _fill = new CheckBox(); // 背景
        readonly TextBox _output = new TextBox(); // 输出路径
        readonly ProgressBar _bar = new ProgressBar(); // 进度
        readonly Label _msg = new Label(); // 状态
        readonly Button _start = new Button(); // 开始
        readonly Button _cancel = new Button(); // 取消/关闭
        CancellationTokenSource _cts; // 取消源

        public string ResultMessage { get; private set; } = ""; // 结果

        public ExportForm(string input, int cols, int fps, bool fill) // 构造
        {
            _input = input; // 记录
            Text = "导出字符视频"; // 标题
            ClientSize = new Size(480, 440); // 尺寸
            BackColor = Color.FromArgb(20, 24, 29); // 背景
            ForeColor = Color.Gainsboro; // 文字
            FormBorderStyle = FormBorderStyle.FixedDialog; // 固定
            MaximizeBox = false; MinimizeBox = false; StartPosition = FormStartPosition.CenterParent; // 居中

            var y = 14; // 行位置
            AddRow("字符列数", _cols, ref y); // 列数
            _cols.Minimum = XuEngine.MinCols; _cols.Maximum = XuEngine.MaxCols; _cols.Value = cols; _cols.Width = 200; // 范围
            AddRow("帧率", _fps, ref y); // 帧率
            _fps.Minimum = XuEngine.MinFps; _fps.Maximum = XuEngine.MaxFps; _fps.Value = fps; _fps.Width = 200; // 范围
            AddRow("编码器", _encoder, ref y); // 编码器
            _encoder.Items.AddRange(new object[] { "auto", "nvenc", "qsv", "amf", "cpu" }); _encoder.SelectedIndex = 0; _encoder.Width = 200; _encoder.DropDownStyle = ComboBoxStyle.DropDownList; // 选项
            AddRow("质量", _quality, ref y); // 质量
            _quality.Items.AddRange(new object[] { "高质量", "标准", "小体积" }); _quality.SelectedIndex = 1; _quality.Width = 200; _quality.DropDownStyle = ComboBoxStyle.DropDownList; // 选项

            _mkv.Text = "MKV 封装"; _mkv.ForeColor = Color.Gainsboro; _mkv.AutoSize = true; _mkv.Left = 120; _mkv.Top = y; // MKV
            _hevc.Text = "HEVC"; _hevc.ForeColor = Color.Gainsboro; _hevc.AutoSize = true; _hevc.Left = 220; _hevc.Top = y; // HEVC
            _audio.Text = "保留音频"; _audio.ForeColor = Color.Gainsboro; _audio.AutoSize = true; _audio.Checked = true; _audio.Left = 300; _audio.Top = y; // 音频
            _fill.Text = "填充背景"; _fill.ForeColor = Color.Gainsboro; _fill.AutoSize = true; _fill.Checked = fill; _fill.Left = 380; _fill.Top = y; // 背景
            Controls.AddRange(new Control[] { _mkv, _hevc, _audio, _fill }); y += 34; // 添加

            var lb = new Label { Text = "输出文件", Left = 14, Top = y + 4, Width = 90, ForeColor = Color.Gray }; // 标签
            _output.Left = 110; _output.Top = y; _output.Width = 260; _output.Text = Path.Combine(Path.GetDirectoryName(input) ?? ".", Path.GetFileNameWithoutExtension(input) + "_ascii.mp4"); // 默认输出
            var browse = new Button { Text = "浏览", Left = 378, Top = y - 2, Width = 84, FlatStyle = FlatStyle.Flat, BackColor = Color.FromArgb(32, 40, 48), ForeColor = Color.Gainsboro }; // 浏览
            browse.FlatAppearance.BorderColor = Color.FromArgb(52, 64, 76); // 边框
            browse.Click += (s, e) => { using (var d = new SaveFileDialog { Filter = "MP4|*.mp4|MKV|*.mkv", FileName = Path.GetFileName(_output.Text) }) if (d.ShowDialog(this) == DialogResult.OK) _output.Text = d.FileName; }; // 选择
            Controls.AddRange(new Control[] { lb, _output, browse }); y += 40; // 添加

            _bar.Left = 14; _bar.Top = y; _bar.Width = 448; _bar.Height = 18; _bar.Maximum = 100; // 进度
            _msg.Left = 14; _msg.Top = y + 24; _msg.Width = 448; _msg.Height = 40; _msg.ForeColor = Color.Gray; _msg.Text = "准备导出"; // 文字
            Controls.AddRange(new Control[] { _bar, _msg }); // 添加

            _start.Text = "开始导出"; _start.Left = 280; _start.Top = 392; _start.Width = 90; _start.FlatStyle = FlatStyle.Flat; _start.BackColor = Color.FromArgb(46, 230, 168); _start.ForeColor = Color.Black; // 开始
            _start.FlatAppearance.BorderSize = 0; // 无边框
            _start.Click += (s, e) => StartExport(); // 事件
            _cancel.Text = "关闭"; _cancel.Left = 378; _cancel.Top = 392; _cancel.Width = 84; _cancel.FlatStyle = FlatStyle.Flat; _cancel.BackColor = Color.FromArgb(32, 40, 48); // 关闭
            _cancel.FlatAppearance.BorderColor = Color.FromArgb(52, 64, 76); // 边框
            _cancel.Click += (s, e) => { if (_cts != null) _cts.Cancel(); Close(); }; // 取消
            Controls.AddRange(new Control[] { _start, _cancel }); // 添加
        }

        void AddRow(string label, Control c, ref int y) // 添加一行
        {
            Controls.Add(new Label { Text = label, Left = 14, Top = y + 4, Width = 90, ForeColor = Color.Gray }); // 标签
            c.Left = 110; c.Top = y; c.Width = 200; // 位置
            Controls.Add(c); // 添加
            y += 34; // 下一行
        }

        void StartExport() // 开始导出
        {
            _start.Enabled = false; // 防重复
            _cts = new CancellationTokenSource(); // 取消源
            var cfg = new ExportConfig // 配置
            {
                Input = _input, // 源
                Output = _output.Text, // 目标
                Columns = (int)_cols.Value, // 列
                Fps = (int)_fps.Value, // 帧率
                Encoder = _encoder.SelectedItem.ToString(), // 编码器
                Quality = _quality.SelectedIndex, // 质量
                Mkv = _mkv.Checked, // 封装
                Hevc = _hevc.Checked, // 编码
                Audio = _audio.Checked, // 音频
                Fill = _fill.Checked, // 背景
                Ffmpeg = XuEngine.FindFfmpeg(), // 工具
            };
            var progress = new Progress<Tuple<int, int, string>>(t => // 进度回调（自动回到 UI 线程）
            {
                int pct = t.Item2 > 0 ? (int)Math.Min(100, t.Item1 * 100.0 / t.Item2) : 0; // 百分比
                _bar.Value = Math.Max(0, Math.Min(100, pct)); // 进度
                _msg.Text = t.Item3; // 文字
            });
            Task.Run(() => // 后台执行
            {
                var r = XuEngine.Export(cfg, (a, b, c) => ((IProgress<Tuple<int, int, string>>)progress).Report(Tuple.Create(a, b, c)), _cts.Token); // 导出
                BeginInvoke(new Action(() => // 回到 UI
                {
                    _bar.Value = r.ok ? 100 : 0; // 进度
                    _msg.Text = r.message; // 结果
                    _start.Enabled = true; // 恢复
                    if (r.ok) { ResultMessage = r.message; MessageBox.Show(this, r.message, "导出完成"); DialogResult = DialogResult.OK; } // 成功
                    else MessageBox.Show(this, r.message, "导出失败"); // 失败
                }));
            });
        }
    }
}
