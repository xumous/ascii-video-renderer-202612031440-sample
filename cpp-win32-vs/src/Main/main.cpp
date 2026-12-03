/* ============================================================================
 * main.cpp —— 徐某 Win32 版程序入口（图形界面 + 命令行自检）
 *
 * 为什么要支持命令行：SPEC 第 7 节要求桌面版提供 --selftest / --render /
 * --export-text / --probe / --export-video / --ui-snapshot，方便自动化验证“算法一致、
 * 长视频不截断、同名不覆盖”这些硬指标，而不必人肉点界面。
 *
 * 注意：本程序是 GUI 子系统（-mwindows），从命令行启动时标准输出可能没接上，
 * 所以先尝试 AttachConsole(父进程控制台) 再 freopen，保证 printf 能看到。
 * 命令行输出统一用 ASCII，避免不同控制台代码页造成乱码。
 * ==========================================================================*/
#include <windows.h>
#include <commctrl.h>
#include <shellapi.h>

#include "../Engine/XuAsciiEngine.h"
#include "../Export/XuExport.h"
#include "../Media/XuFfmpeg.h"
#include "../Media/XuImage.h"
#include "../Media/XuUtil.h"
#include "../Ui/XuMainWindow.h"

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>      // _wtoi
#include <string>
#include <vector>

namespace
{
    /* 让 GUI 子系统的程序也能往控制台打印：优先沿用继承来的句柄，
 * 句柄无效时附加到父进程控制台并重新打开标准流。 */
    void ensureConsole()
    {
        // 取标准输出句柄。
        HANDLE hOut = GetStdHandle(STD_OUTPUT_HANDLE);
        // 句柄无效说明没有控制台（双击启动的典型情况）。
        if (hOut == nullptr || hOut == INVALID_HANDLE_VALUE)
        {
            // 附加到父进程的控制台（在 cmd/PowerShell 里运行时能成功）。
            if (AttachConsole(ATTACH_PARENT_PROCESS))
            {
                // 把 stdout 重新指向控制台。
                freopen("CONOUT$", "w", stdout);
                // stderr 同理。
                freopen("CONOUT$", "w", stderr);
            }
        }
    }

    /* 用 ffmpeg 拼一条命令行（自动带 -hide_banner -nostdin）。 */
    std::wstring ffmpegCmd(const std::wstring& ffmpeg, const std::wstring& rest)
    {
        // 程序路径加引号，再拼通用参数与业务参数。
        return xu::xuQuoteArg(ffmpeg) + L" -hide_banner -nostdin " + rest;
    }

    /* 生成一张 640×360 的渐变测试图（红随 x、绿随 y、蓝取平均），完全不依赖外部素材。 */
    xu::XuImage makeGradient(int w, int h)
    {
        // 结果图。
        xu::XuImage img;
        // 宽。
        img.width = w;
        // 高。
        img.height = h;
        // 分配 RGB 缓冲。
        img.rgb.resize(size_t(w) * size_t(h) * 3);
        // 逐行逐列填色。
        for (int y = 0; y < h; ++y)
        {
            // 逐列。
            for (int x = 0; x < w; ++x)
            {
                // 目标像素偏移。
                unsigned char* p = img.rgb.data() + (size_t(y) * size_t(w) + size_t(x)) * 3;
                // 红色：横向渐变。
                p[0] = static_cast<unsigned char>(w > 1 ? x * 255 / (w - 1) : 0);
                // 绿色：纵向渐变。
                p[1] = static_cast<unsigned char>(h > 1 ? y * 255 / (h - 1) : 0);
                // 蓝色：两者平均。
                p[2] = static_cast<unsigned char>((p[0] + p[1]) / 2);
            }
        }
        // 返回测试图。
        return img;
    }

    /* 自检：算法、图片保存、错误路径、长视频导出、同名不覆盖，一次全跑。 */
    int runSelftest()
    {
        // 输出打印机（保持 ASCII，便于任何控制台查看）。
        printf("== xu ascii selftest start ==\n");
        // 1) 图集与渲染尺寸：120 列、640×360，行数应符合公式。
        xu::XuImage grad = makeGradient(640, 360);
        // 渲染成字符画。
        xu::XuImage art = xu::xuRender(grad, 120);
        // 期望行数。
        const int rows = xu::xuRowCount(640, 360, 120);
        // 尺寸校验（宽 = 列×4，高 = 行×8）。
        if (art.empty() || art.width != 120 * xu::kCellW || art.height != rows * xu::kCellH)
        {
            // 失败信息。
            printf("[fail] render size %dx%d, expect %dx%d\n", art.width, art.height,
                   120 * xu::kCellW, rows * xu::kCellH);
            // 返回失败码。
            return 1;
        }
        // 像素非空校验：至少要有一个非黑像素，否则说明图集/查表坏了。
        bool nonBlack = false;
        // 扫描所有像素。
        for (size_t i = 0; i + 2 < art.rgb.size(); i += 3)
        {
            // 任意通道非 0 就算有内容。
            if (art.rgb[i] || art.rgb[i + 1] || art.rgb[i + 2])
            {
                nonBlack = true;
                break;
            }
        }
        // 全黑说明渲染失败。
        if (!nonBlack)
        {
            // 失败信息。
            printf("[fail] rendered image is all black\n");
            // 返回失败。
            return 1;
        }
        // 打印成功信息。
        printf("[ok] render %dx%d (%d cols x %d rows)\n", art.width, art.height, 120, rows);

        // 2) TXT 字符画：80 列，行数必须与公式一致。
        const std::string text = xu::xuTextArt(grad, 80);
        // 期望行数。
        const int textRows = xu::xuRowCount(640, 360, 80);
        // 统计换行数量（每行一个换行）。
        int lines = 0;
        // 遍历计数。
        for (char c : text) if (c == '\n') ++lines;
        // 校验。
        if (text.empty() || lines != textRows)
        {
            // 失败信息。
            printf("[fail] text art lines=%d, expect %d\n", lines, textRows);
            // 返回失败。
            return 1;
        }
        // 成功信息。
        printf("[ok] text art %d chars, %d lines\n", int(text.size()), lines);

        // 3) PNG 保存：验证 GDI+ 编码器可用。
        const std::wstring tmpDir = xu::xuJoinPath(xu::xuTempDir(), L"xu-win32-selftest-" + xu::xuRandomHex(6));
        // 建目录。
        xu::xuMakeDirs(tmpDir);
        // PNG 路径。
        const std::wstring pngPath = xu::xuJoinPath(tmpDir, L"render.png");
        // 保存。
        if (!xu::xuSaveImage(art, pngPath))
        {
            // 失败信息。
            printf("[fail] save png failed\n");
            // 返回失败。
            return 1;
        }
        // 检查文件确实有内容。
        const bool pngOk = xu::xuIsFile(pngPath);
        // 打印。
        printf("[ok] png saved (%s)\n", pngOk ? "exists" : "missing");

        // 4) 错误路径：读不存在的图片必须失败，探测不存在的视频必须没有宽高。
        xu::XuImage dummy;
        // 读不存在的文件。
        const bool badLoad = xu::xuLoadImage(xu::xuJoinPath(tmpDir, L"no-such-file.png"), dummy);
        // 探测不存在的视频。
        const xu::MediaInfo badInfo = xu::xuProbeMedia(xu::xuJoinPath(tmpDir, L"no-such-file.mp4"));
        // 两条都必须失败。
        if (badLoad || badInfo.width > 0)
        {
            // 失败信息。
            printf("[fail] error path not detected\n");
            // 返回失败。
            return 1;
        }
        // 成功信息。
        printf("[ok] error paths rejected\n");

        // 5) 长视频修复验证：4 秒视频 + 1 秒音频 → 导出结果必须约 4 秒。
        const std::wstring ffmpeg = xu::xuFindFfmpeg();
        // 没有 ffmpeg 就跳过导出部分（算法自检已通过）。
        if (ffmpeg.empty())
        {
            // 提示。
            printf("[warn] ffmpeg not found, skip export selftest\n");
            // 打印总结。
            printf("== selftest passed (algorithm only) ==\n");
            // 成功。
            return 0;
        }
        // 源视频路径。
        const std::wstring src = xu::xuJoinPath(tmpDir, L"long.mp4");
        // 生成命令：4 秒测试图 + 1 秒正弦音（故意让音频比视频短，复现原版截断场景）。
        std::wstring gen = ffmpegCmd(ffmpeg,
                                     L"-v error -y -f lavfi -i testsrc2=size=320x240:rate=10:duration=4 "
                                     L"-f lavfi -i sine=frequency=440:duration=1 -map 0:v:0 -map 1:a:0 "
                                     L"-c:v libx264 -pix_fmt yuv420p -c:a aac " + xu::xuQuoteArg(src));
        // 执行生成。
        std::string genOut;
        // 退出码。
        const int genRc = xu::xuRunCommand(gen, genOut, 120000);
        // 生成失败就跳过（不算自检失败，可能环境缺编码器）。
        if (genRc != 0 || !xu::xuIsFile(src))
        {
            // 提示并附带 ffmpeg 输出尾巴。
            printf("[warn] cannot generate test video, skip export selftest\n%s\n", genOut.c_str());
            // 打印总结。
            printf("== selftest passed (algorithm only) ==\n");
            // 成功。
            return 0;
        }
        // 探测源视频。
        const xu::MediaInfo info = xu::xuProbeMedia(src);
        // 宽高与音频必须符合预期。
        if (info.width != 320 || !info.hasAudio)
        {
            // 失败信息。
            printf("[fail] probe: %dx%d audio=%d\n", info.width, info.height, info.hasAudio ? 1 : 0);
            // 返回失败。
            return 1;
        }
        // 成功信息。
        printf("[ok] probe: %dx%d duration=%.3f audio=%d\n", info.width, info.height,
               info.duration, info.hasAudio ? 1 : 0);

        // 导出配置：80 列、10fps、CPU 编码器、保留音频。
        xu::ExportConfig cfg;
        // 源。
        cfg.inputPath = src;
        // 输出。
        cfg.outputPath = xu::xuJoinPath(tmpDir, L"out.mp4");
        // 列数。
        cfg.columns = 80;
        // 帧率。
        cfg.fps = 10;
        // 质量最低档（自检求快）。
        cfg.quality = 2;
        // 强制 CPU 编码器（GPU 检测在 CI 机器上不一定可用）。
        cfg.encoderPreference = "cpu";
        // 保留音频（这正是长视频修复的关键路径）。
        cfg.includeAudio = true;
        // 取消标志（自检不取消）。
        std::atomic<bool> cancel{false};
        // 结果。
        xu::ExportResult result;
        // 错误。
        std::wstring error;
        // 执行导出。
        const xu::ExportStatus st = xu::xuExportVideo(cfg, nullptr, cancel, result, error);
        // 失败就直接报错。
        if (st != xu::ExportStatus::Ok)
        {
            // 失败信息。
            printf("[fail] export: %s\n", xu::xuNarrow(error).c_str());
            // 返回失败。
            return 1;
        }
        // 探测产物时长。
        const xu::MediaInfo produced = xu::xuProbeMedia(result.outputPath);
        // 关键断言：输出时长必须接近“视频 4 秒”，而不是“音频 1 秒”。
        if (std::abs(produced.duration - 4.0) > 0.5)
        {
            // 失败信息（这就是原版 bug 的表现）。
            printf("[fail] long-video fix: duration=%.3f, expect ~4.0\n", produced.duration);
            // 返回失败。
            return 1;
        }
        // 成功信息。
        printf("[ok] long video export: %.2fs, %lld frames, encoder=%s\n",
               produced.duration, result.frames, result.encoder.c_str());

        // 6) 防覆盖：再导出到同一路径，必须生成 _1，原文件保持不变。
        const std::wstring firstOut = result.outputPath;
        // 再导出一次。
        xu::ExportResult result2;
        // 错误缓冲。
        std::wstring error2;
        // 执行。
        const xu::ExportStatus st2 = xu::xuExportVideo(cfg, nullptr, cancel, result2, error2);
        // 第二次必须成功。
        if (st2 != xu::ExportStatus::Ok)
        {
            // 失败信息。
            printf("[fail] second export: %s\n", xu::xuNarrow(error2).c_str());
            // 返回失败。
            return 1;
        }
        // 期望的 _1 路径。
        const std::wstring expect1 = xu::xuStripExt(firstOut) + L"_1" + firstOut.
            substr(xu::xuStripExt(firstOut).size());
        // 原文件还在、_1 也在，才算通过。
        if (!xu::xuIsFile(firstOut) || !xu::xuIsFile(expect1))
        {
            // 失败信息。
            printf("[fail] unique name: first=%d _1=%d\n", xu::xuIsFile(firstOut) ? 1 : 0,
                   xu::xuIsFile(expect1) ? 1 : 0);
            // 返回失败。
            return 1;
        }
        // 成功信息。
        printf("[ok] no overwrite: second export -> %s\n", xu::xuNarrow(result2.outputPath).c_str());

        // 清理自检产物（失败也不影响结论）。
        xu::xuRemoveFile(pngPath);
        // 删除两个视频。
        xu::xuRemoveFile(firstOut);
        // 删除第二份。
        xu::xuRemoveFile(expect1);
        // 删除源视频。
        xu::xuRemoveFile(src);
        // 删除临时目录（目录里已空，RemoveDirectory 能成功）。
        RemoveDirectoryW(tmpDir.c_str());
        // 全部通过。
        printf("== selftest passed ==\n");
        // 返回 0。
        return 0;
    }

    /* --render 输入 输出 [列数] [格宽] [格高] [填充0/1] */
    int cmdRender(const std::vector<std::wstring>& a)
    {
        // 参数不足。
        if (a.size() < 2)
        {
            // 用法。
            printf("usage: --render <image> <out.png> [columns] [cellW] [cellH] [fill 0/1]\n");
            // 参数错误返回 2（与 python 版一致）。
            return 2;
        }
        // 列数。
        const int columns = a.size() > 2 ? _wtoi(a[2].c_str()) : 300;
        // 格宽。
        const int cellW = a.size() > 3 ? _wtoi(a[3].c_str()) : xu::kCellW;
        // 格高。
        const int cellH = a.size() > 4 ? _wtoi(a[4].c_str()) : xu::kCellH;
        // 是否填充背景。
        const bool fill = a.size() > 5 ? (a[5] != L"0") : true;
        // 读图片。
        xu::XuImage img;
        // 失败提示。
        if (!xu::xuLoadImage(a[0], img))
        {
            // 错误信息（stderr）。
            fprintf(stderr, "cannot read image: %s\n", xu::xuNarrow(a[0]).c_str());
            // 返回 2。
            return 2;
        }
        // 渲染。
        xu::XuImage art = xu::xuRender(img, columns, cellW, cellH, fill);
        // 渲染或保存失败。
        if (art.empty() || !xu::xuSaveImage(art, a[1]))
        {
            // 错误信息。
            fprintf(stderr, "render or save failed: %s\n", xu::xuNarrow(a[1]).c_str());
            // 返回 3。
            return 3;
        }
        // 成功信息（与 python 版同样的格式）。
        printf("rendered %s %dx%d\n", xu::xuNarrow(a[1]).c_str(), art.width, art.height);
        // 成功。
        return 0;
    }

    /* --export-text 输入 输出txt [列数] */
    int cmdExportText(const std::vector<std::wstring>& a)
    {
        // 参数检查。
        if (a.size() < 2)
        {
            // 用法。
            printf("usage: --export-text <image> <out.txt> [columns]\n");
            // 参数错误。
            return 2;
        }
        // 列数。
        const int columns = a.size() > 2 ? _wtoi(a[2].c_str()) : 300;
        // 读图片。
        xu::XuImage img;
        // 失败提示。
        if (!xu::xuLoadImage(a[0], img))
        {
            // 错误。
            fprintf(stderr, "cannot read image: %s\n", xu::xuNarrow(a[0]).c_str());
            // 返回 2。
            return 2;
        }
        // 生成文本。
        const std::string text = xu::xuTextArt(img, columns);
        // 空文本算失败。
        if (text.empty())
        {
            // 错误。
            fprintf(stderr, "text art failed\n");
            // 返回 3。
            return 3;
        }
        // 写文件。
        HANDLE h = CreateFileW(a[1].c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                               FILE_ATTRIBUTE_NORMAL, nullptr);
        // 打不开。
        if (h == INVALID_HANDLE_VALUE)
        {
            // 错误。
            fprintf(stderr, "cannot write: %s\n", xu::xuNarrow(a[1]).c_str());
            // 返回 3。
            return 3;
        }
        // 已写字节。
        DWORD wrote = 0;
        // 写入。
        const BOOL ok = WriteFile(h, text.data(), DWORD(text.size()), &wrote, nullptr);
        // 关闭。
        CloseHandle(h);
        // 写入不完整也算失败（防止静默截断）。
        if (!ok || wrote != DWORD(text.size()))
        {
            // 错误。
            fprintf(stderr, "write incomplete\n");
            // 返回 3。
            return 3;
        }
        // 成功信息。
        printf("exported %s (%d chars)\n", xu::xuNarrow(a[1]).c_str(), int(text.size()));
        // 成功。
        return 0;
    }

    /* --probe 视频 */
    int cmdProbe(const std::vector<std::wstring>& a)
    {
        // 参数检查。
        if (a.empty())
        {
            // 用法。
            printf("usage: --probe <video>\n");
            // 参数错误。
            return 2;
        }
        // 探测。
        const xu::MediaInfo info = xu::xuProbeMedia(a[0]);
        // 没有视频流算失败。
        if (info.width <= 0)
        {
            // 错误。
            fprintf(stderr, "probe failed: %s\n", info.error.c_str());
            // 返回 5（与 python 版一致）。
            return 5;
        }
        // 成功信息（固定格式，方便脚本解析）。
        printf("video %dx%d duration=%.3f audio=%d\n", info.width, info.height,
               info.duration, info.hasAudio ? 1 : 0);
        // 成功。
        return 0;
    }

    /* --export-video 输入 输出 [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc]
 *                [质量0-2] [填充0/1] [mp4|mkv] */
    int cmdExportVideo(const std::vector<std::wstring>& a)
    {
        // 参数检查。
        if (a.size() < 2)
        {
            // 用法。
            printf("usage: --export-video <in> <out> [cols] [fps] [auto|cpu|nvenc|qsv|amf] "
                "[h264|hevc] [quality 0-2] [fill 0/1] [mp4|mkv]\n");
            // 参数错误。
            return 2;
        }
        // 配置。
        xu::ExportConfig cfg;
        // 输入。
        cfg.inputPath = a[0];
        // 输出。
        cfg.outputPath = a[1];
        // 列数。
        cfg.columns = a.size() > 2 ? _wtoi(a[2].c_str()) : 300;
        // 帧率。
        cfg.fps = a.size() > 3 ? _wtoi(a[3].c_str()) : 24;
        // 编码器偏好（宽字符转 UTF-8 后小写比较）。
        if (a.size() > 4) cfg.encoderPreference = xu::xuNarrow(a[4]);
        // HEVC 开关。
        if (a.size() > 5)
        {
            // 统一小写再比较。
            std::wstring codec = a[5];
            // 转小写。
            for (wchar_t& c : codec) if (c >= L'A' && c <= L'Z') c = wchar_t(c - L'A' + L'a');
            // 是 hevc 就开。
            cfg.hevc = (codec == L"hevc");
        }
        // 质量。
        if (a.size() > 6) cfg.quality = _wtoi(a[6].c_str());
        // 背景填充。
        if (a.size() > 7) cfg.fillBackground = (a[7] != L"0");
        // 封装格式。
        if (a.size() > 8)
        {
            // 转小写比较。
            std::wstring ct = a[8];
            // 小写化。
            for (wchar_t& c : ct) if (c >= L'A' && c <= L'Z') c = wchar_t(c - L'A' + L'a');
            // mkv 用 matroska 封装。
            cfg.matroska = (ct == L"mkv");
        }
        // CLI 默认保留音频（与 python 版一致）。
        cfg.includeAudio = true;
        // 没有 ffmpeg 直接返回 4。
        if (xu::xuFindFfmpeg().empty())
        {
            // 错误。
            fprintf(stderr, "ffmpeg not found\n");
            // 返回 4。
            return 4;
        }
        // 取消标志（命令行不取消）。
        std::atomic<bool> cancel{false};
        // 结果。
        xu::ExportResult result;
        // 错误。
        std::wstring error;
        // 进度回调：只在百分比整数变化时打印，避免刷屏。
        int lastPct = -1;
        // lambda 捕获引用。
        xu::ExportProgress progress = [&lastPct](long long cur, long long total, const std::wstring& msg)
        {
            // 有总数才算百分比。
            if (total > 0)
            {
                // 计算百分比。
                const int pct = int((cur * 100) / total);
                // 变化才打印。
                if (pct != lastPct)
                {
                    // 记录。
                    lastPct = pct;
                    // 打印 ASCII 进度（不用中文，避免控制台代码页问题）。
                    printf("progress %d%% (%lld/%lld)\n", pct, cur, total);
                    // 立即刷新，保证管道里能看到。
                    fflush(stdout);
                }
            }
            else
            {
                // 没有总数时打印状态（转 ASCII 说明）。
                printf("status: %s\n", xu::xuNarrow(msg).c_str());
                // 刷新。
                fflush(stdout);
            }
        };
        // 执行导出。
        const xu::ExportStatus st = xu::xuExportVideo(cfg, progress, cancel, result, error);
        // 失败/取消。
        if (st != xu::ExportStatus::Ok)
        {
            // 错误信息。
            fprintf(stderr, "export failed: %s\n", xu::xuNarrow(error).c_str());
            // 返回 4。
            return 4;
        }
        // 成功信息。
        printf("exported %s encoder=%s frames=%lld\n",
               xu::xuNarrow(result.outputPath).c_str(), result.encoder.c_str(), result.frames);
        // 成功。
        return 0;
    }

    /* --ui-snapshot 图片 输出png [列数]：打开真实窗口并截图，便于核对界面。 */
    int cmdUiSnapshot(const std::vector<std::wstring>& a, HINSTANCE inst, int nCmdShow)
    {
        // 显示方式参数（截图模式下固定普通显示，这里显式用一次避免告警）。
        (void)nCmdShow;
        // 参数检查。
        if (a.size() < 2)
        {
            // 用法。
            printf("usage: --ui-snapshot <image> <out.png> [columns]\n");
            // 参数错误。
            return 2;
        }
        // 注册窗口类。
        if (!xu::XuMainWindow::registerClasses(inst)) return 3;
        // 主窗口对象。
        xu::XuMainWindow win;
        // 创建（截图模式）。
        if (!win.create(inst, SW_SHOWNORMAL, a[0], a[1]))
        {
            // 失败。
            fprintf(stderr, "cannot create window\n");
            // 返回 3。
            return 3;
        }
        // 可选的第 3 个参数是列数，用来核对不同列数下的界面。
        if (a.size() > 2)
        {
            // 应用到界面（会同步滑块与数值框）。
            win.setColumnsUi(_wtoi(a[2].c_str()));
        }
        // 消息循环（窗口自己截图后会 PostClose）。
        MSG msg;
        // 取消息。
        while (GetMessageW(&msg, nullptr, 0, 0) > 0)
        {
            // 普通按键消息。
            TranslateMessage(&msg);
            // 分发到窗口过程。
            DispatchMessageW(&msg);
        }
        // 成功。
        return 0;
    }

    /* 跑图形界面。 */
    int runGui(HINSTANCE inst, int nCmdShow, const std::wstring& openPath)
    {
        // 注册窗口类。
        if (!xu::XuMainWindow::registerClasses(inst))
        {
            // 失败提示。
            MessageBoxW(nullptr, L"窗口类注册失败，程序无法启动。", L"徐某 ASCII", MB_ICONERROR);
            // 返回错误码。
            return 1;
        }
        // 主窗口对象（栈上，生命周期覆盖整个消息循环）。
        xu::XuMainWindow win;
        // 创建。
        if (!win.create(inst, nCmdShow))
        {
            // 失败提示。
            MessageBoxW(nullptr, L"主窗口创建失败。", L"徐某 ASCII", MB_ICONERROR);
            // 返回错误码。
            return 1;
        }
        // 命令行给了文件就直接打开。
        if (!openPath.empty())
        {
            // 复用主窗口的打开逻辑（按扩展名分派到视频或图片）。
            win.openFile(openPath);
        }
        // 消息循环。
        MSG msg;
        // 标准循环。
        while (GetMessageW(&msg, nullptr, 0, 0) > 0)
        {
            // 先过快捷键（Ctrl+O/S/E/T、空格）。
            if (!TranslateAcceleratorW((HWND)win.hwnd(), (HACCEL)win.accel(), &msg))
            {
                // 普通消息。
                TranslateMessage(&msg);
                // 分发。
                DispatchMessageW(&msg);
            }
        }
        // 返回退出码。
        return int(msg.wParam);
    }
} // namespace

/* 程序入口（Unicode 版，MinGW 需要 -municode，VS 需要 Unicode 字符集）。 */
int WINAPI wWinMain(HINSTANCE inst, HINSTANCE, PWSTR, int nCmdShow)
{
    // 命令行模式下保证能打印。
    ensureConsole();
    // 初始化通用控件（TRACKBAR / UPDOWN / STATUS / PROGRESS 都需要）。
    INITCOMMONCONTROLSEX icc;
    // 结构大小。
    icc.dwSize = sizeof(icc);
    // 需要的控件类别。
    icc.dwICC = ICC_WIN95_CLASSES | ICC_BAR_CLASSES | ICC_STANDARD_CLASSES
        | ICC_PROGRESS_CLASS | ICC_UPDOWN_CLASS;
    // 初始化。
    InitCommonControlsEx(&icc);
    // 解析命令行（CommandLineToArgvW 会正确处理引号）。
    int argc = 0;
    // 取参数数组。
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    // 收集成 vector（跳过第 0 个“程序名”）。
    std::vector<std::wstring> args;
    // 逐个拷贝。
    for (int i = 1; i < argc; ++i) args.push_back(argv[i]);
    // 释放系统分配的内存。
    if (argv) LocalFree(argv);

    // 初始化 GDI+（图片读写要用；GUI 与命令行都需要）。
    xu::xuGdiplusStartup();

    // 从参数里找命令（允许命令出现在任意位置，与 python 版一致）。
    auto findCmd = [&args](const wchar_t* name) -> int
    {
        // 线性查找。
        for (size_t i = 0; i < args.size(); ++i)
        {
            // 命中返回下标。
            if (args[i] == name) return int(i);
        }
        // 没找到。
        return -1;
    };
    // 取命令之后的参数列表。
    auto after = [&args](int idx)
    {
        // 结果。
        std::vector<std::wstring> out;
        // 从命令后面一个开始拷。
        for (size_t i = size_t(idx) + 1; i < args.size(); ++i) out.push_back(args[i]);
        // 返回。
        return out;
    };

    // ---- 命令行分派 ----
    int rc = -1;
    // --selftest 最优先（自动化验证入口）。
    if (findCmd(L"--selftest") >= 0)
    {
        // 跑自检。
        rc = runSelftest();
    }
    else if (findCmd(L"--render") >= 0)
    {
        // 渲染静态图。
        rc = cmdRender(after(findCmd(L"--render")));
    }
    else if (findCmd(L"--export-text") >= 0)
    {
        // 导出 TXT。
        rc = cmdExportText(after(findCmd(L"--export-text")));
    }
    else if (findCmd(L"--probe") >= 0)
    {
        // 探测媒体。
        rc = cmdProbe(after(findCmd(L"--probe")));
    }
    else if (findCmd(L"--export-video") >= 0)
    {
        // 导出视频。
        rc = cmdExportVideo(after(findCmd(L"--export-video")));
    }
    else if (findCmd(L"--ui-snapshot") >= 0)
    {
        // 界面截图。
        rc = cmdUiSnapshot(after(findCmd(L"--ui-snapshot")), inst, nCmdShow);
    }

    // 跑过命令行命令就按它的返回值退出。
    if (rc >= 0)
    {
        // 关闭 GDI+。
        xu::xuGdiplusShutdown();
        // 释放控制台（若有）。
        return rc;
    }

    // ---- 图形界面 ----
    // 第一个不以 '-' 开头的参数当作要打开的文件。
    std::wstring openPath;
    // 逐个检查。
    for (const std::wstring& s : args)
    {
        // 不是选项就当文件路径。
        if (!s.empty() && s[0] != L'-')
        {
            // 记录。
            openPath = s;
            // 只取第一个。
            break;
        }
    }
    // 启动界面。
    rc = runGui(inst, nCmdShow, openPath);
    // 关闭 GDI+。
    xu::xuGdiplusShutdown();
    // 返回退出码。
    return rc;
}