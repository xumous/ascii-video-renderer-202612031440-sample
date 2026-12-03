#include "xu_main_window.h"
#include "xu_renderer.h"

#include <QApplication>
#include <QFile>
#include <QFileInfo>
#include <QImage>
#include <QTextStream>

#include <cstdio>

// =============================================================================
// 程序入口
// -----------------------------------------------------------------------------
// 正常启动：创建主窗口进入事件循环（APK 双击图标走的就是这条路）。
// 命令行自检：--render / --export-text 用于在桌面上验证“渲染内核与其它语言版本
// 逐像素一致”，这在 Android 上跑不了（没有控制台），但在 Windows 构建里非常有用。
// 用法：
//   程序 --render <输入图片> <输出png> [列数=300] [填充0/1=1]
//   程序 --export-text <输入图片> <输出txt> [列数=300]
// =============================================================================

namespace
{
    // 把一条信息打印到 stderr（桌面上可见，Android 上会进 logcat）。
    void trace(const QString& text)
    {
        // 用 QTextStream 统一换成 UTF-8，避免中文乱码。
        QTextStream err(stderr);
        // 输出并换行。
        err << text << Qt::endl;
    }

    // 命令行自检：渲染一张图片或导出 TXT；返回 0 表示成功。
    int runCommandLine(const QStringList& args)
    {
        // 渲染模式：--render 输入 输出 [列数] [填充]
        const int renderIndex = args.indexOf(QStringLiteral("--render"));
        if (renderIndex >= 0)
        {
            // 必需的两个参数。
            const QString input = args.value(renderIndex + 1);
            const QString output = args.value(renderIndex + 2);
            // 可选参数：列数与是否填充背景。
            const int columns = args.value(renderIndex + 3, QStringLiteral("300")).toInt();
            const bool fill = args.value(renderIndex + 4, QStringLiteral("1")) != QStringLiteral("0");
            // 参数缺失时给出用法。
            if (input.isEmpty() || output.isEmpty())
            {
                trace(QStringLiteral("用法：--render <输入图片> <输出png> [列数] [填充0/1]"));
                return 2;
            }
            // 读取源图片。
            QImage frame(input);
            // 读取失败直接返回错误码，方便脚本判断。
            if (frame.isNull())
            {
                trace(QStringLiteral("无法读取图片：%1").arg(input));
                return 3;
            }
            // 调用渲染内核（与界面、导出完全同一个函数）。
            const QImage art = XuAsciiRenderer::render(frame.convertToFormat(QImage::Format_RGB32),
                                                       columns, fill);
            // 渲染失败。
            if (art.isNull())
            {
                trace(QStringLiteral("渲染失败"));
                return 4;
            }
            // 保存 PNG。
            if (!art.save(output, "PNG"))
            {
                trace(QStringLiteral("保存失败：%1").arg(output));
                return 5;
            }
            // 报告输出尺寸，便于脚本比对。
            trace(QStringLiteral("RENDER OK %1x%2 -> %3")
                  .arg(art.width())
                  .arg(art.height())
                  .arg(output));
            return 0;
        }

        // TXT 模式：--export-text 输入 输出 [列数]
        const int textIndex = args.indexOf(QStringLiteral("--export-text"));
        if (textIndex >= 0)
        {
            // 必需参数。
            const QString input = args.value(textIndex + 1);
            const QString output = args.value(textIndex + 2);
            // 可选列数。
            const int columns = args.value(textIndex + 3, QStringLiteral("300")).toInt();
            // 参数缺失。
            if (input.isEmpty() || output.isEmpty())
            {
                trace(QStringLiteral("用法：--export-text <输入图片> <输出txt> [列数]"));
                return 2;
            }
            // 读取源图片。
            QImage frame(input);
            if (frame.isNull())
            {
                trace(QStringLiteral("无法读取图片：%1").arg(input));
                return 3;
            }
            // 生成字符画文本。
            const QString text = XuAsciiRenderer::textArt(frame.convertToFormat(QImage::Format_RGB32),
                                                          columns);
            // 空文本说明失败。
            if (text.isEmpty())
            {
                trace(QStringLiteral("字符画生成失败"));
                return 4;
            }
            // 写文件（UTF-8，无 BOM）。
            QFile file(output);
            if (!file.open(QIODevice::WriteOnly | QIODevice::Truncate))
            {
                trace(QStringLiteral("无法写入：%1").arg(output));
                return 5;
            }
            file.write(text.toUtf8());
            file.close();
            // 报告行列数。
            trace(QStringLiteral("TEXT OK %1 bytes -> %2").arg(text.size()).arg(output));
            return 0;
        }

        // 没有自检参数时返回 -1 表示“继续走图形界面”。
        return -1;
    }
} // namespace

int main(int argc, char* argv[])
{
    // 创建应用对象；Widgets 程序必须用 QApplication。
    QApplication app(argc, argv);
    // 应用名/组织名，Android 上用于确定数据目录。
    app.setApplicationName(QStringLiteral("XuMouAscii"));
    app.setOrganizationName(QStringLiteral("徐某"));
    // 显示名，部分桌面环境会显示在标题栏。
    app.setApplicationDisplayName(QStringLiteral("徐某 ASCII 字符视频"));
    // 版本号与 CMake 里保持一致。
    app.setApplicationVersion(QStringLiteral("6.0"));

    // 解析命令行自检参数；没有任何自检参数时返回 -1。
    const int cliResult = runCommandLine(QCoreApplication::arguments());
    // 自检模式：直接返回结果，不进入界面。
    if (cliResult >= 0)
        return cliResult;

    // 正常启动：创建主窗口。
    XuMainWindow window;
    // 显示窗口（Android 上会占满屏幕）。
    window.show();
    // 进入事件循环。
    return app.exec();
}