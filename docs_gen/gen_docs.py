# -*- coding: utf-8 -*-
"""
徐某 ASCII 项目多版本文档生成器。

为 23 个版本分别生成 7 种语言（中/英/日/法/韩/德/俄）的
README.<lang>.md、README.<lang>.docx、README.<lang>.ppt。

设计原则：
  * 内容全部来自各版本真实实现/构建命令/产物（运行时扫描磁盘，避免吹牛）；
  * 同一个模板 + 每版本元数据，保证 7 种语言结构一致、内容完整；
  * 图片使用真实字符画样例 + 版本图标，docx/ppt 图文并茂；
  * 只生成文档，不修改源码与产物。
"""
import os
import glob
import shutil
from datetime import date

from docx import Document
from docx.shared import Inches, Pt, RGBColor
from docx.enum.text import WD_ALIGN_PARAGRAPH
from pptx import Presentation
from pptx.util import Inches as PInches, Pt as PPt
from PIL import Image

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SAMPLE = os.path.join(ROOT, "python-render.png")

# ---------------------------------------------------------------------------
# 版本元数据：key=目录名；tech=技术栈；kind=desktop/web/android/server；
# modules=[(文件/模块, 角色键, 中文职责)]；build=构建命令；run=运行命令；
# verify=零依赖验证步骤；notes=已知限制/说明。
# ---------------------------------------------------------------------------
V = [
    dict(key="python-tk", title="Python + tkinter 桌面版", tech="Python 3.14、tkinter、NumPy、Pillow、PyInstaller",
         kind="desktop",
         modules=[("src/xu_ascii.py", "engine", "图集解码、亮度查表、4×8 字符格渲染、TXT"),
                  ("src/xu_atlas_data.py", "atlas", "内嵌 3391 字节图集"),
                  ("src/xu_ffmpeg.py", "media", "ffmpeg 定位/探测/播放引擎/导出与长视频校验"),
                  ("src/xu_app.py", "ui", "tkinter 主窗口、画布、控制面板、导出对话框"),
                  ("src/main.py", "cli", "GUI 入口与 5 个命令行子命令")],
         build=r"python -m venv .venv; .venv\Scripts\pip install numpy pillow tkinterdnd2 pyinstaller; .venv\Scripts\pyinstaller --onedir --windowed --name XyxAsciiPython --paths src src\main.py; python ..\shared\pack_sfx.py --folder dist\XyxAsciiPython --entry XyxAsciiPython.exe --output dist_app\XyxAsciiPython_App.exe --icon assets\App.ico",
         run=r".venv\Scripts\python src\main.py",
         verify="运行 dist_app\\XyxAsciiPython_App.exe --selftest（退出码 0），首次会在同级解压出 XyxAsciiPython_App_runtime 文件夹。",
         notes="单文件采用“自解压壳 + 运行时”方案：所有内容只释放到 exe 同级 _runtime 目录，运行结束不写系统目录。"),
    dict(key="qt-cpp", title="Qt 6 C++ 桌面版（Qt Creator 工程）", tech="C++17、Qt 6.9.2 Widgets、静态链接、MinGW 13.1",
         kind="desktop",
         modules=[("src/xuascii.cpp", "engine", "渲染引擎（逐像素对齐原版算法）"),
                  ("src/atlas_blob.h", "atlas", "内嵌图集字节数组"),
                  ("src/xumedia.cpp", "media", "ffmpeg 定位、探测、播放引擎"),
                  ("src/xuexport.cpp", "export", "双进程导出、帧数/时长校验、原子改名"),
                  ("src/xumainwindow.cpp", "ui", "主窗口、画布、面板、进度"),
                  ("src/xuexportdialog.cpp", "ui", "导出参数对话框"),
                  ("src/main.cpp", "cli", "GUI 与命令行入口")],
         build=r"C:\Qt2025\6.9.2\mingw_static\bin\qmake.exe XyxAsciiQt.pro -o build\Makefile; C:\Qt2025\Tools\mingw1310_64\bin\mingw32-make.exe -j8; copy build\XyxAsciiQt.exe deploy\ ; python ..\shared\pack_sfx.py --folder deploy --entry XyxAsciiQt.exe --output dist_app\XyxAsciiQt_App.exe --icon assets\App.ico",
         run=r"dist\XyxAsciiQt.exe",
         verify="dist_app\\XyxAsciiQt_App.exe --selftest 退出码 0；解压目录 XyxAsciiQt_App_runtime 内含 exe 与 ffmpeg。",
         notes="Qt 静态链接，exe 本身零 DLL；ffmpeg 随自解压包分发，仍只释放到 exe 同级目录。"),
    dict(key="csharp-winforms", title="C# .NET WinForms 桌面版", tech="C# 12、.NET 8 Windows、WinForms、单文件发布",
         kind="desktop",
         modules=[("src/Engine/XuMouAsciiEngine.cs", "engine", "图集解码、三角滤波缩放、字符格渲染、TXT"),
                  ("src/Media/FfmpegTools.cs", "media", "ffmpeg 定位与子进程封装"),
                  ("src/Media/MediaProbe.cs", "media", "ffprobe JSON + ffmpeg -i 兜底、编码器实测"),
                  ("src/Media/PlaybackEngine.cs", "playback", "rawvideo 解码线程 + ffplay 音频"),
                  ("src/Export/VideoExporter.cs", "export", "导出流水线与长视频修复"),
                  ("src/MainForm.cs", "ui", "主窗口、画布、面板、拖拽、快捷键"),
                  ("src/Ui/ExportDialog.cs", "ui", "导出参数与进度对话框"),
                  ("src/Program.cs", "cli", "入口与命令行")],
         build=r"dotnet publish src\XuMouAscii.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true; python ..\shared\pack_sfx.py --folder publish --entry XuMouAscii.exe --output dist_app\XuMouAscii_App.exe --icon assets\App.ico",
         run=r"dist\XuMouAscii.exe",
         verify="dist_app\\XuMouAscii_App.exe --selftest 退出码 0（输出写入解压目录 console.log）。",
         notes="自包含 .NET 运行时；截图/渲染与 Python 参考实现误差 <1/255。"),
    dict(key="java-swing", title="Java Swing 桌面版", tech="Java 19、Swing、jlink 运行时、C 启动器、自解压壳",
         kind="desktop",
         modules=[("src/xumou/ascii/XuMouAsciiEngine.java", "engine", "图集/亮度/缩放/渲染/TXT"),
                  ("src/xumou/ascii/FFmpegTools.java", "media", "定位、探测、编码器实测"),
                  ("src/xumou/ascii/PlaybackEngine.java", "playback", "解码线程 + ffplay"),
                  ("src/xumou/ascii/VideoExporter.java", "export", "导出与长视频校验"),
                  ("src/xumou/ascii/MainWindow.java", "ui", "主窗口、画布、面板、拖拽"),
                  ("src/xumou/ascii/ExportDialog.java", "ui", "导出对话框"),
                  ("src/xumou/ascii/Main.java", "cli", "入口与命令行")],
         build=r"C:\Java2025\jdk-19.0.2\bin\javac.exe -encoding UTF-8 -d classes (源文件列表); C:\Java2025\jdk-19.0.2\bin\jar.exe --create --file app.jar --main-class xumou.ascii.Main -C classes .; jlink --add-modules java.desktop --output runtime; gcc -O2 -s -municode -mwindows native\launcher.c -o dist\xumou-launcher.exe; python ..\shared\pack_sfx.py --folder dist_pack --entry xumou-launcher.exe --output dist_app\XyxAsciiJava_App.exe --icon assets\App.ico",
         run=r"dist_app\XyxAsciiJava_App.exe",
         verify="自解压后运行 XyxAsciiJava_App_runtime\\xumou-launcher.exe --selftest，退出码 0。",
         notes="jlink 运行时约 40MB；App2 图标版本同样提供。"),
    dict(key="cpp-win32-vs", title="C++17 Win32 桌面版（VS/MinGW 双构建）",
         tech="C++17、Win32 API、GDI+、MinGW 静态链接、VS2022 工程",
         kind="desktop",
         modules=[("src/Engine/XuAsciiEngine.cpp", "engine", "渲染引擎"),
                  ("src/Media/XuFfmpeg.cpp", "media", "定位/探测/编码器实测"),
                  ("src/Media/XuPlayback.cpp", "playback", "解码线程 + ffplay"),
                  ("src/Export/XuExport.cpp", "export", "导出与长视频修复"),
                  ("src/Ui/XuMainWindow.cpp", "ui", "窗口、画布、控件"),
                  ("src/Ui/XuExportDialog.cpp", "ui", "导出对话框"),
                  ("src/Main/main.cpp", "cli", "入口与命令行")],
         build=r"powershell -ExecutionPolicy Bypass -File .\build.ps1",
         run=r"dist\XyxAsciiWin32.exe",
         verify="dist_app\\XyxAsciiWin32_App.exe --selftest 退出码 0；VS2022 可打开 XyxAsciiWin32.sln 直接编译。",
         notes="exe 仅 0.82MB，静态链接；所有图片读写用系统 GDI+。"),
    dict(key="c-win32", title="纯 C Win32 桌面版", tech="C99、Win32 API、GDI+ flat API、MinGW 静态链接",
         kind="desktop",
         modules=[("src/xu_engine.c", "engine", "渲染引擎"),
                  ("src/xu_media.c", "media", "ffmpeg 定位、管道、GDI+ 读写图"),
                  ("src/xu_export.c", "export", "导出与长视频校验"),
                  ("src/xu_ui.c", "ui", "窗口/菜单/画布/控件/对话框"),
                  ("src/xu_cli.c", "cli", "命令行与自检"),
                  ("src/main.c", "cli", "入口")],
         build=r"powershell -ExecutionPolicy Bypass -File .\build.ps1",
         run=r"dist\c-win32.exe",
         verify="dist_app\\c-win32_App.exe --selftest 退出码 0。",
         notes="exe 约 641KB；无 C++ 运行时依赖。"),
    dict(key="vb-desktop", title="Visual Basic .NET 桌面版", tech="VB.NET、.NET 8 WinForms、单文件发布",
         kind="desktop",
         modules=[("src/Engine/XuMouAsciiEngine.vb", "engine", "渲染引擎"),
                  ("src/Media/FfmpegTools.vb", "media", "工具定位"),
                  ("src/Media/MediaProbe.vb", "media", "媒体探测"),
                  ("src/Media/PlaybackEngine.vb", "playback", "解码 + 音频"),
                  ("src/Export/VideoExporter.vb", "export", "导出与长视频修复"),
                  ("src/MainForm.vb", "ui", "主窗口与拖拽"),
                  ("src/Ui/ExportDialog.vb", "ui", "导出对话框"),
                  ("src/Program.vb", "cli", "入口与命令行")],
         build=r"dotnet publish src\XuMouAscii.vbproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true; python ..\shared\pack_sfx.py --folder publish --entry XuMouAscii.exe --output dist_app\XuMouAsciiVb_App.exe --icon assets\App.ico",
         run=r"dist\XuMouAscii.exe",
         verify="dist_app\\XuMouAsciiVb_App.exe --selftest 退出码 0。",
         notes="与 C# 版同算法、同产物结构，验证 vb 编译链。"),
    dict(key="kotlin-desktop", title="Kotlin/JVM Swing 桌面版", tech="Kotlin 2.0、Swing、jlink、C 启动器、自解压壳",
         kind="desktop",
         modules=[("src/XuMouAsciiEngine.kt", "engine", "渲染引擎"),
                  ("src/FFmpegTools.kt", "media", "工具定位与探测"),
                  ("src/PlaybackEngine.kt", "playback", "解码 + 音频"),
                  ("src/VideoExporter.kt", "export", "导出与长视频修复"),
                  ("src/MainWindow.kt", "ui", "主窗口"),
                  ("src/ExportDialog.kt", "ui", "导出对话框"),
                  ("src/Main.kt", "cli", "入口与命令行")],
         build=r"runtime\kotlinc\bin\kotlinc.bat src\*.kt -include-runtime -d app.jar; jlink --add-modules java.desktop --output runtime\jre; gcc -O2 -s -municode -mwindows native\launcher.c -o dist\xumou-launcher.exe; python ..\shared\pack_sfx.py --folder dist_pack --entry xumou-launcher.exe --output dist_app\XyxAsciiKotlin_App.exe --icon assets\App.ico",
         run=r"dist_app\XyxAsciiKotlin_App.exe",
         verify="解压目录内启动器 --selftest 退出码 0；与 java-swing 同图输出 MD5 相同。",
         notes="Kotlin 编译器已下载到 runtime/kotlinc，断网可重建。"),
    dict(key="go-desktop", title="Go Win32 桌面版", tech="Go 1.23、syscall 直调 user32/gdi32、零 cgo、单 exe",
         kind="desktop",
         modules=[("src/gui.go", "ui", "窗口/菜单/控件/画布"),
                  ("src/ascii.go", "engine", "渲染引擎"),
                  ("src/ffmpeg.go", "media", "定位/探测/导出"),
                  ("src/playback.go", "playback", "解码线程"),
                  ("src/cli.go", "cli", "命令行与自检"),
                  ("src/main.go", "cli", "入口")],
         build=r"runtime\go\bin\go.exe build -ldflags \"-s -w -H=windowsgui\" -o dist\XyxAsciiGo.exe .\src; python ..\shared\pack_sfx.py --folder deploy --entry XyxAsciiGo.exe --output dist_app\XyxAsciiGo_App.exe --icon assets\App.ico",
         run=r"dist\XyxAsciiGo.exe",
         verify="dist_app\\XyxAsciiGo_App.exe 解压后运行内部 exe --selftest 退出码 0。",
         notes="Go 运行时已下载到 runtime/go，零第三方依赖。"),
    dict(key="rust-desktop", title="Rust Win32 桌面版", tech="Rust 1.x、Win32/GDI+ 裸 FFI、零 crate、单 exe",
         kind="desktop",
         modules=[("src/engine.rs", "engine", "渲染引擎"),
                  ("src/ffi.rs", "media", "Win32/GDI+ 声明与工具"),
                  ("src/media.rs", "media", "ffmpeg 定位/探测"),
                  ("src/export.rs", "export", "导出与长视频修复"),
                  ("src/player.rs", "playback", "解码线程"),
                  ("src/gui.rs", "ui", "窗口/控件/对话框"),
                  ("src/cli.rs", "cli", "命令行")],
         build=r"cargo build --release; python ..\shared\pack_sfx.py --folder deploy --entry xu-ascii.exe --output dist_app\xu-ascii_App.exe --icon assets\App.ico",
         run=r"dist\xu-ascii.exe",
         verify="dist_app\\xu-ascii_App.exe 解压后运行内部 exe --selftest 退出码 0；与 c-win32 输出逐像素一致。",
         notes="手写 PNG 编码器，无第三方 crate。"),
    dict(key="ruby-desktop", title="Ruby + Tk 桌面版", tech="Ruby 3.3、Tcl/Tk 8.6、项目内运行时、自解压壳",
         kind="desktop",
         modules=[("src/xu_ascii.rb", "engine", "渲染引擎与 PNG 编码"),
                  ("src/xu_ffmpeg.rb", "media", "定位/探测/导出"),
                  ("src/xu_app.rb", "ui", "Tk 界面"),
                  ("src/xu_dnd.rb", "ui", "Windows 拖放"),
                  ("src/main.rb", "cli", "入口与命令行")],
         build=r"powershell -ExecutionPolicy Bypass -File .\build.ps1",
         run=r"runtime\ruby\bin\ruby.exe src\main.rb",
         verify="dist_app\\XyxAsciiRuby_App.exe 解压后运行 launcher.exe --selftest 退出码 0。",
         notes="Ruby 运行时与 Tk 全部在项目内，目标机无需安装 Ruby。"),
    dict(key="r-desktop", title="R + tcltk 桌面版", tech="R 4.6、tcltk、项目内 R 运行时、自解压壳",
         kind="desktop",
         modules=[("src/xu_ascii.R", "engine", "渲染引擎"),
                  ("src/xu_atlas.R", "atlas", "纯 R base64 解码与图集"),
                  ("src/xu_ffmpeg.R", "media", "定位/探测/导出/播放"),
                  ("src/xu_app.R", "ui", "tcltk 界面"),
                  ("src/main.R", "cli", "入口与命令行")],
         build=r"powershell -ExecutionPolicy Bypass -File .\build.ps1",
         run=r"runtime\R\bin\Rscript.exe src\main.R",
         verify="dist_app\\XyxAsciiR_App.exe 解压后运行 launcher.exe --selftest 退出码 0。",
         notes="只用 base/recommended 包；R 运行时在项目内。"),
    dict(key="asm-desktop", title="x86-64 汇编桌面版", tech="GAS 汇编、Win32 API、GDI+、中文汇编宏、静态链接",
         kind="desktop",
         modules=[("src/xu_main.S", "cli", "入口/WinMain"),
                  ("src/xu_ui.S", "ui", "窗口/菜单/画布/控件/对话框"),
                  ("src/xu_engine.S", "engine", "渲染引擎"),
                  ("src/xu_media.S", "media", "进程/管道/探测"),
                  ("src/xu_export.S", "export", "导出与长视频校验"),
                  ("src/xu_cli.S", "cli", "命令行与自检"),
                  ("src/xu_cn.inc", "atlas", "中文汇编宏（函数/循环/如果…）")],
         build=r"powershell -ExecutionPolicy Bypass -File .\build.ps1",
         run=r"dist\xu_ascii_asm.exe",
         verify="dist_app\\xu_ascii_asm_App.exe 解压后运行内部 exe --selftest 退出码 0。",
         notes="核心窗口过程、渲染循环、管道控制全部汇编实现，无 C/C++ 业务代码。"),
    dict(key="cangjie-desktop", title="仓颉 Cangjie 桌面版", tech="Cangjie 1.2.1、Win32 FFI、静态链接",
         kind="desktop",
         modules=[("src/main.cj", "cli", "入口与命令行"),
                  ("src/xu_gui.cj", "ui", "窗口/画布/控件"),
                  ("src/xu_dialog.cj", "ui", "导出对话框"),
                  ("src/xu_win32.cj", "media", "Win32 FFI 声明"),
                  ("src/xu_ffmpeg.cj", "media", "定位/探测"),
                  ("src/xu_export.cj", "export", "导出与长视频校验"),
                  ("src/xu_ascii.cj", "engine", "渲染引擎"),
                  ("src/xu_png.cj", "atlas", "PNG 编码")],
         build=r"runtime\cangjie\bin\cjc.exe src\*.cj -o dist\xu_ascii_cangjie.exe -O2 -s --static --static-std --link-options \"-luser32 -lgdi32 -lcomdlg32 -lshell32 -static\"; python ..\shared\pack_sfx.py --folder dist_pack --entry xu_ascii_cangjie.exe --output dist_app\xu_ascii_cangjie_single.exe --icon assets\App.ico",
         run=r"dist\xu_ascii_cangjie.exe",
         verify="dist_app\\xu_ascii_cangjie_single.exe 解压后运行 --selftest 退出码 0。",
         notes="仓颉 SDK 1.2.1 已下载到 runtime/cangjie；程序 3.8MB，仅依赖系统 DLL。"),
    dict(key="node-desktop", title="Node.js Electron 桌面版", tech="Node 24、Electron 33、electron-builder portable",
         kind="desktop",
         modules=[("src/main.js", "cli", "主进程/窗口/IPC/命令行"),
                  ("src/ascii.js", "engine", "渲染引擎"),
                  ("src/ffmpeg.js", "media", "定位/探测/导出"),
                  ("src/playback.js", "playback", "解码 + 音频"),
                  ("src/renderer/app.js", "ui", "界面与画布"),
                  ("src/cli.js", "cli", "命令行与自检")],
         build=r"npm install; npx electron-builder --win portable --config electron-builder-app.json; npx electron-builder --win portable --config electron-builder-app2.json",
         run=r"dist_app\XuMouAsciiVideo-6.3.0-App.exe",
         verify="portable exe --selftest 退出码 0（日志在 %APPDATA%\\xu-ascii-video-desktop\\output\\cli.log）。",
         notes="Electron 运行时已打包；ffmpeg 在 resources/ffmpeg 内。"),
    dict(key="node-web-js", title="Node.js 网页版（原生 JS）", tech="Node 24 原生 http、原生 JS、Canvas、零第三方依赖",
         kind="web", port=17321,
         modules=[("src/server.js", "server", "HTTP 路由/上传/帧流/导出/下载"),
                  ("src/ffmpeg.js", "media", "定位/探测/导出/长视频校验"),
                  ("src/ascii.js", "engine", "服务端渲染引擎"),
                  ("src/playback.js", "playback", "实时解码与最新帧"),
                  ("src/public/app.js", "ui", "前端 Canvas 与控制面板")],
         build=r"node --check src\server.js; node src\server.js",
         run=r"node src\server.js  （http://127.0.0.1:17321/）",
         verify="启动后 GET / 返回 200；/api/probe 能读示例视频；导出 4s+1s 音频得到 4s 文件。",
         notes="监听 0.0.0.0:17321（非常用端口）；零 npm 依赖。"),
    dict(key="node-web-vue", title="Node.js 网页版（Vue3）", tech="Node 24、Vue 3.5（本地 vendor）、Canvas",
         kind="web", port=17322,
         modules=[("src/server/server.js", "server", "HTTP 服务与 API"),
                  ("src/server/ffmpeg.js", "media", "ffmpeg 管道与校验"),
                  ("src/server/engine.js", "engine", "服务端渲染"),
                  ("src/server/jobs.js", "export", "导出任务/进度/取消"),
                  ("src/web/app.js", "ui", "Vue3 应用与画布"),
                  ("src/web/vendor/vue.global.prod.js", "ui", "本地 Vue 运行时")],
         build=r"powershell -ExecutionPolicy Bypass -File .\build.ps1; node src\server\server.js",
         run=r"node src\server\server.js  （http://127.0.0.1:17322/）",
         verify="GET / 200；前后端渲染逐字节一致；导出 4s 视频得到 4.00s。",
         notes="监听 0.0.0.0:17322；Vue 运行时已下载到项目内，断网可用。"),
    dict(key="php-web", title="PHP 网页版", tech="PHP 8.3（项目内运行时）、内置服务器、Canvas",
         kind="web", port=17323,
         modules=[("src/XuAsciiRenderer.php", "engine", "渲染引擎"),
                  ("src/XuFfmpeg.php", "media", "定位/探测/导出"),
                  ("src/XuPlayer.php", "playback", "播放会话"),
                  ("src/XuApi.php", "server", "REST API"),
                  ("src/XuExporter.php", "export", "导出与长视频校验"),
                  ("public/assets/app.js", "ui", "前端画布")],
         build=r"runtime\php\php.exe -l src\XuApi.php; runtime\php\php.exe -S 0.0.0.0:17323 -t public public\router.php",
         run=r"runtime\php\php.exe -S 0.0.0.0:17323 -t public public\router.php  （http://127.0.0.1:17323/）",
         verify="GET / 200；/api/probe 正常；导出 4s+1s 音频为 4.00s。",
         notes="监听 0.0.0.0:17323；PHP 运行时在项目内。"),
    dict(key="jsp-mvc", title="JSP MVC 网页版", tech="JSP + Servlet、Tomcat 9（项目内）、MVC 分层",
         kind="web", port=17324,
         modules=[("src/com/xumou/xuascii/XuMouAsciiEngine.java", "engine", "渲染引擎"),
                  ("src/com/xumou/xuascii/VideoExporter.java", "export", "导出与长视频校验"),
                  ("src/com/xumou/xuascii/FfmpegTools.java", "media", "定位/探测"),
                  ("src/com/xumou/xuascii/web/*Servlet.java", "server", "16 个控制器"),
                  ("webapp/*.jsp + WEB-INF/views/*.jsp", "ui", "22 个 JSP 视图")],
         build=r"powershell -ExecutionPolicy Bypass -File .\build.ps1; powershell -ExecutionPolicy Bypass -File .\start.ps1",
         run=r"start.ps1  （http://127.0.0.1:17324/）",
         verify="curl 首页 200；/api/probe 正常；导出 4s+1s 音频为 4.00s。",
         notes="监听 0.0.0.0:17324；JSP 文件 22 个，符合“jsp 多一点”要求。"),
    dict(key="javaee-mvc", title="JavaEE MVC 网页版（无 JSP）", tech="Servlet、自研模板引擎、Tomcat 9（项目内）",
         kind="web", port=17325,
         modules=[("src/xu/web/XuMouAsciiEngine.java", "engine", "渲染引擎"),
                  ("src/xu/web/FFmpegTools.java", "media", "定位/探测"),
                  ("src/xu/web/VideoExporter.java", "export", "导出与长视频校验"),
                  ("src/xu/web/ApiServlet.java", "server", "REST API"),
                  ("src/xu/web/TemplateEngine.java", "ui", "HTML 模板渲染"),
                  ("web/templates/index.html", "ui", "唯一视图模板")],
         build=r"powershell -ExecutionPolicy Bypass -File .\build.ps1; powershell -ExecutionPolicy Bypass -File .\start.ps1",
         run=r"start.ps1  （http://127.0.0.1:17325/xu/）",
         verify="curl 首页 200；全项目 0 个 .jsp；导出 4s 视频为 4.00s。",
         notes="监听 0.0.0.0:17325；纯 Servlet + 模板，无任何 JSP 文件。"),
    dict(key="wechat-miniprogram", title="微信小程序", tech="微信小程序原生、Canvas 2D、Node 导出服务",
         kind="web", port=17326,
         modules=[("pages/index/index.js", "ui", "页面逻辑与画布"),
                  ("utils/ascii.js", "engine", "前端渲染引擎"),
                  ("utils/ffmpeg-service.js", "server", "导出服务客户端"),
                  ("server/server.js", "server", "独立 Node 导出服务 0.0.0.0:17326")],
         build=r"node --check server\server.js; node server\server.js",
         run=r"微信开发者工具导入本目录；服务端 node server\server.js（127.0.0.1:17326）",
         verify="服务端 /api/health 正常；4s+1s 音频导出为 4.00s；同名生成 _1。",
         notes="小程序不能本地跑 ffmpeg，导出由项目内 Node 服务完成；真机需配置合法域名。"),
    dict(key="android-java", title="Android 原生 Java 版（API 28）",
         tech="Java、Android SDK 28/34、MediaCodec、MediaMuxer、Gradle",
         kind="android",
         modules=[("app/src/main/java/com/xumou/ascii/MainActivity.java", "ui", "界面与交互"),
                  (".../XuMouAsciiEngine.java", "engine", "渲染引擎"),
                  (".../VideoFrameReader.java", "playback", "MediaCodec 解码"),
                  (".../AudioTrackPlayer.java", "playback", "音频播放"),
                  (".../VideoExporter.java", "export", "MediaCodec+MediaMuxer 导出"),
                  (".../EglDrawer.java", "export", "EGL 绘制"),
                  (".../AtlasData.java", "atlas", "内嵌图集")],
         build=r"cd android-java; .\gradlew.bat assembleDebug assembleRelease; apksigner sign --ks keystore\xumou-release.jks --ks-pass pass:xumou123 dist\release.apk",
         run=r"adb install -r dist_app\XyxAsciiAndroid-release.apk",
         verify="apksigner verify 通过（v2+v3，有效期 365000 天）；aapt dump badging 显示包名/图标/启动 Activity。",
         notes="debug 与 release（1000 年签名）各一份；无真机/模拟器，结构验证通过。"),
    dict(key="android-qt", title="Android Qt C++ 版", tech="Qt 6.9.2 Android、C++、JNI、MediaCodec、Gradle",
         kind="android",
         modules=[("src/xu_renderer.cpp", "engine", "渲染引擎"),
                  ("src/xu_player.cpp", "playback", "QMediaPlayer + QVideoSink"),
                  ("src/xu_jni.cpp", "media", "JNI 桥"),
                  ("src/xu_export_worker.cpp", "export", "导出与长视频校验"),
                  ("android/src/com/xumou/ascii/XuMp4Encoder.java", "export", "MediaCodec 编码"),
                  ("src/xu_main_window.cpp", "ui", "主界面")],
         build=r"cmake -S . -B build\android-arm64-release -G Ninja -DCMAKE_TOOLCHAIN_FILE=C:/Qt2025/6.9.2/android_arm64_v8a/lib/cmake/Qt6/qt.toolchain.cmake -DCMAKE_PREFIX_PATH=C:/Qt2025/6.9.2/android_arm64_v8a; cmake --build build\android-arm64-release",
         run=r"adb install -r dist_app\XuMouAscii-Android-arm64-release.apk",
         verify="APK 52MB，apksigner verify 通过（v3，RSA4096，365000 天），aapt badging 正常，arm64-v8a 原生库已打包。",
         notes="Qt Android kit + NDK r27c；debug/release 均签名。"),
]

LANG_NAMES = {
    "zh": "中文", "en": "English", "ja": "日本語", "fr": "Français",
    "ko": "한국어", "de": "Deutsch", "ru": "Русский",
}

T = {
    "zh": dict(
        title="徐某 ASCII 字符视频渲染器",
        subtitle="全平台重写版 · {tech}",
        intro="本项目是原 Qt 工程 task6_3 的完整重写：把视频/图片逐帧转换为彩色 ASCII 字符画，支持实时播放、保存图片、导出 TXT，以及通过随包 ffmpeg 导出整段字符视频。所有版本共用同一份 95 字符 4×8 图集与同一套算法，跨语言输出逐像素一致。",
        features_title="功能清单",
        features=["打开/拖入视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v…）或图片（bmp/png/jpg/gif/webp）并实时转换。",
                  "字符画播放 / 暂停 / 停止，原声输出，音量 0~100 可调。",
                  "字符列数 10~800（默认 300），字符格固定 4×8，画面比例始终不变。",
                  "刷新帧率 1~60 fps（默认 24）；背景颜色填充开关。",
                  "保存当前字符画 PNG/JPEG；导出当前画面 TXT。",
                  "导出整段字符视频：H.264/HEVC、MP4/MKV、质量三档、NVENC/QSV/AMF 自动回退 CPU、保留音频、进度与取消。",
                  "长视频修复：音频补静音后按视频长度收尾；帧数与时长双重校验，残缺文件绝不报“已完成”。",
                  "同名导出自动追加 _1/_2，绝不覆盖旧文件；临时文件原子改名。",
                  "拖拽打开、快捷键（Ctrl+O/S/E/T、空格、Ctrl+Q）、关于对话框，全部界面署名“徐某”。"],
        modules_title="模块与调用关系",
        module_col=["模块 / 文件", "角色", "职责"],
        roles={"engine": "渲染引擎", "atlas": "图集/数据", "media": "媒体/ffmpeg", "playback": "播放",
               "export": "导出", "ui": "界面", "cli": "入口/命令行", "server": "服务端"},
        chain="调用关系：界面(ui) → 播放引擎(playback) → 媒体层(media) → 随包 ffmpeg；界面(ui) → 导出(export) → 渲染引擎(engine) → ffmpeg 双管道；命令行(cli) → 引擎/导出。所有路径最终共用同一份图集与渲染函数。",
        build_title="依赖获取与构建（Release / 静态运行时）",
        build_note="依赖说明：ffmpeg/ffprobe/ffplay 使用 FFmpeg n9.0.2 兼容构建（gyan.dev 或项目内 shared/ffmpeg/bin），已随每个版本放在 ffmpeg/ 目录；目标机器无需安装任何软件。",
        build_cmd="构建命令（本项目实际验证通过）：",
        run_title="运行与零依赖验证",
        run_note="开发态运行：",
        verify_note="零依赖验证（断网 Windows 10/11 x64）：把 dist_app 中的单文件 exe 复制到全新机器任意目录，双击或执行 --selftest，退出码 0；首次运行只会在 exe 同级创建 <exe名>_runtime 文件夹。",
        longfix_title="长视频导出修复说明",
        longfix=["根因：原版使用裸 -shortest，输出在较短的音频流结束处被截断，ffmpeg 正常退出导致误报完成。",
                 "修复 1：音频加 -af apad 补静音，再由 -shortest 让视频长度决定输出长度。",
                 "修复 2：逐帧计数，实际帧数 < 期望(duration×fps)×0.98 时判为“导出中断”，删除残缺文件。",
                 "修复 3：导出完成后再用 ffprobe 复核时长（容差 1.5%），异常同样判失败。",
                 "修复 4：临时文件 + 原子改名；同名自动 _1/_2，绝不覆盖旧文件。",
                 "修复 5：取消/异常立即终止两个子进程并清理临时文件，64 位帧计数，流式处理不占内存。"],
        artifacts_title="发布产物",
        artifacts_note="下表为当前项目内真实存在的产物（文件大小以生成时为准）：",
        verify_steps_title="验证步骤（小白版）",
        verify_steps=["1. 找到 dist_app 目录，复制单文件 exe 到目标机器（无需安装任何运行库）。",
                      "2. 双击 exe 打开界面；拖入测试视频即可播放字符画。",
                      "3. 菜单“文件→导出字符视频”，选择输出路径后开始导出，进度条到 100% 即完成。",
                      "4. 命令行验证：exe --selftest，返回 0 表示自检全部通过。"],
        faq_title="常见问题（FAQ）",
        faq=[("提示找不到 ffmpeg？",
              "确认 exe 同级（或解压出的 _runtime）存在 ffmpeg/ffmpeg.exe；界面会自动定位，也可在导出窗口中手动指定。"),
             ("导出很久没结束？", "长视频按 24fps 逐帧渲染需要时间；进度条与帧数实时显示，可随时取消，取消不会留下半成品。"),
             ("导出的视频比源视频短？", "本版本已修复：会做帧数与时长双重校验，若仍异常会明确报“导出中断”，不会假装完成。"),
             ("能否在 Linux 运行？",
              "桌面版源码跨平台；本项目在 Windows 上完成编译验证，Linux 需用对应工具链重新编译，ffmpeg 使用系统或随包版本。")],
        limits_title="已知限制与说明",
        footer="文档由徐某生成 · 生成日期 {date} · 版本 {key}",
    ),
    "en": dict(
        title="XuMou ASCII Video Renderer",
        subtitle="Cross-platform rewrite · {tech}",
        intro="A complete rewrite of the original Qt project task6_3: converts every video/image frame into colored ASCII art, with real-time playback, PNG/TXT export, and full-video export through a bundled ffmpeg. All language versions share the same 95-glyph 4x8 atlas and algorithm, producing pixel-identical output.",
        features_title="Features",
        features=["Open or drag in video (mp4/avi/mkv/mov/wmv/flv/webm/m4v...) or images (bmp/png/jpg/gif/webp).",
                  "Play / pause / stop ASCII playback with original audio and 0-100 volume.",
                  "10-800 character columns (default 300), fixed 4x8 cells, aspect ratio always preserved.",
                  "Refresh rate 1-60 fps (default 24); optional background color fill.",
                  "Save the current ASCII frame as PNG/JPEG; export the current frame as TXT.",
                  "Export the whole video: H.264/HEVC, MP4/MKV, 3 quality levels, NVENC/QSV/AMF with CPU fallback, audio, progress and cancel.",
                  "Long-video fix: audio is padded, video length decides the end; frame-count and duration are verified, truncated files are never reported as complete.",
                  "Same-name exports are renamed to _1/_2, never overwriting; temporary file plus atomic rename.",
                  "Drag & drop, shortcuts (Ctrl+O/S/E/T, Space, Ctrl+Q), About dialog, signed by XuMou."],
        modules_title="Modules and call relations",
        module_col=["Module / file", "Role", "Responsibility"],
        roles={"engine": "Render engine", "atlas": "Atlas/data", "media": "Media/ffmpeg", "playback": "Playback",
               "export": "Export", "ui": "User interface", "cli": "Entry/CLI", "server": "Server"},
        chain="Call chain: UI -> playback -> media -> bundled ffmpeg; UI -> export -> render engine -> two ffmpeg pipes; CLI -> engine/export. Every path shares the same atlas and render functions.",
        build_title="Dependencies and build (Release / static runtime)",
        build_note="Dependencies: ffmpeg/ffprobe/ffplay use an FFmpeg n9.0.2 compatible build, shipped in each version's ffmpeg/ directory. The target machine needs nothing installed.",
        build_cmd="Verified build commands:",
        run_title="Run and zero-dependency verification",
        run_note="Run from source:",
        verify_note="Zero-dependency check (offline Windows 10/11 x64): copy the single-file exe from dist_app to any folder on a clean machine, run it with --selftest and expect exit code 0. Only a sibling <exe>_runtime folder is created on first run.",
        longfix_title="Long-video export fix",
        longfix=[
            "Root cause: the original used a bare -shortest, so output was cut at the shorter audio stream and ffmpeg still exited normally.",
            "Fix 1: add -af apad so audio is padded, then -shortest ends at the video length.",
            "Fix 2: count frames; if written < expected(duration x fps) x 0.98, fail as 'export interrupted' and delete the partial file.",
            "Fix 3: after encoding, re-probe the duration (1.5% tolerance) and fail on mismatch.",
            "Fix 4: write a temp file and atomically rename; same-name output becomes _1/_2, never overwriting.",
            "Fix 5: cancel/error kills both child processes and removes temp files; 64-bit counters and streaming keep memory flat."],
        artifacts_title="Release artifacts",
        artifacts_note="Artifacts actually present in the project (sizes as of generation):",
        verify_steps_title="Verification for beginners",
        verify_steps=[
            "1. Copy the single-file exe from dist_app to the target machine (no runtime installation needed).",
            "2. Double-click it and drag in a test video to see the ASCII playback.",
            "3. Use File -> Export ASCII Video, choose a path and wait for 100%.",
            "4. CLI check: run exe --selftest; exit code 0 means everything passed."],
        faq_title="FAQ",
        faq=[("ffmpeg not found?",
              "Make sure ffmpeg/ffmpeg.exe exists next to the exe or inside the extracted _runtime folder; you can also locate it manually in the export dialog."),
             ("Export takes long?",
              "Long videos are rendered frame by frame (24 fps); progress is shown and cancel always removes partial output."),
             ("Output shorter than source?",
              "This rewrite validates both frame count and duration; if anything is wrong it reports 'export interrupted' instead of claiming success."),
             ("Can it run on Linux?",
              "Desktop sources are portable; this build was verified on Windows. On Linux rebuild with the native toolchain and use a system/bundled ffmpeg.")],
        limits_title="Known limitations",
        footer="Generated for XuMou · {date} · version {key}",
    ),
    "ja": dict(
        title="徐某 ASCII 動画レンダラー",
        subtitle="全プラットフォーム書き直し · {tech}",
        intro="元の Qt プロジェクト task6_3 の完全な書き直しです。動画・画像の各フレームをカラー ASCII アートに変換し、リアルタイム再生、PNG/TXT 出力、同梱 ffmpeg による動画全体の出力に対応します。全言語版が同じ 95 文字・4×8 図集とアルゴリズムを共有し、ピクセル単位で一致します。",
        features_title="機能一覧",
        features=["動画（mp4/avi/mkv/mov/wmv/flv/webm/m4v…）や画像（bmp/png/jpg/gif/webp）を開く／ドラッグ＆ドロップ。",
                  "ASCII 再生／一時停止／停止、元音声、音量 0〜100。",
                  "文字列数 10〜800（既定 300）、文字セルは 4×8 固定、縦横比を維持。",
                  "更新フレームレート 1〜60 fps（既定 24）、背景色塗りつぶしの切替。",
                  "現在の ASCII 画を PNG/JPEG で保存、TXT で出力。",
                  "動画全体を出力：H.264/HEVC、MP4/MKV、品質 3 段階、NVENC/QSV/AMF から CPU へ自動フォールバック、音声、進捗とキャンセル。",
                  "長動画の修正：音声を無音で補間し動画長で終了、フレーム数と再生時間を二重検証、途中ファイルを「完了」と誤報告しない。",
                  "同名出力は _1/_2 を自動付与し上書きしない。一時ファイル＋原子的リネーム。",
                  "ドラッグ＆ドロップ、ショートカット（Ctrl+O/S/E/T、Space、Ctrl+Q）、About ダイアログ、作者「徐某」。"],
        modules_title="モジュールと呼び出し関係",
        module_col=["モジュール / ファイル", "役割", "責務"],
        roles={"engine": "描画エンジン", "atlas": "図集/データ", "media": "メディア/ffmpeg", "playback": "再生",
               "export": "出力", "ui": "画面", "cli": "入口/CLI", "server": "サーバー"},
        chain="呼び出し関係：UI → 再生 → メディア → 同梱 ffmpeg；UI → 出力 → 描画エンジン → ffmpeg 二重パイプ；CLI → エンジン/出力。すべて同じ図集と描画関数を共有します。",
        build_title="依存関係とビルド（Release / 静的ランタイム）",
        build_note="依存：ffmpeg/ffprobe/ffplay は FFmpeg n9.0.2 互換ビルドを各版の ffmpeg/ に同梱。ターゲット PC に何もインストール不要です。",
        build_cmd="実際に検証したビルドコマンド：",
        run_title="実行とゼロ依存検証",
        run_note="ソースから実行：",
        verify_note="ゼロ依存検証（オフライン Windows 10/11 x64）：dist_app の単一 exe を新しい PC の任意フォルダへコピーし、--selftest で終了コード 0 を確認。初回のみ exe と同じ場所に <exe名>_runtime を作成します。",
        longfix_title="長動画出力の修正",
        longfix=["原因：元版は裸の -shortest を使い、短い音声ストリームで出力が切れても ffmpeg は正常終了していました。",
                 "修正 1：-af apad で音声を補間し、-shortest で動画長を終了条件にします。",
                 "修正 2：フレーム数を数え、期待値(duration×fps)×0.98 未満なら「出力中断」として部分ファイルを削除。",
                 "修正 3：出力後に ffprobe で再生時間を再確認（許容 1.5%）。",
                 "修正 4：一時ファイル＋原子的リネーム、同名は _1/_2 で上書き禁止。",
                 "修正 5：キャンセル/異常時は二つの子プロセスを終了し一時ファイルを削除。64 ビット計数とストリーム処理で省メモリ。"],
        artifacts_title="配布物",
        artifacts_note="プロジェクトに実在する成果物（サイズは生成時点）：",
        verify_steps_title="初心者向け検証手順",
        verify_steps=["1. dist_app の単一 exe を対象 PC へコピー（ランタイム不要）。",
                      "2. ダブルクリックしてテスト動画をドラッグすると ASCII 再生が始まります。",
                      "3. ファイル→ASCII 動画を出力 で保存先を選び、100% まで待ちます。",
                      "4. コマンドライン：exe --selftest が 0 を返せば合格。"],
        faq_title="よくある質問",
        faq=[("ffmpeg が見つからない",
              "exe と同じ場所か解凍した _runtime に ffmpeg/ffmpeg.exe があるか確認。出力ダイアログで手動指定も可能。"),
             ("出力が長い",
              "長動画は 24fps で 1 フレームずつ描画します。進捗表示とキャンセルがあり、途中ファイルは残りません。"),
             ("出力が元より短い", "本版はフレーム数と時間を二重検証し、異常なら「出力中断」と明示します。"),
             ("Linux で動く？",
              "デスクトップ版のソースは移植可能です。本ビルドは Windows で検証済み。Linux ではネイティブツールチェーンで再ビルドしてください。")],
        limits_title="既知の制限",
        footer="徐某 作成 · {date} · バージョン {key}",
    ),
    "fr": dict(
        title="Rendu vidéo ASCII XuMou",
        subtitle="Réécriture multiplateforme · {tech}",
        intro="Réécriture complète du projet Qt task6_3 : conversion de chaque image vidéo en art ASCII couleur, lecture temps réel, export PNG/TXT et export vidéo complet via ffmpeg embarqué. Toutes les versions partagent le même atlas de 95 glyphes 4×8 et le même algorithme, avec une sortie identique au pixel près.",
        features_title="Fonctionnalités",
        features=[
            "Ouvrir ou glisser une vidéo (mp4/avi/mkv/mov/wmv/flv/webm/m4v…) ou une image (bmp/png/jpg/gif/webp).",
            "Lecture / pause / arrêt ASCII avec son d'origine et volume 0-100.",
            "10 à 800 colonnes (300 par défaut), cellules 4×8 fixes, proportions toujours conservées.",
            "Fréquence 1-60 fps (24 par défaut) ; remplissage de la couleur de fond optionnel.",
            "Enregistrer l'image ASCII en PNG/JPEG ; exporter l'image courante en TXT.",
            "Exporter toute la vidéo : H.264/HEVC, MP4/MKV, 3 qualités, NVENC/QSV/AMF avec repli CPU, audio, progression et annulation.",
            "Correctif longues vidéos : audio complété, la durée vidéo décide de la fin ; double vérification images/durée, jamais de faux « terminé ».",
            "Les exports de même nom deviennent _1/_2, jamais d'écrasement ; fichier temporaire puis renommage atomique.",
            "Glisser-déposer, raccourcis (Ctrl+O/S/E/T, Espace, Ctrl+Q), boîte À propos, signé XuMou."],
        modules_title="Modules et appels",
        module_col=["Module / fichier", "Rôle", "Responsabilité"],
        roles={"engine": "Moteur de rendu", "atlas": "Atlas/données", "media": "Média/ffmpeg", "playback": "Lecture",
               "export": "Export", "ui": "Interface", "cli": "Entrée/CLI", "server": "Serveur"},
        chain="Chaîne d'appels : interface → lecture → média → ffmpeg embarqué ; interface → export → moteur de rendu → double pipe ffmpeg ; CLI → moteur/export. Tous partagent le même atlas et les mêmes fonctions.",
        build_title="Dépendances et compilation (Release / runtime statique)",
        build_note="Dépendances : ffmpeg/ffprobe/ffplay sont une compilation compatible FFmpeg n9.0.2, fournie dans le dossier ffmpeg/ de chaque version. Rien à installer sur la machine cible.",
        build_cmd="Commandes de compilation vérifiées :",
        run_title="Exécution et vérification zéro dépendance",
        run_note="Exécution depuis les sources :",
        verify_note="Vérification hors ligne (Windows 10/11 x64) : copier l'exe unique de dist_app dans un dossier quelconque d'une machine vierge, lancer --selftest et obtenir le code 0. Seul un dossier frère <exe>_runtime est créé.",
        longfix_title="Correctif d'export des longues vidéos",
        longfix=[
            "Cause : l'original utilisait -shortest seul, la sortie était coupée à la piste audio plus courte alors que ffmpeg terminait normalement.",
            "Correctif 1 : -af apad complète l'audio, -shortest termine à la longueur vidéo.",
            "Correctif 2 : comptage des images ; si écrit < attendu(durée×fps)×0,98, échec « export interrompu » et suppression du fichier partiel.",
            "Correctif 3 : nouvelle sonde de durée après encodage (tolérance 1,5%).",
            "Correctif 4 : fichier temporaire + renommage atomique ; même nom devient _1/_2.",
            "Correctif 5 : annulation/erreur tue les deux processus et nettoie ; compteurs 64 bits et streaming."],
        artifacts_title="Artefacts de publication",
        artifacts_note="Artefacts réellement présents dans le projet (tailles à la génération) :",
        verify_steps_title="Vérification pour débutants",
        verify_steps=["1. Copier l'exe unique de dist_app sur la machine cible (aucun runtime requis).",
                      "2. Double-cliquer puis glisser une vidéo de test pour voir l'ASCII.",
                      "3. Fichier → Exporter la vidéo ASCII, choisir un chemin, attendre 100 %.",
                      "4. Ligne de commande : exe --selftest ; code 0 = tout est bon."],
        faq_title="FAQ",
        faq=[("ffmpeg introuvable ?",
              "Vérifier ffmpeg/ffmpeg.exe à côté de l'exe ou dans le dossier _runtime extrait ; sinon le localiser dans la boîte d'export."),
             ("Export très long ?",
              "Les longues vidéos sont rendues image par image (24 fps) ; progression affichée, annulation sans fichier partiel."),
             ("Sortie plus courte que la source ?",
              "Cette version vérifie images et durée ; en cas d'anomalie elle signale « export interrompu »."),
             ("Fonctionne sous Linux ?",
              "Les sources desktop sont portables ; ce build est vérifié sous Windows. Recompiler sous Linux avec la chaîne native.")],
        limits_title="Limites connues",
        footer="Généré pour XuMou · {date} · version {key}",
    ),
    "ko": dict(
        title="쉬모우(徐某) ASCII 영상 렌더러",
        subtitle="전 플랫폼 재작성 · {tech}",
        intro="원래 Qt 프로젝트 task6_3을 완전히 다시 작성한 것입니다. 모든 영상/이미지 프레임을 컬러 ASCII 아트로 변환하고 실시간 재생, PNG/TXT 내보내기, 내장 ffmpeg를 통한 전체 영상 내보내기를 지원합니다. 모든 언어 버전이 동일한 95문자 4×8 아틀라스와 알고리즘을 공유하여 픽셀 단위로 일치합니다.",
        features_title="기능 목록",
        features=["영상(mp4/avi/mkv/mov/wmv/flv/webm/m4v…) 또는 이미지(bmp/png/jpg/gif/webp) 열기/드래그.",
                  "ASCII 재생/일시정지/정지, 원음, 볼륨 0~100.", "문자 열 10~800(기본 300), 문자 셀 4×8 고정, 화면 비율 유지.",
                  "새로고침 1~60fps(기본 24), 배경색 채우기 옵션.", "현재 ASCII 화면을 PNG/JPEG로 저장, TXT로 내보내기.",
                  "전체 영상 내보내기: H.264/HEVC, MP4/MKV, 품질 3단계, NVENC/QSV/AMF→CPU 자동 대체, 오디오, 진행/취소.",
                  "긴 영상 수정: 오디오 무음 보충 후 영상 길이로 종료, 프레임/시간 이중 검증, 잘린 파일을 완료로 보고하지 않음.",
                  "같은 이름 내보내기는 _1/_2 자동 부여, 덮어쓰지 않음; 임시 파일+원자적 이름 변경.",
                  "드래그, 단축키(Ctrl+O/S/E/T, Space, Ctrl+Q), 정보 대화상자, 서명 徐某."],
        modules_title="모듈과 호출 관계",
        module_col=["모듈 / 파일", "역할", "책임"],
        roles={"engine": "렌더 엔진", "atlas": "아틀라스/데이터", "media": "미디어/ffmpeg", "playback": "재생",
               "export": "내보내기", "ui": "화면", "cli": "진입/CLI", "server": "서버"},
        chain="호출 관계: UI → 재생 → 미디어 → 내장 ffmpeg; UI → 내보내기 → 렌더 엔진 → ffmpeg 이중 파이프; CLI → 엔진/내보내기. 모두 동일한 아틀라스와 렌더 함수를 공유합니다.",
        build_title="의존성 및 빌드 (Release / 정적 런타임)",
        build_note="의존성: ffmpeg/ffprobe/ffplay는 FFmpeg n9.0.2 호환 빌드로 각 버전 ffmpeg/ 폴더에 포함됩니다. 대상 PC에는 아무것도 설치할 필요가 없습니다.",
        build_cmd="실제 검증된 빌드 명령:",
        run_title="실행 및 무의존성 검증",
        run_note="소스 실행:",
        verify_note="무의존성 검증(오프라인 Windows 10/11 x64): dist_app의 단일 exe를 새 PC 임의 폴더에 복사하고 --selftest 실행 시 종료 코드 0. 최초 실행 시 exe 옆에 <exe이름>_runtime 폴더만 생성됩니다.",
        longfix_title="긴 영상 내보내기 수정",
        longfix=["원인: 원본은 -shortest만 사용해 더 짧은 오디오에서 출력이 잘렸지만 ffmpeg는 정상 종료했습니다.",
                 "수정 1: -af apad로 오디오를 채우고 -shortest는 영상 길이에서 종료.",
                 "수정 2: 프레임 수를 세어 기대값(duration×fps)×0.98 미만이면 '내보내기 중단'으로 부분 파일 삭제.",
                 "수정 3: 인코딩 후 ffprobe로 길이 재확인(허용 1.5%).", "수정 4: 임시 파일+원자적 이름 변경, 같은 이름은 _1/_2로 덮어쓰기 금지.",
                 "수정 5: 취소/오류 시 두 자식 프로세스 종료 및 정리, 64비트 카운터와 스트리밍으로 메모리 절약."],
        artifacts_title="배포 산출물",
        artifacts_note="프로젝트에 실제 존재하는 산출물(생성 시점 크기):",
        verify_steps_title="초보자용 검증 절차",
        verify_steps=["1. dist_app의 단일 exe를 대상 PC로 복사(런타임 불필요).", "2. 더블클릭 후 테스트 영상을 드래그하면 ASCII 재생.",
                      "3. 파일 → ASCII 영상 내보내기, 경로 선택 후 100%까지 대기.", "4. 명령줄: exe --selftest, 종료 코드 0이면 통과."],
        faq_title="자주 묻는 질문",
        faq=[("ffmpeg를 찾을 수 없음", "exe 옆 또는 압축 해제된 _runtime 안에 ffmpeg/ffmpeg.exe가 있는지 확인. 내보내기 창에서 직접 지정 가능."),
             ("내보내기가 오래 걸림", "긴 영상은 24fps로 한 프레임씩 렌더링합니다. 진행 표시와 취소가 있으며 취소 시 부분 파일이 남지 않습니다."),
             ("출력이 원본보다 짧음", "이 버전은 프레임 수와 시간을 이중 검증하며 이상 시 '내보내기 중단'으로 명시합니다."),
             ("Linux에서 실행?", "데스크톱 소스는 이식 가능하지만 이 빌드는 Windows에서 검증되었습니다. Linux에서는 네이티브 툴체인으로 재빌드하세요.")],
        limits_title="알려진 제한",
        footer="徐某 생성 · {date} · 버전 {key}",
    ),
    "de": dict(
        title="XuMou ASCII-Videorenderer",
        subtitle="Plattformübergreifende Neuimplementierung · {tech}",
        intro="Vollständige Neuimplementierung des ursprünglichen Qt-Projekts task6_3: Jedes Video-/Bildframe wird in farbige ASCII-Kunst umgewandelt, mit Echtzeitwiedergabe, PNG/TXT-Export und vollständigem Videoexport über mitgeliefertes ffmpeg. Alle Sprachversionen nutzen denselben 95-Zeichen-4×8-Atlas und Algorithmus und liefern pixelidentische Ergebnisse.",
        features_title="Funktionen",
        features=[
            "Video (mp4/avi/mkv/mov/wmv/flv/webm/m4v…) oder Bild (bmp/png/jpg/gif/webp) öffnen bzw. hineinziehen.",
            "ASCII-Wiedergabe / Pause / Stopp mit Originalton und Lautstärke 0-100.",
            "10-800 Zeichenspalten (Standard 300), feste 4×8-Zellen, Seitenverhältnis bleibt erhalten.",
            "Bildrate 1-60 fps (Standard 24); optionale Hintergrundfüllung.",
            "Aktuelles ASCII-Bild als PNG/JPEG speichern; aktuelles Bild als TXT exportieren.",
            "Gesamtes Video exportieren: H.264/HEVC, MP4/MKV, 3 Qualitätsstufen, NVENC/QSV/AMF mit CPU-Fallback, Audio, Fortschritt und Abbruch.",
            "Langvideo-Fix: Audio wird aufgefüllt, die Videolänge bestimmt das Ende; Frame- und Dauerprüfung, abgeschnittene Dateien werden nie als fertig gemeldet.",
            "Gleichnamige Exporte werden zu _1/_2, nie überschrieben; Temp-Datei plus atomares Umbenennen.",
            "Drag & Drop, Tastenkürzel (Ctrl+O/S/E/T, Leertaste, Ctrl+Q), Info-Dialog, signiert von XuMou."],
        modules_title="Module und Aufrufbeziehungen",
        module_col=["Modul / Datei", "Rolle", "Aufgabe"],
        roles={"engine": "Render-Engine", "atlas": "Atlas/Daten", "media": "Medien/ffmpeg", "playback": "Wiedergabe",
               "export": "Export", "ui": "Oberfläche", "cli": "Einstieg/CLI", "server": "Server"},
        chain="Aufrufkette: UI → Wiedergabe → Medien → mitgeliefertes ffmpeg; UI → Export → Render-Engine → zwei ffmpeg-Pipes; CLI → Engine/Export. Alle Pfade teilen Atlas und Renderfunktionen.",
        build_title="Abhängigkeiten und Build (Release / statische Laufzeit)",
        build_note="Abhängigkeiten: ffmpeg/ffprobe/ffplay sind ein FFmpeg-n9.0.2-kompatibler Build im ffmpeg/-Ordner jeder Version. Auf dem Zielrechner ist nichts zu installieren.",
        build_cmd="Tatsächlich verifizierte Build-Befehle:",
        run_title="Ausführen und Null-Abhängigkeitsprüfung",
        run_note="Aus dem Quellcode starten:",
        verify_note="Offline-Prüfung (Windows 10/11 x64): die einzelne EXE aus dist_app in einen beliebigen Ordner eines sauberen Rechners kopieren, --selftest ausführen, Exitcode 0. Beim ersten Start entsteht nur ein Nachbarordner <exe>_runtime.",
        longfix_title="Fix für lange Videoexporte",
        longfix=[
            "Ursache: das Original nutzte nur -shortest, die Ausgabe endete an der kürzeren Audiospur, ffmpeg beendete sich aber normal.",
            "Fix 1: -af apad füllt Audio auf, -shortest beendet an der Videolänge.",
            "Fix 2: Frames zählen; weniger als erwartet (Dauer×fps)×0,98 → „Export unterbrochen“, Teilfile löschen.",
            "Fix 3: Nach dem Encodieren Dauer erneut prüfen (1,5 % Toleranz).",
            "Fix 4: Temp-Datei + atomares Umbenennen; gleicher Name wird _1/_2.",
            "Fix 5: Abbruch/Fehler beendet beide Prozesse und räumt auf; 64-Bit-Zähler und Streaming."],
        artifacts_title="Release-Artefakte",
        artifacts_note="Tatsächlich vorhandene Artefakte (Größen zum Generierungszeitpunkt):",
        verify_steps_title="Prüfung für Einsteiger",
        verify_steps=["1. Die einzelne EXE aus dist_app auf den Zielrechner kopieren (keine Laufzeit nötig).",
                      "2. Doppelklicken und ein Testvideo hineinziehen.",
                      "3. Datei → ASCII-Video exportieren, Pfad wählen, bis 100 % warten.",
                      "4. CLI: exe --selftest; Exitcode 0 bedeutet bestanden."],
        faq_title="FAQ",
        faq=[("ffmpeg nicht gefunden?",
              "Prüfen, ob ffmpeg/ffmpeg.exe neben der EXE bzw. im entpackten _runtime liegt; im Exportdialog auch manuell wählbar."),
             ("Export dauert lange?",
              "Lange Videos werden Bild für Bild (24 fps) gerendert; Fortschritt sichtbar, Abbruch ohne Teilfile."),
             ("Ausgabe kürzer als Quelle?",
              "Diese Version prüft Frames und Dauer; bei Anomalie meldet sie „Export unterbrochen“."),
             ("Läuft es unter Linux?",
              "Desktop-Quellen sind portabel; dieser Build wurde unter Windows geprüft. Unter Linux mit nativer Toolchain neu bauen.")],
        limits_title="Bekannte Einschränkungen",
        footer="Für XuMou erstellt · {date} · Version {key}",
    ),
    "ru": dict(
        title="ASCII-видеорендерер Сюй Моу",
        subtitle="Кроссплатформенная переработка · {tech}",
        intro="Полная переработка исходного проекта Qt task6_3: каждый кадр видео или изображения превращается в цветной ASCII-арт, есть воспроизведение в реальном времени, экспорт PNG/TXT и экспорт всего видео через встроенный ffmpeg. Все языковые версии используют один атлас из 95 символов 4×8 и один алгоритм, результат совпадает попиксельно.",
        features_title="Возможности",
        features=[
            "Открытие или перетаскивание видео (mp4/avi/mkv/mov/wmv/flv/webm/m4v…) и изображений (bmp/png/jpg/gif/webp).",
            "Воспроизведение ASCII / пауза / стоп, исходный звук, громкость 0-100.",
            "10-800 столбцов символов (по умолчанию 300), ячейки 4×8, пропорции сохраняются.",
            "Частота обновления 1-60 fps (по умолчанию 24); заливка фона.",
            "Сохранение текущего ASCII-кадра в PNG/JPEG; экспорт кадра в TXT.",
            "Экспорт всего видео: H.264/HEVC, MP4/MKV, три уровня качества, NVENC/QSV/AMF с откатом на CPU, звук, прогресс и отмена.",
            "Исправление длинных видео: звук дополняется, длительность видео определяет конец; двойная проверка кадров и времени, обрезанный файл не считается готовым.",
            "Одинаковые имена получают _1/_2, перезапись запрещена; временный файл и атомарное переименование.",
            "Перетаскивание, горячие клавиши (Ctrl+O/S/E/T, пробел, Ctrl+Q), окно «О программе», подпись 徐某."],
        modules_title="Модули и связи вызовов",
        module_col=["Модуль / файл", "Роль", "Назначение"],
        roles={"engine": "Движок рендера", "atlas": "Атлас/данные", "media": "Медиа/ffmpeg",
               "playback": "Воспроизведение",
               "export": "Экспорт", "ui": "Интерфейс", "cli": "Вход/CLI", "server": "Сервер"},
        chain="Цепочка вызовов: UI → воспроизведение → медиа → встроенный ffmpeg; UI → экспорт → движок рендера → два канала ffmpeg; CLI → движок/экспорт. Все пути используют один атлас и функции рендера.",
        build_title="Зависимости и сборка (Release / статическая среда)",
        build_note="Зависимости: ffmpeg/ffprobe/ffplay — сборка, совместимая с FFmpeg n9.0.2, лежит в папке ffmpeg/ каждой версии. На целевой машине ничего устанавливать не нужно.",
        build_cmd="Проверенные команды сборки:",
        run_title="Запуск и проверка без зависимостей",
        run_note="Запуск из исходников:",
        verify_note="Проверка офлайн (Windows 10/11 x64): скопировать одиночный exe из dist_app в любую папку чистой машины, запустить --selftest, код возврата 0. При первом запуске создаётся только папка <exe>_runtime рядом с exe.",
        longfix_title="Исправление экспорта длинных видео",
        longfix=[
            "Причина: в оригинале был только -shortest, вывод обрезался на более короткой аудиодорожке, но ffmpeg завершался нормально.",
            "Исправление 1: -af apad дополняет звук, -shortest завершает по длине видео.",
            "Исправление 2: подсчёт кадров; меньше ожидаемого (длительность×fps)×0,98 → «экспорт прерван», частичный файл удаляется.",
            "Исправление 3: после кодирования повторная проверка длительности (допуск 1,5%).",
            "Исправление 4: временный файл и атомарное переименование; одинаковые имена получают _1/_2.",
            "Исправление 5: отмена/ошибка завершает оба процесса и очищает файлы; 64-битные счётчики и потоковая обработка."],
        artifacts_title="Артефакты выпуска",
        artifacts_note="Реально присутствующие артефакты (размеры на момент генерации):",
        verify_steps_title="Проверка для новичков",
        verify_steps=["1. Скопировать одиночный exe из dist_app на целевую машину (среда не нужна).",
                      "2. Дважды щёлкнуть и перетащить тестовое видео.",
                      "3. Файл → Экспорт ASCII-видео, выбрать путь, дождаться 100%.",
                      "4. CLI: exe --selftest; код 0 означает успех."],
        faq_title="Частые вопросы",
        faq=[("ffmpeg не найден?",
              "Проверьте ffmpeg/ffmpeg.exe рядом с exe или в распакованной _runtime; можно указать вручную в окне экспорта."),
             ("Экспорт идёт долго?",
              "Длинные видео рендерятся покадрово (24 fps); прогресс виден, отмена не оставляет частичных файлов."),
             ("Результат короче источника?",
              "Версия проверяет и кадры, и длительность; при аномалии сообщает «экспорт прерван»."),
             ("Работает ли в Linux?",
              "Исходники переносимы; эта сборка проверена в Windows. В Linux пересоберите нативной цепочкой.")],
        limits_title="Известные ограничения",
        footer="Создано для Сюй Моу · {date} · версия {key}",
    ),
}


def discover_artifacts(v):
    out = []
    pats = [
        f"{v['key']}/dist_app/*.exe", f"{v['key']}/dist_app/*.apk",
        f"{v['key']}/dist/*.exe", f"{v['key']}/dist/*.war",
    ]
    for p in pats:
        for f in sorted(glob.glob(os.path.join(ROOT, p))):
            size = os.path.getsize(f)
            if size > 1024:
                out.append((os.path.relpath(f, ROOT).replace("\\", "/"), size / 1048576.0))
    # 去重并限制数量，避免表格过长。
    seen = set()
    uniq = []
    for rel, mb in out:
        if rel not in seen:
            seen.add(rel)
            uniq.append((rel, mb))
    return uniq[:8]


def prepare_images(v):
    """把样例字符画与图标复制到版本 docs/ 下，供 md/docx/ppt 引用。"""
    d = os.path.join(ROOT, v["key"], "docs")
    os.makedirs(d, exist_ok=True)
    sample = os.path.join(d, "ascii_sample.png")
    if not os.path.exists(sample) and os.path.exists(SAMPLE):
        Image.open(SAMPLE).save(sample)
    icon_src = os.path.join(ROOT, "App.ico")
    icon = os.path.join(d, "icon.png")
    if not os.path.exists(icon) and os.path.exists(icon_src):
        im = Image.open(icon_src)
        im.save(icon)
    return d, sample, icon


ROLE_DESC_EN = {
    "engine": "Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation",
    "atlas": "Embedded 3391-byte glyph atlas and shared data",
    "media": "Locate bundled ffmpeg, probe media, test encoders",
    "playback": "Decode rawvideo frames and play original audio",
    "export": "Two-process export pipeline with frame/duration validation",
    "ui": "Window, canvas, controls, dialogs",
    "cli": "Entry point, command-line self-test and export",
    "server": "HTTP routes, upload, frame streaming and export jobs",
}


def md_text(v, lang):
    t = T[lang]
    rows = "\n".join(f"| `{m[0]}` | {t['roles'][m[1]]} | {m[2] if lang == 'zh' else ROLE_DESC_EN[m[1]]} |"
                     for m in v["modules"])
    arts = "\n".join(f"| `{rel}` | {mb:.1f} MB |" for rel, mb in discover_artifacts(v)) or "| - | - |"
    feats = "\n".join(f"- {x}" for x in t["features"])
    longfix = "\n".join(f"{i + 1}. {x}" for i, x in enumerate(t["longfix"]))
    steps = "\n".join(f"- {x}" for x in t["verify_steps"])
    faq = "\n".join(f"**{q}**\n\n{a}\n" for q, a in t["faq"])
    langbar = " | ".join(LANG_NAMES[k] for k in LANG_NAMES)
    return f"""# {t['title']} — {v['title']}

**{t['subtitle'].format(tech=v['tech'])}**

语言 / Language / 言語 / Langue / 언어 / Sprache / Язык: {langbar}

![ASCII sample](docs/ascii_sample.png)

## {t['features_title']}

{feats}

## {t['modules_title']}

| {t['module_col'][0]} | {t['module_col'][1]} | {t['module_col'][2]} |
|---|---|---|
{rows}

{t['chain']}

## {t['build_title']}

{t['build_note']}

{t['build_cmd']}

```bat
{v['build']}
```

## {t['run_title']}

{t['run_note']}

```bat
{v['run']}
```

{t['verify_note']}

{steps}

## {t['longfix_title']}

{longfix}

## {t['artifacts_title']}

{t['artifacts_note']}

| File | Size |
|---|---|
{arts}

## {t['faq_title']}

{faq}

## {t['limits_title']}

{v['notes']}

---

{t['footer'].format(date=date.today().isoformat(), key=v['key'])}
"""


def build_docx(v, lang, out_path, sample, icon):
    t = T[lang]
    doc = Document()
    # 标题页
    doc.add_heading(f"{t['title']} — {v['title']}", level=0)
    p = doc.add_paragraph(t["subtitle"].format(tech=v["tech"]))
    p.runs[0].font.size = Pt(14)
    p.runs[0].font.color.rgb = RGBColor(0x44, 0x44, 0x44)
    doc.add_paragraph(f"Language: {LANG_NAMES[lang]}  |  version: {v['key']}")
    if os.path.exists(icon):
        doc.add_picture(icon, width=Inches(0.9))
    if os.path.exists(sample):
        doc.add_picture(sample, width=Inches(6.2))
        doc.add_paragraph("ASCII render sample / 字符画样例").alignment = WD_ALIGN_PARAGRAPH.CENTER
    doc.add_paragraph(t["intro"])
    # 功能
    doc.add_heading(t["features_title"], level=1)
    for x in t["features"]:
        doc.add_paragraph(x, style="List Bullet")
    # 模块
    doc.add_heading(t["modules_title"], level=1)
    table = doc.add_table(rows=1, cols=3)
    table.style = "Table Grid"
    for i, h in enumerate(t["module_col"]):
        table.rows[0].cells[i].text = h
    for m in v["modules"]:
        cells = table.add_row().cells
        cells[0].text = m[0]
        cells[1].text = t["roles"][m[1]]
        cells[2].text = m[2] if lang == "zh" else ROLE_DESC_EN[m[1]]
    doc.add_paragraph(t["chain"])
    # 构建
    doc.add_heading(t["build_title"], level=1)
    doc.add_paragraph(t["build_note"])
    doc.add_paragraph(t["build_cmd"])
    code = doc.add_paragraph(v["build"])
    code.runs[0].font.name = "Consolas"
    code.runs[0].font.size = Pt(8)
    doc.add_heading(t["run_title"], level=1)
    doc.add_paragraph(t["run_note"])
    doc.add_paragraph(v["run"])
    doc.add_paragraph(t["verify_note"])
    for s in t["verify_steps"]:
        doc.add_paragraph(s, style="List Number")
    # 长视频
    doc.add_heading(t["longfix_title"], level=1)
    for i, s in enumerate(t["longfix"]):
        doc.add_paragraph(f"{i + 1}. {s}")
    # 产物
    doc.add_heading(t["artifacts_title"], level=1)
    doc.add_paragraph(t["artifacts_note"])
    at = doc.add_table(rows=1, cols=2)
    at.style = "Table Grid"
    at.rows[0].cells[0].text = "File"
    at.rows[0].cells[1].text = "Size (MB)"
    for rel, mb in discover_artifacts(v):
        c = at.add_row().cells
        c[0].text = rel
        c[1].text = f"{mb:.1f}"
    # FAQ
    doc.add_heading(t["faq_title"], level=1)
    for q, a in t["faq"]:
        doc.add_heading(q, level=3)
        doc.add_paragraph(a)
    doc.add_heading(t["limits_title"], level=1)
    doc.add_paragraph(v["notes"])
    doc.add_paragraph(t["footer"].format(date=date.today().isoformat(), key=v["key"]))
    doc.save(out_path)


def build_ppt(v, lang, out_path, sample, icon):
    t = T[lang]
    prs = Presentation()
    prs.slide_width = PInches(13.333)
    prs.slide_height = PInches(7.5)
    blank = prs.slide_layouts[6]

    def slide(title):
        s = prs.slides.add_slide(blank)
        tb = s.shapes.add_textbox(PInches(0.6), PInches(0.35), PInches(12), PInches(0.9))
        p = tb.text_frame.paragraphs[0]
        p.text = title
        p.font.size = PPt(30)
        p.font.bold = True
        return s

    # 封面
    s = prs.slides.add_slide(blank)
    tb = s.shapes.add_textbox(PInches(0.8), PInches(1.9), PInches(11.7), PInches(1.6))
    p = tb.text_frame.paragraphs[0]
    p.text = f"{t['title']}\n{v['title']}"
    p.font.size = PPt(36)
    p.font.bold = True
    tb2 = s.shapes.add_textbox(PInches(0.8), PInches(3.7), PInches(11.7), PInches(1.2))
    tb2.text_frame.text = t["subtitle"].format(
        tech=v["tech"]) + "\n" + f"Language: {LANG_NAMES[lang]} · {v['key']} · 徐某"
    if os.path.exists(icon):
        s.shapes.add_picture(icon, PInches(11.6), PInches(0.4), height=PInches(0.9))

    # 功能
    s = slide(t["features_title"])
    tf = s.shapes.add_textbox(PInches(0.6), PInches(1.3), PInches(8.2), PInches(5.7)).text_frame
    tf.word_wrap = True
    for i, x in enumerate(t["features"]):
        p = tf.paragraphs[0] if i == 0 else tf.add_paragraph()
        p.text = "• " + x
        p.font.size = PPt(14)
    if os.path.exists(sample):
        s.shapes.add_picture(sample, PInches(9.0), PInches(1.6), width=PInches(3.9))

    # 模块
    s = slide(t["modules_title"])
    rows = len(v["modules"]) + 1
    tb = s.shapes.add_table(rows, 3, PInches(0.5), PInches(1.2), PInches(12.3), PInches(0.4 + 0.35 * len(v["modules"])))
    table = tb.table
    for i, h in enumerate(t["module_col"]):
        table.cell(0, i).text = h
    for r, m in enumerate(v["modules"], start=1):
        table.cell(r, 0).text = m[0]
        table.cell(r, 1).text = t["roles"][m[1]]
        table.cell(r, 2).text = m[2] if lang == "zh" else ROLE_DESC_EN[m[1]]
    for r in range(rows):
        for c in range(3):
            for p in table.cell(r, c).text_frame.paragraphs:
                p.font.size = PPt(11)

    # 构建
    s = slide(t["build_title"])
    tf = s.shapes.add_textbox(PInches(0.6), PInches(1.2), PInches(12.2), PInches(1.3)).text_frame
    tf.word_wrap = True
    tf.text = t["build_note"]
    code = s.shapes.add_textbox(PInches(0.6), PInches(2.6), PInches(12.2), PInches(3.6)).text_frame
    code.word_wrap = True
    p = code.paragraphs[0]
    p.text = v["build"]
    p.font.name = "Consolas"
    p.font.size = PPt(9)

    # 长视频
    s = slide(t["longfix_title"])
    tf = s.shapes.add_textbox(PInches(0.6), PInches(1.2), PInches(12.2), PInches(5.8)).text_frame
    tf.word_wrap = True
    for i, x in enumerate(t["longfix"]):
        p = tf.paragraphs[0] if i == 0 else tf.add_paragraph()
        p.text = f"{i + 1}. {x}"
        p.font.size = PPt(14)

    # 产物
    s = slide(t["artifacts_title"])
    arts = discover_artifacts(v)
    tf = s.shapes.add_textbox(PInches(0.6), PInches(1.2), PInches(12.2), PInches(5.6)).text_frame
    tf.word_wrap = True
    p = tf.paragraphs[0]
    p.text = t["artifacts_note"]
    p.font.size = PPt(12)
    for rel, mb in arts:
        p = tf.add_paragraph()
        p.text = f"• {rel}   ({mb:.1f} MB)"
        p.font.size = PPt(12)

    # 验证/FAQ
    s = slide(t["verify_steps_title"])
    tf = s.shapes.add_textbox(PInches(0.6), PInches(1.2), PInches(12.2), PInches(5.8)).text_frame
    tf.word_wrap = True
    for i, x in enumerate(t["verify_steps"]):
        p = tf.paragraphs[0] if i == 0 else tf.add_paragraph()
        p.text = x
        p.font.size = PPt(16)

    s = slide(t["faq_title"])
    tf = s.shapes.add_textbox(PInches(0.6), PInches(1.2), PInches(12.2), PInches(5.8)).text_frame
    tf.word_wrap = True
    for i, (q, a) in enumerate(t["faq"]):
        p = tf.paragraphs[0] if i == 0 else tf.add_paragraph()
        p.text = f"Q: {q}"
        p.font.size = PPt(14)
        p.font.bold = True
        p2 = tf.add_paragraph()
        p2.text = f"A: {a}"
        p2.font.size = PPt(12)

    s = slide("徐某 / XuMou")
    s.shapes.add_textbox(PInches(0.8), PInches(2.2), PInches(11.7), PInches(2.2)).text_frame.text = \
        t["footer"].format(date=date.today().isoformat(), key=v["key"])
    prs.save(out_path)


def main():
    # 语言清单：zh 为主文档，其余 6 种。
    for v in V:
        d, sample, icon = prepare_images(v)
        for lang in LANG_NAMES:
            md = md_text(v, lang)
            with open(os.path.join(ROOT, v["key"], f"README.{lang}.md"), "w", encoding="utf-8") as f:
                f.write(md)
            build_docx(v, lang, os.path.join(ROOT, v["key"], f"README.{lang}.docx"), sample, icon)
            build_ppt(v, lang, os.path.join(ROOT, v["key"], f"README.{lang}.ppt"), sample, icon)
        # 中文默认文档额外提供 README.docx / README.ppt 两个固定名字，方便直接分发。
        shutil.copyfile(os.path.join(ROOT, v["key"], "README.zh.docx"),
                        os.path.join(ROOT, v["key"], "README.docx"))
        shutil.copyfile(os.path.join(ROOT, v["key"], "README.zh.ppt"),
                        os.path.join(ROOT, v["key"], "README.ppt"))
        print("docs:", v["key"])


if __name__ == "__main__":
    main()
