# 徐某 ASCII 字符视频渲染器 — Java Swing 桌面版

**全平台重写版 · Java 19、Swing、jlink 运行时、C 启动器、自解压壳**

语言 / Language / 言語 / Langue / 언어 / Sprache / Язык: 中文 | English | 日本語 | Français | 한국어 | Deutsch | Русский

![ASCII sample](docs/ascii_sample.png)

## 功能清单

- 打开/拖入视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v…）或图片（bmp/png/jpg/gif/webp）并实时转换。
- 字符画播放 / 暂停 / 停止，原声输出，音量 0~100 可调。
- 字符列数 10~800（默认 300），字符格固定 4×8，画面比例始终不变。
- 刷新帧率 1~60 fps（默认 24）；背景颜色填充开关。
- 保存当前字符画 PNG/JPEG；导出当前画面 TXT。
- 导出整段字符视频：H.264/HEVC、MP4/MKV、质量三档、NVENC/QSV/AMF 自动回退 CPU、保留音频、进度与取消。
- 长视频修复：音频补静音后按视频长度收尾；帧数与时长双重校验，残缺文件绝不报“已完成”。
- 同名导出自动追加 _1/_2，绝不覆盖旧文件；临时文件原子改名。
- 拖拽打开、快捷键（Ctrl+O/S/E/T、空格、Ctrl+Q）、关于对话框，全部界面署名“徐某”。

## 模块与调用关系

| 模块 / 文件                                 | 角色        | 职责              |
|-----------------------------------------|-----------|-----------------|
| `src/xumou/ascii/XuMouAsciiEngine.java` | 渲染引擎      | 图集/亮度/缩放/渲染/TXT |
| `src/xumou/ascii/FFmpegTools.java`      | 媒体/ffmpeg | 定位、探测、编码器实测     |
| `src/xumou/ascii/PlaybackEngine.java`   | 播放        | 解码线程 + ffplay   |
| `src/xumou/ascii/VideoExporter.java`    | 导出        | 导出与长视频校验        |
| `src/xumou/ascii/MainWindow.java`       | 界面        | 主窗口、画布、面板、拖拽    |
| `src/xumou/ascii/ExportDialog.java`     | 界面        | 导出对话框           |
| `src/xumou/ascii/Main.java`             | 入口/命令行    | 入口与命令行          |

调用关系：界面(ui) → 播放引擎(playback) → 媒体层(media) → 随包 ffmpeg；界面(ui) → 导出(export) → 渲染引擎(engine) → ffmpeg
双管道；命令行(cli) → 引擎/导出。所有路径最终共用同一份图集与渲染函数。

## 依赖获取与构建（Release / 静态运行时）

依赖说明：ffmpeg/ffprobe/ffplay 使用 FFmpeg n9.0.2 兼容构建（gyan.dev 或项目内 shared/ffmpeg/bin），已随每个版本放在 ffmpeg/
目录；目标机器无需安装任何软件。

构建命令（本项目实际验证通过）：

```bat
C:\Java2025\jdk-19.0.2\bin\javac.exe -encoding UTF-8 -d classes (源文件列表); C:\Java2025\jdk-19.0.2\bin\jar.exe --create --file app.jar --main-class xumou.ascii.Main -C classes .; jlink --add-modules java.desktop --output runtime; gcc -O2 -s -municode -mwindows native\launcher.c -o dist\xumou-launcher.exe; python ..\shared\pack_sfx.py --folder dist_pack --entry xumou-launcher.exe --output dist_app\XyxAsciiJava_App.exe --icon assets\App.ico
```

## 运行与零依赖验证

开发态运行：

```bat
dist_app\XyxAsciiJava_App.exe
```

零依赖验证（断网 Windows 10/11 x64）：把 dist_app 中的单文件 exe 复制到全新机器任意目录，双击或执行 --selftest，退出码
0；首次运行只会在 exe 同级创建 <exe名>_runtime 文件夹。

-
    1. 找到 dist_app 目录，复制单文件 exe 到目标机器（无需安装任何运行库）。
-
    2. 双击 exe 打开界面；拖入测试视频即可播放字符画。
-
    3. 菜单“文件→导出字符视频”，选择输出路径后开始导出，进度条到 100% 即完成。
-
    4. 命令行验证：exe --selftest，返回 0 表示自检全部通过。

## 长视频导出修复说明

1. 根因：原版使用裸 -shortest，输出在较短的音频流结束处被截断，ffmpeg 正常退出导致误报完成。
2. 修复 1：音频加 -af apad 补静音，再由 -shortest 让视频长度决定输出长度。
3. 修复 2：逐帧计数，实际帧数 < 期望(duration×fps)×0.98 时判为“导出中断”，删除残缺文件。
4. 修复 3：导出完成后再用 ffprobe 复核时长（容差 1.5%），异常同样判失败。
5. 修复 4：临时文件 + 原子改名；同名自动 _1/_2，绝不覆盖旧文件。
6. 修复 5：取消/异常立即终止两个子进程并清理临时文件，64 位帧计数，流式处理不占内存。

## 发布产物

下表为当前项目内真实存在的产物（文件大小以生成时为准）：

| File                                        | Size     |
|---------------------------------------------|----------|
| `java-swing/dist_app/XyxAsciiJava_App.exe`  | 678.4 MB |
| `java-swing/dist_app/XyxAsciiJava_App2.exe` | 678.4 MB |
| `java-swing/dist/xumou-launcher.exe`        | 0.0 MB   |

## 常见问题（FAQ）

**提示找不到 ffmpeg？**

确认 exe 同级（或解压出的 _runtime）存在 ffmpeg/ffmpeg.exe；界面会自动定位，也可在导出窗口中手动指定。

**导出很久没结束？**

长视频按 24fps 逐帧渲染需要时间；进度条与帧数实时显示，可随时取消，取消不会留下半成品。

**导出的视频比源视频短？**

本版本已修复：会做帧数与时长双重校验，若仍异常会明确报“导出中断”，不会假装完成。

**能否在 Linux 运行？**

桌面版源码跨平台；本项目在 Windows 上完成编译验证，Linux 需用对应工具链重新编译，ffmpeg 使用系统或随包版本。

## 已知限制与说明

jlink 运行时约 40MB；App2 图标版本同样提供。

---

文档由徐某生成 · 生成日期 2026-12-03 · 版本 java-swing
