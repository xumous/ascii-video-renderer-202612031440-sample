#include "xu_player.h"

#include <QAudioOutput>
#include <QDateTime>
#include <QMediaPlayer>
#include <QUrl>
#include <QVideoFrame>
#include <QVideoSink>

XuPlayer::XuPlayer(QObject* parent)
    : QObject(parent)
{
    // 构造函数里不创建媒体对象：程序启动时用户可能根本不会播视频，
    // 不必为此付出初始化 Android 媒体栈的代价。
}

XuPlayer::~XuPlayer()
{
    // 退出时先停掉播放，避免媒体线程还在回调 UI 已经析构的对象。
    if (m_player)
    {
        // 停止播放。
        m_player->stop();
        // 切断视频帧出口，防止析构过程中仍有回调。
        m_player->setVideoSink(nullptr);
    }
    // Qt 的父子关系会自动 delete，这里无需手动 delete。
}

void XuPlayer::ensureObjects()
{
    // 已经创建过就直接返回。
    if (m_player)
        return;
    // 创建播放器，父对象设为 this，随本对象一起销毁。
    m_player = new QMediaPlayer(this);
    // 创建音频输出（Qt 6 起音频与播放器分离，必须单独创建）。
    m_audio = new QAudioOutput(this);
    // 应用初始音量（0~100 → 0.0~1.0）。
    m_audio->setVolume(m_volume / 100.0);
    // 把音频输出接到播放器。
    m_player->setAudioOutput(m_audio);
    // 创建视频帧出口。
    m_sink = new QVideoSink(this);
    // 交给播放器；从此每一帧都会进 onVideoFrame。
    m_player->setVideoSink(m_sink);

    // 连接“有新帧”信号。
    connect(m_sink, &QVideoSink::videoFrameChanged, this, &XuPlayer::onVideoFrame);
    // 连接播放状态变化（枚举在 Qt 6 里是 QMediaPlayer::PlaybackState）。
    connect(m_player, &QMediaPlayer::playbackStateChanged, this,
            [this](QMediaPlayer::PlaybackState state) { onPlaybackStateChanged(int(state)); });
    // 连接播放位置变化。
    connect(m_player, &QMediaPlayer::positionChanged, this, &XuPlayer::onPositionChanged);
    // 连接错误信号（Qt 6 的签名带 error 枚举 + 文本）。
    connect(m_player, &QMediaPlayer::errorOccurred, this,
            [this](QMediaPlayer::Error error, const QString& text)
            {
                onErrorOccurred(int(error), text);
            });
    // 连接媒体状态变化，用于实现“播完自动重播”。
    connect(m_player, &QMediaPlayer::mediaStatusChanged, this,
            [this](QMediaPlayer::MediaStatus status) { onMediaStatusChanged(int(status)); });
}

void XuPlayer::open(const QString& path)
{
    // 确保对象存在。
    ensureObjects();
    // 清空尺寸缓存，等第一帧到达再填。
    m_videoSize = QSize();
    // 重置节流计时。
    m_lastFrameMs = 0;
    // content:// 需要用 QUrl 原样传入，本地路径则用 fromLocalFile。
    const QUrl url = path.startsWith(QStringLiteral("content://"))
                         ? QUrl(path)
                         : QUrl::fromLocalFile(path);
    // 设置媒体源。
    m_player->setSource(url);
}

void XuPlayer::play()
{
    // 没创建对象时先创建。
    ensureObjects();
    // 调用播放；Qt 会自动从当前位置继续。
    m_player->play();
}

void XuPlayer::pause()
{
    // 未创建对象时无需处理。
    if (!m_player)
        return;
    // 暂停。
    m_player->pause();
}

void XuPlayer::stop()
{
    // 未创建对象时无需处理。
    if (!m_player)
        return;
    // 停止并回到 0 位置。
    m_player->stop();
}

void XuPlayer::setVolume(int volume)
{
    // 记录音量，供之后创建的音频输出使用。
    m_volume = qBound(0, volume, 100);
    // 音频输出已存在时立即生效。
    if (m_audio)
        m_audio->setVolume(m_volume / 100.0);
}

void XuPlayer::setRenderFps(int fps)
{
    // 帧率限制在 1~60，防止 0 导致每帧都丢弃或超大值导致不断重绘。
    m_maxFps = qBound(1, fps, 60);
}

bool XuPlayer::isPlaying() const
{
    // 未创建对象时当然是未播放。
    if (!m_player)
        return false;
    // PlaybackState 为 Playing 才算正在播放。
    return m_player->playbackState() == QMediaPlayer::PlayingState;
}

qint64 XuPlayer::position() const
{
    // 未创建对象时位置为 0。
    return m_player ? m_player->position() : 0;
}

qint64 XuPlayer::duration() const
{
    // 未创建对象时时长未知。
    return m_player ? m_player->duration() : 0;
}

QSize XuPlayer::videoSize() const
{
    // 返回缓存的第一帧尺寸。
    return m_videoSize;
}

void XuPlayer::onVideoFrame(const QVideoFrame& frame)
{
    // 帧无效（有些平台会发空帧）直接丢弃。
    if (!frame.isValid())
        return;
    // 节流：距离上一帧渲染不足 1000/maxFps 毫秒就跳过，省电且画面更稳。
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    if (m_lastFrameMs != 0 && now - m_lastFrameMs < (1000 / m_maxFps))
        return;
    // 记录本次渲染时间。
    m_lastFrameMs = now;
    // 转成 QImage；Qt 会按需做 YUV→RGB 的格式转换。
    QImage image = frame.toImage();
    // 转换失败（例如平台不支持该像素格式）就丢弃该帧。
    if (image.isNull())
        return;
    // 统一成 RGB32：渲染引擎按 32 位整数取像素，避免逐帧再做一次格式转换。
    if (image.format() != QImage::Format_RGB32)
        image = image.convertToFormat(QImage::Format_RGB32);
    // 缓存原始视频尺寸（界面状态栏要显示）。
    if (!m_videoSize.isValid())
        m_videoSize = image.size();
    // 送给界面渲染成字符画。
    emit frameReady(image);
}

void XuPlayer::onPlaybackStateChanged(int state)
{
    // 转发成布尔值，界面只关心“是否正在播”。
    emit playingChanged(state == int(QMediaPlayer::PlayingState));
}

void XuPlayer::onPositionChanged(qint64 positionMs)
{
    // 位置/时长一起发，界面可以显示进度。
    emit positionChanged(positionMs, duration());
}

void XuPlayer::onErrorOccurred(int error, const QString& errorString)
{
    // 把枚举值也带上，方便用户反馈问题时定位。
    emit errorOccurred(QStringLiteral("播放错误(%1)：%2").arg(error).arg(errorString));
}

void XuPlayer::onMediaStatusChanged(int status)
{
    // 只处理“播放到末尾”。
    if (status != int(QMediaPlayer::EndOfMedia))
        return;
    // 防止 setPosition(0)+play() 再次触发 EndOfMedia 造成无限递归。
    if (m_loopGuard)
        return;
    // 置位重入保护。
    m_loopGuard = true;
    // 回到开头并继续播放，实现“循环播放”。
    m_player->setPosition(0);
    // 继续播放。
    m_player->play();
    // 解除保护（此时事件循环已经切换，不会递归）。
    m_loopGuard = false;
}