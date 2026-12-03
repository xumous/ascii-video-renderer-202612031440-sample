/* ============================================================================
 * XuExport.h —— 徐某 Win32 版“导出字符视频”核心（含长视频截断的强制修复）
 *
 * 这个模块是 SPEC 第 3 节的落地实现，必须同时满足：
 *   1. 音频 -af apad + -shortest：让“视频长度”决定输出长度，绝不被较短音轨截断；
 *   2. 逐帧计数（64 位），结束时 帧数 ≥ 期望×0.98 且解码器退出码为 0，否则报“导出中断”；
 *   3. 全程写临时文件，成功后原子改名；目标同名自动 _1/_2，绝不覆盖；
 *   4. 完成后用 ffprobe/ffmpeg 再读一次产物时长，与 帧数/fps 比对（容差 1.5%）；
 *   5. 阻塞写管道形成背压，BrokenPipe/异常立即终止两个子进程并清理临时文件；
 *   6. 逐帧流式处理，不缓存整段视频，长视频内存占用恒定。
 * ==========================================================================*/
#ifndef XU_EXPORT_H
#define XU_EXPORT_H

#include <atomic>
#include <functional>
#include <string>

namespace xu
{
    // 导出参数，字段与原版 AsciiExportConfig / python 版 ExportConfig 一一对应。
    struct ExportConfig
    {
        std::wstring inputPath; // 源视频
        std::wstring outputPath; // 目标文件（用户填的，实际可能被改名成 xxx_1.mp4）
        int columns = 300; // 字符列数 10~800
        int fps = 24; // 输出帧率 1~60
        std::string encoderPreference = "auto"; // auto / cpu / nvenc / qsv / amf
        bool hevc = false; // false=H.264，true=HEVC
        int quality = 1; // 质量 0 高 / 1 中 / 2 低
        bool fillBackground = true; // 背景颜色填充
        bool matroska = false; // false=MP4，true=MKV
        bool includeAudio = true; // 是否保留音频
    };

    // 导出结果。
    struct ExportResult
    {
        std::wstring outputPath; // 实际写出的路径（同名时会带 _1 等序号）
        std::string encoder; // 实际使用的编码器（如 libx264）
        long long frames = 0; // 实际写入帧数
    };

    // 进度回调：已写帧数、期望帧数、状态文字（界面线程通过 PostMessage 转成对话框更新）。
    using ExportProgress = std::function<void(long long, long long, const std::wstring &)>;

    // 导出结局：成功 / 用户取消 / 失败（失败原因在 error 里）。
    enum class ExportStatus { Ok, Cancelled, Failed };

    /* 执行导出。
 * cfg       参数
 * progress  进度回调（可为空 function，内部会判空）
 * cancel    取消标志（true 表示用户点了取消）
 * result    成功时填充结果
 * error     失败/取消时填充原因
 * 返回结局枚举。函数内部不会抛异常。 */
    ExportStatus xuExportVideo(const ExportConfig& cfg, const ExportProgress& progress,
                               const std::atomic<bool>& cancel,
                               ExportResult& result, std::wstring& error);
} // namespace xu

#endif // XU_EXPORT_H