/* ============================================================================
 * XuMainWindow.h —— 徐某 Win32 版主窗口（菜单 + 自绘画布 + 右侧原生控件 + 状态栏）
 *
 * 全部使用系统原生控件（BUTTON / TRACKBAR / EDIT / UPDOWN / STATIC / CHECKBOX），
 * 不引入任何第三方 UI 库，也不自绘控件，保证“默认系统样式”。
 * 只有中央画布是自绘的：黑底 + 等比最大填充的字符画。
 *
 * 画布与主窗口的关系：画布是独立注册的子窗口类（XuCanvas），
 * 它的 WM_PAINT 会回调本类的 paintCanvas()，这样绘制逻辑集中在一处。
 * ==========================================================================*/
#ifndef XU_MAIN_WINDOW_H
#define XU_MAIN_WINDOW_H

#include "../Engine/XuAsciiEngine.h"
#include "../Media/XuFfmpeg.h"
#include "../Media/XuPlayback.h"

#include <string>
#include <vector>

// 控件与菜单的命令 ID（WM_COMMAND 的 wParam）。
enum XuCmdId
{
    // ---- 右侧面板按钮/控件 ----
    IDC_OPEN = 1001, // 打开视频
    IDC_PLAY, // 播放 / 暂停
    IDC_STOP, // 停止
    IDC_SAVE, // 保存当前字符画 PNG/JPEG
    IDC_EXPORT_VIDEO, // 导出字符视频
    IDC_EXPORT_TEXT, // 导出 TXT
    IDC_COLUMNS_BAR, // 列数滑块
    IDC_COLUMNS_EDIT, // 列数数值显示
    IDC_FPS_EDIT, // 帧率输入
    IDC_FPS_SPIN, // 帧率 Spin
    IDC_VOLUME_BAR, // 音量滑块
    IDC_VOLUME_EDIT, // 音量数值显示
    IDC_FILL_CHECK, // 背景颜色填充
    IDC_LOOP_CHECK, // 循环播放
    IDC_STATUS, // 状态栏
    // ---- 菜单项 ----
    IDM_FILE_OPEN = 2001, // 文件 → 打开
    IDM_FILE_SAVE, // 文件 → 保存当前字符画
    IDM_FILE_EXPORT_VIDEO, // 文件 → 导出字符视频
    IDM_FILE_EXPORT_TEXT, // 文件 → 导出 TXT
    IDM_FILE_EXIT, // 文件 → 退出
    IDM_PLAY_TOGGLE, // 播放 → 播放/暂停
    IDM_PLAY_STOP, // 播放 → 停止
    IDM_VIEW_PANEL, // 视图 → 控制面板显隐
    IDM_HELP_ABOUT // 帮助 → 关于
};

namespace xu
{
    class XuMainWindow
    {
    public:
        // 构造：所有句柄置空，状态取默认值（列数 300、帧率 24、音量 50、背景填充开）。
        XuMainWindow();
        // 析构：释放位图与 GDI 资源。
        ~XuMainWindow();

        // 注册窗口类（画布类与主窗口类），失败返回 false。
        static bool registerClasses(void* hInstance);

        /* 创建并显示主窗口。
     * hInstance 模块句柄；nCmdShow 显示方式；
     * snapshotImage 非空表示“截图模式”（见 --ui-snapshot）：加载该图片，1.5 秒后截图到 snapshotOut 再退出。 */
        bool create(void* hInstance, int nCmdShow,
                    const std::wstring& snapshotImage = std::wstring(),
                    const std::wstring& snapshotOut = std::wstring());

        // 主窗口句柄（消息循环用）。
        void* hwnd() const { return hwnd_; }

        // 快捷键表句柄（消息循环里 TranslateAccelerator 用）。
        void* accel() const { return accel_; }

        // 画布绘制：由画布子窗口的 WM_PAINT 调用（子窗口过程是自由函数，因此公开）。
        void paintCanvas(void* hdc);

        // 打开指定文件（命令行带路径启动时用；内部会分派到视频/图片）。
        void openFile(const std::wstring& path) { openPath(path); }

        // 设置列数（--ui-snapshot 的第 4 个参数用；会同步滑块与数值框）。
        void setColumnsUi(int columns) { setColumns(columns, true); }

        // 处理主窗口消息；返回 true 表示已处理。
        bool handleMessage(void* hwnd, unsigned int msg, unsigned long long wParam,
                           long long lParam, long long& result);

    private:
        // 创建菜单栏。
        void buildMenu();
        // 创建画布与右侧面板上的全部控件。
        void createChildren();
        // 按当前窗口尺寸摆放画布与控件。
        void layout();
        // 刷新状态栏：左=操作提示，右=“列×行 · 字符 4×8 px · 输出 W×H · 徐某”。
        void updateStatus(const std::wstring& tip);
        // 打开任意文件（按扩展名分派到图片或视频）。
        void openPath(const std::wstring& path);
        // 打开图片（静态字符画预览）。
        void openImage(const std::wstring& path);
        // 打开视频（探测 + 启动播放）。
        void openVideo(const std::wstring& path);
        // 播放 / 暂停切换。
        void onPlayPause();
        // 停止播放并回到开头。
        void onStop();
        // 保存当前字符画为 PNG/JPEG。
        void onSaveImage();
        // 导出当前画面为 TXT。
        void onExportText();
        // 打开“导出字符视频”对话框。
        void onExportVideo();
        // 关于对话框。
        void onAbout();
        // 视图菜单：控制面板显隐。
        void togglePanel();
        // 重新计算当前字符画（视频取最新帧，图片用原图）。
        void renderCurrent();
        // 把 art_ 转成 HBITMAP 缓存，避免每次重绘都转换。
        void rebuildBitmap();
        // 定时器：拉取播放帧、检测播完、处理截图模式。
        void onTimer();
        // 滑块消息。
        void onHScroll(int id, int code);
        // 设置列数（滑块/菜单统一入口）。
        void setColumns(int columns, bool fromUi = true);
        // 设置帧率。
        void setFps(int fps, bool fromUi = true);
        // 设置音量。
        void setVolume(int volume, bool fromUi = true);
        // 把数值写回输入框（避免递归触发）。
        void syncEditors();
        // 截图模式：把主窗口抓成 PNG 后退出。
        void takeSnapshot();
        // 按钮/菜单命令分派。
        void onCommand(int id, int code);
        // 拖拽文件。
        void onDropFiles(void* hdrop);

        // ---- 窗口句柄 ----
        void* hInst_ = nullptr; // 模块实例
        void* hwnd_ = nullptr; // 主窗口
        void* canvas_ = nullptr; // 自绘画布
        void* status_ = nullptr; // 状态栏
        void* menu_ = nullptr; // 菜单栏
        void* accel_ = nullptr; // 快捷键表
        std::vector<void*> panelCtrls_; // 右侧面板上的所有控件（整体显隐用）
        // ---- 面板控件 ----
        void* btnOpen_ = nullptr; // 打开视频
        void* btnPlay_ = nullptr; // 播放/暂停
        void* btnStop_ = nullptr; // 停止
        void* btnSave_ = nullptr; // 保存 PNG
        void* btnExportVideo_ = nullptr; // 导出视频
        void* btnExportText_ = nullptr; // 导出 TXT
        void* lblColumns_ = nullptr; // “字符列数...”标签
        void* barColumns_ = nullptr; // 列数滑块
        void* edColumns_ = nullptr; // 列数数值
        void* lblFps_ = nullptr; // “播放帧率...”标签
        void* edFps_ = nullptr; // 帧率输入
        void* spinFps_ = nullptr; // 帧率 Spin
        void* lblVolume_ = nullptr; // “音量...”标签
        void* barVolume_ = nullptr; // 音量滑块
        void* edVolume_ = nullptr; // 音量数值
        void* chkFill_ = nullptr; // 背景颜色填充
        void* chkLoop_ = nullptr; // 循环播放
        void* lblVersion_ = nullptr; // 版本说明
        void* lblHint_ = nullptr; // 底部提示文字
        // ---- 数据状态 ----
        XuPlayback playback_; // 播放引擎
        XuImage image_; // 当前图片（视频模式下为空）
        XuImage art_; // 当前渲染好的字符画
        void* bitmap_ = nullptr; // art_ 对应的 HBITMAP
        bool imageMode_ = false; // 当前是否图片模式
        int columns_ = 300; // 字符列数
        int fps_ = 24; // 播放帧率
        int volume_ = 50; // 音量
        bool fill_ = true; // 背景填充
        bool panelVisible_ = true; // 控制面板是否可见
        unsigned long long lastSeq_ = 0; // 上一次渲染的播放帧序号
        std::wstring tipText_; // 状态栏左侧提示
        // 截图模式（--ui-snapshot）
        std::wstring snapshotPath_; // 输出 png
        int snapshotTicks_ = 0; // 已经过的定时器次数
        // 同步输入框时用的重入保护
        bool syncing_ = false;
    };
} // namespace xu

#endif // XU_MAIN_WINDOW_H