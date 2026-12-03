// 徐某 ASCII 视频渲染器主窗体（C# WinForms）。
// 职责：把“菜单 + 字符画画布 + 右侧控制面板 + 状态栏”组装起来，串起打开/播放/暂停/停止、
// 列数/帧率/音量调节、背景填充、保存 PNG、导出 TXT、导出整段字符视频，以及拖拽与快捷键。
// 为什么主窗体单独一个文件：它是唯一持有 UI 线程与播放引擎引用的地方，
// 渲染算法（Engine）、媒体探测（Media）、导出流水线（Export）都通过公开方法被它调用，职责边界清楚。
// 用到的知识：WinForms 布局与事件、System.Windows.Forms.Timer 轮询“最新帧”（渲染跟不上时自然丢帧）、
// 画面用 AsciiCanvas 自绘（等比居中 + 最近邻放大）、跨线程更新进度、DialogResult 串联导出对话框。

using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Reflection;
using System.Threading.Tasks;
using System.Windows.Forms;
using XuMouAscii.Engine;
using XuMouAscii.Export;
using XuMouAscii.Media;
using XuMouAscii.Ui;

namespace XuMouAscii
{
    /// <summary>主窗口：徐某 ASCII 视频渲染器的全部交互入口。</summary>
    public sealed class MainForm : Form
    {
        // 渲染引擎单例（图集只解码一次）。
        private readonly XuMouAsciiEngine _engine = XuMouAsciiEngine.Shared;
        // 播放引擎（ffmpeg 解码 + ffplay 声音）。
        private readonly PlaybackEngine _player = new PlaybackEngine();
        // 字符画画布。
        private readonly AsciiCanvas _canvas = new AsciiCanvas();
        // 状态栏左侧提示 / 右侧尺寸信息。
        private readonly ToolStripStatusLabel _statusLeft = new ToolStripStatusLabel();
        private readonly ToolStripStatusLabel _statusRight = new ToolStripStatusLabel();
        // 列数滑块与数值标签。
        private readonly TrackBar _colBar = new TrackBar();
        private readonly Label _colValue = new Label();
        // 帧率滑块与数值标签。
        private readonly TrackBar _fpsBar = new TrackBar();
        private readonly Label _fpsValue = new Label();
        // 音量滑块与数值标签。
        private readonly TrackBar _volBar = new TrackBar();
        private readonly Label _volValue = new Label();
        // 背景颜色填充开关。
        private readonly CheckBox _fillBox = new CheckBox();
        // 播放/暂停按钮（文字随状态变化）。
        private readonly Button _playBtn = new Button();
        // 播放引擎是否处于“播放中”（用于按钮文字与结束检测）。
        private bool _playing;
        // 当前显示的字符画（保存 PNG 用；切换时旧位图要 Dispose）。
        private Bitmap? _art;
        // 视频模式下的最新一帧网格（导出 TXT 用，避免二次缩放导致比例不一致）。
        private byte[]? _lastGrid;
        // 网格行数。
        private int _gridRows;
        // 生成 _lastGrid 时使用的列数（导出 TXT 必须用它，否则列数一变网格就对不上）。
        private int _gridCols;
        // 图片模式下的原图 RGB 与尺寸。
        private byte[]? _imageRgb;
        private int _imageW;
        private int _imageH;
        // 当前是否处于视频模式（否则是图片或空状态）。
        private bool _videoMode;
        // 暂停位置（秒），用于“继续播放”。
        private double _resumeSeconds;
        // 上一次渲染过的帧序号，序号没变就不重绘。
        private long _lastSeq = -1;
        // 轮询“最新帧”的定时器（15ms 一跳，渲染按需进行）。
        private readonly System.Windows.Forms.Timer _tick = new System.Windows.Forms.Timer();
        // 参数调整防抖定时器（拖动滑块时不要每 1px 就重启 ffmpeg）。
        private readonly System.Windows.Forms.Timer _debounce = new System.Windows.Forms.Timer();
        // 右侧控制面板（视图菜单可以隐藏它）。
        private Panel _sidePanel = null!;

        /// <summary>构造函数：设置窗口属性并搭建全部控件；initialFile 非空时启动后自动打开。</summary>
        public MainForm(string? initialFile = null)
        {
            // 标题栏（含署名）。
            Text = "徐某 ASCII 视频渲染器 · V6 字符视频·跨平台·视频/TXT导出";
            // 初始窗口尺寸，足够显示 300 列字符画。
            ClientSize = new Size(1180, 740);
            // 最小尺寸，防止布局被挤坏。
            MinimumSize = new Size(900, 600);
            // 白底 + 系统字体，保持“默认系统样式、不花哨”。
            BackColor = Color.FromArgb(245, 245, 245);
            Font = new Font("Microsoft YaHei UI", 9f);
            // 允许把文件拖进窗口。
            AllowDrop = true;
            // 键盘事件先给窗体（空格播放/暂停）。
            KeyPreview = true;
            // 从内嵌资源设置窗体图标（任务栏/标题栏）。
            TryLoadIcon();

            // 先放画布（Fill），再放右侧面板（Right），最后是菜单和状态栏。
            _canvas.Dock = DockStyle.Fill;
            _canvas.HintText = "把视频或图片拖到这里\r\n或点击右侧“打开视频 / 打开图片”";
            Controls.Add(_canvas);

            // 右侧控制面板。
            _sidePanel = BuildSidePanel();
            Controls.Add(_sidePanel);

            // 状态栏：左提示 + 右尺寸信息。
            var status = new StatusStrip();
            _statusLeft.Spring = true;                                   // 左侧自动占满剩余宽度
            _statusLeft.TextAlign = ContentAlignment.MiddleLeft;
            _statusLeft.Text = "就绪 · 拖入视频或图片开始";
            _statusRight.TextAlign = ContentAlignment.MiddleRight;
            _statusRight.Text = "无图像 · 字符 4×8 px · 徐某";
            status.Items.Add(_statusLeft);                               // 左
            status.Items.Add(_statusRight);                              // 右
            Controls.Add(status);

            // 菜单栏最后加，保证 Dock 顺序正确（顶部）。
            var menu = BuildMenu();
            MainMenuStrip = menu;                                        // 指定主菜单（快捷键生效）
            Controls.Add(menu);

            // 轮询定时器：15ms 查询一次是否来了新帧。
            _tick.Interval = 15;
            _tick.Tick += (s, e) => PollFrame();
            _tick.Start();

            // 防抖定时器：滑块停止变动 350ms 后再应用参数。
            _debounce.Interval = 350;
            _debounce.Tick += (s, e) =>
            {
                _debounce.Stop();                                        // 只触发一次
                ApplySettings();                                         // 应用列数/帧率/音量
            };

            // 拖拽事件（窗口级）。
            DragEnter += OnDragEnter;
            DragDrop += OnDragDrop;
            // 关闭时释放资源（停 ffmpeg、释放位图）。
            FormClosing += (s, e) => Cleanup();
            // 带文件参数启动时，窗口显示后立刻打开它（等价于拖入）。
            if (!string.IsNullOrWhiteSpace(initialFile) && File.Exists(initialFile))
            {
                Shown += (s, e) => OpenFile(initialFile!);
            }
        }

        /// <summary>从内嵌资源加载窗体图标（exe 图标由工程 ApplicationIcon 指定）。</summary>
        private void TryLoadIcon()
        {
            try
            {
                var asm = Assembly.GetExecutingAssembly();                // 当前程序集
                using Stream? s = asm.GetManifestResourceStream("App.ico"); // 内嵌图标
                if (s != null) Icon = new Icon(s);                        // 设置窗口图标
            }
            catch (Exception)
            {
                // 图标缺失不影响功能，忽略。
            }
        }

        /// <summary>构建菜单：文件 / 播放 / 视图 / 帮助（SPEC 第 5 节）。</summary>
        private MenuStrip BuildMenu()
        {
            var menu = new MenuStrip();                                  // 菜单栏

            // —— 文件 ——
            var file = new ToolStripMenuItem("文件(&F)");
            file.DropDownItems.Add(MenuItem("打开视频…(&O)", Keys.Control | Keys.O, (s, e) => OpenVideoDialog()));
            file.DropDownItems.Add(MenuItem("打开图片…(&I)", Keys.None, (s, e) => OpenImageDialog()));
            file.DropDownItems.Add(new ToolStripSeparator());
            file.DropDownItems.Add(MenuItem("保存当前字符画…(&S)", Keys.Control | Keys.S, (s, e) => SavePng()));
            file.DropDownItems.Add(MenuItem("导出字符视频…(&E)", Keys.Control | Keys.E, (s, e) => ExportVideo()));
            file.DropDownItems.Add(MenuItem("导出当前画面 TXT…(&T)", Keys.Control | Keys.T, (s, e) => ExportTxt()));
            file.DropDownItems.Add(new ToolStripSeparator());
            file.DropDownItems.Add(MenuItem("退出(&Q)", Keys.Control | Keys.Q, (s, e) => Close()));

            // —— 播放 ——
            var play = new ToolStripMenuItem("播放(&P)");
            play.DropDownItems.Add(MenuItem("播放 / 暂停（空格）", Keys.None, (s, e) => TogglePlay()));
            play.DropDownItems.Add(MenuItem("停止(&S)", Keys.None, (s, e) => StopPlayback()));

            // —— 视图 ——
            var view = new ToolStripMenuItem("视图(&V)");
            var togglePanel = MenuItem("显示控制面板(&C)", Keys.None, (s, e) => ToggleSidePanel());
            togglePanel.Checked = true;                                  // 默认显示
            togglePanel.CheckOnClick = true;                             // 点击自动勾选
            view.DropDownItems.Add(togglePanel);

            // —— 帮助 ——
            var help = new ToolStripMenuItem("帮助(&H)");
            help.DropDownItems.Add(MenuItem("关于(&A)", Keys.None, (s, e) =>
            {
                using var dlg = new AboutDialog();                        // 关于对话框
                dlg.ShowDialog(this);                                     // 模态显示
            }));

            menu.Items.Add(file);                                        // 文件
            menu.Items.Add(play);                                        // 播放
            menu.Items.Add(view);                                        // 视图
            menu.Items.Add(help);                                        // 帮助
            return menu;                                                 // 返回菜单栏
        }

        /// <summary>创建一个菜单项（带快捷键与点击事件）。</summary>
        private static ToolStripMenuItem MenuItem(string text, Keys shortcut, EventHandler onClick)
        {
            var item = new ToolStripMenuItem(text);                       // 菜单项
            if (shortcut != Keys.None) item.ShortcutKeys = shortcut;      // 快捷键
            item.Click += onClick;                                        // 点击事件
            return item;                                                  // 返回
        }

        /// <summary>构建右侧控制面板（按 SPEC 第 5 节的顺序排列）。</summary>
        private Panel BuildSidePanel()
        {
            var panel = new Panel
            {
                Dock = DockStyle.Right,                                   // 贴右侧
                Width = 268,                                              // 固定宽度
                BackColor = Color.FromArgb(250, 250, 250),                // 浅灰白
                Padding = new Padding(12),
                AutoScroll = true,                                        // 内容超高时可滚动
            };
            int y = 10;                                                   // 垂直游标

            // 打开视频 / 打开图片。
            AddButton(panel, "打开视频 (Ctrl+O)", ref y, (s, e) => OpenVideoDialog());
            AddButton(panel, "打开图片", ref y, (s, e) => OpenImageDialog());
            // 播放/暂停（按钮文字随状态变化）。
            _playBtn.Text = "播放 / 暂停（空格）";
            _playBtn.Location = new Point(12, y);
            _playBtn.Size = new Size(236, 32);
            _playBtn.Click += (s, e) => TogglePlay();
            panel.Controls.Add(_playBtn);
            y += 38;
            AddButton(panel, "停止", ref y, (s, e) => StopPlayback());
            AddButton(panel, "保存字符画 PNG (Ctrl+S)", ref y, (s, e) => SavePng());
            AddButton(panel, "导出字符视频 (Ctrl+E)", ref y, (s, e) => ExportVideo());
            AddButton(panel, "导出当前画面 TXT (Ctrl+T)", ref y, (s, e) => ExportTxt());

            // 分隔线。
            y += 6;
            var sep = new Label
            {
                BorderStyle = BorderStyle.Fixed3D,
                Location = new Point(12, y),
                Size = new Size(236, 2),
            };
            panel.Controls.Add(sep);
            y += 14;

            // 列数：滑块 10~800，默认 300。
            y = AddSlider(panel, y, "字符列数", _colBar, 10, 800, 300, _colValue,
                          (v) => v.ToString(), (s, e) => OnSliderChanged());
            // 帧率：1~60，默认 24。
            y = AddSlider(panel, y, "帧率 (fps)", _fpsBar, 1, 60, 24, _fpsValue,
                          (v) => v + " fps", (s, e) => OnSliderChanged());
            // 音量：0~100，默认 50。
            y = AddSlider(panel, y, "音量", _volBar, 0, 100, 50, _volValue,
                          (v) => v.ToString(), (s, e) => OnSliderChanged());

            // 背景颜色填充开关。
            _fillBox.Text = "背景颜色填充";
            _fillBox.Location = new Point(14, y);
            _fillBox.Size = new Size(200, 24);
            _fillBox.Checked = true;                                      // 默认开（与原版一致）
            _fillBox.CheckedChanged += (s, e) => ApplySettings();
            panel.Controls.Add(_fillBox);
            y += 32;

            // 版本说明。
            var version = new Label
            {
                Location = new Point(12, y),
                Size = new Size(240, 96),
                ForeColor = Color.FromArgb(90, 90, 90),
                Text = "版本 6.3\n播放：随包 ffmpeg 解码 + ffplay 发声\n" +
                       "显示：等比最大填满窗口，字符格 4×8 px\n" +
                       "导出：H.264/HEVC、MP4/MKV、GPU 自动回退\n" +
                       "长视频：apad + 帧数/时长双校验，绝不截断",
            };
            panel.Controls.Add(version);
            y += 104;

            // 提示文字。
            var tip = new Label
            {
                Location = new Point(12, y),
                Size = new Size(240, 60),
                ForeColor = Color.FromArgb(140, 100, 30),
                Text = "提示：可把视频/图片直接拖进窗口。\n列数越大越清晰，但渲染与导出更慢。",
            };
            panel.Controls.Add(tip);
            return panel;                                                 // 返回面板
        }

        /// <summary>往面板里加一个整宽按钮。</summary>
        private static void AddButton(Panel panel, string text, ref int y, EventHandler onClick)
        {
            var btn = new Button
            {
                Text = text,
                Location = new Point(12, y),
                Size = new Size(236, 32),
            };
            btn.Click += onClick;                                         // 绑定点击
            panel.Controls.Add(btn);                                      // 加入面板
            y += 38;                                                      // 游标下移
        }

        /// <summary>往面板里加一组“标题 + 数值 + 滑块”，返回新的垂直游标。</summary>
        private static int AddSlider(Panel panel, int y, string title, TrackBar bar, int min, int max,
                                     int value, Label valueLabel, Func<int, string> format,
                                     EventHandler onChanged)
        {
            // 标题标签。
            var titleLabel = new Label
            {
                Text = title,
                Location = new Point(12, y),
                AutoSize = true,
            };
            panel.Controls.Add(titleLabel);
            // 数值标签（右对齐显示）。
            valueLabel.Text = format(value);
            valueLabel.Location = new Point(150, y);
            valueLabel.Size = new Size(98, 20);
            valueLabel.TextAlign = ContentAlignment.MiddleRight;
            valueLabel.ForeColor = Color.FromArgb(20, 90, 170);
            panel.Controls.Add(valueLabel);
            y += 24;                                                      // 游标移到滑块行（留足行高，避免原生 TrackBar 覆盖标题）
            // 滑块本体。
            bar.Minimum = min;                                           // 下限
            bar.Maximum = max;                                           // 上限
            bar.Value = Math.Max(min, Math.Min(max, value));              // 默认值（钳制）
            bar.TickFrequency = Math.Max(1, (max - min) / 10);            // 刻度密度
            bar.Location = new Point(8, y);
            bar.Size = new Size(244, 45);
            bar.SmallChange = 1;                                          // 方向键步长
            bar.LargeChange = Math.Max(1, (max - min) / 20);              // 翻页步长
            // 值变化时刷新数值标签并通知外部。
            bar.ValueChanged += (s, e) =>
            {
                valueLabel.Text = format(bar.Value);                     // 更新数字
                onChanged?.Invoke(s, e);                                  // 触发回调
            };
            panel.Controls.Add(bar);
            return y + 45 + 18;                                           // 返回新游标（滑块高 45 + 18 间隔）
        }

        /// <summary>滑块变化：图片模式立即重渲染，视频模式交给防抖定时器。</summary>
        private void OnSliderChanged()
        {
            if (!_videoMode)
            {
                RenderImage();                                           // 图片是静态的，直接重画
                return;
            }
            // 视频模式：重启播放代价大，等用户松手 350ms 后再处理。
            _debounce.Stop();
            _debounce.Start();
        }

        /// <summary>把当前列数/帧率/音量/填充开关应用到播放引擎与渲染。</summary>
        private void ApplySettings()
        {
            // 播放引擎参数。
            _player.Configure(_colBar.Value, _fpsBar.Value, _volBar.Value);
            if (_videoMode)
            {
                // 正在播放就原地重启（列数/帧率变了，必须重新解码；ffplay 音量也只能重启生效）。
                if (_playing)
                {
                    double pos = _player.Pause();                        // 记住位置
                    _lastSeq = -1;                                       // 强制下一帧重绘
                    _player.Start(pos);                                  // 从同一位置继续
                }
                else
                {
                    _lastSeq = -1;                                       // 暂停状态也要重画下一帧
                    SetStatus("列数/帧率已修改，点击播放后按新参数渲染");
                }
                // 立即用当前帧按新列数重画一次（旧网格尺寸不符时 RenderVideoFrame 会自行跳过）。
                byte[]? grid = _lastGrid;
                if (grid != null)
                {
                    RenderVideoFrame(grid);                              // 尝试按新参数重渲染
                }
            }
            else
            {
                RenderImage();                                           // 图片模式重画
            }
            UpdateStatus();                                              // 刷新状态栏
        }

        /// <summary>打开视频文件对话框。</summary>
        private void OpenVideoDialog()
        {
            using var dlg = new OpenFileDialog
            {
                Title = "打开视频",
                Filter = "视频文件|*.mp4;*.avi;*.mkv;*.mov;*.wmv;*.flv;*.webm;*.m4v;*.ts;*.mpg;*.mpeg|" +
                         "所有文件 (*.*)|*.*",
            };
            if (dlg.ShowDialog(this) == DialogResult.OK) OpenFile(dlg.FileName);
        }

        /// <summary>打开图片文件对话框。</summary>
        private void OpenImageDialog()
        {
            using var dlg = new OpenFileDialog
            {
                Title = "打开图片",
                Filter = "图片文件|*.bmp;*.png;*.jpg;*.jpeg;*.gif;*.webp;*.tif;*.tiff|所有文件 (*.*)|*.*",
            };
            if (dlg.ShowDialog(this) == DialogResult.OK) OpenFile(dlg.FileName);
        }

        /// <summary>按扩展名判断是视频还是图片，然后分别打开。</summary>
        private void OpenFile(string path)
        {
            // 扩展名转小写便于比较。
            string ext = Path.GetExtension(path).ToLowerInvariant();
            // 图片扩展名集合。
            string[] imageExts = { ".bmp", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".tif", ".tiff" };
            if (Array.IndexOf(imageExts, ext) >= 0)
            {
                OpenImage(path);                                         // 图片
            }
            else
            {
                OpenVideo(path);                                         // 其它一律当视频，交给 ffmpeg 判断
            }
        }

        /// <summary>打开图片：读入 RGB 后渲染一张静态字符画。</summary>
        private void OpenImage(string path)
        {
            // 先停止正在播放的视频（否则 ffmpeg 还在跑）。
            StopPlayback();
            if (!ImageLoader.LoadRgb(path, out byte[] rgb, out int w, out int h, out string err))
            {
                MessageBox.Show(this, "无法打开图片：\r\n" + err, "打开失败", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;                                                  // 失败不改状态
            }
            // 记录图片模式状态。
            _imageRgb = rgb;
            _imageW = w;
            _imageH = h;
            _videoMode = false;
            _lastGrid = null;                                            // 清掉视频网格
            RenderImage();                                               // 渲染
            SetStatus($"已打开图片：{Path.GetFileName(path)}（{w}×{h}）");
        }

        /// <summary>用当前图片与列数渲染字符画。</summary>
        private void RenderImage()
        {
            byte[]? rgb = _imageRgb;
            if (rgb == null) return;                                     // 没有图片
            Bitmap art = _engine.RenderFrame(rgb, _imageW, _imageH, _colBar.Value, _fillBox.Checked, out int rows);
            if (art == null) return;                                     // 渲染失败保持原样
            ReplaceArt(art);                                             // 换图并释放旧图
            _gridRows = rows;                                            // 记录行数
            UpdateStatus();                                              // 刷新状态栏
        }

        /// <summary>打开视频并开始播放。</summary>
        private void OpenVideo(string path)
        {
            // 清掉图片模式状态。
            _imageRgb = null;
            _imageW = 0;
            _imageH = 0;
            _lastGrid = null;
            // 打开并探测。
            MediaInfo info = _player.Open(path, _colBar.Value, _fpsBar.Value, _volBar.Value);
            if (!info.Ok)
            {
                _videoMode = false;                                      // 打开失败退回空状态
                SetStatus("打开视频失败：" + info.Error);
                MessageBox.Show(this, "无法打开该视频：\r\n" + info.Error, "打开失败",
                                MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;                                                  // 结束
            }
            _videoMode = true;                                           // 标记视频模式
            _resumeSeconds = 0;                                          // 从头开始
            _lastSeq = -1;                                               // 强制首帧渲染
            // 引擎参数与界面保持同步。
            _player.Configure(_colBar.Value, _fpsBar.Value, _volBar.Value);
            // 开始播放。
            bool started = _player.Start(0);
            _playing = started;                                          // 记录播放状态
            _playBtn.Text = started ? "暂停（空格）" : "播放 / 暂停（空格）"; // 更新按钮文字
            SetStatus(started
                ? $"正在播放：{Path.GetFileName(path)}（{info.Width}×{info.Height}，{info.Duration:0.0}s）"
                : $"已打开：{Path.GetFileName(path)}，但播放启动失败（请检查 ffmpeg）");
            UpdateStatus();                                              // 刷新右侧尺寸信息
        }

        /// <summary>播放/暂停切换。</summary>
        private void TogglePlay()
        {
            if (!_videoMode)
            {
                SetStatus("请先打开一个视频");                            // 没有视频不能播
                return;
            }
            if (_playing)
            {
                // 暂停：记住位置并杀进程。
                _resumeSeconds = _player.Pause();
                _playing = false;
                _playBtn.Text = "播放 / 暂停（空格）";
                SetStatus($"已暂停在 {_resumeSeconds:0.00}s");
            }
            else
            {
                // 继续播放（从暂停位置）。
                _player.Configure(_colBar.Value, _fpsBar.Value, _volBar.Value);
                _lastSeq = -1;                                           // 强制重绘
                _playing = _player.Start(_resumeSeconds);
                _playBtn.Text = _playing ? "暂停（空格）" : "播放 / 暂停（空格）";
                SetStatus(_playing ? $"继续播放（{_resumeSeconds:0.00}s）" : "继续播放失败（ffmpeg 未就绪）");
            }
            UpdateStatus();                                              // 刷新状态栏
        }

        /// <summary>停止播放并回到起点。</summary>
        private void StopPlayback()
        {
            if (!_videoMode) return;                                     // 没有视频
            _player.Stop();                                              // 杀进程
            _playing = false;
            _resumeSeconds = 0;
            _lastSeq = -1;
            _playBtn.Text = "播放 / 暂停（空格）";
            SetStatus("已停止");
            UpdateStatus();                                              // 刷新状态栏
        }

        /// <summary>轮询最新一帧（定时器回调）：有新帧就渲染，播放到结尾就提示。</summary>
        private void PollFrame()
        {
            if (!_videoMode) return;                                     // 图片模式不需要轮询
            (byte[]? frame, long seq) = _player.Latest();
            if (frame != null && seq != _lastSeq)
            {
                _lastSeq = seq;                                          // 记住已渲染的序号
                RenderVideoFrame(frame);                                 // 渲染这一帧
            }
            // 播放引擎已经停止但界面还认为在播：说明播放到结尾了。
            if (_playing && !_player.Playing && seq != 0 && frame != null)
            {
                _playing = false;
                _playBtn.Text = "播放 / 暂停（空格）";
                SetStatus("播放结束（点击播放可从头再看）");
            }
        }

        /// <summary>把一帧网格渲染成字符画并显示。</summary>
        private void RenderVideoFrame(byte[] grid)
        {
            int cols = _colBar.Value;                                    // 当前列数
            int rows = _engine.RowCount(_player.Info.Width, _player.Info.Height, cols); // 行数
            // 网格字节数必须与列×行×3 一致，否则说明是旧参数下的帧，丢弃。
            if (rows <= 0 || grid.Length < cols * rows * 3)
            {
                _lastSeq = -1;                                           // 让下一帧重新尝试
                return;
            }
            Bitmap art = _engine.RenderGrid(grid, cols, rows, _fillBox.Checked);
            if (art == null) return;                                     // 渲染失败保持原画面
            ReplaceArt(art);                                             // 换图
            _lastGrid = grid;                                            // 保存网格供导出 TXT
            _gridRows = rows;                                            // 记录行数
            _gridCols = cols;                                            // 记录列数（TXT 导出要用同一组行列）
            UpdateStatus();                                              // 刷新状态栏尺寸
        }

        /// <summary>替换当前字符画位图（旧位图必须释放，否则长视频会内存泄漏）。</summary>
        private void ReplaceArt(Bitmap art)
        {
            Bitmap? old = _art;                                           // 旧位图
            _art = art;                                                  // 换新
            _canvas.SetArt(art);                                         // 画布指向新图
            old?.Dispose();                                              // 释放旧图
        }

        /// <summary>刷新状态栏右侧的尺寸信息。</summary>
        private void UpdateStatus()
        {
            int cols = _colBar.Value;                                     // 列数
            int rows = 0;                                                 // 行数
            if (_videoMode && _player.Info.Ok)
            {
                rows = _engine.RowCount(_player.Info.Width, _player.Info.Height, cols); // 视频模式
            }
            else if (_imageRgb != null)
            {
                rows = _engine.RowCount(_imageW, _imageH, cols);           // 图片模式
            }
            // 右侧：列×行 · 字符格 · 输出像素 · 署名（SPEC 第 5 节）。
            _statusRight.Text = rows > 0
                ? $"{cols}×{rows} · 字符 4×8 px · 输出 {cols * XuMouAsciiEngine.CellW}×{rows * XuMouAsciiEngine.CellH} px · 徐某"
                : "无图像 · 字符 4×8 px · 徐某";
        }

        /// <summary>设置状态栏左侧提示。</summary>
        private void SetStatus(string text)
        {
            _statusLeft.Text = text;                                      // 更新文字
        }

        /// <summary>显示/隐藏右侧控制面板。</summary>
        private void ToggleSidePanel()
        {
            _sidePanel.Visible = !_sidePanel.Visible;                     // 切换可见性
        }

        /// <summary>保存当前字符画为 PNG/JPEG。</summary>
        private void SavePng()
        {
            if (_art == null)
            {
                MessageBox.Show(this, "当前还没有字符画可保存。", "提示");
                return;                                                  // 空状态
            }
            using var dlg = new SaveFileDialog
            {
                Title = "保存当前字符画",
                Filter = "PNG 图片 (*.png)|*.png|JPEG 图片 (*.jpg)|*.jpg",
                FileName = "ascii_徐某.png",                               // 默认文件名
                DefaultExt = "png",
                AddExtension = true,
            };
            if (dlg.ShowDialog(this) != DialogResult.OK) return;          // 用户取消
            // 选了 JPEG 但没写扩展名时补上 .jpg（AddExtension 只会补默认的 .png）。
            string path = dlg.FileName;
            if (dlg.FilterIndex == 2 && !path.EndsWith(".jpg", StringComparison.OrdinalIgnoreCase))
            {
                path = Path.ChangeExtension(path, ".jpg");
            }
            if (XuMouAsciiEngine.SaveBitmap(_art, path))
            {
                SetStatus("已保存字符画：" + path);
            }
            else
            {
                MessageBox.Show(this, "保存失败，请检查路径与磁盘空间。", "保存失败",
                                MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }

        /// <summary>把当前画面导出为 TXT 字符画。</summary>
        private void ExportTxt()
        {
            // 优先用视频模式的网格（与屏幕像素完全一致），其次用图片原图重新算。
            string text;
            if (_videoMode && _lastGrid != null)
            {
                // 必须用生成该网格时记录的列/行，否则列数滑块被拖动过就会对不上。
                text = _engine.TextArtGrid(_lastGrid, _gridCols, _gridRows);
            }
            else if (_imageRgb != null)
            {
                text = _engine.TextArt(_imageRgb, _imageW, _imageH, _colBar.Value);
            }
            else
            {
                MessageBox.Show(this, "当前还没有画面可导出。", "提示");
                return;                                                  // 空状态
            }
            if (text.Length == 0)
            {
                MessageBox.Show(this, "文本字符画为空，导出失败。", "导出失败");
                return;                                                  // 失败
            }
            using var dlg = new SaveFileDialog
            {
                Title = "导出当前画面 TXT",
                Filter = "文本文件 (*.txt)|*.txt",
                FileName = "ascii_徐某.txt",                                // 默认文件名
                DefaultExt = "txt",
                AddExtension = true,
            };
            if (dlg.ShowDialog(this) != DialogResult.OK) return;           // 用户取消
            if (ImageLoader.SaveText(dlg.FileName, text))
            {
                SetStatus("已导出 TXT：" + dlg.FileName);
            }
            else
            {
                MessageBox.Show(this, "写入 TXT 失败，请检查路径与权限。", "导出失败");
            }
        }

        /// <summary>打开导出对话框并在后台线程跑导出流水线。</summary>
        private async void ExportVideo()
        {
            if (!_videoMode || _player.Path.Length == 0)
            {
                MessageBox.Show(this, "请先打开一个视频再导出。", "提示");
                return;                                                  // 没有源视频
            }
            if (FfmpegTools.FindFfmpeg().Length == 0)
            {
                MessageBox.Show(this, "未找到 ffmpeg，无法导出。\r\n请把 ffmpeg.exe 放到程序目录 ffmpeg\\ 下。",
                                "缺少 ffmpeg", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;                                                  // 没有 ffmpeg
            }
            // 弹出参数对话框（默认填充当前界面的列数/帧率/填充开关）。
            using var dlg = new ExportDialog(_player.Path, _colBar.Value, _fpsBar.Value,
                                             _fillBox.Checked, _player.Info.HasAudio);
            if (dlg.ShowDialog(this) != DialogResult.OK) return;           // 用户取消
            ExportConfig cfg = dlg.Config;
            // 导出期间暂停播放，避免两个 ffmpeg 抢 CPU 与文件句柄。
            double resumeAt = _resumeSeconds;
            if (_playing)
            {
                resumeAt = _player.Pause();
                _playing = false;
                _playBtn.Text = "播放 / 暂停（空格）";
            }
            SetStatus("正在导出字符视频…");
            // 进度对话框（无控制框，只能点“取消”）。
            using var progress = new ExportProgressDialog();
            progress.Show(this);
            try
            {
                // 导出是 CPU/IO 密集的长任务，放线程池执行，UI 线程继续响应取消。
                ExportResult result = await Task.Run(() =>
                    VideoExporter.Export(cfg, progress.Report, progress.Token));
                progress.Close();                                        // 关闭进度框
                // 提示完成信息：实际文件名可能带 _1（同名不覆盖）。
                string name = Path.GetFileName(result.TargetPath);
                string extra = name != Path.GetFileName(cfg.OutputPath) ? "\r\n（检测到同名文件，已自动另存为新文件）" : "";
                double mb = new FileInfo(result.TargetPath).Length / 1048576.0;
                SetStatus("导出完成：" + result.TargetPath);
                MessageBox.Show(this,
                    $"导出完成：\r\n{result.TargetPath}\r\n\r\n" +
                    $"编码器：{result.Encoder}（GPU 不可用时自动回退 CPU）\r\n" +
                    $"帧数：{result.Frames} · 大小：{mb:0.00} MB{extra}",
                    "导出完成", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
            catch (ExportCancelledException)
            {
                progress.Close();                                        // 关闭进度框
                SetStatus("导出已取消（临时文件已删除）");
            }
            catch (Exception ex)
            {
                progress.Close();                                        // 关闭进度框
                SetStatus("导出失败：" + ex.Message);
                MessageBox.Show(this, "导出失败：\r\n" + ex.Message, "导出失败",
                                MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
            finally
            {
                // 恢复之前的位置供用户继续看。
                _resumeSeconds = resumeAt;
            }
        }

        /// <summary>拖拽进入：只接受文件。</summary>
        private void OnDragEnter(object? sender, DragEventArgs e)
        {
            // 有文件拖入才显示“可放置”光标。
            e.Effect = e.Data?.GetDataPresent(DataFormats.FileDrop) == true
                ? DragDropEffects.Copy : DragDropEffects.None;
        }

        /// <summary>拖拽放下：打开第一个文件。</summary>
        private void OnDragDrop(object? sender, DragEventArgs e)
        {
            if (e.Data?.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                OpenFile(files[0]);                                      // 打开第一个文件
            }
        }

        /// <summary>快捷键：空格播放/暂停（Ctrl+O/S/E/T/Q 由菜单快捷键处理）。</summary>
        protected override void OnKeyDown(KeyEventArgs e)
        {
            base.OnKeyDown(e);
            if (e.KeyCode == Keys.Space)
            {
                TogglePlay();                                            // 空格 = 播放/暂停
                e.Handled = true;                                        // 阻止控件默认处理
            }
        }

        /// <summary>窗体关闭：停掉 ffmpeg 子进程并释放位图。</summary>
        private void Cleanup()
        {
            try
            {
                _tick.Stop();                                            // 停轮询
                _debounce.Stop();                                        // 停防抖
                _player.Dispose();                                       // 停播放并杀子进程
                _canvas.SetArt(null);                                    // 画布先脱钩
                _art?.Dispose();                                         // 释放位图
                _art = null;
            }
            catch (Exception)
            {
                // 退出清理异常不应阻止窗口关闭。
            }
        }
    }
}
