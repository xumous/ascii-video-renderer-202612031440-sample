#include "xumainwindow.h"

#include "xuascii.h"
#include "xuasciiview.h"
#include "xuexport.h"
#include "xuexportdialog.h"
#include "xumedia.h"

#include <QAction>
#include <QApplication>
#include <QCheckBox>
#include <QCloseEvent>
#include <QDir>
#include <QDockWidget>
#include <QDragEnterEvent>
#include <QDropEvent>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QFormLayout>
#include <QHBoxLayout>
#include <QLabel>
#include <QMenuBar>
#include <QMessageBox>
#include <QMimeData>
#include <QProgressDialog>
#include <QPushButton>
#include <QSlider>
#include <QSpinBox>
#include <QStatusBar>
#include <QThread>
#include <QTimer>
#include <QToolBar>
#include <QUrl>
#include <QVBoxLayout>

#include <algorithm>

namespace
{
    // 判断是否图片扩展名（拖拽时走静态预览）。
    bool isImageFile(const QString& path)
    {
        const QString suffix = QFileInfo(path).suffix().toLower();
        return suffix == QStringLiteral("bmp") || suffix == QStringLiteral("png")
            || suffix == QStringLiteral("jpg") || suffix == QStringLiteral("jpeg")
            || suffix == QStringLiteral("gif") || suffix == QStringLiteral("webp");
    }
} // namespace

XuMainWindow::XuMainWindow(QWidget* parent)
    : QMainWindow(parent)
{
    setWindowTitle(tr("%1 - 徐某").arg(XuAscii::styleName())); // 标题署名徐某
    setAcceptDrops(true); // 允许拖拽文件
    resize(1500, 900); // 默认窗口尺寸
    buildUi(); // 构建界面

    m_playback = new XuPlayback(this); // 播放引擎
    connect(m_playback, &XuPlayback::frameReady, this, &XuMainWindow::onFrameReady);
    connect(m_playback, &XuPlayback::playingChanged, this, &XuMainWindow::onPlayingChanged);

    // 渲染节流定时器：按用户选择的帧率取最新一帧渲染。
    m_renderTimer = new QTimer(this);
    m_renderTimer->setInterval(std::max(1, 1000 / std::max(1, m_fpsSpin->value())));
    connect(m_renderTimer, &QTimer::timeout, this, &XuMainWindow::renderTick);
    m_renderTimer->start();

    // 列数滑块防抖：最多每 45ms 重绘一次，避免拖到 800 列时事件堆积。
    m_sliderTimer = new QTimer(this);
    m_sliderTimer->setSingleShot(true);
    m_sliderTimer->setInterval(45);
    connect(m_sliderTimer, &QTimer::timeout, this, [this]() { renderCurrent(); });

    statusBar()->showMessage(tr("把视频直接拖入窗口即可播放；默认 300 列、24 fps；"
                                 "列数只能拖动滑块调整（10-800）"), 6000);
}

XuMainWindow::~XuMainWindow()
{
    // 取消导出并等待线程退出，避免关闭窗口后后台还在写文件。
    if (m_exportWorker)
        m_exportWorker->cancel();
    if (m_exportThread)
    {
        m_exportThread->quit();
        m_exportThread->wait(5000);
    }
}

void XuMainWindow::buildUi()
{
    // ---- 中央字符画布 ----
    m_view = new XuAsciiView(this);
    setCentralWidget(m_view);

    // ---- 动作 ----
    QAction* openAct = new QAction(tr("打开视频(&O)..."), this);
    openAct->setShortcut(QKeySequence(QStringLiteral("Ctrl+O")));
    connect(openAct, &QAction::triggered, this, &XuMainWindow::actionOpen);

    QAction* saveAct = new QAction(tr("保存当前字符画(&S)..."), this);
    saveAct->setShortcut(QKeySequence(QStringLiteral("Ctrl+S")));
    connect(saveAct, &QAction::triggered, this, &XuMainWindow::actionSaveImage);

    QAction* exportVideoAct = new QAction(tr("导出字符视频(&E)..."), this);
    exportVideoAct->setShortcut(QKeySequence(QStringLiteral("Ctrl+E")));
    connect(exportVideoAct, &QAction::triggered, this, &XuMainWindow::actionExportVideo);

    QAction* exportTextAct = new QAction(tr("导出当前为 TXT(&X)..."), this);
    exportTextAct->setShortcut(QKeySequence(QStringLiteral("Ctrl+T")));
    connect(exportTextAct, &QAction::triggered, this, &XuMainWindow::actionExportText);

    QAction* playAct = new QAction(tr("播放 / 暂停(&P)"), this);
    playAct->setShortcut(QKeySequence(Qt::Key_Space));
    connect(playAct, &QAction::triggered, this, &XuMainWindow::actionPlayPause);

    QAction* stopAct = new QAction(tr("停止(&T)"), this);
    connect(stopAct, &QAction::triggered, this, &XuMainWindow::actionStop);

    QAction* quitAct = new QAction(tr("退出(&Q)"), this);
    quitAct->setShortcut(QKeySequence(QStringLiteral("Ctrl+Q")));
    connect(quitAct, &QAction::triggered, this, &QWidget::close);

    m_dockAction = new QAction(tr("播放控制与导出(&D)"), this);
    m_dockAction->setCheckable(true);
    m_dockAction->setChecked(true);
    connect(m_dockAction, &QAction::toggled, this, &XuMainWindow::actionToggleDock);

    QAction* aboutAct = new QAction(tr("关于(&A)"), this);
    connect(aboutAct, &QAction::triggered, this, &XuMainWindow::actionAbout);

    // ---- 菜单栏 ----
    QMenu* fileMenu = menuBar()->addMenu(tr("文件(&F)"));
    fileMenu->addAction(openAct);
    fileMenu->addAction(saveAct);
    fileMenu->addAction(exportVideoAct);
    fileMenu->addAction(exportTextAct);
    fileMenu->addSeparator();
    fileMenu->addAction(quitAct);
    QMenu* playMenu = menuBar()->addMenu(tr("播放(&P)"));
    playMenu->addAction(playAct);
    playMenu->addAction(stopAct);
    QMenu* viewMenu = menuBar()->addMenu(tr("视图(&V)"));
    viewMenu->addAction(m_dockAction);
    QMenu* helpMenu = menuBar()->addMenu(tr("帮助(&H)"));
    helpMenu->addAction(aboutAct);

    // ---- 工具栏（纯文字按钮，保持系统默认样式）----
    QToolBar* toolbar = addToolBar(tr("主工具栏"));
    toolbar->setObjectName(QStringLiteral("mainToolBar"));
    toolbar->setMovable(false);
    toolbar->addAction(openAct);
    toolbar->addAction(saveAct);
    toolbar->addAction(exportVideoAct);
    toolbar->addAction(exportTextAct);
    toolbar->addSeparator();
    toolbar->addAction(playAct);
    toolbar->addAction(stopAct);

    // ---- 右侧控制面板 ----
    m_dock = new QDockWidget(tr("播放控制与导出"), this);
    m_dock->setObjectName(QStringLiteral("dockWidget"));
    m_dock->setMinimumWidth(260);
    m_dock->setFeatures(QDockWidget::DockWidgetMovable | QDockWidget::DockWidgetFloatable);
    QWidget* panel = new QWidget(m_dock);
    QVBoxLayout* layout = new QVBoxLayout(panel);
    layout->setContentsMargins(10, 8, 10, 8);
    layout->setSpacing(4);

    // 按钮区。
    auto addButton = [&](const QString& text, auto slot)
    {
        QPushButton* button = new QPushButton(text, panel);
        connect(button, &QPushButton::clicked, this, slot);
        layout->addWidget(button);
    };
    addButton(tr("打开视频"), &XuMainWindow::actionOpen);
    addButton(tr("播放 / 暂停"), &XuMainWindow::actionPlayPause);
    addButton(tr("停止"), &XuMainWindow::actionStop);
    addButton(tr("保存当前字符画 PNG"), &XuMainWindow::actionSaveImage);
    addButton(tr("导出字符视频..."), &XuMainWindow::actionExportVideo);
    addButton(tr("导出当前为 TXT"), &XuMainWindow::actionExportText);
    layout->addSpacing(6);

    // 列数滑块。
    layout->addWidget(new QLabel(tr("字符列数（10-800，默认 300）："), panel));
    QHBoxLayout* colRow = new QHBoxLayout();
    m_columnsSlider = new QSlider(Qt::Horizontal, panel);
    m_columnsSlider->setRange(10, 800);
    m_columnsSlider->setValue(300);
    m_columnsSlider->setTickPosition(QSlider::TicksBelow);
    m_columnsSlider->setTickInterval(50);
    m_columnsSlider->setToolTip(tr("拖动滑块改变字符列数；字符格固定 4×8 像素，"
        "行列比例始终与原视频一致"));
    m_columnsLabel = new QLabel(QStringLiteral("300"), panel);
    m_columnsLabel->setMinimumWidth(34);
    m_columnsLabel->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
    colRow->addWidget(m_columnsSlider, 1);
    colRow->addWidget(m_columnsLabel);
    layout->addLayout(colRow);
    connect(m_columnsSlider, &QSlider::valueChanged, this, &XuMainWindow::columnsChanged);

    // 帧率。
    layout->addWidget(new QLabel(tr("播放帧率（默认 24）："), panel));
    m_fpsSpin = new QSpinBox(panel);
    m_fpsSpin->setRange(1, 60);
    m_fpsSpin->setValue(24);
    m_fpsSpin->setSuffix(tr(" fps"));
    layout->addWidget(m_fpsSpin);
    connect(m_fpsSpin, qOverload<int>(&QSpinBox::valueChanged), this, &XuMainWindow::fpsChanged);

    // 音量。
    layout->addWidget(new QLabel(tr("音量（默认 50）："), panel));
    m_volumeSlider = new QSlider(Qt::Horizontal, panel);
    m_volumeSlider->setRange(0, 100);
    m_volumeSlider->setValue(50);
    layout->addWidget(m_volumeSlider);
    connect(m_volumeSlider, &QSlider::valueChanged, this, &XuMainWindow::volumeChanged);

    // 背景填充。
    m_backgroundCheck = new QCheckBox(tr("背景颜色填充"), panel);
    m_backgroundCheck->setChecked(true);
    m_backgroundCheck->setToolTip(tr("勾选时每个字符格用同色暗光补齐底色；"
        "取消勾选只显示彩色字符笔画，背景纯黑"));
    layout->addWidget(m_backgroundCheck);
    connect(m_backgroundCheck, &QCheckBox::toggled, this, &XuMainWindow::backgroundToggled);

    // 版本说明与提示。
    m_infoLabel = new QLabel(XuAscii::styleDetail(), panel);
    m_infoLabel->setWordWrap(true);
    m_infoLabel->setTextInteractionFlags(Qt::TextSelectableByMouse);
    layout->addWidget(m_infoLabel);
    QLabel* tip = new QLabel(tr("提示：视频可直接拖入窗口播放；Ctrl+O 打开，空格播放 / 暂停，"
                                 "Ctrl+S 保存 PNG，Ctrl+E 导出字符视频，Ctrl+T 导出 TXT。"
                                 "拖动列数滑块实时重绘，画面自动等比填满窗口。"), panel);
    tip->setWordWrap(true);
    tip->setStyleSheet(QStringLiteral("color:#666;"));
    layout->addWidget(tip);
    layout->addStretch(1);

    m_dock->setWidget(panel);
    addDockWidget(Qt::RightDockWidgetArea, m_dock);

    // ---- 状态栏 ----
    m_sizeLabel = new QLabel(this);
    statusBar()->addPermanentWidget(m_sizeLabel);
    statusBar()->addPermanentWidget(new QLabel(QStringLiteral("徐某"), this));
}

void XuMainWindow::actionOpen()
{
    // 文件对话框只列常见视频格式，和原版一致。
    const QString path = QFileDialog::getOpenFileName(
        this, tr("打开视频"), QString(),
        tr("视频文件 (*.mp4 *.avi *.mkv *.mov *.wmv *.flv *.webm *.m4v);;所有文件 (*)"));
    if (!path.isEmpty())
        openVideo(path);
}

void XuMainWindow::openVideoFile(const QString& path)
{
    openVideo(path);
}

void XuMainWindow::openVideo(const QString& path)
{
    if (!QFileInfo::exists(path))
    {
        statusBar()->showMessage(tr("文件不存在：%1").arg(path), 4000);
        return;
    }
    m_playback->stop(); // 停掉旧视频
    m_currentPath = QFileInfo(path).absoluteFilePath();
    m_currentIsVideo = true;
    m_pausePosition = 0.0;
    m_sourceFrame = QImage();
    m_lastImage = QImage();
    m_pendingGrid = QImage();
    m_hasPending = false;
    m_view->setImage(QImage());
    m_sizeLabel->clear();

    // 打开并读取媒体信息。
    if (!m_playback->open(m_currentPath, m_columnsSlider->value(),
                          m_fpsSpin->value(), m_volumeSlider->value()))
    {
        QMessageBox::warning(this, tr("打开视频"),
                             tr("无法播放该视频：%1").arg(m_playback->info().error));
        return;
    }
    if (!m_playback->start(0.0)) // 开始解码
    {
        QMessageBox::warning(this, tr("打开视频"), tr("无法启动 ffmpeg 解码器。"));
        return;
    }
    setWindowTitle(tr("%1 | %2 - 徐某")
        .arg(QFileInfo(path).fileName(), XuAscii::styleName()));
    statusBar()->showMessage(tr("正在播放：%1 · 内置 ffmpeg 解码 · %2 fps")
                             .arg(QFileInfo(path).fileName())
                             .arg(m_fpsSpin->value()));
}

void XuMainWindow::loadStillImage(const QString& path)
{
    QImage image(path);
    if (image.isNull())
    {
        statusBar()->showMessage(tr("无法读取图片：%1").arg(path), 4000);
        return;
    }
    m_playback->stop();
    m_currentPath = QFileInfo(path).absoluteFilePath();
    m_currentIsVideo = false;
    m_sourceFrame = image;
    m_hasPending = false;
    m_pendingGrid = QImage();
    m_pausePosition = 0.0;
    renderCurrent();
    setWindowTitle(tr("%1 | %2 - 徐某")
        .arg(QFileInfo(path).fileName(), XuAscii::styleName()));
    statusBar()->showMessage(tr("静态图片预览：%1").arg(QFileInfo(path).fileName()));
}

void XuMainWindow::setCharacterLayout(int columns)
{
    m_columnsSlider->setValue(std::clamp(columns, 10, 800));
    m_columnsLabel->setText(QString::number(m_columnsSlider->value()));
    renderCurrent();
}

void XuMainWindow::dragEnterEvent(QDragEnterEvent* event)
{
    if (!event->mimeData()->hasUrls())
    {
        event->ignore();
        return;
    }
    for (const QUrl& url : event->mimeData()->urls())
    {
        if (url.isLocalFile() && QFileInfo::exists(url.toLocalFile()))
        {
            event->acceptProposedAction();
            return;
        }
    }
    event->ignore();
}

void XuMainWindow::dropEvent(QDropEvent* event)
{
    if (!event->mimeData()->hasUrls())
    {
        event->ignore();
        return;
    }
    for (const QUrl& url : event->mimeData()->urls())
    {
        if (!url.isLocalFile())
            continue;
        const QString path = url.toLocalFile();
        if (!QFileInfo::exists(path))
            continue;
        if (isImageFile(path))
            loadStillImage(path);
        else
            openVideo(path);
        event->acceptProposedAction();
        return;
    }
}

void XuMainWindow::closeEvent(QCloseEvent* event)
{
    if (m_exportWorker)
        m_exportWorker->cancel();
    if (m_exportThread)
    {
        m_exportThread->quit();
        m_exportThread->wait(15000);
    }
    m_playback->stop();
    QMainWindow::closeEvent(event);
}

void XuMainWindow::actionPlayPause()
{
    if (!m_currentIsVideo || m_currentPath.isEmpty())
    {
        actionOpen();
        return;
    }
    if (m_playback->playing())
    {
        m_pausePosition = m_playback->pause(); // 暂停并记录位置
        statusBar()->showMessage(tr("已暂停：%1").arg(QFileInfo(m_currentPath).fileName()), 3000);
    }
    else
    {
        if (!m_playback->start(m_pausePosition))
            statusBar()->showMessage(tr("无法继续播放"), 3000);
        else
            statusBar()->showMessage(tr("正在播放：%1").arg(QFileInfo(m_currentPath).fileName()));
    }
}

void XuMainWindow::actionStop()
{
    m_playback->stop();
    m_pausePosition = 0.0;
    m_sourceFrame = QImage();
    m_lastImage = QImage();
    m_pendingGrid = QImage();
    m_hasPending = false;
    m_view->setImage(QImage());
    m_sizeLabel->clear();
    statusBar()->showMessage(tr("已停止播放"), 3000);
}

void XuMainWindow::actionSaveImage()
{
    if (m_lastImage.isNull())
    {
        QMessageBox::information(this, tr("保存字符画"), tr("当前还没有可保存的字符画。"));
        return;
    }
    QString base = QFileInfo(m_currentPath).completeBaseName();
    if (base.isEmpty())
        base = QStringLiteral("ascii");
    const QString path = QFileDialog::getSaveFileName(
        this, tr("保存字符画"), base + QStringLiteral(".png"),
        tr("PNG 图片 (*.png);;JPEG 图片 (*.jpg *.jpeg)"));
    if (path.isEmpty())
        return;
    if (!m_lastImage.save(path))
        QMessageBox::warning(this, tr("保存字符画"), tr("保存失败：%1").arg(path));
    else
        statusBar()->showMessage(tr("已保存：%1").arg(QFileInfo(path).fileName()), 4000);
}

void XuMainWindow::actionExportText()
{
    if (m_sourceFrame.isNull())
    {
        QMessageBox::information(this, tr("导出 TXT"), tr("当前还没有可导出的字符画。"));
        return;
    }
    QString base = QFileInfo(m_currentPath).completeBaseName();
    if (base.isEmpty())
        base = QStringLiteral("ascii");
    QString path = QFileDialog::getSaveFileName(
        this, tr("导出当前字符画为 TXT"), base + QStringLiteral(".txt"),
        tr("文本文件 (*.txt)"));
    if (path.isEmpty())
        return;
    if (QFileInfo(path).suffix().isEmpty())
        path += QStringLiteral(".txt");

    // 视频帧是“列×行”网格，必须用 textArtGrid；图片用 textArt。
    const QString text = m_currentIsVideo
                             ? XuAscii::textArtGrid(m_sourceFrame, m_columnsSlider->value(), m_sourceFrame.height())
                             : XuAscii::textArt(m_sourceFrame, m_columnsSlider->value());
    if (text.isEmpty())
    {
        QMessageBox::warning(this, tr("导出 TXT"), tr("生成字符文本失败。"));
        return;
    }
    QFile file(path);
    if (!file.open(QIODevice::WriteOnly | QIODevice::Truncate))
    {
        QMessageBox::warning(this, tr("导出 TXT"), tr("无法写入文件：%1").arg(path));
        return;
    }
    const QByteArray bytes = text.toUtf8();
    if (file.write(bytes) != bytes.size())
    {
        file.close();
        QMessageBox::warning(this, tr("导出 TXT"), tr("写入文件不完整：%1").arg(path));
        return;
    }
    file.close();
    statusBar()->showMessage(tr("已导出 TXT：%1").arg(QFileInfo(path).fileName()), 4000);
}

void XuMainWindow::actionExportVideo()
{
    if (m_exportThread)
    {
        statusBar()->showMessage(tr("正在导出字符视频，请稍候..."), 3000);
        return;
    }
    if (!m_currentIsVideo || m_currentPath.isEmpty() || !QFileInfo::exists(m_currentPath))
    {
        QMessageBox::information(this, tr("导出字符视频"),
                                 tr("请先打开或拖入一个视频文件，再导出字符视频。"));
        return;
    }
    XuMediaInfo info;
    if (!XuMedia::probeMedia(m_currentPath, &info))
    {
        QMessageBox::warning(this, tr("导出字符视频"),
                             tr("无法读取视频信息：%1").arg(info.error));
        return;
    }
    XuExportDialog dialog(m_currentPath, info, m_columnsSlider->value(),
                          m_fpsSpin->value(), m_backgroundCheck->isChecked(), this);
    if (dialog.exec() != QDialog::Accepted)
        return;
    startExport(dialog.config());
}

void XuMainWindow::columnsChanged(int value)
{
    m_columnsLabel->setText(QString::number(value));
    m_playback->setColumns(value);
    if (m_currentIsVideo&& m_playback

    
    ->
    playing()
    )
    {
        const double pos = m_playback->position(); // 保持播放位置
        m_playback->start(pos);
    }
    else
    if (!m_sourceFrame.isNull())
    {
        m_sliderTimer->start(); // 45ms 防抖后重绘
    }
}

void XuMainWindow::fpsChanged(int value)
{
    m_renderTimer->setInterval(std::max(1, 1000 / std::max(1, value)));
    m_playback->setFps(value);
    statusBar()->showMessage(tr("字符画帧率：%1 fps").arg(value), 2500);
    if (m_playback->playing())
    {
        const double pos = m_playback->position();
        m_playback->start(pos);
    }
}

void XuMainWindow::volumeChanged(int value)
{
    m_playback->setVolume(value); // 下次 start 生效
}

void XuMainWindow::backgroundToggled(bool checked)
{
    Q_UNUSED(checked)
    renderCurrent();
}

void XuMainWindow::onFrameReady(const QImage& grid)
{
    // 只保留最新一帧，渲染跟不上时自动丢帧，保证播放实时。
    m_pendingGrid = grid;
    m_hasPending = true;
}

void XuMainWindow::onPlayingChanged(bool playing)
{
    if (!playing && m_currentIsVideo)
        statusBar()->showMessage(tr("播放结束/已暂停：%1")
                                 .arg(QFileInfo(m_currentPath).fileName()), 3000);
}

void XuMainWindow::renderTick()
{
    if (!m_hasPending || m_pendingGrid.isNull())
        return;
    m_hasPending = false;
    const QImage grid = m_pendingGrid;
    m_pendingGrid = QImage();
    m_sourceFrame = grid;
    // 网格已经是“列×行”，用 renderGrid 直接渲染，不能再做比例缩放。
    const QImage art = XuAscii::renderGrid(grid, m_columnsSlider->value(), grid.height(),
                                           XuAscii::kCellWidth, XuAscii::kCellHeight,
                                           m_backgroundCheck->isChecked());
    if (art.isNull())
        return;
    m_lastImage = art;
    m_view->setImage(art);
    updateSizeLabel();
}

void XuMainWindow::renderCurrent()
{
    if (m_sourceFrame.isNull())
        return;
    const int columns = m_columnsSlider->value();
    QImage art;
    if (m_currentIsVideo)
    {
        // 视频源是网格。
        art = XuAscii::renderGrid(m_sourceFrame, columns, m_sourceFrame.height(),
                                  XuAscii::kCellWidth, XuAscii::kCellHeight,
                                  m_backgroundCheck->isChecked());
    }
    else
    {
        // 图片是完整分辨率。
        art = XuAscii::render(m_sourceFrame, columns, XuAscii::kCellWidth,
                              XuAscii::kCellHeight, m_backgroundCheck->isChecked());
    }
    if (art.isNull())
        return;
    m_lastImage = art;
    m_view->setImage(art);
    updateSizeLabel();
}

void XuMainWindow::updateSizeLabel()
{
    if (m_lastImage.isNull())
    {
        m_sizeLabel->clear();
        return;
    }
    const int columns = m_columnsSlider->value();
    const int rows = m_lastImage.height() / XuAscii::kCellHeight;
    m_sizeLabel->setText(tr("%1 列 × %2 行 · 字符 %3×%4 px · %5×%6 px")
                         .arg(columns).arg(rows)
                         .arg(XuAscii::kCellWidth).arg(XuAscii::kCellHeight)
                         .arg(m_lastImage.width()).arg(m_lastImage.height()));
}

void XuMainWindow::startExport(const XuExportConfig& config)
{
    if (m_exportThread)
        return;
    if (m_playback->playing())
        m_playback->pause(); // 导出时暂停播放

    m_exportThread = new QThread(this);
    m_exportWorker = new XuExportWorker(config);
    m_exportWorker->moveToThread(m_exportThread);

    m_exportProgress = new QProgressDialog(tr("正在准备导出字符视频..."), tr("取消"), 0, 0, this);
    m_exportProgress->setWindowTitle(tr("导出字符视频"));
    m_exportProgress->setWindowModality(Qt::WindowModal);
    m_exportProgress->setMinimumDuration(0);
    m_exportProgress->setAutoClose(false);
    m_exportProgress->setAutoReset(false);
    m_exportProgress->show();

    // 取消按钮 → 通知工作线程。
    connect(m_exportProgress, &QProgressDialog::canceled, this, [this]()
    {
        if (m_exportWorker)
            m_exportWorker->cancel();
        if (m_exportProgress)
            m_exportProgress->setLabelText(tr("正在取消导出..."));
    });
    // 进度更新。
    connect(m_exportWorker, &XuExportWorker::progress, this,
            [this](int current, int total, const QString& message)
            {
                if (!m_exportProgress)
                    return;
                if (total <= 0)
                    m_exportProgress->setRange(0, 0);
                else
                {
                    m_exportProgress->setRange(0, std::max(1, total));
                    m_exportProgress->setValue(std::min(current, total));
                }
                m_exportProgress->setLabelText(message);
            });
    connect(m_exportWorker, &XuExportWorker::finished, this, &XuMainWindow::onExportFinished);
    connect(m_exportThread, &QThread::started, m_exportWorker, &XuExportWorker::run);
    connect(m_exportWorker, &XuExportWorker::finished, m_exportThread, &QThread::quit);
    connect(m_exportThread, &QThread::finished, m_exportWorker, &QObject::deleteLater);
    connect(m_exportThread, &QThread::finished, this, [this]()
    {
        QThread* thread = m_exportThread;
        m_exportThread = nullptr;
        m_exportWorker = nullptr;
        if (thread)
            thread->deleteLater();
    });

    statusBar()->showMessage(tr("正在导出字符视频（GPU 优先，失败自动回退 CPU）..."));
    m_exportThread->start();
}

void XuMainWindow::onExportFinished(bool ok, const QString& message, const QString& encoder)
{
    Q_UNUSED(encoder)
    if (m_exportProgress)
    {
        m_exportProgress->close();
        m_exportProgress->deleteLater();
        m_exportProgress = nullptr;
    }
    if (ok)
    {
        QMessageBox::information(this, tr("导出字符视频"), message);
        statusBar()->showMessage(tr("字符视频导出完成"), 6000);
    }
    else if (message.contains(QStringLiteral("已取消")))
    {
        statusBar()->showMessage(tr("已取消导出"), 4000);
    }
    else
    {
        // 失败原因可能是“导出中断/时长异常”，必须原样提示，不能显示完成。
        QMessageBox::warning(this, tr("导出字符视频"), message);
        statusBar()->showMessage(tr("字符视频导出失败"), 6000);
    }
}

void XuMainWindow::actionToggleDock(bool visible)
{
    if (m_dock)
        m_dock->setVisible(visible);
}

void XuMainWindow::actionAbout()
{
    QMessageBox::about(this, tr("关于"),
                       tr("%1\n\n作者：徐某\n\n%2\n\n开发环境：Qt %3 / MinGW 静态链接")
                       .arg(XuAscii::styleName(), XuAscii::styleDetail(),
                            QString::fromLatin1(qVersion())));
}