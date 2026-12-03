/* ============================================================================
 * XuPlayback.h —— 徐某 Win32 版播放引擎（ffmpeg 解码视频帧 + ffplay 播放原声）
 *
 * 为什么不用系统自带的播放器控件：Windows 的 Media Foundation 对 mkv/flv/webm 支持
 * 参差不齐，而随程序分发的 ffmpeg 什么格式都能解。统一走 ffmpeg 还能让“预览”和
 * “导出”共用同一套缩放参数，画面比例不会两边不一致。
 *
 * 线程模型：
 *   * 界面线程：定时器每 30ms 取一次“最新网格帧”，渲染并重绘画布（追不上就自动丢帧）；
 *   * 读取线程：阻塞读 ffmpeg 的原始帧管道，只保留最新一帧，永远不排队、不缓存整段视频。
 * ==========================================================================*/
#ifndef XU_PLAYBACK_H
#define XU_PLAYBACK_H

#include "../Engine/XuAsciiEngine.h"
#include "XuFfmpeg.h"

#include <atomic>
#include <string>
#include <vector>

namespace xu
{
    // 播放状态机（供界面按钮显示文字使用）。
    enum class PlayState { Idle, Playing, Paused, Finished };

    class XuPlayback
    {
    public:
        // 构造：初始化临界区与所有状态。
        XuPlayback();
        // 析构：停止播放并回收子进程/线程。
        ~XuPlayback();

        // 禁止拷贝（持有线程与进程句柄）。
        XuPlayback(const XuPlayback&) = delete;
        // 禁止赋值。
        XuPlayback& operator=(const XuPlayback&) = delete;

        /* 打开媒体（不自动播放）：读取信息并按列数/帧率准备参数。
     * 返回媒体信息，width<=0 表示打开失败（error 里有原因）。 */
        MediaInfo open(const std::wstring& path, int columns, int fps, int volume);

        // 从 offset 秒开始播放；成功返回 true。
        bool start(double offset = 0.0);

        // 暂停并返回当前位置（秒），便于下次续播。
        double pause();

        // 停止并把位置归零。
        void stop();

        // 关闭当前媒体（等同 stop + 清空信息）。
        void close();

        // 取最新网格帧；有新帧时返回 true 并填充 grid（列×行×3）。
        bool fetchLatest(std::vector<unsigned char>& grid, int& columns, int& rows,
                         unsigned long long& seq);

        // 设置音量（0~100）；播放中会实时重启音频进程生效。
        void setVolume(int volume);
        // 设置列数（下一次 start 生效）。
        void setColumns(int columns);
        // 设置帧率（下一次 start 生效）。
        void setFps(int fps);
        // 设置是否循环播放（下一次 start 生效）。
        void setLoop(bool loop);

        // 当前媒体信息。
        const MediaInfo& info() const { return info_; }
        // 当前媒体路径。
        const std::wstring& path() const { return path_; }
        // 是否正在播放。
        bool playing() const { return playing_.load(); }
        // 是否已经播完（用于循环判断）。
        bool finished() const { return finished_.load(); }
        // 当前状态机状态。
        PlayState state() const;
        // 当前播放位置（秒）。
        double position() const;
        // 当前字符行数（按列数与源分辨率换算）。
        int rows() const { return rows_; }
        // 当前列数。
        int columns() const { return columns_; }
        // 当前帧率。
        int fps() const { return fps_; }
        // 当前音量。
        int volume() const { return volume_; }

    private:
        // 读取线程入口（静态 thunk）。
        static unsigned long __stdcall readerThunk(void* self);
        // 读取线程主体：不断读原始帧，只保留最新一帧。
        void readerLoop();
        // 启动音频进程（ffplay），按当前音量与位置播放原声。
        void startAudio();
        // 停止音频进程。
        void stopAudio();

        std::wstring path_; // 当前媒体路径
        MediaInfo info_; // 媒体信息
        int columns_ = 300; // 字符列数
        int fps_ = 24; // 播放帧率
        int volume_ = 50; // 音量 0~100
        bool loop_ = false; // 是否循环
        int rows_ = 0; // 字符行数（由源尺寸与列数换算）
        XuProcess decoder_; // 解码子进程
        XuProcess audio_; // 音频子进程（ffplay）
        void* thread_ = nullptr; // 读取线程句柄
        std::atomic<bool> stopFlag_{false}; // 停止标志（读取线程轮询）
        std::atomic<bool> playing_{false}; // 是否正在播放
        std::atomic<bool> finished_{false}; // 是否已经播到结尾
        std::atomic<long long> frames_{0}; // 已解码帧数
        double startOffset_ = 0.0; // 起始偏移（暂停续播用）
        std::vector<unsigned char> latest_; // 最新网格帧
        unsigned long long seq_ = 0; // 帧序号（界面据此判断有没有新帧）
        void* lock_ = nullptr; // CRITICAL_SECTION 指针（避免头文件带 windows.h）
    };
} // namespace xu

#endif // XU_PLAYBACK_H