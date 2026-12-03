// 徐某实时播放引擎（C# 版）。
// 职责：用随包 ffmpeg 解码视频为 cols×rows 的 RGB24 原始帧，用 ffplay 播放原声；
// 后台线程只保留“最新一帧”，主线程渲染慢时自动丢帧，不阻塞界面。
// 为什么不用 GUI 自带播放器：WinForms 没有内置解码器，MediaPlayer 又依赖系统编解码包；
// 统一走 ffmpeg 才能保证任何机器行为一致，也天然复用了随包分发的二进制。
// 用到的知识：子进程管道 + 固定长度读（rawvideo 帧是紧密的，读满 rows*cols*3 就正好一帧）、
// -re 按真实速度读输入（否则 ffmpeg 会瞬间读完整个视频）、
// -ss 在 -i 之前是快速定位（关键帧级），对“暂停后继续播放”已经足够。

using System;
using System.Diagnostics;
using System.Threading;

namespace XuMouAscii.Media
{
    /// <summary>播放引擎：打开/播放/暂停/停止/音量，一帧一帧把 RGB 网格交给界面。</summary>
    public sealed class PlaybackEngine : IDisposable
    {
        // 当前视频路径（空串 = 没有打开视频）。
        public string Path { get; private set; } = string.Empty;
        // 媒体信息（分辨率、时长、有无音轨）。
        public MediaInfo Info { get; private set; } = new MediaInfo();
        // 当前列数（改变后下一次 start 生效）。
        public int Columns { get; private set; } = 300;
        // 当前帧率（字符画刷新帧率，1~60）。
        public int Fps { get; private set; } = 24;
        // 当前音量 0~100（ffplay 命令行音量，改后下一次 start 生效）。
        public int Volume { get; private set; } = 50;
        // 是否正在播放（解码线程结束时置 false）。
        public bool Playing { get; private set; }

        // ffmpeg 解码进程。
        private Process? _decoder;
        // ffplay 音频进程。
        private Process? _audio;
        // 帧读取线程。
        private Thread? _thread;
        // 停止标志：置位后读线程会在下一帧检查时退出。
        private readonly ManualResetEventSlim _stop = new ManualResetEventSlim(false);
        // 保护“最新一帧”与序号。
        private readonly object _lock = new object();
        // 最新一帧的 RGB 网格（null 表示还没有帧）。
        private byte[]? _latest;
        // 帧序号：界面发现序号没变就不重绘，避免空转。
        private long _seq;
        // 已解码帧数（用 64 位，长视频不会溢出）。
        private long _frames;
        // 起始偏移秒数（暂停续播用）。
        private double _startOffset;

        /// <summary>按当前列数与源分辨率计算字符行数；无视频时返回 0。</summary>
        public int Rows => Info.Ok ? Engine.XuMouAsciiEngine.Shared.RowCount(Info.Width, Info.Height, Columns) : 0;

        /// <summary>一帧网格的字节数 = 列 × 行 × 3；行数为 0 时返回 0。</summary>
        public int FrameBytes => Rows > 0 ? Columns * Rows * 3 : 0;

        /// <summary>打开视频并读取媒体信息（不自动播放）。</summary>
        public MediaInfo Open(string path, int columns, int fps, int volume)
        {
            Close();                                                   // 先清理上一份资源
            Path = path;                                               // 记录路径
            Columns = Engine.XuMouAsciiEngine.ClampColumns(columns);    // 钳制列数
            Fps = fps < 1 ? 1 : (fps > 60 ? 60 : fps);                 // 钳制帧率
            Volume = volume < 0 ? 0 : (volume > 100 ? 100 : volume);   // 钳制音量
            Info = MediaProbe.Probe(path);                             // 探测媒体信息
            return Info;                                               // 返回给调用方展示
        }

        /// <summary>应用新的列数/帧率/音量；正在播放时由界面负责先暂停再调用。</summary>
        public void Configure(int columns, int fps, int volume)
        {
            Columns = Engine.XuMouAsciiEngine.ClampColumns(columns);    // 列数
            Fps = fps < 1 ? 1 : (fps > 60 ? 60 : fps);                 // 帧率
            Volume = volume < 0 ? 0 : (volume > 100 ? 100 : volume);   // 音量
        }

        /// <summary>从 offset 秒开始播放；返回 false 表示条件不足（无视频/无 ffmpeg/行数为 0）。</summary>
        public bool Start(double offset = 0.0)
        {
            // 没有视频或没有合法分辨率就不能播。
            if (Path.Length == 0 || !Info.Ok) return false;
            Stop();                                                    // 先停掉旧进程
            lock (_lock)
            {
                _latest = null;                                        // 清空残留帧
                _seq = 0;                                              // 序号归零
            }
            _frames = 0;                                               // 帧计数归零
            _startOffset = offset < 0 ? 0 : offset;                    // 钳制偏移
            _stop.Reset();                                             // 清除停止标志
            // 定位 ffmpeg；找不到就返回失败，界面提示手动指定。
            string ffmpeg = FfmpegTools.FindFfmpeg();
            if (ffmpeg.Length == 0) return false;
            int rows = Rows;                                           // 当前行数
            if (rows <= 0) return false;                               // 行数非法不能播
            // 解码参数：把源视频缩到 cols×rows、按 fps 重采样，输出 RGB24 原始帧到 stdout。
            var args = MediaProbe.Combine(MediaProbe.BaseFlags, new[]
            {
                "-v", "error",                                        // 只要错误日志
                "-nostats",                                           // 不要进度统计（省 IO）
                "-ss", _startOffset.ToString("0.000", System.Globalization.CultureInfo.InvariantCulture), // 快速定位
                "-re",                                                // 按真实速度读，模拟实时播放
                "-i", System.IO.Path.GetFullPath(Path),                // 输入视频
                "-map", "0:v:0",                                      // 只要第一条视频流
                "-an",                                                // 丢弃音频（声音交给 ffplay）
                "-vf", $"scale={Columns}:{rows}:flags=bilinear,fps={Fps}", // 缩放到字符网格并重采样帧率
                "-f", "rawvideo",                                     // 原始帧输出，无需解码封装
                "-pix_fmt", "rgb24",                                  // 每像素 3 字节，直接可用
                "pipe:1",                                             // 写标准输出
            });
            try
            {
                // 启动解码进程（创建参数统一由 FfmpegTools 提供，含隐藏窗口）。
                _decoder = Process.Start(FfmpegTools.CreateStartInfo(ffmpeg, args));
            }
            catch (Exception)
            {
                _decoder = null;                                       // 启动失败
                return false;                                          // 由界面提示
            }
            // 有音轨时同时启动 ffplay 只播声音（-nodisp 不建窗口，-autoexit 播完自退）。
            if (Info.HasAudio)
            {
                string ffplay = FfmpegTools.FindFfplay(ffmpeg);
                if (ffplay.Length > 0)
                {
                    // 音量用 ffplay 的 -volume（0~100，与原版滑块范围一致）。
                    var aargs = new[]
                    {
                        "-nodisp",                                     // 不显示视频窗口
                        "-autoexit",                                   // 播完自动退出
                        "-loglevel", "error",                           // 只报错
                        "-ss", _startOffset.ToString("0.000", System.Globalization.CultureInfo.InvariantCulture),
                        "-volume", Volume.ToString(System.Globalization.CultureInfo.InvariantCulture),
                        System.IO.Path.GetFullPath(Path),                // 输入视频
                    };
                    try
                    {
                        _audio = Process.Start(FfmpegTools.CreateStartInfo(ffplay, aargs));
                    }
                    catch (Exception)
                    {
                        _audio = null;                                 // 声音起不来不影响画面
                    }
                }
            }
            // 后台线程持续读帧；IsBackground=true 保证退出程序时线程不会挂住进程。
            _thread = new Thread(ReadLoop) { IsBackground = true, Name = "xu-frame-reader" };
            Playing = true;                                            // 标记播放中
            _thread.Start();                                           // 启动读线程
            return true;                                               // 启动成功
        }

        /// <summary>读线程主体：把 stdout 读成固定长度的 RGB 帧，只保留最新一帧。</summary>
        private void ReadLoop()
        {
            // 本地快照，避免中途被 Stop 改字段。
            Process? proc = _decoder;
            int frameBytes = FrameBytes;                               // 每帧字节数
            if (proc == null || frameBytes <= 0)
            {
                Playing = false;                                       // 条件不足，退出
                return;
            }
            var buf = new byte[frameBytes];                             // 复用缓冲，避免每帧分配
            try
            {
                var stream = proc.StandardOutput.BaseStream;            // 原始字节流（不能用 TextReader）
                while (!_stop.IsSet)
                {
                    // 读满一帧；管道读可能分多次返回，必须循环凑满。
                    if (!ReadExact(stream, buf, frameBytes)) break;
                    // 拷一份给界面，缓冲下一帧会被覆盖。
                    var frame = new byte[frameBytes];
                    Buffer.BlockCopy(buf, 0, frame, 0, frameBytes);
                    lock (_lock)
                    {
                        _latest = frame;                                // 只保留最新一帧
                        _seq++;                                         // 序号自增，界面据此判断有新帧
                        _frames++;                                      // 帧计数（用于算播放位置）
                    }
                }
            }
            catch (Exception)
            {
                // 进程被杀/管道关闭都会抛 IO 异常，属于正常停止流程，吞掉即可。
            }
            finally
            {
                Playing = false;                                        // 线程退出即视为停止播放
            }
        }

        /// <summary>从流里精确读取 count 字节；遇到 EOF 返回 false。</summary>
        private static bool ReadExact(System.IO.Stream stream, byte[] buf, int count)
        {
            int off = 0;                                                // 已读字节数
            while (off < count)
            {
                // 一次 Read 可能只给一部分数据。
                int n = stream.Read(buf, off, count - off);
                if (n <= 0) return false;                               // EOF：视频结束
                off += n;                                               // 累加
            }
            return true;                                                // 读满一帧
        }

        /// <summary>取最新一帧与序号；界面发现序号没变就不重绘。</summary>
        public (byte[]? Frame, long Seq) Latest()
        {
            lock (_lock)
            {
                // 返回副本引用即可：_latest 每次都是新对象，界面渲染期间不会被改写。
                return (_latest, _seq);
            }
        }

        /// <summary>当前播放位置（秒）= 起始偏移 + 已解码帧数/帧率。</summary>
        public double Position => _startOffset + _frames / (double)(Fps <= 0 ? 1 : Fps);

        /// <summary>暂停：返回当前位置（供“继续播放”使用）。</summary>
        public double Pause()
        {
            double pos = Position;                                     // 先记录位置
            Stop();                                                    // 再杀进程
            return pos;                                                // 返回位置
        }

        /// <summary>停止播放并回收两个子进程（幂等，可重复调用）。</summary>
        public void Stop()
        {
            _stop.Set();                                               // 通知读线程退出
            FfmpegTools.Kill(_decoder);                                // 杀解码进程
            FfmpegTools.Kill(_audio);                                  // 杀音频进程
            _decoder = null;                                           // 清引用
            _audio = null;                                             // 清引用
            _thread = null;                                            // 线程会自行结束，不 Join 以免卡界面
            Playing = false;                                           // 状态复位
        }

        /// <summary>关闭视频：停止播放并清空状态（供打开新文件用）。</summary>
        public void Close()
        {
            Stop();                                                    // 停止
            Path = string.Empty;                                       // 清路径
            Info = new MediaInfo();                                    // 清媒体信息
            lock (_lock)
            {
                _latest = null;                                        // 清帧
                _seq = 0;                                              // 清序号
            }
            _frames = 0;                                               // 清帧计数
            _startOffset = 0;                                          // 清偏移
        }

        /// <summary>释放资源（窗体关闭时调用）。</summary>
        public void Dispose()
        {
            Close();                                                   // 关闭即释放
            _stop.Dispose();                                            // 释放同步原语
        }
    }
}
