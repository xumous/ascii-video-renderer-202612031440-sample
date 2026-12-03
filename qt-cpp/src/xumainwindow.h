#ifndef XUMAINWINDOW_H
#define XUMAINWINDOW_H

// ============================================================================
// 主窗口：菜单 / 工具栏 / 字符画布 / 右侧控制面板 / 状态栏 / 导出进度。
// 功能与原版 task6_3 一一对应，播放改用内置 ffmpeg 管道，保证跨平台一致。
// ============================================================================

#include <QImage>
#include <QMainWindow>
#include <QString>

#include "xumedia.h"

class QAction;
class QCheckBox;
class QDockWidget;
class QLabel;
class QProgressDialog;
class QSlider;
class QSpinBox;
class QThread;
class QTimer;
class XuAsciiView;
class XuExportWorker;
struct XuExportConfig;

class XuMainWindow : public QMainWindow
{
    Q_OBJECT

public:
    // 构造界面并初始化播放引擎。
    explicit XuMainWindow(QWidget* parent = nullptr);
    // 析构：确保导出线程退出、子进程回收。
    ~XuMainWindow() override;

    // 供命令行截图/批处理使用：打开视频、加载静态图片、设置列数。
    void openVideoFile(const QString& path);
    void loadStillImage(const QString& path);
    void setCharacterLayout(int columns);

protected:
    // 拖拽进入：只接受本地文件。
    void dragEnterEvent(QDragEnterEvent* event) override;
    // 拖拽释放：图片/视频自动分派。
    void dropEvent(QDropEvent* event) override;
    // 关闭：取消导出并等待线程。
    void closeEvent(QCloseEvent* event) override;

private
    slots  :
    // ---- 菜单/按钮动作 ----


    
    void actionOpen();
    void actionPlayPause();
    void actionStop();
    void actionSaveImage();
    void actionExportVideo();
    void actionExportText();
    void actionToggleDock(bool visible);
    void actionAbout();
    // ---- 参数联动 ----
    void columnsChanged(int value);
    void fpsChanged(int value);
    void volumeChanged(int value);
    void backgroundToggled(bool checked);
    // ---- 播放 ----
    void onFrameReady(const QImage& grid);
    void onPlayingChanged(bool playing);
    void renderTick();
    // ---- 导出 ----
    void startExport(const XuExportConfig& config);
    void onExportFinished(bool ok, const QString& message, const QString& encoder);

private:
    // 构建菜单、工具栏、面板、状态栏。
    void buildUi();
    // 打开视频（公共逻辑）。
    void openVideo(const QString& path);
    // 按当前参数把源帧渲染到画布。
    void renderCurrent();
    // 更新状态栏尺寸信息。
    void updateSizeLabel();
    // 保存当前字符画（PNG/JPEG）。
    void saveCurrentFrame();
    // 导出当前画面为 TXT。
    void exportCurrentText();

    XuAsciiView* m_view = nullptr; // 字符画布
    QDockWidget* m_dock = nullptr; // 右侧控制面板
    QSlider* m_columnsSlider = nullptr; // 列数滑块
    QLabel* m_columnsLabel = nullptr; // 列数数值
    QSpinBox* m_fpsSpin = nullptr; // 帧率
    QSlider* m_volumeSlider = nullptr; // 音量
    QCheckBox* m_backgroundCheck = nullptr; // 背景填充
    QLabel* m_infoLabel = nullptr; // 版本说明
    QLabel* m_sizeLabel = nullptr; // 状态栏尺寸
    QAction* m_dockAction = nullptr; // 视图菜单项

    XuPlayback* m_playback = nullptr; // 播放引擎
    QTimer* m_renderTimer = nullptr; // 帧率节流定时器
    QTimer* m_sliderTimer = nullptr; // 拖动列数滑块的防抖定时器
    QImage m_pendingGrid; // 待渲染网格
    bool m_hasPending = false; // 是否有待渲染帧
    QImage m_sourceFrame; // 最近源帧（图片=原图，视频=网格）
    QImage m_lastImage; // 最近渲染结果
    bool m_currentIsVideo = false; // 当前是否视频
    QString m_currentPath; // 当前文件路径
    double m_pausePosition = 0.0; // 暂停位置（秒）

    QThread* m_exportThread = nullptr; // 导出线程
    XuExportWorker* m_exportWorker = nullptr; // 导出对象
    QProgressDialog* m_exportProgress = nullptr; // 进度对话框
};

#endif // XUMAINWINDOW_H