/* ============================================================================
 * XuExport.cpp —— 徐某 Win32 版字符视频导出实现
 *
 * 数据流（与原版一致，只是用 Win32 管道重写）：
 *
 *   源视频 ──ffmpeg(解码, scale+fps)──> rawvideo rgb24 ──> 本程序渲染字符画
 *          ──> rawvideo rgb24(字符画尺寸) ──> ffmpeg(编码, 音频 apad) ──> 临时文件
 *                                                                   ↓ 校验
 *                                                              原子改名成目标名
 *
 * 为什么这样设计：
 *   * 解码进程负责“缩放 + 抽帧”，本程序只做像素→字符的映射，职责最清晰；
 *   * 编码进程从 stdin 吃原始帧，音频另开一路输入，-af apad 补静音后由视频长度收尾；
 *   * 中间不留任何中间文件，长视频（几小时）内存占用也不变。
 * ==========================================================================*/
#include "XuExport.h"

#include "../Engine/XuAsciiEngine.h"
#include "../Media/XuFfmpeg.h"
#include "../Media/XuUtil.h"

#include <algorithm>    // std::min / std::max
#include <vector>       // 帧缓冲

// Win32 头：等待/计时/文件改名。
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

namespace xu
{
    namespace
    {
        /* 取绝对路径（导出时必须用绝对路径，避免子进程工作目录不同导致找不到文件）。 */
        std::wstring absolutePath(const std::wstring& path)
        {
            // 1024 字符足够。
            wchar_t buf[1024];
            // GetFullPathNameW 会规范化 . / .. 与盘符。
            DWORD n = GetFullPathNameW(path.c_str(), 1024, buf, nullptr);
            // 失败时原样返回（后面会因文件不存在而报错，不会崩）。
            if (n == 0 || n >= 1024) return path;
            // 返回规范化结果。
            return std::wstring(buf, n);
        }

        /* 两个路径是否指向同一个文件（大小写不敏感，Windows 语义）。 */
        bool samePath(const std::wstring& a, const std::wstring& b)
        {
            // 长度不同肯定不同。
            if (a.size() != b.size()) return false;
            // 逐字符比对，统一转小写。
            for (size_t i = 0; i < a.size(); ++i)
            {
                // 大写字母转小写后比较。
                wchar_t ca = (a[i] >= L'A' && a[i] <= L'Z') ? wchar_t(a[i] - L'A' + L'a') : a[i];
                // 同上。
                wchar_t cb = (b[i] >= L'A' && b[i] <= L'Z') ? wchar_t(b[i] - L'A' + L'a') : b[i];
                // 有一个字符不同就不是同一路径。
                if (ca != cb) return false;
            }
            // 完全相同。
            return true;
        }

        /* 一次编码尝试所需的全部上下文（路径、尺寸、参数都预先算好）。 */
        struct AttemptContext
        {
            std::wstring ffmpeg; // ffmpeg 绝对路径
            std::wstring inputAbs; // 源视频绝对路径
            std::wstring tempPath; // 临时输出文件
            std::wstring decLog; // 解码日志
            std::wstring encLog; // 编码日志
            std::wstring decCmd; // 解码命令行
            std::wstring encCmdHead; // 编码命令行前半（到 -c:v 之前）
            std::wstring encCmdTail; // 编码命令行后半（像素格式/封装/临时文件）
            int columns = 300; // 字符列数
            int rows = 84; // 字符行数
            int width = 1200; // 输出像素宽
            int height = 672; // 输出像素高
            int fps = 24; // 输出帧率
            int quality = 1; // 质量档位 0/1/2（CPU 用 CRF、显卡用码率）
            bool fillBackground = true; // 背景填充
            long long expected = 0; // 期望帧数（时长×fps，未知时为 0）
        };

        /* 拼一条以程序路径开头的命令行。 */
        std::wstring quoteExe(const std::wstring& exe)
        {
            // 程序路径必须加引号（可能含空格）。
            return xuQuoteArg(exe);
        }

        /* 把质量参数拼成命令行片段。 */
        std::wstring joinQuality(const std::vector<std::wstring>& args)
        {
            // 逐个拼接，前面加空格。
            std::wstring out;
            // 遍历。
            for (const std::wstring& a : args)
            {
                // 空格 + 参数。
                out += L" " + a;
            }
            // 返回片段。
            return out;
        }

        /* 执行一次完整的“解码→渲染→编码”尝试。
 * 成功返回 true 并填充 result；失败返回 false 并写 error；
 * 用户取消时 status 置 Cancelled 并立即返回 false。
 * fatal 表示“不可换编码器重试”的错误（帧数不足/时长异常/用户取消）。 */
        bool tryEncoder(const AttemptContext& ctx, const std::string& encoder,
                        const ExportProgress& progress, const std::atomic<bool>& cancel,
                        ExportResult& result, std::wstring& error, bool& fatal,
                        ExportStatus& status)
        {
            // 默认按“可重试的失败”处理。
            fatal = false;
            // 结局默认失败。
            status = ExportStatus::Failed;
            // 组装完整编码命令行：前半 + 编码器名 + 质量参数 + 后半。
            // 质量参数必须按“真实编码器”生成：CPU 用 CRF，显卡编码器用码率（见 xuQualityArgs）。
            std::wstring encCmd = ctx.encCmdHead + L" -c:v " + xuWiden(encoder)
                + joinQuality(xuQualityArgs(encoder, ctx.quality)) + ctx.encCmdTail;

            // 解码进程对象。
            XuProcess decoder;
            // 编码进程对象。
            XuProcess encoderProc;
            // 启动解码：stdout 是原始帧管道，stderr 写日志。
            if (!decoder.start(ctx.decCmd, false, true, ctx.decLog))
            {
                // 启动失败通常是路径/权限问题，换编码器也没用，但仍按普通失败处理。
                error = L"无法启动视频解码进程";
                // 返回失败。
                return false;
            }
            // 启动编码：stdin 是原始帧管道，stderr 写日志。
            if (!encoderProc.start(encCmd, true, false, ctx.encLog))
            {
                // 编码器启动失败（多半是该编码器不被支持）。
                error = L"无法启动编码进程：" + xuWiden(encoder);
                // 终止已经起来的解码进程，防止它继续往管道里写而卡死。
                decoder.kill();
                // 清理日志。
                xuRemoveFile(ctx.decLog);
                // 返回失败（可以换下一个编码器）。
                return false;
            }
            // 一帧“网格图”的字节数：列×行×3。
            const size_t frameBytes = size_t(ctx.columns) * size_t(ctx.rows) * 3;
            // 帧缓冲：只保留当前一帧，内存占用与视频长度无关。
            std::vector<unsigned char> frame(frameBytes);
            // 已成功写入的帧数（64 位，长视频也不会溢出）。
            long long frames = 0;
            // 上次上报进度的时间戳（毫秒），用于限流，避免界面被消息淹没。
            ULONGLONG lastReport = 0;
            // 失败原因（循环内先记录下来，统一清理后再返回）。
            std::wstring loopError;
            // 主循环：逐帧读取 → 渲染 → 写入。
            while (true)
            {
                // 用户取消：立刻退出。
                if (cancel.load())
                {
                    // 记录取消原因。
                    loopError = L"已取消导出";
                    // 标记为取消（调用方据此显示“已取消”而不是失败）。
                    status = ExportStatus::Cancelled;
                    // 取消属于终止性事件。
                    fatal = true;
                    // 跳出循环。
                    break;
                }
                // 读满一帧原始数据；不足一帧说明解码结束（或出错）。
                size_t got = 0;
                // readExact 内部循环读，直到凑满 frameBytes 或 EOF。
                if (!decoder.readExact(frame.data(), frameBytes, got))
                {
                    // 记录已读字节，用于判断 EOF 是否“干净”（应当正好是整帧边界）。
                    if (got != 0)
                    {
                        // 半帧数据说明解码器异常中断，属于截断，必须报错。
                        loopError = L"解码器输出不完整（半帧数据），视频可能已中断";
                        // 标记终止性错误。
                        fatal = true;
                    }
                    // 正常 EOF：跳出循环，后面统一校验帧数。
                    // 跳出。
                    break;
                }
                // 编码器提前退出：管道另一端已经死了，继续写没有意义。
                if (!encoderProc.alive())
                {
                    // 记录错误并附带 ffmpeg 的 stderr 尾巴，便于定位。
                    loopError = L"编码器提前退出：" + xuWiden(xuTailOfFile(ctx.encLog));
                    // 终止性错误（编码器坏了换编码器也没用，通常是参数问题）。
                    fatal = true;
                    // 跳出。
                    break;
                }
                // 把原始像素网格渲染成字符画（列×4 宽、行×8 高）。
                XuImage art = xuRenderGrid(frame.data(), ctx.columns, ctx.rows,
                                           kCellW, kCellH, ctx.fillBackground);
                // 渲染失败（内存不足等）直接报错。
                if (art.empty())
                {
                    // 错误原因。
                    loopError = L"字符画渲染失败（内存不足？）";
                    // 终止性错误。
                    fatal = true;
                    // 跳出。
                    break;
                }
                // 写入编码器 stdin：阻塞写形成背压，编码器慢时这里会自然等待。
                if (!encoderProc.writeAll(art.rgb.data(), art.bytes()))
                {
                    // 管道断开说明编码器已死或磁盘满。
                    loopError = L"写入编码器失败（管道断开）：" + xuWiden(xuTailOfFile(ctx.encLog));
                    // 终止性错误。
                    fatal = true;
                    // 跳出。
                    break;
                }
                // 帧数 +1（64 位）。
                ++frames;
                // 取当前时间做进度限流。
                const ULONGLONG now = GetTickCount64();
                // 每 400 毫秒上报一次，阶段刷新足够顺滑又不刷屏。
                if (now - lastReport > 400)
                {
                    // 更新时间戳。
                    lastReport = now;
                    // 上报进度：已写帧 / 期望帧。
                    if (progress)
                    {
                        // 状态文字里带上“?”，表示总帧数未知（时长解析失败的情形）。
                        progress(frames, ctx.expected > 0 ? ctx.expected : 0,
                                 L"正在渲染第 " + std::to_wstring(frames) + L" 帧");
                    }
                }
            }
            // 无论成功失败，先确保解码进程结束（取消时直接杀）。
            if (status == ExportStatus::Cancelled)
            {
                // 取消：强杀两个子进程。
                decoder.kill();
                // 同上。
                encoderProc.kill();
            }
            else
            {
                // 正常路径：关闭 stdin 让编码器冲洗收尾。
                encoderProc.closeStdin();
                // 等编码器退出（可能要几分钟，这里必须无限等）。
                encoderProc.wait();
                // 等解码器退出并取退出码。
                const int decRc = decoder.wait();
                // 解码器非 0 退出说明源视频读失败。
                if (decRc != 0 && loopError.empty())
                {
                    // 记录错误与日志尾巴。
                    loopError = L"视频解码失败：" + xuWiden(xuTailOfFile(ctx.decLog));
                    // 终止性错误。
                    fatal = true;
                }
            }
            // 取消/失败：清理临时文件与日志，返回。
            if (!loopError.empty())
            {
                // 杀掉可能残留的进程。
                decoder.kill();
                // 同上。
                encoderProc.kill();
                // 删除半成品临时文件（绝不留下半截视频）。
                xuRemoveFile(ctx.tempPath);
                // 删除日志。
                xuRemoveFile(ctx.decLog);
                // 同上。
                xuRemoveFile(ctx.encLog);
                // 写回错误原因。
                error = loopError;
                // 返回失败。
                return false;
            }
            // 空帧保护：一帧都没读到说明解码器根本没输出。
            if (frames <= 0)
            {
                // 清理临时文件。
                xuRemoveFile(ctx.tempPath);
                // 错误原因。
                error = L"解码器没有输出任何视频帧";
                // 返回失败（可以换编码器再试一次，虽然通常没用）。
                return false;
            }
            // 核心防线 1：帧数校验（长视频被截断时这里一定会命中）。
            if (ctx.expected > 0 && double(frames) < double(ctx.expected) * 0.98)
            {
                // 删除残缺文件。
                xuRemoveFile(ctx.tempPath);
                // 日志也删掉。
                xuRemoveFile(ctx.decLog);
                // 同上。
                xuRemoveFile(ctx.encLog);
                // 明确告诉用户“导出中断”，绝不说“已完成”。
                error = L"导出中断：只得到 " + std::to_wstring(frames) + L" 帧，期望约 "
                    + std::to_wstring(ctx.expected) + L" 帧（视频未导出完整）";
                // 终止性错误：换编码器也救不回来。
                fatal = true;
                // 返回失败。
                return false;
            }
            // 核心防线 2：产物必须真的存在且有内容。
            const DWORD tempSize = [](const std::wstring& p) -> DWORD
            {
                // 取文件属性大小。
                WIN32_FILE_ATTRIBUTE_DATA fad;
                // 查询失败当作 0。
                if (!GetFileAttributesExW(p.c_str(), GetFileExInfoStandard, &fad)) return 0;
                // 返回大小。
                return fad.nFileSizeLow;
            }(ctx.tempPath);
            // 小于 1KB 基本可以断定是空封装。
            if (tempSize < 1024)
            {
                // 删除坏文件。
                xuRemoveFile(ctx.tempPath);
                // 错误原因。
                error = L"编码器没有生成有效的输出文件";
                // 返回失败。
                return false;
            }
            // 核心防线 3：二次探测产物时长，与“写入帧数/帧率”比对（容差 1.5% + 0.5 秒）。
            const MediaInfo produced = xuProbeMedia(ctx.tempPath);
            // 应该有的时长。
            const double want = double(frames) / double(ctx.fps);
            // 允许误差：至少半秒，或 1.5%（取较大者），兼顾短视频与长视频。
            const double tolerance = std::max(0.5, want * 0.015);
            // 探测到时长且偏差超限 → 判失败（封装层异常导致文件残缺）。
            if (produced.duration > 0.0 && std::abs(produced.duration - want) > tolerance)
            {
                // 删除残缺文件。
                xuRemoveFile(ctx.tempPath);
                // 写错误原因。
                error = L"导出结果时长异常：" + xuFormatDouble(produced.duration, 2) + L"s，应为 "
                    + xuFormatDouble(want, 2) + L"s（文件不完整）";
                // 终止性错误。
                fatal = true;
                // 返回失败。
                return false;
            }
            // 成功：填充结果。
            result.encoder = encoder;
            // 帧数。
            result.frames = frames;
            // 结局置成功。
            status = ExportStatus::Ok;
            // 返回成功（改名由调用方统一做，避免重复实现）。
            return true;
        }
    } // namespace

    // 导出主入口。
    ExportStatus xuExportVideo(const ExportConfig& cfg, const ExportProgress& progress,
                               const std::atomic<bool>& cancel,
                               ExportResult& result, std::wstring& error)
    {
        // 清空输出参数，避免调用方读到上次的内容。
        result = ExportResult();
        // 清空错误信息。
        error.clear();
        // 1) 输入校验。
        if (!xuIsFile(cfg.inputPath))
        {
            // 明确报错。
            error = L"输入视频不存在：" + cfg.inputPath;
            // 返回失败。
            return ExportStatus::Failed;
        }
        // 输出路径不能为空。
        if (cfg.outputPath.empty())
        {
            // 报错。
            error = L"输出文件路径为空";
            // 失败。
            return ExportStatus::Failed;
        }
        // 输出不能覆盖输入本身。
        const std::wstring inputAbs = absolutePath(cfg.inputPath);
        // 输出也规范化。
        const std::wstring outAbs = absolutePath(cfg.outputPath);
        // 同一个文件直接拒绝。
        if (samePath(inputAbs, outAbs))
        {
            // 报错。
            error = L"输出文件不能与原视频相同";
            // 失败。
            return ExportStatus::Failed;
        }
        // 2) 定位 ffmpeg。
        const std::wstring ffmpeg = xuFindFfmpeg();
        // 没有 ffmpeg 无法导出（界面会引导用户定位）。
        if (ffmpeg.empty())
        {
            // 报错。
            error = L"未找到 ffmpeg，无法导出视频";
            // 失败。
            return ExportStatus::Failed;
        }
        // 3) 读取源视频信息。
        const MediaInfo info = xuProbeMedia(inputAbs);
        // 没有可用视频流就没法导出。
        if (info.width <= 0 || info.height <= 0)
        {
            // 带上探测阶段的错误原因。
            error = L"无法读取视频信息：" + xuWiden(info.error);
            // 失败。
            return ExportStatus::Failed;
        }
        // 4) 计算输出尺寸：列数 × 行数，字符格固定 4×8。
        AttemptContext ctx;
        // 列数限制在 10~800。
        ctx.columns = std::clamp(cfg.columns, kMinColumns, kMaxColumns);
        // 行数按源视频比例换算（画面比例不变）。
        ctx.rows = xuRowCount(info.width, info.height, ctx.columns, kCellW, kCellH);
        // 输出像素宽。
        ctx.width = ctx.columns * kCellW;
        // 输出像素高。
        ctx.height = ctx.rows * kCellH;
        // 帧率限制在 1~60（与原版一致）。
        ctx.fps = std::clamp(cfg.fps, 1, 60);
        // 质量档位限制在 0~2。
        ctx.quality = std::clamp(cfg.quality, 0, 2);
        // 背景填充开关。
        ctx.fillBackground = cfg.fillBackground;
        // 期望帧数：时长已知时才有意义（未知时置 0 跳过比例校验）。
        ctx.expected = (info.duration > 0.0)
                           ? static_cast<long long>(info.duration * ctx.fps + 0.5)
                           : 0;
        // 音频只在“源视频真的有音轨”且用户勾选时保留。
        const bool withAudio = cfg.includeAudio && info.hasAudio;
        // 封装格式与扩展名。
        const bool mkv = cfg.matroska;
        // 扩展名。
        const std::wstring ext = mkv ? L"mkv" : L"mp4";
        // 输出目录。
        const std::wstring outDir = xuDirOf(outAbs);
        // 目录必须存在（不自动创建，避免用户填错路径时到处留目录）。
        if (!xuIsDir(outDir))
        {
            // 报错。
            error = L"输出目录不存在：" + outDir;
            // 失败。
            return ExportStatus::Failed;
        }
        // 临时文件：与目标同目录（同一磁盘上的改名才是原子操作），名字带随机码避免并发冲突。
        ctx.tempPath = xuJoinPath(outDir,
                                  L"." + xuFileNameOf(xuStripExt(outAbs)) + L"-ascii-" + xuRandomHex(8) + L"." + ext);
        // 日志放系统临时目录，避免污染用户的输出目录。
        ctx.decLog = xuJoinPath(xuTempDir(), L"xu-decode-" + xuRandomHex(8) + L".log");
        // 编码日志。
        ctx.encLog = xuJoinPath(xuTempDir(), L"xu-encode-" + xuRandomHex(8) + L".log");
        // 保存公共路径。
        ctx.ffmpeg = ffmpeg;
        // 源视频绝对路径。
        ctx.inputAbs = inputAbs;

        // 5) 拼解码命令行：把源视频按 fps 抽帧并缩放到“列×行”，输出原始 RGB 字节流。
        ctx.decCmd = quoteExe(ffmpeg) + L" -hide_banner -nostdin -v error -i " + xuQuoteArg(inputAbs);
        // 只取第一条视频流，丢弃音频（声音由编码阶段单独处理）。
        ctx.decCmd += L" -map 0:v:0 -an";
        // 缩放 + 抽帧：lanczos 比 bilinear 更锐，导出画质更好；fps 保证输出帧率恒定。
        ctx.decCmd += L" -vf scale=" + std::to_wstring(ctx.columns) + L":" + std::to_wstring(ctx.rows)
            + L":flags=lanczos,fps=" + std::to_wstring(ctx.fps);
        // 原始视频帧格式：rgb24（与本程序的内存布局完全一致，无需转换）。
        ctx.decCmd += L" -f rawvideo -pix_fmt rgb24 pipe:1";

        // 6) 拼编码命令行前半：从 stdin 读字符画帧。
        ctx.encCmdHead = quoteExe(ffmpeg) + L" -hide_banner -v error -y";
        // 输入格式：原始 rgb24，尺寸与帧率必须明确告诉 ffmpeg。
        ctx.encCmdHead += L" -f rawvideo -pix_fmt rgb24 -s "
            + std::to_wstring(ctx.width) + L"x" + std::to_wstring(ctx.height)
            + L" -r " + std::to_wstring(ctx.fps) + L" -i pipe:0";
        // 有音频时再开一路输入，并做长视频修复的关键处理。
        if (withAudio)
        {
            // 第二路输入就是原视频。
            ctx.encCmdHead += L" -i " + xuQuoteArg(inputAbs);
            // 映射：第 0 路（rawvideo）的第 1 条视频流 + 第 1 路（原视频）的音频流。
            ctx.encCmdHead += L" -map 0:v:0 -map 1:a:0?";
            // 音频编码统一 AAC 192k，兼容性最好。
            ctx.encCmdHead += L" -c:a aac -b:a 192k";
            // 核心修复 1：apad 给音频无限补静音，再配合 -shortest，输出长度由“视频”决定。
            // 如果音频比视频短（长视频很常见），没有 apad 就会把视频砍断 —— 这就是原版 bug 的根因。
            ctx.encCmdHead += L" -af apad -shortest";
        }
        else
        {
            // 没有音频时只映射视频流，避免把封面图等误当输入。
            ctx.encCmdHead += L" -map 0:v:0";
        }
        // 编码命令行后半：统一 yuv420p（最大兼容）+ 封装参数。
        ctx.encCmdTail = L" -pix_fmt yuv420p";
        // HEVC + MP4 时打 hvc1 标签，QuickTime/Safari 才认。
        if (cfg.hevc && !mkv)
        {
            // 标签参数。
            ctx.encCmdTail += L" -tag:v hvc1";
        }
        // MP4 加 faststart，把索引放文件头，网页可边下边播。
        if (!mkv)
        {
            // 快速启动参数。
            ctx.encCmdTail += L" -movflags +faststart";
        }
        // 封装格式与临时文件。
        ctx.encCmdTail += std::wstring(L" -f ") + (mkv ? L"matroska " : L"mp4 ") + xuQuoteArg(ctx.tempPath);

        // 7) 逐个编码器尝试（GPU → CPU 自动回退）。
        std::vector<std::string> failures;
        // 候选列表。
        const std::vector<std::string> candidates = xuEncoderCandidates(cfg.encoderPreference, cfg.hevc);
        // 依次尝试。
        for (const std::string& encoder : candidates)
        {
            // 每次尝试前都检查取消。
            if (cancel.load())
            {
                // 填原因。
                error = L"已取消导出";
                // 返回取消。
                return ExportStatus::Cancelled;
            }
            // 上报“正在检测编码器”，让用户知道 GPU 检测需要一点时间。
            if (progress)
            {
                // 第一个参数是 0（还没写帧），第二个是期望帧数。
                progress(0, ctx.expected,
                         L"正在检测编码器 " + xuWiden(encoder) + L"（GPU 不可用会自动回退 CPU）");
            }
            // 实测编码器能否真的用起来。
            if (!xuProbeEncoder(ffmpeg, encoder, ctx.width, ctx.height))
            {
                // 记录失败原因，继续试下一个。
                failures.push_back(encoder + " 不可用");
                // 下一个编码器。
                continue;
            }
            // 上报“开始导出”。
            if (progress)
            {
                // 状态文字给出实际编码器。
                progress(0, ctx.expected, L"使用 " + xuWiden(encoder) + L" 导出");
            }
            // 本次尝试的结果。
            ExportResult attempt;
            // 错误信息。
            std::wstring tryError;
            // 是否终止性错误。
            bool fatal = false;
            // 结局。
            ExportStatus st = ExportStatus::Failed;
            // 执行一次完整尝试。
            const bool ok = tryEncoder(ctx, encoder, progress, cancel, attempt, tryError, fatal, st);
            // 用户取消：直接返回取消（临时文件已在 tryEncoder 里删掉）。
            if (st == ExportStatus::Cancelled)
            {
                // 填原因。
                error = tryError;
                // 返回取消。
                return ExportStatus::Cancelled;
            }
            // 失败：记录原因，必要时直接终止。
            if (!ok)
            {
                // 累加失败记录。
                failures.push_back(encoder + " 失败：" + xuNarrow(tryError));
                // 帧数不足/时长异常这类错误换编码器也救不回来，直接把真实原因抛给用户。
                if (fatal)
                {
                    // 写错误。
                    error = tryError;
                    // 返回失败。
                    return ExportStatus::Failed;
                }
                // 继续试下一个编码器。
                continue;
            }
            // 成功：原子改名到最终目标（同名自动加序号，绝不覆盖）。
            const std::wstring target = xuUniquePath(outAbs);
            // MoveFileW 在同一磁盘上是原子操作；目标不存在所以不会失败于“已存在”。
            if (!MoveFileW(ctx.tempPath.c_str(), target.c_str()))
            {
                // 改名失败（跨盘/权限）：保留临时文件信息，直接报错。
                error = L"无法把临时文件改名成目标文件：" + target;
                // 删除临时文件，避免留下垃圾。
                xuRemoveFile(ctx.tempPath);
                // 返回失败。
                return ExportStatus::Failed;
            }
            // 填充最终结果。
            result = attempt;
            // 实际输出路径。
            result.outputPath = target;
            // 上报完成（注意：只有走到这里才是真正的“完成”）。
            if (progress)
            {
                // 已写帧 = 总帧，进度条 100%。
                progress(result.frames, result.frames,
                         L"导出完成，共 " + std::to_wstring(result.frames) + L" 帧");
            }
            // 返回成功。
            return ExportStatus::Ok;
        }
        // 所有编码器都失败：把所有原因汇总给用户。
        std::wstring detail;
        // 逐条拼接。
        for (size_t i = 0; i < failures.size(); ++i)
        {
            // 第一行不加换行。
            if (i > 0) detail += L"\n";
            // 追加原因。
            detail += xuWiden(failures[i]);
        }
        // 汇总错误。
        error = L"所有编码器均失败：\n" + detail;
        // 返回失败。
        return ExportStatus::Failed;
    }
} // namespace xu