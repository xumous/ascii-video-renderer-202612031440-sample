// 徐某 ASCII 视频工坊 · C# 主窗口
// 功能：打开/拖入视频或图片、播放（含声音）、实时调列数/帧率/音量/背景、
//       导出字符视频（长视频不断尾）、导出当前帧 PNG/TXT。
using System; // 基础
using System.Collections.Generic; // 集合
using System.Diagnostics; // Process
using System.Drawing; // 绘图
using System.Drawing.Imaging; // 图片格式
using System.IO; // 文件
using System.Linq; // 查询
using System.Text; // 编码
using System.Threading; // 线程
using Timer = System.Windows.Forms.Timer; // 明确使用 WinForms 定时器，避免与 Threading.Timer 冲突
using System.Windows.Forms; // WinForms

namespace XyxAscii // 命名空间
{
    /// <summary>主窗口：耗时操作放后台，界面只负责显示。</summary>
    public sealed class MainForm : Form // 主窗体
    {
        readonly PictureBox _screen = new PictureBox(); // 画布
        readonly Label _status = new Label(); // 状态文字
        readonly Label _sign = new Label(); // 署名
        readonly TrackBar _cols = new TrackBar(); // 列数
        readonly NumericUpDown _fps = new NumericUpDown(); // 帧率
        readonly TrackBar _volume = new TrackBar(); // 音量
        readonly CheckBox _fill = new CheckBox(); // 背景填充
        readonly ComboBox _encoder = new ComboBox(); // 编码器
        readonly ComboBox _quality = new ComboBox(); // 质量
        readonly CheckBox _mkv = new CheckBox(); // MKV
        readonly CheckBox _hevc = new CheckBox(); // HEVC
        readonly CheckBox _audio = new CheckBox(); // 音频
        readonly TrackBar _seek = new TrackBar(); // 进度
        readonly Label _time = new Label(); // 时间
        readonly Label _colsVal = new Label(); // 列数数值
        readonly Label _fpsVal = new Label(); // 帧率数值
        readonly Timer _uiTimer = new Timer(); // 帧显示定时器
        readonly Timer _debounce = new Timer(); // 列数防抖
        readonly TableLayoutPanel _root = new TableLayoutPanel(); // 根布局

        Process _decoder; // 解码进程
        Process _audioProc; // 音频进程
        Thread _reader; // 读帧线程
        int _token; // 播放会话号
        Bitmap _pending; // 待显示帧
        byte[] _lastRgb; // 最近一帧网格
        int _lastCols, _lastRows; // 最近网格尺寸
        MediaInfo _info = new MediaInfo(); // 元信息
        string _path = ""; // 当前文件
        bool _isVideo; // 是否视频
        bool _playing; // 播放中
        double _pos; // 暂停位置
        double _base; // 播放起点
        long _t0ms; // 播放起始毫秒
        bool _swapping; // 换帧重入保护
        bool _seeking; // 是否正在拖动进度条

        public MainForm() // 构造
        {
            Text = "徐某 ASCII 视频工坊 v1.0"; // 标题
            AutoScaleMode = AutoScaleMode.None; // 关闭自动缩放：布局按 1:1 像素设计，避免高 DPI 下控件被放大裁切
            ClientSize = new Size(1280, 800); // 尺寸
            MinimumSize = new Size(980, 640); // 最小
            BackColor = Color.FromArgb(16, 18, 22); // 深色背景
            ForeColor = Color.Gainsboro; // 文字
            AllowDrop = true; // 允许拖放
            DragEnter += (s, e) => { if (e.Data.GetDataPresent(DataFormats.FileDrop)) e.Effect = DragDropEffects.Copy; }; // 拖入
            DragDrop += (s, e) => { var f = (string[])e.Data.GetData(DataFormats.FileDrop); if (f != null && f.Length > 0) OpenPath(f[0]); }; // 放下

            _root.Dock = DockStyle.Fill; // 铺满
            _root.ColumnCount = 1; // 一列
            _root.RowCount = 5; // 五行：菜单/工具条/内容/进度/状态
            _root.RowStyles.Add(new RowStyle(SizeType.AutoSize)); // 菜单
            _root.RowStyles.Add(new RowStyle(SizeType.Absolute, 46)); // 工具条
            _root.RowStyles.Add(new RowStyle(SizeType.Percent, 100)); // 内容
            _root.RowStyles.Add(new RowStyle(SizeType.Absolute, 54)); // 播放控制
            _root.RowStyles.Add(new RowStyle(SizeType.Absolute, 26)); // 状态栏
            Controls.Add(_root); // 添加

            _root.Controls.Add(BuildMenu(), 0, 0); // 菜单
            _root.Controls.Add(BuildToolbar(), 0, 1); // 工具条
            _root.Controls.Add(BuildContent(), 0, 2); // 画布 + 右侧栏
            _root.Controls.Add(BuildTransport(), 0, 3); // 播放控制
            _root.Controls.Add(BuildStatus(), 0, 4); // 状态栏

            _uiTimer.Interval = 40; // 40ms 轮询
            _uiTimer.Tick += (s, e) => SwapFrame(); // 换帧
            _uiTimer.Start(); // 启动
            _debounce.Interval = 160; // 防抖
            _debounce.Tick += (s, e) => { _debounce.Stop(); ApplyColumns(); }; // 触发
            var tick = new Timer { Interval = 200 }; // 进度刷新
            tick.Tick += (s, e) => // 每 200ms
            {
                if (!_playing) return; // 未播放
                _pos = Position(); // 当前位置
                if (_info.Duration > 0) _seek.Value = (int)Math.Min(1000, _pos / _info.Duration * 1000); // 进度
                _time.Text = Fmt(_pos) + " / " + Fmt(_info.Duration); // 时间
            };
            tick.Start(); // 启动
        }

        MenuStrip BuildMenu() // 菜单
        {
            var menu = new MenuStrip { Dock = DockStyle.Fill, BackColor = Color.FromArgb(22, 26, 32), ForeColor = Color.Gainsboro }; // 菜单
            var file = new ToolStripMenuItem("文件"); // 文件
            file.DropDownItems.Add(Item("打开…", (s, e) => OpenDialog())); // 打开
            file.DropDownItems.Add(Item("导出字符视频…", (s, e) => ExportDialog())); // 导出
            file.DropDownItems.Add(Item("导出当前帧 PNG…", (s, e) => SavePng())); // PNG
            file.DropDownItems.Add(Item("导出当前帧 TXT…", (s, e) => SaveTxt())); // TXT
            file.DropDownItems.Add(new ToolStripSeparator()); // 分隔
            file.DropDownItems.Add(Item("退出", (s, e) => Close())); // 退出
            var play = new ToolStripMenuItem("播放"); // 播放
            play.DropDownItems.Add(Item("播放 / 暂停", (s, e) => TogglePlay())); // 切换
            play.DropDownItems.Add(Item("停止", (s, e) => Stop())); // 停止
            var help = new ToolStripMenuItem("帮助"); // 帮助
            help.DropDownItems.Add(Item("关于", (s, e) => About())); // 关于
            menu.Items.AddRange(new ToolStripItem[] { file, play, help }); // 加入
            MainMenuStrip = menu; // 主菜单
            return menu; // 返回
        }

        static ToolStripMenuItem Item(string text, EventHandler h) // 菜单项
        {
            var it = new ToolStripMenuItem(text); // 创建
            it.Click += h; // 事件
            return it; // 返回
        }

        Panel BuildToolbar() // 工具条
        {
            var bar = new Panel { Dock = DockStyle.Fill, BackColor = Color.FromArgb(20, 24, 29), Padding = new Padding(8, 6, 8, 6) }; // 容器
            var flow = new FlowLayoutPanel { Dock = DockStyle.Fill, WrapContents = false }; // 流式
            flow.Controls.Add(Btn("打开", (s, e) => OpenDialog())); // 打开
            flow.Controls.Add(Btn("播放/暂停", (s, e) => TogglePlay())); // 播放
            flow.Controls.Add(Btn("停止", (s, e) => Stop())); // 停止
            flow.Controls.Add(Btn("导出视频", (s, e) => ExportDialog())); // 导出
            flow.Controls.Add(Btn("导出PNG", (s, e) => SavePng())); // PNG
            flow.Controls.Add(Btn("导出TXT", (s, e) => SaveTxt())); // TXT
            flow.Controls.Add(new Label { Text = "把视频拖入窗口即可播放 · 默认 300 列 / 24 fps", AutoSize = true, ForeColor = Color.Gray, Margin = new Padding(18, 10, 0, 0) }); // 提示
            bar.Controls.Add(flow); // 加入
            return bar; // 返回
        }

        static Button Btn(string text, EventHandler h) // 按钮
        {
            var b = new Button { Text = text, AutoSize = true, FlatStyle = FlatStyle.Flat, BackColor = Color.FromArgb(32, 40, 48), ForeColor = Color.Gainsboro, Margin = new Padding(0, 2, 6, 2), Padding = new Padding(9, 5, 9, 5) }; // 样式
            b.FlatAppearance.BorderColor = Color.FromArgb(52, 64, 76); // 边框
            b.Click += h; // 事件
            return b; // 返回
        }

        TableLayoutPanel BuildContent() // 内容区：左画布、右参数
        {
            var t = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 1, BackColor = Color.FromArgb(10, 12, 15) }; // 布局
            t.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); // 画布自适应
            t.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 306)); // 右栏固定
            _screen.Dock = DockStyle.Fill; // 填充
            _screen.BackColor = Color.Black; // 黑底
            _screen.SizeMode = PictureBoxSizeMode.Zoom; // 等比
            t.Controls.Add(_screen, 0, 0); // 左
            t.Controls.Add(BuildSidebar(), 1, 0); // 右
            return t; // 返回
        }

        Panel BuildSidebar() // 右侧参数
        {
            var panel = new Panel { Dock = DockStyle.Fill, BackColor = Color.FromArgb(20, 24, 29), Padding = new Padding(8), AutoScroll = true }; // 容器
            var flow = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoScroll = true }; // 流式
            flow.Width = 286; // 宽度

            _cols.Minimum = XuEngine.MinCols; _cols.Maximum = XuEngine.MaxCols; _cols.Value = 300; _cols.TickStyle = TickStyle.None; _cols.Width = 262; // 列数
            _cols.ValueChanged += (s, e) => { _colsVal.Text = _cols.Value.ToString(); _debounce.Stop(); _debounce.Start(); }; // 防抖
            _colsVal.Text = "300"; _colsVal.ForeColor = Color.FromArgb(46, 230, 168); // 数值
            _fps.Minimum = XuEngine.MinFps; _fps.Maximum = XuEngine.MaxFps; _fps.Value = 24; _fps.Width = 80; // 帧率
            _fps.ValueChanged += (s, e) => { _fpsVal.Text = _fps.Value.ToString(); if (_playing) StartPlay(Position()); }; // 立即生效
            _fpsVal.Text = "24"; _fpsVal.ForeColor = Color.FromArgb(46, 230, 168); // 数值
            _fill.Text = "填充字符格背景"; _fill.Checked = true; _fill.ForeColor = Color.Gainsboro; _fill.AutoSize = true; // 背景
            _fill.CheckedChanged += (s, e) => RedrawLast(); // 重绘

            flow.Controls.Add(Group("字符设置", // 第一组
                Pair("字符列数", _colsVal), _cols, Pair("刷新帧率", _fpsVal), _fps, _fill));

            _encoder.Items.AddRange(new object[] { "auto", "nvenc", "qsv", "amf", "cpu" }); _encoder.SelectedIndex = 0; _encoder.Width = 262; _encoder.DropDownStyle = ComboBoxStyle.DropDownList; // 编码器
            _quality.Items.AddRange(new object[] { "高质量", "标准", "小体积" }); _quality.SelectedIndex = 1; _quality.Width = 262; _quality.DropDownStyle = ComboBoxStyle.DropDownList; // 质量
            _mkv.Text = "使用 MKV 封装"; _mkv.ForeColor = Color.Gainsboro; _mkv.AutoSize = true; // MKV
            _hevc.Text = "使用 HEVC(H.265)"; _hevc.ForeColor = Color.Gainsboro; _hevc.AutoSize = true; // HEVC
            _audio.Text = "保留音频"; _audio.ForeColor = Color.Gainsboro; _audio.AutoSize = true; _audio.Checked = true; // 音频
            flow.Controls.Add(Group("导出设置", _encoder, _quality, _mkv, _hevc, _audio)); // 第二组
            flow.Controls.Add(new Label { Text = "长视频导出：音频自动补长，结束时校验帧数；帧数不足会明确报错，不再假报完成；同名输出自动改名，绝不覆盖旧文件。", AutoSize = true, MaximumSize = new Size(268, 0), ForeColor = Color.Gray }); // 说明
            panel.Controls.Add(flow); // 加入
            return panel; // 返回
        }

        static TableLayoutPanel Pair(string text, Label value) // 标签 + 数值一行
        {
            var t = new TableLayoutPanel { ColumnCount = 2, RowCount = 1, Width = 262, Height = 24, Margin = new Padding(0, 8, 0, 0) }; // 两列
            t.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 65)); // 左标签
            t.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 35)); // 右数值
            t.Controls.Add(new Label { Text = text, Dock = DockStyle.Fill, ForeColor = Color.Gray, TextAlign = ContentAlignment.MiddleLeft }, 0, 0); // 标签
            value.Dock = DockStyle.Fill; value.TextAlign = ContentAlignment.MiddleRight; // 数值
            t.Controls.Add(value, 1, 0); // 右
            return t; // 返回
        }

        static GroupBox Group(string title, params Control[] children) // 分组框
        {
            var g = new GroupBox { Text = title, ForeColor = Color.FromArgb(46, 230, 168), Width = 282, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Margin = new Padding(0, 0, 0, 10), Padding = new Padding(10, 24, 10, 10) }; // 分组（顶部留出标题空间）
            var f = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Width = 258, Location = new Point(10, 24) }; // 内部流式
            foreach (Control c in children) { c.Margin = new Padding(0, 2, 0, 2); f.Controls.Add(c); } // 添加
            g.Controls.Add(f); // 加入
            return g; // 返回
        }

        Panel BuildTransport() // 播放控制
        {
            var t = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 3, RowCount = 1, BackColor = Color.FromArgb(20, 24, 29), Padding = new Padding(10, 6, 10, 6) }; // 布局
            t.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); // 进度条
            t.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 150)); // 音量
            t.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 120)); // 时间
            _seek.Dock = DockStyle.Fill; _seek.Minimum = 0; _seek.Maximum = 1000; _seek.TickStyle = TickStyle.None; // 进度
            _seek.MouseDown += (s, e) => { _seeking = true; }; // 开始拖动
            _seek.MouseUp += (s, e) => { _seeking = false; JumpTo(SeekTarget()); }; // 松开跳转
            _seek.Scroll += (s, e) => { if (_seeking) _time.Text = Fmt(SeekTarget()) + " / " + Fmt(_info.Duration); }; // 拖动显示
            _time.Text = "00:00 / 00:00"; _time.ForeColor = Color.Gray; _time.Dock = DockStyle.Fill; _time.TextAlign = ContentAlignment.MiddleRight; // 时间
            var volBox = new TableLayoutPanel { ColumnCount = 2, RowCount = 1, Dock = DockStyle.Fill }; // 音量容器
            volBox.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 38)); // 标签
            volBox.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); // 条
            volBox.Controls.Add(new Label { Text = "音量", ForeColor = Color.Gray, Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleLeft }, 0, 0); // 标签
            _volume.Minimum = 0; _volume.Maximum = 100; _volume.Value = 80; _volume.TickStyle = TickStyle.None; _volume.Dock = DockStyle.Fill; // 音量
            _volume.Scroll += (s, e) => { if (_playing) RestartAudio(Position()); }; // 立即生效
            volBox.Controls.Add(_volume, 1, 0); // 条
            t.Controls.Add(_seek, 0, 0); t.Controls.Add(volBox, 1, 0); t.Controls.Add(_time, 2, 0); // 添加
            return t; // 返回
        }

        Panel BuildStatus() // 状态栏
        {
            var strip = new Panel { Dock = DockStyle.Fill, BackColor = Color.FromArgb(14, 17, 20) }; // 容器
            _status.Text = "等待打开文件"; _status.ForeColor = Color.Gray; _status.AutoSize = true; _status.Left = 10; _status.Top = 5; // 状态
            _sign.Text = "徐某 · 249050433"; _sign.ForeColor = Color.DimGray; _sign.AutoSize = true; _sign.Top = 5; // 署名
            strip.Controls.Add(_status); strip.Controls.Add(_sign); // 添加
            strip.Resize += (s, e) => _sign.Left = Math.Max(10, strip.Width - _sign.Width - 14); // 右对齐
            return strip; // 返回
        }

        void SetStatus(string text) // 更新状态
        {
            if (InvokeRequired) { try { BeginInvoke(new Action(() => SetStatus(text))); } catch { } return; } // 跨线程
            _status.Text = text; // 设置
        }

        static string Fmt(double s) // 时间格式
        {
            int v = Math.Max(0, (int)s); // 取整
            return (v / 60).ToString("00") + ":" + (v % 60).ToString("00"); // mm:ss
        }

        double Position() // 当前位置
        {
            if (!_playing) return _pos; // 暂停
            double now = _base + (Environment.TickCount64 - _t0ms) / 1000.0; // 实时
            return Math.Min(_info.Duration > 0 ? _info.Duration : 1e9, now); // 不超过总长
        }

        void OpenDialog() // 打开对话框
        {
            using (var d = new OpenFileDialog { Title = "打开视频或图片", Filter = "视频/图片|*.mp4;*.mkv;*.avi;*.mov;*.webm;*.flv;*.ts;*.m4v;*.gif;*.png;*.jpg;*.jpeg;*.bmp;*.webp|所有文件|*.*" }) // 对话框
                if (d.ShowDialog(this) == DialogResult.OK) OpenPath(d.FileName); // 打开
        }

        public void OpenPath(string path) // 打开媒体（供命令行启动时调用）
        {
            try // 统一异常处理
            {
                if (!File.Exists(path)) { MessageBox.Show(this, "文件不存在：\n" + path, "错误"); return; } // 校验
                Stop(); // 先停
                _path = path; // 记录
                _isVideo = !new[] { ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp" }.Contains(Path.GetExtension(path).ToLowerInvariant()); // 类型
                Text = Path.GetFileName(path) + " - 徐某 ASCII 视频工坊 v1.0"; // 标题
                _info = XuEngine.Probe(path); // 探测
                if (!_isVideo) _info.Duration = 0; // 图片无时长
                if (_info.Width <= 0) { MessageBox.Show(this, _info.Error, "无法打开"); return; } // 失败
                _seek.Value = 0; _pos = 0; _base = 0; _time.Text = "00:00 / " + Fmt(_info.Duration); // 归零
                if (_isVideo) { StartPlay(0); SetStatus($"正在播放 {Path.GetFileName(path)} · {_info.Width}x{_info.Height} · {_cols.Value} 列"); } // 视频
                else // 图片
                {
                    ShowGrid(XuEngine.DecodeFrame(path, _cols.Value, XuEngine.CellRows(_info.Width, _info.Height, _cols.Value), 0)); // 解码
                    SetStatus("静态图片：" + Path.GetFileName(path) + $" · {_info.Width}x{_info.Height}"); // 状态
                }
            }
            catch (Exception ex) { MessageBox.Show(this, ex.Message, "打开失败"); } // 失败
        }

        int VideoRows() // 行数
        {
            return XuEngine.CellRows(_info.Width, _info.Height, _cols.Value); // 按元信息
        }

        void StartPlay(double seek) // 开始播放
        {
            KillProcs(); // 清旧
            _token++; // 新会话
            int token = _token; // 保存
            _playing = true; // 标记
            _base = seek; // 起点
            _t0ms = Environment.TickCount64; // 计时
            _pos = seek; // 位置
            string ff = XuEngine.FindFfmpeg(); // ffmpeg
            if (ff.Length == 0) { MessageBox.Show(this, "未找到 ffmpeg，无法播放/导出", "缺少 FFmpeg"); _playing = false; return; } // 无工具
            int cols = _cols.Value, rows = VideoRows(), fps = (int)_fps.Value; // 参数
            var args = new List<string> { "-hide_banner", "-nostdin", "-v", "error" }; // 基础
            if (seek > 0) { args.Add("-ss"); args.Add(seek.ToString("F3", System.Globalization.CultureInfo.InvariantCulture)); } // 跳转
            args.AddRange(new[] { "-i", _path, "-map", "0:v:0", "-an", "-vf", $"scale={cols}:{rows}:flags=bilinear,fps={fps}", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1" }); // 解码
            var psi = new ProcessStartInfo(ff) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true }; // 启动信息
            foreach (string a in args) psi.ArgumentList.Add(a); // 参数
            try { _decoder = Process.Start(psi); } catch (Exception ex) { MessageBox.Show(this, ex.Message, "播放失败"); _playing = false; return; } // 启动
            StartAudio(seek); // 音频
            int frameBytes = cols * rows * 3; // 帧大小
            _reader = new Thread(() => ReadFrames(token, frameBytes, cols, rows)) { IsBackground = true }; // 读帧线程
            _reader.Start(); // 启动
        }

        void ReadFrames(int token, int frameBytes, int cols, int rows) // 后台读帧
        {
            Process p = _decoder; // 当前进程
            if (p == null) return; // 无
            byte[] buf = new byte[frameBytes]; // 缓冲
            while (_token == token && !p.HasExited) // 会话有效
            {
                int got = 0; // 已读
                while (got < frameBytes) // 读满
                {
                    int n; // 本次
                    try { n = p.StandardOutput.BaseStream.Read(buf, got, frameBytes - got); } catch { return; } // 读
                    if (n <= 0) break; // 结束
                    got += n; // 累加
                }
                if (got < frameBytes) break; // 残帧
                try // 渲染
                {
                    byte[] copy = (byte[])buf.Clone(); // 拷贝
                    _lastRgb = copy; _lastCols = cols; _lastRows = rows; // 记住
                    Bitmap bmp = XuEngine.Render(copy, cols, rows, _fill.Checked); // 渲染
                    Interlocked.Exchange(ref _pending, bmp)?.Dispose(); // 替换旧帧
                }
                catch { break; } // 出错退出
            }
            if (_token == token) // 自然结束
            {
                try { BeginInvoke(new Action(() => { _playing = false; SetStatus("播放结束"); KillProcs(); })); } catch { } // 回到 UI
            }
        }

        void StartAudio(double seek) // 播放声音
        {
            if (_volume.Value <= 0) return; // 静音
            string fp = XuEngine.FindFfplay(); // ffplay
            if (fp.Length == 0) return; // 没有则静音
            var args = new List<string> { "-hide_banner", "-v", "error", "-nodisp", "-autoexit", "-volume", _volume.Value.ToString() }; // 基础
            if (seek > 0) { args.Add("-ss"); args.Add(seek.ToString("F3", System.Globalization.CultureInfo.InvariantCulture)); } // 跳转
            args.Add(_path); // 文件
            var psi = new ProcessStartInfo(fp) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true }; // 启动信息
            foreach (string a in args) psi.ArgumentList.Add(a); // 参数
            try { _audioProc = Process.Start(psi); _audioProc.BeginOutputReadLine(); _audioProc.BeginErrorReadLine(); } catch { _audioProc = null; } // 启动
        }

        void RestartAudio(double seek) // 重启音频
        {
            try { if (_audioProc != null && !_audioProc.HasExited) _audioProc.Kill(true); } catch { } // 停旧
            _audioProc = null; // 清空
            if (_playing) StartAudio(seek); // 重开
        }

        void SwapFrame() // 换帧
        {
            if (_swapping) return; // 防重入
            Bitmap bmp = Interlocked.Exchange(ref _pending, null); // 取
            if (bmp == null) return; // 无
            _swapping = true; // 标记
            try { var old = _screen.Image; _screen.Image = bmp; old?.Dispose(); } finally { _swapping = false; } // 替换
        }

        void ShowGrid(byte[] rgb) // 显示一帧
        {
            _lastRgb = rgb; _lastCols = _cols.Value; _lastRows = XuEngine.CellRows(_info.Width, _info.Height, _cols.Value); // 记住
            var bmp = XuEngine.Render(rgb, _lastCols, _lastRows, _fill.Checked); // 渲染
            var old = _screen.Image; _screen.Image = bmp; old?.Dispose(); // 替换
        }

        void RedrawLast() // 重绘
        {
            if (_lastRgb == null) return; // 没帧
            try { var bmp = XuEngine.Render(_lastRgb, _lastCols, _lastRows, _fill.Checked); var old = _screen.Image; _screen.Image = bmp; old?.Dispose(); } catch { } // 重绘
        }

        void ApplyColumns() // 应用列数
        {
            if (_path.Length == 0) return; // 没文件
            if (_playing) { StartPlay(Position()); return; } // 重启
            try { ShowGrid(XuEngine.DecodeFrame(_path, _cols.Value, VideoRows(), _isVideo ? _pos : 0)); } catch { } // 单帧
        }

        void TogglePlay() // 播放/暂停
        {
            if (!_isVideo || _path.Length == 0) return; // 只对视频
            if (_playing) { _pos = Position(); _playing = false; _token++; KillProcs(); SetStatus($"已暂停于 {_pos:F1}s"); } // 暂停
            else { StartPlay(_pos); SetStatus("正在播放"); } // 播放
        }

        void Stop() // 停止
        {
            _playing = false; _token++; KillProcs(); _pos = 0; _base = 0; // 归零
            _seek.Value = 0; _time.Text = "00:00 / " + Fmt(_info.Duration); // 界面
            SetStatus("已停止"); // 状态
        }

        void KillProcs() // 结束进程
        {
            try { if (_decoder != null && !_decoder.HasExited) _decoder.Kill(true); } catch { } // 解码
            try { if (_audioProc != null && !_audioProc.HasExited) _audioProc.Kill(true); } catch { } // 音频
            _decoder = null; _audioProc = null; // 清空
        }

        double SeekTarget() // 进度条时间
        {
            return _seek.Value / 1000.0 * Math.Max(0.0, _info.Duration); // 计算
        }

        void JumpTo(double t) // 跳转
        {
            if (_path.Length == 0 || !_isVideo) return; // 只对视频
            _pos = t; // 记录
            if (_playing) StartPlay(t); // 重启
            else { try { ShowGrid(XuEngine.DecodeFrame(_path, _cols.Value, VideoRows(), t)); } catch { } } // 单帧
            _time.Text = Fmt(t) + " / " + Fmt(_info.Duration); // 显示
        }

        void SavePng() // 导出 PNG
        {
            if (_screen.Image == null) { MessageBox.Show(this, "请先打开视频或图片"); return; } // 校验
            using (var d = new SaveFileDialog { Title = "保存字符画 PNG", Filter = "PNG 图片|*.png", FileName = "xyx-ascii.png" }) // 对话框
                if (d.ShowDialog(this) == DialogResult.OK) { try { _screen.Image.Save(d.FileName, ImageFormat.Png); SetStatus("已保存：" + d.FileName); } catch (Exception ex) { MessageBox.Show(this, ex.Message, "保存失败"); } } // 保存
        }

        void SaveTxt() // 导出 TXT
        {
            if (_lastRgb == null) { MessageBox.Show(this, "请先打开视频或图片"); return; } // 校验
            using (var d = new SaveFileDialog { Title = "保存字符画 TXT", Filter = "文本文件|*.txt", FileName = "xyx-ascii.txt" }) // 对话框
                if (d.ShowDialog(this) == DialogResult.OK) { try { File.WriteAllText(d.FileName, XuEngine.TextArt(_lastRgb, _lastCols, _lastRows), Encoding.UTF8); SetStatus("已导出文本：" + d.FileName); } catch (Exception ex) { MessageBox.Show(this, ex.Message, "保存失败"); } } // 写文件
        }

        void ExportDialog() // 导出对话框
        {
            if (!_isVideo || _path.Length == 0) { MessageBox.Show(this, "请先打开一个视频文件"); return; } // 校验
            using (var dlg = new ExportForm(_path, _cols.Value, (int)_fps.Value, _fill.Checked)) // 对话框
                if (dlg.ShowDialog(this) == DialogResult.OK) SetStatus("导出完成：" + dlg.ResultMessage); // 完成
        }

        void About() // 关于
        {
            MessageBox.Show(this,
                "徐某 ASCII 视频工坊 v1.0\n\n" +
                "把视频/图片实时转成彩色字符画，并用 FFmpeg 导出字符视频。\n\n" +
                "特点：\n· 4x8 字符格 + 48 级抗锯齿梯度，画面比例不变\n" +
                "· GPU 编码自动探测，失败回退 CPU\n" +
                "· 长视频导出修复：音频补帧、帧数校验、绝不覆盖同名文件\n\n" +
                "署名：徐某 · 249050433", "关于"); // 文本
        }
    }
}
