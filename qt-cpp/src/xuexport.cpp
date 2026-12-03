#include "xuexport.h"

#include "xuascii.h"
#include "xumedia.h"

#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QImage>
#include <QProcess>
#include <QStringList>
#include <QTemporaryDir>
#include <QUuid>
#include <QVector>

#include <algorithm>
#include <cmath>
#include <cstring>

namespace
{
    // Windows 下隐藏子进程控制台窗口。
    void hideConsole(QProcess& process)
    {
#ifdef Q_OS_WIN
        process.setCreateProcessArgumentsModifier([](QProcess::CreateProcessArguments* args)
        {
            args->flags |= 0x08000000; // CREATE_NO_WINDOW
        });
#else
        Q_UNUSED(process)
#endif
    }

    // 编码器的中文友好名，用于进度和完成提示。
    QString friendlyEncoder(const QString& encoder)
    {
        if (encoder.endsWith(QStringLiteral("nvenc")))
            return QStringLiteral("NVIDIA NVENC (%1)").arg(encoder);
        if (encoder.endsWith(QStringLiteral("qsv")))
            return QStringLiteral("Intel Quick Sync (%1)").arg(encoder);
        if (encoder.endsWith(QStringLiteral("amf")))
            return QStringLiteral("AMD AMF (%1)").arg(encoder);
        if (encoder.startsWith(QStringLiteral("libx")))
            return QStringLiteral("CPU %1").arg(encoder);
        return encoder;
    }

    // 编码器候选顺序：用户偏好 → 各家显卡 → CPU。
    QStringList encoderCandidates(const XuExportConfig& cfg)
    {
        const QString prefix = cfg.hevc ? QStringLiteral("hevc_") : QStringLiteral("h264_");
        const QString cpu = cfg.hevc ? QStringLiteral("libx265") : QStringLiteral("libx264");
        QString pref = cfg.encoderPreference.trimmed().toLower();
        if (pref.isEmpty())
            pref = QStringLiteral("auto");
        QStringList list;
        if (pref != QStringLiteral("cpu"))
        {
            const bool autoMode = pref == QStringLiteral("auto");
            if (autoMode || pref == QStringLiteral("nvenc"))
                list << prefix + QStringLiteral("nvenc");
            if (autoMode || pref == QStringLiteral("qsv"))
                list << prefix + QStringLiteral("qsv");
            if (autoMode || pref == QStringLiteral("amf"))
                list << prefix + QStringLiteral("amf");
        }
        list << cpu;
        list.removeDuplicates();
        return list;
    }

    // 质量档 → CRF（CPU）或码率（显卡编码器）。
    QStringList qualityArgs(const QString& encoder, int quality)
    {
        quality = std::clamp(quality, 0, 2);
        if (encoder.startsWith(QStringLiteral("libx")))
        {
            const QVector<int> crf = encoder == QStringLiteral("libx265")
                                         ? QVector<int>{20, 26, 30}
                                         : QVector<int>{18, 23, 28};
            return {
                QStringLiteral("-preset"), QStringLiteral("medium"),
                QStringLiteral("-crf"), QString::number(crf.value(quality))
            };
        }
        return {
            QStringLiteral("-b:v"),
            QStringList{QStringLiteral("10M"), QStringLiteral("6M"), QStringLiteral("3M")}
            .value(quality, QStringLiteral("6M"))
        };
    }

    // 输出布局：列数、行数、输出像素尺寸。
    struct Layout
    {
        int columns = 300;
        int rows = 1;
        int width = 1200;
        int height = 8;
    };

    Layout makeLayout(const XuExportConfig& cfg, const XuMediaInfo& info)
    {
        Layout l;
        l.columns = std::clamp(cfg.columns, XuAscii::kMinColumns, XuAscii::kMaxColumns);
        // 行数按原视频比例换算，字符格固定 4×8。
        l.rows = std::max(1, XuAscii::rowCount(std::max(1, info.width), std::max(1, info.height),
                                               l.columns));
        l.width = l.columns * XuAscii::kCellWidth;
        l.height = l.rows * XuAscii::kCellHeight;
        return l;
    }

    // 读取日志尾部，作为失败详情。
    QString readLog(const QString& path, int maxChars = 500)
    {
        QFile f(path);
        if (!f.open(QIODevice::ReadOnly))
            return QStringLiteral("无详细信息");
        const QByteArray data = f.readAll();
        return QString::fromUtf8(data.right(maxChars)).trimmed();
    }

    // 删除文件，失败也不抛异常（清理不应掩盖真正错误）。
    void removeQuietly(const QString& path)
    {
        if (!path.isEmpty())
            QFile::remove(path);
    }
} // namespace

XuExportWorker::XuExportWorker(const XuExportConfig& config, QObject* parent)
    : QObject(parent)
      , m_config(config)
{
    // 仅保存配置副本。
}

void XuExportWorker::cancel()
{
    // 原子置位，导出循环每帧检查。
    m_cancelled.store(true);
}

QString XuExportWorker::uniqueOutputPath(const QString& path)
{
    // 目标不存在直接返回。
    if (!QFileInfo::exists(path))
        return path;
    // 已存在则追加 _1、_2…，最多尝试 9999 次。
    const QFileInfo fi(path);
    const QString base = fi.absolutePath() + QLatin1Char('/') + fi.completeBaseName();
    const QString ext = fi.suffix().isEmpty() ? QString() : QLatin1Char('.') + fi.suffix();
    for (int i = 1; i < 10000; ++i)
    {
        const QString candidate = base + QLatin1Char('_') + QString::number(i) + ext;
        if (!QFileInfo::exists(candidate))
            return candidate;
    }
    // 极端情况下用 UUID 兜底。
    return base + QLatin1Char('_')
        + QUuid::createUuid().toString(QUuid::WithoutBraces).left(8) + ext;
}

bool XuExportWorker::exportSync(const XuExportConfig& cfg,
                                const std::atomic<bool>& cancelled,
                                const std::function<void(int, int, const QString &)>& progress,
                                QString* error, QString* encoderUsed, qint64* frameCount)
{
    // 统一清空输出参数，避免调用方读到上一次的值。
    if (error) error->clear();
    if (encoderUsed) encoderUsed->clear();
    if (frameCount) *frameCount = 0;

    // ---- 1. 参数校验 ----
    if (cfg.outputPath.trimmed().isEmpty())
    {
        if (error) *error = QStringLiteral("输出文件路径为空");
        return false;
    }
    if (!QFileInfo::exists(cfg.inputPath))
    {
        if (error) *error = QStringLiteral("输入视频不存在：%1").arg(cfg.inputPath);
        return false;
    }
    const QString inputAbs = QFileInfo(cfg.inputPath).absoluteFilePath();
    const QString outputAbs = QFileInfo(cfg.outputPath).absoluteFilePath();
#ifdef Q_OS_WIN
    const bool same = outputAbs.compare(inputAbs, Qt::CaseInsensitive) == 0;
#else
    const bool same = outputAbs == inputAbs;
#endif
    if (same)
    {
        if (error) *error = QStringLiteral("输出文件不能与原视频相同");
        return false;
    }

    // ---- 2. 定位 ffmpeg 并探测源视频 ----
    const QString ffmpeg = XuMedia::findFfmpeg();
    if (ffmpeg.isEmpty())
    {
        if (error) *error = QStringLiteral("未找到 ffmpeg，无法导出视频");
        return false;
    }
    XuMediaInfo info;
    if (!XuMedia::probeMedia(cfg.inputPath, &info))
    {
        if (error) *error = QStringLiteral("无法读取视频信息：%1").arg(info.error);
        return false;
    }
    const Layout layout = makeLayout(cfg, info); // 输出布局
    const int fps = std::max(1, cfg.fps); // 帧率
    const qint64 expected = info.duration > 0.0 // 期望帧数（64 位）
                                ? qint64(std::llround(info.duration * fps))
                                : 0;
    const int frameBytes = layout.columns * layout.rows * 3; // 一帧 RGB 字节数
    const bool withAudio = cfg.includeAudio && info.hasAudio; // 是否带音频

    // ---- 3. 临时文件与日志 ----
    QFileInfo outInfo(outputAbs);
    if (!QDir(outInfo.absolutePath()).exists())
    {
        if (error) *error = QStringLiteral("输出目录不存在：%1").arg(outInfo.absolutePath());
        return false;
    }
    const QString ext = cfg.matroska ? QStringLiteral("mkv") : QStringLiteral("mp4");
    // 隐藏的临时文件与目标同目录，保证改名是同一卷上的原子操作。
    const QString tempPath = outInfo.absolutePath() + QLatin1Char('/') + QLatin1Char('.')
        + outInfo.completeBaseName() + QStringLiteral("-ascii-")
        + QUuid::createUuid().toString(QUuid::WithoutBraces).left(8)
        + QLatin1Char('.') + ext;
    QTemporaryDir tempDir; // 日志目录（系统临时目录）
    const QString decLog = tempDir.filePath(QStringLiteral("decode.log"));
    const QString encLog = tempDir.filePath(QStringLiteral("encode.log"));

    // ---- 4. 逐个尝试编码器 ----
    QStringList failures; // 记录每个编码器的失败原因
    const QStringList candidates = encoderCandidates(cfg);
    for (const QString& encoder : candidates)
    {
        if (cancelled.load())
        {
            if (error) *error = QStringLiteral("已取消导出");
            return false;
        }
        // 先实测编码器；不可用直接跳过（这就是 GPU 自动回退）。
        if (progress)
            progress(0, int(std::max<qint64>(1, expected)),
                     QStringLiteral("正在检测编码器 %1（GPU 失败自动回退 CPU）")
                     .arg(friendlyEncoder(encoder)));
        if (!XuMedia::probeEncoder(ffmpeg, encoder, layout.width, layout.height))
        {
            failures << QStringLiteral("%1 不可用").arg(friendlyEncoder(encoder));
            continue;
        }
        // ---- 构造解码参数 ----
        QStringList decArgs{
            QStringLiteral("-hide_banner"), QStringLiteral("-nostdin"),
            QStringLiteral("-v"), QStringLiteral("error"),
            QStringLiteral("-i"), inputAbs,
            QStringLiteral("-map"), QStringLiteral("0:v:0"),
            QStringLiteral("-an"),
            QStringLiteral("-vf"),
            QStringLiteral("scale=%1:%2:flags=lanczos,fps=%3")
            .arg(layout.columns).arg(layout.rows).arg(fps),
            QStringLiteral("-f"), QStringLiteral("rawvideo"),
            QStringLiteral("-pix_fmt"), QStringLiteral("rgb24"),
            QStringLiteral("pipe:1")
        };
        // ---- 构造编码参数 ----
        QStringList encArgs{
            QStringLiteral("-hide_banner"), QStringLiteral("-v"), QStringLiteral("error"),
            QStringLiteral("-y"),
            QStringLiteral("-f"), QStringLiteral("rawvideo"),
            QStringLiteral("-pix_fmt"), QStringLiteral("rgb24"),
            QStringLiteral("-s"), QStringLiteral("%1x%2").arg(layout.width).arg(layout.height),
            QStringLiteral("-r"), QString::number(fps),
            QStringLiteral("-i"), QStringLiteral("pipe:0")
        };
        if (withAudio)
        {
            // 【关键修复】apad 给音频补静音，shortest 让输出在视频流结束时收尾。
            // 原版只用 -shortest，音频比视频短时会把视频提前截断。
            encArgs << QStringLiteral("-i") << inputAbs
                << QStringLiteral("-map") << QStringLiteral("0:v:0")
                << QStringLiteral("-map") << QStringLiteral("1:a:0?")
                << QStringLiteral("-c:a") << QStringLiteral("aac")
                << QStringLiteral("-b:a") << QStringLiteral("192k")
                << QStringLiteral("-af") << QStringLiteral("apad")
                << QStringLiteral("-shortest");
        }
        else
        {
            encArgs << QStringLiteral("-map") << QStringLiteral("0:v:0");
        }
        encArgs << QStringLiteral("-c:v") << encoder;
        encArgs << qualityArgs(encoder, cfg.quality);
        encArgs << QStringLiteral("-pix_fmt") << QStringLiteral("yuv420p");
        if (cfg.hevc && !cfg.matroska)
            encArgs << QStringLiteral("-tag:v") << QStringLiteral("hvc1");
        if (!cfg.matroska)
            encArgs << QStringLiteral("-movflags") << QStringLiteral("+faststart");
        encArgs << QStringLiteral("-f")
            << (cfg.matroska ? QStringLiteral("matroska") : QStringLiteral("mp4"))
            << tempPath;

        // ---- 启动两个进程 ----
        QProcess decoder;
        QProcess encoderProc;
        hideConsole(decoder);
        hideConsole(encoderProc);
        // stderr 重定向到文件：长视频日志很多，接管道会塞满导致死锁。
        decoder.setStandardErrorFile(decLog);
        encoderProc.setStandardErrorFile(encLog);
        decoder.setProgram(ffmpeg);
        decoder.setArguments(decArgs);
        encoderProc.setProgram(ffmpeg);
        encoderProc.setArguments(encArgs);

        // 失败清理 lambda：杀进程、删临时文件、写错误。
        auto failAttempt = [&](const QString& message) -> bool
        {
            if (error) *error = message;
            if (decoder.state() != QProcess::NotRunning)
            {
                decoder.kill();
                decoder.waitForFinished(2000);
            }
            if (encoderProc.state() != QProcess::NotRunning)
            {
                encoderProc.kill();
                encoderProc.waitForFinished(2000);
            }
            removeQuietly(tempPath); // 删除半成品
            return false;
        };

        // 编码器先启动（读 stdin），再启动解码器（写 stdout）。
        encoderProc.start();
        if (!encoderProc.waitForStarted(5000))
        {
            failures << QStringLiteral("%1 启动失败").arg(friendlyEncoder(encoder));
            continue;
        }
        decoder.start();
        if (!decoder.waitForStarted(5000))
        {
            failures << QStringLiteral("%1 解码器启动失败").arg(friendlyEncoder(encoder));
            encoderProc.kill();
            encoderProc.waitForFinished(2000);
            continue;
        }
        if (progress)
            progress(0, int(std::max<qint64>(1, expected)),
                     QStringLiteral("使用 %1 导出").arg(friendlyEncoder(encoder)));

        QByteArray buffer; // 原始帧缓冲
        qint64 frames = 0; // 已写帧数（64 位）
        QElapsedTimer reportTimer; // 进度节流
        reportTimer.start();
        bool attemptError = false; // 本轮是否已出错
        QString failureText; // 错误文字

        while (!cancelled.load())
        {
            // 填满一帧：解码器可能分多次返回数据。
            while (buffer.size() < frameBytes)
            {
                const QByteArray chunk = decoder.readAllStandardOutput();
                if (!chunk.isEmpty())
                {
                    buffer.append(chunk);
                    continue;
                }
                if (decoder.state() == QProcess::NotRunning)
                    break; // 解码器 EOF
                // 最多等 200ms，然后继续读；这样取消操作能及时响应。
                decoder.waitForReadyRead(200);
            }
            if (buffer.size() < frameBytes)
                break; // 剩余不足一帧 → 结束

            // 一帧网格 → 字符画。
            const QImage grid(reinterpret_cast<const uchar*>(buffer.constData()),
                              layout.columns, layout.rows, layout.columns * 3,
                              QImage::Format_RGB888);
            const QImage art = XuAscii::renderGrid(grid, layout.columns, layout.rows,
                                                   XuAscii::kCellWidth, XuAscii::kCellHeight,
                                                   cfg.fillBackground);
            if (art.isNull())
            {
                attemptError = true;
                failureText = QStringLiteral("字符渲染失败");
                break;
            }
            // 转成 RGB888 逐行拷出，避免 QImage 行对齐差异。
            const QImage rgb = art.convertToFormat(QImage::Format_RGB888);
            const int lineBytes = layout.width * 3;
            QByteArray raw(lineBytes * layout.height, '\0');
            for (int y = 0; y < layout.height; ++y)
                std::memcpy(raw.data() + y * lineBytes, rgb.constScanLine(y), size_t(lineBytes));
            buffer.remove(0, frameBytes);

            // 编码器若提前退出，立即失败（不再“假装成功”）。
            if (encoderProc.state() == QProcess::NotRunning)
            {
                attemptError = true;
                failureText = QStringLiteral("编码器提前退出：%1").arg(readLog(encLog));
                break;
            }
            // 阻塞写入 + 背压，防止内存无限增长。
            if (encoderProc.write(raw) < 0)
            {
                attemptError = true;
                failureText = QStringLiteral("写入编码器失败");
                break;
            }
            QElapsedTimer flushTimer;
            flushTimer.start();
            while (encoderProc.bytesToWrite() > 8 * 1024 * 1024)
            {
                if (cancelled.load())
                    break;
                if (encoderProc.state() == QProcess::NotRunning)
                {
                    attemptError = true;
                    failureText = QStringLiteral("编码器提前退出：%1").arg(readLog(encLog));
                    break;
                }
                if (!encoderProc.waitForBytesWritten(1000) && flushTimer.elapsed() > 120000)
                {
                    attemptError = true;
                    failureText = QStringLiteral("编码器写入超时：%1").arg(readLog(encLog));
                    break;
                }
            }
            if (attemptError)
                break;
            ++frames;
            if (progress && (frames % 5 == 0 || reportTimer.elapsed() > 500))
            {
                reportTimer.restart();
                progress(int(std::min<qint64>(frames, std::max<qint64>(1, expected))),
                         int(std::max<qint64>(1, expected)),
                         QStringLiteral("正在渲染第 %1 / %2 帧")
                         .arg(frames).arg(expected > 0
                                              ? QString::number(expected)
                                              : QStringLiteral("?")));
            }
        }

        if (cancelled.load())
        {
            failAttempt(QStringLiteral("已取消导出"));
            if (error) *error = QStringLiteral("已取消导出");
            return false;
        }
        if (attemptError)
        {
            failAttempt(failureText);
            failures << QStringLiteral("%1 失败：%2").arg(friendlyEncoder(encoder), failureText);
            continue;
        }
        // ---- 收尾：等解码器正常退出 ----
        if (decoder.state() != QProcess::NotRunning)
            decoder.waitForFinished(60000);
        if (decoder.state() != QProcess::NotRunning)
        {
            failAttempt(QStringLiteral("视频解码超时"));
            failures << QStringLiteral("%1 解码超时").arg(friendlyEncoder(encoder));
            continue;
        }
        if (decoder.exitStatus() != QProcess::NormalExit || decoder.exitCode() != 0)
        {
            const QString log = readLog(decLog);
            failAttempt(QStringLiteral("视频解码失败：%1").arg(log));
            failures << QStringLiteral("%1 解码失败：%2").arg(friendlyEncoder(encoder), log);
            continue;
        }
        // ---- 【关键修复】帧数校验：不足 98% 判为截断，删除残缺文件 ----
        if (expected > 0 && frames < expected * 98 / 100)
        {
            const QString msg = QStringLiteral(
                                    "导出中断：只得到 %1 帧，期望约 %2 帧（视频未导出完整）")
                                .arg(frames).arg(expected);
            failAttempt(msg);
            if (error) *error = msg; // 截断是根因，不再尝试其它编码器
            return false;
        }
        if (frames <= 0)
        {
            failAttempt(QStringLiteral("解码器没有输出任何视频帧"));
            failures << QStringLiteral("%1 没有输出帧").arg(friendlyEncoder(encoder));
            continue;
        }
        // 关闭 stdin，等编码器冲洗。
        encoderProc.closeWriteChannel();
        if (!encoderProc.waitForFinished(1800000))
        {
            const QString msg = QStringLiteral("等待编码器完成超时");
            failAttempt(msg);
            failures << QStringLiteral("%1 编码超时").arg(friendlyEncoder(encoder));
            continue;
        }
        if (encoderProc.exitStatus() != QProcess::NormalExit || encoderProc.exitCode() != 0)
        {
            const QString log = readLog(encLog);
            failAttempt(QStringLiteral("视频编码失败：%1").arg(log));
            failures << QStringLiteral("%1 编码失败：%2").arg(friendlyEncoder(encoder), log);
            continue;
        }
        if (!QFileInfo::exists(tempPath) || QFileInfo(tempPath).size() < 1024)
        {
            failAttempt(QStringLiteral("编码器没有生成有效的输出文件"));
            failures << QStringLiteral("%1 输出为空").arg(friendlyEncoder(encoder));
            continue;
        }
        // ---- 【关键修复】二次探测时长，防封装层异常 ----
        XuMediaInfo produced;
        const double want = double(frames) / double(fps);
        if (XuMedia::probeMedia(tempPath, &produced) && produced.duration > 0.0
            && std::fabs(produced.duration - want) > std::max(0.5, want * 0.015))
        {
            const QString msg = QStringLiteral("导出结果时长异常：%1 秒，应为 %2 秒")
                                .arg(produced.duration, 0, 'f', 2)
                                .arg(want, 0, 'f', 2);
            failAttempt(msg);
            if (error) *error = msg;
            return false;
        }
        // ---- 原子改名；目标同名自动加序号 ----
        const QString target = uniqueOutputPath(outputAbs);
        bool moved = QFile::rename(tempPath, target);
        if (!moved)
        {
            moved = QFile::copy(tempPath, target);
            if (moved)
                QFile::remove(tempPath);
        }
        if (!moved)
        {
            failAttempt(QStringLiteral("无法保存输出文件：%1").arg(target));
            failures << QStringLiteral("%1 保存失败").arg(friendlyEncoder(encoder));
            continue;
        }
        // 成功：返回编码器名与帧数。
        if (encoderUsed) *encoderUsed = friendlyEncoder(encoder);
        if (frameCount) *frameCount = frames;
        if (progress)
            progress(int(frames), int(frames), QStringLiteral("导出完成，共 %1 帧").arg(frames));
        return true;
    }
    // 所有编码器都失败。
    if (error)
        *error = QStringLiteral("所有编码器均失败：\n%1").arg(failures.join(QLatin1Char('\n')));
    removeQuietly(tempPath);
    return false;
}

void XuExportWorker::run()
{
    QString error;
    QString encoder;
    qint64 frames = 0;
    const bool ok = exportSync(m_config, m_cancelled,
                               [this](int current, int total, const QString& message)
                               {
                                   emit progress(current, total, message);
                               },
                               &error, &encoder, &frames);
    if (ok)
    {
        // 成功提示：路径 + 编码器 + 帧数。
        emit finished(true,
                      tr("字符视频已导出：%1\n编码器：%2\n共 %3 帧")
                      .arg(QFileInfo(m_config.outputPath).absoluteFilePath(), encoder)
                      .arg(frames),
                      encoder);
    }
    else
    {
        // 失败提示：把真实原因（含截断校验）交给界面。
        emit finished(false, error, encoder);
    }
}