/* ============================================================================
 * XuFfmpeg.h —— 徐某 Win32 版 ffmpeg 工具层（定位 / 探测 / 子进程管道）
 *
 * 设计要点（对应 SPEC 第 1 节第 11、12 条与第 3 节）：
 *   * 自动定位 ffmpeg：注册表记忆路径 → 环境变量 → 程序目录\ffmpeg → 程序目录 → PATH，
 *     没有 ffprobe 时用 `ffmpeg -i` 文本兜底解析媒体信息；
 *   * 所有子进程都用匿名管道 + CREATE_NO_WINDOW（不弹黑框）、stderr 重定向到日志文件
 *     （长视频导出几小时，stderr 接管道会塞满导致互相阻塞）；
 *   * 编码器“能否真的用”必须实测一帧，不能只查 -encoders 列表（见 xuProbeEncoder）。
 * ==========================================================================*/
#ifndef XU_FFMPEG_H
#define XU_FFMPEG_H

#include <string>
#include <vector>

namespace xu
{
    // 媒体基本信息；duration = 0 表示未知（例如流式输入），width = 0 表示没有可用视频流。
    struct MediaInfo
    {
        int width = 0; // 视频宽（已按旋转元数据交换过）
        int height = 0; // 视频高
        double duration = 0.0; // 时长（秒）
        bool hasAudio = false; // 是否含音轨
        std::string error; // 失败原因（成功时为空）
    };

    /* 子进程封装：支持“stdin 可写 + stdout 可读 + stderr 落盘”的 ffmpeg 管道用法。
 * 只用阻塞 IO（ReadFile/WriteFile），天然形成背压：
 * 编码器消费慢时写管道会阻塞，渲染线程自然降速，不会把内存撑爆。 */
    class XuProcess
    {
    public:
        // 构造：所有句柄初始化为无效值。
        XuProcess();
        // 析构：只负责关闭句柄；进程是否需要终止由调用方显式 Kill。
        ~XuProcess();

        /* 启动进程。
     * cmd       完整命令行（必须是 "exe" 开头带引号的已拼好字符串，可被 CreateProcessW 直接使用）
     * wantStdin 是否需要可写 stdin 管道（编码器要）
     * wantStdout 是否需要可读 stdout 管道（解码器要）
     * errLog    stderr 重定向到的日志文件路径（为空则丢弃）
     * 返回是否启动成功。 */
        bool start(const std::wstring& cmd, bool wantStdin, bool wantStdout,
                   const std::wstring& errLog);

        // 读满 n 字节；返回是否“正好读满”。EOF 或读失败时返回 false，got 给出已读字节数。
        bool readExact(void* buf, size_t n, size_t& got);

        // 写全部字节（阻塞形成背压）；返回是否全部写出（管道断开时返回 false）。
        bool writeAll(const void* buf, size_t n);

        // 关闭 stdin（编码器据此冲洗收尾）；返回是否成功。
        bool closeStdin();

        // 等待进程结束并返回退出码；失败返回 -1。
        int wait();

        // 进程是否还在运行。
        bool alive();

        // 强制终止（先 TerminateProcess 再等 2 秒回收，避免僵尸进程）。
        void kill();

    private:
        // 禁止拷贝：句柄独占，拷贝会造成重复关闭。
        XuProcess(const XuProcess&) = delete;
        // 同上。
        XuProcess& operator=(const XuProcess&) = delete;
        // 关闭并清空所有句柄。
        void closeAll();

        void* process_ = nullptr; // 进程句柄（用 void* 避免头文件里泄漏 windows.h）
        void* thread_ = nullptr; // 主线程句柄
        void* inWrite_ = nullptr; // 子进程 stdin 的写入端
        void* outRead_ = nullptr; // 子进程 stdout 的读取端
    };

    // 定位 ffmpeg，返回绝对路径；空串表示没找到（界面会引导用户手动指定）。
    std::wstring xuFindFfmpeg();

    // 定位 ffprobe：优先与 ffmpeg 同目录，保证版本匹配。
    std::wstring xuFindFfprobe(const std::wstring& ffmpegPath);

    // 定位 ffplay：只用于播放原视频声音。
    std::wstring xuFindFfplay(const std::wstring& ffmpegPath);

    // 用 `ffmpeg -version` 校验用户手动指定的 ffmpeg 是否可用，并写入注册表记忆。
    bool xuValidateAndRememberFfmpeg(const std::wstring& path);

    // 读取媒体信息：优先 ffprobe，失败再用 `ffmpeg -i` 文本兜底。
    MediaInfo xuProbeMedia(const std::wstring& path);

    /* 实测某个编码器是否真的可用：用 1 帧黑画面编码到 null 输出。
 * 为什么必须实测：显卡驱动/硬件不匹配时编码器虽然出现在 -encoders 列表里，初始化仍失败，
 * 只有实际跑一次才敢自动回退 CPU（原版就靠这一步）。 */
    bool xuProbeEncoder(const std::wstring& ffmpeg, const std::string& encoder, int width, int height);

    // 按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表（hevc 决定用 hevc_* 还是 h264_*）。
    std::vector<std::string> xuEncoderCandidates(const std::string& pref, bool hevc);

    // 把 0/1/2 三档质量翻译成 ffmpeg 参数（CPU 用 CRF，显卡编码器用码率）。
    std::vector<std::wstring> xuQualityArgs(const std::string& encoder, int quality);

    // 给命令行参数加双引号（路径里可能有空格或中文）。
    std::wstring xuQuoteArg(const std::wstring& arg);

    // 同步执行一条命令行并收集 stdout+stderr（自检生成测试视频、探测等工具场景）。
    int xuRunCommand(const std::wstring& cmd, std::string& out, unsigned long timeoutMs = 30000);

    // ffmpeg 通用参数：隐藏横幅 + 禁止从 stdin 读命令（避免后台等待按键卡死）。
    std::vector<std::wstring> xuFfmpegBaseFlags();
} // namespace xu

#endif // XU_FFMPEG_H