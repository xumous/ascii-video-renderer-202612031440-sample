# 徐某 ASCII 字符视频播放器 —— C++17 + Win32 API（VS 工程 + MinGW 构建）

> 把视频/图片实时转成**彩色 ASCII 字符画**，可播放、可保存 PNG/JPEG、可导出 TXT，
> 也可以把整段视频重新编码成“字符视频”。作者：**徐某**。
>
> 本版本是原 Qt 项目 `task6_3` 的 Win32 重写：界面全部使用系统原生控件
> （BUTTON / TRACKBAR / EDIT / UPDOWN / STATIC / CHECKBOX），只有一个自绘画布；
> 编译产物是**单个静态链接 exe**，目标机器无需安装任何运行时。

---

## 1. 特性一览

| 分类   | 能力                                                                                           |
|------|----------------------------------------------------------------------------------------------|
| 打开   | 打开/拖入视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v/ts…）、图片（bmp/png/jpg/jpeg/gif/webp）                  |
| 播放   | ffmpeg 解码 rawvideo rgb24 → 字符画；ffplay 播放原声；播放/暂停/停止/循环/音量                                    |
| 显示   | 等比最大填充、黑底画布、空状态提示；列数滑块 10~800（默认 300），字符格固定 4×8                                              |
| 保存   | 当前字符画保存 PNG / JPEG（GDI+ `Bitmap::Save`，零依赖）                                                  |
| 导出   | 当前画面导出 TXT（UTF-8）；整段视频导出字符视频                                                                 |
| 导出选项 | H.264 / HEVC、MP4 / MKV、帧率、列数、质量三档、NVENC/QSV/AMF（失败自动回退 CPU）、保留音频、背景填充                        |
| 安全   | 导出进度 + 取消；长视频帧数/时长双校验；临时文件原子改名；同名自动 `_1`，**绝不覆盖**                                            |
| 命令行  | `--selftest` / `--render` / `--export-text` / `--probe` / `--export-video` / `--ui-snapshot` |
| 快捷键  | `Ctrl+O` 打开、`Ctrl+S` 保存、`Ctrl+E` 导出视频、`Ctrl+T` 导出 TXT、`空格` 播放暂停、`Ctrl+Q` 退出                  |

---

## 2. 目录结构

```
cpp-win32-vs/
├─ src/                     # 全部源码（VS 与 MinGW 共用同一份）
│  ├─ atlas_blob.h           # 内嵌图集：95×32 蒙版 + 95 字符顺序 + 256 查找表（3391 字节）
│  ├─ Engine/XuAsciiEngine.* # 渲染引擎（纯计算，无窗口依赖）
│  ├─ Media/XuUtil.*         # UTF-8/UTF-16 转换、路径、目录、唯一文件名、日志尾巴
│  ├─ Media/XuImage.*        # GDI+ 读写图片（PNG/JPEG/BMP…）
│  ├─ Media/XuFfmpeg.*       # ffmpeg 定位、媒体探测、编码器实测、子进程管道封装
│  ├─ Media/XuPlayback.*     # 播放引擎（解码线程 + ffplay 音频）
│  ├─ Export/XuExport.*      # 导出字符视频（长视频修复全部在这里）
│  ├─ Ui/XuMainWindow.*      # 主窗口：菜单 + 画布 + 右侧面板 + 状态栏
│  ├─ Ui/XuExportDialog.*    # 导出对话框（原生控件 + 后台线程 + 进度/取消）
│  ├─ Main/main.cpp          # 入口：图形界面 + 命令行自检/渲染/导出
│  └─ res/app1.rc, app2.rc   # 图标 + 版本信息（App.ico / App2.ico 两个版本）
├─ assets/App.ico, App2.ico  # 图标（与 rc 对应）
├─ ffmpeg/                   # ffmpeg/ffplay/ffprobe 三个 exe（构建时为 shared/ffmpeg/bin 的硬链接）
├─ XyxAsciiWin32.vcxproj     # Visual Studio 2022 工程（x64 / C++17 / /MT / Unicode）
├─ XyxAsciiWin32.sln         # VS 解决方案
├─ build.ps1                 # 一键构建 + 打包脚本（MinGW）
├─ build/                    # 编译中间产物与直跑用 exe
├─ dist/                     # 未打包的 exe（两个图标版本）
└─ dist_app/                 # 单文件发行包（内含 ffmpeg/ffprobe/ffplay）
```

---

## 3. 模块逻辑与调用关系

```
                       ┌──────────────────────────────┐
                       │        Main/main.cpp          │
                       │  wWinMain：GUI 或命令行分派    │
                       └──────┬───────────────┬───────┘
              图形界面         │               │  命令行（--render/--export-text/
                       ┌──────▼──────┐        │  --probe/--export-video/--selftest）
                       │ Ui/主窗口    │        │
                       │ XuMainWindow│        │
                       └──┬───┬───┬──┘        │
        播放控制/取帧      │   │   │  导出对话框 │
                 ┌────────┘   │   └──────────┐│
                 │            │              ││
        ┌────────▼──────┐ ┌───▼─────────┐ ┌──▼▼─────────────┐
        │ Media/        │ │ Engine/     │ │ Export/         │
        │ XuPlayback    │ │ XuAscii     │ │ XuExport        │
        │ (解码线程+音频)│ │ Engine      │ │ (解码→渲染→编码) │
        └────┬──────────┘ │ (图集/查表)  │ └──┬───────────────┘
             │            └─────────────┘    │
             │  ffmpeg 管道 / 探测 / 编码器实测│
        ┌────▼──────────────────────────────▼───┐
        │            Media/XuFfmpeg              │
        │ 定位工具 · ffprobe 探测 · XuProcess    │
        └────┬──────────────────────────────────┘
             │ GDI+ 图片读写 · 路径/编码工具
        ┌────▼───────────────┬───────────────────┐
        │ Media/XuImage      │ Media/XuUtil      │
        └────────────────────┴───────────────────┘
```

关键点：

* **Engine 是纯函数模块**，不碰窗口、GDI+、ffmpeg，因此界面线程与导出线程可以同时调用，
  保证“预览看到的”与“导出的”逐像素一致。
* **XuProcess** 统一封装“stdin 可写 / stdout 可读 / stderr 落盘”的子进程管道：
  解码（读管道）与编码（写管道）都复用它，阻塞写天然形成**背压**。
* **导出线程**只通过 `PostMessage` 通知对话框（`WM_APP+1` 进度、`WM_APP+2` 完成），
  绝不跨线程直接操作控件。

---

## 4. 渲染算法（与 SPEC 第 2 节、python 参考实现逐项对齐）

1. **图集**：可打印 ASCII 32~126 共 95 个字符，等宽粗体 6 倍超采样后缩到 4×8，
   alpha 均值 = 墨量 coverage，按 coverage 升序排序。数据内嵌在 `src/atlas_blob.h`。
2. **行数**：`rows = round(cols * srcH * 4 / (srcW * 8))`，至少 1 行 —— 画面比例由此固定。
3. **缩放**：三角形核 + 支撑随缩小倍数放大（等价 PIL 的 `BILINEAR`、Qt 的
   `SmoothTransformation` 缩小行为），避免大倍数下采样产生摩尔纹。
4. **亮度**：`luma = (0.2126R + 0.7152G + 0.0722B)/255`；查表下标
   `min(luma*255, 255)`，`target = min(luma, 0.82)` 已烘进 256 项查找表。
5. **每格**：`wantFg = min(1, luma + 0.26)`；`fg = scaleColor(src, wantFg)`；
   背景填充开时 `bgY = clamp((luma - coverage*wantFg)/(1-coverage), 0, 1)`，
   `bg = scaleColor(src, bgY)`，否则 `bg = 黑`；最后用 4×8 alpha 蒙版在 bg→fg 间插值。
6. **输出尺寸**：`cols*4 × rows*8`。

实测与 python-tk 版本对比（同一张 1200×672 图片、120 列）：
`130560` 个像素中 **98.4% 的通道差 ≤ 2**（均值 1.62），仅 0.5% 像素因字符边界选择不同
而差异较大 —— 属于浮点/滤波实现的正常误差，肉眼不可分辨。

---

## 5. 长视频被截断的根因与强制修复

原版问题：长视频导出到一半就结束，程序却提示“已完成”，再导出同名文件还会覆盖旧的。

根因：`-shortest` 会在**较短的音频流**结束处截断输出（长视频音频常比视频短）；
产物直接用 `-y` 覆盖且没有帧数/时长校验，截断物被当成完整结果。

本版本的强制修复（全部在 `Export/XuExport.cpp`）：

1. 音频用 `-af apad`（无限补静音）+ `-shortest`，让**视频长度**决定输出长度；
2. 全部帧写入同目录临时文件 `.名字-ascii-随机码.ext`，成功后再 `MoveFile` 原子改名；
   目标已存在时自动追加 `_1`、`_2`…（`xuUniquePath`），**绝不覆盖**；
3. 逐帧计数（64 位），解码器退出码必须为 0，且 `实际帧数 ≥ 期望帧数×0.98`
   （期望 = 时长 × fps），否则删除临时文件并报“导出中断”，**不得报完成**；
4. 完成后用 ffprobe 再读产物时长，与 `帧数/fps` 比对（容差 `max(0.5s, 1.5%)`），
   不一致同样判失败并删除残缺文件；
5. 阻塞写管道形成背压，写失败/编码器提前退出立即终止两个子进程并清理临时文件；
6. 取消导出：终止子进程、删除临时文件、提示“已取消”，不留半成品；
7. 逐帧流式处理，不缓存整段视频，长视频内存占用恒定。

---

## 6. 依赖与构建

### 6.1 依赖

| 依赖                                                                                | 说明                                            |
|-----------------------------------------------------------------------------------|-----------------------------------------------|
| MinGW-w64 g++ 13.1（`C:\Qt2025\Tools\mingw1310_64\bin`）                            | 本仓库实测使用的工具链                                   |
| Windows SDK / VS2022（v143）                                                        | 用 VS 工程时的工具链                                  |
| gdiplus / comctl32 / shlwapi / ole32 / uuid / gdi32 / comdlg32 / shell32 / user32 | 全是 Windows 自带组件                               |
| ffmpeg / ffprobe / ffplay                                                         | 随包分发（`shared/ffmpeg/bin` → 本目录 `ffmpeg/` 硬链接） |

**没有任何第三方库**：图片编解码用 GDI+，界面用系统控件，视频处理全部交给 ffmpeg 进程。

### 6.2 一键构建（推荐）

```powershell
cd cpp-win32-vs
powershell -ExecutionPolicy Bypass -File .\build.ps1          # 编译 + 打包单文件
powershell -ExecutionPolicy Bypass -File .\build.ps1 -NoPack  # 只编译
powershell -ExecutionPolicy Bypass -File .\build.ps1 -Clean   # 先清理再编译
```

### 6.3 手工编译命令（本项目实际验证过的命令）

```powershell
$g = "C:\Qt2025\Tools\mingw1310_64\bin\g++.exe"
$wr = "C:\Qt2025\Tools\mingw1310_64\bin\windres.exe"

# 1) 资源（两份图标版本）
cd src\res
& $wr app1.rc -O coff -o ..\..\build\app1_res.o
& $wr app2.rc -O coff -o ..\..\build\app2_res.o
cd ..\..

# 2) 编译（逐个 cpp）
& $g -std=c++17 -O2 -Wall -Wextra -DUNICODE -D_UNICODE -municode -fno-exceptions `
     -c src\Engine\XuAsciiEngine.cpp -o build\XuAsciiEngine.o
# …… 其余 8 个 cpp 同理（见 build.ps1 的 $srcFiles）

# 3) 静态链接（单 exe，无 DLL）
& $g -o build\XyxAsciiWin32.exe build\*.o `
     -static -static-libgcc -static-libstdc++ -mwindows -municode -s `
     -lgdiplus -lcomctl32 -lshlwapi -lole32 -luuid -lgdi32 -lcomdlg32 -lshell32 -luser32 -ladvapi32
```

### 6.4 Visual Studio 2022

打开 `XyxAsciiWin32.sln`（或直接打开 `XyxAsciiWin32.vcxproj`），选择 `Release | x64` 生成。
工程已配置：C++17、Unicode、运行库 `/MT`、子系统 Windows、链接 `gdiplus/​comctl32/​shlwapi/​ole32/​uuid/…`。
产物在 `build/vs/Release/XyxAsciiWin32.exe`。
需要 App2.ico 版本时，把工程里 `ResourceCompile` 的 `src\res\app1.rc` 改成 `src\res\app2.rc` 重新生成即可。

### 6.5 打包成真正单文件

```powershell
python ..\shared\pack_sfx.py --folder build\stage_app --entry XyxAsciiWin32.exe `
       --output dist_app\XyxAsciiWin32_App.exe --icon assets\App.ico
```

`build.ps1` 已自动完成（stage 目录里的 ffmpeg 用硬链接，不额外占磁盘）。
运行单文件时它会自解压到 **`<exe 去扩展名>_runtime`**（与 exe 同级的新目录），再启动内部程序。

---

## 7. 运行与验证

### 7.1 目标机器零依赖验证

1. 把 `dist_app\XyxAsciiWin32_App.exe`（单个文件，约 638 MB）复制到任意干净的 Windows 10/11 x64；
2. 双击运行 → 应直接出现主窗口（不会提示缺少 vcruntime/msvcp/qt 之类）；
3. 拖一个 mp4 进去 → 有画面、有声音；点“导出字符视频” → 进度条跑到 100% 且弹“导出完成”；
4. 再导出一次同名文件 → 目录里出现 `xxx_1.mp4`，原文件仍在；
5. 命令行验证（在 cmd 里执行）：

```bat
XyxAsciiWin32_App.exe --selftest
echo %ERRORLEVEL%      :: 期望 0
```

> 单文件包内部的 `--selftest` 由解压出的真实程序执行；退出码 0 表示
> 渲染、TXT、PNG、错误路径、长视频修复、同名不覆盖全部通过。

### 7.2 命令行接口（SPEC 第 7 节）

```bat
程序 --selftest
程序 --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
程序 --export-text <图片> <输出txt> [列数]
程序 --probe <视频>
程序 --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
程序 --ui-snapshot <图片> <输出png> [列数]
```

本机实测输出：

```text
> XyxAsciiWin32.exe --probe 世界很温柔—《龙族》上杉绘梨衣~1.mp4
video 1920x1080 duration=30.000 audio=1

> XyxAsciiWin32.exe --render 图片.png out.png 120
rendered out.png 480x272

> XyxAsciiWin32.exe --export-text 图片.png out.txt 100
exported out.txt (2828 chars)

> XyxAsciiWin32.exe --export-video in.mp4 out.mp4 120 10 auto h264 2 1 mp4
progress 100% (300/300)
exported out.mp4 encoder=h264_nvenc frames=300
（再用 --probe 校验：video 480x272 duration=30.000 audio=1）

> XyxAsciiWin32.exe --selftest
== xu ascii selftest start ==
[ok] render 480x272 (120 cols x 34 rows)
[ok] text art 1863 chars, 23 lines
[ok] png saved (exists)
[ok] error paths rejected
[ok] probe: 320x240 duration=4.000 audio=1
[ok] long video export: 4.00s, 40 frames, encoder=libx264
[ok] no overwrite: second export -> ...\out_1.mp4
== selftest passed ==
```

说明：`--selftest` 会现场用 ffmpeg 生成 **4 秒视频 + 1 秒音频**（故意让音频更短，复现原版截断场景），
导出后断言输出时长 ≈ 4 秒而不是 1 秒；随后对同一路径再导一次，断言生成 `_1` 且原文件未被覆盖。

---

## 8. 常见问题（FAQ）

**Q1：提示“未找到 ffmpeg”，怎么办？**
点击导出对话框里的“定位 ffmpeg...”，选择 `ffmpeg.exe`；程序会执行 `ffmpeg -version` 校验并把路径记到
注册表 `HKCU\Software\XuMou\XyxAsciiWin32`，下次自动使用。定位顺序为：
注册表记忆 → 环境变量 `XU_FFMPEG` → `exe目录\ffmpeg` → `exe目录\ffmpeg\bin` → `exe目录` → `exe目录\bin`
→ 上级目录\ffmpeg → `C:\ffmpeg\bin` → `C:\Program Files\ffmpeg\bin` → `PATH`。

**Q2：没有 ffprobe 能用吗？**
可以。程序在没有 ffprobe 时改用 `ffmpeg -i` 的文本输出兜底解析分辨率/时长/音轨，功能不退化。

**Q3：为什么导出完成后的文件名多了 `_1`？**
这是刻意的：目标已存在时自动追加 `_1`、`_2`…，**永不覆盖**旧文件（SPEC 强制要求）。

**Q4：导出中途提示“导出中断：只得到 X 帧”？**
说明解码器在结束前就 EOF（源文件损坏/读盘出错），或实际时长比探测的短。
程序会**删除临时文件**并如实报错，绝不会把残缺文件当成功结果。

**Q5：为什么 GPU 编码器被跳过？**
每个候选编码器都会先用 1 帧黑画面实测（`-frames:v 1 ... -f null -`），
只有真的能初始化才会使用；NVENC/QSV/AMF 不可用时自动回退 `libx264`/`libx265`。

**Q6：单文件 exe 解压到哪里？会污染系统吗？**
只解压到 **exe 同级的 `<程序名>_runtime` 目录**，不会写到系统目录；
删掉该目录后下次启动会重新解压（用 `.payload_<大小>` 标记跳过重复解压）。

**Q7：列数滑块拖动后画面会闪一下？**
视频模式下改列数/帧率需要重启解码进程（`-vf scale=` 参数变了），所以会有一帧级闪动；
图片模式则是即时重渲染，无闪烁。背景填充开关始终是即时生效的，不需要重启解码。

**Q8：界面文字很小 / 想放大？**
程序使用系统消息字体（跟随系统 DPI 设置与缩放比例），不额外缩放界面元素。

---

## 9. 许可与署名

本项目为教学/自用工具，作者 **徐某**。
随包分发的 ffmpeg/ffprobe/ffplay 遵循其自身许可（GPL/LGPL），版权归 FFmpeg 项目所有。
