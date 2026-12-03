/* ============================================================================
 * xu_ui.c —— Win32 原生界面实现（菜单 + 自绘画布 + 右侧控件面板 + 状态栏）
 *
 * 线程模型（很重要，写错就会卡界面或崩溃）：
 *   * 主线程：所有窗口消息、所有 GDI 绘制、所有控件的读写。
 *   * 播放线程：只做一件事——从 ffmpeg 解码管道里读满一帧网格，写进共享缓冲
 *     并递增序号；界面用定时器取最新帧，渲染跟不上就自动丢帧。
 *   * 导出线程：跑 xu_export_video（内部再起两个 ffmpeg 子进程），用
 *     PostMessage 把进度/完成消息发回主线程，绝不直接碰控件。
 *
 * 共享数据用 CRITICAL_SECTION 保护，停止播放时先置标志再终止子进程，
 * 等线程退出后才释放缓冲，避免 use-after-free。
 * ==========================================================================*/
#include "xu_ui.h"
#include "xu_engine.h"
#include "xu_media.h"
#include "xu_export.h"

#include <commctrl.h>
#include <commdlg.h>
#include <shellapi.h>

/* ---------------------------------------------------------------------------
 * 常量
 * ------------------------------------------------------------------------*/

/* 右侧面板宽度（像素）。 */
#define XU_PANEL_W 330
/* 面板内左右留白。 */
#define XU_MARGIN 10
/* 控件行高。 */
#define XU_BTN_H 28

/* 菜单命令 ID。 */
#define IDM_OPEN        1001
#define IDM_SAVE        1002
#define IDM_EXPORT      1003
#define IDM_TXT         1004
#define IDM_EXIT        1005
#define IDM_PLAY        1006
#define IDM_STOP        1007
#define IDM_PANEL       1008
#define IDM_ABOUT       1009
#define IDM_FIND_FFMPEG 1010

/* 控件 ID。 */
#define IDC_CANVAS      1100
#define IDC_STATUS      1101
#define IDC_BTN_OPEN    1201
#define IDC_BTN_PLAY    1202
#define IDC_BTN_STOP    1203
#define IDC_BTN_SAVE    1204
#define IDC_BTN_EXPORT  1205
#define IDC_BTN_TXT     1206
#define IDC_BTN_CANCEL  1207
#define IDC_BTN_FFMPEG  1208
#define IDC_SLD_COLS    1210
#define IDC_ED_COLS     1211
#define IDC_SLD_FPS     1212
#define IDC_ED_FPS      1213
#define IDC_SLD_VOL     1214
#define IDC_CHK_FILL    1215
#define IDC_CHK_AUDIO   1216
#define IDC_CMB_ENC     1217
#define IDC_CMB_CONT    1218
#define IDC_CMB_QUAL    1219
#define IDC_CMB_ACCEL   1220
#define IDC_PROGRESS    1221
#define IDC_VER_TEXT    1222
#define IDC_HINT_TEXT   1223
#define IDC_LBL_COLS    1230
#define IDC_LBL_FPS     1231
#define IDC_LBL_VOL     1232
#define IDC_LBL_ENC     1233
#define IDC_LBL_CONT    1234
#define IDC_LBL_QUAL    1235
#define IDC_LBL_ACCEL   1236

/* 定时器 ID。 */
#define IDT_TICK   1
#define IDT_SNAP   2

/* 自定义消息：导出线程 → 主线程。 */
#define WM_XU_PROGRESS (WM_APP + 1)
#define WM_XU_DONE     (WM_APP + 2)

/* ---------------------------------------------------------------------------
 * 应用状态
 * ------------------------------------------------------------------------*/
typedef struct XuUi
{
    HINSTANCE inst;
    HWND hwnd; /* 主窗口 */
    HWND canvas; /* 自绘画布 */
    HWND status; /* 状态栏 */
    HACCEL accel; /* 快捷键表 */

    /* 右侧控件。 */
    HWND btnOpen, btnPlay, btnStop, btnSave, btnExport, btnTxt, btnCancel, btnFfmpeg;
    HWND sldCols, edCols, sldFps, edFps, sldVol;
    HWND chkFill, chkAudio;
    HWND cmbEnc, cmbCont, cmbQual, cmbAccel;
    HWND lblCols, lblFps, lblVol, lblEnc, lblCont, lblQual, lblAccel;
    HWND progress, verText, hintText;
    int panelVisible; /* 1=显示右侧面板 */
    int syncing; /* 1=正在程序化设置控件，忽略 WM_HSCROLL 回声 */

    /* 工具与图集。 */
    XuTools tools;
    XuAtlas atlas;

    /* 当前媒体。 */
    wchar_t path[XU_PATH_MAX];
    int isImage; /* 1=静态图片，0=视频 */
    XuMediaInfo info;
    uint8_t* srcImage; /* 图片像素（改列数时重新渲染用） */
    int srcW, srcH;

    /* 参数。 */
    int columns, fps, volume, fillBg;

    /* 播放状态。 */
    HANDLE thPlay;
    XuProc dec; /* 解码进程 */
    XuProc aud; /* ffplay 音频进程 */
    volatile LONG stopFlag; /* 1=要求播放线程退出 */
    volatile LONG playing; /* 1=正在播放 */
    CRITICAL_SECTION lock; /* 保护 latest */
    uint8_t* latest; /* 最新一帧网格（cols×rows×3） */
    uint8_t* gridCopy; /* 主线程拷贝用的同尺寸缓冲 */
    int gridCols, gridRows; /* 上面两个缓冲的尺寸 */
    volatile LONG seq; /* 帧序号，用于“有没有新帧”判断 */
    LONG lastSeq; /* 上次渲染的序号 */
    volatile LONG framesRead; /* 已解码帧数（换算播放位置用） */
    double startOffset; /* 本次播放起点（秒） */

    /* 当前字符画。 */
    uint8_t* art;
    int artW, artH;
    int artValid;

    /* 导出状态。 */
    HANDLE thExport;
    volatile LONG exporting;
    volatile LONG cancelReq;
    volatile LONG exportRc;
    XuExportConfig expCfg;
    XuExportResult expResult;
    unsigned long long progCur, progTotal;
    wchar_t progMsg[160];

    /* 快照模式（--ui-snapshot）。 */
    int snapshotMode;
    wchar_t snapPath[XU_PATH_MAX];
} XuUi;

/* 全局唯一实例：窗口过程是 C 函数，没有 this 指针，只能靠全局变量找到状态。 */
static XuUi g_app;

/* 前置声明：拖放处理函数与画布窗口过程都在 ui_open_path 之前定义，
 * 需要先声明，否则 C99 会报“隐式声明”。 */
static void ui_open_path(XuUi* app, const wchar_t* path);

/* ---------------------------------------------------------------------------
 * 小工具
 * ------------------------------------------------------------------------*/

/* 设置控件字体为系统默认 GUI 字体（保证“默认系统样式”）。 */
static void ui_set_font(HWND w)
{
    /* DEFAULT_GUI_FONT 是系统提供的 9pt 界面字体。 */
    SendMessageW(w, WM_SETFONT, (WPARAM)GetStockObject(DEFAULT_GUI_FONT), TRUE);
}

/* 更新状态栏：left 为左侧提示，右侧固定显示尺寸/列数/署名。 */
static void ui_status(XuUi* app, const wchar_t* left)
{
    /* 窗口还没建好就跳过。 */
    if (app->status == NULL) { return; }
    /* 右侧信息：有画面时给出列×行、输出像素尺寸、署名。 */
    wchar_t right[256];
    if (app->artValid && app->artW > 0)
    {
        /* gridCols/gridRows 只在视频模式有意义；图片模式用行数公式算。 */
        int rows = (app->gridRows > 0)
                       ? app->gridRows
                       : xu_row_count(app->srcW, app->srcH, app->columns, XU_CELL_W, XU_CELL_H);
        swprintf(right, 256, L"%d×%d · 字符 4×8 px · 输出 %dx%d · 徐某",
                 app->columns, rows, app->artW, app->artH);
    }
    else
    {
        /* 没有画面时只显示署名与版本。 */
        wcsncpy(right, L"就绪 · 拖入视频或图片开始 · 徐某", 256);
        right[255] = 0;
    }
    /* 第 0 段是左侧提示，第 1 段是右侧信息。 */
    SendMessageW(app->status, SB_SETTEXTW, 0, (LPARAM)(left != NULL ? left : L""));
    SendMessageW(app->status, SB_SETTEXTW, 1, (LPARAM)right);
}

/* 当前播放位置（秒）。 */
static double ui_position(XuUi* app)
{
    /* 已解码帧数换算成秒，加上本次起点。 */
    return app->startOffset + (double)app->framesRead / (double)(app->fps > 0 ? app->fps : 1);
}

/* 确保 grid 缓冲容量够（cols×rows）。 */
static int ui_ensure_grid(XuUi* app, int cols, int rows)
{
    /* 尺寸没变就复用。 */
    if (app->latest != NULL && app->gridCopy != NULL &&
        app->gridCols == cols && app->gridRows == rows) { return 1; }
    /* 旧缓冲先释放（此时播放必须已停止，否则线程会用野指针）。 */
    free(app->latest);
    free(app->gridCopy);
    app->latest = NULL;
    app->gridCopy = NULL;
    /* 每帧字节数。 */
    size_t bytes = (size_t)cols * (size_t)rows * 3u;
    /* 分配两块：一块给播放线程写，一块给主线程读。 */
    app->latest = (uint8_t*)malloc(bytes);
    app->gridCopy = (uint8_t*)malloc(bytes);
    if (app->latest == NULL || app->gridCopy == NULL)
    {
        /* 分配失败就回到“无缓冲”状态。 */
        free(app->latest);
        free(app->gridCopy);
        app->latest = NULL;
        app->gridCopy = NULL;
        app->gridCols = 0;
        app->gridRows = 0;
        return 0;
    }
    /* 记录尺寸。 */
    app->gridCols = cols;
    app->gridRows = rows;
    return 1;
}

/* 确保字符画缓冲够（cols×4 × rows×8）。 */
static int ui_ensure_art(XuUi* app, int cols, int rows)
{
    /* 目标像素尺寸。 */
    int w = cols * XU_CELL_W, h = rows * XU_CELL_H;
    /* 尺寸一致直接复用。 */
    if (app->art != NULL && app->artW == w && app->artH == h) { return 1; }
    /* 重新分配。 */
    free(app->art);
    app->art = (uint8_t*)malloc((size_t)w * (size_t)h * 3u);
    if (app->art == NULL)
    {
        app->artW = 0;
        app->artH = 0;
        app->artValid = 0;
        return 0;
    }
    /* 记录尺寸。 */
    app->artW = w;
    app->artH = h;
    return 1;
}

/* ---------------------------------------------------------------------------
 * 播放控制
 * ------------------------------------------------------------------------*/

/* 只终止解码进程，不关闭管道句柄（句柄要等播放线程退出后才能关）。 */
static void ui_kill_decoder(XuProc* p)
{
    /* 进程句柄有效且还活着才动手。 */
    if (p->proc != NULL && p->proc != INVALID_HANDLE_VALUE)
    {
        if (WaitForSingleObject(p->proc, 0) != WAIT_OBJECT_0)
        {
            /* 强杀：ffmpeg 解码进程没有需要优雅收尾的状态。 */
            TerminateProcess(p->proc, 1);
            /* 等它真正退出，避免僵尸进程。 */
            WaitForSingleObject(p->proc, 2000);
        }
    }
}

/* 停止播放（回收线程与两个子进程）。 */
static void ui_play_stop(XuUi* app, int resetPosition)
{
    /* 先置停止标志：播放线程下一轮循环会自行退出。 */
    InterlockedExchange(&app->stopFlag, 1);
    /* 终止解码进程：它的写端一关，播放线程的 ReadFile 立刻返回 0。 */
    ui_kill_decoder(&app->dec);
    /* 音频进程没有线程在读，可以直接 kill（内部会关闭句柄）。 */
    if (app->aud.proc != NULL) { xu_proc_kill(&app->aud); }
    /* 等播放线程退出，最多 3 秒。 */
    if (app->thPlay != NULL)
    {
        WaitForSingleObject(app->thPlay, 3000);
        CloseHandle(app->thPlay);
        app->thPlay = NULL;
    }
    /* 线程已经退出，现在可以安全关闭解码管道。 */
    xu_proc_close(&app->dec);
    /* 复位状态。 */
    InterlockedExchange(&app->playing, 0);
    if (resetPosition)
    {
        /* 停止按钮：回到片头。 */
        app->startOffset = 0.0;
        InterlockedExchange(&app->framesRead, 0);
    }
}

/* 播放线程：把解码管道的原始帧读进共享缓冲。 */
static DWORD WINAPI ui_play_thread(LPVOID param)
{
    /* 取出应用状态。 */
    XuUi* app = (XuUi*)param;
    /* 一帧字节数。 */
    size_t bytes = (size_t)app->gridCols * (size_t)app->gridRows * 3u;
    /* 临时缓冲：先读到这里，再一次性拷进共享区，缩短临界区。 */
    uint8_t* tmp = (uint8_t*)malloc(bytes);
    if (tmp == NULL)
    {
        InterlockedExchange(&app->playing, 0);
        return 0;
    }
    for (;;)
    {
        /* 每轮先看停止标志（用原子读，避免编译器优化掉）。 */
        if (InterlockedCompareExchange(&app->stopFlag, 0, 0) != 0) { break; }
        /* 阻塞读满一帧；读不满说明解码器结束或被杀。 */
        size_t got = xu_read_full(app->dec.out_read, tmp, bytes);
        if (got < bytes) { break; }
        /* 拷进共享缓冲。 */
        EnterCriticalSection(&app->lock);
        memcpy(app->latest, tmp, bytes);
        LeaveCriticalSection(&app->lock);
        /* 序号 +1：界面定时器据此判断有没有新帧。 */
        InterlockedIncrement(&app->seq);
        /* 已解码帧数 +1：用于换算播放位置。 */
        InterlockedIncrement(&app->framesRead);
    }
    /* 释放临时缓冲。 */
    free(tmp);
    /* 标记不再播放（自然结束或被打断）。 */
    InterlockedExchange(&app->playing, 0);
    return 0;
}

/* 启动 ffplay 播放原声（音量为命令行参数，改音量需要重建进程）。 */
static void ui_start_audio(XuUi* app, double offset)
{
    /* 没有音轨或没有 ffplay 就静音播放。 */
    if (!app->info.has_audio || app->tools.ffplay[0] == 0) { return; }
    /* ffplay：-nodisp 不建窗口，-autoexit 播完退出，-volume 0~100。 */
    wchar_t cmd[XU_CMD_MAX];
    swprintf(cmd, (size_t)XU_CMD_MAX,
             L"\"%ls\" -nodisp -autoexit -loglevel error -ss %.3f -volume %d \"%ls\"",
             app->tools.ffplay, offset < 0.0 ? 0.0 : offset, app->volume, app->path);
    /* 不希望读它的输出，stderr 丢 NUL。 */
    if (!xu_proc_spawn(&app->aud, app->tools.ffplay, cmd, 0, 0, NULL))
    {
        /* 启动失败就静音播放，不影响字符画。 */
        memset(&app->aud, 0, sizeof(app->aud));
    }
}

/* 从指定位置开始播放。 */
static int ui_play_start(XuUi* app, double offset)
{
    /* 先彻底停掉上一轮。 */
    ui_play_stop(app, 0);
    /* 图片没有播放概念。 */
    if (app->isImage || app->path[0] == 0) { return 0; }
    /* 没有 ffmpeg 无法解码。 */
    if (!app->tools.ok) { return 0; }
    /* 按当前列数算行数。 */
    int rows = xu_row_count(app->info.width, app->info.height, app->columns, XU_CELL_W, XU_CELL_H);
    if (rows <= 0) { return 0; }
    /* 准备共享缓冲。 */
    if (!ui_ensure_grid(app, app->columns, rows)) { return 0; }
    /* 清空上一轮的帧序号与计数。 */
    InterlockedExchange(&app->seq, 0);
    InterlockedExchange(&app->framesRead, 0);
    /* 记录起点。 */
    app->startOffset = (offset < 0.0) ? 0.0 : offset;
    /* 解码参数：
     *   -ss 放在 -i 前 = 关键帧快速定位（暂停续播够用）；
     *   -re = 按原始速度读，否则会瞬间读完整个视频；
     *   scale+fps = 直接产出“列×行”的网格，省掉一次缩放。 */
    wchar_t args[XU_CMD_MAX];
    swprintf(args, (size_t)XU_CMD_MAX,
             L"-hide_banner -nostdin -v error -ss %.3f -re -i \"%ls\" -map 0:v:0 -an "
             L"-vf scale=%d:%d:flags=bilinear,fps=%d -f rawvideo -pix_fmt rgb24 pipe:1",
             app->startOffset, app->path, app->columns, rows, app->fps);
    /* 拼完整命令行。 */
    wchar_t cmd[XU_CMD_MAX];
    swprintf(cmd, (size_t)XU_CMD_MAX, L"\"%ls\" %ls", app->tools.ffmpeg, args);
    /* 启动解码进程。 */
    if (!xu_proc_spawn(&app->dec, app->tools.ffmpeg, cmd, 1, 0, NULL)) { return 0; }
    /* 清零停止标志，然后起线程。 */
    InterlockedExchange(&app->stopFlag, 0);
    app->thPlay = CreateThread(NULL, 0, ui_play_thread, app, 0, NULL);
    if (app->thPlay == NULL)
    {
        /* 线程都起不来就回收进程。 */
        xu_proc_kill(&app->dec);
        return 0;
    }
    /* 播放原声。 */
    ui_start_audio(app, app->startOffset);
    /* 标记播放中。 */
    InterlockedExchange(&app->playing, 1);
    return 1;
}

/* 暂停：记下位置后停掉进程。 */
static void ui_play_pause(XuUi* app)
{
    /* 当前播放位置。 */
    double pos = ui_position(app);
    /* 停止进程但保留位置。 */
    ui_play_stop(app, 0);
    /* 把位置写回起点，下次“播放”从这里继续。 */
    app->startOffset = pos;
    /* 帧计数清零，位置公式重新从 startOffset 算。 */
    InterlockedExchange(&app->framesRead, 0);
}

/* ---------------------------------------------------------------------------
 * 渲染
 * ------------------------------------------------------------------------*/

/* 用当前 columns/fillBg 把最新网格渲染成字符画（视频模式）。 */
static void ui_render_grid_now(XuUi* app)
{
    /* 网格尺寸必须与当前列数一致，否则说明状态没同步好，直接跳过。 */
    if (app->gridCols <= 0 || app->gridRows <= 0) { return; }
    if (!ui_ensure_art(app, app->gridCols, app->gridRows)) { return; }
    /* 渲染（读共享缓冲，先拷一份避免渲染期间被覆盖）。 */
    EnterCriticalSection(&app->lock);
    memcpy(app->gridCopy, app->latest, (size_t)app->gridCols * (size_t)app->gridRows * 3u);
    LeaveCriticalSection(&app->lock);
    /* 逐格渲染。 */
    xu_render_grid(&app->atlas, app->gridCopy, app->gridCols, app->gridRows,
                   XU_CELL_W, XU_CELL_H, app->fillBg, app->art);
    /* 标记有效。 */
    app->artValid = 1;
}

/* 把静态图片重新渲染成字符画（改列数/改填充时用）。 */
static void ui_render_image(XuUi* app)
{
    /* 没有源图就跳过。 */
    if (app->srcImage == NULL || app->srcW <= 0) { return; }
    /* 行数。 */
    int rows = xu_row_count(app->srcW, app->srcH, app->columns, XU_CELL_W, XU_CELL_H);
    if (rows <= 0) { return; }
    /* 准备缓冲。 */
    if (!ui_ensure_art(app, app->columns, rows)) { return; }
    /* 临时网格（一格一像素）。 */
    uint8_t* grid = (uint8_t*)malloc((size_t)app->columns * (size_t)rows * 3u);
    if (grid == NULL) { return; }
    /* 缩放 + 渲染。 */
    xu_resize_rgb(app->srcImage, app->srcW, app->srcH, grid, app->columns, rows);
    xu_render_grid(&app->atlas, grid, app->columns, rows, XU_CELL_W, XU_CELL_H, app->fillBg, app->art);
    /* 释放临时网格。 */
    free(grid);
    /* 记录网格尺寸（状态栏显示行数用）。 */
    app->gridCols = app->columns;
    app->gridRows = rows;
    app->artValid = 1;
}

/* 视频暂停时刷新一帧预览（改列数、改填充后调用）。 */
static void ui_grab_preview(XuUi* app)
{
    /* 没有视频就跳过。 */
    if (app->isImage || app->path[0] == 0 || app->info.width <= 0) { return; }
    /* 行数与缓冲。 */
    int rows = xu_row_count(app->info.width, app->info.height, app->columns, XU_CELL_W, XU_CELL_H);
    if (rows <= 0) { return; }
    if (!ui_ensure_grid(app, app->columns, rows)) { return; }
    /* 从当前播放位置抓一帧。 */
    if (!xu_grab_grid(&app->tools, app->path, app->startOffset, app->columns, rows, app->latest)) { return; }
    /* 渲染。 */
    memcpy(app->gridCopy, app->latest, (size_t)app->columns * (size_t)rows * 3u);
    if (!ui_ensure_art(app, app->columns, rows)) { return; }
    xu_render_grid(&app->atlas, app->gridCopy, app->columns, rows,
                   XU_CELL_W, XU_CELL_H, app->fillBg, app->art);
    app->artValid = 1;
}

/* 定时器：有新帧就重绘。 */
static void ui_tick(XuUi* app)
{
    /* 图片模式不需要逐帧刷新。 */
    if (app->isImage) { return; }
    /* 取当前序号。 */
    LONG s = app->seq;
    /* 序号没变说明没有新帧，省掉一次渲染（渲染跟不上时这里会自动丢帧）。 */
    if (s == app->lastSeq || s == 0) { return; }
    /* 记下已处理序号。 */
    app->lastSeq = s;
    /* 渲染并重绘。 */
    ui_render_grid_now(app);
    InvalidateRect(app->canvas, NULL, FALSE);
    /* 更新状态栏（播放中提示位置）。 */
    wchar_t left[256];
    if (InterlockedCompareExchange(&app->playing, 0, 0) != 0)
    {
        double pos = ui_position(app);
        swprintf(left, 256, L"正在播放 · %.1f 秒 · %dx%d", pos, app->info.width, app->info.height);
    }
    else
    {
        swprintf(left, 256, L"已暂停 · %dx%d", app->info.width, app->info.height);
    }
    ui_status(app, left);
}

/* ---------------------------------------------------------------------------
 * 画布绘制
 * ------------------------------------------------------------------------*/

/* 双缓冲绘制：先画到内存 DC，再一次性 BitBlt，避免 24fps 闪屏。 */
static void ui_canvas_paint(XuUi* app, HWND hwnd, HDC hdc)
{
    /* 客户区尺寸。 */
    RECT rc;
    GetClientRect(hwnd, &rc);
    int cw = rc.right - rc.left, chh = rc.bottom - rc.top;
    if (cw <= 0 || chh <= 0) { return; }

    /* 内存 DC 与位图。 */
    HDC mem = CreateCompatibleDC(hdc);
    HBITMAP bmp = CreateCompatibleBitmap(hdc, cw, chh);
    HGDIOBJ oldBmp = SelectObject(mem, bmp);

    /* 整块刷黑（“黑底”是原版视觉基调）。 */
    RECT full = {0, 0, cw, chh};
    FillRect(mem, &full, (HBRUSH)GetStockObject(BLACK_BRUSH));

    if (app->artValid && app->art != NULL && app->artW > 0 && app->artH > 0)
    {
        /* 等比最大填充：取宽高缩放比的较小值。 */
        double sx = (double)cw / (double)app->artW;
        double sy = (double)chh / (double)app->artH;
        double s = (sx < sy) ? sx : sy;
        /* 目标尺寸（至少 1 像素）。 */
        int dw = (int)(app->artW * s + 0.5);
        int dh = (int)(app->artH * s + 0.5);
        if (dw < 1) { dw = 1; }
        if (dh < 1) { dh = 1; }
        /* 居中偏移。 */
        int dx = (cw - dw) / 2;
        int dy = (chh - dh) / 2;
        /* HALFTONE 让非整数倍缩放的字符画不出现锯齿/摩尔纹。 */
        SetStretchBltMode(mem, HALFTONE);
        SetBrushOrgEx(mem, 0, 0, NULL);
        /* 描述源位图：24bpp，自下而上（biHeight 为正）。 */
        BITMAPINFO bi;
        memset(&bi, 0, sizeof(bi));
        bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bi.bmiHeader.biWidth = app->artW;
        bi.bmiHeader.biHeight = app->artH;
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 24;
        bi.bmiHeader.biCompression = BI_RGB;
        /* 直接拉伸绘制。 */
        StretchDIBits(mem, dx, dy, dw, dh, 0, 0, app->artW, app->artH,
                      app->art, &bi, DIB_RGB_COLORS, SRCCOPY);
    }
    else
    {
        /* 空状态提示：居中两行文字。 */
        SetBkMode(mem, TRANSPARENT);
        SetTextColor(mem, RGB(150, 150, 150));
        RECT tr = full;
        DrawTextW(mem,
                  L"拖入视频 / 图片文件到窗口\n或点击右侧“打开视频/图片…”\n\n支持 mp4 avi mkv mov wmv flv webm / bmp png jpg gif webp",
                  -1, &tr, DT_CENTER | DT_VCENTER | DT_WORDBREAK);
    }

    /* 一次性贴到屏幕。 */
    BitBlt(hdc, 0, 0, cw, chh, mem, 0, 0, SRCCOPY);
    /* 回收 GDI 对象（顺序：先还原旧位图再删）。 */
    SelectObject(mem, oldBmp);
    DeleteObject(bmp);
    DeleteDC(mem);
}

/* 处理拖放进来的文件：取第一个路径直接打开（与原版行为一致）。
 * 主窗口与画布窗口都会调用它，所以拖到黑色画布上也能打开。 */
static void ui_handle_drop(XuUi* app, HDROP drop)
{
    /* 先问有几个文件，0 个就什么都不做。 */
    UINT count = DragQueryFileW(drop, 0xFFFFFFFF, NULL, 0);
    if (count > 0)
    {
        /* 只取第一个（多选拖入时按第一个处理）。 */
        wchar_t path[XU_PATH_MAX];
        if (DragQueryFileW(drop, 0, path, XU_PATH_MAX) > 0) { ui_open_path(app, path); }
    }
    /* 必须调用 DragFinish，否则系统会泄漏拖放用的全局内存。 */
    DragFinish(drop);
}

/* 画布窗口过程。 */
static LRESULT CALLBACK canvas_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    switch (msg)
    {
    case WM_PAINT:
        {
            /* 标准 BeginPaint/EndPaint 配对，避免无效区域残留。 */
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(hwnd, &ps);
            ui_canvas_paint(&g_app, hwnd, dc);
            EndPaint(hwnd, &ps);
            return 0;
        }
    case WM_ERASEBKGND:
        /* 背景已经在 WM_PAINT 里整体画过，这里返回 1 防止系统再刷一遍导致闪烁。 */
        return 1;
    case WM_DROPFILES:
        /* 拖到画布上同样能打开文件（画布占了大半个窗口，用户多半往这里拖）。 */
        ui_handle_drop(&g_app, (HDROP)wp);
        return 0;
    default:
        break;
    }
    /* 其余交给默认处理。 */
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/* ---------------------------------------------------------------------------
 * 打开媒体
 * ------------------------------------------------------------------------*/

/* 按扩展名判断是不是视频。 */
static int is_video_ext(const wchar_t* ext)
{
    /* 常见视频容器（与原版一致）。 */
    static const wchar_t* vids[] = {
        L"mp4", L"avi", L"mkv", L"mov", L"wmv", L"flv",
        L"webm", L"m4v", L"mpg", L"mpeg", L"ts", L"3gp", L"rmvb"
    };
    /* 逐个比较。 */
    for (int i = 0; i < (int)(sizeof(vids) / sizeof(vids[0])); ++i)
    {
        if (_wcsicmp(ext, vids[i]) == 0) { return 1; }
    }
    return 0;
}

/* 打开一个文件（视频或图片）。 */
static void ui_open_path(XuUi* app, const wchar_t* path)
{
    /* 路径必须存在。 */
    if (path == NULL || path[0] == 0) { return; }
    if (!xu_file_exists(path))
    {
        MessageBoxW(app->hwnd, L"文件不存在。", L"徐某 ASCII", MB_ICONWARNING);
        return;
    }
    /* 先停掉当前播放。 */
    ui_play_stop(app, 1);
    /* 清空旧图片。 */
    free(app->srcImage);
    app->srcImage = NULL;
    app->srcW = app->srcH = 0;
    /* 记录路径。 */
    wcsncpy(app->path, path, XU_PATH_MAX - 1);
    app->path[XU_PATH_MAX - 1] = 0;
    /* 扩展名。 */
    wchar_t ext[32];
    xu_path_ext(path, ext, 32);

    if (is_video_ext(ext))
    {
        /* 视频：先探测，读不出信息就提示并放弃。 */
        XuMediaInfo info;
        xu_probe_media(&app->tools, path, &info);
        if (info.width <= 0 || info.height <= 0)
        {
            wchar_t msg[512];
            swprintf(msg, 512, L"无法读取视频信息：%ls", info.error);
            MessageBoxW(app->hwnd, msg, L"徐某 ASCII", MB_ICONERROR);
            app->path[0] = 0;
            ui_status(app, L"打开失败");
            return;
        }
        /* 保存信息并切入视频模式。 */
        app->info = info;
        app->isImage = 0;
        app->artValid = 0;
        /* 从片头开始播放。 */
        if (!ui_play_start(app, 0.0))
        {
            MessageBoxW(app->hwnd, L"无法启动 ffmpeg 解码，请检查 ffmpeg 是否可用。",
                        L"徐某 ASCII", MB_ICONERROR);
            return;
        }
        /* 文件名进提示栏。 */
        wchar_t name[XU_PATH_MAX], left[512];
        xu_path_basename(path, name, XU_PATH_MAX);
        swprintf(left, 512, L"%ls · %dx%d · %.1f 秒", name, info.width, info.height, info.duration);
        ui_status(app, left);
    }
    else
    {
        /* 图片：用 GDI+ 解码成 RGB24。 */
        uint8_t* rgb = NULL;
        int w = 0, h = 0;
        if (!xu_load_image(path, &rgb, &w, &h))
        {
            MessageBoxW(app->hwnd, L"无法读取图片（支持 bmp/png/jpg/jpeg/gif/webp）。",
                        L"徐某 ASCII", MB_ICONERROR);
            app->path[0] = 0;
            ui_status(app, L"打开失败");
            return;
        }
        /* 保存源像素（改列数时重新渲染）。 */
        app->srcImage = rgb;
        app->srcW = w;
        app->srcH = h;
        app->isImage = 1;
        /* 图片模式把 info 也填上，状态栏与导出逻辑共用。 */
        memset(&app->info, 0, sizeof(app->info));
        app->info.width = w;
        app->info.height = h;
        /* 渲染。 */
        ui_render_image(app);
        /* 触发重绘。 */
        InvalidateRect(app->canvas, NULL, FALSE);
        /* 状态栏。 */
        wchar_t name[XU_PATH_MAX], left[512];
        xu_path_basename(path, name, XU_PATH_MAX);
        swprintf(left, 512, L"%ls · %dx%d · 静态图片", name, w, h);
        ui_status(app, left);
    }
}

/* 打开文件对话框。 */
static void ui_open_dialog(XuUi* app)
{
    /* 文件过滤：视频 + 图片 + 全部。 */
    static const wchar_t filter[] =
        L"媒体文件 (*.mp4;*.avi;*.mkv;*.mov;*.png;*.jpg)\0*.mp4;*.avi;*.mkv;*.mov;*.wmv;*.flv;*.webm;*.m4v;*.bmp;*.png;*.jpg;*.jpeg;*.gif;*.webp\0"
        L"视频文件 (*.mp4;*.avi;*.mkv)\0*.mp4;*.avi;*.mkv;*.mov;*.wmv;*.flv;*.webm;*.m4v\0"
        L"图片文件 (*.bmp;*.png;*.jpg)\0*.bmp;*.png;*.jpg;*.jpeg;*.gif;*.webp\0"
        L"所有文件 (*.*)\0*.*\0\0";
    /* 缓冲必须可写（GetOpenFileNameW 会填回文件名）。 */
    wchar_t file[XU_PATH_MAX];
    file[0] = 0;
    /* OPENFILENAME 结构。 */
    OPENFILENAMEW ofn;
    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = app->hwnd;
    ofn.lpstrFilter = filter;
    ofn.lpstrFile = file;
    ofn.nMaxFile = XU_PATH_MAX;
    ofn.lpstrTitle = L"打开视频或图片 - 徐某 ASCII";
    ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_EXPLORER;
    /* 用户取消就什么都不做。 */
    if (!GetOpenFileNameW(&ofn)) { return; }
    /* 打开选中的文件。 */
    ui_open_path(app, file);
}

/* ---------------------------------------------------------------------------
 * 保存 / 导出文本
 * ------------------------------------------------------------------------*/

/* 保存当前字符画为 PNG/JPEG。 */
static void ui_save_png(XuUi* app)
{
    /* 没有画面就没得存。 */
    if (!app->artValid || app->art == NULL)
    {
        MessageBoxW(app->hwnd, L"当前没有可保存的字符画。", L"徐某 ASCII", MB_ICONINFORMATION);
        return;
    }
    /* 默认文件名：源文件名 + _ascii.png。 */
    wchar_t base[XU_PATH_MAX], file[XU_PATH_MAX];
    xu_path_basename(app->path[0] ? app->path : L"ascii", base, XU_PATH_MAX);
    wchar_t* dot = wcsrchr(base, L'.');
    if (dot != NULL && dot != base) { *dot = 0; }
    swprintf(file, (size_t)XU_PATH_MAX, L"%ls_ascii.png", base);
    /* 过滤器。 */
    static const wchar_t filter[] =
        L"PNG 图片 (*.png)\0*.png\0JPEG 图片 (*.jpg)\0*.jpg;*.jpeg\0所有文件 (*.*)\0*.*\0\0";
    OPENFILENAMEW ofn;
    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = app->hwnd;
    ofn.lpstrFilter = filter;
    ofn.lpstrFile = file;
    ofn.nMaxFile = XU_PATH_MAX;
    ofn.lpstrTitle = L"保存字符画";
    ofn.lpstrDefExt = L"png";
    ofn.Flags = OFN_OVERWRITEPROMPT | OFN_PATHMUSTEXIST | OFN_EXPLORER;
    if (!GetSaveFileNameW(&ofn)) { return; }
    /* 保存（扩展名决定 PNG / JPEG）。 */
    if (!xu_save_image(file, app->art, app->artW, app->artH))
    {
        MessageBoxW(app->hwnd, L"保存失败，请检查路径与磁盘空间。", L"徐某 ASCII", MB_ICONERROR);
        return;
    }
    /* 提示成功。 */
    wchar_t msg[512];
    swprintf(msg, 512, L"已保存：%ls\n尺寸 %dx%d", file, app->artW, app->artH);
    MessageBoxW(app->hwnd, msg, L"徐某 ASCII", MB_ICONINFORMATION);
    ui_status(app, L"字符画已保存");
}

/* 导出当前画面为 TXT 字符画。 */
static void ui_export_txt(XuUi* app)
{
    /* 没有画面就没得导。 */
    if (!app->artValid)
    {
        MessageBoxW(app->hwnd, L"当前没有可导出的字符画。", L"徐某 ASCII", MB_ICONINFORMATION);
        return;
    }
    /* 生成文本：图片用源图，视频用当前网格（保证与画面完全一致）。 */
    char* text = NULL;
    if (app->isImage && app->srcImage != NULL)
    {
        text = xu_text_art(&app->atlas, app->srcImage, app->srcW, app->srcH, app->columns);
    }
    else if (app->gridCols > 0 && app->gridRows > 0)
    {
        EnterCriticalSection(&app->lock);
        memcpy(app->gridCopy, app->latest, (size_t)app->gridCols * (size_t)app->gridRows * 3u);
        LeaveCriticalSection(&app->lock);
        text = xu_text_art_grid(&app->atlas, app->gridCopy, app->gridCols, app->gridRows);
    }
    if (text == NULL)
    {
        MessageBoxW(app->hwnd, L"生成字符文本失败。", L"徐某 ASCII", MB_ICONERROR);
        return;
    }
    /* 默认文件名。 */
    wchar_t base[XU_PATH_MAX], file[XU_PATH_MAX];
    xu_path_basename(app->path[0] ? app->path : L"ascii", base, XU_PATH_MAX);
    wchar_t* dot = wcsrchr(base, L'.');
    if (dot != NULL && dot != base) { *dot = 0; }
    swprintf(file, (size_t)XU_PATH_MAX, L"%ls_ascii.txt", base);
    /* 保存对话框。 */
    static const wchar_t filter[] = L"文本文件 (*.txt)\0*.txt\0所有文件 (*.*)\0*.*\0\0";
    OPENFILENAMEW ofn;
    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = app->hwnd;
    ofn.lpstrFilter = filter;
    ofn.lpstrFile = file;
    ofn.nMaxFile = XU_PATH_MAX;
    ofn.lpstrTitle = L"导出 TXT 字符画";
    ofn.lpstrDefExt = L"txt";
    ofn.Flags = OFN_OVERWRITEPROMPT | OFN_PATHMUSTEXIST | OFN_EXPLORER;
    if (!GetSaveFileNameW(&ofn))
    {
        /* 用户取消也要释放文本。 */
        free(text);
        return;
    }
    /* 写文件（二进制写，保持与其它语言版本相同的字节内容）。 */
    HANDLE h = CreateFileW(file, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    size_t len = strlen(text), done = 0;
    int ok = (h != INVALID_HANDLE_VALUE);
    while (ok && done < len)
    {
        DWORD want = (DWORD)((len - done) > 1048576u ? 1048576u : (len - done));
        DWORD wrote = 0;
        if (!WriteFile(h, text + done, want, &wrote, NULL) || wrote == 0)
        {
            ok = 0;
            break;
        }
        done += wrote;
    }
    /* 关闭句柄。 */
    if (h != INVALID_HANDLE_VALUE) { CloseHandle(h); }
    /* 释放文本。 */
    free(text);
    /* 结果提示。 */
    if (!ok)
    {
        MessageBoxW(app->hwnd, L"导出 TXT 失败。", L"徐某 ASCII", MB_ICONERROR);
        return;
    }
    ui_status(app, L"TXT 字符画已导出");
}

/* ---------------------------------------------------------------------------
 * 导出视频
 * ------------------------------------------------------------------------*/

/* 进度回调（在导出线程里执行，只能写共享变量 + 发消息）。 */
static void ui_export_progress(void* user, unsigned long long cur,
                               unsigned long long total, const wchar_t* msg)
{
    /* 取回应用状态。 */
    XuUi* app = (XuUi*)user;
    /* 记录进度（64 位写在对齐地址上，x64 下原子）。 */
    app->progCur = cur;
    app->progTotal = total;
    /* 拷贝说明文字。 */
    if (msg != NULL)
    {
        wcsncpy(app->progMsg, msg, 159);
        app->progMsg[159] = 0;
    }
    /* 通知主线程刷新进度条（PostMessage 不阻塞）。 */
    PostMessageW(app->hwnd, WM_XU_PROGRESS, 0, 0);
}

/* 取消回调（在导出线程里执行）。 */
static int ui_export_cancel(void* user)
{
    /* 直接读原子标志。 */
    XuUi* app = (XuUi*)user;
    return (int)InterlockedCompareExchange(&app->cancelReq, 0, 0);
}

/* 导出线程。 */
static DWORD WINAPI ui_export_thread(LPVOID param)
{
    /* 取回应用状态。 */
    XuUi* app = (XuUi*)param;
    /* 跑真正的工作（内部再起两个 ffmpeg 子进程）。 */
    int rc = xu_export_video(&app->tools, &app->expCfg, ui_export_progress, app,
                             ui_export_cancel, &app->expResult);
    /* 记下返回值。 */
    InterlockedExchange(&app->exportRc, rc);
    /* 告诉主线程“结束了”。 */
    PostMessageW(app->hwnd, WM_XU_DONE, 0, 0);
    return 0;
}

/* 启用/禁用导出期间会冲突的控件。 */
static void ui_enable_controls(XuUi* app, BOOL enable)
{
    /* 会触发播放/文件操作的按钮全部禁用，避免导出时再起第三个 ffmpeg。 */
    EnableWindow(app->btnOpen, enable);
    EnableWindow(app->btnPlay, enable);
    EnableWindow(app->btnStop, enable);
    EnableWindow(app->btnExport, enable);
    /* 保存/导 TXT 读的是当前缓冲，导出期间也能用，但为了简单一律禁用。 */
    EnableWindow(app->btnSave, enable);
    EnableWindow(app->btnTxt, enable);
    /* 取消按钮与进度条相反：导出时才出现。 */
    ShowWindow(app->btnCancel, enable ? SW_HIDE : SW_SHOW);
    ShowWindow(app->progress, enable ? SW_HIDE : SW_SHOW);
}

/* 开始导出：收集参数 → 选路径 → 起线程。 */
static void ui_export_start(XuUi* app)
{
    /* 已经在导出就忽略重复点击。 */
    if (InterlockedCompareExchange(&app->exporting, 0, 0) != 0) { return; }
    /* 只支持视频导出。 */
    if (app->isImage || app->path[0] == 0 || app->info.width <= 0)
    {
        MessageBoxW(app->hwnd, L"请先打开一个视频文件，再导出字符视频。",
                    L"徐某 ASCII", MB_ICONINFORMATION);
        return;
    }
    /* 没有 ffmpeg 先引导定位。 */
    if (!app->tools.ok)
    {
        MessageBoxW(app->hwnd,
                    L"未找到 ffmpeg，无法导出视频。\n请用“文件 → 定位 FFmpeg…”手动指定 ffmpeg.exe。",
                    L"徐某 ASCII", MB_ICONWARNING);
        return;
    }

    /* 组装导出参数（界面控件 → 配置结构）。 */
    XuExportConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    wcsncpy(cfg.input, app->path, XU_PATH_MAX - 1);
    cfg.columns = app->columns;
    cfg.fps = app->fps;
    cfg.fill_bg = app->fillBg;
    cfg.include_audio = (SendMessageW(app->chkAudio, BM_GETCHECK, 0, 0) == BST_CHECKED) ? 1 : 0;
    /* 编码器偏好由下拉框索引决定（顺序与 XuEncoderPref 一致）。 */
    cfg.encoder_pref = (int)SendMessageW(app->cmbAccel, CB_GETCURSEL, 0, 0);
    /* 编码格式：0=H.264，1=HEVC。 */
    cfg.hevc = (SendMessageW(app->cmbEnc, CB_GETCURSEL, 0, 0) == 1) ? 1 : 0;
    /* 封装：0=MP4，1=MKV。 */
    cfg.matroska = (SendMessageW(app->cmbCont, CB_GETCURSEL, 0, 0) == 1) ? 1 : 0;
    /* 质量：0=高 1=中 2=低（下拉框顺序一致）。 */
    cfg.quality = (int)SendMessageW(app->cmbQual, CB_GETCURSEL, 0, 0);
    if (cfg.quality < 0 || cfg.quality > 2) { cfg.quality = 1; }

    /* 默认输出路径：源文件同目录、主名 + _ascii + 后缀。 */
    wchar_t base[XU_PATH_MAX], dir[XU_PATH_MAX], outPath[XU_PATH_MAX], nameOnly[XU_PATH_MAX];
    xu_path_basename(app->path, base, XU_PATH_MAX);
    xu_path_dirname(app->path, dir, XU_PATH_MAX);
    wchar_t* dot = wcsrchr(base, L'.');
    if (dot != NULL && dot != base) { *dot = 0; }
    swprintf(nameOnly, (size_t)XU_PATH_MAX, L"%ls_ascii.%ls", base, cfg.matroska ? L"mkv" : L"mp4");
    swprintf(outPath, (size_t)XU_PATH_MAX, L"%ls\\%ls", dir, nameOnly);

    /* 过滤器按封装格式给。 */
    static const wchar_t filterMp4[] = L"MP4 视频 (*.mp4)\0*.mp4\0所有文件 (*.*)\0*.*\0\0";
    static const wchar_t filterMkv[] = L"MKV 视频 (*.mkv)\0*.mkv\0所有文件 (*.*)\0*.*\0\0";
    OPENFILENAMEW ofn;
    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = app->hwnd;
    ofn.lpstrFilter = cfg.matroska ? filterMkv : filterMp4;
    ofn.lpstrFile = outPath;
    ofn.nMaxFile = XU_PATH_MAX;
    ofn.lpstrTitle = L"导出字符视频 - 徐某 ASCII";
    ofn.lpstrDefExt = cfg.matroska ? L"mkv" : L"mp4";
    ofn.Flags = OFN_OVERWRITEPROMPT | OFN_PATHMUSTEXIST | OFN_EXPLORER;
    if (!GetSaveFileNameW(&ofn)) { return; }
    /* 记录最终目标。 */
    wcsncpy(cfg.output, outPath, XU_PATH_MAX - 1);

    /* 导出前停止播放，避免两个解码进程抢磁盘。 */
    ui_play_stop(app, 0);

    /* 准备线程状态。 */
    app->expCfg = cfg;
    memset(&app->expResult, 0, sizeof(app->expResult));
    InterlockedExchange(&app->cancelReq, 0);
    InterlockedExchange(&app->exporting, 1);
    InterlockedExchange(&app->exportRc, 1);
    app->progCur = 0;
    app->progTotal = 0;
    wcsncpy(app->progMsg, L"准备导出…", 159);
    /* 进度条归零并显示。 */
    SendMessageW(app->progress, PBM_SETRANGE32, 0, 1000);
    SendMessageW(app->progress, PBM_SETPOS, 0, 0);
    ui_enable_controls(app, FALSE);
    ui_status(app, L"正在导出字符视频…");

    /* 起后台线程。 */
    app->thExport = CreateThread(NULL, 0, ui_export_thread, app, 0, NULL);
    if (app->thExport == NULL)
    {
        /* 线程创建失败要回滚界面状态。 */
        InterlockedExchange(&app->exporting, 0);
        ui_enable_controls(app, TRUE);
        MessageBoxW(app->hwnd, L"无法创建导出线程。", L"徐某 ASCII", MB_ICONERROR);
    }
}

/* 导出结束后的界面恢复与结果提示。 */
static void ui_export_finished(XuUi* app)
{
    /* 回收线程句柄。 */
    if (app->thExport != NULL)
    {
        WaitForSingleObject(app->thExport, 5000);
        CloseHandle(app->thExport);
        app->thExport = NULL;
    }
    /* 取结果。 */
    int rc = (int)app->exportRc;
    /* 恢复控件。 */
    InterlockedExchange(&app->exporting, 0);
    ui_enable_controls(app, TRUE);
    /* 进度条满格只是好看的收尾，不代表成功（成功与否看 rc）。 */
    SendMessageW(app->progress, PBM_SETPOS, (rc == 0) ? 1000 : 0, 0);

    /* 结果提示。 */
    if (rc == 0)
    {
        wchar_t msg[XU_PATH_MAX + 256];
        swprintf(msg, XU_PATH_MAX + 256,
                 L"导出完成。\n\n文件：%ls\n帧数：%llu\n编码器：%ls\n列数：%d · 帧率：%d fps",
                 app->expResult.output, app->expResult.frames,
                 app->expResult.encoder, app->expCfg.columns, app->expCfg.fps);
        ui_status(app, L"导出完成");
        MessageBoxW(app->hwnd, msg, L"徐某 ASCII", MB_ICONINFORMATION);
    }
    else if (rc == 2)
    {
        /* 用户主动取消：不留下任何半成品（xu_export_video 内部已删临时文件）。 */
        ui_status(app, L"已取消导出");
        MessageBoxW(app->hwnd, L"已取消导出。\n临时文件已删除，目标文件未生成。",
                    L"徐某 ASCII", MB_ICONINFORMATION);
    }
    else
    {
        /* 失败：把真实原因（含“导出中断 / 时长异常”）原样展示。 */
        wchar_t msg[1024];
        swprintf(msg, 1024, L"导出失败：\n\n%ls", app->expResult.error);
        ui_status(app, L"导出失败");
        MessageBoxW(app->hwnd, msg, L"徐某 ASCII", MB_ICONERROR);
    }
}

/* ---------------------------------------------------------------------------
 * 其他命令
 * ------------------------------------------------------------------------*/

/* 手动定位 ffmpeg。 */
static void ui_locate_ffmpeg(XuUi* app)
{
    /* 过滤 exe。 */
    static const wchar_t filter[] = L"ffmpeg 可执行文件 (ffmpeg.exe)\0ffmpeg.exe\0可执行文件 (*.exe)\0*.exe\0所有文件 (*.*)\0*.*\0\0";
    wchar_t file[XU_PATH_MAX];
    file[0] = 0;
    OPENFILENAMEW ofn;
    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = app->hwnd;
    ofn.lpstrFilter = filter;
    ofn.lpstrFile = file;
    ofn.nMaxFile = XU_PATH_MAX;
    ofn.lpstrTitle = L"定位 ffmpeg.exe";
    ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_EXPLORER;
    if (!GetOpenFileNameW(&ofn)) { return; }
    /* 校验并记住。 */
    if (!xu_tools_set_ffmpeg(&app->tools, file))
    {
        MessageBoxW(app->hwnd, L"这不是可用的 ffmpeg（ffmpeg -version 执行失败）。",
                    L"徐某 ASCII", MB_ICONERROR);
        return;
    }
    /* 提示当前状态。 */
    wchar_t msg[XU_PATH_MAX * 2];
    swprintf(msg, XU_PATH_MAX * 2, L"已记住 ffmpeg：\n%ls", app->tools.ffmpeg);
    MessageBoxW(app->hwnd, msg, L"徐某 ASCII", MB_ICONINFORMATION);
    ui_status(app, L"ffmpeg 已就绪");
}

/* 关于对话框。 */
static void ui_about(XuUi* app)
{
    /* 组装：版本名 + 详细说明 + ffmpeg 状态。 */
    wchar_t text[4096];
    swprintf(text, 4096, L"徐某 ASCII 字符视频渲染器\n%ls\n\n%ls\n\nffmpeg：%ls\nffprobe：%ls\nffplay：%ls",
             xu_version_name(), xu_version_detail(),
             app->tools.ffmpeg[0] ? app->tools.ffmpeg : L"未找到",
             app->tools.ffprobe[0] ? app->tools.ffprobe : L"未找到（将用 ffmpeg -i 兜底）",
             app->tools.ffplay[0] ? app->tools.ffplay : L"未找到（将静音播放）");
    MessageBoxW(app->hwnd, text, L"关于 - 徐某 ASCII", MB_ICONINFORMATION);
}

/* 应用新的列数。 */
static void ui_apply_columns(XuUi* app, int cols)
{
    /* 钳到合法范围。 */
    if (cols < XU_MIN_COLUMNS) { cols = XU_MIN_COLUMNS; }
    if (cols > XU_MAX_COLUMNS) { cols = XU_MAX_COLUMNS; }
    /* 数字没变就什么都不做（避免无谓重启解码）。 */
    if (cols == app->columns) { return; }
    /* 记下旧值，用于判断要不要刷新画面。 */
    app->columns = cols;
    /* 同步控件（syncing 防止 WM_HSCROLL/EN_CHANGE 回声）。 */
    app->syncing = 1;
    SendMessageW(app->sldCols, TBM_SETPOS, TRUE, (LPARAM)cols);
    {
        wchar_t buf[16];
        swprintf(buf, 16, L"%d", cols);
        SetWindowTextW(app->edCols, buf);
    }
    app->syncing = 0;
    /* 刷新画面。 */
    if (app->isImage && app->srcImage != NULL)
    {
        ui_render_image(app);
        InvalidateRect(app->canvas, NULL, FALSE);
        ui_status(app, L"列数已调整");
    }
    else if (app->info.width > 0)
    {
        /* 视频：播放中就从当前位置重启解码，暂停中就抓一帧。 */
        if (InterlockedCompareExchange(&app->playing, 0, 0) != 0)
        {
            double pos = ui_position(app);
            ui_play_start(app, pos);
        }
        else
        {
            ui_grab_preview(app);
            InvalidateRect(app->canvas, NULL, FALSE);
        }
        ui_status(app, L"列数已调整");
    }
}

/* 应用音量（重建 ffplay 才能生效）。 */
static void ui_apply_volume(XuUi* app)
{
    /* 播放中才需要重启音频；顺带记录位置。 */
    if (InterlockedCompareExchange(&app->playing, 0, 0) == 0) { return; }
    double pos = ui_position(app);
    /* 杀掉旧 ffplay。 */
    if (app->aud.proc != NULL) { xu_proc_kill(&app->aud); }
    /* 用新音量重启。 */
    ui_start_audio(app, pos);
}

/* 应用“背景颜色填充”开关。 */
static void ui_apply_fill(XuUi* app)
{
    /* 视频暂停或图片模式下需要立刻重画；播放中下一帧自然生效。 */
    if (app->isImage && app->srcImage != NULL)
    {
        ui_render_image(app);
        InvalidateRect(app->canvas, NULL, FALSE);
    }
    else if (app->info.width > 0 && InterlockedCompareExchange(&app->playing, 0, 0) == 0)
    {
        ui_grab_preview(app);
        InvalidateRect(app->canvas, NULL, FALSE);
    }
}

/* 显示/隐藏右侧面板。 */
static void ui_toggle_panel(XuUi* app)
{
    /* 翻转状态。 */
    app->panelVisible = !app->panelVisible;
    /* 所有面板控件跟着显示/隐藏。 */
    HWND list[] = {
        app->btnOpen, app->btnPlay, app->btnStop, app->btnSave, app->btnExport,
        app->btnTxt, app->btnFfmpeg, app->sldCols, app->edCols, app->sldFps, app->edFps,
        app->sldVol, app->chkFill, app->chkAudio, app->cmbEnc, app->cmbCont, app->cmbQual,
        app->cmbAccel, app->progress, app->btnCancel, app->verText, app->hintText,
        app->lblCols, app->lblFps, app->lblVol, app->lblEnc, app->lblCont, app->lblQual, app->lblAccel
    };
    /* 逐个设置可见性。 */
    for (int i = 0; i < (int)(sizeof(list) / sizeof(list[0])); ++i)
    {
        if (list[i] != NULL)
        {
            ShowWindow(list[i], app->panelVisible ? SW_SHOW : SW_HIDE);
        }
    }
    /* 取消按钮在非导出状态必须保持隐藏。 */
    if (app->panelVisible && InterlockedCompareExchange(&app->exporting, 0, 0) == 0)
    {
        ShowWindow(app->btnCancel, SW_HIDE);
        ShowWindow(app->progress, SW_HIDE);
    }
    /* 重新布局画布。 */
    SendMessageW(app->hwnd, WM_SIZE, SIZE_RESTORED, 0);
}

/* ---------------------------------------------------------------------------
 * 布局
 * ------------------------------------------------------------------------*/

/* 按当前窗口大小摆放画布与右侧控件。 */
static void ui_layout(XuUi* app)
{
    /* 主窗口客户区。 */
    RECT rc;
    GetClientRect(app->hwnd, &rc);
    /* 状态栏高度（先让它自己调整到窗口宽度）。 */
    SendMessageW(app->status, WM_SIZE, 0, 0);
    RECT sr;
    GetWindowRect(app->status, &sr);
    int sbH = sr.bottom - sr.top;
    /* 重新划分状态栏两段：第二段固定 300px 放尺寸信息，第一段吃掉剩余宽度。 */
    {
        RECT srect;
        GetClientRect(app->status, &srect);
        int parts[2];
        parts[0] = srect.right - 300;
        if (parts[0] < 120) { parts[0] = 120; }
        parts[1] = -1;
        SendMessageW(app->status, SB_SETPARTS, 2, (LPARAM)parts);
    }
    /* 画布区域：面板隐藏时占满整个客户区。 */
    int panelX = app->panelVisible ? (rc.right - XU_PANEL_W) : rc.right;
    if (panelX < 100) { panelX = 100; }
    /* 画布铺满左侧（高度扣掉状态栏）。 */
    MoveWindow(app->canvas, 0, 0, panelX, rc.bottom - sbH, TRUE);

    /* 面板内控件坐标。 */
    int x = panelX + XU_MARGIN;
    int w = XU_PANEL_W - XU_MARGIN * 2;
    int y = 10;
    /* 一行三个主操作按钮。 */
    MoveWindow(app->btnOpen, x, y, w, XU_BTN_H, TRUE);
    y += XU_BTN_H + 4;
    MoveWindow(app->btnPlay, x, y, w, XU_BTN_H, TRUE);
    y += XU_BTN_H + 4;
    MoveWindow(app->btnStop, x, y, w, XU_BTN_H, TRUE);
    y += XU_BTN_H + 8;
    /* 保存 / 导出 / TXT。 */
    MoveWindow(app->btnSave, x, y, w, XU_BTN_H, TRUE);
    y += XU_BTN_H + 4;
    MoveWindow(app->btnExport, x, y, w, XU_BTN_H, TRUE);
    y += XU_BTN_H + 4;
    MoveWindow(app->btnTxt, x, y, w, XU_BTN_H, TRUE);
    y += XU_BTN_H + 8;

    /* 列数：标签 + 数字框 + 滑块。 */
    MoveWindow(app->lblCols, x, y, 120, 18, TRUE);
    MoveWindow(app->edCols, x + w - 64, y - 2, 64, 22, TRUE);
    y += 18;
    MoveWindow(app->sldCols, x, y, w, 28, TRUE);
    y += 30;
    /* 帧率。 */
    MoveWindow(app->lblFps, x, y, 120, 18, TRUE);
    MoveWindow(app->edFps, x + w - 64, y - 2, 64, 22, TRUE);
    y += 18;
    MoveWindow(app->sldFps, x, y, w, 28, TRUE);
    y += 30;
    /* 音量（只有滑块，数值直接显示在标签里）。 */
    MoveWindow(app->lblVol, x, y, w, 18, TRUE);
    y += 18;
    MoveWindow(app->sldVol, x, y, w, 28, TRUE);
    y += 30;
    /* 背景填充 / 保留音频。 */
    MoveWindow(app->chkFill, x, y, w, 22, TRUE);
    y += 24;
    MoveWindow(app->chkAudio, x, y, w, 22, TRUE);
    y += 24;

    /* 导出设置：标签在左、下拉框在右。 */
    int lw = 58;
    MoveWindow(app->lblEnc, x, y + 4, lw, 18, TRUE);
    MoveWindow(app->cmbEnc, x + lw, y, w - lw, 200, TRUE);
    y += 26;
    MoveWindow(app->lblCont, x, y + 4, lw, 18, TRUE);
    MoveWindow(app->cmbCont, x + lw, y, w - lw, 200, TRUE);
    y += 26;
    MoveWindow(app->lblQual, x, y + 4, lw, 18, TRUE);
    MoveWindow(app->cmbQual, x + lw, y, w - lw, 200, TRUE);
    y += 26;
    MoveWindow(app->lblAccel, x, y + 4, lw, 18, TRUE);
    MoveWindow(app->cmbAccel, x + lw, y, w - lw, 200, TRUE);
    y += 30;

    /* 进度条 + 取消按钮。 */
    MoveWindow(app->progress, x, y, w, 14, TRUE);
    y += 16;
    MoveWindow(app->btnCancel, x, y, w, 26, TRUE);
    y += 28;

    /* 版本说明、提示文字、定位 ffmpeg 按钮：
     * 面板够高时贴着底部摆放（视觉上更稳），不够高就紧接在上一个控件后面。 */
    int bottomY = rc.bottom - sbH - 34;
    int verY = bottomY - 38 - 78;
    if (verY < y + 4) { verY = y + 4; }
    MoveWindow(app->verText, x, verY, w, 74, TRUE);
    MoveWindow(app->hintText, x, verY + 78, w, 34, TRUE);
    MoveWindow(app->btnFfmpeg, x, verY + 116, w, 26, TRUE);
    /* 防止极端小窗口时按钮压到状态栏外。 */
    if (verY + 116 + 26 > rc.bottom - sbH) { ShowWindow(app->btnFfmpeg, SW_HIDE); }
    else { ShowWindow(app->btnFfmpeg, app->panelVisible ? SW_SHOW : SW_HIDE); }
}

/* ---------------------------------------------------------------------------
 * 控件创建
 * ------------------------------------------------------------------------*/

/* 创建一个普通按钮。 */
static HWND ui_make_button(XuUi* app, const wchar_t* text, int id, int def)
{
    /* 默认按钮用 BS_DEFPUSHBUTTON 更容易被回车触发。 */
    HWND h = CreateWindowExW(0, L"BUTTON", text,
                             WS_CHILD | WS_VISIBLE | WS_TABSTOP |
                             (def ? BS_DEFPUSHBUTTON : BS_PUSHBUTTON),
                             0, 0, 10, 10, app->hwnd, (HMENU)(INT_PTR)id, app->inst, NULL);
    /* 统一字体。 */
    ui_set_font(h);
    return h;
}

/* 创建静态标签。 */
static HWND ui_make_label(XuUi* app, const wchar_t* text, int id)
{
    /* SS_LEFT 单行文本。 */
    HWND h = CreateWindowExW(0, L"STATIC", text, WS_CHILD | WS_VISIBLE | SS_LEFT,
                             0, 0, 10, 10, app->hwnd, (HMENU)(INT_PTR)id, app->inst, NULL);
    ui_set_font(h);
    return h;
}

/* 创建下拉框（CBS_DROPDOWNLIST，只能选不能输入）。 */
static HWND ui_make_combo(XuUi* app, int id)
{
    /* 高度 200 是下拉列表展开高度，实际显示高度由布局决定。 */
    HWND h = CreateWindowExW(0, L"COMBOBOX", L"",
                             WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL |
                             CBS_DROPDOWNLIST,
                             0, 0, 100, 200, app->hwnd, (HMENU)(INT_PTR)id, app->inst, NULL);
    ui_set_font(h);
    return h;
}

/* 往下拉框加一项并返回索引。 */
static void ui_combo_add(HWND combo, const wchar_t* text)
{
    /* CB_ADDSTRING 返回新索引，-1 表示失败（这里忽略）。 */
    SendMessageW(combo, CB_ADDSTRING, 0, (LPARAM)text);
}

/* 创建右侧所有控件。 */
static void ui_create_controls(XuUi* app)
{
    /* 画布：自绘窗口类（在 xu_ui_run 里注册）。 */
    app->canvas = CreateWindowExW(WS_EX_ACCEPTFILES, L"XuMouCanvas", L"",
                                  WS_CHILD | WS_VISIBLE | WS_CLIPCHILDREN,
                                  0, 0, 10, 10, app->hwnd, (HMENU)IDC_CANVAS, app->inst, NULL);
    /* 状态栏：comctl32 提供的标准状态栏，两段。 */
    app->status = CreateWindowExW(0, STATUSCLASSNAMEW, L"",
                                  WS_CHILD | WS_VISIBLE | SBARS_SIZEGRIP,
                                  0, 0, 10, 10, app->hwnd, (HMENU)IDC_STATUS, app->inst, NULL);
    ui_set_font(app->status);
    /* 第二段宽度 280 像素（放“列×行 · 字符 4×8 px · 输出 W×H · 徐某”）。 */
    {
        int parts[2];
        parts[0] = 400; /* 第一段初始宽度，WM_SIZE 时会重新分配 */
        parts[1] = -1;
        SendMessageW(app->status, SB_SETPARTS, 2, (LPARAM)parts);
    }

    /* 主操作按钮。 */
    app->btnOpen = ui_make_button(app, L"打开视频/图片…", IDC_BTN_OPEN, 1);
    app->btnPlay = ui_make_button(app, L"播放 / 暂停（空格）", IDC_BTN_PLAY, 0);
    app->btnStop = ui_make_button(app, L"停止", IDC_BTN_STOP, 0);
    app->btnSave = ui_make_button(app, L"保存 PNG / JPEG…", IDC_BTN_SAVE, 0);
    app->btnExport = ui_make_button(app, L"导出字符视频…", IDC_BTN_EXPORT, 0);
    app->btnTxt = ui_make_button(app, L"导出 TXT 字符画…", IDC_BTN_TXT, 0);

    /* 列数：10~800，默认 300（与原版一致）。 */
    app->lblCols = ui_make_label(app, L"字符列数（10~800）", IDC_LBL_COLS);
    app->edCols = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"300",
                                  WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_NUMBER | ES_RIGHT,
                                  0, 0, 10, 10, app->hwnd, (HMENU)IDC_ED_COLS, app->inst, NULL);
    ui_set_font(app->edCols);
    app->sldCols = CreateWindowExW(0, TRACKBAR_CLASSW, L"",
                                   WS_CHILD | WS_VISIBLE | WS_TABSTOP | TBS_HORZ | TBS_AUTOTICKS,
                                   0, 0, 10, 10, app->hwnd, (HMENU)IDC_SLD_COLS, app->inst, NULL);
    SendMessageW(app->sldCols, TBM_SETRANGE, TRUE, MAKELONG(XU_MIN_COLUMNS, XU_MAX_COLUMNS));
    SendMessageW(app->sldCols, TBM_SETTICFREQ, 50, 0);
    SendMessageW(app->sldCols, TBM_SETPOS, TRUE, 300);

    /* 帧率：1~60，默认 24。 */
    app->lblFps = ui_make_label(app, L"播放帧率（1~60）", IDC_LBL_FPS);
    app->edFps = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"24",
                                 WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_NUMBER | ES_RIGHT,
                                 0, 0, 10, 10, app->hwnd, (HMENU)IDC_ED_FPS, app->inst, NULL);
    ui_set_font(app->edFps);
    app->sldFps = CreateWindowExW(0, TRACKBAR_CLASSW, L"",
                                  WS_CHILD | WS_VISIBLE | WS_TABSTOP | TBS_HORZ | TBS_AUTOTICKS,
                                  0, 0, 10, 10, app->hwnd, (HMENU)IDC_SLD_FPS, app->inst, NULL);
    SendMessageW(app->sldFps, TBM_SETRANGE, TRUE, MAKELONG(1, 60));
    SendMessageW(app->sldFps, TBM_SETTICFREQ, 5, 0);
    SendMessageW(app->sldFps, TBM_SETPOS, TRUE, 24);

    /* 音量：0~100，默认 50。 */
    app->lblVol = ui_make_label(app, L"音量（0~100）：50", IDC_LBL_VOL);
    app->sldVol = CreateWindowExW(0, TRACKBAR_CLASSW, L"",
                                  WS_CHILD | WS_VISIBLE | WS_TABSTOP | TBS_HORZ | TBS_AUTOTICKS,
                                  0, 0, 10, 10, app->hwnd, (HMENU)IDC_SLD_VOL, app->inst, NULL);
    SendMessageW(app->sldVol, TBM_SETRANGE, TRUE, MAKELONG(0, 100));
    SendMessageW(app->sldVol, TBM_SETTICFREQ, 10, 0);
    SendMessageW(app->sldVol, TBM_SETPOS, TRUE, 50);

    /* 复选框。 */
    app->chkFill = CreateWindowExW(0, L"BUTTON", L"背景颜色填充（关=纯黑底）",
                                   WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_AUTOCHECKBOX,
                                   0, 0, 10, 10, app->hwnd, (HMENU)IDC_CHK_FILL, app->inst, NULL);
    ui_set_font(app->chkFill);
    SendMessageW(app->chkFill, BM_SETCHECK, BST_CHECKED, 0);
    app->chkAudio = CreateWindowExW(0, L"BUTTON", L"导出时保留音频",
                                    WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_AUTOCHECKBOX,
                                    0, 0, 10, 10, app->hwnd, (HMENU)IDC_CHK_AUDIO, app->inst, NULL);
    ui_set_font(app->chkAudio);
    SendMessageW(app->chkAudio, BM_SETCHECK, BST_CHECKED, 0);

    /* 导出设置下拉框。 */
    app->lblEnc = ui_make_label(app, L"编码", IDC_LBL_ENC);
    app->cmbEnc = ui_make_combo(app, IDC_CMB_ENC);
    ui_combo_add(app->cmbEnc, L"H.264");
    ui_combo_add(app->cmbEnc, L"HEVC");
    SendMessageW(app->cmbEnc, CB_SETCURSEL, 0, 0);

    app->lblCont = ui_make_label(app, L"封装", IDC_LBL_CONT);
    app->cmbCont = ui_make_combo(app, IDC_CMB_CONT);
    ui_combo_add(app->cmbCont, L"MP4");
    ui_combo_add(app->cmbCont, L"MKV");
    SendMessageW(app->cmbCont, CB_SETCURSEL, 0, 0);

    app->lblQual = ui_make_label(app, L"质量", IDC_LBL_QUAL);
    app->cmbQual = ui_make_combo(app, IDC_CMB_QUAL);
    ui_combo_add(app->cmbQual, L"高");
    ui_combo_add(app->cmbQual, L"中");
    ui_combo_add(app->cmbQual, L"低");
    SendMessageW(app->cmbQual, CB_SETCURSEL, 1, 0);

    app->lblAccel = ui_make_label(app, L"加速", IDC_LBL_ACCEL);
    app->cmbAccel = ui_make_combo(app, IDC_CMB_ACCEL);
    ui_combo_add(app->cmbAccel, L"自动（显卡优先）");
    ui_combo_add(app->cmbAccel, L"仅 CPU");
    ui_combo_add(app->cmbAccel, L"NVENC");
    ui_combo_add(app->cmbAccel, L"QSV");
    ui_combo_add(app->cmbAccel, L"AMF");
    SendMessageW(app->cmbAccel, CB_SETCURSEL, 0, 0);

    /* 进度条与取消按钮（初始隐藏，导出时出现）。 */
    app->progress = CreateWindowExW(0, PROGRESS_CLASSW, L"",
                                    WS_CHILD | PBS_SMOOTH, 0, 0, 10, 10,
                                    app->hwnd, (HMENU)IDC_PROGRESS, app->inst, NULL);
    SendMessageW(app->progress, PBM_SETRANGE32, 0, 1000);
    app->btnCancel = ui_make_button(app, L"取消导出", IDC_BTN_CANCEL, 0);
    ShowWindow(app->progress, SW_HIDE);
    ShowWindow(app->btnCancel, SW_HIDE);

    /* 版本说明与提示。 */
    app->verText = CreateWindowExW(0, L"STATIC",
                                   L"徐某 ASCII 字符视频渲染器\n"
                                   L"字符格 4×8 px · 列数 10~800\n"
                                   L"ffmpeg 解码 · ffplay 原声\n"
                                   L"长视频 apad + 帧数/时长双重校验",
                                   WS_CHILD | WS_VISIBLE | SS_LEFT,
                                   0, 0, 10, 10, app->hwnd, (HMENU)IDC_VER_TEXT, app->inst, NULL);
    ui_set_font(app->verText);
    app->hintText = CreateWindowExW(0, L"STATIC",
                                    L"提示：拖入文件即可打开；空格播放/暂停。",
                                    WS_CHILD | WS_VISIBLE | SS_LEFT,
                                    0, 0, 10, 10, app->hwnd, (HMENU)IDC_HINT_TEXT, app->inst, NULL);
    ui_set_font(app->hintText);
    /* 定位 ffmpeg 按钮。 */
    app->btnFfmpeg = ui_make_button(app, L"定位 FFmpeg…", IDC_BTN_FFMPEG, 0);
}

/* ---------------------------------------------------------------------------
 * 菜单与快捷键
 * ------------------------------------------------------------------------*/

/* 创建菜单栏（不需要访问应用状态，参数留空）。 */
static HMENU ui_create_menu(void)
{
    /* 顶层菜单栏。 */
    HMENU bar = CreateMenu();
    /* 文件菜单。 */
    HMENU file = CreatePopupMenu();
    AppendMenuW(file, MF_STRING, IDM_OPEN, L"打开视频/图片(&O)...\tCtrl+O");
    AppendMenuW(file, MF_STRING, IDM_SAVE, L"保存当前字符画(&S)...\tCtrl+S");
    AppendMenuW(file, MF_STRING, IDM_EXPORT, L"导出字符视频(&E)...\tCtrl+E");
    AppendMenuW(file, MF_STRING, IDM_TXT, L"导出 TXT 字符画(&T)...\tCtrl+T");
    AppendMenuW(file, MF_SEPARATOR, 0, NULL);
    AppendMenuW(file, MF_STRING, IDM_FIND_FFMPEG, L"定位 FFmpeg...");
    AppendMenuW(file, MF_SEPARATOR, 0, NULL);
    AppendMenuW(file, MF_STRING, IDM_EXIT, L"退出(&Q)\tCtrl+Q");
    AppendMenuW(bar, MF_POPUP, (UINT_PTR)file, L"文件(&F)");

    /* 播放菜单。 */
    HMENU play = CreatePopupMenu();
    AppendMenuW(play, MF_STRING, IDM_PLAY, L"播放 / 暂停\t空格");
    AppendMenuW(play, MF_STRING, IDM_STOP, L"停止");
    AppendMenuW(bar, MF_POPUP, (UINT_PTR)play, L"播放(&P)");

    /* 视图菜单。 */
    HMENU view = CreatePopupMenu();
    AppendMenuW(view, MF_STRING, IDM_PANEL, L"显示/隐藏控制面板");
    AppendMenuW(bar, MF_POPUP, (UINT_PTR)view, L"视图(&V)");

    /* 帮助菜单。 */
    HMENU help = CreatePopupMenu();
    AppendMenuW(help, MF_STRING, IDM_ABOUT, L"关于(&A)...");
    AppendMenuW(bar, MF_POPUP, (UINT_PTR)help, L"帮助(&H)");
    return bar;
}

/* ---------------------------------------------------------------------------
 * 窗口过程
 * ------------------------------------------------------------------------*/
static LRESULT CALLBACK main_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    /* 统一取全局实例。 */
    XuUi* app = &g_app;

    switch (msg)
    {
    case WM_CREATE:
        /* 记录主窗口句柄，其余控件在 xu_ui_run 里创建（此时 g_app 已就绪）。 */
        app->hwnd = hwnd;
        return 0;

    case WM_SIZE:
        /* 窗口尺寸变化：重排画布与右侧控件。 */
        ui_layout(app);
        return 0;

    case WM_GETMINMAXINFO:
        {
            /* 最小窗口尺寸：保证右侧面板不被挤爆。 */
            MINMAXINFO* mmi = (MINMAXINFO*)lp;
            mmi->ptMinTrackSize.x = 900;
            mmi->ptMinTrackSize.y = 600;
            return 0;
        }

    case WM_DROPFILES:
        /* 拖入文件：交给共用处理函数。 */
        ui_handle_drop(app, (HDROP)wp);
        return 0;

    case WM_HSCROLL:
        {
            /* 滑块变化：lParam 是滑块窗口句柄。 */
            HWND ctl = (HWND)lp;
            if (app->syncing) { return 0; }
            if (ctl == app->sldCols)
            {
                /* 列数滑块。 */
                int v = (int)SendMessageW(app->sldCols, TBM_GETPOS, 0, 0);
                ui_apply_columns(app, v);
            }
            else if (ctl == app->sldFps)
            {
                /* 帧率滑块：改完要重启解码才生效。 */
                int v = (int)SendMessageW(app->sldFps, TBM_GETPOS, 0, 0);
                if (v < 1) { v = 1; }
                if (v > 60) { v = 60; }
                if (v != app->fps)
                {
                    app->fps = v;
                    /* 同步数字框。 */
                    app->syncing = 1;
                    wchar_t buf[16];
                    swprintf(buf, 16, L"%d", v);
                    SetWindowTextW(app->edFps, buf);
                    app->syncing = 0;
                    /* 播放中按新帧率重启。 */
                    if (InterlockedCompareExchange(&app->playing, 0, 0) != 0)
                    {
                        double pos = ui_position(app);
                        ui_play_start(app, pos);
                    }
                }
            }
            else if (ctl == app->sldVol)
            {
                /* 音量滑块。 */
                int v = (int)SendMessageW(app->sldVol, TBM_GETPOS, 0, 0);
                app->volume = v;
                /* 标签上显示当前数值。 */
                wchar_t buf[64];
                swprintf(buf, 64, L"音量（0~100）：%d", v);
                SetWindowTextW(app->lblVol, buf);
                /* 播放中实时生效（重建 ffplay）。 */
                ui_apply_volume(app);
            }
            return 0;
        }

    case WM_COMMAND:
        {
            /* 控件/菜单命令。 */
            int id = LOWORD(wp);
            int code = HIWORD(wp);
            switch (id)
            {
            case IDM_OPEN: ui_open_dialog(app);
                return 0;
            case IDM_SAVE: ui_save_png(app);
                return 0;
            case IDM_EXPORT: ui_export_start(app);
                return 0;
            case IDM_TXT: ui_export_txt(app);
                return 0;
            case IDM_FIND_FFMPEG: ui_locate_ffmpeg(app);
                return 0;
            case IDM_EXIT: SendMessageW(hwnd, WM_CLOSE, 0, 0);
                return 0;
            case IDM_PANEL: ui_toggle_panel(app);
                return 0;
            case IDM_ABOUT: ui_about(app);
                return 0;
            case IDM_PLAY:
                /* 播放/暂停切换。 */
                if (app->isImage || app->path[0] == 0) { return 0; }
                if (InterlockedCompareExchange(&app->playing, 0, 0) != 0)
                {
                    ui_play_pause(app);
                    ui_status(app, L"已暂停");
                }
                else
                {
                    /* 从上次位置继续。 */
                    ui_play_start(app, app->startOffset);
                }
                return 0;
            case IDM_STOP:
                /* 停止：回片头并清空画面。 */
                ui_play_stop(app, 1);
                app->artValid = 0;
                app->lastSeq = 0;
                InvalidateRect(app->canvas, NULL, FALSE);
                ui_status(app, L"已停止");
                return 0;

            case IDC_BTN_OPEN: ui_open_dialog(app);
                return 0;
            case IDC_BTN_SAVE: ui_save_png(app);
                return 0;
            case IDC_BTN_EXPORT: ui_export_start(app);
                return 0;
            case IDC_BTN_TXT: ui_export_txt(app);
                return 0;
            case IDC_BTN_FFMPEG: ui_locate_ffmpeg(app);
                return 0;
            case IDC_BTN_PLAY:
                /* 与菜单同逻辑。 */
                SendMessageW(hwnd, WM_COMMAND, MAKEWPARAM(IDM_PLAY, 0), 0);
                return 0;
            case IDC_BTN_STOP:
                SendMessageW(hwnd, WM_COMMAND, MAKEWPARAM(IDM_STOP, 0), 0);
                return 0;
            case IDC_BTN_CANCEL:
                /* 取消导出：置原子标志，导出线程下一帧检查到就收尾。 */
                InterlockedExchange(&app->cancelReq, 1);
                ui_status(app, L"正在取消导出…");
                return 0;

            case IDC_CHK_FILL:
                /* 背景填充：BM_GETCHECK 取当前状态。 */
                if (code == BN_CLICKED)
                {
                    app->fillBg = (SendMessageW(app->chkFill, BM_GETCHECK, 0, 0) == BST_CHECKED) ? 1 : 0;
                    ui_apply_fill(app);
                }
                return 0;

            case IDC_ED_COLS:
                /* 数字框失焦时应用（避免边输入边重启解码）。 */
                if (code == EN_KILLFOCUS || code == EN_UPDATE)
                {
                    if (app->syncing) { return 0; }
                    wchar_t buf[32];
                    GetWindowTextW(app->edCols, buf, 32);
                    int v = _wtoi(buf);
                    if (code == EN_KILLFOCUS)
                    {
                        /* 空值/非法值回填当前值。 */
                        if (v < XU_MIN_COLUMNS || v > XU_MAX_COLUMNS) { v = app->columns; }
                        ui_apply_columns(app, v);
                        /* 连控件一起纠正（用户输入 5 会变成 10）。 */
                        app->syncing = 1;
                        swprintf(buf, 32, L"%d", app->columns);
                        SetWindowTextW(app->edCols, buf);
                        app->syncing = 0;
                    }
                }
                return 0;

            case IDC_ED_FPS:
                /* 帧率数字框。 */
                if (code == EN_KILLFOCUS && !app->syncing)
                {
                    wchar_t buf[32];
                    GetWindowTextW(app->edFps, buf, 32);
                    int v = _wtoi(buf);
                    if (v < 1) { v = 1; }
                    if (v > 60) { v = 60; }
                    app->fps = v;
                    app->syncing = 1;
                    swprintf(buf, 32, L"%d", v);
                    SetWindowTextW(app->edFps, buf);
                    SendMessageW(app->sldFps, TBM_SETPOS, TRUE, (LPARAM)v);
                    app->syncing = 0;
                    /* 播放中重启解码。 */
                    if (InterlockedCompareExchange(&app->playing, 0, 0) != 0)
                    {
                        double pos = ui_position(app);
                        ui_play_start(app, pos);
                    }
                }
                return 0;

            default:
                break;
            }
            return 0;
        }

    case WM_XU_PROGRESS:
        {
            /* 导出线程上报进度：刷新进度条与状态栏。 */
            unsigned long long cur = app->progCur, total = app->progTotal;
            int pos = 0;
            if (total > 0)
            {
                /* 换算成千分比（进度条范围 0~1000）。 */
                double ratio = (double)cur / (double)total;
                if (ratio > 1.0) { ratio = 1.0; }
                pos = (int)(ratio * 1000.0);
            }
            SendMessageW(app->progress, PBM_SETPOS, (WPARAM)pos, 0);
            ui_status(app, app->progMsg);
            return 0;
        }

    case WM_XU_DONE:
        /* 导出线程结束：恢复界面并提示结果。 */
        ui_export_finished(app);
        return 0;

    case WM_TIMER:
        /* 播放刷新定时器。 */
        if (wp == IDT_TICK)
        {
            ui_tick(app);
            return 0;
        }
        if (wp == IDT_SNAP)
        {
            /* 快照模式：抓窗口存 PNG 后退出。 */
            KillTimer(hwnd, IDT_SNAP);
            extern void xu_ui_capture_to_file(HWND hwnd, const wchar_t* path);
            xu_ui_capture_to_file(hwnd, app->snapPath);
            PostMessageW(hwnd, WM_CLOSE, 0, 0);
            return 0;
        }
        return 0;

    case WM_CLOSE:
        /* 关闭：先停播放，再销毁窗口。 */
        ui_play_stop(app, 1);
        DestroyWindow(hwnd);
        return 0;

    case WM_DESTROY:
        /* 定时器与 GDI+ 收尾。 */
        KillTimer(hwnd, IDT_TICK);
        xu_gdiplus_shutdown();
        PostQuitMessage(0);
        return 0;

    default:
        break;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/* ---------------------------------------------------------------------------
 * 窗口抓图（--ui-snapshot 用）
 * ------------------------------------------------------------------------*/

/* 把窗口（含标题栏与控件）画进内存位图并存成 PNG。 */
void xu_ui_capture_to_file(HWND hwnd, const wchar_t* path)
{
    /* 窗口整体尺寸。 */
    RECT rc;
    GetWindowRect(hwnd, &rc);
    int w = rc.right - rc.left, h = rc.bottom - rc.top;
    if (w <= 0 || h <= 0) { return; }
    /* 屏幕 DC 作为兼容位图模板。 */
    HDC screen = GetDC(NULL);
    HDC mem = CreateCompatibleDC(screen);
    HBITMAP bmp = CreateCompatibleBitmap(screen, w, h);
    HGDIOBJ oldBmp = SelectObject(mem, bmp);
    /* PrintWindow 即使窗口被遮挡也能画出内容。 */
    BOOL ok = PrintWindow(hwnd, mem, 0);
    if (!ok)
    {
        /* 失败时退回屏幕抓取（要求窗口在最前面）。 */
        BitBlt(mem, 0, 0, w, h, screen, rc.left, rc.top, SRCCOPY);
    }
    /* 取 32 位顶朝下的像素。 */
    BITMAPINFO bi;
    memset(&bi, 0, sizeof(bi));
    bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bi.bmiHeader.biWidth = w;
    bi.bmiHeader.biHeight = -h; /* 负值表示顶朝下，省一次翻转 */
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;
    /* 字节缓冲。 */
    uint8_t* bgra = (uint8_t*)malloc((size_t)w * (size_t)h * 4u);
    if (bgra != NULL)
    {
        if (GetDIBits(mem, bmp, 0, (UINT)h, bgra, &bi, DIB_RGB_COLORS) != 0)
        {
            /* 转成 RGB24 再交给 GDI+ 存 PNG（GDI+ 不直接吃 BGRA 缓冲）。 */
            uint8_t* rgb = (uint8_t*)malloc((size_t)w * (size_t)h * 3u);
            if (rgb != NULL)
            {
                for (int y = 0; y < h; ++y)
                {
                    for (int x = 0; x < w; ++x)
                    {
                        /* 源像素 BGRA。 */
                        const uint8_t* s = bgra + ((size_t)y * (size_t)w + (size_t)x) * 4u;
                        /* 目标像素 RGB。 */
                        uint8_t* d = rgb + ((size_t)y * (size_t)w + (size_t)x) * 3u;
                        d[0] = s[2];
                        d[1] = s[1];
                        d[2] = s[0];
                    }
                }
                /* 保存。 */
                xu_save_image(path, rgb, w, h);
                free(rgb);
            }
        }
        free(bgra);
    }
    /* 回收 GDI 对象。 */
    SelectObject(mem, oldBmp);
    DeleteObject(bmp);
    DeleteDC(mem);
    ReleaseDC(NULL, screen);
}

/* ---------------------------------------------------------------------------
 * 入口
 * ------------------------------------------------------------------------*/

/* 通用初始化：注册窗口类、建窗口、建控件、装菜单。
 * tips=1 时若找不到 ffmpeg 会弹提示；--ui-snapshot 等自动化场景传 0，避免卡在弹窗。 */
static int ui_init(XuUi* app, HINSTANCE inst, int show, int tips)
{
    /* 清零全局状态。 */
    memset(app, 0, sizeof(*app));
    app->inst = inst;
    /* 默认参数（与原版一致）。 */
    app->columns = 300;
    app->fps = 24;
    app->volume = 50;
    app->fillBg = 1;
    app->panelVisible = 1;
    /* 初始化临界区（保护共享帧缓冲）。 */
    InitializeCriticalSection(&app->lock);
    /* 图集与 GDI+。 */
    xu_atlas_init(&app->atlas);
    xu_gdiplus_init();
    /* 定位 ffmpeg/ffprobe/ffplay。 */
    xu_tools_init(&app->tools);

    /* 注册主窗口类。 */
    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    /* CS_HREDRAW|CS_VREDRAW：尺寸变化时整窗重画。 */
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = main_proc;
    wc.hInstance = inst;
    /* 资源 ID 1 是 windres 编入的图标（构建脚本两个 exe 各用一份）。 */
    wc.hIcon = LoadIconW(inst, MAKEINTRESOURCEW(1));
    wc.hIconSm = wc.hIcon;
    wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    /* 主窗口背景用对话框色，控件区看起来是原生风格。 */
    wc.hbrBackground = (HBRUSH)(COLOR_BTNFACE + 1);
    wc.lpszClassName = L"XuMouAsciiMain";
    if (!RegisterClassExW(&wc)) { return 0; }

    /* 注册画布窗口类（黑底自绘）。 */
    WNDCLASSEXW cc;
    memset(&cc, 0, sizeof(cc));
    cc.cbSize = sizeof(cc);
    cc.style = CS_HREDRAW | CS_VREDRAW;
    cc.lpfnWndProc = canvas_proc;
    cc.hInstance = inst;
    cc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    /* 黑色背景刷：空状态时立刻就是黑底。 */
    cc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
    cc.lpszClassName = L"XuMouCanvas";
    if (!RegisterClassExW(&cc)) { return 0; }

    /* 标题栏署名“徐某”。 */
    wchar_t title[256];
    swprintf(title, 256, L"徐某 ASCII 字符视频渲染器 - %ls", xu_version_name());
    /* 默认窗口尺寸 1400×920，但要按屏幕工作区夹一下：小屏（1024×768）上
     * 不能超出桌面，否则右侧面板会被屏幕边缘切掉，用户点不到按钮。 */
    int winW = 1400, winH = 920;
    RECT work;
    if (SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0))
    {
        /* 工作区尺寸（去掉任务栏）。 */
        int aw = work.right - work.left;
        int ah = work.bottom - work.top;
        /* 留出窗口边框余量，最多占满工作区。 */
        if (winW > aw) { winW = aw; }
        if (winH > ah) { winH = ah; }
    }
    /* 创建主窗口。 */
    app->hwnd = CreateWindowExW(WS_EX_ACCEPTFILES, L"XuMouAsciiMain", title,
                                WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
                                CW_USEDEFAULT, CW_USEDEFAULT, winW, winH,
                                NULL, NULL, inst, NULL);
    if (app->hwnd == NULL) { return 0; }

    /* 菜单。 */
    SetMenu(app->hwnd, ui_create_menu());
    /* 快捷键表：Ctrl+O/S/E/T/Q 与空格。 */
    {
        ACCEL acc[6];
        acc[0].fVirt = FVIRTKEY | FCONTROL;
        acc[0].key = 'O';
        acc[0].cmd = IDM_OPEN;
        acc[1].fVirt = FVIRTKEY | FCONTROL;
        acc[1].key = 'S';
        acc[1].cmd = IDM_SAVE;
        acc[2].fVirt = FVIRTKEY | FCONTROL;
        acc[2].key = 'E';
        acc[2].cmd = IDM_EXPORT;
        acc[3].fVirt = FVIRTKEY | FCONTROL;
        acc[3].key = 'T';
        acc[3].cmd = IDM_TXT;
        acc[4].fVirt = FVIRTKEY | FCONTROL;
        acc[4].key = 'Q';
        acc[4].cmd = IDM_EXIT;
        acc[5].fVirt = FVIRTKEY;
        acc[5].key = VK_SPACE;
        acc[5].cmd = IDM_PLAY;
        app->accel = CreateAcceleratorTableW(acc, 6);
    }
    /* 控件。 */
    ui_create_controls(app);
    /* 允许拖放：主窗口与画布都要接受（拖到黑画布上是用户最常见的动作）。 */
    DragAcceptFiles(app->hwnd, TRUE);
    DragAcceptFiles(app->canvas, TRUE);
    /* 初始布局。 */
    ui_layout(app);
    /* 播放定时器：15ms 一次（约 66Hz 轮询，渲染跟不上会自动跳过）。 */
    SetTimer(app->hwnd, IDT_TICK, 15, NULL);
    /* 初始状态栏。 */
    ui_status(app, L"就绪：拖入视频或图片，或按 Ctrl+O 打开");
    /* 显示窗口。 */
    ShowWindow(app->hwnd, show);
    UpdateWindow(app->hwnd);

    /* 没有 ffmpeg 时引导用户定位（不阻塞启动，用户可以先看界面）。 */
    if (!app->tools.ok && tips)
    {
        MessageBoxW(app->hwnd,
                    L"未找到 ffmpeg/ffprobe/ffplay。\n\n"
                    L"请把 ffmpeg 放在程序目录的 ffmpeg 子目录里，\n"
                    L"或用“文件 → 定位 FFmpeg…”手动指定 ffmpeg.exe。",
                    L"徐某 ASCII", MB_ICONWARNING);
    }
    return 1;
}

/* 跑消息循环。 */
int xu_ui_run(HINSTANCE inst, int show)
{
    /* 公共控件初始化（状态栏/滑块/进度条都需要）。 */
    INITCOMMONCONTROLSEX icc;
    icc.dwSize = sizeof(icc);
    icc.dwICC = ICC_BAR_CLASSES | ICC_WIN95_CLASSES | ICC_PROGRESS_CLASS;
    InitCommonControlsEx(&icc);

    /* 初始化窗口与控件。 */
    if (!ui_init(&g_app, inst, show, 1)) { return 1; }

    /* 消息循环：先过快捷键表，再常规分发。 */
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0)
    {
        if (g_app.accel != NULL && TranslateAcceleratorW(g_app.hwnd, g_app.accel, &msg)) { continue; }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    /* 释放资源。 */
    if (g_app.accel != NULL) { DestroyAcceleratorTable(g_app.accel); }
    free(g_app.srcImage);
    free(g_app.art);
    free(g_app.latest);
    free(g_app.gridCopy);
    DeleteCriticalSection(&g_app.lock);
    return (int)msg.wParam;
}

/* --ui-snapshot 实现。 */
int xu_ui_snapshot(const wchar_t* image, const wchar_t* out_path, int columns)
{
    /* 公共控件初始化。 */
    INITCOMMONCONTROLSEX icc;
    icc.dwSize = sizeof(icc);
    icc.dwICC = ICC_BAR_CLASSES | ICC_WIN95_CLASSES | ICC_PROGRESS_CLASS;
    InitCommonControlsEx(&icc);

    /* 初始化窗口。 */
    if (!ui_init(&g_app, GetModuleHandleW(NULL), SW_SHOWNORMAL, 0)) { return 1; }
    /* 标记快照模式与输出路径。 */
    g_app.snapshotMode = 1;
    wcsncpy(g_app.snapPath, out_path, XU_PATH_MAX - 1);
    g_app.snapPath[XU_PATH_MAX - 1] = 0;
    /* 设置列数（可选参数）。 */
    if (columns > 0) { ui_apply_columns(&g_app, columns); }
    /* 打开图片。 */
    if (image != NULL) { ui_open_path(&g_app, image); }
    /* 窗口置顶，保证 PrintWindow 拿到真实画面。 */
    SetWindowPos(g_app.hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    /* 1.2 秒后截图（等控件与画布都画完）。 */
    SetTimer(g_app.hwnd, IDT_SNAP, 1200, NULL);
    /* 跑消息循环直到退出。 */
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0)
    {
        if (g_app.accel != NULL && TranslateAcceleratorW(g_app.hwnd, g_app.accel, &msg)) { continue; }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    /* 释放资源。 */
    if (g_app.accel != NULL) { DestroyAcceleratorTable(g_app.accel); }
    free(g_app.srcImage);
    free(g_app.art);
    free(g_app.latest);
    free(g_app.gridCopy);
    DeleteCriticalSection(&g_app.lock);
    return 0;
}