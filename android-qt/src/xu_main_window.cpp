#include "xu_main_window.h"

#include "xu_ascii_view.h"
#include "xu_export_dialog.h"
#include "xu_jni.h"
#include "xu_player.h"
#include "xu_renderer.h"
#include "xu_util.h"

#include <QAction>
#include <QApplication>
#include <QCheckBox>
#include <QDir>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QFont>
#include <QFormLayout>
#include <QFrame>
#include <QGroupBox>
#include <QHBoxLayout>
#include <QImage>
#include <QKeySequence>
#include <QLabel>
#include <QMenu>
#include <QMenuBar>
#include <QMessageBox>
#include <QPushButton>
#include <QSaveFile>
#include <QScrollArea>
#include <QSignalBlocker>
#include <QSlider>
#include <QSpinBox>
#include <QStandardPaths>
#include <QStatusBar>
#include <QStyle>
#include <QToolBar>
#include <QVBoxLayout>

namespace
{
    // 支持的图片扩展名（小写，与源文件后缀比较）。
    const QStringList kImageSuffixes = {
        QStringLiteral("bmp"), QStringLiteral("png"), QStringLiteral("jpg"),
        QStringLiteral("jpeg"), QStringLiteral("gif"), QStringLiteral("webp"),
        QStringLiteral("ico")
    };

    // 打开视频时的文件对话框过滤器；Android 文档选择器会按 MIME 类型再过滤一次。
    const char* kVideoFilter =
        "视频文件 (*.mp4 *.mkv *.mov *.avi *.webm *.m4v *.3gp *.flv *.wmv);;所有文件 (*.*)";

    // 打开图片时的过滤器。
    const char* kImageFilter =
        "图片文件 (*.bmp *.png *.jpg *.jpeg *.gif *.webp);;所有文件 (*.*)";
} // namespace

XuMainWindow::XuMainWindow(QWidget* parent)
    : QMainWindow(parent)
{
    // 创建播放器（真正的媒体对象在第一次打开文件时才创建）。
    m_player = new XuPlayer(this);
    // 窗口标题带版本名与署名。
    setWindowTitle(QStringLiteral("徐某 ASCII 字符视频 V6 · Android"));
    // 搭建界面。
    buildUi();
    // 连接信号。
    connectSignals();
    // 默认打开目录：系统“影片”目录，没有就用文档目录。
    m_lastDir = QStandardPaths::writableLocation(QStandardPaths::MoviesLocation);
    if (m_lastDir.isEmpty())
        m_lastDir = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
    // 初始状态（列数标签、状态栏等）。
    onColumnsChanged(m_columnsSlider->value());
    // 初始尺寸：桌面窗口较大，手机上会被系统按屏幕限制。
    resize(1000, 680);
}

XuMainWindow::~XuMainWindow()
{
    // 析构时停止播放，避免媒体线程回调已经销毁的界面。
    m_player->stop();
}

void XuMainWindow::buildUi()
{
    // ---- 菜单栏 ----
    QMenu* fileMenu = menuBar()->addMenu(QStringLiteral("文件(&F)"));
    // 打开视频：快捷键 Ctrl+O。
    QAction* actOpenVideo = fileMenu->addAction(QStringLiteral("打开视频…"));
    actOpenVideo->setShortcut(QKeySequence(QStringLiteral("Ctrl+O")));
    // 打开图片。
    QAction* actOpenImage = fileMenu->addAction(QStringLiteral("打开图片…"));
    actOpenImage->setShortcut(QKeySequence(QStringLiteral("Ctrl+Shift+O")));
    // 分隔线。
    fileMenu->addSeparator();
    // 保存当前字符画。
    QAction* actSavePng = fileMenu->addAction(QStringLiteral("保存当前字符画 PNG…"));
    actSavePng->setShortcut(QKeySequence(QStringLiteral("Ctrl+S")));
    // 导出 TXT。
    QAction* actExportTxt = fileMenu->addAction(QStringLiteral("导出 TXT 字符画…"));
    actExportTxt->setShortcut(QKeySequence(QStringLiteral("Ctrl+T")));
    // 导出字符视频。
    QAction* actExportVideo = fileMenu->addAction(QStringLiteral("导出字符视频…"));
    actExportVideo->setShortcut(QKeySequence(QStringLiteral("Ctrl+E")));
    // 分隔线。
    fileMenu->addSeparator();
    // 退出。
    QAction* actQuit = fileMenu->addAction(QStringLiteral("退出"));
    actQuit->setShortcut(QKeySequence(QStringLiteral("Ctrl+Q")));

    // 播放菜单。
    QMenu* playMenu = menuBar()->addMenu(QStringLiteral("播放(&P)"));
    QAction* actPlayPause = playMenu->addAction(QStringLiteral("播放 / 暂停"));
    actPlayPause->setShortcut(QKeySequence(Qt::Key_Space));
    QAction* actStop = playMenu->addAction(QStringLiteral("停止"));

    // 视图菜单：控制面板显隐。
    QMenu* viewMenu = menuBar()->addMenu(QStringLiteral("视图(&V)"));
    QAction* actPanel = viewMenu->addAction(QStringLiteral("显示控制面板"));
    actPanel->setCheckable(true);
    actPanel->setChecked(true);
    actPanel->setShortcut(QKeySequence(QStringLiteral("Ctrl+P")));

    // 帮助菜单。
    QMenu* helpMenu = menuBar()->addMenu(QStringLiteral("帮助(&H)"));
    QAction* actAbout = helpMenu->addAction(QStringLiteral("关于 徐某 ASCII 字符视频"));

    // ---- 顶部工具栏：手机上菜单栏用起来不如按钮直接 ----
    QToolBar* bar = addToolBar(QStringLiteral("主工具栏"));
    // 工具栏不允许浮动/换行，保持简洁。
    bar->setMovable(false);
    // 依次加入主要动作（用系统标准图标，保持默认样式）。
    bar->addAction(style()->standardIcon(QStyle::SP_DirOpenIcon), QStringLiteral("打开视频"),
                   this, &XuMainWindow::openVideo);
    bar->addAction(style()->standardIcon(QStyle::SP_MediaPlay), QStringLiteral("播放/暂停"),
                   this, &XuMainWindow::togglePlay);
    bar->addAction(style()->standardIcon(QStyle::SP_MediaStop), QStringLiteral("停止"), this,
                   &XuMainWindow::stopPlayback);
    bar->addAction(style()->standardIcon(QStyle::SP_DialogSaveButton), QStringLiteral("保存 PNG"),
                   this, &XuMainWindow::savePng);
    bar->addAction(style()->standardIcon(QStyle::SP_MediaSkipForward), QStringLiteral("导出视频"),
                   this, &XuMainWindow::exportVideo);

    // ---- 中央区域：左边画布，右边控制面板 ----
    QWidget* central = new QWidget(this);
    auto* centralLayout = new QHBoxLayout(central);
    // 去掉边距，画布可以贴边显示。
    centralLayout->setContentsMargins(0, 0, 0, 0);
    // 控件之间不留空隙。
    centralLayout->setSpacing(0);

    // 画布：占满剩余空间（拉伸因子 1）。
    m_view = new XuAsciiView(central);
    centralLayout->addWidget(m_view, 1);

    // 控制面板放在滚动容器里：手机窄屏时用户可以上下滚动看全部控件。
    m_panelArea = new QScrollArea(central);
    // 容器宽度随内容自适应，但限制最大宽度，避免挤掉画布。
    m_panelArea->setWidgetResizable(true);
    m_panelArea->setMinimumWidth(240);
    m_panelArea->setMaximumWidth(320);
    // 去掉边框，和默认风格更协调。
    m_panelArea->setFrameShape(QFrame::NoFrame);

    // 面板内容控件。
    QWidget* panel = new QWidget(m_panelArea);
    auto* panelLayout = new QVBoxLayout(panel);
    // 边距适中。
    panelLayout->setContentsMargins(8, 8, 8, 8);
    // 控件间距紧凑一些。
    panelLayout->setSpacing(6);

    // --- 分组：文件 ---
    auto* fileGroup = new QGroupBox(QStringLiteral("文件"), panel);
    auto* fileLayout = new QVBoxLayout(fileGroup);
    QPushButton* btnOpenVideo = new QPushButton(QStringLiteral("打开视频…"), fileGroup);
    QPushButton* btnOpenImage = new QPushButton(QStringLiteral("打开图片…"), fileGroup);
    fileLayout->addWidget(btnOpenVideo);
    fileLayout->addWidget(btnOpenImage);
    panelLayout->addWidget(fileGroup);

    // --- 分组：播放 ---
    auto* playGroup = new QGroupBox(QStringLiteral("播放"), panel);
    auto* playLayout = new QVBoxLayout(playGroup);
    m_playButton = new QPushButton(QStringLiteral("播放"), playGroup);
    QPushButton* btnStop = new QPushButton(QStringLiteral("停止"), playGroup);
    playLayout->addWidget(m_playButton);
    playLayout->addWidget(btnStop);
    panelLayout->addWidget(playGroup);

    // --- 分组：导出 ---
    auto* exportGroup = new QGroupBox(QStringLiteral("导出"), panel);
    auto* exportLayout = new QVBoxLayout(exportGroup);
    QPushButton* btnSavePng = new QPushButton(QStringLiteral("保存当前 PNG"), exportGroup);
    QPushButton* btnExportTxt = new QPushButton(QStringLiteral("导出 TXT"), exportGroup);
    QPushButton* btnExportVideo = new QPushButton(QStringLiteral("导出字符视频…"), exportGroup);
    exportLayout->addWidget(btnSavePng);
    exportLayout->addWidget(btnExportTxt);
    exportLayout->addWidget(btnExportVideo);
    panelLayout->addWidget(exportGroup);

    // --- 分组：参数 ---
    auto* paramGroup = new QGroupBox(QStringLiteral("参数"), panel);
    auto* paramLayout = new QVBoxLayout(paramGroup);

    // 列数标题行：文字 + 当前值。
    auto* columnRow = new QHBoxLayout();
    columnRow->addWidget(new QLabel(QStringLiteral("字符列数"), paramGroup));
    columnRow->addStretch(1);
    m_columnLabel = new QLabel(QStringLiteral("300"), paramGroup);
    columnRow->addWidget(m_columnLabel);
    paramLayout->addLayout(columnRow);

    // 列数滑块：10~800，默认 300（与原版一致）。
    m_columnsSlider = new QSlider(Qt::Horizontal, paramGroup);
    m_columnsSlider->setRange(XuAsciiRenderer::kMinColumns, XuAsciiRenderer::kMaxColumns);
    m_columnsSlider->setValue(300);
    // 单步 10 列，拖动时手感更稳。
    m_columnsSlider->setSingleStep(10);
    // 翻页步长 50 列。
    m_columnsSlider->setPageStep(50);
    paramLayout->addWidget(m_columnsSlider);

    // 列数数字框：精确输入，和滑块双向同步。
    m_columnsSpin = new QSpinBox(paramGroup);
    m_columnsSpin->setRange(XuAsciiRenderer::kMinColumns, XuAsciiRenderer::kMaxColumns);
    m_columnsSpin->setValue(300);
    m_columnsSpin->setSuffix(QStringLiteral(" 列"));
    paramLayout->addWidget(m_columnsSpin);

    // 帧率标题行。
    auto* fpsRow = new QHBoxLayout();
    fpsRow->addWidget(new QLabel(QStringLiteral("播放/输出帧率"), paramGroup));
    fpsRow->addStretch(1);
    m_fpsLabel = new QLabel(QStringLiteral("24 fps"), paramGroup);
    fpsRow->addWidget(m_fpsLabel);
    paramLayout->addLayout(fpsRow);

    // 帧率输入：1~60，默认 24。
    m_fpsSpin = new QSpinBox(paramGroup);
    m_fpsSpin->setRange(1, 60);
    m_fpsSpin->setValue(24);
    m_fpsSpin->setSuffix(QStringLiteral(" fps"));
    paramLayout->addWidget(m_fpsSpin);

    // 音量标题行。
    auto* volRow = new QHBoxLayout();
    volRow->addWidget(new QLabel(QStringLiteral("音量"), paramGroup));
    volRow->addStretch(1);
    m_volumeLabel = new QLabel(QStringLiteral("50"), paramGroup);
    volRow->addWidget(m_volumeLabel);
    paramLayout->addLayout(volRow);

    // 音量滑块：0~100，默认 50。
    m_volumeSlider = new QSlider(Qt::Horizontal, paramGroup);
    m_volumeSlider->setRange(0, 100);
    m_volumeSlider->setValue(50);
    paramLayout->addWidget(m_volumeSlider);

    // 背景颜色填充开关：默认开启（字符块会补齐底色，画面更饱满）。
    m_fillCheck = new QCheckBox(QStringLiteral("背景颜色填充"), paramGroup);
    m_fillCheck->setChecked(true);
    paramLayout->addWidget(m_fillCheck);
    panelLayout->addWidget(paramGroup);

    // --- 版本说明与提示 ---
    QLabel* version = new QLabel(XuAsciiRenderer::styleName(), panel);
    // 居中、灰色，作为署名区。
    version->setAlignment(Qt::AlignCenter);
    version->setStyleSheet(QStringLiteral("color:#555;"));
    panelLayout->addWidget(version);

    // 提示文字：说明导出目录与长视频校验。
    QLabel* hint = new QLabel(
        QStringLiteral("提示：导出的 PNG/TXT/MP4 统一保存在\n%1\n"
            "同名文件自动加 _1、_2，不会覆盖旧文件。\n"
            "本程序由徐某编写。")
        .arg(XuUtil::outputDirectory()),
        panel);
    // 自动换行。
    hint->setWordWrap(true);
    // 小号灰字。
    hint->setStyleSheet(QStringLiteral("color:#777; font-size:11px;"));
    panelLayout->addWidget(hint);
    // 底部弹性空白，让控件靠上排列。
    panelLayout->addStretch(1);

    // 把面板装进滚动容器。
    m_panelArea->setWidget(panel);
    // 加入中央布局（不拉伸，宽度由上面限制）。
    centralLayout->addWidget(m_panelArea, 0);

    // 设为中央控件。
    setCentralWidget(central);

    // ---- 状态栏 ----
    // 左侧提示：占满剩余宽度。
    m_statusLeft = new QLabel(QStringLiteral("就绪：请打开视频或图片"), this);
    // 右侧尺寸信息：常驻显示。
    m_statusRight = new QLabel(QStringLiteral("列×行 · 字符 4×8 px · 徐某"), this);
    statusBar()->addWidget(m_statusLeft, 1);
    statusBar()->addPermanentWidget(m_statusRight);

    // ---- 把菜单/按钮动作连接到槽函数 ----
    connect(actOpenVideo, &QAction::triggered, this, &XuMainWindow::openVideo);
    connect(actOpenImage, &QAction::triggered, this, &XuMainWindow::openImage);
    connect(actSavePng, &QAction::triggered, this, &XuMainWindow::savePng);
    connect(actExportTxt, &QAction::triggered, this, &XuMainWindow::exportTxt);
    connect(actExportVideo, &QAction::triggered, this, &XuMainWindow::exportVideo);
    connect(actQuit, &QAction::triggered, this, &QWidget::close);
    connect(actPlayPause, &QAction::triggered, this, &XuMainWindow::togglePlay);
    connect(actStop, &QAction::triggered, this, &XuMainWindow::stopPlayback);
    connect(actPanel, &QAction::toggled, this, &XuMainWindow::togglePanel);
    connect(actAbout, &QAction::triggered, this, &XuMainWindow::showAbout);
    connect(btnOpenVideo, &QPushButton::clicked, this, &XuMainWindow::openVideo);
    connect(btnOpenImage, &QPushButton::clicked, this, &XuMainWindow::openImage);
    connect(m_playButton, &QPushButton::clicked, this, &XuMainWindow::togglePlay);
    connect(btnStop, &QPushButton::clicked, this, &XuMainWindow::stopPlayback);
    connect(btnSavePng, &QPushButton::clicked, this, &XuMainWindow::savePng);
    connect(btnExportTxt, &QPushButton::clicked, this, &XuMainWindow::exportTxt);
    connect(btnExportVideo, &QPushButton::clicked, this, &XuMainWindow::exportVideo);
}

void XuMainWindow::connectSignals()
{
    // 播放器解出一帧原始画面。
    connect(m_player, &XuPlayer::frameReady, this, &XuMainWindow::onFrameReady);
    // 播放状态变化：更新按钮文字。
    connect(m_player, &XuPlayer::playingChanged, this, &XuMainWindow::onPlayingChanged);
    // 播放器错误：状态栏提示。
    connect(m_player, &XuPlayer::errorOccurred, this, &XuMainWindow::onPlayerError);
    // 列数滑块 → 统一处理。
    connect(m_columnsSlider, &QSlider::valueChanged, this, &XuMainWindow::onColumnsChanged);
    // 列数数字框 → 统一处理。
    connect(m_columnsSpin, QOverload<int>::of(&QSpinBox::valueChanged), this,
            &XuMainWindow::onColumnsChanged);
    // 帧率变化。
    connect(m_fpsSpin, QOverload<int>::of(&QSpinBox::valueChanged), this,
            &XuMainWindow::onFpsChanged);
    // 音量变化。
    connect(m_volumeSlider, &QSlider::valueChanged, this, &XuMainWindow::onVolumeChanged);
    // 背景填充开关。
    connect(m_fillCheck, &QCheckBox::toggled, this, &XuMainWindow::onFillChanged);
}

void XuMainWindow::openVideo()
{
    // 记住上次目录，第一次用系统影片目录。
    const QString path = QFileDialog::getOpenFileName(this, QStringLiteral("打开视频"), m_lastDir,
                                                      QString::fromUtf8(kVideoFilter));
    // 用户取消。
    if (path.isEmpty())
        return;
    // content:// 需要先落地成真实文件（导出/探测都依赖真实路径）。
    QString error;
    const QString real = XuUtil::materializeInput(path, &error);
    // 落地失败：提示具体原因。
    if (real.isEmpty())
    {
        QMessageBox::warning(this, QStringLiteral("无法打开"),
                             error.isEmpty() ? QStringLiteral("文件不可读") : error);
        return;
    }
    // 打开文件。
    openPath(real);
}

void XuMainWindow::openImage()
{
    // 选择图片文件。
    const QString path = QFileDialog::getOpenFileName(this, QStringLiteral("打开图片"), m_lastDir,
                                                      QString::fromUtf8(kImageFilter));
    // 用户取消。
    if (path.isEmpty())
        return;
    // content:// 落地。
    QString error;
    const QString real = XuUtil::materializeInput(path, &error);
    // 失败提示。
    if (real.isEmpty())
    {
        QMessageBox::warning(this, QStringLiteral("无法打开"),
                             error.isEmpty() ? QStringLiteral("文件不可读") : error);
        return;
    }
    // 打开文件（openPath 会按扩展名分流）。
    openPath(real);
}

void XuMainWindow::openPath(const QString& path)
{
    // 记录目录，下次对话框默认打开这里。
    rememberDirectory(path);
    // 取扩展名判断类型（QFileInfo 对没有扩展名的文件返回空串）。
    const QString suffix = QFileInfo(path).suffix().toLower();
    // 先按图片尝试：扩展名在图片列表里，或者 QImage 能读出来（覆盖 content:// 落地后无扩展名的情况）。
    const bool looksImage = kImageSuffixes.contains(suffix);
    // 图片分支。
    if (looksImage)
    {
        // 读取图片（Qt 内置 bmp/png/jpg/gif/webp 插件）。
        QImage image(path);
        // 读取失败：提示并返回。
        if (image.isNull())
        {
            QMessageBox::warning(this, QStringLiteral("无法读取图片"),
                                 QStringLiteral("不支持的图片格式或文件已损坏"));
            return;
        }
        // 先停止播放，避免视频还在后台解码。
        m_player->stop();
        // 状态切换成图片模式。
        m_isVideo = false;
        // 记录当前路径。
        m_currentPath = path;
        // 统一成 RGB32，渲染引擎按 32 位整数取像素。
        m_lastFrame = image.convertToFormat(QImage::Format_RGB32);
        // 帧计数清零。
        m_frameCounter = 0;
        // 立即渲染。
        renderCurrent();
        // 状态栏提示文件名。
        m_statusLeft->setText(QStringLiteral("已打开图片：%1").arg(QFileInfo(path).fileName()));
        return;
    }

    // 视频分支。
    m_isVideo = true;
    // 记录路径。
    m_currentPath = path;
    // 清空上一帧，防止视频还没出画面时显示旧内容。
    m_lastFrame = QImage();
    // 画布清空并提示加载中。
    m_view->setImage(QImage());
    m_view->setHintText(QStringLiteral("正在打开视频…"));
    // 帧计数清零。
    m_frameCounter = 0;
    // 把界面上的帧率与音量同步给播放器。
    m_player->setRenderFps(m_fpsSpin->value());
    m_player->setVolume(m_volumeSlider->value());
    // 打开并自动播放（符合“打开即播放”的使用习惯）。
    m_player->open(path);
    m_player->play();
    // 状态栏提示。
    m_statusLeft->setText(QStringLiteral("正在播放：%1").arg(QFileInfo(path).fileName()));
}

void XuMainWindow::togglePlay()
{
    // 没有任何媒体时，“播放”按钮等价于打开视频，减少一次点击。
    if (m_currentPath.isEmpty())
    {
        openVideo();
        return;
    }
    // 图片没有播放概念。
    if (!m_isVideo)
    {
        m_statusLeft->setText(QStringLiteral("当前是图片，没有可播放的内容"));
        return;
    }
    // 正在播放就暂停，否则继续。
    if (m_player->isPlaying())
        m_player->pause();
    else
        m_player->play();
}

void XuMainWindow::stopPlayback()
{
    // 只有视频才需要停止。
    if (!m_isVideo)
        return;
    // 停止并回到起点。
    m_player->stop();
    // 状态栏提示。
    m_statusLeft->setText(QStringLiteral("已停止"));
}

void XuMainWindow::onFrameReady(const QImage& frame)
{
    // 保存原始帧：改列数/背景填充时要用它重新渲染，避免重新解码。
    m_lastFrame = frame;
    // 渲染并刷新画布。
    renderCurrent();
    // 帧计数自增（64 位）。
    ++m_frameCounter;
}

void XuMainWindow::renderCurrent()
{
    // 没有原始帧时不渲染。
    if (m_lastFrame.isNull())
        return;
    // 用当前列数与背景填充设置渲染字符画（与导出视频用的是同一套引擎）。
    const QImage art = XuAsciiRenderer::render(m_lastFrame, m_columns,
                                               m_fillCheck->isChecked());
    // 渲染失败（尺寸异常/内存不足）时提示。
    if (art.isNull())
    {
        m_view->setHintText(QStringLiteral("渲染失败：画面尺寸异常"));
        return;
    }
    // 显示到画布。
    m_view->setImage(art);
    // 缓存输出尺寸，供状态栏与导出对话框参考。
    m_artWidth = art.width();
    m_artHeight = art.height();
    // 行数按原始帧尺寸换算，保证状态栏与导出信息一致。
    m_rows = XuAsciiRenderer::rowCount(m_lastFrame.width(), m_lastFrame.height(), m_columns);
    // 刷新状态栏。
    updateStatus();
}

void XuMainWindow::updateStatus()
{
    // 没有画面时的占位文案。
    if (m_rows <= 0 || m_artWidth <= 0)
    {
        m_statusRight->setText(QStringLiteral("无画面 · 字符 4×8 px · 徐某"));
        return;
    }
    // 格式：列×行 · 字符 4×8 px · 输出 W×H · 徐某（SPEC 第 5 节要求）。
    m_statusRight->setText(QStringLiteral("%1×%2 · 字符 4×8 px · 输出 %3×%4 · 徐某")
                           .arg(m_columns)
                           .arg(m_rows)
                           .arg(m_artWidth)
                           .arg(m_artHeight));
}

void XuMainWindow::onColumnsChanged(int columns)
{
    // 裁剪到合法范围，防止外部传异常值。
    m_columns = qBound(XuAsciiRenderer::kMinColumns, columns, XuAsciiRenderer::kMaxColumns);
    // 双向同步时用 blockSignals 防止无限递归。
    if (m_columnsSlider->value() != m_columns)
    {
        // 临时阻塞信号。
        const QSignalBlocker block(m_columnsSlider);
        // 同步滑块。
        m_columnsSlider->setValue(m_columns);
    }
    // 同步数字框。
    if (m_columnsSpin->value() != m_columns)
    {
        // 临时阻塞信号。
        const QSignalBlocker block(m_columnsSpin);
        // 同步数字框。
        m_columnsSpin->setValue(m_columns);
    }
    // 更新数值显示。
    m_columnLabel->setText(QString::number(m_columns));
    // 用新列数重新渲染当前帧。
    renderCurrent();
}

void XuMainWindow::onFpsChanged(int fps)
{
    // 更新显示。
    m_fpsLabel->setText(QStringLiteral("%1 fps").arg(fps));
    // 同步给播放器做渲染节流。
    m_player->setRenderFps(fps);
}

void XuMainWindow::onVolumeChanged(int volume)
{
    // 更新数值显示。
    m_volumeLabel->setText(QString::number(volume));
    // 同步给播放器（立即生效）。
    m_player->setVolume(volume);
}

void XuMainWindow::onFillChanged(bool checked)
{
    // 背景填充只影响渲染，不需要重新解码，直接重渲染当前帧。
    Q_UNUSED(checked)
    // 重渲染。
    renderCurrent();
}

void XuMainWindow::onPlayingChanged(bool playing)
{
    // 记录状态。
    m_playing = playing;
    // 按钮文字随状态切换。
    m_playButton->setText(playing ? QStringLiteral("暂停") : QStringLiteral("播放"));
}

void XuMainWindow::onPlayerError(const QString& message)
{
    // 状态栏显示错误（弹窗会打断播放，不适合每帧都可能触发的位置）。
    m_statusLeft->setText(message);
}

void XuMainWindow::togglePanel(bool visible)
{
    // 控制面板整体显隐（视图菜单项）。
    if (m_panelArea)
        m_panelArea->setVisible(visible);
}

void XuMainWindow::rememberDirectory(const QString& path)
{
    // 取文件所在目录；如果本身是目录就原样用。
    const QFileInfo info(path);
    // 目录路径。
    const QString dir = info.isDir() ? info.absoluteFilePath() : info.absolutePath();
    // 非空才记录，避免把空串写进去导致下次对话框回到默认目录。
    if (!dir.isEmpty())
        m_lastDir = dir;
}

QString XuMainWindow::saveToOutput(const QString& baseName, const QString& ext,
                                   const QByteArray& data)
{
    // 数据为空说明上游失败。
    if (data.isEmpty())
        return QString();
    // 在导出目录里取一个不冲突的文件名。
    const QString path = XuUtil::uniqueFilePath(XuUtil::outputDirectory(), baseName, ext);
    // QSaveFile 先写临时文件再原子改名，避免中途失败留下半截文件。
    QSaveFile file(path);
    // 打开失败：返回空串。
    if (!file.open(QIODevice::WriteOnly))
        return QString();
    // 写入全部数据。
    if (file.write(data) != data.size())
    {
        // 写入不完整就放弃，磁盘满时不会留下坏文件。
        file.cancelWriting();
        return QString();
    }
    // 提交（原子替换）。
    if (!file.commit())
        return QString();
    // 返回最终路径。
    return path;
}

void XuMainWindow::savePng()
{
    // 取当前显示的字符画。
    const QImage art = m_view->image();
    // 没有画面时提示。
    if (art.isNull())
    {
        QMessageBox::information(this, QStringLiteral("保存 PNG"),
                                 QStringLiteral("当前没有字符画可保存，请先打开视频或图片"));
        return;
    }
    // 文件名带时间戳，多次保存不会互相覆盖。
    const QString path = XuUtil::uniqueFilePath(XuUtil::outputDirectory(),
                                                XuUtil::timestampName(QStringLiteral("字符画")),
                                                QStringLiteral("png"));
    // 用 Qt 内置 PNG 编码器保存（无损）。
    if (!art.save(path, "PNG"))
    {
        QMessageBox::warning(this, QStringLiteral("保存失败"),
                             QStringLiteral("无法写入文件：%1").arg(path));
        return;
    }
    // 状态栏提示保存位置。
    m_statusLeft->setText(QStringLiteral("已保存 PNG：%1").arg(path));
    // 弹窗告知完整路径（Android 上沙盒目录不方便浏览，必须告诉用户）。
    QMessageBox::information(this, QStringLiteral("保存成功"),
                             QStringLiteral("已保存：\n%1\n\n大小：%2")
                             .arg(path)
                             .arg(XuUtil::humanSize(QFileInfo(path).size())));
}

void XuMainWindow::exportTxt()
{
    // 没有原始帧时无法生成 TXT。
    if (m_lastFrame.isNull())
    {
        QMessageBox::information(this, QStringLiteral("导出 TXT"),
                                 QStringLiteral("当前没有画面可导出，请先打开视频或图片"));
        return;
    }
    // 用当前列数生成纯文本字符画（与 PNG 构图一致）。
    const QString text = XuAsciiRenderer::textArt(m_lastFrame, m_columns);
    // 生成失败提示。
    if (text.isEmpty())
    {
        QMessageBox::warning(this, QStringLiteral("导出失败"), QStringLiteral("字符画生成失败"));
        return;
    }
    // 以 UTF-8 写入（不带 BOM，方便 Linux/macOS 工具直接处理）。
    const QByteArray data = text.toUtf8();
    // 保存到导出目录。
    const QString path = saveToOutput(XuUtil::timestampName(QStringLiteral("字符画")),
                                      QStringLiteral("txt"), data);
    // 失败提示。
    if (path.isEmpty())
    {
        QMessageBox::warning(this, QStringLiteral("导出失败"),
                             QStringLiteral("无法写入 TXT 文件"));
        return;
    }
    // 状态栏提示。
    m_statusLeft->setText(QStringLiteral("已导出 TXT：%1").arg(path));
    // 告知用户路径与大小。
    QMessageBox::information(this, QStringLiteral("导出成功"),
                             QStringLiteral("已导出 TXT：\n%1\n\n大小：%2")
                             .arg(path)
                             .arg(XuUtil::humanSize(QFileInfo(path).size())));
}

void XuMainWindow::exportVideo()
{
    // 只有视频才有“导出整段字符视频”的概念。
    if (!m_isVideo || m_currentPath.isEmpty())
    {
        QMessageBox::information(this, QStringLiteral("导出字符视频"),
                                 QStringLiteral("请先打开一个视频文件"));
        return;
    }
    // 桌面构建没有 Android MediaCodec，明确告知而不是假装成功。
    if (!XuJni::available())
    {
        QMessageBox::warning(this, QStringLiteral("导出字符视频"),
                             QStringLiteral("当前构建不是 Android 版本，"
                                 "视频编码依赖 Android MediaCodec，无法导出。"));
        return;
    }
    // 探测源视频信息（宽高/时长/音频/旋转）。
    XuMediaInfo info;
    if (!XuJni::probe(m_currentPath, &info))
    {
        QMessageBox::warning(this, QStringLiteral("无法读取视频信息"), info.error);
        return;
    }
    // 导出期间暂停播放：MediaCodec 解码与播放同时进行会抢硬件解码器。
    m_player->pause();
    // 打开导出对话框（参数默认取主界面当前设置）。
    XuExportDialog dialog(m_currentPath, info, m_columns, m_fpsSpin->value(),
                          m_fillCheck->isChecked(), this);
    // 模态运行。
    dialog.exec();
    // 导出成功时获取最终路径。
    const QString outPath = dialog.outputPath();
    // 成功：状态栏 + 弹窗提示路径。
    if (!outPath.isEmpty())
    {
        m_statusLeft->setText(QStringLiteral("已导出字符视频：%1").arg(outPath));
        QMessageBox::information(this, QStringLiteral("导出完成"),
                                 QStringLiteral("字符视频已导出：\n%1\n\n大小：%2")
                                 .arg(outPath)
                                 .arg(XuUtil::humanSize(QFileInfo(outPath).size())));
    }
}

void XuMainWindow::showAbout()
{
    // “关于”对话框：版本名 + 详细说明 + 署名。
    QMessageBox::about(this, QStringLiteral("关于 徐某 ASCII 字符视频"),
                       QStringLiteral("<b>%1</b><br><br>%2")
                       .arg(XuAsciiRenderer::styleName(),
                            XuAsciiRenderer::styleDetail().toHtmlEscaped()
                                                          .replace(QLatin1Char('\n'), QStringLiteral("<br>"))));
}