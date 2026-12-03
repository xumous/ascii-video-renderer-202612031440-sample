# 徐某 ASCII 视频渲染器 · C# .NET WinForms 版（csharp-winforms）

把视频/图片实时渲染成**彩色字符画**，并能把整段视频导出成字符画视频的桌面工具。
本目录是原 Qt 项目 `task6_3` 的 **C# / .NET 8 / WinForms** 重写实现，遵守 `SPEC.md` 的
功能基线、渲染算法、导出流程与“长视频不截断”修复规范，界面风格为默认系统样式。

- 目标框架：`net8.0-windows`（WinForms）
- 产物：自包含单文件 exe（`PublishSingleFile` + 自解压壳），目标机器**零依赖**
- 署名：徐某

---

## 1. 目录结构

```
csharp-winforms/
  src/
    Program.cs                    入口：命令行模式（--selftest/--render/...）与 GUI 模式分发
    SelfTest.cs                   --selftest 自检（渲染/文本/探测/长视频截断/同名不覆盖）
    MainForm.cs                   主窗体：菜单、画布、控制面板、状态栏、拖拽、快捷键、导出调度
    Engine/
      AtlasData.cs                3391 字节图集（base64，来自 shared/AtlasData.cs，禁止手改）
      XuMouAsciiEngine.cs         渲染引擎：图集解码、行数换算、格子渲染、文本字符画、存图
      BilinearResampler.cs        三角形（双线性）可分离缩放器，降采样带抗锯齿
    Media/
      FfmpegTools.cs              ffmpeg/ffprobe/ffplay 定位、记忆路径、子进程封装、日志末尾
      MediaProbe.cs              ffprobe JSON / ffmpeg 文本兜底探测、编码器实测、质量参数
      PlaybackEngine.cs           播放引擎：ffmpeg 解码原始帧 + ffplay 播放原声 + 后台读帧
      ImageLoader.cs              图片 → RGB24（GDI+ 优先，webp 等回退 ffmpeg）、TXT 落盘
    Export/
      VideoExporter.cs            导出流水线（解码→渲染→编码→临时文件→校验→原子改名）
    Ui/
      AsciiCanvas.cs              字符画画布（黑底、等比居中、最近邻放大、空状态提示）
      AboutDialog.cs              “关于”对话框（版本说明 + ffmpeg 路径 + 署名）
      ExportDialog.cs             导出设置对话框 + 导出进度/取消对话框
  assets/App.ico, App2.ico        两个图标版本（构建时分别嵌入 exe 与自解压壳）
  ffmpeg/ffmpeg.exe|ffprobe.exe|ffplay.exe   构建时从 shared 建立的硬链接
  XuMouAscii.csproj               工程文件（net8.0-windows / WinForms / 单文件发布参数）
  build.ps1                       一键构建脚本（发布 + 打包 + 可选自检）
  dist_app/                       最终单文件产物（两个图标版本）
```

### 调用关系

```
Program.Main
 ├─(无参数/单文件参数)→ MainForm ──┬─ PlaybackEngine ── FfmpegTools(ffmpeg/ffplay)
 │                                │        └─ XuMouAsciiEngine（网格→位图）
 │                                ├─ ImageLoader ── XuMouAsciiEngine（图片→位图）
 │                                ├─ XuMouAsciiEngine.SaveBitmap（PNG/JPEG）
 │                                ├─ XuMouAsciiEngine.TextArtGrid（TXT）
 │                                └─ ExportDialog → ExportProgressDialog → VideoExporter
 │                                                  ├─ MediaProbe（探测/编码器实测）
 │                                                  ├─ XuMouAsciiEngine.RenderGridRgb
 │                                                  └─ FfmpegTools（解码/编码两个子进程）
 └─(带 -- 参数)→ SelfTest / --render / --export-text / --probe / --export-video
```

---

## 2. 功能

- **打开 / 拖入**视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v/ts…）：ffmpeg 解码 `cols×rows` 的
  RGB24 原始帧，逐帧渲染成彩色字符画；声音由 `ffplay` 子进程同步播放。
- **播放 / 暂停 / 停止**；暂停后再次播放从原位置继续（`-ss` 快定位）。
- **列数滑块 10~800（默认 300）**：字符格固定 4×8 像素，行数按原视频宽高比自动换算，
  画面比例始终不变（`rows = round(cols·srcH·4 / (srcW·8))`）。
- **帧率 1~60（默认 24）**、**音量 0~100（默认 50）**。
- **背景颜色填充开关**：开=每个字符格用同色暗光补底色；关=纯黑底只显示彩色笔画。
- **保存当前字符画** PNG/JPEG；**导出当前画面 TXT**。
- **导出整段字符视频**：H.264/HEVC、MP4/MKV、帧率、列数、质量三档（高/中/低）、
  GPU 编码（NVENC/QSV/AMF，**自动回退** libx264/libx265）、保留音频、背景填充，
  带进度对话框与“取消”。
- **状态栏**：左=操作提示，右=`列×行 · 字符 4×8 px · 输出 W×H px · 徐某`。
- **拖拽**文件到窗口即打开；快捷键 `Ctrl+O/S/E/T/Q`、空格（播放/暂停）。
- **关于对话框**：版本说明、当前 ffmpeg 路径、署名“徐某”。

---

## 3. 构建

### 3.1 环境

| 依赖         | 说明                                                                           |
|------------|------------------------------------------------------------------------------|
| .NET 8 SDK | `dotnet --info` 应显示 `8.x` 或更高（更高版本 SDK 可编译 net8.0 目标）                        |
| Python 3   | 仅用于 `shared/pack_sfx.py` 打单文件（用标准库，无需 pip 包）                                 |
| MinGW gcc  | `shared/sfx_launcher.c` 编译自解压 stub（脚本内固定 `C:\Qt2025\Tools\mingw1310_64\bin`） |
| ffmpeg     | 已在 `shared/ffmpeg/bin/`，构建脚本自动硬链接到 `ffmpeg/`                                 |

### 3.2 一键构建（推荐）

```powershell
cd csharp-winforms
powershell -ExecutionPolicy Bypass -File build.ps1            # 生成两个图标版本
powershell -ExecutionPolicy Bypass -File build.ps1 -Verify    # 构建后自动跑 --selftest
```

脚本做的事：

1. 校验 `dotnet`；
2. 用 `New-Item -ItemType HardLink` 把 `shared\ffmpeg\bin\{ffmpeg,ffprobe,ffplay}.exe`
   硬链接到 `ffmpeg\`（同一份磁盘数据，不额外占空间）；
3. 对 `assets\App.ico` 与 `assets\App2.ico` 各发布一次：

```powershell
dotnet publish XuMouAscii.csproj -c Release -r win-x64 --self-contained true `
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true `
  -p:ApplicationIcon="assets\App.ico" -o dist\publish_XuMouAscii_App
```

4. 把 `ffmpeg\*.exe` 拷进发布目录的 `ffmpeg\`，再用打包器封成单个 exe：

```powershell
python ..\shared\pack_sfx.py --folder dist\publish_XuMouAscii_App `
  --entry XuMouAscii.exe --output dist_app\XuMouAscii_App.exe --icon assets\App.ico
```

产物：`dist_app\XuMouAscii_App.exe`（App.ico）、`dist_app\XuMouAscii_App2.exe`（App2.ico）。

### 3.3 只想要普通单文件 exe（不加自解压壳）

```powershell
dotnet build -c Release
dotnet publish XuMouAscii.csproj -c Release -r win-x64 --self-contained true `
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -o dist\publish_plain
Copy-Item -Recurse -Force ffmpeg dist\publish_plain\ffmpeg
# 运行：dist\publish_plain\XuMouAscii.exe
```

这时 `XuMouAscii.exe` 与 `ffmpeg\` 必须放在同一目录（程序优先从自己旁边的 `ffmpeg\` 找工具）。

---

## 4. 命令行（便于自动化验收）

```
XuMouAscii.exe --selftest
XuMouAscii.exe --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
XuMouAscii.exe --export-text <图片> <输出txt> [列数]
XuMouAscii.exe --probe <视频>
XuMouAscii.exe --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
XuMouAscii.exe --ui-snapshot <图片> <输出png> [列数]   （等同 --render）
XuMouAscii.exe <媒体文件>                               （启动界面并直接打开该文件）
```

说明：程序是 GUI 子系统（双击不弹黑框），命令行输出通过 `AttachConsole(父进程)` 接回控制台。
在 PowerShell 里需要等它跑完再取退出码，请用：

```powershell
$p = Start-Process .\dist_app\XuMouAscii_App.exe -ArgumentList '--selftest' -Wait -PassThru -NoNewWindow
$p.ExitCode     # 0 = 通过
```

自解压壳（`dist_app\*.exe`）有两个已知特性（壳由只读的 `shared/sfx_launcher.c` 生成）：

1. 它启动内部程序后**立即返回，不等待子进程**，因此它的退出码恒为 0、控制台也无输出。
   真正要判定自检结果请看 `<解压目录>\console.log`（即 `XuMouAscii_App_runtime\console.log`），
   最后一行 `=== 自检通过（0 项失败）===` 才是有效结论；
2. 它把内部程序的工作目录设为**解压目录**，所以命令行里的相对路径会解析到解压目录下，
   请一律使用**绝对路径**。需要真实退出码时，用 `dist\publish_*\XuMouAscii.exe`（普通单文件 exe，
   由 `build.ps1 -KeepPublish` 保留，或按 3.3 节自行发布）。

`--selftest` 会验证：

1. 图集加载与行数换算（1920×1080/300 列 = 84 行）；
2. 生成渐变图 → 渲染 PNG：尺寸必须是 `列数×4 × 行数×8`、内容非空、颜色丰富、
   关闭背景填充后黑像素明显增多；
3. 同一张图导出 TXT：行数/列数与渲染一致、内容非空；
4. 错误路径：不存在的图片/视频必须被判失败，导出必须抛异常；
5. **长视频截断修复**：用 lavfi 造“4 秒视频 + 1 秒音频”的源，导出后产物时长必须约 4 秒
   （修复前会被 1 秒音轨砍成 1 秒）；
6. **同名不覆盖**：同名再导出必须生成 `_1`，且旧文件仍在。

任一步失败，退出码为 1 并保留现场目录（路径打印在输出里）。

---

## 5. 渲染算法（与其它版本逐字一致）

1. **图集**：可打印 ASCII 32~126 共 95 个字符，等宽粗体，6 倍超采样绘制后缩到 4×8；
   alpha 均值 = 墨量 coverage；按 coverage 升序排序。数据 = 95×32 字节蒙版 + 95 字节字符顺序
    + 256 字节亮度查找表，共 **3391 字节 base64**，内嵌在 `src/Engine/AtlasData.cs`。
2. **查找表**：`target = min(luma/255, 0.82)`，取 `coverage ≤ target` 的最后一个字符。
3. **亮度**：`luma = (0.2126R + 0.7152G + 0.0722B)/255`（Rec.709）。
4. **每格**：`wantFg = min(1, luma + 0.26)`；`fg = scaleColor(src, wantFg)`；
   填充时 `bgY = clamp((luma - cov·wantFg)/(1-cov), 0, 1)`，`bg = scaleColor(src, bgY)`，
   否则 `bg = 黑`；用 4×8 alpha 蒙版在 bg→fg 间线性插值，输出不透明像素。
5. **缩放**：源帧缩到 `cols×rows` 用可分离三角形（双线性）滤波，核半径随缩放倍数放大，
   降采样时等价低通，不会摩尔纹。
6. 输出位图 `cols·4 × rows·8`。

> 与 Python 版逐像素对比（同一张 480×480 测试图、120 列）：平均通道误差 0.8/255，
> 像素差 >8 的比例 0.72%，字符差异 1.2%（都发生在亮度查找表临界值上，肉眼不可见）。

---

## 6. 长视频导出 bug 的根因与修复

**原版现象**：视频很长时导出中途结束，文件只含前几十分钟，程序却提示“已完成”；
再次同名导出会把上一次的文件覆盖。

**根因**

1. `-shortest` 让输出在**较短的音频流**结束处截断（长视频里音频比视频短很常见），
   视频被提前砍断，而 ffmpeg 正常退出，程序误判成功；
2. 输出直接用 `-y` 覆盖，且没有帧数/时长校验，截断产物被当成完整结果；
3. 双进程管道没有区分“解码器提前 EOF”“写管道失败”，错误被吞掉。

**修复（`src/Export/VideoExporter.cs` 逐条实现）**

| 规范要求        | 实现                                                       |
|-------------|----------------------------------------------------------|
| 音频不决定截断     | `-af apad`（无限补静音）+ `-shortest`，由**视频流结束**收尾              |
| 临时文件 + 原子改名 | 同目录 `.名字-ascii-随机码.ext`，成功后 `File.Move` 原子改名             |
| 同名不覆盖       | `UniquePath()` 自动追加 `_1`、`_2`…，从不覆盖                      |
| 逐帧计数校验      | 64 位计数；`frames < 期望(duration×fps)×0.98` → 报“导出中断”并删临时文件  |
| 解码退出码       | 必须为 0，否则报解码失败                                            |
| 产物时长校验      | 编码后用 ffprobe 读时长，与“帧数/fps”及**源时长**比对，容差 1.5%（至少 0.5s）    |
| 管道背压        | 只在 stdin 阻塞写入，捕获 `IOException`（BrokenPipe），stderr 异步读防死锁 |
| 内存恒定        | 逐帧流式渲染，不缓存整段视频，缓冲区只有一帧网格                                 |
| 取消          | 杀解码+编码两个进程、删除临时文件、提示“已取消”                                |

并发安全：渲染逐帧进行，进度按“已写帧数/期望帧数”通过 `BeginInvoke` 上报，取消按钮只置信号。

---

## 7. 零依赖（目标机器）验证

1. 把 `dist_app\XuMouAscii_App.exe` 单独拷到一台**没装 .NET、没装 ffmpeg** 的 Windows 10/11 x64 机器；
2. 双击运行：首次会把自己解压到与 exe 同级的 `XuMouAscii_App_runtime\`（随后台进程完成，约需数秒）；
3. 界面能打开、拖入视频能播放、能导出，即说明零依赖成立；
4. 也可以直接跑自检：

```powershell
$p = Start-Process .\XuMouAscii_App.exe -ArgumentList '--selftest' -Wait -PassThru
$p.ExitCode     # 0
```

同一目录下应出现 `XuMouAscii_App_runtime\`，里面是解压出来的 `XuMouAscii.exe` 与 `ffmpeg\`
（自包含 .NET 运行时也已释放，所以不再需要系统装 .NET）。

---

## 8. 常见问题（FAQ）

**Q1. 提示“未找到 ffmpeg / ffprobe”？**
把 `ffmpeg.exe`、`ffprobe.exe`、`ffplay.exe` 放到 exe 同级的 `ffmpeg\` 目录；
或在导出对话框点“定位 ffmpeg…”手动选 `ffmpeg.exe`，程序会跑一次 `-version` 校验后记住
（存放于 `%APPDATA%\XuMouAscii\ffmpeg.txt`）。
查找顺序：程序目录 `ffmpeg\` → 环境变量 `XU_FFMPEG` → 记忆路径 → 程序目录 → 常见安装目录 → PATH。

**Q2. 导出的视频比原视频短 / 提示“导出中断”？**
这是保护机制：程序逐帧计数并校验产物时长，一旦不足期望帧数的 98% 或时长偏差超过 1.5%
就报错并删除临时文件，绝不把残缺文件当成“已完成”。常见原因是磁盘空间不足、显卡编码器
中途失败（会自动回退 CPU 重试）、源文件损坏。看提示里的“只得到 N 帧，期望约 M 帧”即可判断。

**Q3. GPU 编码一定更快吗？**
不一定。程序会先用 1 帧黑画面实测编码器（比查 `-encoders` 列表可靠），不可用就自动回退
`libx264` / `libx265`；导出结果对话框会显示**实际使用的编码器**。

**Q4. 单文件 exe 为什么会解压出 `_runtime` 目录？**
.NET 自包含单文件 + 随包 ffmpeg 无法在内存里直接运行（需要真实文件路径），所以用自解压壳
把内容释放到 `<exe去扩展名>_runtime\` 再启动。删除 exe 时一并删掉这个目录即可。

**Q5. 窗口缩放后字符画变模糊？**
字符画用**最近邻**放大以保持 4×8 笔画锐利；如果窗口比字符画小则按比例缩小。
想要更高清晰度，请调大“字符列数”（导出时的列数独立可设）。

**Q6. 支持竖屏（旋转）视频吗？**
支持。ffprobe 会读 `rotation` / `side_data.rotation`，90°/270° 时自动交换宽高，
行数换算不会变形。

**Q7. webp 图片打不开？**
GDI+ 不认 webp，程序会自动回退用随包 ffmpeg 解码一帧，仍然渲染成字符画。

**Q8. 导出报“输出文件不能与原视频相同”？**
本程序不会覆盖源文件，也不覆盖任何已存在的目标文件（自动加 `_1`），请换一个输出名。

---

## 9. 快捷键

| 快捷键      | 功能                |
|----------|-------------------|
| `Ctrl+O` | 打开视频              |
| `Ctrl+S` | 保存当前字符画（PNG/JPEG） |
| `Ctrl+E` | 导出字符视频            |
| `Ctrl+T` | 导出当前画面 TXT        |
| `Ctrl+Q` | 退出                |
| `空格`     | 播放 / 暂停           |

---

徐某 · 2026
