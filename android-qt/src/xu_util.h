#ifndef XU_UTIL_H
#define XU_UTIL_H

// =============================================================================
// 通用工具：唯一文件名、可读大小、导出目录、content:// 落地。
// 这些小函数被界面层与导出线程共用，集中放置避免重复实现。
// =============================================================================

#include <QString>

namespace XuUtil
{
    // 在 dir 下为 baseName+ext 找一个“不覆盖已有文件”的名字：
    // 依次尝试 名字.ext、名字_1.ext、名字_2.ext…… 这也是长视频修复要求的一部分。
    QString uniqueFilePath(const QString& dir, const QString& baseName, const QString& ext);

    // 生成带时间戳的默认文件名，例：字符视频_20261202_1530。
    QString timestampName(const QString& prefix);

    // 把字节数格式化成“12.3 MB”这种可读文本，用于状态栏与导出对话框。
    QString humanSize(qint64 bytes);

    // 把秒数格式化成“01:23.4”，用于显示视频时长/导出耗时。
    QString formatSeconds(double seconds);

    // 返回 APK 沙盒内的导出目录（Android 上是外部私有目录，其它平台是“文档”目录）。
    // 首次调用会自动创建目录；失败返回空串。
    QString outputDirectory();

    // 判断路径是否为 Android 的 content:// 内容 URI。
    bool isContentUri(const QString& path);

    // 把 content:// URI 落地成真实文件路径（Android 专用；其它平台原样返回）。
    // 失败返回空串，并写 outError。
    QString materializeInput(const QString& pathOrUri, QString* outError);
} // namespace XuUtil

#endif // XU_UTIL_H