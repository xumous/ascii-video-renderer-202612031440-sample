# =============================================================================
# 徐某 ASCII 字符视频播放/导出器 · Android(Qt for Android C++) 构建脚本
# 用途：把 src/ 下的 Qt Widgets 应用编译成 Android 原生 .so，再由 androiddeployqt
#       + Gradle 打包成可安装的 APK。
# 需要的环境变量（也可用 -D 传入）：
#   ANDROID_SDK_ROOT   Android SDK 根目录
#   ANDROID_NDK_ROOT   Android NDK 根目录（r27c / 27.2.12479018，与 Qt 预编译库一致）
# =============================================================================

# CMake 最低版本：Qt 6 的 Android 支持要求 3.21 以上。
cmake_minimum_required(VERSION 3.21)

# 工程名与版本号；版本号会被 Qt 用作 APK 的 versionName。
project(XuMouAsciiAndroid VERSION 6.0.0 LANGUAGES CXX)

# 统一使用 C++17：Qt 6 官方要求，也方便用 std::clamp / 结构化绑定。
set(CMAKE_CXX_STANDARD 17)
# 必须开启，否则标准库会退化成 C++11 之类的旧行为。
set(CMAKE_CXX_STANDARD_REQUIRED ON)
# Qt 的 moc（元对象编译器）自动运行：信号槽、Q_OBJECT 都依赖它。
set(CMAKE_AUTOMOC ON)

# 查找 Qt 组件：Widgets 提供窗口/控件，Multimedia 提供 QMediaPlayer + QVideoSink。
# REQUIRED 表示找不到就直接报错，避免出现“链接期才炸”的难查问题。
find_package(Qt6 6.5 REQUIRED COMPONENTS Core Gui Widgets Multimedia)

# Qt 官方推荐的工程初始化：设置输出目录、Android 相关默认值、UTF-8 编译选项等。
qt_standard_project_setup()

# 声明可执行目标。Android 上它会编译成 lib<目标名>_<abi>.so 由 Java 侧加载，
# 桌面版则直接生成 exe，方便在 Windows 上做算法一致性验证。
qt_add_executable(XuMouAsciiAndroid
        # ---- 程序入口 ----
        src/main.cpp
        # ---- 字符画渲染内核（与 python-tk/src/xu_ascii.py 逐像素一致）----
        src/xu_renderer.h
        src/xu_renderer.cpp
        # ---- 字符画画布控件 ----
        src/xu_ascii_view.h
        src/xu_ascii_view.cpp
        # ---- 实时播放（QMediaPlayer + QVideoSink）----
        src/xu_player.h
        src/xu_player.cpp
        # ---- JNI 桥：探测/取帧/编码（Android MediaCodec + MediaMuxer）----
        src/xu_jni.h
        src/xu_jni.cpp
        # ---- 导出工作线程（逐帧渲染 + 长视频校验）----
        src/xu_export_worker.h
        src/xu_export_worker.cpp
        # ---- 导出参数对话框 ----
        src/xu_export_dialog.h
        src/xu_export_dialog.cpp
        # ---- 主窗口 ----
        src/xu_main_window.h
        src/xu_main_window.cpp
        # ---- 通用工具（唯一文件名、可读大小、content:// 落地等）----
        src/xu_util.h
        src/xu_util.cpp
)

# 让 #include "xu_xxx.h" 这种同目录写法在任何子目录都能用，简化头文件引用。
target_include_directories(XuMouAsciiAndroid PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src)

# 链接 Qt 模块：Widgets 隐含 Core/Gui，Multimedia 需要显式写上。
target_link_libraries(XuMouAsciiAndroid PRIVATE Qt6::Widgets Qt6::Multimedia)

# Android 上 Qt 预编译库用的是 c++_shared（libc++ 动态库），Qt 的 toolchain 在
# 链接行里没有自动补 -lc++_shared，导致 operator new/__cxa_begin_catch 等符号未定义，
# 这里显式补上；桌面构建不会走这条分支。
if (ANDROID)
    target_link_libraries(XuMouAsciiAndroid PRIVATE "-lc++_shared")
endif ()

# -----------------------------------------------------------------------------
# Android 打包相关的目标属性（桌面构建时这些属性会被 Qt 忽略）
# -----------------------------------------------------------------------------
set_target_properties(XuMouAsciiAndroid PROPERTIES
        # 自定义打包目录：里面的 AndroidManifest.xml / build.gradle / res / java 源码
        # 会被 androiddeployqt 合并进最终的 Gradle 工程。
        QT_ANDROID_PACKAGE_SOURCE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/android"
        # 应用的 Java 包名，决定 APK 的 applicationId 与 Java 类前缀。
        QT_ANDROID_PACKAGE_NAME "com.xumou.ascii"
        # APK 里显示的版本名（用户在“应用信息”里看到的版本号字符串）。
        QT_ANDROID_VERSION_NAME "6.0"
        # APK 的内部版本号，必须随每次发布递增，否则无法覆盖安装。
        QT_ANDROID_VERSION_CODE "6"
        # 最低系统版本：需求指定 API 28（Android 9）。
        QT_ANDROID_MIN_SDK_VERSION "28"
        # 目标系统版本：与 SDK 中已安装的 platform 保持一致，避免 Gradle 找不到依赖。
        QT_ANDROID_TARGET_SDK_VERSION "28"
)
