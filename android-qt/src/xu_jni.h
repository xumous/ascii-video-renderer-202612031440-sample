#ifndef XU_JNI_H
#define XU_JNI_H

// =============================================================================
// JNI 桥接层：把 Qt/C++ 与 Android 平台能力连起来
// -----------------------------------------------------------------------------
// 为什么必须用 JNI 而不是纯 Qt：
//   * 逐帧取帧：Qt Multimedia 的 QVideoSink 只能“实时”播到哪取到哪，无法按时间点
//     随机取帧；Android 的 MediaMetadataRetriever.getScaledFrameAtTime() 可以，必须走 JNI。
//   * 视频编码：Qt 6 在 Android 上没有暴露编码接口（QMediaRecorder 只录摄像头画面），
//     必须调用 Android 原生 MediaCodec(H.264) + MediaMuxer 才能导出 MP4。
//   * 文档选择器返回 content:// URI，需要一个 Java 侧的 ContentResolver 把内容落地成文件。
// 桌面构建（仅用于算法一致性验证）时本模块提供空实现，功能返回“当前平台不支持”。
// =============================================================================

#include <QByteArray>
#include <QImage>
#include <QString>

// 媒体探测结果。
struct XuMediaInfo
{
    int width = 0; // 视频宽（未旋转，原始编码宽）
    int height = 0; // 视频高（未旋转）
    qint64 durationMs = 0; // 时长（毫秒），0 表示未知
    bool hasAudio = false; // 是否含音频轨道
    int rotation = 0; // 旋转元数据（0/90/180/270）
    QString error; // 失败原因
};

namespace XuJni
{
    // 当前是否为 Android 且 JVM 可用；界面用它决定是否启用“导出视频”。
    bool available();

    // 把 content:// URI 复制到应用缓存目录并返回真实文件路径；失败返回空串。
    QString materializeUri(const QString& uri, QString* outError);

    // 用 MediaMetadataRetriever 探测媒体信息。
    bool probe(const QString& path, XuMediaInfo* info);
} // namespace XuJni

// -----------------------------------------------------------------------------
// 逐帧取帧器：封装 com.xumou.ascii.XuFrameGrabber
// -----------------------------------------------------------------------------
class XuFrameGrabber
{
public:
    // 构造只初始化成员，不做 JNI 调用。
    XuFrameGrabber();
    // 析构时释放 Java 对象，避免 JNI 全局引用泄漏。
    ~XuFrameGrabber();

    // 打开媒体文件；失败返回 false 并写 outError。
    bool open(const QString& path, QString* outError);
    // 取 timeUs 微秒处的帧并缩放到 width×height；rotation 用于纠正竖拍视频。
    // 失败（如已到末尾）返回空 QImage。
    QImage grab(qint64 timeUs, int width, int height, int rotation, QString* outError);
    // 释放底层 Java 对象（可重复调用）。
    void close();

private:
    // Java 对象的全局引用；0 表示未打开。
    void* m_object = nullptr;
};

// -----------------------------------------------------------------------------
// MP4 编码器：封装 com.xumou.ascii.XuMp4Encoder（MediaCodec + MediaMuxer）
// -----------------------------------------------------------------------------
class XuMp4Encoder
{
public:
    // 构造只初始化成员。
    XuMp4Encoder();
    // 析构时确保 Java 侧资源被释放。
    ~XuMp4Encoder();

    // 创建编码器与封装器。
    // outPath     : 输出的 MP4 临时文件路径
    // width/height: 编码尺寸（内部会对齐到 16 的倍数，与 C++ 侧 NV12 对齐一致）
    // fps         : 输出帧率
    // bitrate     : 目标码率（bit/s）
    // audioSource : 需要复制音频轨的源文件；传空串表示不封装音频
    bool open(const QString& outPath, int width, int height, int fps, int bitrate,
              const QString& audioSource, QString* outError);

    // 送入一帧 NV12 数据；ptsUs 是显示时间戳（微秒）。失败返回 false。
    bool pushFrame(const QByteArray& nv12, qint64 ptsUs, QString* outError);

    // 结束编码：冲刷编码器、写完剩余音频、关闭封装器。返回实际写入的帧数。
    bool finish(qint64* framesWritten, QString* outError);

    // 取消导出：立即释放资源（半成品由上层删除）。
    void abort();

private:
    // Java 对象的全局引用；0 表示未打开。
    void* m_object = nullptr;
    // 已成功送入的帧数（64 位，长视频不溢出）。
    qint64 m_pushed = 0;
};

#endif // XU_JNI_H