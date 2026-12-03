/* ============================================================================
 * xu_export.c —— 字符视频导出实现
 *
 * 数据流：
 *     ffmpeg 解码进程 ──(rawvideo rgb24，cols×rows)──> 本程序逐帧渲染
 *           ──(rawvideo rgb24，cols*4 × rows*8)──> ffmpeg 编码进程 ──> 临时文件
 *     全部帧写完后：帧数校验 → 关闭编码器 stdin → 等退出码 → 探测时长 →
 *     原子改名成目标文件（同名自动 _1）。
 *
 * 为什么用双进程管道：整段视频的字符画如果先落盘再编码，几十 GB 起步；
 * 流式管道逐帧处理，内存恒定，且进度天然可以按帧统计。
 * ==========================================================================*/
#include "xu_export.h"
#include "xu_engine.h"

#include <stdio.h>

/* 一帧最多能有多大：800 列 × 8 倍宽 × 行数，先给个上限做防御。 */
#define XU_MAX_OUT_BYTES (64u * 1024u * 1024u)

/* ---------------------------------------------------------------------------
 * 小工具
 * ------------------------------------------------------------------------*/

/* 取日志末尾若干字符，用于把 ffmpeg 的真实报错展示给用户。 */
static void read_log_tail(const wchar_t* path, wchar_t* out, int cap)
{
    /* 默认文案。 */
    wcsncpy(out, L"无详细信息", (size_t)cap - 1);
    out[cap - 1] = 0;
    /* 打不开日志就返回默认文案。 */
    HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) { return; }
    /* 取文件大小。 */
    LARGE_INTEGER size;
    if (!GetFileSizeEx(h, &size) || size.QuadPart <= 0)
    {
        CloseHandle(h);
        return;
    }
    /* 只读最后 600 字节（UTF-8 下正好能放几条错误）。 */
    LONGLONG want = (size.QuadPart > 600) ? 600 : size.QuadPart;
    LARGE_INTEGER pos;
    pos.QuadPart = size.QuadPart - want;
    SetFilePointerEx(h, pos, NULL, FILE_BEGIN);
    /* 读进字节缓冲。 */
    char buf[1024];
    DWORD got = 0;
    if (ReadFile(h, buf, (DWORD)want, &got, NULL) && got > 0)
    {
        /* 补 0 并按 UTF-8 转宽字符。 */
        buf[got] = 0;
        wchar_t wide[1024];
        if (xu_utf8_to_wide(buf, wide, 1024))
        {
            /* 去掉换行（多行 log 塞进状态栏会很难看，这里只保留原文）。 */
            wcsncpy(out, wide, (size_t)cap - 1);
            out[cap - 1] = 0;
        }
    }
    /* 关闭。 */
    CloseHandle(h);
}

/* 写满整个缓冲（WriteFile 在管道上可能短写）。返回 1 表示全部写出。 */
static int write_full(HANDLE h, const void* data, size_t n)
{
    /* 空数据直接成功。 */
    if (n == 0) { return 1; }
    /* 已写字节数。 */
    size_t done = 0;
    while (done < n)
    {
        /* 单次最多 1MB，避免超大帧占满内核缓冲导致长时间阻塞。 */
        DWORD want = (DWORD)((n - done) > 0x100000u ? 0x100000u : (n - done));
        DWORD wrote = 0;
        /* 阻塞写：管道满时自动等编码器消费，形成天然背压。 */
        if (!WriteFile(h, (const unsigned char*)data + done, want, &wrote, NULL)) { return 0; }
        /* 写 0 字节视为对端已关闭（BrokenPipe）。 */
        if (wrote == 0) { return 0; }
        /* 累加。 */
        done += wrote;
    }
    return 1;
}

/* 按“偏好 → 显卡 → CPU”的顺序给出候选编码器列表。 */
static int encoder_candidates(int pref, int hevc, wchar_t out[5][32])
{
    /* HEVC 用 hevc_ 前缀，H.264 用 h264_ 前缀。 */
    const wchar_t* prefix = hevc ? L"hevc_" : L"h264_";
    /* CPU 兜底编码器。 */
    const wchar_t* cpu = hevc ? L"libx265" : L"libx264";
    /* 候选个数。 */
    int n = 0;
    /* 不是“只用 CPU”时才考虑显卡编码器。 */
    if (pref != XU_ENC_CPU)
    {
        /* auto 或显式指定 nvenc。 */
        if (pref == XU_ENC_AUTO || pref == XU_ENC_NVENC) { swprintf(out[n++], 32, L"%lsnvenc", prefix); }
        /* auto 或显式指定 qsv。 */
        if (pref == XU_ENC_AUTO || pref == XU_ENC_QSV) { swprintf(out[n++], 32, L"%lsqsv", prefix); }
        /* auto 或显式指定 amf。 */
        if (pref == XU_ENC_AUTO || pref == XU_ENC_AMF) { swprintf(out[n++], 32, L"%lsamf", prefix); }
    }
    /* CPU 永远是最后一档（前面全失败也能出片）。 */
    swprintf(out[n++], 32, L"%ls", cpu);
    return n;
}

/* 把质量档位翻译成 ffmpeg 参数。 */
static void quality_args(const wchar_t* encoder, int quality, wchar_t* out, int cap)
{
    /* 质量档位钳到 0~2。 */
    if (quality < 0) { quality = 0; }
    if (quality > 2) { quality = 2; }
    /* libx264/libx265 用 CRF（恒定质量）；H.265 同画质 CRF 要高 2~5。 */
    if (wcsncmp(encoder, L"libx", 4) == 0)
    {
        /* H.264 三档 CRF：高/中/低。 */
        static const int crf_h264[3] = {18, 23, 28};
        /* H.265 三档 CRF：整体比 H.264 高 2~5，保证观感接近。 */
        static const int crf_h265[3] = {20, 26, 30};
        /* 按编码器选表。 */
        int crf = (wcscmp(encoder, L"libx265") == 0) ? crf_h265[quality] : crf_h264[quality];
        /* preset medium 兼顾速度与压缩率。 */
        swprintf(out, (size_t)cap, L"-preset medium -crf %d", crf);
        return;
    }
    /* 硬件编码器统一用码率，兼容性最好（各驱动的 crf 支持很不一致）。 */
    static const wchar_t* bitrates[3] = {L"10M", L"6M", L"3M"};
    swprintf(out, (size_t)cap, L"-b:v %ls", bitrates[quality]);
}

/* ---------------------------------------------------------------------------
 * 主流程
 * ------------------------------------------------------------------------*/
int xu_export_video(const XuTools* tools, const XuExportConfig* cfg,
                    XuProgressCb prog, void* user, XuCancelCb cancel,
                    XuExportResult* res)
{
    /* 结果先清零，任何分支返回前都会有明确内容。 */
    if (res != NULL) { memset(res, 0, sizeof(*res)); }
    /* 参数校验。 */
    if (tools == NULL || cfg == NULL || res == NULL) { return 1; }
    /* 工具缺失：直接告诉用户先定位 ffmpeg。 */
    if (tools->ok == 0 || tools->ffmpeg[0] == 0)
    {
        wcsncpy(res->error, L"未找到 ffmpeg，无法导出视频", 511);
        res->error[511] = 0;
        return 1;
    }

    /* 输入文件必须存在。 */
    if (!xu_file_exists(cfg->input))
    {
        swprintf(res->error, 512, L"输入视频不存在：%ls", cfg->input);
        return 1;
    }
    /* 输出路径不能为空。 */
    if (cfg->output[0] == 0)
    {
        wcsncpy(res->error, L"输出文件路径为空", 511);
        res->error[511] = 0;
        return 1;
    }
    /* 输出不能覆盖输入本身（否则解码中途源文件就没了）。 */
    if (_wcsicmp(cfg->input, cfg->output) == 0)
    {
        wcsncpy(res->error, L"输出文件不能与原视频相同", 511);
        res->error[511] = 0;
        return 1;
    }
    /* 输出目录必须存在。 */
    wchar_t outDir[XU_PATH_MAX];
    xu_path_dirname(cfg->output, outDir, XU_PATH_MAX);
    DWORD outAttr = GetFileAttributesW(outDir);
    if (outAttr == INVALID_FILE_ATTRIBUTES || (outAttr & FILE_ATTRIBUTE_DIRECTORY) == 0)
    {
        swprintf(res->error, 512, L"输出目录不存在：%ls", outDir);
        return 1;
    }

    /* 探测源视频。 */
    XuMediaInfo info;
    xu_probe_media(tools, cfg->input, &info);
    /* 没有可用视频流就没法导出（只支持视频，不支持纯图片）。 */
    if (info.width <= 0 || info.height <= 0)
    {
        swprintf(res->error, 512, L"无法读取视频信息：%ls", info.error);
        return 1;
    }

    /* 列数限制到滑块范围。 */
    int columns = cfg->columns;
    if (columns < XU_MIN_COLUMNS) { columns = XU_MIN_COLUMNS; }
    if (columns > XU_MAX_COLUMNS) { columns = XU_MAX_COLUMNS; }
    /* 行数与输出像素尺寸。 */
    int rows = xu_row_count(info.width, info.height, columns, XU_CELL_W, XU_CELL_H);
    if (rows <= 0)
    {
        wcsncpy(res->error, L"无法计算字符行数（源分辨率异常）", 511);
        res->error[511] = 0;
        return 1;
    }
    int outW = columns * XU_CELL_W;
    int outH = rows * XU_CELL_H;
    /* 帧率限制 1~60。 */
    int fps = cfg->fps;
    if (fps < 1) { fps = 1; }
    if (fps > 60) { fps = 60; }
    /* 期望帧数（64 位）：用于“是否被截断”的判定；时长未知时为 0，跳过比例校验。 */
    unsigned long long expected = 0;
    if (info.duration > 0.0) { expected = (unsigned long long)(info.duration * (double)fps + 0.5); }
    /* 一帧网格的字节数（解码端输出）。 */
    size_t frameBytes = (size_t)columns * (size_t)rows * 3u;
    /* 一帧字符画的字节数（编码端输入）。 */
    size_t artBytes = (size_t)outW * (size_t)outH * 3u;
    /* 防御：尺寸异常时直接报错，而不是 malloc 一个天文数字。 */
    if (frameBytes == 0 || artBytes == 0 || artBytes > XU_MAX_OUT_BYTES)
    {
        wcsncpy(res->error, L"输出尺寸过大，请减小列数", 511);
        res->error[511] = 0;
        return 1;
    }
    /* 只有源视频真的有音轨且用户勾选时才保留音频。 */
    int withAudio = (cfg->include_audio && info.has_audio) ? 1 : 0;
    /* 封装格式与临时文件扩展名。 */
    const wchar_t* ext = cfg->matroska ? L"mkv" : L"mp4";

    /* 临时文件与目标同目录，保证最后 MoveFile 是同一卷上的原子改名。 */
    wchar_t base[XU_PATH_MAX], tag[16];
    xu_path_basename(cfg->output, base, XU_PATH_MAX);
    /* 去掉扩展名，拼出 “.<主名>-ascii-<随机码>.<ext>” 这样的隐藏临时文件。 */
    wchar_t* dot = wcsrchr(base, L'.');
    if (dot != NULL && dot != base) { *dot = 0; }
    /* 随机码保证并发导出也不会撞名。 */
    xu_random_tag(tag, 16);
    /* 拼临时路径。 */
    wchar_t tempPath[XU_PATH_MAX];
    swprintf(tempPath, (size_t)XU_PATH_MAX, L"%ls\\.%ls-ascii-%ls.%ls", outDir, base, tag, ext);
    /* 两个子进程的日志放临时目录（长视频导出几小时，日志可能很大）。 */
    wchar_t tempDir[XU_PATH_MAX];
    DWORD tn = GetTempPathW((DWORD)XU_PATH_MAX, tempDir);
    if (tn == 0 || tn >= (DWORD)XU_PATH_MAX) { wcsncpy(tempDir, L".", XU_PATH_MAX); }
    wchar_t decLog[XU_PATH_MAX], encLog[XU_PATH_MAX];
    swprintf(decLog, (size_t)XU_PATH_MAX, L"%lsxu-decode-%ls.log", tempDir, tag);
    swprintf(encLog, (size_t)XU_PATH_MAX, L"%lsxu-encode-%ls.log", tempDir, tag);

    /* 渲染网格用的缓冲，整段导出复用一份，避免每帧 malloc。 */
    uint8_t* grid = (uint8_t*)malloc(frameBytes);
    /* 字符画缓冲同理。 */
    uint8_t* art = (uint8_t*)malloc(artBytes);
    if (grid == NULL || art == NULL)
    {
        free(grid);
        free(art);
        wcsncpy(res->error, L"内存不足，无法导出", 511);
        res->error[511] = 0;
        return 1;
    }
    /* 图集（渲染必需）。 */
    XuAtlas atlas;
    memset(&atlas, 0, sizeof(atlas));
    xu_atlas_init(&atlas);

    /* 解码参数：把输入按 fps 缩放到“列×行”的小网格，输出原始 RGB 字节流。 */
    wchar_t decArgs[XU_CMD_MAX];
    swprintf(decArgs, (size_t)XU_CMD_MAX,
             L"-hide_banner -nostdin -v error -i \"%ls\" -map 0:v:0 -an "
             L"-vf scale=%d:%d:flags=lanczos,fps=%d -f rawvideo -pix_fmt rgb24 pipe:1",
             cfg->input, columns, rows, fps);
    /* 拼完整命令行。 */
    wchar_t decCmd[XU_CMD_MAX];
    swprintf(decCmd, (size_t)XU_CMD_MAX, L"\"%ls\" %ls", tools->ffmpeg, decArgs);

    /* 收集每个编码器的失败原因，最后一起报给用户。 */
    wchar_t failures[512 * 5];
    failures[0] = 0;
    /* 候选编码器列表。 */
    wchar_t candidates[5][32];
    int candCount = encoder_candidates(cfg->encoder_pref, cfg->hevc, candidates);

    /* 逐个尝试候选编码器。 */
    for (int ci = 0; ci < candCount; ++ci)
    {
        /* 每次尝试前先看用户是否已经点了取消。 */
        if (cancel != NULL && cancel(user))
        {
            wcscpy(res->error, L"已取消导出");
            free(grid);
            free(art);
            return 2;
        }

        /* 提示“正在检测编码器”（GPU 不可用时会自动回退）。 */
        if (prog != NULL)
        {
            wchar_t msg[128];
            swprintf(msg, 128, L"正在检测编码器 %ls（GPU 失败自动回退 CPU）", candidates[ci]);
            prog(user, 0, expected, msg);
        }
        /* 实测编码器是否真的能用：只查 -encoders 列表会误判（驱动不匹配时初始化仍失败）。 */
        if (!xu_probe_encoder(tools, candidates[ci], outW, outH))
        {
            /* 记录原因并试下一个。 */
            wchar_t one[256];
            swprintf(one, 256, L"%ls 不可用；", candidates[ci]);
            wcsncat(failures, one, 512 * 5 - wcslen(failures) - 1);
            continue;
        }

        /* 组装编码命令（每个编码器一套完整命令，避免参数顺序错乱）。 */
        XuWStr enc;
        xu_ws_init(&enc);
        /* 程序名与全局参数。 */
        xu_ws_addf(&enc, L"\"%ls\" -hide_banner -nostdin -v error -y", tools->ffmpeg);
        /* 从 stdin 读原始帧：尺寸、帧率都必须显式给出，否则 ffmpeg 猜不出来。 */
        xu_ws_addf(&enc, L" -f rawvideo -pix_fmt rgb24 -s %dx%d -r %d -i pipe:0", outW, outH, fps);
        if (withAudio)
        {
            /* 音频来自第二个输入。
             * -af apad：音频不够长就无限补静音；
             * -shortest：等“视频输入”结束时收尾。
             * 两者配合，输出长度由视频决定，这才是长视频不被截断的关键。 */
            xu_ws_add(&enc, L" -i");
            xu_ws_add_arg(&enc, cfg->input);
            xu_ws_add(&enc, L" -map 0:v:0 -map 1:a:0? -c:a aac -b:a 192k -af apad -shortest");
        }
        else
        {
            /* 没有音频只映射视频流，避免把封面图之类误当输入。 */
            xu_ws_add(&enc, L" -map 0:v:0");
        }
        /* 编码器与质量参数。 */
        wchar_t qargs[128];
        quality_args(candidates[ci], cfg->quality, qargs, 128);
        xu_ws_addf(&enc, L" -c:v %ls ", candidates[ci]);
        xu_ws_add(&enc, qargs);
        /* 字符画是 RGB，必须转成 yuv420p 才能被绝大多数播放器/硬件解码。 */
        xu_ws_add(&enc, L" -pix_fmt yuv420p");
        if (cfg->hevc && !cfg->matroska)
        {
            /* hvc1 标签让 QuickTime/Safari 也能识别 MP4 里的 HEVC。 */
            xu_ws_add(&enc, L" -tag:v hvc1");
        }
        if (!cfg->matroska)
        {
            /* faststart：索引放文件头，网页/流式播放不用先下完整个文件。 */
            xu_ws_add(&enc, L" -movflags +faststart");
        }
        /* 输出格式与临时路径。 */
        xu_ws_addf(&enc, L" -f %ls \"%ls\"", cfg->matroska ? L"matroska" : L"mp4", tempPath);

        /* 打开日志文件前先删掉上一轮残留（同一 tag 不会重复，但保险）。 */
        xu_delete_file(decLog);
        xu_delete_file(encLog);

        /* 启动两个子进程。 */
        XuProc dec, encp;
        memset(&dec, 0, sizeof(dec));
        memset(&encp, 0, sizeof(encp));
        if (!xu_proc_spawn(&dec, tools->ffmpeg, decCmd, 1, 0, decLog))
        {
            xu_ws_free(&enc);
            swprintf(res->error, 512, L"无法启动解码进程：%ls", decCmd);
            free(grid);
            free(art);
            return 1;
        }
        if (!xu_proc_spawn(&encp, tools->ffmpeg, xu_ws_str(&enc), 0, 1, encLog))
        {
            /* 编码进程起不来：先杀解码进程，再清理临时文件。 */
            xu_proc_kill(&dec);
            xu_ws_free(&enc);
            swprintf(res->error, 512, L"无法启动编码进程（编码器 %ls）", candidates[ci]);
            xu_delete_file(tempPath);
            free(grid);
            free(art);
            return 1;
        }
        /* 命令行已经交给系统，这里可以释放字符串。 */
        xu_ws_free(&enc);

        /* 进度提示。 */
        if (prog != NULL)
        {
            wchar_t msg[128];
            swprintf(msg, 128, L"使用 %ls 导出（%dx%d，%d 列 × %d 行）", candidates[ci], outW, outH, columns, rows);
            prog(user, 0, expected, msg);
        }

        /* 帧计数用 64 位（长视频 3 小时 × 60fps 也只有 64 万，但规范要求 64 位）。 */
        unsigned long long frames = 0;
        /* 这次尝试的错误详情。 */
        wchar_t err[512];
        err[0] = 0;
        /* 是否属于“截断/时长异常”：这类错误不再尝试其它编码器，直接报给用户。 */
        int fatal = 0;
        /* 上次上报进度的时刻，用于节流（每 0.4 秒一次，避免刷屏/消息队列爆掉）。 */
        DWORD lastReport = GetTickCount();
        /* 逐帧循环。 */
        for (;;)
        {
            /* 用户取消：立刻收工。 */
            if (cancel != NULL && cancel(user))
            {
                /* 结束两个子进程并删除临时文件。 */
                xu_proc_kill(&dec);
                xu_proc_kill(&encp);
                xu_delete_file(tempPath);
                xu_delete_file(decLog);
                xu_delete_file(encLog);
                wcscpy(res->error, L"已取消导出");
                free(grid);
                free(art);
                return 2;
            }
            /* 阻塞读满一帧；读不满说明解码器 EOF。 */
            size_t got = xu_read_full(dec.out_read, grid, frameBytes);
            if (got < frameBytes) { break; }

            /* 编码器提前退出（通常是参数不支持/磁盘满）：立即失败，不要继续空转。 */
            if (WaitForSingleObject(encp.proc, 0) == WAIT_OBJECT_0)
            {
                wchar_t tail[512];
                read_log_tail(encLog, tail, 512);
                swprintf(err, 512, L"编码器提前退出：%ls", tail);
                break;
            }

            /* 渲染这一帧字符画。 */
            xu_render_grid(&atlas, grid, columns, rows, XU_CELL_W, XU_CELL_H, cfg->fill_bg, art);
            /* 阻塞写入编码器 stdin；失败说明管道断了。 */
            if (!write_full(encp.in_write, art, artBytes))
            {
                wchar_t tail[512];
                read_log_tail(encLog, tail, 512);
                swprintf(err, 512, L"写入编码器失败：%ls", tail);
                break;
            }
            /* 帧计数 +1。 */
            ++frames;

            /* 节流上报进度。 */
            DWORD now = GetTickCount();
            if (prog != NULL && (now - lastReport) >= 400)
            {
                lastReport = now;
                wchar_t msg[160];
                if (expected > 0)
                {
                    swprintf(msg, 160, L"正在渲染第 %llu / %llu 帧", frames, expected);
                }
                else
                {
                    swprintf(msg, 160, L"正在渲染第 %llu 帧", frames);
                }
                prog(user, frames, expected, msg);
            }
        }

        /* 如果没有错误，进入校验阶段；有错误就直接走失败清理。 */
        if (err[0] == 0)
        {
            /* 1) 解码器必须正常退出（退出码 0 才代表解码完整）。 */
            DWORD decRc = 0;
            if (!xu_proc_wait(&dec, 60000, &decRc) || decRc != 0)
            {
                wchar_t tail[512];
                read_log_tail(decLog, tail, 512);
                swprintf(err, 512, L"视频解码失败（退出码 %lu）：%ls", (unsigned long)decRc, tail);
            }
        }
        if (err[0] == 0)
        {
            /* 2) 帧数校验：长视频截断的核心防线。
             * 期望帧数 = 时长 × fps；少 2% 以上就认为解码/编码中断。 */
            if (expected > 0 && (double)frames < (double)expected * 0.98)
            {
                swprintf(err, 512, L"导出中断：只得到 %llu 帧，期望约 %llu 帧（视频未导出完整）",
                         frames, expected);
                /* 标记为致命：换编码器也不会有用，直接把真实原因抛给用户。 */
                fatal = 1;
            }
            else if (frames == 0)
            {
                wcsncpy(err, L"解码器没有输出任何视频帧", 511);
                err[511] = 0;
                fatal = 1;
            }
        }
        if (err[0] == 0)
        {
            /* 3) 关闭编码器 stdin，通知它“没有更多帧”，然后等它收尾。 */
            if (encp.in_write != NULL)
            {
                CloseHandle(encp.in_write);
                encp.in_write = NULL;
            }
            DWORD encRc = 0;
            if (!xu_proc_wait(&encp, 1800000, &encRc) || encRc != 0)
            {
                wchar_t tail[512];
                read_log_tail(encLog, tail, 512);
                swprintf(err, 512, L"视频编码失败（退出码 %lu）：%ls", (unsigned long)encRc, tail);
            }
        }
        if (err[0] == 0)
        {
            /* 4) 产物必须存在且不是空壳。 */
            long long fsz = xu_file_size(tempPath);
            if (fsz < 1024)
            {
                swprintf(err, 512, L"编码器没有生成有效的输出文件（%lld 字节）", fsz);
            }
        }
        if (err[0] == 0)
        {
            /* 5) 二次探测时长：与“写入帧数 / 帧率”比对，容差 1.5% 且不少于 0.5 秒。
             * 这一步能抓住“封装层异常/尾部丢失”这类帧数看不出问题的情况。 */
            XuMediaInfo produced;
            xu_probe_media(tools, tempPath, &produced);
            double want = (double)frames / (double)fps;
            if (produced.duration > 0.0)
            {
                double diff = produced.duration - want;
                if (diff < 0.0) { diff = -diff; }
                double tol = want * 0.015;
                if (tol < 0.5) { tol = 0.5; }
                if (diff > tol)
                {
                    swprintf(err, 512, L"导出结果时长异常：%.2f 秒，应为 %.2f 秒", produced.duration, want);
                    fatal = 1;
                }
            }
        }

        if (err[0] == 0)
        {
            /* 6) 原子改名：目标同名时自动加 _1，绝不覆盖用户已有文件。 */
            wchar_t target[XU_PATH_MAX];
            xu_unique_path(cfg->output, target, XU_PATH_MAX);
            if (!MoveFileW(tempPath, target))
            {
                swprintf(err, 512, L"无法写入目标文件：%ls", target);
            }
            else
            {
                /* 全部成功：回收进程、释放缓冲、回填结果。 */
                xu_proc_close(&dec);
                xu_proc_close(&encp);
                /* 日志已经没有价值，删掉保持临时目录干净。 */
                xu_delete_file(decLog);
                xu_delete_file(encLog);
                /* 回填结果（帧数、编码器、真实路径）。 */
                wcsncpy(res->encoder, candidates[ci], 63);
                res->encoder[63] = 0;
                res->frames = frames;
                wcsncpy(res->output, target, XU_PATH_MAX - 1);
                res->output[XU_PATH_MAX - 1] = 0;
                /* 100% 进度。 */
                if (prog != NULL)
                {
                    wchar_t msg[160];
                    swprintf(msg, 160, L"导出完成，共 %llu 帧（%ls）", frames, candidates[ci]);
                    prog(user, frames, frames, msg);
                }
                /* 释放缓冲并返回成功。 */
                free(grid);
                free(art);
                return 0;
            }
        }

        /* 到这里说明这次尝试失败：结束子进程、删临时文件与日志。 */
        xu_proc_kill(&dec);
        xu_proc_kill(&encp);
        /* 主动关闭 stdin（如果还没关），让编码器尽快退出。 */
        xu_delete_file(tempPath);
        /* 记录失败原因。 */
        {
            wchar_t one[768];
            swprintf(one, 768, L"%ls 失败：%ls\n", candidates[ci], err);
            wcsncat(failures, one, 512 * 5 - wcslen(failures) - 1);
        }
        /* 致命错误（截断/时长异常）直接返回，不再试其它编码器。 */
        if (fatal)
        {
            wcsncpy(res->error, err, 511);
            res->error[511] = 0;
            xu_delete_file(decLog);
            xu_delete_file(encLog);
            free(grid);
            free(art);
            return 1;
        }
    }

    /* 所有编码器都失败：把汇总原因报给用户。 */
    swprintf(res->error, 512, L"所有编码器均失败：\n%ls", failures);
    /* 清理缓冲与日志。 */
    xu_delete_file(decLog);
    xu_delete_file(encLog);
    free(grid);
    free(art);
    return 1;
}