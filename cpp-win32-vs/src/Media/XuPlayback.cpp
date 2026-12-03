/* ============================================================================
 * XuPlayback.cpp —— 徐某 Win32 版播放引擎实现
 *
 * 与 python 参考实现 xu_ffmpeg.PlaybackEngine 完全对应：
 *   * 解码参数：-ss 偏移 + -re（按原始速度读）+ scale=fps 抽帧 + rawvideo rgb24 管道；
 *   * 音频：ffplay -nodisp -autoexit -volume N，只出声不显示窗口；
 *   * 读取线程只保留“最新一帧”，界面渲染跟不上时自动丢帧，绝不让延迟累积。
 * ==========================================================================*/
#include "XuPlayback.h"
#include "XuUtil.h"

// Win32：线程、临界区。
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <algorithm>    // std::clamp

namespace xu
{
    // 构造：创建临界区。
    XuPlayback::XuPlayback()
    {
        // 用堆上的 CRITICAL_SECTION，头文件里就不用包含 windows.h。
        CRITICAL_SECTION* cs = new CRITICAL_SECTION();
        // 初始化临界区（比 mutex 快，足够保护一个小缓冲）。
        InitializeCriticalSection(cs);
        // 保存指针。
        lock_ = cs;
    }

    // 析构：先停播，再释放临界区。
    XuPlayback::~XuPlayback()
    {
        // 停止播放并回收子进程/线程。
        close();
        // 临界区用完了可以删。
        if (lock_)
        {
            // 删除临界区。
            DeleteCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
            // 释放内存。
            delete static_cast<CRITICAL_SECTION*>(lock_);
            // 置空。
            lock_ = nullptr;
        }
    }

    // 打开媒体：读信息、算行数，不自动播放。
    MediaInfo XuPlayback::open(const std::wstring& path, int columns, int fps, int volume)
    {
        // 先关掉上一个媒体（含子进程与线程）。
        close();
        // 记录路径。
        path_ = path;
        // 列数限制在 10~800。
        columns_ = std::clamp(columns, kMinColumns, kMaxColumns);
        // 帧率限制在 1~60。
        fps_ = std::clamp(fps, 1, 60);
        // 音量限制在 0~100。
        volume_ = std::clamp(volume, 0, 100);
        // 探测媒体信息（ffprobe 优先，ffmpeg -i 兜底）。
        info_ = xuProbeMedia(path);
        // 按源分辨率算字符行数（画面比例不变）。
        rows_ = xuRowCount(info_.width, info_.height, columns_, kCellW, kCellH);
        // 返回信息给界面。
        return info_;
    }

    // 开始播放。
    bool XuPlayback::start(double offset)
    {
        // 没有路径或没有视频流就不用播。
        if (path_.empty() || info_.width <= 0) return false;
        // 先停掉上一轮（保证只有一套子进程）。
        stop();
        // 清空上一轮残留的帧与序号。
        {
            // 进入临界区保护共享帧。
            EnterCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
            // 清空帧缓冲。
            latest_.clear();
            // 序号归零。
            seq_ = 0;
            // 离开临界区。
            LeaveCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
        }
        // 帧计数归零。
        frames_.store(0);
        // 记录起始位置（负数没有意义）。
        startOffset_ = offset > 0.0 ? offset : 0.0;
        // 清停止标志。
        stopFlag_.store(false);
        // 清播完标志。
        finished_.store(false);
        // 找 ffmpeg。
        const std::wstring ffmpeg = xuFindFfmpeg();
        // 找不到就没法解码。
        if (ffmpeg.empty()) return false;
        // 行数必须为正。
        if (rows_ <= 0) return false;
        // 组装解码命令行。
        std::wstring cmd = xuQuoteArg(ffmpeg) + L" -hide_banner -nostdin -v error";
        // 循环播放用 -stream_loop -1，播到结尾自动从头再来（避免界面反复重启进程）。
        if (loop_) cmd += L" -stream_loop -1";
        // 快速定位：-ss 放在 -i 之前是“按关键帧跳”，对暂停续播足够精确且几乎瞬间完成。
        cmd += L" -ss " + xuFormatDouble(startOffset_, 3);
        // -re 让 ffmpeg 按原始速度读，否则会瞬间读完整个视频。
        cmd += L" -re -i " + xuQuoteArg(path_);
        // 只要视频流，声音由 ffplay 单独播。
        cmd += L" -map 0:v:0 -an";
        // 缩放 + 抽帧：bilinear 足够（预览要快），fps 固定为界面设定值。
        cmd += L" -vf scale=" + std::to_wstring(columns_) + L":" + std::to_wstring(rows_)
            + L":flags=bilinear,fps=" + std::to_wstring(fps_);
        // 原始 RGB 帧输出到管道。
        cmd += L" -f rawvideo -pix_fmt rgb24 pipe:1";
        // 启动解码进程：可读 stdout，stderr 丢弃（errLog 为空即 NUL）。
        if (!decoder_.start(cmd, false, true, std::wstring())) return false;
        // 标记为播放中。
        playing_.store(true);
        // 起读取线程（用 _beginthreadex 的 Win32 等价物 CreateThread）。
        thread_ = CreateThread(nullptr, 0, &XuPlayback::readerThunk, this, 0, nullptr);
        // 线程创建失败：收掉解码进程。
        if (!thread_)
        {
            // 标记未播放。
            playing_.store(false);
            // 杀掉 ffmpeg。
            decoder_.kill();
            // 失败。
            return false;
        }
        // 有音轨且有 ffplay 才播声音。
        if (info_.hasAudio) startAudio();
        // 成功。
        return true;
    }

    // 读取线程入口（静态 thunk，把 this 传进去）。
    unsigned long __stdcall XuPlayback::readerThunk(void* self)
    {
        // 转回对象指针并进入主体。
        static_cast<XuPlayback*>(self)->readerLoop();
        // 线程正常结束。
        return 0;
    }

    // 读取线程主体：阻塞读原始帧，只保留最新一帧。
    void XuPlayback::readerLoop()
    {
        // 一帧网格的字节数。
        const size_t frameBytes = size_t(columns_) * size_t(rows_) * 3;
        // 复用的读取缓冲，避免每帧分配内存。
        std::vector<unsigned char> buf(frameBytes);
        // 循环读直到被要求停止或解码结束。
        while (!stopFlag_.load())
        {
            // 读满一帧；不足说明解码结束（或进程被杀）。
            size_t got = 0;
            // readExact 内部阻塞，直到凑满一帧或 EOF。
            if (!decoder_.readExact(buf.data(), frameBytes, got))
            {
                // 读不完整说明这轮播放结束。
                break;
            }
            // 进入临界区写共享帧。
            EnterCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
            // 直接覆盖成最新帧（旧帧被丢弃，界面永远只画最新的）。
            latest_.assign(buf.begin(), buf.end());
            // 序号 +1，界面据此判断要不要重绘。
            ++seq_;
            // 离开临界区。
            LeaveCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
            // 帧计数 +1（用于计算播放位置）。
            frames_.fetch_add(1);
        }
        // 线程结束：如果不是被主动停止，就说明播到结尾了。
        if (!stopFlag_.load()) finished_.store(true);
        // 标记不再播放。
        playing_.store(false);
    }

    // 启动音频进程。
    void XuPlayback::startAudio()
    {
        // 先确保没有残留音频进程。
        stopAudio();
        // 静音时干脆不启动进程，省资源。
        if (volume_ <= 0) return;
        // 通过 ffmpeg 定位同目录的 ffplay，保证版本匹配。
        const std::wstring ffplay = xuFindFfplay(xuFindFfmpeg());
        // 没找到 ffplay 就静音播放（不影响画面）。
        if (ffplay.empty()) return;
        // 组装 ffplay 命令行。
        std::wstring cmd = xuQuoteArg(ffplay) + L" -nodisp -autoexit -loglevel error";
        // 循环播放时音频也循环。
        if (loop_) cmd += L" -loop 0";
        // 从当前播放位置开始（保证音画对齐）。
        cmd += L" -ss " + xuFormatDouble(position(), 3);
        // 音量参数：ffplay 的 -volume 是线性 0~100。
        cmd += L" -volume " + std::to_wstring(volume_);
        // 输入文件。
        cmd += L" " + xuQuoteArg(path_);
        // 启动：不需要任何管道，stderr 丢弃。
        audio_.start(cmd, false, false, std::wstring());
    }

    // 停止音频进程。
    void XuPlayback::stopAudio()
    {
        // 强杀 ffplay（它不会自己响应关闭）。
        audio_.kill();
    }

    // 暂停：记录位置后停止。
    double XuPlayback::pause()
    {
        // 先取当前位置（停止后就取不到了）。
        const double pos = position();
        // 停止所有子进程。
        stop();
        // 暂停后位置保留在 pos，供下次 start 续播。
        startOffset_ = pos;
        // 返回位置。
        return pos;
    }

    // 停止播放。
    void XuPlayback::stop()
    {
        // 置停止标志，让读取线程尽快退出。
        stopFlag_.store(true);
        // 杀掉解码进程（管道随之关闭，读取线程的 ReadFile 会立即返回）。
        decoder_.kill();
        // 杀掉音频进程。
        stopAudio();
        // 等读取线程退出并回收句柄。
        if (thread_)
        {
            // 最多等 2 秒，避免界面卡死。
            WaitForSingleObject(static_cast<HANDLE>(thread_), 2000);
            // 关闭线程句柄。
            CloseHandle(static_cast<HANDLE>(thread_));
            // 置空。
            thread_ = nullptr;
        }
        // 标记未播放。
        playing_.store(false);
    }

    // 关闭媒体。
    void XuPlayback::close()
    {
        // 停播。
        stop();
        // 清空路径与信息。
        path_.clear();
        // 清空媒体信息（结构体直接重新赋值）。
        info_ = MediaInfo();
        // 行数归零。
        rows_ = 0;
        // 起始位置归零。
        startOffset_ = 0.0;
        // 帧计数归零。
        frames_.store(0);
        // 清帧缓冲。
        {
            // 进入临界区。
            EnterCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
            // 清空。
            latest_.clear();
            // 序号归零。
            seq_ = 0;
            // 离开临界区。
            LeaveCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
        }
    }

    // 取最新帧。
    bool XuPlayback::fetchLatest(std::vector<unsigned char>& grid, int& columns, int& rows,
                                 unsigned long long& seq)
    {
        // 进入临界区读共享数据。
        EnterCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
        // 记录当前序号，用于判断有没有新帧。
        const unsigned long long cur = seq_;
        // 有新帧且缓冲不为空才拷贝。
        const bool has = (cur != 0 && !latest_.empty());
        // 拷贝出来（临界区内不要做渲染，尽量减少持锁时间）。
        if (has) grid = latest_;
        // 离开临界区。
        LeaveCriticalSection(static_cast<CRITICAL_SECTION*>(lock_));
        // 输出列数/行数。
        columns = columns_;
        // 行数。
        rows = rows_;
        // 输出序号。
        seq = cur;
        // 返回是否有数据。
        return has;
    }

    // 设置音量。
    void XuPlayback::setVolume(int volume)
    {
        // 记录新音量（限制 0~100）。
        volume_ = std::clamp(volume, 0, 100);
        // 播放中需要“立刻生效”：ffplay 的音量不能在运行时改，只能按当前位置重启。
        if (playing_.load() && info_.hasAudio) startAudio();
    }

    // 设置列数。
    void XuPlayback::setColumns(int columns)
    {
        // 限制范围后记录。
        columns_ = std::clamp(columns, kMinColumns, kMaxColumns);
        // 行数跟着重算，保证下次 start 时参数一致。
        rows_ = xuRowCount(info_.width, info_.height, columns_, kCellW, kCellH);
    }

    // 设置帧率。
    void XuPlayback::setFps(int fps)
    {
        // 限制范围后记录。
        fps_ = std::clamp(fps, 1, 60);
    }

    // 设置循环。
    void XuPlayback::setLoop(bool loop)
    {
        // 记录标志。
        loop_ = loop;
    }

    // 当前状态。
    PlayState XuPlayback::state() const
    {
        // 正在播放。
        if (playing_.load()) return PlayState::Playing;
        // 播完了。
        if (finished_.load()) return PlayState::Finished;
        // 位置非 0 视为暂停中。
        if (startOffset_ > 0.0) return PlayState::Paused;
        // 其余为待机。
        return PlayState::Idle;
    }

    // 当前位置（秒）：起始偏移 + 已解码帧数/帧率。
    double XuPlayback::position() const
    {
        // 帧率非法就按 24 算，避免除零。
        const int f = fps_ > 0 ? fps_ : 24;
        // 计算结果。
        return startOffset_ + double(frames_.load()) / double(f);
    }
} // namespace xu