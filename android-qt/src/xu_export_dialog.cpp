#include "xu_export_dialog.h"

#include "xu_export_worker.h"
#include "xu_renderer.h"
#include "xu_util.h"

#include <QCheckBox>
#include <QComboBox>
#include <QDir>
#include <QFormLayout>
#include <QGroupBox>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QProgressBar>
#include <QPushButton>
#include <QSpinBox>
#include <QThread>
#include <QVBoxLayout>
#include <QtMath>

XuExportDialog::XuExportDialog(const QString& inputPath, const XuMediaInfo& info, int columns,
                               int fps, bool fillBackground, QWidget* parent)
    : QDialog(parent)
      // 保存源路径，导出线程需要它。
      , m_inputPath(inputPath)
      // 保存源信息，用来算行数、显示尺寸。
      , m_info(info)
{
    // 对话框标题带上署名。
    setWindowTitle(QStringLiteral("导出字符视频 · 徐某"));
    // 最小宽度，保证参数行不挤压。
    setMinimumWidth(420);

    // 顶层竖向布局。
    auto* root = new QVBoxLayout(this);

    // ---- 参数分组 ----
    auto* box = new QGroupBox(QStringLiteral("导出参数"), this);
    // 表单布局：左标签右控件，最贴近系统默认样式。
    auto* form = new QFormLayout(box);

    // 输出目录（只读显示，避免 Android 上没有可写的任意路径）。
    const QString outDir = XuUtil::outputDirectory();
    // 只读单行文本框显示目录，用户能长按复制。
    auto* dirEdit = new QLineEdit(outDir, box);
    // 设置为只读，防止用户改成无权限路径导致失败。
    dirEdit->setReadOnly(true);
    // 目录行加入表单。
    form->addRow(QStringLiteral("输出目录"), dirEdit);

    // 输出文件名（不含扩展名），默认带时间戳便于区分多次导出。
    m_nameEdit = new QLineEdit(XuUtil::timestampName(QStringLiteral("字符视频")), box);
    // 加进表单。
    form->addRow(QStringLiteral("文件名"), m_nameEdit);

    // 列数：与原版滑块一致的 10~800。
    m_columnsSpin = new QSpinBox(box);
    // 设置范围。
    m_columnsSpin->setRange(XuAsciiRenderer::kMinColumns, XuAsciiRenderer::kMaxColumns);
    // 默认用主窗口当前值。
    m_columnsSpin->setValue(columns);
    // 后缀提示单位。
    m_columnsSpin->setSuffix(QStringLiteral(" 列"));
    // 加进表单。
    form->addRow(QStringLiteral("字符列数"), m_columnsSpin);

    // 帧率 1~60。
    m_fpsSpin = new QSpinBox(box);
    // 设置范围。
    m_fpsSpin->setRange(1, 60);
    // 默认用主窗口当前值。
    m_fpsSpin->setValue(fps);
    // 单位后缀。
    m_fpsSpin->setSuffix(QStringLiteral(" fps"));
    // 加进表单。
    form->addRow(QStringLiteral("输出帧率"), m_fpsSpin);

    // 质量三档，对应不同码率。
    m_qualityCombo = new QComboBox(box);
    // 依次加入三档。
    m_qualityCombo->addItem(QStringLiteral("流畅（小文件）"));
    m_qualityCombo->addItem(QStringLiteral("标准（推荐）"));
    m_qualityCombo->addItem(QStringLiteral("高清（大文件）"));
    // 默认标准档。
    m_qualityCombo->setCurrentIndex(1);
    // 加进表单。
    form->addRow(QStringLiteral("质量"), m_qualityCombo);

    // 是否把原视频的音频轨一起封装进 MP4。
    m_audioCheck = new QCheckBox(QStringLiteral("保留原视频音频（直接封装，不重新压缩）"), box);
    // 有音频才默认勾选。
    m_audioCheck->setChecked(info.hasAudio);
    // 源视频没有音频时禁用复选框，避免用户误以为可以加音轨。
    m_audioCheck->setEnabled(info.hasAudio);
    // 加进表单。
    form->addRow(QString(), m_audioCheck);

    // 是否填充背景色（关闭则纯黑底只显示彩色笔画）。
    m_fillCheck = new QCheckBox(QStringLiteral("背景颜色填充"), box);
    // 用主窗口当前设置。
    m_fillCheck->setChecked(fillBackground);
    // 加进表单。
    form->addRow(QString(), m_fillCheck);

    // 把参数分组加入根布局。
    root->addWidget(box);

    // ---- 源/输出信息 ----
    // 按旋转角度算出显示方向尺寸，与导出线程保持一致。
    const bool swapped = (info.rotation == 90 || info.rotation == 270);
    const int dispW = swapped ? info.height : info.width;
    const int dispH = swapped ? info.width : info.height;
    // 预估行数与输出像素尺寸。
    const int rowsPreview = XuAsciiRenderer::rowCount(dispW, dispH, columns);
    // 文本里同时给出源尺寸和预估输出尺寸，方便用户判断文件大小。
    m_infoLabel = new QLabel(
        QStringLiteral("源视频：%1×%2 · 时长 %3 · %4音频\n输出尺寸：%5×%6（%7 列 × %8 行，字符 4×8 px）")
        .arg(dispW)
        .arg(dispH)
        .arg(XuUtil::formatSeconds(info.durationMs / 1000.0))
        .arg(info.hasAudio ? QStringLiteral("含") : QStringLiteral("无"))
        .arg(columns * XuAsciiRenderer::kCellWidth)
        .arg(rowsPreview * XuAsciiRenderer::kCellHeight)
        .arg(columns)
        .arg(rowsPreview),
        this);
    // 自动换行，窄屏也能完整显示。
    m_infoLabel->setWordWrap(true);
    // 加入根布局。
    root->addWidget(m_infoLabel);

    // ---- 提示文字（长视频修复说明）----
    m_hintLabel = new QLabel(
        QStringLiteral("长视频修复：按帧数校验（<98% 判导出中断并删除半成品）；"
            "先写临时文件再改名；同名自动加 _1 不覆盖。"
            "导出过程请保持应用在前台。"),
        this);
    // 灰色小字，避免抢视线。
    m_hintLabel->setStyleSheet(QStringLiteral("color:#666;"));
    // 自动换行。
    m_hintLabel->setWordWrap(true);
    // 加入根布局。
    root->addWidget(m_hintLabel);

    // ---- 进度条 ----
    m_progress = new QProgressBar(this);
    // 0~100 百分比。
    m_progress->setRange(0, 100);
    // 初始为 0。
    m_progress->setValue(0);
    // 加入根布局。
    root->addWidget(m_progress);

    // ---- 按钮行 ----
    auto* buttons = new QHBoxLayout();
    // 弹性空白把按钮推到右边（Qt 默认风格）。
    buttons->addStretch(1);
    // 取消按钮。
    m_cancelButton = new QPushButton(QStringLiteral("取消"), this);
    // 开始按钮。
    m_startButton = new QPushButton(QStringLiteral("开始导出"), this);
    // 设成默认按钮，回车即开始。
    m_startButton->setDefault(true);
    // 依次加入。
    buttons->addWidget(m_cancelButton);
    buttons->addWidget(m_startButton);
    // 按钮行加入根布局。
    root->addLayout(buttons);

    // 取消按钮：未开始=关闭，导出中=请求取消。
    connect(m_cancelButton, &QPushButton::clicked, this, &XuExportDialog::onCancelClicked);
    // 开始按钮：启动导出。
    connect(m_startButton, &QPushButton::clicked, this, &XuExportDialog::startExport);
}

XuExportDialog::~XuExportDialog()
{
    // 析构前一定先回收线程，否则 QThread 销毁时会警告甚至崩溃。
    cleanupThread();
}

void XuExportDialog::startExport()
{
    // 正在导出时重复点击无效。
    if (m_running)
        return;
    // 文件名不能为空。
    if (m_nameEdit->text().trimmed().isEmpty())
    {
        m_nameEdit->setFocus();
        return;
    }
    // 组装导出参数。
    XuExportParams params;
    // 源文件路径。
    params.inputPath = m_inputPath;
    // 目标路径 = 输出目录 + 用户文件名 + .mp4（同名时工作线程会自动加序号）。
    params.outputPath = QDir(XuUtil::outputDirectory())
        .filePath(m_nameEdit->text().trimmed() + QStringLiteral(".mp4"));
    // 列数、帧率、质量。
    params.columns = m_columnsSpin->value();
    params.fps = m_fpsSpin->value();
    params.quality = m_qualityCombo->currentIndex();
    // 背景填充与音频。
    params.fillBackground = m_fillCheck->isChecked();
    params.keepAudio = m_audioCheck->isChecked();
    // 目标是否可写做一次快速检查（目录由 workder 兜底创建）。
    if (m_inputPath.isEmpty())
        return;

    // 进入导出状态：锁定所有参数控件。
    m_running = true;
    m_columnsSpin->setEnabled(false);
    m_fpsSpin->setEnabled(false);
    m_qualityCombo->setEnabled(false);
    m_audioCheck->setEnabled(false);
    m_fillCheck->setEnabled(false);
    m_nameEdit->setEnabled(false);
    // 按钮文案切换：开始→关闭（导出中不可关闭），取消→取消导出。
    m_startButton->setEnabled(false);
    m_cancelButton->setText(QStringLiteral("取消导出"));
    // 进度条归零。
    m_progress->setValue(0);
    // 提示换成进度文案。
    m_hintLabel->setText(QStringLiteral("正在准备导出…"));

    // 创建线程与工作对象（工作对象必须 moveToThread 才能在其线程跑 run）。
    m_thread = new QThread(this);
    // 工作对象没有父对象，才能 moveToThread。
    m_worker = new XuExportWorker(params);
    // 移到工作线程。
    m_worker->moveToThread(m_thread);
    // 线程启动时执行 run()。
    connect(m_thread, &QThread::started, m_worker, &XuExportWorker::run);
    // 进度回调（跨线程自动排队到界面线程）。
    connect(m_worker, &XuExportWorker::progress, this, &XuExportDialog::onProgress);
    // 结束回调。
    connect(m_worker, &XuExportWorker::finished, this, &XuExportDialog::onFinished);
    // 工作对象随线程结束统一释放（Qt 官方的 QThread + worker 标准写法）。
    connect(m_thread, &QThread::finished, m_worker, &QObject::deleteLater);
    // 线程结束前把 worker 指针清空，避免悬空。
    connect(m_thread, &QThread::finished, this, [this]() { m_worker = nullptr; });
    // 启动线程。
    m_thread->start();
}

void XuExportDialog::onCancelClicked()
{
    // 导出中：请求取消（工作线程会在下一帧检查标志并清理半成品）。
    if (m_running && m_worker)
    {
        m_worker->requestCancel();
        // 提示用户正在取消，避免重复点击。
        m_hintLabel->setText(QStringLiteral("正在取消，请稍候…"));
        m_cancelButton->setEnabled(false);
        return;
    }
    // 未开始：直接关闭对话框。
    reject();
}

void XuExportDialog::onProgress(int percent, const QString& text)
{
    // 更新进度条。
    m_progress->setValue(qBound(0, percent, 100));
    // 更新状态文字。
    m_hintLabel->setText(text);
}

void XuExportDialog::onFinished(bool ok, const QString& message, const QString& path)
{
    // 结束导出状态。
    m_running = false;
    // 记录成果路径（失败时为空）。
    m_outputPath = ok ? path : QString();
    // 进度条：成功拉满，失败保持当前进度以便用户判断中断位置。
    if (ok)
        m_progress->setValue(100);
    // 状态文字显示结果（含“导出中断/已取消”等区分）。
    m_hintLabel->setText(message);
    // 按钮恢复：开始按钮变成“关闭”，取消按钮隐藏。
    m_startButton->setEnabled(true);
    m_startButton->setText(QStringLiteral("关闭"));
    m_cancelButton->setVisible(false);
    // 断开开始按钮与 startExport 的连接，改为关闭对话框（用一次性连接避免重复绑定）。
    disconnect(m_startButton, &QPushButton::clicked, this, &XuExportDialog::startExport);
    connect(m_startButton, &QPushButton::clicked, this, &QDialog::accept);
    // 回收线程。
    cleanupThread();
}

void XuExportDialog::cleanupThread()
{
    // 没有线程对象时无需处理（幂等）。
    if (!m_thread)
        return;
    // 如果线程还在跑，先请求取消再等待它退出。
    if (m_thread->isRunning())
    {
        if (m_worker)
            m_worker->requestCancel();
        // 退出事件循环并等待（最长 10 秒，避免永远卡住界面）。
        m_thread->quit();
        m_thread->wait(10000);
    }
    // deleteLater 由事件循环处理，这里直接 delete 是不安全的，所以用 deleteLater。
    m_thread->deleteLater();
    // 清空指针。
    m_thread = nullptr;
    m_worker = nullptr;
}