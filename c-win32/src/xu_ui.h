/* ============================================================================
 * xu_ui.h —— Win32 原生界面
 *
 * 界面结构（默认系统样式，不花哨）：
 *   顶部菜单（文件/播放/视图/帮助） + 中央黑色自绘画布 + 右侧原生控件面板
 *   （按钮、TRACKBAR、EDIT、COMBOBOX、进度条） + 底部状态栏。
 * 署名“徐某”，标题栏与关于框都带它。
 * ==========================================================================*/
#ifndef XU_UI_H
#define XU_UI_H

#include "xu_common.h"

/* 启动图形界面并跑消息循环；返回进程退出码。 */
int xu_ui_run(HINSTANCE inst, int show);

/* --ui-snapshot：打开真实窗口、载入图片、等界面画完后抓窗口存 PNG。
 * 用于自动核对界面外观（SPEC 第 7 节）。返回 0 成功。 */
int xu_ui_snapshot(const wchar_t* image, const wchar_t* out_path, int columns);

#endif /* XU_UI_H */