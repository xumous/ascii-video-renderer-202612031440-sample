// 徐某导出对话框 + 导出进度对话框。
// 职责：收集用户的导出参数（输出路径、编码、封装、帧率、列数、质量、GPU、音频、背景填充），
// 并在导出过程中显示进度、允许取消（SPEC 第 5 节）。
// 为什么单独一个文件：导出参数组合多，界面较长，和主窗体的播放逻辑放一起会互相干扰阅读。
// 用到的知识：Form 模态对话框 + DialogResult、NumericUpDown 取值钳制、ComboBox 项与枚举映射、
// ProgressBar 的 Marquee/Style 切换、跨线程更新控件必须用 BeginInvoke。

using System;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Windows.Forms;
using XuMouAscii.Export;
using XuMouAscii.Media;

namespace XuMouAscii.Ui
{
    /// <summary>导出设置对话框：点“开始导出”返回 DialogResult.OK，参数从 Config 取。</summary>
    public sealed class ExportDialog : Form
    {
        // 输出路径输入框。
        private readonly TextBox _outputBox = new TextBox();
        // 编码单选：H.264 / HEVC。
        private readonly RadioButton _h264 = new RadioButton();
        private readonly RadioButton _hevc = new RadioButton();
        // 封装单选：MP4 / MKV。
        private readonly RadioButton _mp4 = new RadioButton();
        private readonly RadioButton _mkv = new RadioButton();
        // 帧率选择（1~60）。
        private readonly NumericUpDown _fps = new NumericUpDown();
        // 列数选择（10~800）。
        private readonly NumericUpDown _columns = new NumericUpDown();
        // 质量三档。
        private readonly ComboBox _quality = new ComboBox();
        // GPU 编码偏好。
        private readonly ComboBox _gpu = new ComboBox();
        // 保留音频。
        private readonly CheckBox _audio = new CheckBox();
        // 背景填充。
        private readonly CheckBox _fill = new CheckBox();
        // 源信息显示。
        private readonly Label _sourceLabel = new Label();
        // ffmpeg 状态显示。
        private readonly Label _ffmpegLabel = new Label();

        /// <summary>导出参数（点“开始导出”后由主窗体读取）。</summary>
        public ExportConfig Config { get; }

        /// <summary>构造函数：按默认值搭好界面。</summary>
        public ExportDialog(string inputPath, int columns, int fps, bool fillBackground, bool hasAudio)
        {
            // 组装基础配置：输出默认放在源视频同目录，名字加 _ascii。
            string dir = Path.GetDirectoryName(Path.GetFullPath(inputPath)) ?? ".";
            string name = Path.GetFileNameWithoutExtension(inputPath);
            Config = new ExportConfig
            {
                InputPath = inputPath,
                OutputPath = Path.Combine(dir, name + "_ascii.mp4"),
                Columns = columns,
                Fps = fps,
                FillBackground = fillBackground,
                IncludeAudio = hasAudio,
                Quality = 1,
                EncoderPreference = "auto",
                Hevc = false,
                Matroska = false,
            };

            // 窗口外观。
            Text = "导出字符视频 · 徐某 ASCII";
            FormBorderStyle = FormBorderStyle.FixedDialog;              // 固定大小
            MaximizeBox = false;                                        // 禁止最大化
            MinimizeBox = false;                                        // 禁止最小化
            StartPosition = FormStartPosition.CenterParent;             // 居中于主窗体
            ClientSize = new Size(620, 470);                             // 客户区尺寸
            BackColor = Color.White;                                     // 白底
            Font = new Font("Microsoft YaHei UI", 9f);                   // 统一字体

            // —— 输出路径 ——
            AddLabel("输出文件：", 18, 16);                              // 标签
            _outputBox.Location = new Point(96, 13);                     // 输入框位置
            _outputBox.Size = new Size(410, 24);                         // 宽度
            _outputBox.Text = Config.OutputPath;                         // 默认路径
            Controls.Add(_outputBox);                                    // 加入窗体
            var browse = new Button { Text = "浏览…", Location = new Point(514, 12), Size = new Size(88, 26) };
            browse.Click += (s, e) => BrowseOutput();                    // 浏览事件
            Controls.Add(browse);                                        // 加入窗体

            // —— 视频编码 ——
            AddLabel("视频编码：", 18, 56);
            SetupRadio(_h264, "H.264（兼容性最好）", 96, 54, true);       // 默认 H.264
            SetupRadio(_hevc, "HEVC / H.265（同画质更小）", 260, 54, false);
            _hevc.CheckedChanged += (s, e) => SyncExtension();            // 编码变化不影响扩展名，但保持一致体验

            // —— 封装格式 ——
            AddLabel("封装格式：", 18, 88);
            SetupRadio(_mp4, "MP4", 96, 86, true);                       // 默认 MP4
            SetupRadio(_mkv, "MKV", 200, 86, false);
            _mkv.CheckedChanged += (s, e) => SyncExtension();             // 切换封装时同步扩展名
            _mp4.CheckedChanged += (s, e) => SyncExtension();

            // —— 帧率 ——
            AddLabel("帧率 (fps)：", 18, 120);
            _fps.Location = new Point(96, 117);
            _fps.Size = new Size(80, 24);
            _fps.Minimum = 1;                                            // 下限 1
            _fps.Maximum = 60;                                           // 上限 60（SPEC）
            _fps.Value = Math.Max(1, Math.Min(60, fps));                  // 默认取界面当前帧率
            Controls.Add(_fps);

            // —— 列数 ——
            AddLabel("字符列数：", 210, 120);
            _columns.Location = new Point(288, 117);
            _columns.Size = new Size(80, 24);
            _columns.Minimum = Engine.XuMouAsciiEngine.MinColumns;         // 下限 10
            _columns.Maximum = Engine.XuMouAsciiEngine.MaxColumns;         // 上限 800
            _columns.Value = Math.Max(_columns.Minimum,
                                Math.Min(_columns.Maximum, columns));     // 默认取界面当前列数
            Controls.Add(_columns);
            // 行列联动提示：让用户知道输出分辨率是怎么来的。
            var sizeHint = new Label
            {
                Location = new Point(378, 120),
                Size = new Size(220, 20),
                Text = "字符格 4×8 像素，行数按比例自动计算",
                ForeColor = Color.FromArgb(120, 120, 120),
            };
            Controls.Add(sizeHint);

            // —— 质量 ——
            AddLabel("质量档位：", 18, 154);
            _quality.Location = new Point(96, 151);
            _quality.Size = new Size(170, 24);
            _quality.DropDownStyle = ComboBoxStyle.DropDownList;          // 只能选不能输入
            _quality.Items.AddRange(new object[] { "高（体积大）", "中（推荐）", "低（体积小）" });
            _quality.SelectedIndex = 1;                                   // 默认“中”
            Controls.Add(_quality);

            // —— GPU 加速 ——
            AddLabel("编码加速：", 290, 154);
            _gpu.Location = new Point(368, 151);
            _gpu.Size = new Size(230, 24);
            _gpu.DropDownStyle = ComboBoxStyle.DropDownList;
            _gpu.Items.AddRange(new object[]
            {
                "自动（GPU 失败回退 CPU）", "只用 CPU", "NVENC (NVIDIA)", "QSV (Intel)", "AMF (AMD)",
            });
            _gpu.SelectedIndex = 0;                                       // 默认自动
            Controls.Add(_gpu);

            // —— 音频 / 背景填充 ——
            _audio.Text = "保留原视频音频（apad 补静音，不截断视频）";
            _audio.Location = new Point(18, 190);
            _audio.Size = new Size(360, 24);
            _audio.Checked = hasAudio;                                    // 源没音轨就默认不勾
            _audio.Enabled = hasAudio;                                    // 无音轨时禁用
            Controls.Add(_audio);

            _fill.Text = "背景颜色填充";
            _fill.Location = new Point(18, 218);
            _fill.Size = new Size(200, 24);
            _fill.Checked = fillBackground;                               // 与主界面一致
            Controls.Add(_fill);

            // —— 源信息 ——
            MediaInfo info = MediaProbe.Probe(inputPath);                  // 读一次源信息
            _sourceLabel.Location = new Point(18, 252);
            _sourceLabel.Size = new Size(580, 40);
            _sourceLabel.Text = "源视频：" + Path.GetFileName(inputPath) + "\r\n" +
                (info.Ok ? $"分辨率 {info.Width}×{info.Height} · 时长 {info.Duration:0.00}s · " +
                           $"{(info.HasAudio ? "含音轨" : "无音轨")}"
                         : "无法读取源信息：" + info.Error);
            _sourceLabel.ForeColor = info.Ok ? Color.FromArgb(40, 40, 40) : Color.Firebrick;
            Controls.Add(_sourceLabel);

            // —— ffmpeg 状态 + 定位按钮 ——
            _ffmpegLabel.Location = new Point(18, 300);
            _ffmpegLabel.Size = new Size(470, 40);
            _ffmpegLabel.Text = "ffmpeg：" + DescribeFfmpeg();
            _ffmpegLabel.ForeColor = FfmpegTools.FindFfmpeg().Length > 0
                ? Color.FromArgb(30, 120, 60) : Color.Firebrick;
            Controls.Add(_ffmpegLabel);
            // 定位按钮：自动查找失败时让用户手动指定 ffmpeg.exe。
            var locate = new Button { Text = "定位 ffmpeg…", Location = new Point(496, 300), Size = new Size(106, 28) };
            locate.Click += (s, e) => LocateFfmpeg();
            Controls.Add(locate);

            // —— 长视频说明 ——
            var note = new Label
            {
                Location = new Point(18, 344),
                Size = new Size(584, 60),
                ForeColor = Color.FromArgb(110, 110, 110),
                Text = "长视频保障：音频用 apad 补静音后再 -shortest，由视频长度收尾；逐帧计数与产物时长双重校验，" +
                       "帧数不足或时长偏差超过 1.5% 会报“导出中断”并删除临时文件；同名文件自动加 _1/_2，绝不覆盖。",
            };
            Controls.Add(note);

            // —— 开始 / 取消 ——
            var start = new Button { Text = "开始导出", Location = new Point(400, 420), Size = new Size(100, 32) };
            start.Click += (s, e) => CollectAndClose();                    // 收集参数并关闭
            Controls.Add(start);
            var cancel = new Button
            {
                Text = "取消",
                Location = new Point(508, 420),
                Size = new Size(94, 32),
                DialogResult = DialogResult.Cancel,                        // 取消直接关窗
            };
            Controls.Add(cancel);
            AcceptButton = start;                                          // 回车 = 开始
            CancelButton = cancel;                                         // ESC = 取消
            // 记录默认输出路径，供“切换封装”时同步扩展名。
            _baseName = Path.Combine(dir, name + "_ascii");
        }

        // 输出主名（不含扩展名），切换 MP4/MKV 时用它重建路径。
        private readonly string _baseName;

        /// <summary>加一个灰色说明标签。</summary>
        private void AddLabel(string text, int x, int y)
        {
            var label = new Label
            {
                Text = text,
                Location = new Point(x, y),
                AutoSize = true,
            };
            Controls.Add(label);                                           // 加入窗体
        }

        /// <summary>统一配置一个单选按钮。</summary>
        private void SetupRadio(RadioButton rb, string text, int x, int y, bool check)
        {
            rb.Text = text;                                                // 文字
            rb.Location = new Point(x, y);                                 // 位置
            rb.AutoSize = true;                                            // 自动宽度
            rb.Checked = check;                                            // 默认选中
            Controls.Add(rb);                                              // 加入窗体
        }

        /// <summary>切换 MP4/MKV 时把输出扩展名同步过去（避免用户忘了改）。</summary>
        private void SyncExtension()
        {
            // 目标扩展名由封装格式决定。
            string ext = _mkv.Checked ? ".mkv" : ".mp4";
            // 当前路径去掉扩展名后拼新扩展名。
            string current = _outputBox.Text.Trim();
            string stem = current.Length > 0 ? Path.Combine(Path.GetDirectoryName(current) ?? ".",
                                                           Path.GetFileNameWithoutExtension(current))
                                             : _baseName;
            _outputBox.Text = stem + ext;
        }

        /// <summary>浏览输出文件。</summary>
        private void BrowseOutput()
        {
            using var dlg = new SaveFileDialog
            {
                Title = "选择输出文件",
                Filter = _mkv.Checked ? "Matroska 视频 (*.mkv)|*.mkv" : "MP4 视频 (*.mp4)|*.mp4",
                FileName = Path.GetFileName(_outputBox.Text),              // 预填当前文件名
                OverwritePrompt = false,                                   // 本程序绝不覆盖，不需要提示
            };
            if (dlg.ShowDialog(this) == DialogResult.OK) _outputBox.Text = dlg.FileName;
        }

        /// <summary>收集界面上的所有参数，提示信息，然后关闭对话框。</summary>
        private void CollectAndClose()
        {
            // 输出路径不能为空。
            string outPath = _outputBox.Text.Trim();
            if (outPath.Length == 0)
            {
                MessageBox.Show(this, "请填写输出文件路径。", "提示");
                return;                                                    // 不关闭
            }
            // 输出目录必须存在。
            string dir = Path.GetDirectoryName(Path.GetFullPath(outPath)) ?? ".";
            if (!Directory.Exists(dir))
            {
                MessageBox.Show(this, "输出目录不存在：" + dir, "提示");
                return;                                                    // 不关闭
            }
            // 输出不能就是源文件。
            if (string.Equals(Path.GetFullPath(outPath), Path.GetFullPath(Config.InputPath),
                              StringComparison.OrdinalIgnoreCase))
            {
                MessageBox.Show(this, "输出文件不能与原视频相同。", "提示");
                return;                                                    // 不关闭
            }
            // ffmpeg 缺失时不允许导出。
            if (FfmpegTools.FindFfmpeg().Length == 0)
            {
                MessageBox.Show(this, "未找到 ffmpeg，请先点击“定位 ffmpeg…”指定。", "提示");
                return;                                                    // 不关闭
            }
            // 把界面值写回 Config。
            Config.OutputPath = Path.GetFullPath(outPath);
            Config.Hevc = _hevc.Checked;
            Config.Matroska = _mkv.Checked;
            Config.Fps = (int)_fps.Value;
            Config.Columns = (int)_columns.Value;
            Config.Quality = _quality.SelectedIndex < 0 ? 1 : _quality.SelectedIndex;
            Config.FillBackground = _fill.Checked;
            Config.IncludeAudio = _audio.Checked;
            Config.EncoderPreference = _gpu.SelectedIndex switch
            {
                1 => "cpu",                                                // 只用 CPU
                2 => "nvenc",                                              // NVIDIA
                3 => "qsv",                                                // Intel
                4 => "amf",                                                // AMD
                _ => "auto",                                               // 自动
            };
            DialogResult = DialogResult.OK;                                // 通知主窗体开始导出
            Close();                                                       // 关窗
        }

        /// <summary>定位 ffmpeg：让用户选 exe，跑一次 -version 校验后记住。</summary>
        private void LocateFfmpeg()
        {
            using var dlg = new OpenFileDialog
            {
                Title = "请选择 ffmpeg.exe",
                Filter = "ffmpeg (ffmpeg.exe)|ffmpeg.exe|可执行文件 (*.exe)|*.exe",
            };
            if (dlg.ShowDialog(this) != DialogResult.OK) return;            // 用户取消
            // 校验能不能跑起来（能不能输出版本信息）。
            var r = FfmpegTools.Run(dlg.FileName, new[] { "-version" }, 15000);
            bool ok = r.Code == 0 && r.StdOut.Contains("ffmpeg version");
            if (!ok)
            {
                MessageBox.Show(this, "该文件不是可用的 ffmpeg.exe。", "校验失败");
                return;                                                    // 不记住
            }
            FfmpegTools.Remember(dlg.FileName);                            // 记住路径
            _ffmpegLabel.Text = "ffmpeg：" + dlg.FileName;                  // 刷新显示
            _ffmpegLabel.ForeColor = Color.FromArgb(30, 120, 60);
        }

        /// <summary>ffmpeg 描述文字。</summary>
        private static string DescribeFfmpeg()
        {
            string p = FfmpegTools.FindFfmpeg();
            if (p.Length == 0) return "未找到（请把 ffmpeg.exe 放到程序目录 ffmpeg\\ 下，或点右侧按钮指定）";
            // 顺手带上版本号第一行，便于确认版本。
            var r = FfmpegTools.Run(p, new[] { "-version" }, 15000);
            string first = string.Empty;
            if (r.Code == 0 && r.StdOut.Length > 0)
            {
                int nl = r.StdOut.IndexOf('\n');
                first = (nl > 0 ? r.StdOut.Substring(0, nl) : r.StdOut).Trim();
            }
            return p + (first.Length > 0 ? "\r\n" + first : "");
        }
    }

    /// <summary>导出进度对话框：进度条 + 文字 + 取消；跨线程安全。</summary>
    public sealed class ExportProgressDialog : Form
    {
        // 进度条。
        private readonly ProgressBar _bar = new ProgressBar();
        // 进度文字。
        private readonly Label _label = new Label();
        // 取消按钮。
        private readonly Button _cancel = new Button();
        // 取消信号源（传给 VideoExporter）。
        private readonly CancellationTokenSource _cts = new CancellationTokenSource();

        /// <summary>取消令牌，导出线程据此判断是否需要中止。</summary>
        public CancellationToken Token => _cts.Token;

        /// <summary>用户是否点了取消（主窗体据此显示“已取消”而不是“失败”）。</summary>
        public bool CancelRequested { get; private set; }

        /// <summary>构造函数：搭进度界面。</summary>
        public ExportProgressDialog()
        {
            Text = "正在导出字符视频…";                                  // 标题
            FormBorderStyle = FormBorderStyle.FixedDialog;                 // 固定大小
            ControlBox = false;                                            // 没有关闭按钮，只能用“取消”
            StartPosition = FormStartPosition.CenterParent;                // 居中
            ClientSize = new Size(480, 150);                                // 尺寸
            BackColor = Color.White;                                        // 白底
            Font = new Font("Microsoft YaHei UI", 9f);

            // 说明文字。
            _label.Location = new Point(16, 14);
            _label.Size = new Size(448, 46);
            _label.Text = "正在准备导出…";
            Controls.Add(_label);

            // 进度条。
            _bar.Location = new Point(16, 66);
            _bar.Size = new Size(448, 20);
            _bar.Minimum = 0;                                               // 进度下限
            _bar.Maximum = 1000;                                            // 用千分比提高分辨率
            Controls.Add(_bar);

            // 取消按钮。
            _cancel.Text = "取消";
            _cancel.Location = new Point(374, 104);
            _cancel.Size = new Size(90, 30);
            _cancel.Click += (s, e) => RequestCancel();                     // 点击取消
            Controls.Add(_cancel);
        }

        /// <summary>请求取消：只置标志，真正的进程回收在导出线程里做。</summary>
        private void RequestCancel()
        {
            if (CancelRequested) return;                                    // 已经请求过
            CancelRequested = true;                                         // 记录
            _cancel.Enabled = false;                                        // 防止重复点击
            _label.Text = "正在取消…（等待 ffmpeg 回收并删除临时文件）";
            _cts.Cancel();                                                  // 发出取消信号
        }

        /// <summary>进度回调（可能来自工作线程，必须切回 UI 线程）。</summary>
        public void Report(long frames, long expected, string message)
        {
            // 窗口已释放就忽略（导出收尾时可能还会回调一次）。
            if (IsDisposed || !IsHandleCreated) return;
            try
            {
                // BeginInvoke 异步排队，不阻塞导出线程（同步 Invoke 在取消时会死锁）。
                BeginInvoke(new Action(() =>
                {
                    if (IsDisposed) return;                                 // 二次保护
                    _label.Text = message;                                  // 更新说明
                    // 进度条按千分比：期望为 0 时显示为滚动未知状态。
                    if (expected > 0)
                    {
                        int v = (int)Math.Min(1000, frames * 1000 / expected);
                        _bar.Value = v;                                      // 设置进度
                    }
                }));
            }
            catch (Exception)
            {
                // 窗口正在关闭时 BeginInvoke 可能抛异常，忽略即可。
            }
        }
    }
}
