/* ============================================================================
 * xu_export.h —— 字符视频导出（解码 → 渲染 → 编码 三阶段流式管道）
 *
 * 为什么单独一层：导出是“长时间后台任务”，需要进度回调、取消、严格的完整性
 * 校验；把它与界面代码分开后，命令行 --export-video 与界面按钮调用同一套实现，
 * 行为绝对一致。
 *
 * 长视频截断 bug 的强制修复（SPEC 第 3 节）全部落在 xu_export.c 里：
 *   1) 音频 `-af apad` + `-shortest`，让视频长度决定输出长度；
 *   2) 逐帧计数，帧数不足期望 98% 判“导出中断”；
 *   3) 写临时文件，成功后原子改名，同名自动 _1，绝不覆盖；
 *   4) 导出后再探测时长，容差 1.5%（最少 0.5 秒）。
 * ==========================================================================*/
#ifndef XU_EXPORT_H
#define XU_EXPORT_H

#include "xu_media.h"

/* 编码器偏好：auto 会按 NVENC → QSV → AMF → CPU 依次实测回退。 */
typedef enum XuEncoderPref
{
    XU_ENC_AUTO = 0, /* 自动（显卡优先） */
    XU_ENC_CPU = 1, /* 只用 CPU（libx264/libx265） */
    XU_ENC_NVENC = 2, /* 指定 NVIDIA */
    XU_ENC_QSV = 3, /* 指定 Intel QuickSync */
    XU_ENC_AMF = 4 /* 指定 AMD */
} XuEncoderPref;

/* 导出参数：字段与 SPEC 第 1 节第 9 条一一对应。 */
typedef struct XuExportConfig
{
    wchar_t input[XU_PATH_MAX]; /* 源视频 */
    wchar_t output[XU_PATH_MAX]; /* 目标文件（可能因同名而变成 _1） */
    int columns; /* 字符列数 10~800 */
    int fps; /* 输出帧率 1~60 */
    int encoder_pref; /* XuEncoderPref */
    int hevc; /* 0=H.264，1=HEVC */
    int quality; /* 0=高 1=中 2=低 */
    int fill_bg; /* 1=背景颜色填充 */
    int matroska; /* 1=MKV，0=MP4 */
    int include_audio; /* 1=保留音频 */
} XuExportConfig;

/* 导出结果。 */
typedef struct XuExportResult
{
    wchar_t encoder[64]; /* 实际使用的编码器名 */
    unsigned long long frames; /* 实际写入的帧数（64 位，长视频不溢出） */
    wchar_t output[XU_PATH_MAX]; /* 最终落盘路径（可能带 _1） */
    wchar_t error[512]; /* 失败/取消原因 */
} XuExportResult;

/* 进度回调：cur/total 是帧数，msg 是给状态栏看的说明文字。 */
typedef void (*XuProgressCb)(void* user, unsigned long long cur,
                             unsigned long long total, const wchar_t* msg);
/* 取消回调：返回非 0 表示用户要求中止。 */
typedef int (*XuCancelCb)(void* user);

/* 执行导出。返回 0=成功，1=失败（原因在 res->error），2=用户取消。
 * 注意：本函数会阻塞到导出结束，界面必须放到后台线程里调用。 */
int xu_export_video(const XuTools* tools, const XuExportConfig* cfg,
                    XuProgressCb prog, void* user, XuCancelCb cancel,
                    XuExportResult* res);

#endif /* XU_EXPORT_H */