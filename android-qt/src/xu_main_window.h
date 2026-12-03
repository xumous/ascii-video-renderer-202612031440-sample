#ifndef XU_MAIN_WINDOW_H
#define XU_MAIN_WINDOW_H

// =============================================================================
// 主窗口：菜单 + 工具栏 + 字符画画布 + 右侧控制面板 + 状态栏
// -----------------------------------------------------------------------------
// 结构刻意保持简单（Qt 默认控件样式，无自定义样式表美化的部分），
// 主要是为了让手机和桌面上的行为一致、可读性好。
// 数据流：
//   打开文件 → XuPlayer 解码 → frameReady(QImage) → XuAsciiRenderer::render
//   → XuAsciiView 显示 → 保存 PNG / 导出 TXT / 导出视频
// =============================================================================

#include <QImage>
#include <QMainWindow>
#include <QString>

QT_BEGIN_NAMESPACE
class QCheckBox;
class QLabel;
class QPushButton;
class QScrollArea;
class QSlider;
class QSpinBox;
QT_END_NAMESPACE

class XuAsciiView;
class XuPlayer;

class XuMainWindow : public QMainWindow
{
    Q_OBJECT

public:
    // 构造：搭建界面、连接信号、准备播放器。
    explicit XuMainWindow(QWidget* parent = nullptr);
    // 析构：停止播放，保存必要的路径记忆（这里只停播放）。
    ~XuMainWindow() override;

    // 命令行/外部调用入口：直接打开一个文件（图片或视频自动识别）。
    void openPath(const QString& path);

private
    slots :
    // 菜单/按钮：打开视频。
    
    void openVideo();
    // 菜单/按钮：打开图片。
    void openImage();
    // 播放/暂停切换。
    void togglePlay();
    // 停止播放。
    void stopPlayback();
    // 保存当前字符画为 PNG。
    void savePng();
    // 导出当前画面为 TXT 字符画。
    void exportTxt();
    // 打开导出字符视频对话框。
    void exportVideo();
    // 显示“关于”对话框。
    void showAbout();
    // 列数改变（滑块/数字框双向同步）。
    void onColumnsChanged(int columns);
    // 帧率改变。
    void onFpsChanged(int fps);
    // 音量改变。
    void onVolumeChanged(int volume);
    // 背景填充开关改变。
    void onFillChanged(bool checked);
    // 播放器解码出一帧原始画面。
    void onFrameReady(const QImage& frame);
    // 播放状态变化。
    void onPlayingChanged(bool playing);
    // 播放器报错。
    void onPlayerError(const QString& message);
    // 显示/隐藏控制面板（视图菜单）。
    void togglePanel(bool visible);

private:
    // 搭建全部界面控件。
    void buildUi();
    // 连接所有信号槽。
    void connectSignals();
    // 重新渲染当前帧（列数/背景填充改变时调用）。
    void renderCurrent();
    // 刷新状态栏右侧的尺寸信息。
    void updateStatus();
    // 统一的“保存到导出目录”入口，返回成功后的路径（失败返回空串）。
    QString saveToOutput(const QString& baseName, const QString& ext, const QByteArray& data);
    // 记录最近一次打开文件的目录，下次对话框默认从这里开始。
    void rememberDirectory(const QString& path);

    XuPlayer* m_player = nullptr; // 播放器（QMediaPlayer 封装）
    XuAsciiView* m_view = nullptr; // 字符画画布
    QScrollArea* m_panelArea = nullptr; // 右侧控制面板的滚动容器

    QSlider* m_columnsSlider = nullptr; // 列数滑块 10~800
    QSpinBox* m_columnsSpin = nullptr; // 列数数字框（与滑块同步）
    QSpinBox* m_fpsSpin = nullptr; // 帧率 1~60
    QSlider* m_volumeSlider = nullptr; // 音量 0~100
    QLabel* m_volumeLabel = nullptr; // 音量数值显示
    QCheckBox* m_fillCheck = nullptr; // 背景填充开关
    QLabel* m_columnLabel = nullptr; // 列数数值显示
    QLabel* m_fpsLabel = nullptr; // 帧率数值显示

    QLabel* m_statusLeft = nullptr; // 状态栏左侧提示
    QLabel* m_statusRight = nullptr; // 状态栏右侧尺寸信息
    QPushButton* m_playButton = nullptr; // 播放/暂停按钮（文字随状态切换）

    QImage m_lastFrame; // 最近一帧原始画面（改变参数时重新渲染用）
    QString m_currentPath; // 当前打开的文件路径
    QString m_lastDir; // 上次打开的目录
    bool m_isVideo = false; // 当前是视频还是图片
    bool m_playing = false; // 播放状态
    int m_columns = 300; // 当前列数（默认 300）
    int m_rows = 0; // 当前字符行数
    int m_artWidth = 0; // 输出字符画宽度（像素）
    int m_artHeight = 0; // 输出字符画高度（像素）
    qint64 m_frameCounter = 0; // 已渲染帧数（64 位，长视频不溢出）
};

#endif // XU_MAIN_WINDOW_H