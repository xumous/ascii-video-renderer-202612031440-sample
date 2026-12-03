/* ============================================================================
 * xu_common.h —— 徐某 ASCII 字符视频渲染器（纯 C99 + Win32）公共基础层
 *
 * 为什么单独抽一层：工程被拆成引擎/媒体/导出/界面/命令行五个模块，这五个模块
 * 都要“拼命令行字符串、拼路径、判断文件存在、写日志、往控制台打印”，
 * 如果每个模块各写一份，字符串拼接出 bug 会非常难查。集中在这里实现一次，
 * 全工程共用同一套实现，行为一致。
 *
 * 用到的知识：
 *   * Win32 宽窄字符：Windows 的 W 版 API 一律用 UTF-16（wchar_t），文件路径
 *     可能是中文，所以工程的“路径”全部用 wchar_t 保存；仅 ffmpeg 输出解析、
 *     TXT 导出这些纯 ASCII 场景用 char。
 *   * 命令行拼装：CreateProcessW 只接受“一整条命令行字符串”，参数含空格时
 *     必须加双引号，所以这里提供带引号的追加函数，避免路径里有空格时子进程
 *     把路径拆成两个参数（这是 Windows 下最常见的 ffmpeg 调用失败原因）。
 *
 * 与别处的关系：本文件被 xu_engine / xu_media / xu_export / xu_ui / xu_cli /
 * main 全部包含，是整棵调用树的根。
 * ==========================================================================*/
#ifndef XU_COMMON_H
#define XU_COMMON_H

/* 目标系统版本：0x0601 = Windows 7。写死在最前面，保证用得到的新 API 都有声明。 */
#define _WIN32_WINNT 0x0601
/* 全程使用 Unicode（宽字符）API：工程处理的路径可能含中文，ANSI 版 API 会在
 * 非中文系统上乱码；定义 UNICODE/_UNICODE 后 IDC_ARROW 之类的宏才是宽字符版。 */
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
/* 只引入常用 Win32 头，减少编译时间；shellapi 供拖放与命令行拆分使用。 */
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <math.h>

/* 路径缓冲区统一长度：Windows 长路径上限 32767，这里取足够宽松的 1024。 */
#define XU_PATH_MAX 1024
/* 命令行缓冲区长度：ffmpeg 参数较多，2K 个宽字符足够。 */
#define XU_CMD_MAX 4096

/* ---------------------------------------------------------------------------
 * 动态宽字符串：用来拼 CreateProcessW 的命令行。
 * 为什么不用固定数组 + wcscat：ffmpeg 参数长度随路径变化，固定数组容易越界，
 * 而越界在 Release 下不会报错，只会让 ffmpeg 收到被截断的命令行，极难排查。
 * ------------------------------------------------------------------------- */
typedef struct XuWStr
{
    wchar_t* buf; /* 堆上的字符缓冲（始终以 0 结尾） */
    size_t len; /* 已用字符数（不含结尾 0） */
    size_t cap; /* 缓冲容量（含结尾 0） */
    int oom; /* 内存不足标记：一旦置 1，后续追加全部忽略 */
} XuWStr;

/* 初始化一个空字符串（不分配内存，第一次追加时才分配）。 */
void xu_ws_init(XuWStr* s);
/* 释放字符串内部缓冲，可重复调用。 */
void xu_ws_free(XuWStr* s);
/* 追加一段普通文本（不加引号、不加空格）。 */
void xu_ws_add(XuWStr* s, const wchar_t* text);
/* 追加 " 参数" 形式的单个参数：自动加引号，路径含空格也不会被拆开。 */
void xu_ws_add_arg(XuWStr* s, const wchar_t* arg);
/* 按 printf 风格追加一段文本，用于拼接数字参数（-s 1200x672、-r 24 等）。 */
void xu_ws_addf(XuWStr* s, const wchar_t* fmt, ...);
/* 取出内部缓冲；未分配过时返回空串常量，保证调用方不判空。 */
const wchar_t* xu_ws_str(const XuWStr* s);

/* ---------------------------------------------------------------------------
 * 路径与文件小工具
 * ------------------------------------------------------------------------- */
/* 取当前进程 exe 所在目录（不带结尾反斜杠）。成功返回 1。 */
int xu_exe_dir(wchar_t* out, int cap);
/* 拼接 “目录\文件名” 到 out；目录为空时直接用文件名。成功返回 1。 */
int xu_path_join(wchar_t* out, int cap, const wchar_t* dir, const wchar_t* name);
/* 判断路径是否是已存在的普通文件（目录不算）。 */
int xu_file_exists(const wchar_t* path);
/* 取路径所在目录（就地修改副本）；没有分隔符时返回 "."。 */
void xu_path_dirname(const wchar_t* path, wchar_t* out, int cap);
/* 取文件名部分（含扩展名）。 */
void xu_path_basename(const wchar_t* path, wchar_t* out, int cap);
/* 取扩展名（不含点，小写）。没有扩展名时返回空串。 */
void xu_path_ext(const wchar_t* path, wchar_t* out, int cap);
/* 在 out 中生成一个 8 位随机十六进制串，用于临时文件名去重。 */
void xu_random_tag(wchar_t* out, int cap);
/* 若 path 已存在，自动改成 name_1.ext、name_2.ext…（绝不覆盖已有文件）。 */
void xu_unique_path(const wchar_t* path, wchar_t* out, int cap);
/* 删除文件，失败静默忽略（清理临时文件时不该掩盖真正的错误）。 */
void xu_delete_file(const wchar_t* path);
/* 取文件大小（字节）；失败返回 -1。 */
long long xu_file_size(const wchar_t* path);

/* 宽字符转 UTF-8（malloc 出来的缓冲，调用方 free）；失败返回 NULL。 */
char* xu_wide_to_utf8(const wchar_t* text);
/* UTF-8 转宽字符，写入调用方缓冲；成功返回 1。 */
int xu_utf8_to_wide(const char* text, wchar_t* out, int cap);

/* 写调试日志到 %TEMP%\xu-c-win32.log（追加），用于导出失败时排查。 */
void xu_log(const wchar_t* fmt, ...);

/* ---------------------------------------------------------------------------
 * 命令行（无窗口）模式的控制台输出
 * ------------------------------------------------------------------------- */
/* 附加到父进程控制台（没有就新建），只有 CLI 模式调用一次。 */
void xu_cli_attach_console(void);
/* 往控制台输出一行宽字符文本：内部按当前控制台代码页转换，中文不会乱码。 */
void xu_cli_print(const wchar_t* fmt, ...);

/* 取版本号/版本说明等常量文案（界面、关于框、CLI 共用一份）。 */
const wchar_t* xu_version_name(void);
const wchar_t* xu_version_detail(void);

#endif /* XU_COMMON_H */