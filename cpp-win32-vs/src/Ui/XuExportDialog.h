/* ============================================================================
 * XuExportDialog.h —— 徐某 Win32 版“导出字符视频”对话框
 *
 * 为什么单独一个模块：导出参数很多（编码/封装/帧率/列数/质量/GPU/音频/填充），
 * 需要独占一块界面 + 独立的后台线程 + 进度/取消逻辑，塞进主窗口会让主窗口失控。
 *
 * 交互约定：
 *   * show() 是模态的：内部跑一个局部消息循环，返回时导出线程一定已经结束；
 *   * 导出在后台线程执行，进度用 PostMessage 回主线程刷新，绝不跨线程直接碰控件；
 *   * 导出期间“取消”按钮变成“取消导出”，完成后变成“关闭”。
 * ==========================================================================*/
#ifndef XU_EXPORT_DIALOG_H
#define XU_EXPORT_DIALOG_H

#include <string>

namespace xu
{
    class XuExportDialog
    {
    public:
        /* 显示模态导出对话框。
     * hInstance 模块句柄；parent 主窗口；
     * inputPath 源视频；columns/fps/fill 为当前界面的默认值。
     * 函数返回时对话框已关闭，导出线程已结束。 */
        static void show(void* hInstance, void* parent, const std::wstring& inputPath,
                         int columns, int fps, bool fill);
    };
} // namespace xu

#endif // XU_EXPORT_DIALOG_H