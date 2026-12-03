# 徐某 ASCII 视频渲染器 · R + tcltk 桌面版

> 作者：**徐某**。这是 task6_3（原 Qt 版“徐某 ASCII 视频渲染器”）的 **R 语言 + tcltk** 重写版。
> 与其它 22 个语言版本共用同一份图集数据（`shared/atlas_base64.txt`）、同一套渲染算法、
> 同一套 ffmpeg 导出流程，以及同一套“长视频不被截断”的修复逻辑。

---

## 1. 功能一览

| 分类  | 能力                                                                                         |
|-----|--------------------------------------------------------------------------------------------|
| 打开  | 视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v）、图片（bmp/png/jpg/jpeg/gif/webp）；按钮选择、拖入（需 tkdnd）或粘贴路径回车 |
| 播放  | 播放 / 暂停（空格）/ 停止；ffmpeg 解码视频帧、ffplay 播放原声；帧率 1~60（默认 24）；音量 0~100（默认 50）                    |
| 画面  | 彩色字符画，字符格固定 4×8 像素，列数 10~800（默认 300），行数按原视频宽高比自动换算，画布黑底等比最大填充                              |
| 背景  | “背景颜色填充”开关：开 = 每个字符格用同色暗光补齐底色；关 = 纯黑底只显示彩色笔画                                               |
| 保存  | 当前字符画 → PNG（R 侧写 PPM，再用 ffmpeg 转 PNG；没有 ffmpeg 时退回 R 原生 `png()` 设备）                        |
| 导出  | 当前画面 → TXT 字符画；整段视频 → 字符视频（H.264/HEVC、MP4/MKV、帧率、列数、质量三档、GPU 加速、保留音频、背景填充、进度 + 取消）         |
| 状态栏 | 左：操作提示与播放进度；右：`列×行 · 字符 4×8 px · 输出 W×H · 徐某`                                              |

快捷键：`Ctrl+O` 打开、`Ctrl+S` 保存 PNG、`Ctrl+E` 导出视频、`Ctrl+T` 导出 TXT、`空格` 播放/暂停、`Ctrl+Q` 退出。

---

## 2. 目录结构

```
r-desktop/
  src/
    xu_atlas.R      图集模块：内嵌 base64（3391 字节）+ 纯 R base64 解码器 → 95×8×4 蒙版/字符表/查找表
    xu_ascii.R      渲染引擎：亮度、查表、前景/背景色、4×8 蒙版合成、双线性缩放、PPM/PNG 输出
    xu_ffmpeg.R     ffmpeg 层：工具定位、媒体探测、编码器实测与回退、流式导出（含长视频校验）、播放引擎
    xu_app.R        tcltk 界面：菜单、画布、控制面板、状态栏、导出对话框、关于
    main.R          入口与命令行：--selftest / --render / --export-text / --probe / --export-video / --ui-snapshot
  native/
    launcher.c      原生启动器：设置无空格 TMP、调用 Rscript.exe、透传参数与退出码、GUI 子系统无黑框
  ffmpeg/           随包分发的 ffmpeg.exe / ffprobe.exe / ffplay.exe（构建时从 shared 硬链接）
  assets/           App.ico、App2.ico（构建时从项目根复制）
  runtime/
    R/              项目内静默安装的 R 4.6.2 运行时（含 tcltk）
  build.ps1         一键构建脚本（UTF-8 with BOM）
  dist/             XyxAsciiR.exe（启动器）、XyxAsciiR_console.exe（控制台调试版）
  dist_app/         XyxAsciiR_App.exe / XyxAsciiR_App2.exe（单文件自解压 exe，两个图标）
```

### 模块调用关系

```
main.R ──┬─ xu_app_run()（GUI）───┬─ xu_app_open() ─ xu_probe() / xu_load_media_grid()
         │                        ├─ xu_app_show_grid() ─ xu_render_grid() → xu_ppm_write() → Tk PhotoImage
         │                        ├─ xu_app_start() ─ xu_player_open/start/next/stop（ffmpeg + ffplay）
         │                        └─ xu_app_export_dialog() ─ xu_export_video()
         └─ CLI 子命令 ─────────── xu_render_grid() / xu_text_art_grid() / xu_export_video()

xu_render_grid() 依赖 xu_atlas()（图集）；xu_export_video() / xu_player_* 依赖 xu_find_tool() 定位 ffmpeg。
```

---

## 3. 渲染算法（与所有版本逐像素一致）

1. 亮度：`luma = (0.2126R + 0.7152G + 0.0722B) / 255`（Rec.709）。
2. 选字符：`luma` 取整 0~255 作为下标查 256 项查找表（表内就是“coverage ≤ target 的最后一个字符”）。
3. 前景：`wantFg = min(1, luma + 0.26)`，`scaleColor` 保持色相缩放，峰值超 255 时整像素等比压回。
4. 背景（填充开）：`bgY = clamp((luma - coverage·fgY) / (1 - coverage), 0, 1)`；关：纯黑。
5. 合成：每字符格按 4×8 alpha 蒙版在 `bg → fg` 之间线性插值，输出 `cols*4 × rows*8` 的 RGB 图。
6. 行数：`rows = round(cols * srcH * 4 / (srcW * 8))`，至少 1 行。
7. 缩放原帧一律平滑采样：ffmpeg 用 `flags=lanczos`，R 侧兜底用双线性。

> R 实现的性能要点：整帧用“数组 + 广播”向量化（每帧约 55~120 ms @300 列），
> 渲染结果直接按“通道优先”布局组织，`as.vector()` 就是 PPM/rawvideo 需要的字节序，
> 省掉两次 240 万元素的 `aperm`。

---

## 4. 依赖获取与构建

### 4.1 依赖

| 依赖                        | 说明                                                | 获取方式                                                                                                                                                  |
|---------------------------|---------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------|
| R 4.6.2 for Windows       | 解释器 + tcltk（**不安装任何第三方 R 包**，只用 base/recommended） | CRAN：`https://cloud.r-project.org/bin/windows/base/R-4.6.2-win.exe`；国内镜像：`https://mirrors.tuna.tsinghua.edu.cn/CRAN/bin/windows/base/R-4.6.2-win.exe` |
| ffmpeg / ffprobe / ffplay | 解码、探测、编码、放音                                       | 项目 `shared/ffmpeg/bin`（构建时硬链接到 `r-desktop/ffmpeg/`）                                                                                                   |
| MinGW-w64（gcc + windres）  | 编译 `native/launcher.c` 与单文件外壳                     | 本机实测：`C:\Qt2025\Tools\mingw1310_64\bin` 或 `C:\msys64\ucrt64\bin`                                                                                      |
| Python 3                  | 运行 `shared/pack_sfx.py` 打包单文件 exe                 | 任意 3.x                                                                                                                                                |

### 4.2 一键构建（实际执行过的命令）

```powershell
cd r-desktop
powershell -ExecutionPolicy Bypass -File .\build.ps1                # 完整构建（含两个单文件 exe）
powershell -ExecutionPolicy Bypass -File .\build.ps1 -SkipPack      # 只编译启动器
powershell -ExecutionPolicy Bypass -File .\build.ps1 -RunSelftest   # 构建后自检
powershell -ExecutionPolicy Bypass -File .\build.ps1 -InstallR      # 只安装/修复 R 运行时
```

脚本内部实际执行的等价命令：

```powershell
# 1) 静默安装 R 到项目内（Inno Setup 参数）
Start-Process .\runtime\R-4.6.2-win.exe -Wait -ArgumentList '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/DIR="<r-desktop>\runtime\R"'

# 2) ffmpeg 硬链接（同一分卷不占空间）
New-Item -ItemType HardLink -Path .\ffmpeg\ffmpeg.exe -Target ..\shared\ffmpeg\bin\ffmpeg.exe

# 3) 编译启动器
windres -c 65001 -i native\launcher.rc -O coff -o native\launcher.res.o
gcc -O2 -s -municode -mwindows native\launcher.c native\launcher.res.o -o dist\XyxAsciiR.exe -luser32 -lshell32

# 4) 单文件 exe（两个图标）
python ..\shared\pack_sfx.py --folder build_pack --entry XyxAsciiR.exe --output dist_app\XyxAsciiR_App.exe  --icon assets\App.ico
python ..\shared\pack_sfx.py --folder build_pack --entry XyxAsciiR.exe --output dist_app\XyxAsciiR_App2.exe --icon assets\App2.ico
```

> **重要**：R for Windows 启动时若 `TMP/TEMP` 路径里带空格，会直接
> `Fatal error: 'R_TempDir' contains space` 退出。所以：
> * 启动器 `native/launcher.c` 会先把 `TMP/TEMP/TMPDIR` 改到一个不含空格且可写的目录；
> * `build.ps1` 也会把 `$env:TMP` 指到 `runtime\tmp`；
> * 手动跑 `Rscript` 时请自行设置，例如
    > `$env:TMP="D:\no-space\tmp"; .\runtime\R\bin\Rscript.exe --vanilla src\main.R --selftest`。

---

## 5. 命令行自检契约

```text
Rscript src/main.R                                   打开图形界面
Rscript src/main.R <视频|图片>                        直接打开并播放
Rscript src/main.R --selftest                        自检（含长视频修复验证）
Rscript src/main.R --render <图片> <png> [列数] [格宽] [格高] [填充0/1]
Rscript src/main.R --export-text <图片> <txt> [列数]
Rscript src/main.R --probe <视频>
Rscript src/main.R --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
Rscript src/main.R --ui-snapshot <图片> <png> [列数]
```

`--selftest` 会真正验证：

1. 图集解码（3391 字节 / 95 字符 / 256 项查找表）；
2. 渲染尺寸与“非全黑”；
3. TXT 字符画非空；
4. 错误路径（网格尺寸不符、文件不存在）安全返回；
5. **长视频修复**：生成“4 秒画面 + 1 秒音频”的视频 → 导出 → 校验产物时长仍为 4 秒
   （证明 `-af apad` + `-shortest` 由视频长度决定结束，而不是被 1 秒音轨截断）；
6. **同名不覆盖**：对同一输出名再导一次，新文件必须是 `xxx_1.mp4`，原文件仍在；
7. 失败路径清理：临时目录里不能残留 `.名字-ascii-*` 半成品。

实测输出（本机 R 4.6.2）：

```
[PASS] 图集解码：3391 字节（期望 3391）
[PASS] 渲染尺寸：240×136（60 列 → 17 行）
[PASS] 渲染非空：平均亮度 117.85
[PASS] 导出字符视频：xu-selftest-out.mp4（32 帧）
[PASS] 时长校验：产物 4.00 秒（未被 1 秒音轨截断，容差 1.5%）
[PASS] 同名不覆盖：新文件 xu-selftest-out_1.mp4
==== 自检结果：全部通过 ====
```

---

## 6. 长视频导出为什么不会再被截断

| 原版 bug 根因                                          | 本版本修复                                                                |
|----------------------------------------------------|----------------------------------------------------------------------|
| `-shortest` 让输出停在较短的**音频**结束处，视频被提前砍断，ffmpeg 却正常退出 | 音频一律加 `-af apad`（无限补静音）再配 `-shortest`，由**视频帧数**决定结束；无音频时只映射视频流       |
| `-y` 直接覆盖 + 无校验，截断产物被当成完整结果                        | 先写同目录临时文件 `.名字-ascii-随机码.ext`，成功后才原子改名；目标同名自动追加 `_1`、`_2`…           |
| 双进程管道没说清“解码提前 EOF”，错误被吞                            | 逐帧计数 + 解码/编码退出码（由 `.bat` 回显到状态文件）+ 实际帧数 `< 期望×0.98` 直接判“导出中断”并删除临时文件 |
| 没有产物二次校验                                           | 导出后再用 ffprobe 读产物时长，与 `帧数/fps` 差 > max(0.5s, 1.5%) 同样判失败并删除          |
| 管道短读导致误判解码结束（R 特有坑）                                | `xu_read_exact()` 循环读到满一帧；`writeBin` 阻塞形成背压，Broken pipe 立即转成明确错误     |
| 取消导出留下半成品                                          | 取消 → 结束 ffmpeg → 删除临时文件 → 提示“已取消”，不产生任何残留                            |

---

## 7. 单文件 exe 说明

* 产物：`dist_app/XyxAsciiR_App.exe`、`dist_app/XyxAsciiR_App2.exe`（仅图标不同）。
* 结构：`shared/sfx_launcher.c` 编译的自解压外壳 + 追加负载（启动器、`src/`、`ffmpeg/`、`runtime/R/`、`assets/`）。
* 首次运行解压到 **exe 同级目录** 的 `<exe 去扩展名>_runtime\`（例如
  `XyxAsciiR_App_runtime\`），之后启动直接复用（负载大小一致就跳过解压）。
* 解压后实际执行的入口是 `XyxAsciiR.exe`（原生启动器）→ `runtime\R\bin\Rscript.exe --vanilla src\main.R`。
* 卸载/清理：删除单文件 exe 与同名 `_runtime` 目录即可，不写注册表、不写系统目录。

---

## 8. 目标机器零依赖运行验证

1. 只把 `dist_app\XyxAsciiR_App.exe` 拷到一台**没装 R、没装 ffmpeg** 的机器；
2. 双击运行（首次会花十几秒解压约 850MB 到 `XyxAsciiR_App_runtime\`）；
3. 界面出现后：打开视频 → 自动播放 → 右侧列数滑块拖动 → 导出视频；
4. 命令行验证（会自动借用父控制台输出）：
   ```powershell
   .\XyxAsciiR_App.exe --selftest
   echo $LASTEXITCODE   # 0 表示全部通过
   .\XyxAsciiR_App.exe --probe "D:\video.mp4"
   ```

---

## 9. 常见问题（FAQ）

**Q1：启动就报 `Fatal error: 'R_TempDir' contains space`？**
A：`TMP/TEMP` 路径里有空格。用启动器（`dist\XyxAsciiR.exe` 或单文件 exe）会自动规避；
手动 `Rscript` 时先设置 `$env:TMP` 到不含空格的目录。

**Q2：提示“未找到 ffmpeg”？**
A：程序按 `XU_FFMPEG` 环境变量 → 程序目录\ffmpeg → 程序目录 → 常见安装目录 → PATH 的顺序查找；
导出对话框里有 ffmpeg 状态与“定位 ffmpeg…”按钮，选中后会校验 `ffmpeg -version` 并记住（本次运行内有效）。

**Q3：导出中途提示“导出中断：只得到 N 帧，期望约 M 帧”？**
A：这是**故意的**。说明解码器提前结束（文件损坏、磁盘满、被杀）或输出被截断。
临时文件会被删除，不会产生“看起来完整”的残缺视频。请检查磁盘空间与源文件。

**Q4：为什么导出的文件名多了 `_1`？**
A：同名文件绝不覆盖，`xu_unique_path()` 会自动追加 `_1`、`_2`…

**Q5：导出很慢？**
A：R 是解释型语言，300 列时每帧渲染约 55~120 ms。降低列数（如 200）或帧率（如 15）会明显变快；
显卡编码（NVENC/QSV/AMF）只影响编码速度，渲染速度取决于 CPU 单核性能。

**Q6：拖拽没反应？**
A：Tcl/Tk 本身不支持拖放，需要 `tkdnd` 扩展（R 自带 Tk 通常没有）。
没有 tkdnd 时界面右下角提供“拖入/粘贴路径回车打开”的输入框，功能等价。

**Q7：视频播放无声音？**
A：声音由 `ffplay` 播放；若 `ffplay.exe` 缺失（只剩 ffmpeg）则静音播放，画面不受影响。

---

## 10. 已验证的运行结果（本机构建记录）

| 验证项             | 命令                                                          | 结果                                                              |
|-----------------|-------------------------------------------------------------|-----------------------------------------------------------------|
| tcltk 可用性       | `Rscript -e 'capabilities("tcltk")'`                        | `TRUE`（Tcl/Tk 8.6）                                              |
| 自检              | `Rscript src\main.R --selftest`                             | 全部 PASS，退出码 0                                                   |
| 探测示例视频          | `--probe 世界很温柔…~1.mp4`                                      | 1920×1080、30.00 秒、有音轨                                           |
| 静态渲染            | `--render hh2.bmp out.png 300`                              | 1200×1200 PNG（300 列 × 150 行），画面与 Python 版一致                     |
| 导出 TXT          | `--export-text hh2.bmp out.txt 120`                         | 120 列 × 60 行                                                    |
| 导出视频（真实 30 秒视频） | `--export-video … 120 24 auto h264 1 1 mp4`                 | 480×272、30.00 秒、720 帧、约 32 秒完成                                  |
| 导出 HEVC + MKV   | `--export-video clip3.mp4 out.mkv 80 12 cpu hevc 0 0 mkv`   | libx265、36 帧、3.02 秒                                             |
| GPU 编码          | `--export-video clip3.mp4 out.mp4 80 12 nvenc h264 2 1 mp4` | 实测走 `h264_nvenc`；无显卡的机器会自动回退 libx264（`xu_probe_encoder` 实测 1 帧） |
| GUI             | 双击/命令行打开视频                                                  | 播放、滑块、导出对话框、进度与完成提示均正常                                          |

---

## 11. 已知限制

* R 单线程：播放时渲染跟不上会自动丢帧（不卡界面，但画面帧率可能低于设定值）。
* 画布缩放用 Tk 的整数因子 `zoom/subsample`（从 1~8 的分子分母里挑最接近的比例），
  极端窗口尺寸下会有轻微比例误差（不会丢失内容，始终等比完整显示）。
* 拖放依赖 `tkdnd`，缺失时用路径输入框代替。
* 单文件 exe 体积较大（约 850MB），首次启动解压需要十几秒。
