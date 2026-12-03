/* ============================================================================
 * xu_media.h —— 媒体工具层：ffmpeg 定位、媒体探测、子进程管道、图片读写
 *
 * 设计要点（与 SPEC 第 1 节第 11/12 条对应）：
 *   * ffmpeg 查找顺序：环境变量 → 用户记忆路径（注册表）→ 程序目录/ffmpeg →
 *     程序目录/bin → 常见安装目录 → 系统 PATH；没有 ffprobe 时用 `ffmpeg -i`
 *     的文本输出兜底解析媒体信息。
 *   * 所有子进程都用匿名管道 + STARTF_USESTDHANDLES 通信，stderr 重定向到
 *     日志文件（长视频导出时 stderr 若接管道不读会塞满，直接把 ffmpeg 卡死）。
 *   * 图片读写走 GDI+ 的 C 接口（flat API），只依赖 gdiplus.dll，不需要 C++。
 *
 * 与别处的关系：xu_export 用它跑“解码→渲染→编码”双管道；xu_ui 用它播放、
 * 探测、存图；xu_cli 用它做 --probe / --render / 自检。
 * ==========================================================================*/
#ifndef XU_MEDIA_H
#define XU_MEDIA_H

#include "xu_common.h"
#include <stdint.h>

/* 媒体基本信息；duration=0 表示未知（例如流式输入）。 */
typedef struct XuMediaInfo
{
    int width; /* 视频宽（已按旋转角交换过） */
    int height; /* 视频高 */
    double duration; /* 时长（秒），0 表示读不到 */
    int has_audio; /* 是否有音频流 */
    wchar_t error[256]; /* 失败原因，成功时为空串 */
} XuMediaInfo;

/* 三个随包工具的绝对路径。 */
typedef struct XuTools
{
    wchar_t ffmpeg[XU_PATH_MAX];
    wchar_t ffprobe[XU_PATH_MAX];
    wchar_t ffplay[XU_PATH_MAX];
    int ok; /* 1 表示 ffmpeg 已找到，可以播放/导出 */
} XuTools;

/* ---------------------------------------------------------------------------
 * ffmpeg 定位
 * ------------------------------------------------------------------------- */
/* 按优先级搜索三件套；找不到时 tools->ok=0，界面会引导用户手动定位。 */
void xu_tools_init(XuTools* t);
/* 用户手动指定 ffmpeg.exe 后调用：校验 `ffmpeg -version` 成功则记住并生效。 */
int xu_tools_set_ffmpeg(XuTools* t, const wchar_t* ffmpeg_path);
/* 清空三件套路径（测试用）。 */
void xu_tools_clear(XuTools* t);

/* ---------------------------------------------------------------------------
 * 同步执行命令并收集输出（stdout+stderr 合并）
 * ------------------------------------------------------------------------- */
/* 成功启动返回 1；out 是 malloc 出来的、以 0 结尾的文本，调用方 free。
 * timeout_ms：0 表示无限等待；超时会 TerminateProcess 并把 rc 置 0xFFFFFFFF。 */
int xu_run_capture(const wchar_t* exe, const wchar_t* args, char** out,
                   DWORD timeout_ms, DWORD* rc);

/* ---------------------------------------------------------------------------
 * 子进程（带管道）
 * ------------------------------------------------------------------------- */
typedef struct XuProc
{
    HANDLE proc; /* 进程句柄 */
    HANDLE thread; /* 主线程句柄（关闭它不影响进程） */
    HANDLE out_read; /* 我们这一侧的读端（读子进程 stdout） */
    HANDLE in_write; /* 我们这一侧的写端（写子进程 stdin） */
    DWORD pid; /* 进程 ID */
} XuProc;

/* 启动子进程：want_stdout/want_stdin 指定是否建立对应管道；
 * stderr_log 非空时把 stderr 重定向到该文件（长视频导出必须落盘）。 */
int xu_proc_spawn(XuProc* p, const wchar_t* exe, const wchar_t* cmdline,
                  int want_stdout, int want_stdin, const wchar_t* stderr_log);
/* 阻塞读满 n 字节（管道读会短读，必须循环）；返回实际读到的字节数。 */
size_t xu_read_full(HANDLE h, void* buf, size_t n);
/* 等待子进程结束；timeout_ms=0 表示无限等待。返回 1=已结束并写回退出码。 */
int xu_proc_wait(XuProc* p, DWORD timeout_ms, DWORD* exit_code);
/* 强制结束子进程并回收；可重复调用。 */
void xu_proc_kill(XuProc* p);
/* 关闭所有句柄（不结束进程，用于已经等待结束的场景）。 */
void xu_proc_close(XuProc* p);

/* ---------------------------------------------------------------------------
 * 媒体探测
 * ------------------------------------------------------------------------- */
/* 读取媒体信息：优先 ffprobe，失败再用 ffmpeg -i 文本兜底。
 * 注意：本函数的三个 ffprobe 调用有超时保护，不会被坏文件卡死。 */
void xu_probe_media(const XuTools* t, const wchar_t* path, XuMediaInfo* info);
/* 用 1 帧黑画面实测编码器是否真的可用（比查 -encoders 列表可靠）。 */
int xu_probe_encoder(const XuTools* t, const wchar_t* encoder, int w, int h);
/* 从视频指定时间点抓一帧并缩放成“列×行”的 RGB 网格（改列数时刷新预览用）。
 * buf 至少 cols*rows*3 字节；成功返回 1。 */
int xu_grab_grid(const XuTools* t, const wchar_t* path, double offset,
                 int cols, int rows, uint8_t* buf);

/* ---------------------------------------------------------------------------
 * 图片读写（GDI+ flat API）
 * ------------------------------------------------------------------------- */
/* 启动 GDI+（进程内只启动一次，重复调用安全）。 */
void xu_gdiplus_init(void);
/* 关闭 GDI+（正常退出时调用，进程结束时其实也可以不调）。 */
void xu_gdiplus_shutdown(void);
/* 读图片为 RGB24（bmp/png/jpg/gif/webp 都由 GDI+ 解码）；成功返回 1。 */
int xu_load_image(const wchar_t* path, uint8_t** rgb, int* w, int* h);
/* 按扩展名存 PNG 或 JPEG；成功返回 1。 */
int xu_save_image(const wchar_t* path, const uint8_t* rgb, int w, int h);

#endif /* XU_MEDIA_H */