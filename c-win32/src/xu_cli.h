/* ============================================================================
 * xu_cli.h —— 命令行（无界面）入口：--selftest / --render / --export-text /
 *              --probe / --export-video / --ui-snapshot
 *
 * 为什么要有命令行：SPEC 第 7 节要求所有桌面版都能被脚本自动化验证，
 * 因此界面之外必须有一条完全等价的无窗口通路。退出码约定：
 *   0 成功 / 2 参数或输入错误 / 3 渲染保存失败 / 4 导出失败 / 5 探测失败。
 * ==========================================================================*/
#ifndef XU_CLI_H
#define XU_CLI_H

#include "xu_common.h"

/* 执行命令行子命令；argv[0] 是程序名。返回进程退出码。 */
int xu_cli_main(int argc, wchar_t** argv);

/* 自检：渐变图渲染 + TXT + 长视频/短音频导出 + 同名防覆盖。返回 0 全部通过。 */
int xu_cli_selftest(void);

#endif /* XU_CLI_H */