#ifndef XUEXPORTDIALOG_H
#define XUEXPORTDIALOG_H

// ============================================================================
// 导出参数对话框：编码、封装、帧率、列数、质量、GPU 加速、音频、背景填充。
// 布局与原版 ExportDialog 一致，只是全部用代码构建，避免 .ui 与代码不同步。
// ============================================================================

#include <QDialog>

#include "xuexport.h"
#include "xumedia.h"

class QCheckBox;
class QComboBox;
class QLabel;
class QLineEdit;
class QPushButton;
class QSpinBox;

class XuExportDialog : public QDialog
{
    Q_OBJECT

public:
    // 构造：inputPath 源视频、info 媒体信息、默认列数/帧率/背景填充。
    XuExportDialog(const QString& inputPath, const XuMediaInfo& info,
                   int defaultColumns, int defaultFps, bool fillBackground,
                   QWidget* parent = nullptr);

    // 读取用户确认后的配置。
    XuExportConfig config() const;

protected:
    // 点击“开始导出”时做完整校验；通过后才真正 accept。
    void accept() override;

private
    slots  :
    // 浏览输出文件。


    
    void browseOutput();
    // 封装格式改变时同步扩展名并刷新信息。
    void containerChanged();
    // 列数/帧率改变时刷新输出尺寸与预计帧数。
    void updateInfo();

private:
    // 规范化输出路径（强制与封装格式一致的扩展名）。
    QString normalizedOutput() const;
    // 刷新 ffmpeg 状态标签与“开始导出”按钮可用性。
    void refreshFfmpegStatus();

    QString m_inputPath; // 源视频路径
    XuMediaInfo m_info; // 媒体信息

    QLineEdit* m_outputEdit = nullptr; // 输出路径
    QComboBox* m_codecCombo = nullptr; // H.264 / HEVC
    QComboBox* m_containerCombo = nullptr; // MP4 / MKV
    QSpinBox* m_fpsSpin = nullptr; // 帧率
    QSpinBox* m_columnsSpin = nullptr; // 列数
    QComboBox* m_qualityCombo = nullptr; // 质量
    QComboBox* m_encoderCombo = nullptr; // GPU 加速偏好
    QCheckBox* m_audioCheck = nullptr; // 保留音频
    QCheckBox* m_backgroundCheck = nullptr; // 背景填充
    QLabel* m_infoLabel = nullptr; // 源/输出信息
    QLabel* m_ffmpegLabel = nullptr; // ffmpeg 状态
    QPushButton* m_okButton = nullptr; // 开始导出
};

#endif // XUEXPORTDIALOG_H