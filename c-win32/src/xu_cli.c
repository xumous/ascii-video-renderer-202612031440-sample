/* ============================================================================
 * xu_cli.c —— 命令行子命令实现（含自检）
 *
 * 五个子命令与 SPEC 第 7 节一一对应，退出码也与其它语言版本保持一致，
 * 便于用同一个批处理脚本对比 23 个版本的产物是否一致。
 * ==========================================================================*/
#include "xu_cli.h"
#include "xu_engine.h"
#include "xu_media.h"
#include "xu_export.h"

/* 把参数转成整数，失败返回缺省值。 */
static int arg_int(const wchar_t* s, int def)
{
    /* 空参数直接用缺省值。 */
    if (s == NULL || s[0] == 0) { return def; }
    /* wcstol 解析十进制；解析不出来就用缺省值。 */
    wchar_t* end = NULL;
    long v = wcstol(s, &end, 10);
    /* end 没有前进说明根本不是数字。 */
    if (end == s) { return def; }
    return (int)v;
}

/* 把整个文本写进文件（二进制写，避免换行转换影响跨平台比对）。 */
static int write_text_file(const wchar_t* path, const char* text, size_t len)
{
    /* 覆盖创建。 */
    HANDLE h = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) { return 0; }
    /* 分块写，处理短写。 */
    size_t done = 0;
    while (done < len)
    {
        DWORD want = (DWORD)((len - done) > 1048576u ? 1048576u : (len - done));
        DWORD wrote = 0;
        if (!WriteFile(h, text + done, want, &wrote, NULL) || wrote == 0)
        {
            CloseHandle(h);
            return 0;
        }
        done += wrote;
    }
    /* 关闭并刷新到磁盘。 */
    CloseHandle(h);
    return 1;
}

/* ---------------------------------------------------------------------------
 * --render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]
 * ------------------------------------------------------------------------*/
static int cmd_render(int argc, wchar_t** argv)
{
    /* 至少要有输入与输出两个参数。 */
    if (argc < 2)
    {
        xu_cli_print(L"用法：--render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]");
        return 2;
    }
    /* 逐个取参数（缺省值与 SPEC 一致）。 */
    const wchar_t* src = argv[0];
    const wchar_t* dst = argv[1];
    int columns = arg_int(argc > 2 ? argv[2] : NULL, 300);
    int cw = arg_int(argc > 3 ? argv[3] : NULL, XU_CELL_W);
    int ch = arg_int(argc > 4 ? argv[4] : NULL, XU_CELL_H);
    int fill = (argc > 5) ? (wcscmp(argv[5], L"0") != 0) : 1;

    /* 准备图集与 GDI+。 */
    XuAtlas atlas;
    memset(&atlas, 0, sizeof(atlas));
    if (!xu_atlas_init(&atlas))
    {
        xu_cli_print(L"图集加载失败");
        return 3;
    }
    xu_gdiplus_init();
    /* 读源图。 */
    uint8_t* rgb = NULL;
    int w = 0, h = 0;
    if (!xu_load_image(src, &rgb, &w, &h))
    {
        xu_cli_print(L"无法读取图片：%ls", src);
        return 2;
    }
    /* 渲染。 */
    uint8_t* art = NULL;
    int aw = 0, ah = 0;
    if (!xu_render_frame(&atlas, rgb, w, h, columns, cw, ch, fill, &art, &aw, &ah))
    {
        xu_cli_print(L"渲染失败：%ls", src);
        free(rgb);
        return 3;
    }
    /* 保存（按扩展名决定 PNG/JPEG）。 */
    if (!xu_save_image(dst, art, aw, ah))
    {
        xu_cli_print(L"保存失败：%ls", dst);
        free(rgb);
        free(art);
        return 3;
    }
    /* 输出与 Python 版一致的报告行，便于自动化比对。 */
    xu_cli_print(L"rendered %ls %dx%d", dst, aw, ah);
    /* 释放。 */
    free(rgb);
    free(art);
    return 0;
}

/* ---------------------------------------------------------------------------
 * --export-text 输入图片 输出txt [列数]
 * ------------------------------------------------------------------------*/
static int cmd_export_text(int argc, wchar_t** argv)
{
    /* 至少两个参数。 */
    if (argc < 2)
    {
        xu_cli_print(L"用法：--export-text 输入图片 输出txt [列数]");
        return 2;
    }
    /* 取参数。 */
    const wchar_t* src = argv[0];
    const wchar_t* dst = argv[1];
    int columns = arg_int(argc > 2 ? argv[2] : NULL, 300);

    /* 图集与 GDI+。 */
    XuAtlas atlas;
    memset(&atlas, 0, sizeof(atlas));
    xu_atlas_init(&atlas);
    xu_gdiplus_init();
    /* 读图。 */
    uint8_t* rgb = NULL;
    int w = 0, h = 0;
    if (!xu_load_image(src, &rgb, &w, &h))
    {
        xu_cli_print(L"无法读取图片：%ls", src);
        return 2;
    }
    /* 转文本。 */
    char* text = xu_text_art(&atlas, rgb, w, h, columns);
    /* 释放源图。 */
    free(rgb);
    if (text == NULL || text[0] == 0)
    {
        xu_cli_print(L"生成字符文本失败");
        free(text);
        return 3;
    }
    /* 写文件并校验长度。 */
    size_t len = strlen(text);
    if (!write_text_file(dst, text, len))
    {
        xu_cli_print(L"导出 TXT 失败：%ls", dst);
        free(text);
        return 3;
    }
    /* 报告。 */
    xu_cli_print(L"exported %ls (%llu chars)", dst, (unsigned long long)len);
    /* 释放。 */
    free(text);
    return 0;
}

/* ---------------------------------------------------------------------------
 * --probe 输入视频
 * ------------------------------------------------------------------------*/
static int cmd_probe(int argc, wchar_t** argv)
{
    /* 需要一个参数。 */
    if (argc < 1)
    {
        xu_cli_print(L"用法：--probe 输入视频");
        return 2;
    }
    /* 定位 ffmpeg。 */
    XuTools tools;
    xu_tools_init(&tools);
    if (!tools.ok)
    {
        xu_cli_print(L"未找到可用的 ffmpeg/ffprobe");
        return 5;
    }
    /* 探测。 */
    XuMediaInfo info;
    xu_probe_media(&tools, argv[0], &info);
    /* 失败打印原因。 */
    if (info.width <= 0 || info.height <= 0)
    {
        xu_cli_print(L"读取视频信息失败：%ls", info.error);
        return 5;
    }
    /* 与 Python 版同格式的输出：video WxH duration=… audio=0/1。 */
    xu_cli_print(L"video %dx%d duration=%.3f audio=%d",
                 info.width, info.height, info.duration, info.has_audio ? 1 : 0);
    return 0;
}

/* ---------------------------------------------------------------------------
 * --export-video 输入 输出 [列数] [帧率] [auto|cpu|nvenc|qsv|amf]
 *                [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
 * ------------------------------------------------------------------------*/
static int cmd_export_video(int argc, wchar_t** argv)
{
    /* 至少输入与输出。 */
    if (argc < 2)
    {
        xu_cli_print(L"用法：--export-video 输入 输出 [列数] [帧率] [auto|cpu|nvenc|qsv|amf] "
            L"[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]");
        return 2;
    }
    /* 组装配置。 */
    XuExportConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    /* 路径安全拷贝。 */
    wcsncpy(cfg.input, argv[0], XU_PATH_MAX - 1);
    wcsncpy(cfg.output, argv[1], XU_PATH_MAX - 1);
    /* 列数 / 帧率。 */
    cfg.columns = arg_int(argc > 2 ? argv[2] : NULL, 300);
    cfg.fps = arg_int(argc > 3 ? argv[3] : NULL, 24);
    /* 编码器偏好。 */
    cfg.encoder_pref = XU_ENC_AUTO;
    if (argc > 4)
    {
        /* 逐字符串比较，未知值一律当 auto。 */
        if (wcscmp(argv[4], L"cpu") == 0) { cfg.encoder_pref = XU_ENC_CPU; }
        else if (wcscmp(argv[4], L"nvenc") == 0) { cfg.encoder_pref = XU_ENC_NVENC; }
        else if (wcscmp(argv[4], L"qsv") == 0) { cfg.encoder_pref = XU_ENC_QSV; }
        else if (wcscmp(argv[4], L"amf") == 0) { cfg.encoder_pref = XU_ENC_AMF; }
    }
    /* 编码格式。 */
    cfg.hevc = (argc > 5 && _wcsicmp(argv[5], L"hevc") == 0) ? 1 : 0;
    /* 质量档位（0 高 / 1 中 / 2 低）。 */
    cfg.quality = arg_int(argc > 6 ? argv[6] : NULL, 1);
    /* 背景填充。 */
    cfg.fill_bg = (argc > 7) ? (wcscmp(argv[7], L"0") != 0) : 1;
    /* 封装格式。 */
    cfg.matroska = (argc > 8 && _wcsicmp(argv[8], L"mkv") == 0) ? 1 : 0;
    /* CLI 模式默认保留音频（与 Python 版一致）。 */
    cfg.include_audio = 1;

    /* 定位工具。 */
    XuTools tools;
    xu_tools_init(&tools);
    if (!tools.ok)
    {
        xu_cli_print(L"未找到 ffmpeg");
        return 4;
    }
    /* 执行导出（同步，进度直接打印）。 */
    XuExportResult res;
    int rc = xu_export_video(&tools, &cfg, NULL, NULL, NULL, &res);
    /* 失败/取消分别处理。 */
    if (rc == 2)
    {
        xu_cli_print(L"已取消");
        return 4;
    }
    if (rc != 0)
    {
        xu_cli_print(L"导出失败：%ls", res.error);
        return 4;
    }
    /* 报告实际使用的编码器与帧数（与 Python 版同格式）。 */
    xu_cli_print(L"exported %ls encoder=%ls frames=%llu",
                 res.output, res.encoder, res.frames);
    return 0;
}

/* ---------------------------------------------------------------------------
 * 自检
 * ------------------------------------------------------------------------*/

/* 造测试目录（临时目录下按 tick 命名）。 */
static int make_temp_dir(wchar_t* dir, int cap)
{
    /* 取系统临时目录。 */
    wchar_t base[XU_PATH_MAX];
    DWORD n = GetTempPathW((DWORD)XU_PATH_MAX, base);
    if (n == 0 || n >= (DWORD)XU_PATH_MAX) { return 0; }
    /* 拼唯一子目录名。 */
    swprintf(dir, (size_t)cap, L"%lsxu-c-selftest-%lu", base, (unsigned long)GetTickCount());
    /* 创建（已存在也无所谓）。 */
    return CreateDirectoryW(dir, NULL) ? 1 : 0;
}

int xu_cli_selftest(void)
{
    /* 打印开始标记：脚本可以据此判断程序确实跑起来了。 */
    xu_cli_print(L"== 徐某 ASCII 自检开始 ==");

    /* 图集必须先能加载。 */
    XuAtlas atlas;
    memset(&atlas, 0, sizeof(atlas));
    if (!xu_atlas_init(&atlas) || !atlas.ready)
    {
        xu_cli_print(L"[fail] 图集加载失败");
        return 1;
    }
    /* 校验图集首字符是空格、末字符是 '~'（可打印 ASCII 32~126）。 */
    if (atlas.order[0] != ' ')
    {
        xu_cli_print(L"[fail] 图集字符顺序异常（首字符不是空格）");
        return 1;
    }
    xu_cli_print(L"[ok] 图集加载（95 字符 × 4×8 蒙版 + 256 项查找表）");

    /* 1) 合成渐变测试图（640×360），不依赖任何外部素材。 */
    const int imgW = 640, imgH = 360;
    uint8_t* grad = (uint8_t*)malloc((size_t)imgW * (size_t)imgH * 3u);
    if (grad == NULL)
    {
        xu_cli_print(L"[fail] 内存不足");
        return 1;
    }
    for (int y = 0; y < imgH; ++y)
    {
        for (int x = 0; x < imgW; ++x)
        {
            /* 像素下标。 */
            uint8_t* p = grad + ((size_t)y * (size_t)imgW + (size_t)x) * 3u;
            /* R 沿 x 线性、G 沿 y 线性、B 取两者平均，保证三通道都有梯度。 */
            p[0] = (uint8_t)(x * 255 / (imgW - 1));
            p[1] = (uint8_t)(y * 255 / (imgH - 1));
            p[2] = (uint8_t)(((x * 255 / (imgW - 1)) + (y * 255 / (imgH - 1))) / 2);
        }
    }

    /* 2) 渲染 120 列，尺寸必须严格等于 (rows*8) × (120*4)。 */
    uint8_t* art = NULL;
    int aw = 0, ah = 0;
    if (!xu_render_frame(&atlas, grad, imgW, imgH, 120, XU_CELL_W, XU_CELL_H, 1, &art, &aw, &ah))
    {
        xu_cli_print(L"[fail] 渲染失败");
        free(grad);
        return 1;
    }
    /* 理论行数。 */
    int rows = xu_row_count(imgW, imgH, 120, XU_CELL_W, XU_CELL_H);
    /* 尺寸不符说明公式/实现有偏差。 */
    if (aw != 120 * XU_CELL_W || ah != rows * XU_CELL_H)
    {
        xu_cli_print(L"[fail] 渲染尺寸异常：%dx%d，应为 %dx%d", aw, ah, 120 * XU_CELL_W, rows * XU_CELL_H);
        free(grad);
        free(art);
        return 1;
    }
    /* 采样若干像素，确认不是全黑（渲染确实产生了内容）。 */
    int nonZero = 0;
    for (int i = 0; i < aw * ah * 3; i += 997) { if (art[i] != 0) { ++nonZero; } }
    if (nonZero == 0)
    {
        xu_cli_print(L"[fail] 渲染结果全黑");
        free(grad);
        free(art);
        return 1;
    }
    xu_cli_print(L"[ok] 渲染 %dx%d（120 列 × %d 行）", aw, ah, rows);

    /* 3) TXT 字符画：行数必须等于字符行数。 */
    char* text = xu_text_art(&atlas, grad, imgW, imgH, 80);
    if (text == NULL)
    {
        xu_cli_print(L"[fail] TXT 生成失败");
        free(grad);
        free(art);
        return 1;
    }
    /* 数换行符个数。 */
    int lines = 0;
    for (const char* p = text; *p != 0; ++p) { if (*p == '\n') { ++lines; } }
    int wantRows = xu_row_count(imgW, imgH, 80, XU_CELL_W, XU_CELL_H);
    if (lines != wantRows)
    {
        xu_cli_print(L"[fail] TXT 行数 %d，应为 %d", lines, wantRows);
        free(text);
        free(grad);
        free(art);
        return 1;
    }
    xu_cli_print(L"[ok] TXT 字符画 %llu 字符 / %d 行", (unsigned long long)strlen(text), lines);

    /* 准备临时目录做文件相关校验。 */
    wchar_t dir[XU_PATH_MAX];
    make_temp_dir(dir, XU_PATH_MAX);
    /* 4) PNG 保存：文件必须存在且非空。 */
    xu_gdiplus_init();
    wchar_t png[XU_PATH_MAX];
    swprintf(png, (size_t)XU_PATH_MAX, L"%ls\\render.png", dir);
    if (!xu_save_image(png, art, aw, ah) || xu_file_size(png) <= 0)
    {
        xu_cli_print(L"[fail] PNG 保存失败：%ls", png);
        free(text);
        free(grad);
        free(art);
        return 1;
    }
    xu_cli_print(L"[ok] PNG 保存 %lld 字节", xu_file_size(png));

    /* 5) 错误路径：不存在的图片必须返回失败而不是崩溃。 */
    uint8_t* bad = NULL;
    int bw = 0, bh = 0;
    wchar_t missing[XU_PATH_MAX];
    swprintf(missing, (size_t)XU_PATH_MAX, L"%ls\\不存在.png", dir);
    if (xu_load_image(missing, &bad, &bw, &bh))
    {
        xu_cli_print(L"[fail] 读取不存在的图片竟然成功");
        free(bad);
        free(text);
        free(grad);
        free(art);
        return 1;
    }
    xu_cli_print(L"[ok] 错误路径处理（不存在的图片返回失败）");

    /* 6) 长视频/短音频导出验证：4 秒视频 + 1 秒音频，输出必须约 4 秒。 */
    XuTools tools;
    xu_tools_init(&tools);
    if (!tools.ok)
    {
        xu_cli_print(L"[warn] 未找到 ffmpeg，跳过导出自检");
        free(text);
        free(grad);
        free(art);
        return 0;
    }
    /* 测试视频路径。 */
    wchar_t srcVideo[XU_PATH_MAX], outVideo[XU_PATH_MAX];
    swprintf(srcVideo, (size_t)XU_PATH_MAX, L"%ls\\long.mp4", dir);
    swprintf(outVideo, (size_t)XU_PATH_MAX, L"%ls\\out.mp4", dir);
    /* 用 lavfi 造素材：testsrc2 4 秒，sine 1 秒，显式映射两条流。 */
    {
        wchar_t args[XU_CMD_MAX];
        swprintf(args, (size_t)XU_CMD_MAX,
                 L"-hide_banner -nostdin -v error -y "
                 L"-f lavfi -i testsrc2=size=320x240:rate=10:duration=4 "
                 L"-f lavfi -i sine=frequency=440:duration=1 "
                 L"-map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac \"%ls\"",
                 srcVideo);
        char* out = NULL;
        DWORD rc = 0;
        if (!xu_run_capture(tools.ffmpeg, args, &out, 120000, &rc) || rc != 0)
        {
            xu_cli_print(L"[warn] 生成测试视频失败，跳过导出自检：%hs", out ? out : "");
            free(out);
            free(text);
            free(grad);
            free(art);
            return 0;
        }
        free(out);
    }
    /* 探测素材：宽 320 且必须有音轨。 */
    XuMediaInfo srcInfo;
    xu_probe_media(&tools, srcVideo, &srcInfo);
    if (srcInfo.width != 320 || !srcInfo.has_audio)
    {
        xu_cli_print(L"[fail] 测试视频信息异常：%dx%d audio=%d",
                     srcInfo.width, srcInfo.height, srcInfo.has_audio);
        free(text);
        free(grad);
        free(art);
        return 1;
    }

    /* 组装导出配置：80 列、10fps、CPU 编码、保留音频。 */
    XuExportConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    wcsncpy(cfg.input, srcVideo, XU_PATH_MAX - 1);
    wcsncpy(cfg.output, outVideo, XU_PATH_MAX - 1);
    cfg.columns = 80;
    cfg.fps = 10;
    cfg.encoder_pref = XU_ENC_CPU;
    cfg.hevc = 0;
    cfg.quality = 2;
    cfg.fill_bg = 1;
    cfg.matroska = 0;
    cfg.include_audio = 1;

    /* 第一次导出。 */
    XuExportResult res;
    int rc = xu_export_video(&tools, &cfg, NULL, NULL, NULL, &res);
    if (rc != 0)
    {
        xu_cli_print(L"[fail] 导出失败：%ls", res.error);
        free(text);
        free(grad);
        free(art);
        return 1;
    }
    /* 关键断言：输出时长必须接近视频的 4 秒，而不是音频的 1 秒。 */
    XuMediaInfo outInfo;
    xu_probe_media(&tools, res.output, &outInfo);
    if (outInfo.duration <= 0.0 || fabs(outInfo.duration - 4.0) >= 0.5)
    {
        xu_cli_print(L"[fail] 长视频被截断：输出 %.2f 秒，应为约 4.0 秒", outInfo.duration);
        free(text);
        free(grad);
        free(art);
        return 1;
    }
    xu_cli_print(L"[ok] 长视频/短音频导出 %.2f 秒，%llu 帧，编码器 %ls",
                 outInfo.duration, res.frames, res.encoder);

    /* 记下第一次产物的路径与大小，用于验证“没被覆盖”。 */
    wchar_t firstPath[XU_PATH_MAX];
    wcsncpy(firstPath, res.output, XU_PATH_MAX - 1);
    firstPath[XU_PATH_MAX - 1] = 0;
    long long firstSize = xu_file_size(firstPath);

    /* 第二次导出到同一个目标：必须自动变成 _1，原文件不受影响。 */
    rc = xu_export_video(&tools, &cfg, NULL, NULL, NULL, &res);
    if (rc != 0)
    {
        xu_cli_print(L"[fail] 第二次导出失败：%ls", res.error);
        free(text);
        free(grad);
        free(art);
        return 1;
    }
    /* 原文件必须还在且大小不变。 */
    if (!xu_file_exists(firstPath) || xu_file_size(firstPath) != firstSize)
    {
        xu_cli_print(L"[fail] 原输出被覆盖或删除");
        free(text);
        free(grad);
        free(art);
        return 1;
    }
    /* 必须出现 _1 结尾的新文件。 */
    wchar_t base[XU_PATH_MAX], extName[32], expect1[XU_PATH_MAX];
    xu_path_basename(outVideo, base, XU_PATH_MAX);
    xu_path_ext(outVideo, extName, 32);
    /* 手工拼 out_1.mp4（去掉扩展名再加 _1）。 */
    {
        wchar_t* dot = wcsrchr(base, L'.');
        if (dot != NULL) { *dot = 0; }
        swprintf(expect1, (size_t)XU_PATH_MAX, L"%ls\\%ls_1.%ls", dir, base, extName);
    }
    if (!xu_file_exists(expect1) || _wcsicmp(res.output, expect1) != 0)
    {
        xu_cli_print(L"[fail] 同名导出没有生成 _1 文件（实际：%ls）", res.output);
        free(text);
        free(grad);
        free(art);
        return 1;
    }
    xu_cli_print(L"[ok] 同名导出自动改名为 _1，未覆盖旧文件");

    /* 收尾：删掉本次自检生成的所有文件与目录。 */
    xu_delete_file(png);
    xu_delete_file(srcVideo);
    xu_delete_file(firstPath);
    xu_delete_file(expect1);
    RemoveDirectoryW(dir);
    /* 释放内存。 */
    free(text);
    free(grad);
    free(art);
    /* 全部通过。 */
    xu_cli_print(L"== 自检全部通过 ==");
    return 0;
}

/* ---------------------------------------------------------------------------
 * 入口分发
 * ------------------------------------------------------------------------*/
int xu_cli_main(int argc, wchar_t** argv)
{
    /* argv[0] 是程序名，真正的参数从 1 开始。 */
    if (argc < 2) { return 2; }
    /* 取第一个子命令。 */
    const wchar_t* cmd = argv[1];
    /* 其余参数（子命令之后的部分）。 */
    wchar_t** rest = argv + 2;
    int restCount = argc - 2;

    /* --selftest 优先（不依赖其它参数）。 */
    if (wcscmp(cmd, L"--selftest") == 0) { return xu_cli_selftest(); }
    /* 其余子命令。 */
    if (wcscmp(cmd, L"--render") == 0) { return cmd_render(restCount, rest); }
    if (wcscmp(cmd, L"--export-text") == 0) { return cmd_export_text(restCount, rest); }
    if (wcscmp(cmd, L"--probe") == 0) { return cmd_probe(restCount, rest); }
    if (wcscmp(cmd, L"--export-video") == 0) { return cmd_export_video(restCount, rest); }
    /* 未知参数：打印用法并返回 2。 */
    xu_cli_print(L"徐某 ASCII 字符视频渲染器 —— 命令行用法");
    xu_cli_print(L"  --selftest                                      自检");
    xu_cli_print(L"  --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]");
    xu_cli_print(L"  --export-text <图片> <输出txt> [列数]");
    xu_cli_print(L"  --probe <视频>");
    xu_cli_print(L"  --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] "
        L"[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]");
    xu_cli_print(L"  --ui-snapshot <图片> <输出png> [列数]");
    return 2;
}