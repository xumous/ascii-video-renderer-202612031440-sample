#ifndef XU_EXPORT_DIALOG_H
#define XU_EXPORT_DIALOG_H

// =============================================================================
// 导出字符视频对话框
// -----------------------------------------------------------------------------
// 一个对话框同时承担“参数配置”和“导出进度”两个阶段：
//   配置阶段：列数、帧率、质量、是否封装音频、背景填充、输出文件名；
//   导出阶段：进度条 + 状态文字 + 取消按钮，参数全部锁定防止中途改动。
// 导出工作放在 XuExportWorker 里，对话框只负责界面与线程生命周期。
// =============================================================================

#include <QDialog>
#include <QString>

#include "xu_jni.h"

QT_BEGIN_NAMESPACE
class QCheckBox;
class QComboBox;
class QLabel;
class QLineEdit;
class QProgressBar;
class QPushButton;
class QSpinBox;
QT_END_NAMESPACE

class QThread;
class XuExportWorker;

class XuExportDialog : public QDialog
{
    Q_OBJECT

public:
    // 构造：传入源视频信息与主窗口当前设置，作为默认值。
    explicit XuExportDialog(const QString& inputPath, const XuMediaInfo& info, int columns, int fps,
                            bool fillBackground, QWidget* parent = nullptr);
    // 析构：确保工作线程被正确结束与回收。
    ~XuExportDialog() override;

    // 导出成功后的最终文件路径（失败时为空）。
    QString outputPath() const { return m_outputPath; }

private
    slots :
    // 点击“开始导出”。
    
    void startExport();
    // 点击“取消”：导出中=请求取消，未开始=关闭对话框。
    void onCancelClicked();
    // 工作线程进度回调。
    void onProgress(int percent, const QString& text);
    // 工作线程结束回调。
    void onFinished(bool ok, const QString& message, const QString& path);

private:
    // 退出前回收线程（幂等）。
    void cleanupThread();

    QString m_inputPath; // 源视频真实路径
    XuMediaInfo m_info; // 源视频信息
    QString m_outputPath; // 成功后的最终路径

    QLineEdit* m_nameEdit = nullptr; // 输出文件名（不含扩展名）
    QSpinBox* m_columnsSpin = nullptr; // 列数
    QSpinBox* m_fpsSpin = nullptr; // 帧率
    QComboBox* m_qualityCombo = nullptr; // 质量三档
    QCheckBox* m_audioCheck = nullptr; // 保留音频
    QCheckBox* m_fillCheck = nullptr; // 背景填充
    QLabel* m_infoLabel = nullptr; // 源/输出信息
    QLabel* m_hintLabel = nullptr; // 提示/长视频修复说明
    QProgressBar* m_progress = nullptr; // 进度条
    QPushButton* m_startButton = nullptr; // 开始/关闭
    QPushButton* m_cancelButton = nullptr; // 取消

    QThread* m_thread = nullptr; // 导出线程
    XuExportWorker* m_worker = nullptr; // 导出工作对象
    bool m_running = false; // 是否正在导出
};

#endif // XU_EXPORT_DIALOG_H