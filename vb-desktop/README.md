# 徐某 ASCII 视频渲染器 · VB.NET WinForms 版（vb-desktop）

> 本项目是 `task6_3`（徐某 ASCII 字符视频播放 / 导出器）全平台重写计划的 **VB.NET 桌面版**。
> 目标框架 **net8.0-windows**，UI 用 **Windows Forms**，源码全部位于 `src/`，
> 每一行可执行代码都带中文注释，署名 **徐某**。
> 渲染算法、ffmpeg 参数、长视频修复逻辑与 `python-tk` / `csharp-winforms` 等版本逐条对齐
> （见根目录 `SPEC.md` 第 2、3、7 节），因此任意版本产出的字符画逐像素一致。

---

## 1. 功能一览

| 类别    | 能力                                                                                                                 |
|-------|--------------------------------------------------------------------------------------------------------------------|
| 打开素材  | 打开 / 拖入视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v/ts/mpg…）、打开图片（bmp/png/jpg/jpeg/gif/webp/tif）                            |
| 实时播放  | 随包 ffmpeg 解码 `rawvideo rgb24` → 逐帧渲染彩色字符画；ffplay 独立播放原声                                                            |
| 播放控制  | 播放 / 暂停 / 停止，暂停可续播（记录秒级位置），播完自动回到“可重播”状态                                                                           |
| 参数    | 列数 10~800（默认 300，滑块）、帧率 1~60（默认 24）、音量 0~100（默认 50）、背景颜色填充开关                                                       |
| 显示    | 黑底画布，等比最大填充窗口，最近邻放大保持笔画锐利；窗口缩放自适应；空状态提示拖入                                                                          |
| 导出静态  | 保存当前字符画为 PNG（无损）/ JPEG（质量 90）；导出当前画面 TXT 字符画                                                                       |
| 导出视频  | H.264 / HEVC、MP4 / MKV、帧率 / 列数 / 质量三档（CRF 或码率）、NVENC / QSV / AMF 硬件加速（失败自动回退 libx264 / libx265）、保留音频、背景填充；进度条 + 取消 |
| 长视频保障 | `-af apad` + `-shortest` 由视频收尾；帧数校验 98%；产物时长校验 1.5%；临时文件原子改名；同名自动 `_1` 绝不覆盖                                        |
| 命令行   | `--selftest` / `--render` / `--export-text` / `--probe` / `--export-video` / `--ui-snapshot` / `--help`            |
| 署名    | 标题栏、状态栏右侧、关于对话框均显示“徐某”                                                                                             |

快捷键：`Ctrl+O` 打开视频、`Ctrl+S` 保存 PNG、`Ctrl+E` 导出视频、`Ctrl+T` 导出 TXT、
`空格` 播放/暂停、`Ctrl+Q` 退出。

---

## 2. 目录结构

```
vb-desktop/
  src/                     # 全部源码（VB.NET）
    XuMouAscii.vbproj      # 工程文件（net8.0-windows / WinExe / UseWindowsForms）
    Program.vb             # 入口：GUI / 命令行分发、接管父控制台
    MainForm.vb            # 主窗体：菜单 + 画布 + 右侧控制面板 + 状态栏
    SelfTest.vb            # --selftest：24 项断言
    Engine/
      AtlasData.vb         # 内嵌图集常量（4524 字符 base64，解码后 3391 字节）
      BilinearResampler.vb # 可分离三角形核缩放（等价 PIL BILINEAR）
      XuMouAsciiEngine.vb  # 字符画渲染引擎（位图 / RGB24 / TXT 三种输出）
    Media/
      FfmpegTools.vb       # ffmpeg/ffprobe/ffplay 定位、路径记忆、子进程封装
      MediaProbe.vb        # ffprobe JSON / ffmpeg -i 文本探测、编码器实测与候选、质量参数
      ImageLoader.vb       # 图片读成 RGB24（GDI+ 优先，webp 回退 ffmpeg）、TXT 落盘
      PlaybackEngine.vb    # 播放引擎：ffmpeg 解码线程 + ffplay 音频
    Export/
      VideoExporter.vb     # 导出流水线（核心：长视频不截断修复）
    Ui/
      AsciiCanvas.vb       # 自绘画布（黑底 + 等比居中 + 提示文字）
      AboutDialog.vb       # 关于对话框（含 ffmpeg 实际路径）
      ExportDialog.vb      # 导出参数对话框 + 导出进度对话框
  assets/                  # App.ico / App2.ico（同时作为 exe 图标与窗体图标）
  ffmpeg/                  # 随包 ffmpeg / ffprobe / ffplay（构建时从 shared/ffmpeg/bin 建硬链接）
  build.ps1                # 一键构建：publish 单文件 → 打包成真正单文件 exe → 可选自检
  dist/                    # publish 中间目录（构建完默认清理）
  dist_app/                # 最终产物：XuMouAsciiVb_App.exe / XuMouAsciiVb_App2.exe
  README.md                # 本文件
```

---

## 3. 模块逻辑与调用关系

```
                       ┌──────────────────────────────┐
                       │ Program.vb  (Sub Main)       │
                       │ GUI 模式 / 命令行模式         │
                       └──────────────┬───────────────┘
                     ┌────────────────┴─────────────────┐
                     ▼                                  ▼
            ┌──────────────────┐            ┌────────────────────────┐
            │ MainForm.vb      │            │ SelfTest.vb            │
            │ 菜单/面板/画布   │            │ 24 项断言 → 退出码     │
            └───┬───┬───┬──────┘            └───────────┬────────────┘
                │   │   │                               │
      ┌─────────┘   │   └──────────┐                    │
      ▼             ▼              ▼                    ▼
 PlaybackEngine  AsciiCanvas   ExportDialog      VideoExporter
 (解码线程+ffplay) (自绘)       (参数/进度)        (解码→渲染→编码→校验)
      │              │              │                  │
      ├──────────────┴──────────────┴──────────────────┤
      ▼                                               ▼
 XuMouAsciiEngine  ─────────  BilinearResampler   MediaProbe / FfmpegTools
 (图集/亮度/蒙版插值)          (缩放)               (探测/编码器实测/子进程)
                                                       │
                                              ImageLoader (读图/写 TXT)
```

调用链要点：

1. **渲染链**：`ffmpeg -vf scale=cols:rows,fps=N -f rawvideo -pix_fmt rgb24` →
   `PlaybackEngine.ReadLoop`（只保留最新一帧，自动丢帧）→ `MainForm.PollFrame`（15ms 定时器，
   帧序号变化才渲染）→ `XuMouAsciiEngine.RenderGrid` → `AsciiCanvas.SetArt` → 屏幕。
2. **导出链**：`VideoExporter.Export` 先 `MediaProbe.Probe` 取分辨率和时长，算出行列与期望帧数，
   再对每个编码器候选 `MediaProbe.ProbeEncoder`（真编 1 帧黑画面）实测，
   通过后启动“解码进程 + 编码进程”，主循环逐帧 `RenderGridRgb` → 写编码器 stdin，
   结束后做帧数 / 文件大小 / 产物时长四重校验，最后 `File.Move` 原子改名。
3. **探测链**：`MediaProbe.Probe` 优先 `ffprobe -of json`，失败退回 `ffmpeg -i` 文本正则；
   两者都处理 `rotation`，竖拍视频会交换宽高，保证字符画不横过来。
4. **定位链**：`FfmpegTools.FindTool` 顺序 = 环境变量 `XU_FFMPEG` → `%APPDATA%\XuMouAscii\ffmpeg.txt`
   记忆路径 → `<程序目录>\ffmpeg` → `<程序目录>\ffmpeg\bin` → 程序目录 → `bin` → PATH → 常见安装目录。

---

## 4. 依赖与环境

| 依赖        | 版本要求                                           | 说明                        |
|-----------|------------------------------------------------|---------------------------|
| .NET SDK  | 8.0 或更高（本项目实测 10.0.100 编译 net8.0-windows 目标）   | 仅构建机需要；目标机器不需要            |
| Windows   | Win10 / Win11 x64                              | WinForms + System.Drawing |
| ffmpeg    | 随包分发（`shared/ffmpeg/bin` 里的 n9.0.2 essentials） | 目标机器零安装                   |
| Python    | 3.x（仅 `build.ps1` 打包阶段用）                       | 调用 `shared/pack_sfx.py`   |
| MinGW gcc | `C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe`     | `pack_sfx.py` 编译自解压壳 stub |

代码里没有任何 NuGet 第三方依赖：只用 BCL（System.Drawing / System.Text.Json / System.Diagnostics）。

---

## 5. 构建（本项目实测通过的命令）

```powershell
# 0. 进入工程目录
cd vb-desktop

# 1) 调试构建（快速验证语法）
dotnet build src\XuMouAscii.vbproj -c Release

# 2) 自包含单文件发布（目标机器无需 .NET 运行时）
dotnet publish src\XuMouAscii.vbproj -c Release -r win-x64 --self-contained true `
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -o dist\publish_test

# 3) 一键完整构建：两套图标 → 发布 → 打包成真正单文件 exe（可加 -Verify 跑自检）
powershell -ExecutionPolicy Bypass -File build.ps1 -Verify
```

实测结果（本机）：

| 阶段                   | 产物                                                 | 大小           |
|----------------------|----------------------------------------------------|--------------|
| `dotnet publish` 单文件 | `XuMouAscii.exe`（仍需旁置 `ffmpeg\`）                   | **156.1 MB** |
| `pack_sfx.py` 打包后    | `dist_app\XuMouAsciiVb_App.exe`（内含 exe + ffmpeg×3） | **793.1 MB** |
| 同上（第二图标）             | `dist_app\XuMouAsciiVb_App2.exe`                   | **793.1 MB** |

> 单文件策略：`PublishSingleFile` 只解决 .NET 运行时依赖，`ffmpeg` 三个 exe 体积巨大
> （合计约 620 MB）无法被 .NET 打包器吞进托管单文件，因此再用 `shared/pack_sfx.py`
> 把“发布目录”整体封进自解压壳（`XUPAYLD2` 格式），运行时解压到
> `<exe 去扩展名>_runtime\` 再启动内部 `XuMouAscii.exe`，从而得到**真正的一个 exe 文件**。
> 解压目录内容实测：`XuMouAscii.exe`(156.1 MB) + `ffmpeg\{ffmpeg,ffplay,ffprobe}.exe` + `console.log`。

---

## 6. 命令行契约（SPEC 第 7 节）

```
XuMouAscii.exe                        启动图形界面
XuMouAscii.exe <文件>                 启动界面并直接打开该文件
XuMouAscii.exe --selftest             完整自检（退出码 0 = 全部通过）
XuMouAscii.exe --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
XuMouAscii.exe --export-text <图片> <输出txt> [列数]
XuMouAscii.exe --probe <视频>
XuMouAscii.exe --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] \
                              [h264|hevc] [质量0-2] [填0/1] [mp4|mkv]
XuMouAscii.exe --ui-snapshot <图片> <输出png> [列数]     # 等同 --render
```

实测样例：

```
> XuMouAscii.exe --probe "...\世界很温柔—《龙族》上杉绘梨衣~1.mp4"
宽=1920 高=1080 时长=30.000 音频=1
详情：1920×1080 · 30.00s · 含音轨
ffmpeg：...\vb-desktop\dist_app\XuMouAsciiVb_App_runtime\ffmpeg\ffmpeg.exe

> XuMouAscii.exe --render "...\上杉绘梨衣~1.png" out.png 300 4 8 1
已渲染：...\out.png（1200×672，300 列 × 84 行，填充=开）

> XuMouAscii.exe --export-video "src.mp4" "out.mp4" 60 10 cpu h264 2 1 mp4
开始导出：60 列 · 10fps · H.264 · MP4 · 质量档 2 · 编码器偏好 cpu
  [  0%] 正在检测编码器 libx264（GPU 不可用会自动回退 CPU）
  [100%] 导出完成，共 300 帧
导出完成：...\out.mp4
  编码器=libx264 帧数=300 大小=1.19 MB
# 同名再执行一次 → 自动变成 out_1.mp4，旧文件保持不变
```

> 工程是 `WinExe`（GUI 子系统，双击不弹黑框），命令行模式下会调用
> `AttachConsole(ATTACH_PARENT_PROCESS)` 把输出接回父控制台；
> 若没有父控制台（双击 / 自解压壳启动），会退化成写 `<程序目录>\console.log`，
> 自动化脚本可据此读取结论与退出码。

---

## 7. 长视频不截断：修复清单（逐条对应 SPEC 第 3 节）

| 原版缺陷                  | 本版实现                                                                                              |
|-----------------------|---------------------------------------------------------------------------------------------------|
| `-shortest` 被较短音轨截断视频 | 音频加 `-af apad`（无限补静音）后再 `-shortest`，输出长度由**视频帧**决定                                                |
| `-y` 直接覆盖同名文件         | 先写同目录临时文件 `.名字-ascii-随机8位.扩展名`，成功后 `File.Move` 原子改名；目标已存在时自动 `_1/_2/…`（最多 9999 个，再不行加时间戳）         |
| 没有帧数校验                | 逐帧 `Long` 计数；解码退出码必须为 0；`实际帧数 ≥ 期望帧数×0.98`，否则抛“**导出中断**”并删临时文件                                    |
| 没有产物时长校验              | 导出完再用 ffprobe 读产物：与“写入帧数/帧率”比对（容差 max(0.5s, 1.5%)），并与**源视频时长**比对（容差 max(0.75s, 1.5%)），任一不符即判失败并删除 |
| 管道错误被吞                | 编码器 stderr 异步读走（防 4KB 管道死锁）；编码器提前退出立即报错；写 stdin 捕获 `IOException`（BrokenPipe）；任何异常先杀两个子进程再清理       |
| 长视频内存膨胀               | 全程流式：一次只在内存里放一帧网格 + 一帧字符画；不缓存整段视频                                                                 |
| 取消留下半成品               | 取消令牌每帧检查 → 抛 `ExportCancelledException` → 杀进程、删临时文件、界面提示“已取消”                                     |

`--selftest` 用 lavfi 造“**4 秒视频 + 1 秒音频**”复现该场景，实测导出产物 **4.00 秒**，
再同名导出一次得到 `ascii4s_1.mp4` 且原文件仍在 —— 两项断言均 PASS。

---

## 8. 目标机器零依赖运行验证

1. 把 `dist_app\XuMouAsciiVb_App.exe`（**单个文件**，793.1 MB）拷到一台没装 .NET / ffmpeg 的机器上；
2. 双击运行 → 首次会在同目录释放 `<名字>_runtime\`（约 780 MB，内含 `XuMouAscii.exe` 与 `ffmpeg\`）；
3. 拖一个视频进窗口 → 能解码、能发声、字符画实时刷新；
4. 命令行验收（推荐绝对路径，因为自解压壳的工作目录是解压目录）：

```powershell
Start-Process -FilePath "D:\XuMouAsciiVb_App.exe" -ArgumentList "--selftest" -Wait -NoNewWindow
Get-Content "D:\XuMouAsciiVb_App_runtime\console.log" | Select-String "自检通过|自检失败"
```

实测 `console.log` 尾部：

```
[PASS] 已找到 ffmpeg（自检需要随包 ffmpeg/ffmpeg.exe）
[PASS] 截断修复验证通过：产物时长 4.00s（应约 4.00s）
[PASS] 同名再导出的文件名带 _1 后缀（实际：ascii4s_1.mp4）
=== 自检通过（0 项失败）===
```

5. 若想确认“解压 + 内置 ffmpeg 真的生效”，看 `console.log` 里有没有
   `[PASS] 已找到 ffmpeg`，或运行 `--probe` 观察最后一行 `ffmpeg：...\_runtime\ffmpeg\ffmpeg.exe`。

---

## 9. 常见问题（FAQ）

**Q1：提示“未找到 ffmpeg，无法导出”？**
把 `ffmpeg.exe / ffprobe.exe / ffplay.exe` 放到 `<程序目录>\ffmpeg\` 下即可；
也可以在导出对话框点“定位 ffmpeg…”，程序会用 `ffmpeg -version` 校验后把路径记到
`%APPDATA%\XuMouAscii\ffmpeg.txt`（下次启动优先使用）。
查找顺序：环境变量 `XU_FFMPEG` → 记忆路径 → `<程序目录>\ffmpeg` → `…\ffmpeg\bin` → 程序目录 → PATH → 常见安装目录。

**Q2：导出到 98% 后报“导出中断”？**
这是**保护**而不是故障：说明解码端只送出 98% 以下的帧，产物会被删除而不是假装成功。
常见原因是磁盘空间不足、源文件损坏、或被杀毒软件中断子进程。请检查磁盘与源文件后重试。

**Q3：报“导出结果时长异常 / 与源视频时长不一致”？**
说明封装层写出的文件长度与写入帧数不符（例如磁盘写满、容器索引写失败）。
程序会删除该临时文件，不会把残缺文件改名成正式产物。

**Q4：为什么同名导出变成了 `xxx_1.mp4`？**
本版**绝不覆盖**已有文件。想要覆盖请先手动删除旧文件。自检里专门验证了这一点。

**Q5：单文件 exe 为什么 793 MB？**
156 MB 是 .NET 自包含运行时 + 程序本体，其余约 637 MB 是随包的 ffmpeg/ffprobe/ffplay
（`shared/ffmpeg/bin` 的 n9.0.2 essentials 静态构建）。要缩小体积只能改成分发“exe + ffmpeg 目录”两件套，
本版按 SPEC 要求坚持**真正单文件**。

**Q6：自解压壳释放到哪里？**
释放到 `<exe 去扩展名>_runtime\`，与原始 exe 同目录；再次运行会复用已释放内容。
该目录可以随时删除，删除后下次运行会重新释放。

**Q7：拖动“列数”滑块时画面卡一下？**
滑块变化有 350 ms 防抖，松手后才会按新列数重启解码（列数变化必须重新解码）；
图片模式下是立即重渲染的。列数越大越清晰，但渲染与导出都更慢。

**Q8：VB 版和 C# 版产出的字符画一样吗？**
一样。两版内嵌同一份 3391 字节图集，使用同一套 Rec.709 亮度、同一查找表、
同一 `wantFg = min(1, luma+0.26)` 前景策略与同一背景反解公式，只是语言不同。

**Q9：能编 HEVC 但播放器不认？**
MP4 里的 HEVC 已自动加 `-tag:v hvc1`（QuickTime / Safari 兼容）；若目标播放器更挑剔，
请选 MKV 封装（不加 hvc1，但 Matroska 本身对 HEVC 友好）。

---

## 10. 署名

作者：**徐某**。本项目为 `task6_3` 全平台重写版本之一（VB.NET WinForms 桌面版），
算法与导出修复逻辑严格遵循根目录 `SPEC.md`。
