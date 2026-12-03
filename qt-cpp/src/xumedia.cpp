#include "xumedia.h"

#include "xuascii.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QRegularExpression>
#include <QStandardPaths>
#include <QStringList>

#include <algorithm>
#include <cmath>

namespace
{
    // Windows 下隐藏 ffmpeg 子进程黑色控制台窗口；其它平台为空实现。
    void hideConsole(QProcess& process)
    {
#ifdef Q_OS_WIN
        process.setCreateProcessArgumentsModifier([](QProcess::CreateProcessArguments* args)
        {
            args->flags |= 0x08000000; // CREATE_NO_WINDOW
        });
#else
        Q_UNUSED(process) // Linux 不需要处理
#endif
    }

    // 可执行文件名按平台补后缀。
    QString exeName(const QString& base)
    {
#ifdef Q_OS_WIN
        return base + QStringLiteral(".exe");
#else
        return base;
#endif
    }

    // 去掉用户粘贴路径时带的引号。
    QString stripQuotes(QString path)
    {
        path = path.trimmed();
        if (path.size() >= 2
            && ((path.startsWith(QLatin1Char('"')) && path.endsWith(QLatin1Char('"')))
                || (path.startsWith(QLatin1Char('\'')) && path.endsWith(QLatin1Char('\'')))))
        {
            path = path.mid(1, path.size() - 2).trimmed();
        }
        return path;
    }

    // 从 ffmpeg -i 文本中解析信息（没有 ffprobe 的电脑的兜底方案）。
    bool parseFfmpegInfo(const QString& text, XuMediaInfo* info)
    {
        if (!info) // 防御空指针
            return false;
        int width = 0; // 解析出的宽
        int height = 0; // 解析出的高
        double duration = 0.0; // 时长
        bool foundVideo = false; // 是否找到视频流
        // Duration: 00:01:23.45
        const QRegularExpression durRe(
            QStringLiteral("Duration:\\s*(\\d+):(\\d{1,2}):(\\d{1,2}(?:[.,]\\d+)?)"));
        const auto dm = durRe.match(text);
        if (dm.hasMatch())
        {
            const QString sec = QString(dm.captured(3)).replace(QLatin1Char(','), QLatin1Char('.'));
            duration = dm.captured(1).toInt() * 3600 + dm.captured(2).toInt() * 60 + sec.toDouble();
        }
        // 逐行找第一条真正的视频流，跳过封面图（attached pic）。
        const QStringList lines = text.split(QLatin1Char('\n'));
        for (QString line : lines)
        {
            line = line.trimmed();
            if (line.contains(QStringLiteral("Audio:"))) // 有音频流
                info->hasAudio = true;
            if (foundVideo || !line.contains(QStringLiteral("Video:")))
                continue; // 已找到或不是视频行
            if (line.contains(QStringLiteral("attached pic")))
                continue; // 封面图不算
            foundVideo = true;
            const QRegularExpression sizeRe(
                QStringLiteral("(\\d{2,5})x(\\d{2,5})(?=[\\s,\\[(]|$)"));
            const auto sm = sizeRe.match(line);
            if (sm.hasMatch())
            {
                width = sm.captured(1).toInt();
                height = sm.captured(2).toInt();
            }
        }
        // 旋转 90/270 度时交换宽高。
        const QRegularExpression rotRe(QStringLiteral("rotation\\s+of\\s+(-?\\d+)"));
        const auto rm = rotRe.match(text);
        if (rm.hasMatch())
        {
            int deg = rm.captured(1).toInt() % 360;
            if (deg < 0) deg += 360;
            if (deg == 90 || deg == 270)
                std::swap(width, height);
        }
        if (!foundVideo || width <= 0 || height <= 0)
        {
            info->error = QStringLiteral("文件中没有可用的视频流");
            return false;
        }
        info->width = width;
        info->height = height;
        info->duration = duration;
        info->error.clear();
        return true;
    }

    // 所有候选目录，顺序即优先级。
    QStringList candidateDirs()
    {
        const QString base = QCoreApplication::applicationDirPath(); // exe 所在目录
        QStringList dirs;
        dirs << base + QStringLiteral("/ffmpeg") // 随包分发的 ffmpeg 目录
            << base + QStringLiteral("/ffmpeg/bin") // 多一层 bin 的情况
            << base // exe 同级
            << base + QStringLiteral("/bin"); // bin 子目录
        const QString env = stripQuotes(qEnvironmentVariable("XU_FFMPEG")); // 环境变量优先
        if (!env.isEmpty())
        {
            if (QFileInfo(env).isFile())
                dirs.prepend(QFileInfo(env).absolutePath());
            else
                dirs.prepend(env);
        }
#ifdef Q_OS_WIN
        dirs << QStringLiteral("C:/ffmpeg/bin")
            << QStringLiteral("C:/Program Files/ffmpeg/bin");
#else
        dirs << QStringLiteral("/usr/bin") << QStringLiteral("/usr/local/bin");
#endif
        return dirs;
    }

    // 在候选目录 + PATH 中查找工具。
    QString findTool(const QString& base)
    {
        const QString name = exeName(base);
        for (const QString& d : candidateDirs())
        {
            const QString p = QDir::fromNativeSeparators(d) + QLatin1Char('/') + name;
            if (QFileInfo(p).isFile())
                return p;
        }
        // 系统 PATH。
        const QString fromPath = QStandardPaths::findExecutable(base);
        return fromPath.isEmpty() ? QString() : QDir::fromNativeSeparators(fromPath);
    }

    // 读取日志尾部，作为失败详情（留给后续扩展使用，当前不参与编译）。
} // namespace

QString XuMedia::findFfmpeg()
{
    // 先看环境变量直接指向 ffmpeg.exe 的情况。
    const QString direct = QDir::fromNativeSeparators(stripQuotes(qEnvironmentVariable("XU_FFMPEG")));
    if (!direct.isEmpty() && QFileInfo(direct).isFile()
        && QFileInfo(direct).fileName().startsWith(QStringLiteral("ffmpeg")))
        return direct;
    return findTool(QStringLiteral("ffmpeg"));
}

QString XuMedia::findFfprobe(const QString& ffmpegPath)
{
    // 优先与 ffmpeg 同目录，保证版本匹配。
    if (!ffmpegPath.isEmpty())
    {
        const QString p = QFileInfo(ffmpegPath).absolutePath() + QLatin1Char('/')
            + exeName(QStringLiteral("ffprobe"));
        if (QFileInfo(p).isFile())
            return QDir::fromNativeSeparators(p);
    }
    return findTool(QStringLiteral("ffprobe"));
}

QString XuMedia::findFfplay(const QString& ffmpegPath)
{
    // 优先与 ffmpeg 同目录。
    if (!ffmpegPath.isEmpty())
    {
        const QString p = QFileInfo(ffmpegPath).absolutePath() + QLatin1Char('/')
            + exeName(QStringLiteral("ffplay"));
        if (QFileInfo(p).isFile())
            return QDir::fromNativeSeparators(p);
    }
    return findTool(QStringLiteral("ffplay"));
}

bool XuMedia::queryFfmpegVersion(const QString& path, QString* version, QString* error)
{
    if (error) error->clear(); // 清空旧错误
    if (version) version->clear(); // 清空旧版本
    const QString p = QDir::fromNativeSeparators(stripQuotes(path));
    if (p.isEmpty() || !QFileInfo(p).isFile()) // 文件不存在
    {
        if (error) *error = QStringLiteral("文件不存在：%1").arg(path);
        return false;
    }
    QProcess proc; // 版本探测进程
    hideConsole(proc); // 隐藏黑框
    proc.setProgram(p);
    proc.setArguments({QStringLiteral("-hide_banner"), QStringLiteral("-version")});
    proc.start();
    if (!proc.waitForStarted(5000)) // 启动失败
    {
        if (error) *error = QStringLiteral("无法启动该文件");
        return false;
    }
    proc.waitForFinished(8000); // 最多等 8 秒
    QString out = QString::fromUtf8(proc.readAllStandardOutput()).trimmed(); // 标准输出
    if (out.isEmpty())
        out = QString::fromUtf8(proc.readAllStandardError()).trimmed(); // 有些构建输出到 stderr
    if (proc.state() != QProcess::NotRunning) // 超时未退出则强杀
    {
        proc.kill();
        proc.waitForFinished(2000);
    }
    const QString firstLine = out.section(QLatin1Char('\n'), 0, 0).trimmed(); // 第一行
    if (!firstLine.startsWith(QStringLiteral("ffmpeg version"), Qt::CaseInsensitive)
        || proc.exitCode() != 0)
    {
        if (error)
            *error = firstLine.isEmpty()
                         ? QStringLiteral("该文件不是可用的 ffmpeg")
                         : QStringLiteral("该文件不是可用的 ffmpeg：%1").arg(firstLine);
        return false;
    }
    if (version) *version = firstLine; // 返回版本首行
    return true;
}

bool XuMedia::probeMedia(const QString& path, XuMediaInfo* info)
{
    if (!info) // 防御空指针
        return false;
    *info = XuMediaInfo(); // 重置
    const QString ffmpeg = findFfmpeg(); // 定位 ffmpeg
    const QString ffprobe = findFfprobe(ffmpeg); // 定位 ffprobe
    // ffprobe 路径：JSON 解析最稳。
    if (!ffprobe.isEmpty())
    {
        QProcess proc;
        hideConsole(proc);
        proc.setProgram(ffprobe);
        proc.setArguments({
            QStringLiteral("-v"), QStringLiteral("error"),
            QStringLiteral("-show_entries"),
            QStringLiteral("stream=codec_type,width,height,duration:stream_tags=rotate:"
                "stream_side_data=rotation:format=duration"),
            QStringLiteral("-of"), QStringLiteral("json"), path
        });
        proc.start();
        if (proc.waitForStarted(5000))
        {
            proc.waitForFinished(30000); // 大文件探测可能稍慢
            const QByteArray out = proc.readAllStandardOutput();
            if (proc.state() != QProcess::NotRunning)
            {
                proc.kill();
                proc.waitForFinished(2000);
            }
            if (proc.exitCode() == 0 && !out.isEmpty())
            {
                const QJsonDocument doc = QJsonDocument::fromJson(out);
                if (doc.isObject())
                {
                    const QJsonObject root = doc.object();
                    info->duration = root.value(QStringLiteral("format")).toObject()
                                         .value(QStringLiteral("duration")).toString().toDouble();
                    bool found = false;
                    int rotation = 0;
                    for (const QJsonValue& v : root.value(QStringLiteral("streams")).toArray())
                    {
                        const QJsonObject s = v.toObject();
                        const QString type = s.value(QStringLiteral("codec_type")).toString();
                        if (type == QStringLiteral("audio"))
                            info->hasAudio = true;
                        else if (type == QStringLiteral("video") && !found)
                        {
                            found = true;
                            info->width = s.value(QStringLiteral("width")).toInt();
                            info->height = s.value(QStringLiteral("height")).toInt();
                            if (info->duration <= 0.0)
                                info->duration = s.value(QStringLiteral("duration")).toString().toDouble();
                            const QString rot = s.value(QStringLiteral("tags")).toObject()
                                                 .value(QStringLiteral("rotate")).toString();
                            if (!rot.isEmpty())
                                rotation = int(std::lround(rot.toDouble()));
                            for (const QJsonValue& sd : s.value(QStringLiteral("side_data_list")).toArray())
                            {
                                if (sd.toObject().contains(QStringLiteral("rotation")))
                                    rotation = int(std::lround(sd.toObject()
                                                                 .value(QStringLiteral("rotation")).toDouble()));
                            }
                        }
                    }
                    if (rotation % 360 == 90 || rotation % 360 == 270)
                        std::swap(info->width, info->height);
                    if (found && info->width > 0)
                        return true;
                }
            }
        }
    }
    // ffmpeg -i 兜底：只读输入时退出码非 0 属正常，以能否解析出信息为准。
    if (!ffmpeg.isEmpty())
    {
        QProcess proc;
        hideConsole(proc);
        proc.setProgram(ffmpeg);
        proc.setArguments({
            QStringLiteral("-hide_banner"), QStringLiteral("-nostdin"),
            QStringLiteral("-v"), QStringLiteral("info"),
            QStringLiteral("-i"), path
        });
        proc.start();
        if (proc.waitForStarted(5000))
        {
            proc.waitForFinished(30000);
            const QString text = QString::fromUtf8(proc.readAllStandardError())
                + QString::fromUtf8(proc.readAllStandardOutput());
            if (proc.state() != QProcess::NotRunning)
            {
                proc.kill();
                proc.waitForFinished(2000);
            }
            if (parseFfmpegInfo(text, info))
                return true;
        }
    }
    if (info->error.isEmpty())
        info->error = QStringLiteral("未找到可用的 ffmpeg / ffprobe，无法读取视频信息");
    return false;
}

bool XuMedia::probeEncoder(const QString& ffmpeg, const QString& encoder, int width, int height)
{
    // 用 1 帧黑画面真实编码一次：只有初始化成功、退出码 0 才算可用。
    QProcess proc;
    hideConsole(proc);
    proc.setProgram(ffmpeg);
    proc.setArguments({
        QStringLiteral("-hide_banner"), QStringLiteral("-v"), QStringLiteral("error"),
        QStringLiteral("-f"), QStringLiteral("lavfi"), QStringLiteral("-i"),
        QStringLiteral("color=c=black:s=%1x%2:r=1:d=0.1")
        .arg(std::max(2, width)).arg(std::max(2, height)),
        QStringLiteral("-frames:v"), QStringLiteral("1"),
        QStringLiteral("-c:v"), encoder,
        QStringLiteral("-pix_fmt"), QStringLiteral("yuv420p"),
        QStringLiteral("-f"), QStringLiteral("null"), QStringLiteral("-")
    });
    proc.start();
    if (!proc.waitForStarted(5000))
        return false;
    const bool finished = proc.waitForFinished(15000);
    const bool ok = finished && proc.exitStatus() == QProcess::NormalExit && proc.exitCode() == 0;
    if (!finished)
    {
        proc.kill();
        proc.waitForFinished(2000);
    }
    return ok;
}

// ---------------------------------------------------------------------------
// 播放引擎实现
// ---------------------------------------------------------------------------

XuPlayback::XuPlayback(QObject* parent)
    : QObject(parent)
{
    // 子进程在 start() 时创建，避免未播放也占用句柄。
}

XuPlayback::~XuPlayback()
{
    // 析构前确保所有子进程退出，防止残留 ffmpeg。
    stop();
}

bool XuPlayback::open(const QString& path, int columns, int fps, int volume)
{
    stop(); // 先停掉旧视频
    m_path = path; // 记录路径
    m_columns = std::clamp(columns, XuAscii::kMinColumns, XuAscii::kMaxColumns);
    m_fps = std::clamp(fps, 1, 60);
    m_volume = std::clamp(volume, 0, 100);
    if (!XuMedia::probeMedia(path, &m_info)) // 读媒体信息
        return false;
    m_rows = rows(); // 计算字符行数
    return m_rows > 0;
}

int XuPlayback::rows() const
{
    // 按当前列数和源分辨率换算行数。
    return XuAscii::rowCount(m_info.width, m_info.height, m_columns);
}

bool XuPlayback::start(double offset)
{
    if (m_path.isEmpty() || m_info.width <= 0 || m_rows <= 0)
        return false;
    stop(); // 清理上一轮进程
    const QString ffmpeg = XuMedia::findFfmpeg(); // 定位解码器
    if (ffmpeg.isEmpty())
        return false;
    m_offset = std::max(0.0, offset); // 起点（暂停续播）
    m_frames = 0; // 重新计数
    m_buffer.clear(); // 清空帧缓冲
    const int frameBytes = m_columns * m_rows * 3; // 一帧字节数
    Q_UNUSED(frameBytes)

    m_decoder = new QProcess(this); // 解码进程
    hideConsole(*m_decoder); // 隐藏控制台
    m_decoder->setProcessChannelMode(QProcess::SeparateChannels); // 分离 stdout/stderr
    m_decoder->setProgram(ffmpeg);
    m_decoder->setArguments({
        QStringLiteral("-hide_banner"), QStringLiteral("-nostdin"),
        QStringLiteral("-v"), QStringLiteral("error"),
        QStringLiteral("-ss"), QString::number(m_offset, 'f', 3), // 快速定位
        QStringLiteral("-re"), // 按原始速度读
        QStringLiteral("-i"), m_path,
        QStringLiteral("-map"), QStringLiteral("0:v:0"), QStringLiteral("-an"),
        QStringLiteral("-vf"),
        QStringLiteral("scale=%1:%2:flags=bilinear,fps=%3").arg(m_columns).arg(m_rows).arg(m_fps),
        QStringLiteral("-f"), QStringLiteral("rawvideo"),
        QStringLiteral("-pix_fmt"), QStringLiteral("rgb24"), QStringLiteral("pipe:1")
    });
    // 数据到达/结束信号。
    connect(m_decoder, &QProcess::readyReadStandardOutput, this, &XuPlayback::onDecoderRead);
    connect(m_decoder, QOverload<int, QProcess::ExitStatus>::of(&QProcess::finished),
            this, &XuPlayback::onDecoderFinished);
    m_decoder->start();
    if (!m_decoder->waitForStarted(5000)) // 启动失败
    {
        delete m_decoder;
        m_decoder = nullptr;
        return false;
    }
    // 原声：ffplay 只播声音，-volume 0~100。
    if (m_info.hasAudio)
    {
        const QString ffplay = XuMedia::findFfplay(ffmpeg);
        if (!ffplay.isEmpty())
        {
            m_audio = new QProcess(this);
            hideConsole(*m_audio);
            m_audio->setProgram(ffplay);
            m_audio->setArguments({
                QStringLiteral("-nodisp"), QStringLiteral("-autoexit"),
                QStringLiteral("-loglevel"), QStringLiteral("error"),
                QStringLiteral("-ss"), QString::number(m_offset, 'f', 3),
                QStringLiteral("-volume"), QString::number(m_volume), m_path
            });
            m_audio->start();
        }
    }
    m_playing = true; // 标记播放中
    emit playingChanged(true); // 通知界面
    return true;
}

void XuPlayback::onDecoderRead()
{
    if (!m_decoder)
        return;
    // 把新到数据追加到帧缓冲（可能不足一帧）。
    m_buffer.append(m_decoder->readAllStandardOutput());
    const int frameBytes = m_columns * m_rows * 3; // 每帧固定字节数
    // 只要缓冲够一整帧，就切出一帧发出。
    while (m_buffer.size() >= frameBytes)
    {
        // 用外部缓冲构造 QImage，再 copy() 成独立内存，避免缓冲移动后悬空。
        const QImage grid(reinterpret_cast<const uchar*>(m_buffer.constData()),
                          m_columns, m_rows, m_columns * 3, QImage::Format_RGB888);
        emit frameReady(grid.copy()); // 发给界面
        m_buffer.remove(0, frameBytes); // 移除已处理帧
        ++m_frames; // 帧计数（64 位）
    }
}

void XuPlayback::onDecoderFinished()
{
    // 解码器结束：清空剩余不足一帧的数据，更新状态。
    m_buffer.clear();
    m_playing = false;
    emit playingChanged(false);
}

double XuPlayback::pause()
{
    const double pos = position(); // 记录当前位置
    stop(); // 停止进程
    return pos;
}

void XuPlayback::stop()
{
    m_playing = false;
    if (m_decoder)
    {
        // 断开信号，避免停止过程中继续触发渲染。
        disconnect(m_decoder, nullptr, this, nullptr);
        m_decoder->kill();
        m_decoder->waitForFinished(2000);
        m_decoder->deleteLater();
        m_decoder = nullptr;
    }
    if (m_audio)
    {
        m_audio->kill();
        m_audio->waitForFinished(2000);
        m_audio->deleteLater();
        m_audio = nullptr;
    }
    m_buffer.clear(); // 清空缓冲
}

double XuPlayback::position() const
{
    // 位置 = 起点 + 已解码帧数 / 帧率。
    return m_offset + double(m_frames) / double(std::max(1, m_fps));
}

void XuPlayback::setVolume(int volume)
{
    m_volume = std::clamp(volume, 0, 100); // 仅记录，下次 start 生效
}