#ifndef XUEXPORT_H
#define XUEXPORT_H

// ============================================================================
// 字符视频导出：后台线程 + ffmpeg 双进程管道 + 长视频完整性校验。
// 修复要点见 exportSync 顶部注释（-shortest 截断、覆盖、帧数校验、原子改名）。
// ============================================================================

#include <QObject>
#include <QString>

#include <atomic>
#include <functional>

// 导出参数，字段与原版一一对应。
struct XuExportConfig
{
    QString inputPath; // 源视频
    QString outputPath; // 目标视频
    int columns = 300; // 字符列数 10~800
    int fps = 24; // 输出帧率
    int quality = 1; // 0 高 / 1 标准 / 2 小体积
    bool hevc = false; // true=HEVC，false=H.264
    bool matroska = false; // true=MKV，false=MP4
    bool includeAudio = true; // 是否保留音频
    bool fillBackground = true; // 是否填充字符格背景
    QString encoderPreference = QStringLiteral("auto"); // auto/cpu/nvenc/qsv/amf
};

// 后台导出对象：moveToThread 后 run() 在子线程执行。
class XuExportWorker : public QObject
{
    Q_OBJECT

public:
    // 构造时保存配置副本（导出过程不再受界面修改影响）。
    explicit XuExportWorker(const XuExportConfig& config, QObject* parent = nullptr);
    // 析构无特殊资源。
    ~XuExportWorker() override = default;

    // 同步导出，命令行模式与后台线程共用；成功返回 true。
    static bool exportSync(const XuExportConfig& config,
                           const std::atomic<bool>& cancelled,
                           const std::function<void(int, int, const QString &)>& progress,
                           QString* error, QString* encoderUsed, qint64* frameCount);

    // 目标文件已存在时自动追加 _1/_2…，绝不覆盖（修复同名导出覆盖问题）。
    static QString uniqueOutputPath(const QString& path);

public
    slots  :
    // 请求取消；线程内的循环会尽快退出并清理临时文件。


    
    void cancel();
    // 线程入口。
    void run();

    signals  :
    // 进度：当前帧 / 总帧（未知时 total=1） / 文字说明。


    
    void progress(int current, int total, const QString& message);
    // 完成：ok=false 时 message 是失败原因。
    void finished(bool ok, const QString& message, const QString& encoderUsed);

private:
    XuExportConfig m_config; // 配置副本
    std::atomic<bool> m_cancelled{false}; // 取消标志
};

#endif // XUEXPORT_H