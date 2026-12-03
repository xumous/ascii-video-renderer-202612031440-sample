#-------------------------------------------------------------------------------
# 徐某 ASCII 视频渲染器 —— Qt 6 工程文件（Qt Creator 4.11.1 可直接打开）
#
# 说明：
#   * 只依赖 Qt Core/Gui/Widgets，不需要 QtMultimedia，播放解码全部走随包 ffmpeg，
#     这样 Windows/Linux 行为一致，静态链接也不受多媒体后端插件影响；
#   * 静态构建时由 QTPLUGIN 自动把平台/图片/样式插件链进 exe，实现真正的单文件；
#   * RC_ICONS 指定 exe 图标（构建脚本会分别用 App.ico / App2.ico 各打一份）。
#-------------------------------------------------------------------------------

QT       += core gui widgets

CONFIG   += c++17 release
CONFIG   -= debug_and_release
TEMPLATE  = app
TARGET    = XyxAsciiQt

# 源码全部放在 src/ 下，符合“源码集中管理”的要求。
SOURCES += \
    src/main.cpp \
    src/xuascii.cpp \
    src/xuasciiview.cpp \
    src/xumedia.cpp \
    src/xuexport.cpp \
    src/xuexportdialog.cpp \
    src/xumainwindow.cpp

HEADERS += \
    src/xuascii.h \
    src/xuasciiview.h \
    src/xumedia.h \
    src/xuexport.h \
    src/xuexportdialog.h \
    src/xumainwindow.h \
    src/atlas_blob.h

# 窗口图标；构建脚本会改写该行以生成 App2 版本。
RC_ICONS = assets/App2.ico

# 静态 Qt 插件导入：平台(qwindows)、GIF/ICO/JPEG 图片、现代 Windows 样式。
QTPLUGIN += qwindows qgif qico qjpeg qmodernwindowsstyle

# 关闭调试符号，Release 体积更小。
QMAKE_CXXFLAGS_RELEASE += -O2
