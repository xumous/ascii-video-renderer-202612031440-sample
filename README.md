# 徐某 ASCII 字符视频渲染器 · 23 平台全量重写

> 原项目：`task6_3`（Qt6 字符视频播放/导出器）  
> 重写目标：用 23 种语言 / 技术栈各自独立、完整地实现同一套功能与效果，  
> 修复长视频导出被截断却提示“已完成”的 bug，并把可用的 FFmpeg 能力集成进每个版本。

作者：**徐某** · 文档：每版本 7 种语言（中/英/日/法/韩/德/俄）的 `README.*.md/.docx/.ppt`

![字符画样例](python-render.png)

---

## 1. 原版功能与本次重写范围

原版 `task6_3` 是一个 Qt6 桌面程序：把视频/图片逐帧渲染成彩色 ASCII 字符画，
支持播放、保存 PNG、导出 TXT，以及通过 ffmpeg 导出整段字符视频。本次重写要求：

- 打开/拖入视频或图片，实时播放字符画，原声输出，音量可调；
- 字符列数 10~800（默认 300），字符格固定 4×8，画面比例不变；
- 帧率 1~60（默认 24），背景颜色填充开关；
- 保存当前字符画 PNG/JPEG，导出当前画面 TXT；
- 导出整段字符视频：H.264/HEVC、MP4/MKV、质量三档、
  NVENC/QSV/AMF 自动回退 CPU、保留音频、进度与取消；
- 自动定位 ffmpeg（随包 → 环境变量 → 记忆路径 → 常见目录 → PATH），
  没有 ffprobe 时用 `ffmpeg -i` 兜底；
- 界面署名“徐某”，全部源码逐行中文注释。

所有版本共用同一份 **95 字符 4×8 图集**（`shared/ascii_atlas.json`、3391 字节 blob）
与同一套渲染算法：Rec.709 亮度 → 墨量查找表 → 保色相缩放 → 4×8 蒙版插值。
因此同一张图片在 Python / Qt / C / C# / Java / Go / Rust / 汇编 / 仓颉等版本中
输出逐像素一致（误差 ≤1/255，已在多个版本中实测对比）。

---

## 2. 长视频导出 bug：根因与修复（所有版本统一实现）

**现象**：视频很长时导出中途结束，文件只有前几十分钟，程序却提示“已完成”；
再次同名导出会覆盖上一次的文件。

**根因（已定位并修复）**

1. 原版编码参数使用裸 `-shortest`：输出会在**更短的音频流**结束处被截断。
   长视频的音轨常常比画面短，于是视频被提前砍断，而 ffmpeg 仍以 0 退出，
   程序误判成功。
2. 输出直接 `-y` 覆盖，且没有帧数/时长校验，残缺文件被当成完整结果。

**修复规范（23 个版本全部落实）**

| # | 修复                       | 说明                                             |
|---|--------------------------|------------------------------------------------|
| 1 | `-af apad` + `-shortest` | 音频无限补静音，由**视频帧结束**决定输出长度                       |
| 2 | 逐帧计数校验                   | 实际帧数 < 期望 `duration×fps×0.98` → 报“导出中断”，删除残缺文件 |
| 3 | 产物时长复核                   | 编码完成后用 ffprobe 再测时长，容差 1.5%，异常同样判失败            |
| 4 | 临时文件 + 原子改名              | 先写 `.<名字>-ascii-<随机码>.<ext>`，成功后才改名            |
| 5 | 同名不覆盖                    | 目标已存在自动追加 `_1/_2…`，绝不覆盖旧文件                     |
| 6 | 64 位帧计数 + 流式             | 不缓存整段视频，长视频内存平稳                                |
| 7 | 取消即清理                    | 终止解码/编码两个子进程，删除临时文件，提示“已取消”                    |

---

## 3. 23 个版本一览

| #  | 目录                   | 技术栈                                                 | 单文件产物（App / App2 双图标）                                 | 状态        |
|----|----------------------|-----------------------------------------------------|-------------------------------------------------------|-----------|
| 1  | `python-tk`          | Python 3.14 + tkinter + NumPy/Pillow                | `dist_app/XyxAsciiPython_App(2).exe`                  | 已实测       |
| 2  | `qt-cpp`             | Qt 6.9.2 Widgets C++（静态链接，Qt Creator 工程）            | `XyxAsciiQt_App(2).exe`                               | 已实测       |
| 3  | `csharp-winforms`    | C# .NET 8 WinForms                                  | `XuMouAscii_App(2).exe`                               | 已实测       |
| 4  | `java-swing`         | Java 19 Swing + jlink + 自解压壳                        | `XyxAsciiJava_App(2).exe`                             | 已实测       |
| 5  | `cpp-win32-vs`       | C++17 Win32（VS2022 + MinGW）                         | `XyxAsciiWin32_App(2).exe`                            | 已实测       |
| 6  | `c-win32`            | 纯 C99 + Win32 + GDI+                                | `c-win32_App(2).exe`                                  | 已实测       |
| 7  | `vb-desktop`         | VB.NET WinForms                                     | `XuMouAsciiVb_App(2).exe`                             | 已实测       |
| 8  | `kotlin-desktop`     | Kotlin 2.0 + Swing + jlink                          | `XyxAsciiKotlin_App(2).exe`                           | 已实测       |
| 9  | `go-desktop`         | Go 1.23 + syscall 直调 Win32                          | `XyxAsciiGo_App(2).exe`                               | 已实测       |
| 10 | `rust-desktop`       | Rust + Win32/GDI+ 裸 FFI（零 crate）                    | `xu-ascii_App(2).exe`                                 | 已实测       |
| 11 | `ruby-desktop`       | Ruby 3.3 + Tk（项目内运行时）                               | `XyxAsciiRuby_App(2).exe`                             | 已实测       |
| 12 | `r-desktop`          | R 4.6 + tcltk（项目内运行时）                               | `XyxAsciiR_App(2).exe`                                | 已实测       |
| 13 | `asm-desktop`        | x86-64 GAS 汇编 + Win32 + 中文汇编宏                       | `xu_ascii_asm_App(2).exe`                             | 已实测       |
| 14 | `cangjie-desktop`    | 仓颉 Cangjie 1.2.1 + Win32 FFI                        | `xu_ascii_cangjie_single_App(2).exe`                  | 已实测       |
| 15 | `node-desktop`       | Electron 33 + node                                  | `XuMouAsciiVideo-6.3.0-App(2).exe`                    | 已实测       |
| 16 | `node-web-js`        | Node 原生 http + 原生 JS（0.0.0.0:17321）                 | `XyxAsciiWebJs_App(2).exe`                            | 已实测       |
| 17 | `node-web-vue`       | Node + Vue3（0.0.0.0:17322）                          | `XyxAsciiWebVue_App(2).exe`                           | 已实测       |
| 18 | `php-web`            | PHP 8.3（0.0.0.0:17323）                              | `XyxAsciiPhp_App(2).exe`                              | 已实测       |
| 19 | `jsp-mvc`            | JSP + Servlet MVC + Tomcat9（0.0.0.0:17324，22 个 JSP） | `XyxAsciiJsp_App(2).exe`                              | 已实测       |
| 20 | `javaee-mvc`         | Servlet + 模板引擎（0.0.0.0:17325，**0 个 JSP**）           | `XyxAsciiJavaee_App(2).exe`                           | 已实测       |
| 21 | `wechat-miniprogram` | 微信小程序 + Node 导出服务（17326）                            | `XyxAsciiWechatServer_App(2).exe`                     | 服务端已实测    |
| 22 | `android-java`       | Android Java API 28 + MediaCodec                    | `XyxAsciiAndroid-debug.apk` / `-release.apk`          | APK 已构建签名 |
| 23 | `android-qt`         | Qt for Android C++ + JNI MediaCodec                 | `XuMouAscii-Android-arm64-debug.apk` / `-release.apk` | APK 已构建签名 |

> 说明：网页版除源码直接运行外，也把“运行时 + 源码 + ffmpeg + 启动器”打成了
> 单文件 exe，运行时只释放到 exe 同级 `<exe名>_runtime` 目录，满足单文件交付要求。
> Android 版本没有 exe，提供 debug + release（1000 年签名）两个 APK。

---

## 4. 目录结构

```
task6_3-...-rewrite/
  README.md                ← 本文件
  SPEC.md                  ← 23 个版本共同遵守的技术契约
  App.ico / App2.ico       ← 全局图标（每个版本各打两份）
  FFmpeg-n9.0.2/           ← FFmpeg 9.0.2 源码（能力参考）
  shared/                  ← 共用图集、SFX 打包器、启动器源码、工具虚拟环境
  dist/                    ← 所有版本的 exe/apk/war 汇总（按版本分目录）
  <23 个版本目录>/
    src/                   ← 全部源码（逐行中文注释）
    ffmpeg/                ← 随包 ffmpeg/ffprobe/ffplay
    assets/                ← App.ico / App2.ico
    docs/                  ← 文档配图（字符画样例、图标）
    README.md              ← 中文主文档
    README.<lang>.md       ← 中/英/日/法/韩/德/俄
    README.docx / README.ppt
    README.<lang>.docx/.ppt
    build.ps1 / build.sh   ← 一键构建
    dist_app/              ← 本版本单文件 exe / apk
```

每个版本的文档都包含：模块逻辑与调用关系、依赖获取与静态编译命令、
Release 构建命令、目标机器零依赖验证方法、长视频修复说明、FAQ。

---

## 5. FFmpeg 集成

- 随包二进制：`shared/ffmpeg/bin/{ffmpeg,ffprobe,ffplay}.exe`（FFmpeg 2026 全功能构建，
  含 libx264/libx265/NVENC/QSV/AMF），各版本构建时硬链接进自己的 `ffmpeg/`。
- 定位顺序：`XU_FFMPEG` 环境变量 → 版本目录 `ffmpeg/` → 程序目录 → 常见安装目录 → PATH。
- 播放：ffmpeg 输出 `rawvideo rgb24`（按 列×行 缩放、按 fps 限速），ffplay 播放原声。
- 导出：解码进程 → 本程序字符渲染 → 编码进程，音频用 `apad + shortest` 收尾，
  编码器按 NVENC → QSV → AMF → libx264/libx265 实测回退。
- 没有 ffprobe 时用 `ffmpeg -i` 文本解析分辨率/时长/音轨，保证“只有 ffmpeg”也能用。

---

## 6. 构建与运行（速查）

每个版本目录下都有详细 README 和构建脚本，这里给出最常用命令：

```bat
:: Python
cd python-tk && .venv\Scripts\python src\main.py

:: Qt（静态 Qt 6.9.2 + MinGW）
cd qt-cpp && C:\Qt2025\6.9.2\mingw_static\bin\qmake.exe XyxAsciiQt.pro && mingw32-make -j8

:: C# / VB
cd csharp-winforms && dotnet publish -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true

:: Java / Kotlin（项目内已带 jlink 运行时与启动器）
cd java-swing && powershell -ExecutionPolicy Bypass -File .\build.ps1

:: C / C++ / 汇编（MinGW 静态链接）
cd c-win32 && powershell -ExecutionPolicy Bypass -File .\build.ps1

:: Go / Rust
cd go-desktop && runtime\go\bin\go.exe build -ldflags "-s -w -H=windowsgui" -o dist\XyxAsciiGo.exe .\src
cd rust-desktop && cargo build --release

:: 网页版（源码直接跑，端口见上表）
cd node-web-js && node src\server.js
cd php-web && runtime\php\php.exe -S 0.0.0.0:17323 -t public public\router.php
cd jsp-mvc && powershell -ExecutionPolicy Bypass -File .\start.ps1

:: Android
cd android-java && .\gradlew.bat assembleDebug assembleRelease
cd android-qt && cmake --build build\android-arm64-release
```

所有桌面版都支持统一的自检契约：

```bat
<程序>.exe --selftest
<程序>.exe --render 输入图片 输出png [列数]
<程序>.exe --export-text 输入图片 输出txt [列数]
<程序>.exe --probe 输入视频
<程序>.exe --export-video 输入 输出 [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
```

`--selftest` 会实际生成“4 秒视频 + 1 秒音频”，导出后断言产物约 4 秒
（验证截断修复），并再导出一次断言生成 `_1`（验证不覆盖）。

---

## 7. 产物与验证

- `dist/<版本>/` 汇总了全部 exe/apk/war；单文件 exe 首次运行会在**同级目录**
  创建 `<exe名>_runtime`，之后复用，不写系统目录、不污染 PATH。
- 断网 Windows 10/11 x64 验证：复制单文件 exe 到任意目录 → 运行 → 拖入视频 →
  导出；或直接 `exe --selftest` 看退出码 0。
- 网页版验证：启动单文件 exe 后浏览器打开对应端口；`/api/probe`、导出接口
  已用真实视频与“4s+1s 音频”用例验证。
- APK 验证：`apksigner verify` 通过（v2/v3），`aapt dump badging` 显示包名、
  启动 Activity 与图标；release 签名有效期 365000 天。

> 本机没有 Android 真机/模拟器，APK 完成编译、签名、结构验证；
> 其余 21 个版本均有实机运行/自检记录，详见各版本 README 的“实测记录”。

---

## 8. 说明与限制

- 本仓库所有工具链、运行时、ffmpeg、Tomcat、PHP、Kotlin/Go/仓颉 SDK 均安装在
  项目目录内，未修改系统环境（JDK 证书库为解决代理 PKIX 问题做过备份式导入）。
- 单文件 exe 体积较大（638MB~829MB），主要是随包 ffmpeg 三件套；
  如需精简可只保留 ffmpeg/ffprobe 并改用 CPU 编码。
- 微信小程序导出依赖项目内 Node 导出服务（17326）；真机需配置合法域名或在
  开发者工具中关闭域名校验。
- 汇编版为 Windows x64 专用；其余桌面版源码可移植到 Linux（需用对应工具链重编）。

---

**徐某** · 生成日期 2026-12-03 · 详细文档见各版本 `README.*`
