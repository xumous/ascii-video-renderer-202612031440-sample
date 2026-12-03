#ifndef XU_PLAYER_H
#define XU_PLAYER_H

// =============================================================================
// 实时播放器：QMediaPlayer 解码 + QVideoSink 取帧 + QAudioOutput 出声。
// -----------------------------------------------------------------------------
// 这是 Android 上“纯 Qt 能拿到解码帧”的标准做法：
//   QMediaPlayer 负责解复用/解码/音画同步，QVideoSink 把每一帧 QVideoFrame 交给我们，
//   我们把它转成 QImage 后交给字符画引擎渲染。
// 帧率控制：解码帧率通常 25/30fps，比界面需要的 24fps 高，按 m_maxFps 做节流，
//           既能保证观感，又能省电（手机上渲染一帧 300 列字符画约 5~15ms）。
// =============================================================================

#include <QImage>
#include <QObject>
#include <QSize>
#include <QString>

QT_BEGIN_NAMESPACE
class QAudioOutput;
class QMediaPlayer;
class QVideoFrame;
class QVideoSink;
QT_END_NAMESPACE

class XuPlayer : public QObject
{
    Q_OBJECT

public:
    // 构造：延迟创建媒体对象（真正用的时候才建，减少启动耗时）。
    explicit XuPlayer(QObject* parent = nullptr);
    // 析构：停止播放并释放媒体对象。
    ~XuPlayer() override;

    // 打开媒体文件（本地路径或 content:// URI 均可，由 QMediaPlayer 自己处理）。
    void open(const QString& path);
    // 播放（到末尾会自动回到开头，满足“循环播放”要求）。
    void play();
    // 暂停。
    void pause();
    // 停止并回到起点。
    void stop();

    // 音量 0~100（内部换算成 0.0~1.0 传给 QAudioOutput）。
    void setVolume(int volume);
    // 渲染节流帧率 1~60，默认 24。
    void setRenderFps(int fps);

    // 是否正在播放。
    bool isPlaying() const;
    // 当前播放位置（毫秒）。
    qint64 position() const;
    // 媒体总时长（毫秒，未知为 0）。
    qint64 duration() const;
    // 原始视频尺寸（未知为无效 QSize）。
    QSize videoSize() const;

    signals :
    // 解码出一帧原始画面（已做节流，频率约为 setRenderFps）。
    
    void frameReady(const QImage& frame);
    // 播放状态变化，界面据此更新按钮文字/状态栏。
    void playingChanged(bool playing);
    // 播放位置与总时长变化（毫秒）。
    void positionChanged(qint64 positionMs, qint64 durationMs);
    // 出错信息（编码不支持、文件损坏等）。
    void errorOccurred(const QString& message);

private
    slots :
    // QVideoSink 有新帧时触发：节流后转 QImage 发给界面。
    
    void onVideoFrame(const QVideoFrame& frame);
    // QMediaPlayer 状态变化：转发成 playingChanged 信号。
    void onPlaybackStateChanged(int state);
    // QMediaPlayer 位置变化：转发给界面。
    void onPositionChanged(qint64 positionMs);
    // QMediaPlayer 出错：转发错误文本。
    void onErrorOccurred(int error, const QString& errorString);
    // 播放到末尾：自动从头继续（循环播放）。
    void onMediaStatusChanged(int status);

private:
    // 确保媒体对象已创建（首次调用时懒创建）。
    void ensureObjects();

    QMediaPlayer* m_player = nullptr; // 解码器 + 音画同步
    QAudioOutput* m_audio = nullptr; // 音频输出（音量控制）
    QVideoSink* m_sink = nullptr; // 视频帧出口
    qint64 m_lastFrameMs = 0; // 上一帧送去渲染的时间（节流用）
    int m_maxFps = 24; // 渲染节流帧率
    int m_volume = 50; // 当前音量（0~100）
    QSize m_videoSize; // 原始视频尺寸缓存
    bool m_loopGuard = false; // 防止“到末尾→重播”递归触发
};

#endif // XU_PLAYER_H