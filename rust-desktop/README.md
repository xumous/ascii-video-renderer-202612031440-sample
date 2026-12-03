# 徐某 ASCII 字符视频渲染器 · Rust 桌面版

> 版本：V6 字符视频·Rust 桌面版·视频/TXT导出 作者：**徐某**
> 技术路线：**Rust + Win32 FFI（零第三方 crate）**，`cargo build --release` 单 exe，
> 需要 ffmpeg 时用 `shared/pack_sfx.py` 打自解压单文件（两个图标各一份）。

本目录是 task6_3 全平台重写计划中的 **rust-desktop** 版本：功能、渲染算法、ffmpeg 导出流程与
“长视频不截断”修复逻辑，与 python-tk / c-win32 / csharp-winforms 等版本完全一致。
渲染结果实测与 c-win32 版本**逐像素相同**（见“实测记录”）。

---

## 1. 功能

| 分类   | 功能                                                                            |
|------|-------------------------------------------------------------------------------|
| 打开   | 菜单/按钮/拖拽打开视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v…）或图片（bmp/png/jpg/jpeg/gif/webp） |
| 播放   | ffmpeg rawvideo 逐帧解码 → 实时渲染彩色字符画；ffplay 播放原声；播放/暂停/停止                         |
| 参数   | 列数 10~800（默认 300，滑块）、帧率 1~60（默认 24）、音量 0~100（默认 50）、背景颜色填充开关                  |
| 显示   | 画布黑底、等比最大填充、窗口缩放自适应；空状态提示拖入视频                                                 |
| 保存   | 当前字符画保存 PNG/JPEG（PNG 用自带编码器，JPEG 走 GDI+）                                      |
| 文本   | 当前画面导出 TXT 字符画                                                                |
| 视频导出 | H.264/HEVC、MP4/MKV、帧率、列数、质量三档、GPU 加速（NVENC/QSV/AMF → CPU 回退）、保留音频、背景填充、进度条、取消 |
| 其它   | 状态栏显示 列×行 / 字符 4×8 px / 输出尺寸 / 署名；关于对话框；快捷键 Ctrl+O/S/E/T、空格、Ctrl+Q            |

画布上用 4×8 像素的字符格，行数按 `rows = round(cols * srcH * 4 / (srcW * 8))` 换算，
**画面比例永远与原视频一致**。

---

## 2. 目录结构

```
rust-desktop/
  Cargo.toml            # 唯一的工程描述文件（[dependencies] 为空 → 零第三方依赖）
  build.ps1             # 一键构建：硬链接 ffmpeg → cargo build → 图标 → 打包单文件
  README.md             # 本文档
  src/                  # 全部源码（每个文件、每个函数、每行可执行代码都有中文注释）
    main.rs             # 入口：无参数进 GUI，有参数走 CLI
    ffi.rs              # Win32 / GDI+ 裸 FFI 声明 + 字符串、路径、控制台输出工具
    atlas.rs            # 3391 字节图集常量（由 shared/atlas_blob.h 转写，自动生成）
    engine.rs           # 渲染引擎：三角滤波缩放、亮度查表、背景反解、TXT 生成
    png.rs              # 手写 PNG 编码器（存储模式 Deflate + CRC32 + Adler32）
    imgio.rs            # GDI+ 读图（bmp/png/jpg/gif/webp）与 JPEG 保存
    media.rs            # ffmpeg 定位、ffprobe 探测、子进程管道、编码器探测
    export.rs           # 字符视频导出（双进程管道 + 长视频四道校验）
    player.rs           # 实时播放（解码线程 + 最新帧缓存 + ffplay 音频）
    gui.rs              # Win32 界面：主窗口/画布/控制面板/状态栏/导出对话框/界面截图
    cli.rs              # 命令行子命令与 --selftest 自检
  assets/               # App.ico / App2.ico / app1.rc / app2.rc（图标资源）
  ffmpeg/               # ffmpeg.exe / ffprobe.exe / ffplay.exe（构建时从 shared 硬链接）
  build/                # 中间产物：app1.res / app2.res / stage（打包暂存，硬链接）
  dist/                 # 本版本 exe：xu-ascii.exe、xu-ascii_App2.exe
  dist_app/             # 单文件发行版：xu-ascii_App.exe、xu-ascii_App2.exe
```

---

## 3. 模块与调用关系

```
                     ┌──────────────────────────── main.rs ───────────────────────────┐
                     │ 无参数 → gui::run()        有参数 → ffi::attach_console() +     │
                     │                                   cli::dispatch()               │
                     └───────────────┬──────────────────────────────┬─────────────────┘
                                     │                              │
                    ┌────────────────▼───────────────┐   ┌──────────▼──────────┐
                    │            gui.rs              │   │        cli.rs       │
                    │ 主窗口/画布/面板/状态栏/导出框  │   │ --selftest/--render │
                    └──┬───────┬────────┬────────┬───┘   │ --export-text       │
                       │       │        │        │       │ --probe             │
             ┌─────────▼─┐ ┌───▼────┐ ┌─▼─────┐ ┌▼──────┐│ --export-video      │
             │ player.rs │ │imgio.rs│ │png.rs │ │export ││ --ui-snapshot       │
             │ 播放/音频 │ │ GDI+   │ │ 编码  │ │ .rs   │└──┬────────┬─────────┘
             └─────┬─────┘ └───┬────┘ └───────┘ └──┬────┘   │        │
                   │           │                   │        │        │
                   └───────────┴────────┬──────────┴────────┴────────┘
                                        │
                              ┌─────────▼──────────┐      ┌──────────────┐
                              │     engine.rs      │◄─────┤  atlas.rs    │
                              │ 缩放/查表/渲染/TXT │      │ 3391 字节图集│
                              └─────────┬──────────┘      └──────────────┘
                                        │
                              ┌─────────▼──────────┐      ┌──────────────┐
                              │     media.rs       │◄─────┤    ffi.rs    │
                              │ 定位/探测/子进程   │      │ Win32 / GDI+ │
                              └────────────────────┘      └──────────────┘
```

- **预览与导出一致性**：GUI 预览和导出视频都调用 `engine::render_grid`，
  静态图走 `engine::render_frame`，三条路径共用同一套颜色逻辑；
- **播放**：`player.rs` 的解码线程只保留“最新一帧网格”，GUI 定时器（30ms）取走并渲染，
  渲染跟不上时自动丢帧，绝不阻塞解码；
- **导出**：`export.rs` 逐帧从解码管道读 `cols×rows` 的 RGB，渲染成 `cols*4×rows*8` 后写编码管道。

---

## 4. 渲染算法（与各语言版本逐像素一致）

1. **图集**：95 个可打印 ASCII 的 4×8 alpha 蒙版（95×32 字节）+ 95 字节字符顺序 + 256 字节亮度查找表，
   共 3391 字节，内嵌在 `atlas.rs`，运行时零文件依赖。
2. **亮度**：`luma = (0.2126R + 0.7152G + 0.0722B) / 255`（Rec.709）。
3. **缩放**：三角滤波（triangle filter），下采样时把滤波支撑域按缩放比放大，
   等价于 Pillow 的 BILINEAR / Qt 的 SmoothTransformation。
4. **行数**：`rows = round(cols * srcH * 4 / (srcW * 8))`，至少 1 行。
5. **每格**：
    - `wantFg = min(1, luma + 0.26)`，`fg = scaleColor(src, wantFg)`；
    - `scaleColor` 保持色相按亮度缩放，峰值超 255 时等比压回；
    - 背景填充时 `bgY = clamp((luma - coverage*fgY) / (1-coverage), 0, 1)`，`bg = scaleColor(src, bgY)`；否则纯黑；
    - 用 4×8 蒙版在 `bg → fg` 之间线性插值，输出不透明 RGB。

---

## 5. 长视频修复（四道防线）

原版 bug：视频很长时导出中途结束、却提示“已完成”，再次同名导出还会覆盖旧文件。
根因是 `-shortest` 让**较短的音频流**决定了输出长度。本版本强制做了四件事：

1. **音频补静音**：`-af apad` + `-shortest`，输出长度由**视频帧**决定；
2. **逐帧 64 位计数**：解码结束校验 `实际帧数 ≥ 期望帧数 × 0.98`（期望 = 时长 × fps），
   不足即报“导出中断：只得到 N 帧，期望约 M 帧”，**绝不报完成**；
3. **临时文件 + 原子改名**：全程写同目录 `.名字-ascii-随机码.ext`，成功才 `MoveFile` 改名；
   目标已存在时自动追加 `_1`、`_2`…（`ffi::unique_path`），**绝不覆盖**；
4. **二次探测时长**：导出完成后再用 ffprobe 读产物时长，与 `帧数/帧率` 比对，
   容差 1.5% 且不少于 0.5 秒；不一致同样判失败并删除残片。

另外：`stdin` 阻塞写形成背压，BrokenPipe 立刻失败；任何异常都会终止两个子进程并清理临时文件；
取消导出同样终止子进程 + 删除临时文件，不留半成品。

---

## 6. 构建

### 6.1 环境

- Windows 10/11 x64
- Rust 稳定版（实测 `rustc 1.92.0`、`cargo 1.92.0`，`x86_64-pc-windows-msvc`）
- 打包单文件时还需要：Python 3（`shared/pack_sfx.py`）、MinGW gcc/windres（`C:\Qt2025\Tools\mingw1310_64\bin`）
- 图标嵌入需要 Windows SDK 的 `rc.exe`（找不到会自动跳过，改为用 SFX 外壳图标）

### 6.2 直接编译（单 exe，最快）

```powershell
cd rust-desktop
cargo build --release
# 产物：rust-desktop\target\release\xu-ascii.exe（约 371 KB，无图标）
```

因为 `[dependencies]` 为空，**不需要访问 crates.io**，断网也能构建。

### 6.3 一键构建（推荐：带图标 + 单文件发行版）

```powershell
cd rust-desktop
powershell -ExecutionPolicy Bypass -File build.ps1
# 只出 exe：       build.ps1 -SkipPack
# 不嵌入图标：     build.ps1 -SkipIcon
```

脚本做的事：

1. 把 `shared\ffmpeg\bin\{ffmpeg,ffprobe,ffplay}.exe` **硬链接**到 `rust-desktop\ffmpeg\`（不占额外空间）；
2. `cargo build --release`；
3. 用 `rc.exe` 编译 `assets\app1.rc` / `app2.rc`，再用 `cargo rustc -- -C link-arg=xxx.res`
   把 `App.ico` / `App2.ico` 链进 exe（link.exe 直接支持 .res 输入）；
4. 产物复制到 `dist\`；
5. 用 `shared/pack_sfx.py` 把 `exe + ffmpeg\` 打成两个自解压单文件到 `dist_app\`。

实测产物：

```
dist\xu-ascii.exe           771 KB   （App.ico）
dist\xu-ascii_App2.exe      771.5 KB （App2.ico）
dist_app\xu-ascii_App.exe   637.7 MB （自解压单文件，含 ffmpeg/ffprobe/ffplay）
dist_app\xu-ascii_App2.exe  637.7 MB
```

---

## 7. 单文件运行机制

`shared/pack_sfx.py` 把“GUI 启动器 stub + 程序目录”追加成一个 exe：

- 运行时解压到 **`<exe 去扩展名>_runtime\`**（例：`dist_app\xu-ascii_App_runtime\`），
  其中包含 `xu-ascii.exe` 与 `ffmpeg\`；
- 解压完成后启动 `xu-ascii.exe` 并把命令行参数**原样**传进去；
- 负载大小写在标记文件 `.payload_<size>` 里，第二次启动直接跳过解压；
- 因此程序内的 ffmpeg 定位（“程序目录\ffmpeg”）在单文件模式下同样成立。

实测：运行 `dist_app\xu-ascii_App.exe --export-video ...` 能成功调用解压目录里的 ffmpeg 出片。

---

## 8. 命令行

```
xu-ascii.exe --selftest
xu-ascii.exe --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
xu-ascii.exe --export-text <图片> <输出txt> [列数]
xu-ascii.exe --probe <视频>
xu-ascii.exe --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
xu-ascii.exe --ui-snapshot <图片或视频> <输出png> [列数]
xu-ascii.exe <媒体文件>          # 直接打开界面并播放/显示
```

退出码：`0` 成功 / `1` 内部失败 / `2` 参数错误 / `3` 渲染或保存失败 / `4` 导出失败 / `5` 探测失败。

> 说明：程序是 **GUI 子系统**（不弹黑框）。命令行模式下会 `AttachConsole(ATTACH_PARENT_PROCESS)`
> 把输出接回启动它的 PowerShell/cmd，退出码照常返回。用 `Start-Process -Wait -PassThru`
> 或在 cmd 里直接运行可拿到退出码。

### 8.1 自检输出（实测）

```
== 徐某 ASCII 自检开始 ==
[ok] 图集加载（95 字符 × 4×8 蒙版 + 256 项查找表）
[ok] 渲染 480x272（120 列 × 34 行）
[ok] TXT 字符画 1863 字符 / 23 行
[ok] PNG 保存 392045 字节
[ok] 错误路径处理（不存在的图片返回失败）
[ok] 长视频/短音频导出 4.00 秒，40 帧，编码器 libx264
[ok] 同名导出自动改名为 _1，未覆盖旧文件
== 自检全部通过 ==
```

自检会现场用 lavfi 造一段 **4 秒视频 + 1 秒音频**（正是原版被截断的场景），
导出后要求产物约 4.0 秒；再导出一次到同名目标，要求自动变成 `_1` 且旧文件大小不变。

---

## 9. 实测记录（本机）

| 项目    | 命令                                           | 结果                                                                          |
|-------|----------------------------------------------|-----------------------------------------------------------------------------|
| 构建    | `cargo build --release`                      | 成功，`Finished release profile [optimized] target(s) in 5.33s`，exe 371,712 字节 |
| 探测    | `--probe 世界很温柔…~1.mp4`                       | `video 1920x1080 duration=30.000 audio=1`                                   |
| 渲染    | `--render hh.bmp out.png 200`                | `rendered out.png 800x1248`，PNG 2.9 MB（ffprobe 读到 800×1248）                 |
| TXT   | `--export-text hh.bmp out.txt 120`           | `exported out.txt (11374 chars)`，94 行                                       |
| 导出    | `--export-video … 100 12 cpu h264 1 1 mp4`   | `exported … encoder=libx264 frames=360`，ffprobe 时长 **30.000 s**，含 aac 音轨    |
| 自检    | `--selftest`                                 | 全部通过，退出码 **0**                                                              |
| 界面    | `--ui-snapshot hh.bmp ui.png 120`            | 真实窗口截图 1158×694，中文标签/状态栏正常                                                  |
| 视频播放  | `--ui-snapshot 视频 ui-video.png 120`          | 画布出现视频字符画，状态栏“正在播放…（2.8 秒）”                                                 |
| 跨语言一致 | Rust PNG vs c-win32 PNG                      | **最大像素差 0（完全一致）**                                                           |
| 单文件   | `dist_app\xu-ascii_App.exe --render …`       | 生成 400×624 PNG，退出码 0（外壳）                                                    |
| 单文件导出 | `dist_app\xu-ascii_App.exe --export-video …` | 生成 30.000 s / 240×136 / h264+aac，说明解压目录内的 ffmpeg 被正确找到                      |

> 交叉验证说明：python-tk 版本用 Pillow 的 BILINEAR 缩放，与 C/Rust 的三角滤波在
> 细节上有平均 2.6/255 的差异（最大 200，出现在高频边缘），而 **Rust 与 c-win32 完全一致**，
> 说明本版本严格复刻了参考实现的算法。

---

## 10. 依赖与零依赖运行

- **Rust 侧**：`[dependencies]` 为空；只用系统 DLL：`kernel32`、`user32`、`gdi32`、
  `comctl32`、`comdlg32`、`shell32`、`gdiplus`。不需要任何 Visual C++ 运行库安装包
  （Rust MSVC 目标链接的是系统 uCRT，Win10/11 自带）。
- **媒体侧**：`ffmpeg/` 目录内的三个 exe（随包分发）。程序定位顺序：
  `XU_FFMPEG` 环境变量 → 程序目录\ffmpeg → 程序目录\ffmpeg\bin → 开发态上级目录 →
  程序目录 → 程序目录\bin → `C:\ffmpeg\bin` → PATH。
- 目标机器验证方法：

```powershell
# 1) 是否一个文件就能跑（自解压版）
.\xu-ascii_App.exe --selftest      # 控制台会打印“自检全部通过”
# 2) 是否不依赖系统 ffmpeg：把 PATH 里的 ffmpeg 去掉后仍能 --probe / --export-video
```

---

## 11. 常见问题（FAQ）

**Q1：提示“未找到 ffmpeg”？**
把 `ffmpeg.exe / ffprobe.exe / ffplay.exe` 放到 `xu-ascii.exe` 同级的 `ffmpeg\` 目录，
或设置环境变量 `XU_FFMPEG` 指向 ffmpeg 所在目录（或直接指向 ffmpeg.exe）。

**Q2：导出很长的视频，会不会再被截断？**
不会。音频 `-af apad` + `-shortest` 让视频帧决定长度；帧数不足期望 98% 直接报
“导出中断”，并删除临时文件；完成后还会用 ffprobe 复核时长（容差 1.5%）。

**Q3：为什么同名导出变成了 `xxx_1.mp4`？**
这是刻意的：绝不覆盖已有文件。文件名冲突时依次尝试 `_1`、`_2`…

**Q4：GPU 编码失败怎么办？**
程序会先“实测”编码器（用 1 帧黑画面真跑一次），失败即自动回退：`auto` 顺序为
NVENC → QSV → AMF → libx264/libx265；也可在导出对话框里直接选“仅 CPU”。

**Q5：单文件版解压到哪里？可以删吗？**
解压到 exe 同级的 `<名字>_runtime` 目录（里面是 `xu-ascii.exe` 与 `ffmpeg\`）。
可以随时删除，下次启动会重新解压；不写系统目录，也不需要管理员权限。

**Q6：PNG 文件为什么比别的版本大？**
本版本的 PNG 由 `src/png.rs` 手写，采用**存储模式 Deflate**（不压缩但完全合法），
换来零依赖与确定性输出。需要小体积时请保存为 JPEG（走 GDI+ 编码器）。

**Q7：命令行看不到输出 / 拿不到退出码？**
程序是 GUI 子系统。请用 `Start-Process -Wait -PassThru` 或在 cmd 中运行；
输出会通过 `AttachConsole` 回到当前控制台（重定向到文件时自动改用 UTF-8）。

---

## 12. 署名

界面标题、关于对话框、状态栏右侧均署名 **徐某**；源码内标识符/注释同样体现本项目风格
（`Atlas`、`render_grid`、`徐某` 等）。

© 徐某 · task6_3 全平台重写计划 · rust-desktop
