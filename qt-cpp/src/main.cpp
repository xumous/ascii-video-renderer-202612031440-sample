#include "xuascii.h"
#include "xuexport.h"
#include "xumainwindow.h"
#include "xumedia.h"

#include <QApplication>
#include <QCoreApplication>
#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QImage>
#include <QProcess>
#include <QTextStream>
#include <QTimer>

#include <atomic>
#include <cmath>
#include <memory>

#ifdef Q_OS_WIN
// 宽字符命令行解析，保证中文路径参数不乱码。
#include <windows.h>
#include <shellapi.h>
#endif

#ifdef QT_STATIC
// 静态 Qt 必须显式导入平台/图片/样式插件，否则运行时报“could not find platform plugin”。
#include <QtPlugin>
Q_IMPORT_PLUGIN (QWindowsIntegrationPlugin)
Q_IMPORT_PLUGIN (QGifPlugin)
Q_IMPORT_PLUGIN (QICOPlugin)
Q_IMPORT_PLUGIN (QJpegPlugin)
Q_IMPORT_PLUGIN (QModernWindowsStylePlugin)
#endif

namespace
{
    // 输出错误到 stderr。
    void err(const QString& text)
    {
        QTextStream(stderr) << text << Qt::endl;
    }

    // 生成一张渐变测试图（自检用，不依赖外部素材）。
    QImage makeTestImage(int w, int h)
    {
        QImage image(w, h, QImage::Format_RGB32);
        for (int y = 0; y < h; ++y)
        {
            for (int x = 0; x < w; ++x)
            {
                const int r = x * 255 / std::max(1, w - 1);
                const int g = y * 255 / std::max(1, h - 1);
                const int b = (r + g) / 2;
                image.setPixel(x, y, qRgb(r, g, b));
            }
        }
        return image;
    }

    // 运行命令并等待结束（自检生成测试视频用）。
    bool runProcess(const QString& program, const QStringList& args)
    {
        QProcess p;
        p.setProgram(program);
        p.setArguments(args);
#ifdef Q_OS_WIN
        p.setCreateProcessArgumentsModifier([](QProcess::CreateProcessArguments* a)
        {
            a->flags |= 0x08000000; // CREATE_NO_WINDOW
        });
#endif
        p.start();
        if (!p.waitForStarted(5000))
            return false;
        p.waitForFinished(120000);
        return p.exitStatus() == QProcess::NormalExit && p.exitCode() == 0;
    }

    // 自检：渲染、TXT、长视频/短音频导出、防覆盖。
    int selftest()
    {
        QTextStream(stdout) << "== 徐某 ASCII 自检开始 ==" << Qt::endl;
        const QImage test = makeTestImage(640, 360);
        const QImage art = XuAscii::render(test, 120);
        const int rows = XuAscii::rowCount(640, 360, 120);
        if (art.width() != 120 * 4 || art.height() != rows * 8)
        {
            err("渲染尺寸不正确");
            return 1;
        }
        QTextStream(stdout) << "[ok] 渲染 " << art.width() << "x" << art.height()
            << "（120 列 × " << rows << " 行）" << Qt::endl;
        const QString text = XuAscii::textArt(test, 80);
        if (text.count(QLatin1Char('\n')) != XuAscii::rowCount(640, 360, 80))
        {
            err("TXT 行数不正确");
            return 1;
        }
        QTextStream(stdout) << "[ok] TXT " << text.size() << " 字符" << Qt::endl;

        const QString ffmpeg = XuMedia::findFfmpeg();
        if (ffmpeg.isEmpty())
        {
            QTextStream(stdout) << "[warn] 未找到 ffmpeg，跳过导出自检" << Qt::endl;
            return 0;
        }
        // 4 秒视频 + 1 秒音频：导出的成品必须约 4 秒，验证 -shortest 截断修复。
        const QString dir = QDir::tempPath();
        const QString src = dir + QStringLiteral("/xu-long.mp4");
        const QString out = dir + QStringLiteral("/xu-out.mp4");
        QFile::remove(src);
        QFile::remove(out);
        if (!runProcess(ffmpeg, {
                            QStringLiteral("-hide_banner"), QStringLiteral("-v"),
                            QStringLiteral("error"), QStringLiteral("-y"),
                            QStringLiteral("-f"), QStringLiteral("lavfi"),
                            QStringLiteral("-i"), QStringLiteral("testsrc2=size=320x240:rate=10:duration=4"),
                            QStringLiteral("-f"), QStringLiteral("lavfi"),
                            QStringLiteral("-i"), QStringLiteral("sine=frequency=440:duration=1"),
                            QStringLiteral("-map"), QStringLiteral("0:v:0"),
                            QStringLiteral("-map"), QStringLiteral("1:a:0"),
                            QStringLiteral("-c:v"), QStringLiteral("libx264"),
                            QStringLiteral("-pix_fmt"), QStringLiteral("yuv420p"),
                            QStringLiteral("-c:a"), QStringLiteral("aac"), src
                        }))
        {
            QTextStream(stdout) << "[warn] 生成测试视频失败，跳过导出自检" << Qt::endl;
            return 0;
        }
        XuMediaInfo srcInfo;
        if (!XuMedia::probeMedia(src, &srcInfo) || srcInfo.width != 320 || !srcInfo.hasAudio)
        {
            err("测试视频信息异常");
            return 1;
        }
        XuExportConfig cfg;
        cfg.inputPath = src;
        cfg.outputPath = out;
        cfg.columns = 80;
        cfg.fps = 10;
        cfg.quality = 2;
        cfg.encoderPreference = QStringLiteral("cpu");
        std::atomic<bool> cancelled{false};
        QString error;
        QString encoder;
        qint64 frames = 0;
        if (!XuExportWorker::exportSync(cfg, cancelled, [](int, int, const QString&)
                                        {
                                        }, &error,
                                        &encoder, &frames))
        {
            err("导出自检失败：" + error);
            return 1;
        }
        XuMediaInfo produced;
        if (!XuMedia::probeMedia(out, &produced) || std::fabs(produced.duration - 4.0) > 0.5)
        {
            err(QStringLiteral("导出时长异常：%1").arg(produced.duration));
            return 1;
        }
        QTextStream(stdout) << "[ok] 长视频/短音频导出 " << produced.duration
            << "s，" << frames << " 帧，编码器 " << encoder << Qt::endl;
        // 同名再导出一次，必须生成 _1，绝不覆盖。
        if (!XuExportWorker::exportSync(cfg, cancelled, [](int, int, const QString&)
                                        {
                                        }, &error,
                                        &encoder, &frames))
        {
            err("第二次导出自检失败：" + error);
            return 1;
        }
        const QFileInfo fi(out);
        const QString alt = fi.absolutePath() + QLatin1Char('/') + fi.completeBaseName()
            + QStringLiteral("_1.") + fi.suffix();
        if (!QFileInfo::exists(out) || !QFileInfo::exists(alt))
        {
            err("同名导出没有生成 _1 文件");
            return 1;
        }
        QTextStream(stdout) << "[ok] 同名导出自动改名为 _1，未覆盖旧文件" << Qt::endl;
        QTextStream(stdout) << "== 自检全部通过 ==" << Qt::endl;
        return 0;
    }
} // namespace

int main(int argc, char* argv[])
{
    // 先解析命令行，再决定创建 QCoreApplication（无界面）还是 QApplication（界面）。
    // 为什么不用 QCoreApplication::arguments()：QApplication 还没创建，而且必须在
    // 创建任何 QProcess 之前有一个应用实例，否则 waitForFinished 会一直阻塞。
    QStringList cli;
#ifdef Q_OS_WIN
    int wideCount = 0;
    LPWSTR* wideArgs = CommandLineToArgvW(GetCommandLineW(), &wideCount);
    for (int i = 1; i < wideCount; ++i)
        cli << QString::fromWCharArray(wideArgs[i]);
    if (wideArgs)
        LocalFree(wideArgs);
#else
    for (int i = 1; i < argc; ++i)
        cli << QString::fromLocal8Bit(argv[i]);
#endif

    // 判断是否需要图形界面：纯命令行模式只需 QCoreApplication。
    const bool uiSnapshot = cli.contains(QStringLiteral("--ui-snapshot"));
    const bool cliMode = cli.contains(QStringLiteral("--selftest"))
        || cli.contains(QStringLiteral("--render"))
        || cli.contains(QStringLiteral("--export-text"))
        || cli.contains(QStringLiteral("--probe"))
        || cli.contains(QStringLiteral("--export-video"));
    // 命令行模式创建无界面应用实例；生命周期覆盖整个 main。
    std::unique_ptr<QCoreApplication> coreApp;
    if (cliMode && !uiSnapshot)
        coreApp.reset(new QCoreApplication(argc, argv));

    // ---- 自检 ----
    if (cli.contains(QStringLiteral("--selftest")))
        return selftest();

    // ---- 图片渲染 ----
    if (cli.contains(QStringLiteral("--render")))
    {
        const QStringList a = cli.mid(cli.indexOf(QStringLiteral("--render")) + 1);
        if (a.size() < 2)
        {
            err("用法：--render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]");
            return 2;
        }
        const int columns = a.size() > 2 ? a[2].toInt() : 300;
        const int cw = a.size() > 3 ? a[3].toInt() : XuAscii::kCellWidth;
        const int ch = a.size() > 4 ? a[4].toInt() : XuAscii::kCellHeight;
        const bool fill = a.size() > 5 ? a[5] != QStringLiteral("0") : true;
        const QImage src(a[0]);
        if (src.isNull())
        {
            err("无法读取图片：" + a[0]);
            return 2;
        }
        const QImage art = XuAscii::render(src, columns, cw, ch, fill);
        if (art.isNull() || !art.save(a[1]))
        {
            err("渲染或保存失败：" + a[1]);
            return 3;
        }
        QTextStream(stdout) << "rendered " << a[1] << " " << art.width() << "x"
            << art.height() << Qt::endl;
        return 0;
    }

    // ---- 导出 TXT ----
    if (cli.contains(QStringLiteral("--export-text")))
    {
        const QStringList a = cli.mid(cli.indexOf(QStringLiteral("--export-text")) + 1);
        if (a.size() < 2)
        {
            err("用法：--export-text 输入图片 输出txt [列数]");
            return 2;
        }
        const QImage src(a[0]);
        if (src.isNull())
        {
            err("无法读取图片：" + a[0]);
            return 2;
        }
        const QString text = XuAscii::textArt(src, a.size() > 2 ? a[2].toInt() : 300);
        QFile f(a[1]);
        if (text.isEmpty() || !f.open(QIODevice::WriteOnly | QIODevice::Truncate))
        {
            err("导出 TXT 失败：" + a[1]);
            return 3;
        }
        const QByteArray bytes = text.toUtf8();
        if (f.write(bytes) != bytes.size())
        {
            f.close();
            err("写入不完整：" + a[1]);
            return 3;
        }
        f.close();
        QTextStream(stdout) << "exported " << a[1] << " (" << text.size() << " chars)" << Qt::endl;
        return 0;
    }

    // ---- 探测媒体 ----
    if (cli.contains(QStringLiteral("--probe")))
    {
        const QStringList a = cli.mid(cli.indexOf(QStringLiteral("--probe")) + 1);
        if (a.isEmpty())
        {
            err("用法：--probe 输入视频");
            return 2;
        }
        XuMediaInfo info;
        if (!XuMedia::probeMedia(a[0], &info))
        {
            err("读取视频信息失败：" + info.error);
            return 5;
        }
        QTextStream(stdout) << "video " << info.width << "x" << info.height
            << " duration=" << info.duration
            << " audio=" << (info.hasAudio ? 1 : 0) << Qt::endl;
        return 0;
    }

    // ---- 导出视频 ----
    if (cli.contains(QStringLiteral("--export-video")))
    {
        const QStringList a = cli.mid(cli.indexOf(QStringLiteral("--export-video")) + 1);
        if (a.size() < 2)
        {
            err("用法：--export-video 输入 输出 [列数] [帧率] [编码器] [h264|hevc] "
                "[质量0-2] [填充0/1] [mp4|mkv]");
            return 2;
        }
        XuExportConfig cfg;
        cfg.inputPath = a[0];
        cfg.outputPath = a[1];
        cfg.columns = a.size() > 2 ? a[2].toInt() : 300;
        cfg.fps = a.size() > 3 ? a[3].toInt() : 24;
        cfg.encoderPreference = a.size() > 4 ? a[4] : QStringLiteral("auto");
        cfg.hevc = a.size() > 5 && a[5].compare(QStringLiteral("hevc"), Qt::CaseInsensitive) == 0;
        cfg.quality = a.size() > 6 ? a[6].toInt() : 1;
        cfg.fillBackground = a.size() > 7 ? a[7] != QStringLiteral("0") : true;
        cfg.matroska = a.size() > 8 && a[8].compare(QStringLiteral("mkv"), Qt::CaseInsensitive) == 0;
        cfg.includeAudio = true;
        if (XuMedia::findFfmpeg().isEmpty())
        {
            err("未找到 ffmpeg");
            return 4;
        }
        std::atomic<bool> cancelled{false};
        QString error;
        QString encoder;
        qint64 frames = 0;
        if (!XuExportWorker::exportSync(cfg, cancelled,
                                        [](int, int, const QString& msg)
                                        {
                                            QTextStream(stdout) << msg << Qt::endl;
                                        },
                                        &error, &encoder, &frames))
        {
            err("导出失败：" + error);
            return 4;
        }
        QTextStream(stdout) << "exported " << cfg.outputPath << " encoder=" << encoder
            << " frames=" << frames << Qt::endl;
        return 0;
    }

    // ---- 无界面截图（用于自动化核对界面）----
    if (cli.contains(QStringLiteral("--ui-snapshot")))
    {
        const QStringList a = cli.mid(cli.indexOf(QStringLiteral("--ui-snapshot")) + 1);
        if (a.isEmpty())
        {
            err("用法：--ui-snapshot 输入图片 输出png [列数]");
            return 2;
        }
        QApplication app(argc, argv);
        XuMainWindow window;
        window.resize(1500, 900);
        window.loadStillImage(a[0]);
        if (a.size() > 2)
            window.setCharacterLayout(a[2].toInt());
        window.show();
        const QString output = a.size() > 1 ? a[1] : QStringLiteral("ui.png");
        QTimer::singleShot(800, &window, [&window, output]()
        {
            window.grab().save(output);
            qApp->quit();
        });
        return app.exec();
    }

    // ---- 默认：图形界面 ----
    QGuiApplication::setHighDpiScaleFactorRoundingPolicy(
        Qt::HighDpiScaleFactorRoundingPolicy::PassThrough);
    QApplication app(argc, argv);
    app.setOrganizationName(QStringLiteral("XuMou"));
    app.setApplicationName(QStringLiteral("XyxAsciiVideo"));
    XuMainWindow window;
    window.show();
    // 命令行带文件路径时直接打开。
    if (cli.size() > 0 && !cli[0].startsWith(QLatin1Char('-')))
        window.openVideoFile(cli[0]);
    return app.exec();
}