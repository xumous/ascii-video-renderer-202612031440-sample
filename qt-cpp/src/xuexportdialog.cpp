#include "xuexportdialog.h"

#include "xumedia.h"

#include <QCheckBox>
#include <QComboBox>
#include <QDir>
#include <QFileDialog>
#include <QFileInfo>
#include <QFormLayout>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QMessageBox>
#include <QPushButton>
#include <QSpinBox>
#include <QVBoxLayout>

#include <algorithm>
#include <cmath>

XuExportDialog::XuExportDialog(const QString& inputPath, const XuMediaInfo& info,
                               int defaultColumns, int defaultFps, bool fillBackground,
                               QWidget* parent)
    : QDialog(parent)
      , m_inputPath(inputPath)
      , m_info(info)
{
    setWindowTitle(tr("导出字符视频")); // 对话框标题
    setMinimumWidth(620); // 保证表单不被挤压

    // 主布局：表单 + 信息 + ffmpeg 状态 + 按钮。
    QVBoxLayout* mainLayout = new QVBoxLayout(this);
    QFormLayout* form = new QFormLayout();
    form->setLabelAlignment(Qt::AlignRight | Qt::AlignVCenter); // 标签右对齐

    // ---- 输出路径 ----
    const QFileInfo inInfo(inputPath);
    m_outputEdit = new QLineEdit(this);
    // 默认输出：源目录 + 文件名_ascii.mp4；真正保存时还会自动避开同名。
    m_outputEdit->setText(inInfo.absolutePath() + QLatin1Char('/')
        + inInfo.completeBaseName() + QStringLiteral("_ascii.mp4"));
    QPushButton* browse = new QPushButton(tr("浏览..."), this);
    QHBoxLayout* outRow = new QHBoxLayout();
    outRow->setContentsMargins(0, 0, 0, 0);
    outRow->addWidget(m_outputEdit, 1); // 输入框占满
    outRow->addWidget(browse); // 浏览按钮
    form->addRow(tr("输出文件："), outRow);

    // ---- 编码格式 ----
    m_codecCombo = new QComboBox(this);
    m_codecCombo->addItem(tr("H.264（兼容性最好）"), false); // data=false 表示 H.264
    m_codecCombo->addItem(tr("HEVC / H.265（体积更小）"), true);
    form->addRow(tr("视频编码："), m_codecCombo);

    // ---- 封装格式 ----
    m_containerCombo = new QComboBox(this);
    m_containerCombo->addItem(QStringLiteral("MP4"), false);
    m_containerCombo->addItem(QStringLiteral("MKV"), true);
    form->addRow(tr("封装格式："), m_containerCombo);

    // ---- 帧率 ----
    m_fpsSpin = new QSpinBox(this);
    m_fpsSpin->setRange(1, 120); // 与原版一致
    m_fpsSpin->setValue(std::clamp(defaultFps, 1, 120));
    m_fpsSpin->setSuffix(tr(" fps"));
    form->addRow(tr("输出帧率："), m_fpsSpin);

    // ---- 列数 ----
    m_columnsSpin = new QSpinBox(this);
    m_columnsSpin->setRange(10, 800);
    m_columnsSpin->setValue(std::clamp(defaultColumns, 10, 800));
    m_columnsSpin->setToolTip(tr("字符列数，字符格固定 4×8 像素，画面比例不变"));
    form->addRow(tr("字符列数："), m_columnsSpin);

    // ---- 质量 ----
    m_qualityCombo = new QComboBox(this);
    m_qualityCombo->addItem(tr("高质量"), 0);
    m_qualityCombo->addItem(tr("标准"), 1);
    m_qualityCombo->addItem(tr("小体积"), 2);
    m_qualityCombo->setCurrentIndex(1); // 默认标准
    form->addRow(tr("视频质量："), m_qualityCombo);

    // ---- GPU 加速 ----
    m_encoderCombo = new QComboBox(this);
    m_encoderCombo->addItem(tr("自动（GPU 优先，失败回退 CPU）"), QStringLiteral("auto"));
    m_encoderCombo->addItem(tr("仅 CPU（libx264 / libx265）"), QStringLiteral("cpu"));
    m_encoderCombo->addItem(tr("NVIDIA NVENC（失败回退 CPU）"), QStringLiteral("nvenc"));
    m_encoderCombo->addItem(tr("Intel Quick Sync（失败回退 CPU）"), QStringLiteral("qsv"));
    m_encoderCombo->addItem(tr("AMD AMF（失败回退 CPU）"), QStringLiteral("amf"));
    form->addRow(tr("GPU 加速："), m_encoderCombo);

    // ---- 音频 ----
    m_audioCheck = new QCheckBox(tr("保留原视频声音（原视频无音频时自动忽略）"), this);
    m_audioCheck->setChecked(m_info.hasAudio); // 有音轨才默认勾选
    m_audioCheck->setEnabled(m_info.hasAudio); // 无音轨时禁用
    form->addRow(QString(), m_audioCheck);

    // ---- 背景填充 ----
    m_backgroundCheck = new QCheckBox(tr("背景颜色填充"), this);
    m_backgroundCheck->setChecked(fillBackground);
    form->addRow(QString(), m_backgroundCheck);

    mainLayout->addLayout(form);

    // ---- 源/输出信息 ----
    m_infoLabel = new QLabel(this);
    m_infoLabel->setWordWrap(true);
    m_infoLabel->setTextInteractionFlags(Qt::TextSelectableByMouse);
    mainLayout->addWidget(m_infoLabel);

    // ---- ffmpeg 状态 ----
    m_ffmpegLabel = new QLabel(this);
    m_ffmpegLabel->setWordWrap(true);
    m_ffmpegLabel->setTextInteractionFlags(Qt::TextSelectableByMouse);
    mainLayout->addWidget(m_ffmpegLabel);

    // ---- 按钮 ----
    QHBoxLayout* buttonRow = new QHBoxLayout();
    buttonRow->addStretch(1); // 把按钮推到右边
    m_okButton = new QPushButton(tr("开始导出"), this);
    QPushButton* cancel = new QPushButton(tr("取消"), this);
    buttonRow->addWidget(m_okButton);
    buttonRow->addWidget(cancel);
    mainLayout->addLayout(buttonRow);

    // ---- 信号连接 ----
    connect(browse, &QPushButton::clicked, this, &XuExportDialog::browseOutput);
    connect(m_containerCombo, qOverload<int>(&QComboBox::currentIndexChanged),
            this, &XuExportDialog::containerChanged);
    connect(m_columnsSpin, qOverload<int>(&QSpinBox::valueChanged),
            this, &XuExportDialog::updateInfo);
    connect(m_fpsSpin, qOverload<int>(&QSpinBox::valueChanged),
            this, &XuExportDialog::updateInfo);
    connect(m_okButton, &QPushButton::clicked, this, &XuExportDialog::accept);
    connect(cancel, &QPushButton::clicked, this, &XuExportDialog::reject);

    refreshFfmpegStatus(); // 刷新 ffmpeg 状态
    updateInfo(); // 首次信息
}

QString XuExportDialog::normalizedOutput() const
{
    QString path = m_outputEdit->text().trimmed();
    if (path.size() >= 2
        && ((path.startsWith(QLatin1Char('"')) && path.endsWith(QLatin1Char('"')))
            || (path.startsWith(QLatin1Char('\'')) && path.endsWith(QLatin1Char('\'')))))
    {
        path = path.mid(1, path.size() - 2).trimmed(); // 去掉用户粘贴的引号
    }
    if (path.isEmpty())
        return QString();
    const bool mkv = m_containerCombo->currentData().toBool();
    const QString ext = mkv ? QStringLiteral("mkv") : QStringLiteral("mp4");
    const QFileInfo fi(path);
    // 扩展名与封装格式不一致时强制替换，避免“mp4 内容 .mkv 后缀”。
    if (fi.suffix().compare(ext, Qt::CaseInsensitive) == 0)
        return fi.absoluteFilePath();
    return QDir(fi.absolutePath()).filePath(fi.completeBaseName() + QLatin1Char('.') + ext);
}

void XuExportDialog::browseOutput()
{
    const bool mkv = m_containerCombo->currentData().toBool();
    // 保存对话框：扩展名跟随封装格式。
    const QString path = QFileDialog::getSaveFileName(
        this, tr("导出字符视频"), normalizedOutput(),
        mkv ? tr("Matroska 视频 (*.mkv)") : tr("MP4 视频 (*.mp4)"));
    if (path.isEmpty())
        return;
    m_outputEdit->setText(normalizedOutput().isEmpty() ? path : path);
    m_outputEdit->setText(normalizedOutput());
}

void XuExportDialog::containerChanged()
{
    // 切换封装时同步扩展名，并刷新信息。
    m_outputEdit->setText(normalizedOutput());
    updateInfo();
}

void XuExportDialog::updateInfo()
{
    if (!m_infoLabel)
        return;
    const int columns = m_columnsSpin->value();
    const int fps = m_fpsSpin->value();
    // 计算输出尺寸与预计帧数，帮助用户导出前确认。
    int rowCount = 0;
    if (m_info.width > 0 && m_info.height > 0)
    {
        rowCount = std::max(1, int(std::lround(columns * double(m_info.height) * 4.0
                                / (double(m_info.width) * 8.0))));
    }
    QString text = tr("源视频 %1×%2 · %3 秒%4\n输出 %5 列 × %6 行 · %7×%8 px · %9 fps")
                   .arg(m_info.width).arg(m_info.height)
                   .arg(m_info.duration, 0, 'f', 1)
                   .arg(m_info.hasAudio ? tr(" · 含音频") : tr(" · 无音频"))
                   .arg(columns).arg(rowCount)
                   .arg(columns * 4).arg(rowCount * 8).arg(fps);
    if (m_info.duration > 0)
        text += tr(" · 约 %1 帧").arg(std::max<qint64>(1, qint64(std::llround(m_info.duration * fps))));
    m_infoLabel->setText(text);
}

void XuExportDialog::refreshFfmpegStatus()
{
    const QString ffmpeg = XuMedia::findFfmpeg();
    if (!ffmpeg.isEmpty())
    {
        m_ffmpegLabel->setText(tr("FFmpeg：%1").arg(QDir::toNativeSeparators(ffmpeg)));
        m_ffmpegLabel->setStyleSheet(QStringLiteral("color:#555;")); // 常规颜色
    }
    else
    {
        m_ffmpegLabel->setText(
            tr("未找到 ffmpeg：程序会优先使用与程序同目录的 ffmpeg 文件夹。"
                "请把 ffmpeg.exe 放进去后重新打开本窗口。"));
        m_ffmpegLabel->setStyleSheet(QStringLiteral("color:#c62828;")); // 红色警示
    }
    if (m_okButton)
        m_okButton->setEnabled(!ffmpeg.isEmpty()); // 没有 ffmpeg 不允许导出
}

void XuExportDialog::accept()
{
    const QString path = normalizedOutput();
    if (path.isEmpty())
    {
        QMessageBox::warning(this, tr("导出字符视频"), tr("请先选择输出文件。"));
        return;
    }
    const QFileInfo fi(path);
    if (!QDir(fi.absolutePath()).exists())
    {
        QMessageBox::warning(this, tr("导出字符视频"),
                             tr("输出目录不存在：%1").arg(fi.absolutePath()));
        return;
    }
#ifdef Q_OS_WIN
    const bool same = path.compare(QFileInfo(m_inputPath).absoluteFilePath(),
                                   Qt::CaseInsensitive) == 0;
#else
    const bool same = path == QFileInfo(m_inputPath).absoluteFilePath();
#endif
    if (same)
    {
        QMessageBox::warning(this, tr("导出字符视频"),
                             tr("输出文件不能与原视频相同，请换一个文件名。"));
        return;
    }
    if (XuMedia::findFfmpeg().isEmpty())
    {
        QMessageBox::warning(this, tr("导出字符视频"), tr("未找到 ffmpeg，无法导出视频。"));
        return;
    }
    m_outputEdit->setText(path); // 回写规范化路径
    QDialog::accept(); // 关闭并返回 Accepted
}

XuExportConfig XuExportDialog::config() const
{
    // 把界面控件翻译成导出配置。
    XuExportConfig cfg;
    cfg.inputPath = QFileInfo(m_inputPath).absoluteFilePath();
    cfg.outputPath = normalizedOutput();
    cfg.columns = m_columnsSpin->value();
    cfg.fps = m_fpsSpin->value();
    cfg.quality = m_qualityCombo->currentData().toInt();
    cfg.hevc = m_codecCombo->currentData().toBool();
    cfg.matroska = m_containerCombo->currentData().toBool();
    cfg.includeAudio = m_audioCheck->isEnabled() && m_audioCheck->isChecked();
    cfg.fillBackground = m_backgroundCheck->isChecked();
    cfg.encoderPreference = m_encoderCombo->currentData().toString();
    return cfg;
}