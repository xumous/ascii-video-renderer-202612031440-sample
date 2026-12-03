#include "xu_util.h"

#include "xu_jni.h"

#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QStandardPaths>

namespace XuUtil
{
    QString uniqueFilePath(const QString& dir, const QString& baseName, const QString& ext)
    {
        // 目录不存在时先创建，避免保存时才发现路径无效。
        QDir d(dir);
        // mkpath 会递归创建父目录，已存在时返回 true。
        d.mkpath(QStringLiteral("."));
        // 规范化扩展名：调用方可能传 "png" 也可能传 ".png"，这里统一成 ".png"。
        QString suffix = ext;
        // 去掉可能重复的前导点。
        if (suffix.startsWith(QLatin1Char('.')))
            suffix = suffix.mid(1);
        // 第一个候选名：基础名 + 扩展名。
        QString candidate = d.filePath(baseName + QLatin1Char('.') + suffix);
        // 已存在就依次加 _1、_2……序号；最多尝试 9999 次，防御异常情况下的死循环。
        int index = 0;
        while (QFile::exists(candidate) && index < 9999)
        {
            // 序号自增。
            ++index;
            // 拼出“名字_序号.扩展名”。
            candidate = d.filePath(baseName + QLatin1Char('_') + QString::number(index)
                + QLatin1Char('.') + suffix);
        }
        // 返回可用的绝对路径。
        return candidate;
    }

    QString timestampName(const QString& prefix)
    {
        // 用 yyyyMMdd_HHmmss 格式，既能排序又不会出现非法字符。
        const QString stamp = QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd_HHmmss"));
        // 前缀 + 下划线 + 时间戳。
        return prefix + QLatin1Char('_') + stamp;
    }

    QString humanSize(qint64 bytes)
    {
        // 负数或 0 直接按字节显示，避免出现 “0.0 B” 之外的奇怪结果。
        if (bytes <= 0)
            return QStringLiteral("0 B");
        // 三级单位足够：KB / MB / GB。
        static const char* units[] = {"B", "KB", "MB", "GB"};
        // 以 1024 为进位的浮点值。
        double value = double(bytes);
        // 当前单位下标。
        int unit = 0;
        // 超过 1024 就换下一级单位。
        while (value >= 1024.0 && unit < 3)
        {
            // 除以 1024。
            value /= 1024.0;
            // 单位前进一级。
            ++unit;
        }
        // 字节数不带小数，其余保留一位小数。
        return QStringLiteral("%1 %2").arg(value, 0, 'f', unit == 0 ? 0 : 1).arg(units[unit]);
    }

    QString formatSeconds(double seconds)
    {
        // 负数按 0 处理，避免出现 “-1:-5” 这种脏数据。
        if (seconds < 0)
            seconds = 0;
        // 总毫秒数（四舍五入）。
        const qint64 totalMs = qint64(seconds * 1000.0 + 0.5);
        // 分离分、秒、毫秒。
        const int ms = int(totalMs % 1000);
        const qint64 totalSec = totalMs / 1000;
        const int sec = int(totalSec % 60);
        const qint64 min = totalSec / 60;
        // 输出 mm:ss.s 形式。
        return QStringLiteral("%1:%2.%3")
               .arg(min, 2, 10, QLatin1Char('0'))
               .arg(sec, 2, 10, QLatin1Char('0'))
               .arg(ms / 100, 1, 10, QLatin1Char('0'));
    }

    QString outputDirectory()
    {
#if defined(Q_OS_ANDROID)
        // Android 上优先用“外部私有目录”：/storage/emulated/0/Android/data/<包名>/files
        // 该目录不需要任何存储权限，且可以通过文件管理器/ADB 访问。
        QString dir = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation);
        // 某些机型该路径为空，退回到应用私有目录。
        if (dir.isEmpty())
            dir = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);
        // 在外部私有目录下再建一个醒目子目录，方便用户找导出结果。
        dir = QDir(dir).filePath(QStringLiteral("XyxAscii"));
#else
        // 桌面版（仅用于算法验证）放在“文档/XyxAscii”下。
        QString dir = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
        // 兜底用应用数据目录。
        if (dir.isEmpty())
            dir = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);
        // 子目录名保持一致。
        dir = QDir(dir).filePath(QStringLiteral("XyxAscii"));
#endif
        // 创建目录（已存在时无副作用）。
        QDir().mkpath(dir);
        // 返回绝对路径。
        return dir;
    }

    bool isContentUri(const QString& path)
    {
        // Android 文档选择器返回的是 content:// 开头的 URI，不是文件路径。
        return path.startsWith(QStringLiteral("content://"), Qt::CaseInsensitive);
    }

    QString materializeInput(const QString& pathOrUri, QString* outError)
    {
        // 清理错误输出，避免调用方读到上一次的残留。
        if (outError)
            outError->clear();
        // 普通文件路径直接返回，不做任何拷贝。
        if (!isContentUri(pathOrUri))
            return pathOrUri;
#if defined(Q_OS_ANDROID)
        // content:// 交给 Java 侧用 ContentResolver 读到缓存目录，得到真实路径。
        return XuJni::materializeUri(pathOrUri, outError);
#else
        // 非 Android 平台不该出现 content://，直接报错。
        if (outError)
            *outError = QStringLiteral("当前平台不支持 content:// 路径");
        // 返回空串表示失败。
        return QString();
#endif
    }
} // namespace XuUtil