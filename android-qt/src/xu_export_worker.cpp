#include "xu_export_worker.h"

#include "xu_jni.h"
#include "xu_renderer.h"
#include "xu_util.h"

#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QRandomGenerator>

#include <algorithm>
#include <cmath>

XuExportWorker::XuExportWorker(const XuExportParams& params, QObject* parent)
    : QObject(parent)
      // 拷贝一份参数，避免界面线程后续修改影响导出。
      , m_params(params)
{
    // 构造不做任何耗时操作，真正的活都在 run() 里。
}

void XuExportWorker::requestCancel()
{
    // 原子写，界面线程与导出线程都不需要加锁。
    m_cancelled.store(true);
}

int XuExportWorker::estimateBitrate(int width, int height, int fps, int quality)
{
    // 每像素每帧分配多少比特：流畅 0.08 / 标准 0.14 / 高清 0.22。
    // 这个经验值来自“字符画有大片纯色区域”的特点，比普通视频可以更省码率。
    static const double kBitsPerPixel[3] = {0.08, 0.14, 0.22};
    // 档位裁剪到 0~2，防止外部传越界值。
    const int q = std::clamp(quality, 0, 2);
    // 总码率 = 宽 × 高 × 帧率 × 每像素比特数。
    const double raw = double(width) * double(height) * double(fps) * kBitsPerPixel[q];
    // 下限 400 kbps：太低会出现严重块效应；上限 40 Mbps：手机编码器也吃不下更高。
    return int(std::clamp(raw, 400000.0, 40000000.0));
}

void XuExportWorker::run()
{
    // ---- 第 0 步：基本参数检查 ----
    // 源文件必须存在且可读，否则直接失败。
    if (m_params.inputPath.isEmpty() || !QFileInfo::exists(m_params.inputPath))
    {
        emit finished(false, QStringLiteral("源视频不存在或不可读"), QString());
        return;
    }
    // 目录准备好（目标可能指向不存在的子目录）。
    const QFileInfo outInfo(m_params.outputPath);
    QDir outDir = outInfo.absoluteDir();
    if (!outDir.exists() && !QDir().mkpath(outDir.absolutePath()))
    {
        emit finished(false, QStringLiteral("无法创建输出目录：%1").arg(outDir.absolutePath()),
                      QString());
        return;
    }

    // ---- 第 1 步：探测源视频 ----
    emit progress(0, QStringLiteral("正在读取视频信息…"));
    XuMediaInfo info;
    if (!XuJni::probe(m_params.inputPath, &info))
    {
        emit finished(false, QStringLiteral("读取视频信息失败：%1").arg(info.error), QString());
        return;
    }

    // ---- 第 2 步：按旋转角度算出“显示方向”的宽高，再换算字符行数 ----
    // 竖拍视频的编码宽高是横的，需要交换后才与用户看到的方向一致。
    const bool swapped = (info.rotation == 90 || info.rotation == 270);
    const int dispW = swapped ? info.height : info.width;
    const int dispH = swapped ? info.width : info.height;
    // 列数裁剪到合法范围。
    const int columns = std::clamp(m_params.columns, XuAsciiRenderer::kMinColumns,
                                   XuAsciiRenderer::kMaxColumns);
    // 字符行数：保证字符画与原视频比例一致。
    const int rows = XuAsciiRenderer::rowCount(dispW, dispH, columns);
    if (rows <= 0)
    {
        emit finished(false, QStringLiteral("无法计算字符行数（视频尺寸异常）"), QString());
        return;
    }
    // 字符画的实际像素尺寸（每格 4×8）。
    const int artW = columns * XuAsciiRenderer::kCellWidth;
    const int artH = rows * XuAsciiRenderer::kCellHeight;
    // MediaCodec 的 H.264 编码器要求宽高是 16 的倍数（常见硬编码器约束），
    // 这里向上对齐，多出来的区域由 toNv12 用边缘像素填充，视觉上无感。
    const int encW = (artW + 15) & ~15;
    const int encH = (artH + 15) & ~15;

    // ---- 第 3 步：确定帧率、期望帧数与码率 ----
    // 帧率裁剪到 1~60。
    const int fps = std::clamp(m_params.fps, 1, 60);
    // 期望帧数 = 时长(秒) × 帧率；用 64 位整数，长视频不溢出。
    const qint64 expectedFrames = qint64(std::llround(double(info.durationMs) / 1000.0 * fps));
    if (expectedFrames <= 0)
    {
        emit finished(false, QStringLiteral("视频时长无效，无法计算帧数"), QString());
        return;
    }
    // 码率按档位估算。
    const int bitrate = estimateBitrate(encW, encH, fps, m_params.quality);
    // 是否真的需要封装音频：用户勾选了且源视频确实有音频。
    const bool withAudio = m_params.keepAudio && info.hasAudio;

    // ---- 第 4 步：准备临时文件与最终文件名 ----
    // 最终文件名：去掉原扩展名，加 _字符画 后缀，扩展名固定 mp4。
    QString baseName = outInfo.completeBaseName();
    if (baseName.isEmpty())
        baseName = QStringLiteral("字符视频");
    // 同名自动追加 _1/_2，绝不覆盖已有文件（长视频修复要求之一）。
    const QString finalPath = XuUtil::uniqueFilePath(outDir.absolutePath(),
                                                     baseName + QStringLiteral("_ascii"),
                                                     QStringLiteral("mp4"));
    // 临时文件放在同一目录，保证最后的 rename 是同一分区内的原子操作。
    // 文件名以点开头 + 随机码，避免被相册扫描到，也避免与正式文件冲突。
    const QString tempPath = outDir.filePath(
        QStringLiteral(".%1-ascii-%2.mp4")
        .arg(baseName)
        .arg(QRandomGenerator::global()->generate(), 8, 16, QLatin1Char('0')));

    // 小工具：删除临时文件并发出失败结果，避免每条失败分支都重复四行代码。
    auto failAndCleanup = [&](const QString& message)
    {
        // 先删临时文件（不存在时 QFile::remove 返回 false，无需在意）。
        QFile::remove(tempPath);
        // 发出失败结果。
        emit finished(false, message, QString());
    };

    // ---- 第 5 步：打开取帧器与编码器 ----
    emit progress(1, QStringLiteral("正在初始化解码器…"));
    XuFrameGrabber grabber;
    QString error;
    if (!grabber.open(m_params.inputPath, &error))
    {
        failAndCleanup(QStringLiteral("初始化取帧器失败：%1").arg(error));
        return;
    }
    // 取消检查点：初始化可能耗时几秒，用户此刻取消也要立刻响应。
    if (m_cancelled.load())
    {
        grabber.close();
        failAndCleanup(QStringLiteral("已取消导出"));
        return;
    }
    emit progress(2, QStringLiteral("正在初始化 H.264 编码器…"));
    XuMp4Encoder encoder;
    if (!encoder.open(tempPath, encW, encH, fps, bitrate,
                      withAudio ? m_params.inputPath : QString(), &error))
    {
        grabber.close();
        failAndCleanup(QStringLiteral("初始化编码器失败：%1").arg(error));
        return;
    }

    // ---- 第 6 步：逐帧渲染 + 编码（流式，不缓存整段视频）----
    // 实际成功送入编码器的帧数（64 位）。
    qint64 pushed = 0;
    // 取帧失败的位置，用于错误说明。
    qint64 failedAtFrame = -1;
    // 上一次上报的百分比，避免同一百分比重复刷新界面。
    int lastPercent = -1;
    // 遍历每一个输出帧。
    for (qint64 i = 0; i < expectedFrames; ++i)
    {
        // 每帧都检查取消标志，最长延迟一帧。
        if (m_cancelled.load())
            break;
        // 该帧对应的时间戳（微秒）：i × 1e6 / fps。
        const qint64 timeUs = i * 1000000LL / fps;
        // 从源视频精确取该时间点的帧，并直接缩放到“列×行”网格尺寸。
        QImage grid = grabber.grab(timeUs, columns, rows, info.rotation, &error);
        // 取不到帧说明已经到末尾或解码失败。
        if (grid.isNull())
        {
            failedAtFrame = i;
            break;
        }
        // 用与预览完全相同的引擎把网格渲染成字符画（保证所见即所得）。
        QImage art = XuAsciiRenderer::renderGrid(grid, columns, rows,
                                                 m_params.fillBackground);
        // 渲染失败（内存不足等）同样算中断。
        if (art.isNull())
        {
            failedAtFrame = i;
            error = QStringLiteral("字符画渲染失败");
            break;
        }
        // 转成编码器要的 NV12；尺寸按 16 对齐后的 encW×encH（边缘复制填充）。
        const QByteArray nv12 = XuAsciiRenderer::toNv12(art, encW, encH);
        // NV12 为空说明内存不足。
        if (nv12.isEmpty())
        {
            failedAtFrame = i;
            error = QStringLiteral("帧缓冲分配失败");
            break;
        }
        // 送入编码器；时间戳用微秒，MediaCodec 以 pts 决定每帧播放时刻。
        if (!encoder.pushFrame(nv12, timeUs, &error))
        {
            failedAtFrame = i;
            break;
        }
        // 计数自增。
        ++pushed;
        // 计算进度百分比（编码占 2%~96%，留出收尾时间）。
        const int percent = 2 + int((i + 1) * 94 / std::max<qint64>(1, expectedFrames));
        // 百分比变化时才发信号，减少界面刷新次数（手机上很重要）。
        if (percent != lastPercent)
        {
            lastPercent = percent;
            emit progress(percent, QStringLiteral("正在编码字符视频 %1/%2 帧")
                                   .arg(i + 1)
                                   .arg(expectedFrames));
        }
    }

    // ---- 第 7 步：取消处理 ----
    if (m_cancelled.load())
    {
        // 立刻释放编码器（内部停止 MediaCodec/MediaMuxer）。
        encoder.abort();
        // 释放取帧器。
        grabber.close();
        // 删除半成品并回报“已取消”。
        failAndCleanup(QStringLiteral("已取消导出（半成品文件已删除）"));
        return;
    }

    // ---- 第 8 步：帧数校验（长视频修复的核心）----
    // 允许 2% 的丢帧（最后一帧时间戳微调、源视频时长元数据不准等），
    // 低于 98% 一律判为“导出中断”，绝不报告完成。
    const qint64 minimumFrames = qint64(std::floor(double(expectedFrames) * 0.98));
    if (failedAtFrame >= 0 || pushed < minimumFrames)
    {
        // 释放编码器与取帧器。
        encoder.abort();
        grabber.close();
        // 拼出可读的中断原因。
        const QString reason = failedAtFrame >= 0
                                   ? QStringLiteral("导出中断：第 %1 帧取帧/编码失败（%2）").arg(failedAtFrame).arg(error)
                                   : QStringLiteral("导出中断：只完成 %1/%2 帧（低于 98% 校验线）")
                                     .arg(pushed)
                                     .arg(expectedFrames);
        // 删除半成品并回报失败。
        failAndCleanup(reason);
        return;
    }
    // 取帧器用完即释放，尽早归还 Native 解码资源。
    grabber.close();

    // ---- 第 9 步：收尾编码（冲刷编码器 + 写剩余音频 + 关闭封装器）----
    emit progress(96, QStringLiteral("正在封装 MP4…"));
    qint64 writtenFrames = 0;
    if (!encoder.finish(&writtenFrames, &error))
    {
        failAndCleanup(QStringLiteral("封装 MP4 失败：%1").arg(error));
        return;
    }
    // 封装器报告的实际写入帧数也要达到 98% 校验线。
    if (writtenFrames < minimumFrames)
    {
        failAndCleanup(QStringLiteral("导出中断：封装器只写入 %1/%2 帧")
                       .arg(writtenFrames)
                       .arg(expectedFrames));
        return;
    }

    // ---- 第 10 步：产物时长复核（容差 1.5%）----
    emit progress(98, QStringLiteral("正在校验输出文件…"));
    XuMediaInfo outInfoProbe;
    if (!XuJni::probe(tempPath, &outInfoProbe))
    {
        failAndCleanup(QStringLiteral("导出失败：产物无法读取（%1）").arg(outInfoProbe.error));
        return;
    }
    // 源时长与产物时长差异百分比。
    const double srcSec = double(info.durationMs) / 1000.0;
    const double outSec = double(outInfoProbe.durationMs) / 1000.0;
    // 源时长有效时才比对（有些容器的时长不可靠）。
    if (srcSec > 1.0)
    {
        // 相对误差。
        const double diffRatio = std::fabs(outSec - srcSec) / srcSec;
        // 超过 1.5% 视为导出不完整。
        if (diffRatio > 0.015)
        {
            failAndCleanup(QStringLiteral("导出失败：产物时长 %1s 与源 %2s 不一致（超过 1.5% 容差）")
                           .arg(outSec, 0, 'f', 2)
                           .arg(srcSec, 0, 'f', 2));
            return;
        }
    }

    // ---- 第 11 步：原子改名 ----
    // 目标文件理论上已被 uniqueFilePath 保证不存在，这里再防御一次。
    QFile::remove(finalPath);
    if (!QFile::rename(tempPath, finalPath))
    {
        // 改名失败（跨分区/权限）时退化为复制 + 删除。
        if (!QFile::copy(tempPath, finalPath))
        {
            failAndCleanup(QStringLiteral("导出失败：无法写入最终文件"));
            return;
        }
        // 复制成功后再删临时文件。
        QFile::remove(tempPath);
    }

    // ---- 第 12 步：报告成功 ----
    // 文件大小用于提示。
    const qint64 size = QFileInfo(finalPath).size();
    // 组装完成信息。
    const QString message = QStringLiteral("导出完成：%1×%2 · %3 帧 · %4 · 时长 %5s")
                            .arg(encW)
                            .arg(encH)
                            .arg(writtenFrames)
                            .arg(XuUtil::humanSize(size))
                            .arg(outSec, 0, 'f', 1);
    // 进度拉满。
    emit progress(100, message);
    // 发出成功结果与最终路径。
    emit finished(true, message, finalPath);
}