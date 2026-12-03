# 徐某 ASCII 视频渲染器 · 仓颉（Cangjie）桌面版

> 本项目是 task6_3「徐某 ASCII 视频播放/导出器」的**仓颉语言 Windows 桌面重写版**，
> 与 `python-tk`、`cpp-win32-vs`、`rust-desktop` 等版本共用同一套字符画算法、同一份
> 图集数据（`shared/atlas_base64.txt`）与同一套 ffmpeg 导出/校验流程。
> 作者：**徐某**。构建环境：**Windows 10/11 x64 + 仓颉 SDK 1.2.1（cjnative）**，
> 已在实机完成编译、CLI 实测、GUI 截图与单文件 exe 打包验证。

---

## 1. 依赖获取（本项目实际使用的仓颉 SDK）

| 项目            | 内容                                                                                                                                         |
|---------------|--------------------------------------------------------------------------------------------------------------------------------------------|
| 语言/编译器        | 仓颉 Cangjie SDK **1.2.1（STS 版本）**                                                                                                           |
| 目标平台          | `x86_64-w64-mingw32`（Windows x64 原生，`cjnative` 后端）                                                                                         |
| 下载页面          | <https://cangjie-lang.cn/download/1.2.1>                                                                                                   |
| 实际下载文件        | `cangjie-sdk-windows-x64-1.2.1.exe`（NSIS 安装包，可用 7-Zip 直接解压）                                                                                |
| 直链（页面注入的真实地址） | `https://cangjie-lang.cn/v1/files/auth/downLoad?nsId=142267&fileName=cangjie-sdk-windows-x64-1.2.1.exe&objectKey=6af2ea90e4bd101f57762f72` |
| 文件大小          | **97,433,860 字节（92.9 MiB）**，页标 97.43 MB                                                                                                    |
| SHA256        | **E3E98F6FBE99EDD5174D2BC2002BC8FE43E0095E940F19F1AF369EBF3EC68D1F**（与 winget 官方清单一致）                                                      |
| 解压后体积         | 316 个文件，858,506,431 字节                                                                                                                     |
| 项目内位置         | `cangjie-desktop/runtime/cangjie/`（**只安装在项目目录内**，不写注册表、不改系统环境变量）                                                                           |

获取与安装（本机实际执行过的命令）：

```powershell
# 1) 下载（约 5 秒，实测）
$url = "https://cangjie-lang.cn/v1/files/auth/downLoad?nsId=142267&fileName=cangjie-sdk-windows-x64-1.2.1.exe&objectKey=6af2ea90e4bd101f57762f72"
Invoke-WebRequest -Uri $url -OutFile cangjie-desktop\runtime\downloads\cangjie-sdk-windows-x64-1.2.1.exe

# 2) 校验（必须与上表 SHA256 相同）
(Get-FileHash cangjie-desktop\runtime\downloads\cangjie-sdk-windows-x64-1.2.1.exe -Algorithm SHA256).Hash

# 3) 解压到项目内（C:\Program Files\7-Zip\7z.exe 可解 NSIS）
& "C:\Program Files\7-Zip\7z.exe" x cangjie-desktop\runtime\downloads\cangjie-sdk-windows-x64-1.2.1.exe `
    "-ocangjie-desktop\runtime\cangjie" -y

# 4) 验证编译器
$env:CANGJIE_HOME = "D:\...\cangjie-desktop\runtime\cangjie"
$env:PATH = "$env:CANGJIE_HOME\runtime\lib\windows_x86_64_cjnative;$env:CANGJIE_HOME\bin;$env:CANGJIE_HOME\tools\bin;$env:PATH"
cjc --version
```

实测输出：

```
Cangjie Compiler: 1.2.1 (cjnative)
Target: x86_64-w64-mingw32
```

> 说明：Windows 版仓颉 SDK **确实存在**（不是只有 Linux 包），因此不需要 WSL 交叉验证；
> 本项目的 GUI 直接通过仓颉的 FFI 调用 `user32/gdi32/comdlg32/shell32`，并且用
> `--static --static-std` 静态链接仓颉运行时，产物不依赖任何仓颉 DLL。

另外依赖（随项目已有，无需下载）：

* `shared/ffmpeg/bin/{ffmpeg,ffprobe,ffplay}.exe`：构建时**硬链接**到
  `cangjie-desktop/ffmpeg/`（同卷硬链接，不额外占磁盘）。
* `App.ico` / `App2.ico`：复制到 `cangjie-desktop/assets/`。
* `shared/pack_sfx.py` + `shared/sfx_launcher.c`：单文件 exe 打包器（用 Qt 自带 MinGW gcc/windres 编译启动器）。

---

## 2. 目录结构

```
cangjie-desktop/
  src/                     # 全部仓颉源码（10 个 .cj，单包，逐行中文注释）
    main.cj                # 入口 + 命令行（--selftest/--render/--export-text/--probe/--export-video/--ui-snapshot）
    xu_atlas.cj            # 图集 base64 解码、95 字符蒙版、256 项亮度查找表
    xu_ascii.cj            # 渲染引擎（Rec.709 亮度、墨量反解背景、4×8 蒙版插值）、TXT 字符画
    xu_png.cj              # 自研 PNG 编码（CRC32/Adler32/zlib 存储块），零第三方依赖
    xu_win32.cj            # Win32 FFI 声明层（结构体/常量/UTF-16 转换/GDI 绘制辅助）
    xu_proc.cj             # CreateProcessW + 匿名管道封装（可关闭 stdin、可终止进程）
    xu_ffmpeg.cj           # ffmpeg 定位、媒体探测、图片解码、编码器实测、同名避让
    xu_export.cj           # 字符视频导出 + 长视频完整性校验（本项目最关键模块）
    xu_gui.cj              # 主窗口：菜单、自绘控制面板、画布、播放/暂停/停止、状态栏
    xu_dialog.cj           # 打开/保存文件对话框、导出设置对话框（含进度/取消）、窗口截图
  runtime/cangjie/         # 仓颉 SDK（1.2.1，项目内）
  runtime/downloads/       # 下载的 SDK 安装包（可删除）
  ffmpeg/                  # 构建时生成的三个 ffmpeg exe 硬链接
  assets/                  # App.ico / App2.ico / atlas_base64.txt
  build/                   # 调试构建产物与界面截图
  dist/                    # Release 产物（exe + ffmpeg/ + assets/，可直接运行）
  dist_app/                # 单文件 exe 产物
  build.ps1                # 一键构建（UTF-8 BOM）
  README.md                # 本文档
```

---

## 3. 模块调用关系

```
                 ┌──────────────────────────────┐
                 │            main.cj           │
                 │  命令行解析 / 退出码 / 入口   │
                 └───────┬──────────────┬───────┘
        --render / --export-text        │ 无参数 或 --ui-snapshot
                         │              │
                         ▼              ▼
                 ┌──────────────┐  ┌──────────────┐
                 │ xu_ffmpeg.cj │  │  xu_gui.cj   │  主窗口 / 自绘面板 / 播放线程
                 │ 定位·探测·解码│  │ WndProc·GDI  │
                 └───┬──────┬───┘  └───┬──────┬───┘
                     │      │          │      │
        ┌────────────▼─┐  ┌─▼──────────▼┐  ┌──▼────────────┐
        │ xu_proc.cj   │  │ xu_ascii.cj │  │ xu_dialog.cj  │  文件框/导出框/截图
        │ 子进程+管道   │  │  渲染引擎    │  │ 模态消息循环   │
        └──────┬───────┘  └──┬───────┬──┘  └──┬───────┬────┘
               │             │       │        │       │
               │        ┌────▼───┐ ┌─▼──────┐ │  ┌────▼─────┐
               │        │xu_atlas│ │xu_png  │ │  │xu_export │ 导出+校验
               │        │ 图集   │ │PNG编码  │ │  │  长视频   │
               │        └────────┘ └────────┘ │  └────┬─────┘
               │                              │       │
               └──────────► ffmpeg/ffprobe ◄─┴───────┘
                 ┌──────────────────────────────┐
                 │        xu_win32.cj           │  Win32 FFI（所有窗口/GDI/进程都经过它）
                 └──────────────────────────────┘
```

数据流（导出视频，最关键的一条链）：

```
源视频 ──ffmpeg(-vf scale=列:行,fps=N)──► rawvideo RGB24 管道
      ──► xuRenderGrid（查表 + 4×8 蒙版插值）──► BGRA/RGB 位图
      ──► ffmpeg 编码进程 stdin（libx264/x265 或 NVENC/QSV/AMF）
      ──► 临时文件 .name-ascii-<随机码>.mp4 ──► 帧数/时长校验 ──► MoveFileEx 原子改名
```

---

## 4. 功能清单（与原版 task6_3 对齐）

1. **打开视频**：mp4/avi/mkv/mov/wmv/flv/webm/m4v/ts/3gp，ffmpeg 解码后逐帧转彩色字符画实时播放。
2. **打开图片**：bmp/png/jpg/jpeg/gif/webp/tif，直接渲染一帧预览。
3. **播放 / 暂停 / 停止**，暂停后从原位置继续；原声用 `ffplay -volume` 输出。
4. **帧率 1~60**（默认 24），**列数 10~800**（默认 300），字符格固定 4×8，画面比例不变。
5. **背景颜色填充**开关：开=每格用同色暗光补齐底色；关=纯黑底只显示彩色笔画。
6. **保存 PNG**（自研编码器）/ **JPEG**（走 ffmpeg），**导出 TXT** 字符画。
7. **导出整段字符视频**：H.264/HEVC、MP4/MKV、帧率、列数、质量三档、
   NVENC/QSV/AMF 自动尝试并回退 libx264/libx265、音频开关、背景填充开关、
   进度条 + 取消。
8. **界面**：顶部菜单（文件/播放/视图/帮助）、中央画布（等比最大填充、空状态提示）、
   右侧控制面板（6 按钮 + 3 滑块 + 1 复选框 + 版本说明 + 署名）、底部状态栏
   （左=提示，右=`列×行 · 字符 4×8 px · 输出 W×H · 徐某`）。
9. **交互**：拖拽文件进窗口打开；快捷键 `Ctrl+O/S/E/T`、`空格`、`Ctrl+Q`。
10. **命令行**：`--selftest / --render / --export-text / --probe / --export-video / --ui-snapshot`。

---

## 5. 长视频截断 bug 的修复（SPEC §3 强制项）

| 修复项        | 实现位置                            | 做法                                                                                            |
|------------|---------------------------------|-----------------------------------------------------------------------------------------------|
| ① 音频不再决定截断 | `xu_export.cj`                  | 音频输入加 `-af apad`（无限补静音）后再 `-shortest`，由**视频帧数**收尾                                             |
| ② 不覆盖同名文件  | `xu_export.cj` / `xu_ffmpeg.cj` | 先写同目录临时文件 `.名字-ascii-<随机码>.ext`，成功后 `MoveFileExW(REPLACE_EXISTING)` 原子改名；目标已存在则自动追加 `_1`、`_2` |
| ③ 帧数校验     | `xu_export.cj`                  | 64 位帧计数；解码器退出码必须为 0；`实际帧数 ≥ 期望×0.98`，否则删临时文件并报「导出中断」                                          |
| ④ 时长复检     | `xu_export.cj`                  | 完成后 ffprobe 读产物时长，与 `帧数/fps` 比对，容差 1.5%（且不小于 0.5 秒），不符即判失败并删除                                 |
| ⑤ 管道背压     | `xu_proc.cj`                    | `WriteFile` 阻塞写形成背压；写失败/管道断开立即终止两个子进程并清理                                                      |
| ⑥ 流式处理     | `xu_export.cj`                  | 一次只持有一帧网格（列×行×3），不缓存整段视频                                                                      |
| ⑦ 取消       | `xu_export.cj` / `xu_dialog.cj` | `XuExportControl.killAll()` 从界面线程直接 `TerminateProcess`，唤醒阻塞读；临时文件删除，提示「已取消」                   |

实测验证（`--selftest` 自动跑）：造 **4 秒画面 + 1 秒音频** 的源视频 → 导出结果
**4.00 秒 / 40 帧**（不是 1 秒），再次同名导出生成 `out_1.mp4`，原文件未变。

---

## 6. 构建（Release，实测命令）

```powershell
cd cangjie-desktop
powershell -ExecutionPolicy Bypass -File build.ps1
```

`build.ps1` 依次完成：

1. 校验 `runtime\cangjie\bin\cjc.exe`，设置 `CANGJIE_HOME`/`PATH`（与官方 `envsetup.bat` 一致）；
2. 把 `shared\ffmpeg\bin\{ffmpeg,ffprobe,ffplay}.exe` **硬链接**到 `cangjie-desktop\ffmpeg\`；
3. 复制 `App.ico`、`App2.ico`、`atlas_base64.txt` 到 `assets\`；
4. 静态编译：

```powershell
$files = (Get-ChildItem .\src\*.cj).FullName
& "$env:CANGJIE_HOME\bin\cjc.exe" $files -o .\dist\xu_ascii_cangjie.exe -O2 -s `
    --static --static-std --link-options "-luser32 -lgdi32 -lcomdlg32 -lshell32 -static"
```

5. 运行 `dist\xu_ascii_cangjie.exe --selftest`（失败则构建失败）；
6. 用 `shared\pack_sfx.py` 打包单文件 exe 到 `dist_app\`。

实测输出（关键行）：

```
编译器：Cangjie Compiler: 1.2.1 (cjnative) Target: x86_64-w64-mingw32
硬链接 ffmpeg.exe -> ...\shared\ffmpeg\bin\ffmpeg.exe
资源已就绪：assets\App.ico, assets\App2.ico, assets\atlas_base64.txt
编译成功：...\dist\xu_ascii_cangjie.exe（3.8 MB，6.1 秒）
packed 8 files -> ...\dist_app\xu_ascii_cangjie_single.exe (641.6 MB)
```

产物：

| 产物                                     | 大小                       | 说明                                                                              |
|----------------------------------------|--------------------------|---------------------------------------------------------------------------------|
| `dist\xu_ascii_cangjie.exe`            | **3,963,904 字节（3.8 MB）** | 静态链接，只依赖 `KERNEL32/USER32/GDI32/COMDLG32/SHELL32/msvcrt/dbghelp/WS2_32` 等系统 DLL |
| `dist\ffmpeg\*.exe`                    | 3×≈220 MB                | 硬链接，不额外占空间                                                                      |
| `dist_app\xu_ascii_cangjie_single.exe` | **641.6 MB**             | 单文件：启动器 + 程序 + ffmpeg + 图标资源                                                    |

> 构建仅 6 秒，是因为 3.8 MB 的静态 exe 编译快；单文件 641 MB 主要是 ffmpeg/ffprobe/ffplay。

---

## 7. 实测记录（本机真实执行）

### 7.1 编译器

```
Cangjie Compiler: 1.2.1 (cjnative)
Target: x86_64-w64-mingw32
Cangjie Project Manager: 1.2.1
```

### 7.2 命令行实测

```powershell
# 媒体探测（中文路径，含音轨）
.\xu_ascii_cangjie.exe --probe "..\..\测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4"
video 1920x1080 duration=30.000 audio=1

# 渲染 PNG（120 列）
.\xu_ascii_cangjie.exe --render "..\..\测试视频图片\App.png" out_render.png 120
rendered out_render.png 480x480          # ffprobe 复核：480×480 rgb24

# 导出 TXT（100 列）
.\xu_ascii_cangjie.exe --export-text "..\..\测试视频图片\App.png" out.txt 100
exported out.txt (5050 chars)

# 导出视频（120 列 / 24fps / CPU / H.264 / 中质量 / 填充 / MP4）
.\xu_ascii_cangjie.exe --export-video "..\..\测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4" ..\output\demo.mp4 120 24 cpu h264 1 1 mp4
exported ..\output\demo.mp4 encoder=libx264 frames=720     # 30s × 24fps = 720 帧
```

连续三次导出到同一路径（验证防覆盖）：

```
exported ..\output\demo.mp4   encoder=libx264 frames=720
exported ..\output\demo_1.mp4 encoder=libx264 frames=720
exported ..\output\demo_2.mp4 encoder=libx264 frames=720
demo.mp4 / demo_1.mp4 / demo_2.mp4 均为 4,578,491 字节；ffprobe 时长 30.000000 秒
```

### 7.3 硬件编码与 HEVC/MKV 实测（本机有 NVIDIA 显卡，NVENC 真实可用）

```powershell
# HEVC + MKV + 自动加速 + 低质量 + 不填充（60 列 / 12fps）
.\xu_ascii_cangjie.exe --export-video "<视频>" ..\output\hevc.mkv 60 12 auto hevc 2 0 mkv
正在检测编码器 hevc_nvenc
使用 hevc_nvenc 导出
exported ..\output\hevc.mkv encoder=hevc_nvenc frames=360

# H.264 + MP4 + 自动加速（60 列 / 12fps）
.\xu_ascii_cangjie.exe --export-video "<视频>" ..\output\auto.mp4 60 12 auto h264 2 1 mp4
正在检测编码器 h264_nvenc
使用 h264_nvenc 导出
exported ..\output\auto.mp4 encoder=h264_nvenc frames=360
```

ffprobe 复核：

```
hevc.mkv : codec=hevc 240x136 + aac, format=matroska, duration=30.015
auto.mp4 : codec=h264 240x136 + aac, format=mp4,      duration=30.000
```

说明：`auto` 会先实测 `h264_nvenc / hevc_nvenc`，成功就直接用；显卡不可用时自动回退
`libx264 / libx265`（自检固定 CPU，保证任何机器都能跑通）。

### 7.4 `--selftest` 完整输出

```
== 徐某 ASCII 仓颉版自检开始 ==
[ok] 图集加载 blob=3391 order=95 lookup=256
[ok] 渲染尺寸 480x272（120 列 × 34 行）
[ok] TXT 字符画 4114 字符
[ok] 错误路径返回空结果，未崩溃
[ok] PNG 编码成功（自研 zlib 存储块）
[ok] ffmpeg ...\cangjie-desktop\ffmpeg\ffmpeg.exe
[ok] 生成 4 秒视频 + 1 秒音频（320x240）
[ok] 长视频/短音频导出 4.00s，40 帧，编码器 libx264
[ok] 同名导出自动改名为 _1，未覆盖旧文件
== 自检全部通过 ==
```

### 7.5 GUI 截图（`--ui-snapshot` 真实窗口抓图）

```
.\xu_ascii_cangjie.exe --ui-snapshot "..\..\测试视频图片\App.png" ui.png 120
snapshot ui.png 1258x734
.\xu_ascii_cangjie.exe --ui-snapshot "..\..\测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4" ui_video.png 160
snapshot ui_video.png 1258x734
```

* `build/ui.png`：图片模式，画布显示 480×480 字符画，面板显示「列数 120 / 帧率 24 fps / 音量 50 / 背景颜色填充」，
  状态栏右「120×60 · 字符 4×8 px · 输出 480×480 · 徐某」。
* `build/ui_video.png`：视频播放中，按钮已变「暂停」，状态栏「正在播放：世界很温柔—《龙族》上杉绘梨衣~1.mp4」，
  右下「160×45 · 字符 4×8 px · 输出 640×360 · 徐某」，证明解码线程 + 定时器刷新链路正常。

### 7.6 单文件 exe 解压验证

```powershell
cd cangjie-desktop\dist_app
Remove-Item -Recurse -Force .\xu_ascii_cangjie_single_runtime   # 先清空，确保是全新解压
Start-Process .\xu_ascii_cangjie_single.exe -ArgumentList @("--render","<图片绝对路径>","<输出绝对路径>","90")
# 2.2 秒后输出文件出现：360×360 PNG（90 列 × 4 像素），389,253 字节
```

解压目录内容（`<exe去扩展名>_runtime`）：

```
xu_ascii_cangjie.exe        3,963,904
assets\App.ico               416,534
assets\App2.ico              416,783
assets\atlas_base64.txt        4,524
ffmpeg\ffmpeg.exe        222,064,128
ffmpeg\ffplay.exe        223,574,016
ffmpeg\ffprobe.exe       221,858,816
.payload_xxxxxxx                   0   ← 解压完成标记（名字含负载长度），第二次启动秒开
合计 8 个文件、672,298,705 字节
```

---

## 8. 目标机器零依赖运行验证

1. 只拷贝**一个** `xu_ascii_cangjie_single.exe` 到任意目录（U 盘、桌面均可）。
2. 双击 → 会自动在同级新建 `xu_ascii_cangjie_single_runtime\` 并释放程序 + ffmpeg + 图标，
   然后启动主界面（启动器不等待、不弹黑框）。
3. 拖入一个视频 → 应立即播放字符画；打开「导出视频」可直接导出（ffmpeg 来自释放目录）。
4. 目标机器要求：Windows 10/11 x64；**不需要**安装仓颉 SDK、.NET、VC++ 运行库、ffmpeg。
   （静态链接了仓颉运行时与 MinGW 运行库，仅调用系统 DLL。）

---

## 9. 常见问题（FAQ）

**Q1：提示「未找到 ffmpeg」？**
按顺序查找：环境变量 `XU_FFMPEG`（可指目录或 exe）→ exe 同级 `ffmpeg\` → exe 同级 →
`bin\` → 上一级 `ffmpeg\` → `C:\ffmpeg\bin` → `C:\Program Files\ffmpeg\bin` → `PATH`。
导出对话框右侧「定位...」可手动选择 `ffmpeg.exe`，选择后写入 `xu-ascii-cangjie.ini` 记住。

**Q2：导出很久但最后提示「导出中断」？**
这是**故意**的：帧数 < 期望×0.98 或产物时长与 `帧数/fps` 差超过 1.5% 就会判定不完整并删除残片，
绝不谎报「已完成」。常见原因是磁盘满、显卡编码中途失效（会自动回退 CPU 重试）、源文件损坏。

**Q3：同名导出会覆盖吗？**
不会。永远写临时文件再原子改名；目标存在时自动生成 `xxx_1.mp4`、`xxx_2.mp4`。

**Q4：单文件 exe 为什么 640 MB？**
里面打包了 `ffmpeg/ffprobe/ffplay` 三个静态构建（每个约 220 MB），以及仓颉静态运行时。
释放位置固定为「单文件 exe 同级的 `<名字>_runtime`」，删掉即可完全卸载。

**Q5：命令行输出看不到？**
单文件 exe 是 GUI 子系统启动器（不等待子进程），命令行请直接运行 `dist\xu_ascii_cangjie.exe`。

**Q6：为什么界面是自绘的？**
仓颉目前没有 Windows 官方 GUI 框架；本项目用 `foreign func` 直接调用 Win32，
WndProc 用仓颉 `@C` 函数作为 `CFunc` 回调传给 `RegisterClassExW`，全部界面代码仍是仓颉。

**Q7：编码器加速怎么选？**
对话框「加速」：自动 = 依次实测 NVENC → QSV → AMF → libx264/libx265（用 1 帧黑画面真实编码判定，
比查 `-encoders` 列表可靠）。想稳定复现就选 CPU。

---

## 10. 说明与未验证项

* **Windows 版仓颉 SDK 可用**：本机已成功 `cjc 1.2.1` 编译、运行、打包，不存在「只能在 Linux 编译」的限制；
  因此未使用 WSL 交叉验证（本机 WSL 也未安装发行版）。
* **NVENC 已实机验证**：本机 NVIDIA 显卡上 `h264_nvenc` / `hevc_nvenc` 均成功导出 360 帧
  （H.264→MP4、HEVC→MKV，含 AAC 音频），时长校验通过。
* 未验证项（受构建环境限制，如实标注）：
    * **QSV / AMF**：本机只有 NVIDIA 显卡，Intel QSV 与 AMD AMF 未实测；
      代码与 NVENC 走同一条「先实测、失败回退 CPU」的路径；
    * 导出对话框的鼠标交互（浏览 / 开始 / 取消按钮、拖动）未做自动化点击测试，逻辑经静态走查；
      主窗口渲染、播放、探测、导出、截图均已实机验证；
    * README 的多语种 / Word / PPT 版本不在本次交付范围（本任务只要求中文 `README.md`）。
