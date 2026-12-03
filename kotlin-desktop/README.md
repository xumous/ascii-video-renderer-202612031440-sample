# 徐某 ASCII 视频渲染器 —— Kotlin/JVM + Swing 桌面版（kotlin-desktop）

本目录是 task6_3「徐某 ASCII 字符视频播放/导出器」的 **Kotlin（JVM）+ Java Swing** 重写版。
它和同工程的 python-tk / java-swing / qt-cpp 等版本共用同一份字符图集、同一套渲染算法、
同一套 ffmpeg 导出流程与同一套“长视频不截断”修复逻辑，因此任意版本产出的字符画在视觉上一致
（Kotlin 版与 Java 版对同一张图渲染出的 PNG **逐字节相同**，见下文“实测结果”）。

---

## 1. 功能一览

| 分类  | 能力                                                                                                |
|-----|---------------------------------------------------------------------------------------------------|
| 打开  | 打开 / 拖入视频（mp4 avi mkv mov wmv flv webm m4v mpg ts…）；打开静态图片（bmp png jpg jpeg gif webp ico）         |
| 播放  | 播放 / 暂停 / 停止；暂停后从原位置续播；帧率 1~60（默认 24）；音量 0~100（默认 50）                                             |
| 渲染  | 字符列数 10~800（默认 300），字符格固定 4×8 px，行数按原视频宽高比换算；画面始终等比填满窗口                                           |
| 背景  | “背景颜色填充”开关：开＝每格用同色暗光补底；关＝纯黑底只显示彩色笔画                                                               |
| 保存  | 当前字符画另存 PNG / JPEG                                                                                |
| 导出  | 导出当前画面为 TXT 字符画；导出整段字符视频（H.264/HEVC、MP4/MKV、帧率、列数、质量三档、NVENC/QSV/AMF→CPU 回退、是否保留音频、背景填充、进度条 + 取消） |
| 定位  | 自动定位 ffmpeg（环境变量 → 用户记忆 → 程序目录 ffmpeg 子目录 → 常见安装目录 → PATH）；缺失时弹窗引导手动定位并校验 `ffmpeg -version`       |
| 命令行 | `--selftest` / `--render` / `--export-text` / `--probe` / `--export-video` / `--ui-snapshot`      |
| 署名  | 窗口标题、状态栏、关于对话框均为“徐某”                                                                              |

---

## 2. 目录结构

```
kotlin-desktop/
  src/                       # 全部 Kotlin 源码（包 xumou.ascii，每行代码均有中文注释）
    AtlasData.kt             # 3391 字节图集 base64（与 shared/atlas_base64.txt 完全一致）
    MediaInfo.kt             # 媒体信息（分辨率/时长/是否有音轨）
    XuMouAsciiEngine.kt      # 渲染引擎：图集解码、查表、蒙版插值、重采样、PNG/TXT
    FFmpegTools.kt           # ffmpeg/ffprobe/ffplay 定位、媒体探测、编码器实测、质量参数
    PlaybackEngine.kt        # 实时播放：ffmpeg rawvideo 解码 + ffplay 放音
    VideoExporter.kt         # 字符视频导出：解码→渲染→编码流式管道 + 长视频校验
    ExportDialog.kt          # 导出参数对话框
    MainWindow.kt            # 主窗口（菜单/画布/控制面板/状态栏/进度对话框）
    Main.kt                  # 入口：命令行分派 + 无界面自检
  native/launcher.c          # 原生启动器（C，MinGW 编译）：启动 runtime\jre\bin\javaw.exe -jar app.jar
  assets/App.ico, App2.ico   # 两个图标（构建时从工程根复制，用于打两个单文件 exe）
  ffmpeg/                    # 随包 ffmpeg/ffprobe/ffplay（构建时硬链接自 shared/ffmpeg/bin）
  runtime/kotlinc/           # 项目内自带的 Kotlin 编译器（构建工具，不进发行包）
  runtime/jre/               # jlink 生成的精简运行时（java.desktop，约 40MB，进发行包）
  classes/  app.jar          # 编译产物（app.jar 内嵌 kotlin-stdlib，可独立 java -jar 运行）
  dist/                      # 启动器 / 渲染测试输出
  dist_app/                  # 最终单文件 exe（XyxAsciiKotlin_App.exe / ..._App2.exe）
  build.ps1                  # 一键构建脚本
  README.md                  # 本文件
```

### 2.1 模块调用关系

```
                     ┌──────────────────────────────────────────┐
   GUI 启动 ────────► │ MainWindow（Swing 界面 + 定时器 15ms 取帧）│
   命令行  ────────► │ Main（--selftest/--render/--probe/...）   │
                     └───────┬───────────────┬──────────────────┘
                             │               │
              ┌──────────────▼───┐    ┌──────▼───────────────┐
              │ PlaybackEngine    │    │ VideoExporter        │
              │ （解码+放音）     │    │ （导出字符视频）      │
              └───┬───────┬──────┘    └───┬──────────┬───────┘
                  │       │               │          │
        ┌─────────▼──┐ ┌──▼──────────┐ ┌──▼───────┐ ┌▼─────────────────┐
        │ FFmpegTools│ │XuMouAscii   │ │FFmpegTools│ │XuMouAsciiEngine  │
        │ （定位/探测）│ │Engine（渲染）│ │（编码器） │ │（逐帧渲染字节流）│
        └─────┬──────┘ └──┬──────────┘ └────┬─────┘ └┬─────────────────┘
              │           │                 │        │
              │           └───────┬─────────┘        │
              ▼                   ▼                  ▼
        ffmpeg/ffprobe/ffplay  AtlasData（3391B 图集）  MediaInfo（宽高/时长/音轨）
```

* 渲染只有一条路径：`XuMouAsciiEngine.renderGrid`（“列×行”网格 → RGB24 字符画）。
  预览、PNG 保存、视频导出全部复用它，保证“看到的”和“导出的”完全一致。
* 探测只有一条路径：`FFmpegTools.probeMedia`（优先 ffprobe，缺 ffprobe 时用 `ffmpeg -i` 文本兜底）。
* 导出只有一条路径：`VideoExporter.export`（解码进程 → 渲染 → 编码进程），界面与命令行都调它。

---

## 3. 依赖获取（本机实际验证过的命令）

| 依赖                        | 说明                                         | 获取方式                                          |
|---------------------------|--------------------------------------------|-----------------------------------------------|
| JDK 19                    | 提供 `java` / `jar` / `jlink`；kotlinc 也跑在它上面 | 本机 `C:\Java2025\jdk-19.0.2`                   |
| Kotlin 编译器 2.0.21         | 本机无 kotlinc，故下载到项目内 `runtime/kotlinc`      | 见下方命令                                         |
| MinGW gcc 13.1            | 编译 `native/launcher.c`                     | 本机 `C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe` |
| Python 3                  | 只用于跑 `shared/pack_sfx.py` 打单文件             | 本机 `python`（3.14.3）                           |
| ffmpeg / ffprobe / ffplay | 随包分发，构建时硬链接                                | `shared/ffmpeg/bin/*.exe`                     |

下载并解压 Kotlin 编译器（**只能下载到项目目录内**，本机 schannel 需要 `--ssl-no-revoke`）：

```powershell
cd kotlin-desktop
curl.exe -L --ssl-no-revoke -o runtime\kotlin-compiler-2.0.21.zip `
  https://github.com/JetBrains/kotlin/releases/download/v2.0.21/kotlin-compiler-2.0.21.zip
Expand-Archive runtime\kotlin-compiler-2.0.21.zip -DestinationPath runtime\_kc -Force
Move-Item runtime\_kc\kotlinc runtime\kotlinc
Remove-Item runtime\_kc -Recurse -Force
.\runtime\kotlinc\bin\kotlinc.bat -version      # 期望输出 kotlinc-jvm 2.0.21 (JRE 19.0.2+7-44)
```

> 无 Maven / Gradle：只有 9 个源文件，直接用 kotlinc 命令行编译最快、最可控。

---

## 4. 构建（Release）

```powershell
cd kotlin-desktop
powershell -ExecutionPolicy Bypass -File build.ps1            # 完整构建（含两个单文件 exe）
powershell -ExecutionPolicy Bypass -File build.ps1 -SkipSfx   # 只编译 + 打 jar + jlink（快）
powershell -ExecutionPolicy Bypass -File build.ps1 -SkipJlink # 复用 runtime\jre（更快）
```

脚本等价于下面这些**手工命令**（可单独执行排错）：

```powershell
$env:JAVA_HOME = 'C:\Java2025\jdk-19.0.2'

# 1) 编译 Kotlin → classes/
& .\runtime\kotlinc\bin\kotlinc.bat -jvm-target 19 -d classes `
    (Get-ChildItem src -Filter *.kt | ForEach-Object { $_.FullName })

# 2) 打 fat jar（内嵌 kotlin-stdlib，主类 xumou.ascii.Main）
Expand-Archive runtime\kotlinc\lib\kotlin-stdlib.jar -DestinationPath build_stdlib -Force   # 先改名为 .zip 再解压
& 'C:\Java2025\jdk-19.0.2\bin\jar.exe' --create --file app.jar --main-class xumou.ascii.Main `
    -C classes . -C build_stdlib .

# 3) jlink 精简运行时（java.desktop）
& 'C:\Java2025\jdk-19.0.2\bin\jlink.exe' --module-path 'C:\Java2025\jdk-19.0.2\jmods' `
    --add-modules java.desktop --output runtime\jre `
    --strip-debug --no-header-files --no-man-pages --compress=2

# 4) 原生启动器
& 'C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe' -O2 -s -municode -mwindows `
    -o dist\xumou-launcher.exe native\launcher.c -luser32 -lshell32

# 5) 单文件打包（两个图标各一个）
python ..\shared\pack_sfx.py --folder dist_app\_pack --entry xumou-launcher.exe `
    --output dist_app\XyxAsciiKotlin_App.exe --icon assets\App.ico
```

> 说明：`runtime/` 目录下同时存在构建工具 `kotlinc/` 与运行时 `jre/`，
> 因为 `jlink --output` 要求目标目录为空，所以精简运行时放在 `runtime\jre`，
> 原生启动器与单文件包都按 `runtime\jre\bin\javaw.exe` 这个路径查找。

---

## 5. 运行与自检

### 5.1 直接跑 jar（开发/验证）

```powershell
& 'C:\Java2025\jdk-19.0.2\bin\java.exe' -jar app.jar            # 图形界面
& 'C:\Java2025\jdk-19.0.2\bin\java.exe' -jar app.jar --selftest %CD%\x.mp4
```

### 5.2 命令行参数（SPEC 第 7 节）

```
app.jar --selftest
app.jar --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
app.jar --export-text <图片> <输出txt> [列数]
app.jar --probe <视频>
app.jar --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
app.jar --ui-snapshot <图片> <输出png> [列数]
```

退出码约定：`0` 成功；`1` 自检失败；`2` 参数错误/无法读取输入；`3` 渲染或保存失败；
`4` 导出失败（含“导出中断”，绝不返回 0）；`5` 读取视频信息失败。

`--selftest` 会做 6 项检查（全部不依赖外部素材）：
图集加载与渲染尺寸、TXT 行数与非空、错误路径安全返回、PNG 往返、**4 秒视频 + 1 秒音频导出后仍约 4 秒**、
**同名再导出自动生成 `_1` 且不覆盖**。

### 5.3 单文件 exe（目标机器零依赖）

`dist_app\XyxAsciiKotlin_App.exe` / `XyxAsciiKotlin_App2.exe`（两个图标，内容相同）。
首次运行会把负载解压到 **exe 同级** 的 `<exe 去扩展名>_runtime\` 目录
（例如 `XyxAsciiKotlin_App_runtime\`，约 680 MB），随后启动
`runtime\jre\bin\javaw.exe -jar app.jar`；解压目录里有 `.payload_<长度>` 标记，第二次启动直接复用。

命令行验证（GUI 子系统程序，用 `Start-Process -Wait` 才能拿到退出码）：

```powershell
$p = Start-Process -FilePath .\dist_app\XyxAsciiKotlin_App.exe -ArgumentList '--selftest' -Wait -PassThru
$p.ExitCode     # 期望 0
```

---

## 6. 长视频“导出中断”修复（与 SPEC 第 3 节逐条对应）

原版 bug：`-shortest` 被较短的音轨触发，视频被提前砍断；`-y` 直接覆盖；没有帧数/时长校验，
于是“残缺文件 + 提示已完成”，再次同名导出还会覆盖上次结果。本版强制如下：

1. **音频 `-af apad` + `-shortest`**：音频不足就无限补静音，输出长度由视频帧决定
   （`VideoExporter.encoderCommand` 里只在这一条路径添加这两个参数）。
2. **临时文件 + 原子改名**：帧全部写进同目录 `.<名字>-ascii-<随机码>.<ext>`，
   成功后 `Files.move(..., ATOMIC_MOVE)`；失败/取消立即删除临时文件与日志。
3. **绝不覆盖**：`VideoExporter.uniqueOutput` 在目标已存在时自动改名为 `_1`、`_2`…
   （默认输出名本身也带序号，`自检`里会实测生成 `out_1.mp4`）。
4. **帧数校验**：逐帧计数用 `Long`；解码器退出码必须为 0，且
   `实际帧数 ≥ 期望帧数（时长×fps）× 0.98`，否则抛“导出中断：只得到 N 帧…”并删除临时文件。
5. **时长复核**：导出后再用 ffprobe 读产物时长，与 `帧数/帧率` 比对，容差 `max(0.5s, 1.5%)`，
   不一致同样判失败。
6. **背压与清理**：只在编码器 `stdin` 阻塞写入；捕获 `BrokenPipe`；任何异常都
   `destroy → destroyForcibly` 两个子进程并清理临时文件；进度按“已写帧数/期望帧数”上报。
7. **流式处理**：解码逐帧读取，不缓存整段视频，长视频内存占用恒定（一帧缓冲只有 cols×rows×3 字节）。

---

## 7. 实测结果（本机构建与验证记录）

| 项目         | 命令                                                                      | 结果                                                                                   |
|------------|-------------------------------------------------------------------------|--------------------------------------------------------------------------------------|
| kotlinc 编译 | `kotlinc -jvm-target 19 -d classes src\*.kt`                            | 9 个源文件，退出码 0，无警告                                                                     |
| 自检         | `java -jar app.jar --selftest`                                          | 6 项全过，含“4.00s / 40 帧 / libx264”“自动改名 _1”，退出码 **0**                                   |
| 探测示例视频     | `--probe 测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4`                                  | `video 1920x1080 duration=30.000 audio=1`                                            |
| 渲染示例图片     | `--render 测试视频图片\App.png dist\render.png 300 4 8 1`                     | `rendered … 1200x1200`，与 java-swing 版输出 **MD5 完全相同**                                 |
| 导出 TXT     | `--export-text 测试视频图片\App.png dist\render.txt 300`                      | `exported … (45150 chars)`                                                           |
| 导出字符视频     | `--export-video …~1.mp4 dist\sample_ascii.mp4 120 10 auto h264 1 1 mp4` | 300 帧 / 30.000s / 480×272 / 含音频 / 编码器 h264_nvenc，退出码 0                               |
| jlink 运行时  | `jlink --add-modules java.desktop`                                      | 40.5 MB                                                                              |
| 单文件 exe    | `shared/pack_sfx.py`                                                    | `XyxAsciiKotlin_App.exe` 680.1 MB（713,185,983 字节）、`XyxAsciiKotlin_App2.exe` 680.1 MB |
| 单文件解压      | 首次运行 exe                                                                | 解压 134 个文件 / 679.7 MB 到 `*_runtime\`（约 10 秒）                                         |
| 单文件自检      | `Start-Process ... -ArgumentList '--selftest' -Wait`                    | 退出码 **0**；解压目录内 `runtime\jre\bin\java.exe -jar app.jar --selftest` 退出码 **0**         |

---

## 8. 常见问题（FAQ）

**Q1：提示“未找到 ffmpeg”，播放/导出都不动？**
先看程序目录下是否有 `ffmpeg\ffmpeg.exe`。定位顺序是：环境变量 `XU_FFMPEG` → 用户上次手动定位的
路径（记录在注册表 `HKCU\Software\JavaSoft\Prefs`）→ 程序目录 `ffmpeg\`（及 `ffmpeg\bin\`）→
程序目录上一级 `ffmpeg\` → 程序目录 → `C:\ffmpeg\bin` → `C:\Program Files\ffmpeg\bin` → `PATH`。
都找不到时程序会弹窗，让你手动选 `ffmpeg.exe`，选完会执行 `ffmpeg -version` 校验通过才记住。

**Q2：导出到 99% 报“导出中断：只得到 N 帧”？**
这说明解码端没有给足帧（音轨比视频短、源文件损坏、磁盘写满、或进程被杀）。
本版按 SPEC 要求**宁可报错也不谎报完成**：临时文件会被删除，目标文件不会被创建/覆盖。
请确认磁盘剩余空间、源视频完整性后重试。

**Q3：为什么同名导出会多出 `_1`、`_2`？**
防覆盖设计（原版同名直接覆盖，导致上次残缺结果被悄悄替换）。文件已存在时自动追加序号，
界面的成功提示里会显示**真正落盘**的路径。

**Q4：单文件 exe 第一次启动为什么慢？文件解压到哪？**
首次运行要释放约 680 MB 负载（runner + jre + jar + ffmpeg），在 **exe 同级**目录下
创建 `<exe 去扩展名>_runtime\`；之后有 `.payload_<长度>` 标记，会直接复用，启动只需 1~2 秒。
换图标版（App2）是另一个 exe，会各自解压一份。

**Q5：显卡编码（NVENC/QSV/AMF）显示不可用？**
程序会用 1 帧黑画面**实测**编码器，驱动不匹配时自动回退 `libx264`/`libx265`，
并在“所有编码器均失败”的提示里列出每个编码器的失败原因。

**Q6：为什么 `runtime/` 里有两个子目录？**
`runtime/kotlinc` 是构建用的 Kotlin 编译器（不进发行包）；`runtime/jre` 是 jlink 生成的
精简 Java 运行时（进发行包，`java.desktop` 约 40 MB，保证目标机不用装 JDK）。

**Q7：控制台中文乱码？**
命令行输出是 UTF-8。Windows 上请 `chcp 65001`，或用 `powershell -Command` 直接运行；
图形界面与写出的 TXT/PNG 不受影响。

---

## 9. 与其它版本的一致性

* 图集：`AtlasData.kt` 的 base64 与 `shared/atlas_base64.txt` **逐字节相同**（解码 3391 字节，
  长度不符会在类加载时直接抛错，避免“悄悄渲染错图”）。
* 亮度/查表/前景背景色公式与 `python-tk/src/xu_ascii.py` 完全一致（Rec.709、`wantFg=min(1,luma+0.26)`、
  `bgY=(luma-coverage*fgY)/(1-coverage)`、4×8 蒙版线性插值）。
* 导出参数与 `python-tk/src/xu_ffmpeg.py` 一致：`-vf scale=cols:rows:flags=lanczos,fps=N`、
  `-pix_fmt yuv420p`、CPU 用 CRF 18/23/28（H.264）与 20/26/30（H.265），
  显卡用码率 10M/6M/3M，MP4 加 `-movflags +faststart`，HEVC+MP4 加 `-tag:v hvc1`。
* 对同一张图片，Kotlin 版与 java-swing 版渲染出的 PNG **MD5 相同**（`3EF3A81C…5F18AB6A`）。

---

作者：**徐某**
