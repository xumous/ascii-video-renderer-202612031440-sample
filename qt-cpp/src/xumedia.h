#ifndef XUMEDIA_H
#define XUMEDIA_H

// ============================================================================
// 媒体层：ffmpeg 定位、媒体探测、实时播放引擎。
// 统一使用随程序分发的 ffmpeg/ffprobe/ffplay，Windows/Linux 行为一致，
// 目标机器不需要安装任何多媒体组件。
// ============================================================================

#include <QByteArray>
#include <QImage>
#include <QObject>
#include <QProcess>
#include <QString>

// 媒体基本信息；duration=0 表示未知。
struct XuMediaInfo
{
    int width = 0; // 视频宽（已处理旋转）
    int height = 0; // 视频高
    double duration = 0.0; // 时长（秒）
    bool hasAudio = false; // 是否含音频流
    QString error; // 失败原因
};

namespace XuMedia
{
    // 按优先级定位工具：环境变量 → 用户记忆 → 程序目录(ffmpeg 子目录) → 常见安装位置 → PATH。
    QString findFfmpeg();
    QString findFfprobe(const QString& ffmpegPath = QString());
    QString findFfplay(const QString& ffmpegPath = QString());
    // 校验 ffmpeg 版本首行，用于“手动定位 ffmpeg”功能。
    bool queryFfmpegVersion(const QString& path, QString* version, QString* error = nullptr);
    // 读取媒体信息：优先 ffprobe JSON，失败再用 ffmpeg -i 文本兜底。
    bool probeMedia(const QString& path, XuMediaInfo* info);
    // 实测某个编码器是否可用（用 1 帧黑画面），供显卡加速自动回退使用。
    bool probeEncoder(const QString& ffmpeg, const QString& encoder, int width, int height);
}

// 实时播放引擎：ffmpeg 解码原始帧 + ffplay 播放原声。
class XuPlayback : public QObject
{
    Q_OBJECT

public:
    // 构造函数只初始化成员，不做任何耗时操作。
    explicit XuPlayback(QObject* parent = nullptr);
    // 析构时确保子进程被回收。
    ~XuPlayback() override;

    // 打开视频并读取信息；不自动播放。
    bool open(const QString& path, int columns, int fps, int volume);
    // 从 offset 秒开始播放；成功返回 true。
    bool start(double offset = 0.0);
    // 暂停并返回当前播放位置（秒）。
    double pause();
    // 停止并回收子进程。
    void stop();
    // 当前播放位置（秒）。
    double position() const;
    // 设置音量 0~100（下次 start 生效）。
    void setVolume(int volume);
    // 是否正在播放。
    bool playing() const { return m_playing; }
    // 媒体信息。
    const XuMediaInfo& info() const { return m_info; }
    // 当前列数（修改后需要重启解码）。
    void setColumns(int columns) { m_columns = columns; }
    // 当前解码帧率。
    void setFps(int fps) { m_fps = fps; }

    signals  :
    // 每解码出一帧网格（列×行）就发出；界面只保留最新一帧渲染。


    
    void frameReady(const QImage& grid);
    // 播放状态变化，用于更新状态栏。
    void playingChanged(bool playing);

private
    slots  :
    // 解码进程有数据可读时触发：按帧长切分并发出。


    
    void onDecoderRead();
    // 解码进程结束时触发。
    void onDecoderFinished();

private:
    // 按当前列数与源分辨率计算字符行数。
    int rows() const;

    QString m_path; // 视频路径
    XuMediaInfo m_info; // 媒体信息
    int m_columns = 300; // 字符列数
    int m_fps = 24; // 解码帧率
    int m_volume = 50; // 音量
    int m_rows = 0; // 字符行数
    QProcess* m_decoder = nullptr; // ffmpeg 解码进程
    QProcess* m_audio = nullptr; // ffplay 音频进程
    QByteArray m_buffer; // 帧缓冲
    qint64 m_frames = 0; // 已解码帧数（64 位，长视频不溢出）
    double m_offset = 0.0; // 起始偏移（暂停续播）
    bool m_playing = false; // 播放状态
};

#endif // XUMEDIA_H