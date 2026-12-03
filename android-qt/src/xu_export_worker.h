#ifndef XU_EXPORT_WORKER_H
#define XU_EXPORT_WORKER_H

// =============================================================================
// 字符视频导出工作线程
// -----------------------------------------------------------------------------
// 把“逐帧取帧 → 渲染字符画 → 转 NV12 → MediaCodec 编码 → MediaMuxer 封装”
// 这一整套流程放到独立线程里跑，界面线程只负责显示进度和响应取消。
//
// 长视频修复（对应 SPEC 第 3 节）在本文件里的落地方式：
//   1. 帧数是 64 位整数，长视频不会溢出；
//   2. 期望帧数 = 时长 × 帧率，逐帧渲染流式处理，不缓存整段视频；
//   3. 结束前校验“实际帧数 ≥ 期望 × 0.98”，否则判“导出中断”并删除半成品；
//   4. 先用临时文件写，成功后原子改名；目标同名自动追加 _1、_2，绝不覆盖；
//   5. 导出完成后再探测产物时长，与源时长比对（容差 1.5%），不一致同样判失败；
//   6. 取消 / 任何异常都终止编码器并删除临时文件。
//   7. 音频采用“原轨道直接封装”，不存在 -shortest 那种被音频截断的问题：
//      输出长度只由视频帧数决定，音频轨道短了也只是提前静音，不会砍视频。
// =============================================================================

#include <QObject>
#include <QString>

#include <atomic>

// 导出参数（由导出对话框填充）。
struct XuExportParams
{
    QString inputPath; // 源视频（真实文件路径）
    QString outputPath; // 期望的输出路径（若已存在会自动改名）
    int columns = 300; // 字符列数 10~800
    int fps = 24; // 输出帧率 1~60
    int quality = 1; // 质量档：0 流畅 / 1 标准 / 2 高清（决定码率）
    bool fillBackground = true; // 是否填充背景颜色
    bool keepAudio = true; // 是否封装原音频轨
};

class XuExportWorker : public QObject
{
    Q_OBJECT

public:
    // 构造：保存参数，线程对象由主窗口负责建立与销毁。
    explicit XuExportWorker(const XuExportParams& params, QObject* parent = nullptr);

    // 请求取消（可以在界面线程直接调用，内部是原子标志）。
    void requestCancel();

public
    slots :
    // 线程入口：完整导出流程。结束时一定发出 finished()。
    
    void run();

    signals :
    // 进度变化：percent 0~100，text 是状态文字（“已编码 320/1680 帧”）。
    
    void progress(int percent, const QString& text);
    // 结束通知：ok=false 时 message 说明原因（导出中断/已取消/编码失败），
    // ok=true 时 outputPath 是最终文件路径。
    void finished(bool ok, const QString& message, const QString& outputPath);

private:
    // 按质量档与分辨率估算码率（bit/s），保证清晰度与文件大小平衡。
    static int estimateBitrate(int width, int height, int fps, int quality);

    XuExportParams m_params; // 导出参数
    std::atomic_bool m_cancelled{false}; // 取消标志（跨线程安全）
};

#endif // XU_EXPORT_WORKER_H