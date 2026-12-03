# 徐某 ASCII 视频渲染器 —— Java 19 Swing 版

把视频/图片实时转成**彩色 ASCII 字符画**的桌面程序：内置 ffmpeg 解码、ffplay 放声，
可保存字符画 PNG/JPEG、导出 TXT、并把整段视频导出成 H.264/HEVC 字符视频。
界面标题、关于对话框、状态栏统一署名 **徐某**。

本目录是与 Qt 原版 `task6_3` 功能、算法、导出流程完全一致的 Java 重写版，
图集数据与其它 22 个版本共用同一份 `shared/atlas_base64.txt`，因此各平台渲染结果逐像素可对齐。

---

## 1. 功能一览

| 分类    | 功能                                                                                                          |
|-------|-------------------------------------------------------------------------------------------------------------|
| 打开    | 菜单/按钮选文件；**文件直接拖入窗口**即打开；视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v/mpg/mpeg/ts）与图片（bmp/png/jpg/jpeg/gif/webp）自动分派 |
| 播放    | 播放/暂停、停止；暂停后再播从原位置继续；ffmpeg 解码视频、ffplay 播放原声                                                                |
| 参数    | 字符列数滑块 10~800（默认 300）、帧率 1~60（默认 24）、音量 0~100（默认 50）、背景颜色填充开关                                               |
| 显示    | 黑底画布、等比最大填充、窗口缩放自适应；空状态提示；“视图→控制面板”可隐藏右侧面板                                                                  |
| 状态栏   | 左：操作提示；右：`列×行 · 字符 4×8 px · 输出 W×H · 徐某`                                                                    |
| 保存    | 当前字符画存 PNG / JPEG（ImageIO）                                                                                  |
| 导出文本  | 当前画面导出 TXT 字符画（UTF-8）                                                                                       |
| 导出视频  | H.264/HEVC、MP4/MKV、帧率、列数、质量三档、GPU 加速（NVENC/QSV/AMF，自动回退 CPU）、保留音频、背景填充；进度条 + 取消                             |
| 长视频修复 | `-af apad` + `-shortest`、逐帧计数 98% 校验、ffprobe 时长 1.5% 校验、临时文件原子改名、同名自动 `_1`                                  |
| 命令行   | `--selftest` `--render` `--export-text` `--probe` `--export-video` `--ui-snapshot`                          |
| 其它    | 快捷键 Ctrl+O/S/E/T/Q、空格；关于对话框；ffmpeg 自动定位与手动“定位 ffmpeg...”并记住路径                                               |

---

## 2. 目录结构

```
java-swing/
  src/xumou/ascii/          源码（包名 xumou.ascii）
    Main.java               入口：命令行分派 + 自检 + 启动 GUI / --ui-snapshot
    MainWindow.java         主窗口：菜单、画布、控制面板、状态栏、拖拽、导出进度
    ExportDialog.java       导出字符视频参数对话框（含 ffmpeg 定位按钮）
    XuMouAsciiEngine.java   字符画渲染引擎（图集、亮度、蒙版插值、重采样、读写图片）
    PlaybackEngine.java     实时播放引擎（ffmpeg 解码线程 + ffplay 音频）
    VideoExporter.java      字符视频导出（解码→渲染→编码管道 + 全部完整性校验）
    FFmpegTools.java        ffmpeg 定位/探测/编码器实测/质量参数
    MediaInfo.java          媒体信息（宽高/时长/音轨）
    AtlasData.java          3391 字节图集 base64（与所有版本同一份数据，勿改）
  native/launcher.c         原生启动器（C，UTF-16 宽字符 API）
  assets/App.ico, App2.ico  程序图标
  ffmpeg/                   ffmpeg.exe / ffprobe.exe / ffplay.exe（硬链接，构建时生成）
  classes/                  javac 输出（构建生成）
  app.jar                   可执行 jar（构建生成）
  runtime/                  jlink 精简运行时（构建生成，约 40 MB）
  dist/                     中间/样例产物（启动器、示例 PNG/TXT/MP4）
  dist_app/                 单文件 exe 产物
  build.ps1                 一键构建脚本
```

---

## 3. 模块逻辑与调用关系

```
                     ┌──────────────────────────── Main（命令行 / GUI 入口）────────────────────────────┐
                     │  --selftest   --render   --export-text   --probe   --export-video   --ui-snapshot │
                     └───────────────┬───────────────────────────────────────────────┬─────────────────────┘
                                     │ 无参数 / 带文件路径                             │ 命令行
                                     ▼                                               ▼
                            ┌────────────────┐                              ┌──────────────────┐
                            │  MainWindow    │                              │ VideoExporter    │
                            │  (Swing 界面)  │                              │ (导出管道)       │
                            └───┬────────┬───┘                              └────────┬─────────┘
              打开视频/播放/导出  │        │ 渲染                                     │
                                 ▼        ▼                                          │
                    ┌────────────────┐  ┌──────────────────────────┐                 │
                    │ PlaybackEngine │  │ XuMouAsciiEngine         │◄────────────────┘
                    │ ffmpeg 解码线程│  │ 图集/亮度/蒙版/重采样     │
                    │ ffplay 音频    │  │ 读图(ImageIO+ffmpeg兜底)  │
                    └───────┬────────┘  └────────────┬─────────────┘
                            │                        │
                            └──────────┬─────────────┘
                                       ▼
                              ┌──────────────────┐
                              │  FFmpegTools     │  定位 ffmpeg/ffprobe/ffplay、探测媒体、
                              │  MediaInfo       │  编码器实测、质量参数
                              └──────────────────┘
```

数据流（导出视频，流式、内存恒定）：

```
源视频 ──ffmpeg(scale+fps → rawvideo rgb24)──► 本程序 renderGrid ──► ffmpeg(rawvideo 输入 + apad 音频) ──► 临时文件 ──校验──► 原子改名
   解码进程                                       字符画渲染                        编码进程
```

### 渲染算法（与 Qt/Python 版逐步对齐）

1. 图集：95 个可打印 ASCII（32~126），每个字符 4×8 的 8 位 alpha 蒙版；
   随后 95 字节字符顺序表（按墨量升序）、256 字节亮度查找表。
2. 亮度：`luma = (0.2126R + 0.7152G + 0.0722B) / 255`（Rec.709，同 Qt `QColor::luminance()`）。
3. 行数：`rows = round(cols × srcH × 4 / (srcW × 8))`，最少 1 行。
4. 每格：`wantFg = min(1, luma+0.26)`；前景 `scaleColor` 保持色相缩放；勾选填充时
   `bgY = clamp((luma - cov×wantFg)/(1-cov), 0, 1)` 反解背景色，否则纯黑；
   用 4×8 蒙版在 bg→fg 间线性插值，输出不透明 RGB。
5. 缩原帧到“列×行”网格用“三角滤波 + 支撑随缩放比扩大”的可分离卷积，
   缩小时等效面积平均，效果与 Pillow BILINEAR 基本一致（实测 300 列 84 行 TXT 与 Python 版仅 11/25284 字符不同）。

### 长视频截断 bug 的强制修复（SPEC 第 3 节）

| 原版问题                   | 本版做法                                                        |
|------------------------|-------------------------------------------------------------|
| `-shortest` 被较短的音轨提前截断 | 音频加 `-af apad`（无限补静音）再配 `-shortest`，输出长度由**视频帧**决定          |
| 直接 `-y` 覆盖输出           | 先写同目录临时文件 `.名字-ascii-随机码.ext`，成功后原子改名；同名自动 `_1/_2…`         |
| 没有完整性校验，截断也报“完成”       | 逐帧计数（long），结束校验 `帧数 ≥ 期望帧数×0.98` 且解码器退出码为 0，否则删临时文件并报“导出中断” |
| 封装异常导致文件残缺             | 导出后用 ffprobe 读产物时长，与 `帧数/帧率` 比对（容差 1.5% 或 0.5 秒），不符同样判失败并删除 |
| 管道错误被吞                 | stderr 落盘、捕获 BrokenPipe、任何异常立即杀掉两个子进程并清理临时文件；进度按已写帧数上报      |
| 长视频内存膨胀                | 逐帧流式处理，只缓存一帧；帧数用 64 位整数                                     |

---

## 4. 依赖与构建

本机验证过的工具链（无需 Maven/Gradle）：

| 依赖     | 路径 / 版本                                              |
|--------|------------------------------------------------------|
| JDK    | `C:\Java2025\jdk-19.0.2`（javac 19.0.2、jar、jlink）     |
| gcc    | `C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe`（13.1.0）   |
| Python | 仅在打单文件包时调用 `shared/pack_sfx.py`                      |
| ffmpeg | 仓库自带 `shared/ffmpeg/bin/{ffmpeg,ffprobe,ffplay}.exe` |

### 一键构建

```powershell
cd java-swing
powershell -ExecutionPolicy Bypass -File build.ps1            # 完整构建（含两个单文件 exe）
powershell -ExecutionPolicy Bypass -File build.ps1 -SkipSfx   # 只做 javac + jar + jlink + 启动器
```

`build.ps1` 依次执行：

```powershell
# 1) 编译（UTF-8，9 个源文件）
& C:\Java2025\jdk-19.0.2\bin\javac.exe -encoding UTF-8 -d classes (src 下全部 .java)

# 2) 打可执行 jar
& C:\Java2025\jdk-19.0.2\bin\jar.exe --create --file app.jar --main-class xumou.ascii.Main -C classes .

# 3) jlink 精简运行时（只要 java.desktop 及其依赖，约 40 MB）
& C:\Java2025\jdk-19.0.2\bin\jlink.exe --module-path C:\Java2025\jdk-19.0.2\jmods `
    --add-modules java.desktop --output runtime `
    --strip-debug --no-header-files --no-man-pages --compress=2

# 4) 图标 + ffmpeg 硬链接
Copy-Item ..\App.ico, ..\App2.ico assets\
New-Item -ItemType HardLink -Path ffmpeg\ffmpeg.exe -Target ..\shared\ffmpeg\bin\ffmpeg.exe

# 5) 原生启动器（UTF-16 宽字符 API，GUI 子系统）
& C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe -O2 -s -municode -mwindows `
    -o dist\xumou-launcher.exe native\launcher.c -luser32 -lshell32

# 6) 单文件打包（启动器 + runtime + app.jar + ffmpeg + assets → 一个 exe）
python ..\shared\pack_sfx.py --folder dist_app\_pack --entry xumou-launcher.exe `
    --output dist_app\XyxAsciiJava_App.exe  --icon assets\App.ico
python ..\shared\pack_sfx.py --folder dist_app\_pack --entry xumou-launcher.exe `
    --output dist_app\XyxAsciiJava_App2.exe --icon assets\App2.ico
```

### 单文件策略

```
XyxAsciiJava_App.exe              ← 自解压外壳（pack_sfx.py 生成，带 App.ico）+ 678 MB 负载
  └─ 首次运行解压到 XyxAsciiJava_App_runtime\
       xumou-launcher.exe         ← 本工程 C 启动器，由外壳启动
       app.jar                    ← Java 程序
       runtime\bin\javaw.exe      ← jlink 出来的 40 MB 精简运行时
       ffmpeg\ffmpeg.exe|ffprobe.exe|ffplay.exe
       assets\App.ico|App2.ico
       .payload_<大小>            ← 解压完成标记，第二次启动直接跳过解压
```

启动器逻辑：取自身目录 → 拼 `runtime\bin\javaw.exe` 与 `app.jar` →
**无参数**用 `javaw.exe`（无黑框、不等待）；**有参数**用 `java.exe` 挂到父控制台并等待，
把子进程退出码原样返回（自动化脚本据此判断 `--selftest` 是否成功）。

---

## 5. 命令行与自检

```bash
# 自检：渐变图渲染 / TXT / 错误路径 / PNG 往返 / 4 秒视频+1 秒音频导出≈4 秒 / 同名导出生成 _1
java -cp classes xumou.ascii.Main --selftest

# 图片渲染成字符画 PNG
java -cp classes xumou.ascii.Main --render 图片.png 输出.png 300 4 8 1
# 图片导出 TXT 字符画
java -cp classes xumou.ascii.Main --export-text 图片.png 输出.txt 300
# 读媒体信息
java -cp classes xumou.ascii.Main --probe 视频.mp4
# 导出字符视频
java -cp classes xumou.ascii.Main --export-video 视频.mp4 输出.mp4 300 24 auto h264 1 1 mp4
# 界面截图（打开真实窗口，1.5 秒后截屏）
java -cp classes xumou.ascii.Main --ui-snapshot 图片.png 界面.png 300
```

实测输出（本机）：

```
== 徐某 ASCII 自检开始 ==
[ok] 渲染尺寸 480x272（120 列 × 34 行）
[ok] TXT 字符画 1863 字符
[ok] 错误路径（不存在文件）安全返回空结果
[ok] PNG 往返 480x272
[ok] 长视频/短音频导出 4.00s，40 帧，编码器 libx264
[ok] 同名导出自动改名为 _1（40 帧），未覆盖旧文件
== 自检全部通过 ==
```

```
$ java -cp classes xumou.ascii.Main --probe "世界很温柔—《龙族》上杉绘梨衣~1.mp4"
video 1920x1080 duration=30.000 audio=1

$ java -cp classes xumou.ascii.Main --render "世界很温柔—《龙族》上杉绘梨衣~1.png" render.png 300
rendered render.png 1200x672

$ java -cp classes xumou.ascii.Main --export-video "…~1.mp4" out.mp4 120 24 cpu h264 2 1 mp4
exported D:\...\out.mp4 encoder=libx264 frames=720   # ffprobe: duration=30.000，480x272，含音轨
```

---

## 6. 零依赖运行验证

1. 把 `dist_app\XyxAsciiJava_App.exe` 单独复制到一台**没有装 Java、没有装 ffmpeg** 的 Windows 10/11 x64 机器；
2. 双击：首次会在同目录解压出 `XyxAsciiJava_App_runtime\`，然后弹出主窗口；
3. 把一个 mp4 拖进窗口，能播放字符画并听到原声即说明 ffmpeg/ffplay 与运行时都工作正常；
4. 命令行验证（在 cmd 中执行，退出码 0 表示全部自检通过）：

```bat
XyxAsciiJava_App.exe --selftest & echo EXIT=%ERRORLEVEL%
```

> 提示：外壳本身不等待子进程，`ERRORLEVEL` 恒为 0；若要拿到真实退出码，运行解压后的
> `XyxAsciiJava_App_runtime\xumou-launcher.exe --selftest`，它会把 Java 进程的退出码原样返回。

---

## 7. 常见问题（FAQ）

**Q1：提示“未找到 ffmpeg”？**
程序按 `环境变量 XU_FFMPEG → 手动记忆路径 → 程序目录\ffmpeg → 程序目录 → PATH → C:\ffmpeg\bin`
的顺序查找。发行包里 ffmpeg 就在 `<解压目录>\ffmpeg\`，正常不会缺；若被杀毒软件删掉，
点导出对话框里的「定位 ffmpeg...」选一个 `ffmpeg.exe`，程序会用 `ffmpeg -version` 校验后记住路径。

**Q2：为什么长视频导出不会再“只导前几十分钟”？**
音频用 `-af apad` 补静音后再 `-shortest`，长度由视频帧决定；同时逐帧计数校验 98%、
导出后 ffprobe 再校验时长 1.5%，任一条不满足就删除临时文件并报“导出中断”，不会误报完成。

**Q3：导出成功但文件名多了 `_1`？**
这是有意的：目标文件已存在时自动追加 `_1/_2…`，**绝不覆盖**已有文件。

**Q4：单文件 exe 解压到哪里？会不会污染系统目录？**
只解压到自己同级目录下、以 exe 名命名的 `_runtime` 文件夹（如 `XyxAsciiJava_App_runtime`），
不写注册表、不写系统目录；Java 仅把“手动定位的 ffmpeg 路径”记在 `HKCU\Software\JavaSoft\Prefs`。

**Q5：为什么用 javaw 而不是 java 启动 GUI？**
`javaw.exe` 无控制台窗口，不会出现黑框；命令行模式（带参数）时启动器才切到 `java.exe`。

**Q6：显卡加速没生效？**
程序会先用 1 帧黑画面实测编码器（`h264_nvenc`/`hevc_qsv`/`h264_amf`…），初始化失败自动回退
`libx264`/`libx265`，最终使用哪个编码器会写在导出完成的提示里。

---

## 8. 版本与署名

- 版本名：`V6 字符视频·Java Swing·视频/TXT导出`
- 作者：**徐某**
- 图集数据、渲染算法、导出流程与 Qt 原版 `task6_3` 及其它语言版本严格一致。
