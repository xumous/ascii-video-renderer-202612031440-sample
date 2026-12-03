# 徐某 ASCII 字符视频渲染器 · c-win32（纯 C99 + Win32 API）

> 本项目是 task6_3“徐某 ASCII 视频渲染器”的 **纯 C99 + Win32 API** 重写版：
> 不用一行 C++、不用任何 GUI 框架，界面是原生 Win32 控件，渲染算法与
> `python-tk` / `qt-cpp` 版本逐像素对齐（SPEC 第 2 节），并实现了 SPEC 第 3 节
> 要求的长视频截断强制修复。

---

## 1. 功能一览

| 能力     | 说明                                                                                    |
|--------|---------------------------------------------------------------------------------------|
| 打开视频   | 菜单 / 按钮 / **拖入窗口**，ffmpeg 解码 rawvideo → 逐帧渲染彩色字符画                                     |
| 打开图片   | bmp / png / jpg / jpeg / gif / webp（GDI+ 解码），转字符画预览                                   |
| 播放控制   | 播放 / 暂停 / 停止，空格切换，`ffplay` 播放原视频声音                                                    |
| 帧率     | 1~60 fps，默认 24（滑块 + 数字框）                                                              |
| 音量     | 0~100，默认 50（滑块，播放中即时生效）                                                               |
| 列数     | 10~800，默认 300；字符格固定 **4×8 px**，行数按源宽高比换算，比例永不拉伸                                       |
| 背景填充   | 开 = 每格用同色暗光补底；关 = 纯黑底只留彩色笔画                                                           |
| 保存图片   | PNG / JPEG（GDI+ flat C 接口 + CLSID 编码器）                                                |
| 导出 TXT | 当前画面导出纯文本字符画                                                                          |
| 导出视频   | H.264/HEVC、MP4/MKV、帧率、列数、质量三档、NVENC/QSV/AMF（失败自动回退 CPU）、保留音频、背景填充，**后台线程 + 进度条 + 取消** |
| 状态栏    | 左：操作提示 / 播放位置；右：`列×行 · 字符 4×8 px · 输出 W×H · 徐某`                                       |
| 关于     | 版本说明 + ffmpeg 三件套的实际路径 + 署名“徐某”                                                       |
| 快捷键    | `Ctrl+O` 打开、`Ctrl+S` 保存、`Ctrl+E` 导出视频、`Ctrl+T` 导出 TXT、`Ctrl+Q` 退出、`空格` 播放/暂停          |

界面为**默认系统样式**（无自绘皮肤）：菜单栏 + 中央黑色自绘画布 + 右侧原生控件面板
（按钮 / TRACKBAR / EDIT / COMBOBOX / 进度条）+ 底部状态栏。

---

## 2. 目录结构

```
c-win32/
  src/
    xu_common.h/.c     公共层：动态宽字符串、路径工具、控制台输出、日志、文案常量
    xu_engine.h/.c     渲染引擎：图集解码、三角滤波缩放、逐格渲染、文本字符画
    xu_media.h/.c      媒体层：ffmpeg 定位、媒体探测、子进程管道、GDI+ 读图存图
    xu_export.h/.c     导出层：解码→渲染→编码双管道、帧数/时长校验、原子改名
    xu_ui.h/.c         Win32 界面：菜单、画布、控件面板、状态栏、播放线程
    xu_cli.h/.c        命令行：--selftest / --render / --export-text / --probe / --export-video
    main.c             入口：有参数走 CLI，无参数进图形界面
    atlas_blob.h       内嵌图集（3391 字节，与其它 22 个语言版本完全同一份）
    xu_app1.rc         App.ico 资源脚本（资源 ID 1）
    xu_app2.rc         App2.ico 资源脚本
  assets/App.ico       图标一（构建时从仓库根复制）
  assets/App2.ico      图标二
  ffmpeg/              随包分发的 ffmpeg.exe / ffplay.exe / ffprobe.exe（硬链接）
  build.ps1            一键构建（编译 → 自检 → 单文件打包）
  dist/                两个 exe（c-win32.exe / c-win32_App2.exe）
  dist_app/            真正的单文件发行包（exe + ffmpeg 全打进去）
  README.md            本文档
```

### 模块调用关系

```
                        ┌──────────────────────────────┐
                        │            main.c            │
                        │  有参数 → CLI / 无参数 → UI   │
                        └───────┬──────────────┬───────┘
                                │              │
                  ┌─────────────▼────┐   ┌─────▼─────────────┐
                  │    xu_cli.c      │   │     xu_ui.c       │
                  │ 五个命令行子命令   │   │ 菜单/画布/控件面板  │
                  └──┬────┬────┬─────┘   └──┬─────┬──────┬───┘
                     │    │    │            │     │      │
        ┌────────────▼┐ ┌─▼────▼─────────┐  │     │      │
        │ xu_engine.c │ │  xu_export.c   │◄─┘     │      │
        │  渲染算法    │ │  导出主流程     │        │      │
        └──────┬──────┘ └───┬────────┬───┘        │      │
               │            │        │            │      │
        atlas_blob.h   ┌────▼────────▼────┐  ┌────▼──────▼────┐
        （内嵌图集）    │    xu_media.c    │  │  xu_common.c   │
                       │ ffmpeg 定位/探测  │  │ 字符串/路径/日志 │
                       │ 子进程管道/GDI+  │  └────────────────┘
                       └────────┬─────────┘
                                │ CreateProcessW + 匿名管道
                    ┌───────────┴────────────┐
              ffmpeg.exe（解码/编码）     ffplay.exe（原声）
```

渲染数据流（预览与导出**共用** `xu_render_grid`，保证画面完全一致）：

```
原始帧 RGB24 ──三角滤波缩放──► 列×行 网格 ──查表+蒙版──► 列*4 × 行*8 彩色字符画
```

---

## 3. 依赖与构建

### 3.1 依赖

* **MinGW-w64 gcc 13.1（x86_64）**：`C:\Qt2025\Tools\mingw1310_64\bin`（可用 `MINGW_BIN` 覆盖）
* **Python 3**：仅用于最后一步单文件打包（`shared/pack_sfx.py`，只用标准库）
* **ffmpeg 三件套**：`shared/ffmpeg/bin/`（构建时硬链接到 `c-win32/ffmpeg/`）
* 系统库：`gdiplus`、`comctl32`、`shell32`、`ole32`、`uuid`、`comdlg32`、`gdi32`、`user32`、`kernel32`

> 全部静态链接（`-static`），产物**不依赖任何 MinGW DLL**。

### 3.2 一键构建（推荐）

```powershell
cd c-win32
powershell -ExecutionPolicy Bypass -File .\build.ps1
```

脚本依次完成：图标资源编译 → 两个 exe 编译 → 跑 `--selftest` → 打包单文件。
只想出 exe、不做打包（快很多）：

```powershell
powershell -ExecutionPolicy Bypass -File .\build.ps1 -NoPack
```

### 3.3 手工编译命令（本项目实际验证过）

```powershell
$GCC = "C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe"
$WINDRES = "C:\Qt2025\Tools\mingw1310_64\bin\windres.exe"

# 1) 编译两个图标资源
& $WINDRES src\xu_app1.rc -O coff -o build\app1.res.o
& $WINDRES src\xu_app2.rc -O coff -o build\app2.res.o

# 2) 编译两个 exe（-municode 让入口用 wWinMain，中文路径才不会乱码）
& $GCC -std=c99 -O2 -static -municode -mwindows -Isrc `
    src\xu_common.c src\xu_engine.c src\xu_media.c src\xu_export.c `
    src\xu_cli.c src\xu_ui.c src\main.c build\app1.res.o `
    -o dist\c-win32.exe `
    -lgdiplus -lcomctl32 -lshell32 -lole32 -luuid -lcomdlg32 -lgdi32 -luser32 -lkernel32

& $GCC -std=c99 -O2 -static -municode -mwindows -Isrc `
    src\xu_common.c src\xu_engine.c src\xu_media.c src\xu_export.c `
    src\xu_cli.c src\xu_ui.c src\main.c build\app2.res.o `
    -o dist\c-win32_App2.exe `
    -lgdiplus -lcomctl32 -lshell32 -lole32 -luuid -lcomdlg32 -lgdi32 -luser32 -lkernel32
```

> 相比 SPEC 第 6 节给出的库清单，这里多了 `-municode`（宽字符入口）和
> `-lcomdlg32`（原生打开/保存文件对话框），其余完全一致。

### 3.4 单文件打包

```powershell
python ..\shared\pack_sfx.py --folder dist_app\stage_app1 --entry c-win32.exe `
       --output dist_app\c-win32_App.exe --icon assets\App.ico
```

`build.ps1` 会自动做这两步并清理暂存目录。产物是**真正的单文件**：
运行时自解压到 `<exe 去扩展名>_runtime\`（与 exe 同级、名字不同），不会污染系统目录。

---

## 4. 命令行契约（SPEC 第 7 节）

```
c-win32.exe --selftest
c-win32.exe --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
c-win32.exe --export-text <图片> <输出txt> [列数]
c-win32.exe --probe <视频>
c-win32.exe --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
c-win32.exe --ui-snapshot <图片> <输出png> [列数]
```

退出码：`0` 成功 / `2` 参数或输入错误 / `3` 渲染或保存失败 / `4` 导出失败 / `5` 探测失败。

示例（本项目实测输出）：

```
> c-win32.exe --probe 世界很温柔—《龙族》上杉绘梨衣~1.mp4
video 1920x1080 duration=30.000 audio=1

> c-win32.exe --render 测试视频图片\App2.png out.png 120
rendered out.png 480x480

> c-win32.exe --export-video in.mp4 out.mp4 192 24 auto h264 1 1 mp4
exported out.mp4 encoder=h264_nvenc frames=720

> c-win32.exe --selftest
== 徐某 ASCII 自检开始 ==
[ok] 图集加载（95 字符 × 4×8 蒙版 + 256 项查找表）
[ok] 渲染 480x272（120 列 × 34 行）
[ok] TXT 字符画 1863 字符 / 23 行
[ok] PNG 保存 311397 字节
[ok] 错误路径处理（不存在的图片返回失败）
[ok] 长视频/短音频导出 4.00 秒，40 帧，编码器 libx264
[ok] 同名导出自动改名为 _1，未覆盖旧文件
== 自检全部通过 ==
```

---

## 5. 渲染算法（与其它版本逐像素一致）

* **图集**：内嵌 `atlas_blob.h`（3391 字节）= 95×32 alpha 蒙版 + 95 字符顺序 + 256 亮度查找表；
  所有语言版本共用同一份数据。
* **亮度**：`luma = (0.2126R + 0.7152G + 0.0722B)/255`（Rec.709）。
* **行数**：`rows = round(cols × srcH × 4 / (srcW × 8))`，最少 1 行。
* **每格**：`wantFg = min(1, luma+0.26)`；前景 = 保持色相缩放到 `wantFg`；
  填充时 `bgY = clamp((luma - cov×fgY)/(1-cov), 0, 1)`，否则纯黑；
  用 4×8 蒙版在 bg→fg 之间线性插值。
* **缩放**：三角（双线性）滤波，下采样时按比例扩大采样支撑域，等价于 Pillow 的
  `BILINEAR` / Qt 的 `SmoothTransformation`；水平趟先量化成 8 位（与 Pillow 实现一致）。
* **实测一致性**：同一张 512×512 PNG 渲染 120 列，与 Python 版对比：
  字符画逐字节比较 7260 字符中仅 1 个字符不同（0.014%），
  像素平均差 0.41/255。
* **图片解码注意**：GDI+ 读图用 `CompositingModeSourceCopy` 直接拷像素，
  只丢 alpha、不做 alpha 混合，和 Python `convert("RGB")` / Qt 行为一致
  （否则半透明 PNG 会整体变暗）。

---

## 6. 长视频导出修复（SPEC 第 3 节）

1. **音频不决定长度**：保留音频时使用 `-af apad`（不足补静音）+ `-shortest`
   （等视频结束），彻底避免“音轨比视频短 → 视频被砍断”。
2. **逐帧计数**：解码端每读满一帧 `frames++`（64 位），解码器 EOF 后校验
   `frames ≥ 期望帧数×0.98`，不足即报 **“导出中断：只得到 N 帧…”** 并删除临时文件。
3. **临时文件 + 原子改名**：先写同目录 `.<主名>-ascii-<随机码>.mp4`，全部校验通过后才
   `MoveFile` 到目标；目标同名自动 `_1`、`_2`…，**绝不覆盖**已有文件。
4. **时长二次校验**：导出完成后再用 ffprobe 读产物时长，与 `帧数/fps` 比对，
   容差 `max(0.5 秒, 1.5%)`，不一致同样判失败并删除残缺文件。
5. **背压与异常**：只向编码器 `stdin` 阻塞写；编码器提前退出/写管道失败立即终止两个
   子进程并清理；`stderr` 落盘（不接未读管道，避免几小时后被日志塞满卡死）。
6. **取消**：处置原子标志 → 杀两个子进程 → 删临时文件 → 提示“已取消”，不留半成品。

---

## 7. 目标机器零依赖运行验证

1. 把 `dist_app\c-win32_App.exe` 单独拷到一台**没装过 ffmpeg / 没装 MinGW** 的 Windows 10/11 机器。
2. 双击运行 → 首次会自解压到同级的 `c-win32_App_runtime\`（约 1 秒），随后打开界面。
3. 拖入一个 mp4 → 应立即看到彩色字符画并听到原声（音频失败时静音播放）。
4. 命令行验证（同一个 exe）：

```powershell
.\c-win32_App.exe --selftest          # 期望最后一行“自检全部通过”，退出码 0
echo $LASTEXITCODE                    # 期望 0
.\c-win32_App.exe --probe D:\demo.mp4 # 期望 “video 1920x1080 duration=… audio=1”
```

> 说明：单文件 exe 的进程退出码由外壳程序返回，恒为 0；若要严格检查退出码，
> 请用 `dist\c-win32.exe`（或 `_runtime` 里解压出来的 exe）运行 `--selftest`。

零依赖要点：`-static` 静态链接 MinGW 运行时；只依赖系统自带的
`gdiplus.dll / comctl32.dll / shell32.dll / ole32.dll / comdlg32.dll`（Windows 7+ 全部自带）。

---

## 8. 常见问题（FAQ）

**Q1：启动提示“未找到 ffmpeg/ffprobe/ffplay”？**
按顺序检查：环境变量 `XU_FFMPEG` → 注册表记住的路径 → `exe 同级\ffmpeg\` →
`exe 同级\ffmpeg\bin\` → `exe 同级`、`exe 同级\bin` → `C:\ffmpeg\bin` →
`C:\Program Files\ffmpeg\bin` → 系统 `PATH`。
也可以点右侧“定位 FFmpeg…”或菜单“文件 → 定位 FFmpeg…”，选择 `ffmpeg.exe`
（会实跑 `ffmpeg -version` 校验，成功后记住路径，下次自动生效）。

**Q2：没有 ffprobe 能用吗？**
能。程序会自动退回 `ffmpeg -i` 的文本输出解析分辨率/时长/音轨（旋转 90/270 度也会自动换宽高）。

**Q3：导出跑到一半提示“导出中断”，文件没了？**
这是**故意的**：实际帧数不足期望帧数的 98%，说明解码或编码提前结束（源文件损坏、
磁盘满、显卡编码器异常等）。程序删掉残缺临时文件、不生成目标文件，避免把半成品
当成完整结果——这正是原版最严重 bug 的修复点。

**Q4：导出的视频比原视频短一点？**
正常。输出帧率由“帧率”下拉框决定（默认 24），时长 = 帧数 / 帧率；校验容差为
`max(0.5 秒, 1.5%)`。想要更贴近原时长，把帧率调到与原视频一致。

**Q5：第一次导出 30 秒视频要多久？**
本机实测（1920×1080 → 192 列 24fps，NVENC）：**约 7 秒**；纯 CPU `libx264`
同参数约 2~3 倍时间。GPU 编码器不可用时会自动回退并继续导出。

**Q6：单文件 exe 解压到哪里？会污染系统吗？**
只会解压到 `<exe 去扩展名>_runtime\`（与 exe 同一目录），不会写系统目录或注册表
（注册表只在“定位 FFmpeg…”成功时记一个 `HKCU\Software\XuMou\XyxAscii\FfmpegPath`）。

**Q7：源码里有 C++ 吗？**
没有。全部 7 个 `.c` 文件均为 C99，链接时用 `-std=c99`；GDI+ 走的是 `gdiplusflat` C 接口。

**Q8：为什么有两个 exe？**
图标不同（`App.ico` / `App2.ico`），程序功能完全一致；`dist_app` 里对应两个单文件包。

---

## 9. 开发约定

* 每个源文件、每个函数、每一行可执行代码都有中文注释，说明“做什么/为什么这样做”。
* 标识符体现署名：`XuAtlas`、`xu_render_grid`、`XuUi`、`xu_export_video`、`徐某`。
* 渲染与导出共用同一套引擎函数，避免“预览正常、导出不同”。
* 不修改仓库其它目录（`shared/`、`python-tk/`、`qt-cpp/` 等）。

---

徐某 · 2026
