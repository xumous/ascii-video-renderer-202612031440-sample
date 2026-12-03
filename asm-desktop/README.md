# 徐某 ASCII 字符视频渲染器 · x86-64 GAS 汇编版

> 用 **纯 x86-64 汇编（GNU as / GAS，Intel 语法）** 从零重写 task6_3 的全部功能：
> Win32 原生窗口界面、95 字符 ASCII 视频渲染、随包 FFmpeg 解码/编码、PNG/TXT 导出、
> 字符视频导出（含长视频完整性校验），以及一整套命令行自检接口。
>
> 全工程 **没有一行 C/C++ 实现代码**：`src/*.S` 是汇编，`src/*.h`/`*.inc` 只提供常量与宏，
> 唯一的 C 代码是 `shared/pack_sfx.py` 调用 MinGW 编译的单文件启动器 stub（打包用，与功能无关）。

- 作者署名：**徐某**
- 版本：V6 汇编版
- 产物：`dist\xu_ascii_asm.exe`、`dist\xu_ascii_asm_App2.exe`
  （单文件版：`dist_app\xu_ascii_asm_App.exe`、`dist_app\xu_ascii_asm_App2.exe`）

---

## 一、这个程序能做什么

| 能力          | 说明                                                                                                               |
|-------------|------------------------------------------------------------------------------------------------------------------|
| 打开视频        | 按钮 / 菜单 / `Ctrl+O` / **把文件拖进窗口**；用随包 `ffprobe` 探测分辨率、时长、有无音轨                                                     |
| 打开图片        | PNG / JPEG / BMP / GIF / WEBP（GDI+ 解码），直接渲染成字符画                                                                  |
| 播放          | ffmpeg 解码 → 原始 RGB 帧走**匿名管道**逐帧读入（流式，不缓存整段视频）→ 渲染 → 通知界面重绘；ffplay 单独播声音                                          |
| 播放/暂停（空格）   | 暂停会记下当前播放位置，再按空格从该位置续播                                                                                           |
| 停止          | 杀掉解码/播放进程，回到停止态                                                                                                  |
| 列数滑块 10~800 | 实时改变字符列数：图片立刻重渲染，视频从当前位置重启播放                                                                                     |
| 帧率滑块 1~60   | 播放节奏与导出帧率都用它                                                                                                     |
| 音量滑块 0~100  | 传给 ffplay 的音量；0 = 不启动 ffplay                                                                                     |
| 背景颜色填充      | 勾选后字符背景用画面平均色填充（不勾则纯黑底 + 前景色字符）                                                                                  |
| 保存 PNG      | 当前字符画存成 PNG（GDI+ 编码）                                                                                             |
| 导出 TXT      | 当前字符画存成纯文本（每行 = 一行字符，UTF-8 无 BOM）                                                                                |
| 导出视频        | 弹出导出面板：路径/浏览、H.264/HEVC、MP4/MKV、帧率、列数、质量三档、显卡加速（自动/CPU/NVENC/QSV/AMF）、保留音频、背景填充、源/输出信息、ffmpeg 状态与"定位…"、开始/取消、进度条 |
| 关于          | 版本说明、算法参数、ffmpeg 来源、署名                                                                                           |
| 状态栏         | 左 = 操作提示；右 = `列×行 · 字符 4×8 px · 输出 W×H · 徐某`                                                                     |

快捷键：`Ctrl+O` 打开、`Ctrl+S` 保存 PNG、`Ctrl+E` 导出视频、`Ctrl+T` 导出 TXT、
`Ctrl+Q` 退出、`空格` 播放/暂停。

---

## 二、目录结构与模块职责

```
asm-desktop/
├─ src/
│  ├─ xu_cn.inc          中文汇编宏（函数/结束函数/若零/若不等/取浮点…）——所有 .S 的第一行都 .include 它
│  ├─ xu_defs.h          全部 Win32 常量与界面尺寸/控件 ID/算法参数（.S 里用 .include 直接吃）
│  ├─ xu_strings.txt     界面文案表（UTF-8，key = 文案，支持 \n），由 gen_strings.py 生成 .S
│  ├─ xu_strings.S       【生成】UTF-16LE 文案表，符号 xu_s_<key>，Win32 直接当 LPCWSTR 用
│  ├─ xu_atlas_data.S    【生成】95 字符 × 4×8 字符图集（3391 字节 blob，取自 shared/atlas_blob.h）
│  ├─ xu_data.S          全部全局变量（.bss）：句柄、参数、缓冲、导出状态机…
│  ├─ xu_main.S          wWinMain：初始化图集/ffmpeg → 有 "--" 参数走 CLI，否则建界面跑消息循环
│  ├─ xu_util.S          宽字符串、路径、内存、状态栏、控制台输出等基础设施
│  ├─ xu_engine.S        渲染算法核心：图集、行数换算、三角滤波缩放、亮度→字符、字符画合成、文本化
│  ├─ xu_gdiplus.S       GDI+ flat API：读图（PNG/JPEG/BMP/GIF/WEBP）、存 PNG
│  ├─ xu_media.S         ffmpeg 子进程：CreateProcessW + 双管道、读/写满、探测媒体、编码器探测、注册表记忆
│  ├─ xu_export.S        字符视频导出的完整流程（拼命令、双进程流水线、四项校验、原子改名、防覆盖）
│  ├─ xu_cli.S           命令行六个子命令的实现（含自检）
│  ├─ xu_ui.S            Win32 界面：菜单、画布自绘、右侧面板、状态栏、拖放、播放线程、导出窗口
│  ├─ xu_app1.rc         资源脚本（App.ico，资源 ID 1）
│  └─ xu_app2.rc         资源脚本（App2.ico，资源 ID 1）
├─ build/
│  ├─ gen_strings.py     xu_strings.txt → xu_strings.S
│  ├─ gen_atlas.py       shared/atlas_blob.h → xu_atlas_data.S
│  ├─ clean_debug.py     删除源码里的 #ifdef XU_DBG_* 调试块（正式构建用）
│  ├─ check_align.py     静态检查：call 前 rsp 是否 16 字节对齐（汇编版最容易踩的坑）
│  ├─ check_frames.py    静态检查：[rsp+K] 是否越出 sub rsp 申请的栈帧
│  ├─ check_epilogue.py  静态检查：sub rsp/add rsp 是否配对
│  └─ ui_test.ps1        GUI 自动化实测脚本（消息驱动 + 代理点模态对话框，不依赖截图）
├─ assets/App.ico, App2.ico    构建时从仓库根复制
├─ ffmpeg/ffmpeg.exe, ffplay.exe, ffprobe.exe   随包 FFmpeg（硬链接自 shared/ffmpeg/bin）
├─ dist/                 两个静态 exe
├─ dist_app/             两个单文件 exe
└─ build.ps1             一键构建脚本（汇编 → 资源 → 链接 → 自检 → 打包）
```

### 模块之间的调用关系

```
xu_main.S (wWinMain)
   ├─ xu_atlas_init        ← xu_engine.S   把 3391 字节 blob 解成 95×32 的 0/1 蒙版
   ├─ xu_tools_init        ← xu_media.S    找 ffmpeg/ffprobe/ffplay（程序目录\ffmpeg → PATH → 注册表记忆）
   ├─ xu_cli_dispatch      ← xu_cli.S      形参以 "--" 开头时走命令行
   │     ├─ xu_cli_selftest  → 图集/渲染/TXT/PNG/探测/导出 六项
   │     ├─ xu_cli_render    → xu_gp_load → xu_engine_render_frame → xu_gp_save
   │     ├─ xu_cli_export_text → xu_engine_prepare_grid → xu_engine_text_grid
   │     ├─ xu_cli_probe     → xu_probe_media
   │     └─ xu_cli_export_video → xu_export_run
   └─ xu_ui_create + xu_ui_loop   ← xu_ui.S
         ├─ xu_ui_create_from_table  表驱动建控件（面板 19 项 / 导出窗 26 项）
         ├─ xu_ui_layout             WM_SIZE 时重排画布与面板
         ├─ xu_ui_paint_canvas       画布 WM_PAINT：黑底 + 等比最大填充 StretchDIBits
         ├─ xu_ui_cmd_open / xu_ui_open_media
         │     ├─ xu_ui_is_image      按扩展名分流
         │     ├─ xu_ui_render_image  → xu_gp_load → xu_engine_prepare_grid → xu_engine_render_grid
         │     └─ 视频：xu_probe_media → xu_ui_play_start → xu_play_thread
         │                                     ├─ xu_play_build_cmd（ffmpeg -vf scale=列:行,fps=N -f rawvideo）
         │                                     ├─ xu_spawn（CreateProcessW + 管道）
         │                                     ├─ xu_read_full 逐帧读 → xu_engine_render_grid
         │                                     └─ PostMessage(WM_XU_FRAME) → 界面重绘
         ├─ xu_ui_save_png   → xu_ui_dialog → xu_gp_save
         ├─ xu_ui_export_txt → xu_ui_dialog → 取网格 → xu_engine_text_grid → 写文件
         ├─ xu_ui_export_open → xu_dlg_proc（模态循环）→ xu_dlg_collect → xu_export_run（工作线程）
         └─ xu_ui_about / xu_ui_stop / xu_ui_pause / xu_ui_toggle_play …
```

渲染算法（`xu_engine.S`）与原版逐字对齐：

```
luma      = (0.2126*R + 0.7152*G + 0.0722*B) / 255
target    = min(luma / 255, 0.82)                  // 亮度映射
rows      = round(cols * srcH * 4 / (srcW * 8))    // 字符格 4×8，保持画面比例
wantFg    = min(1, luma + 0.26)                    // 前景色提亮
bgY       = clamp((luma - coverage*fgY) / (1 - coverage), 0, 1)   // 勾选背景填充时
字符 = 图集中与 target 最接近的那一个（95 级）
每个字符 4×8 像素，按 3391 字节蒙版逐像素插值出前景/背景色
```

---

## 三、依赖与工具链

| 依赖                                          | 用途                     | 获取方式                                                                                          |
|---------------------------------------------|------------------------|-----------------------------------------------------------------------------------------------|
| MinGW-w64（gcc 13.1 / GNU as 2.39 / windres） | 汇编、资源编译、静态链接           | 已随环境提供：`C:\Qt2025\Tools\mingw1310_64\bin`；或 `winget install BrechtSanders.WinLibs.POSIX.UCRT` |
| Python 3.x（仅标准库）                            | 生成文案表/图集、打包单文件         | 已随仓库提供：`..\shared\tools-venv\Scripts\python.exe`                                              |
| FFmpeg 9.0.2（ffmpeg/ffplay/ffprobe）         | 解码、播放声音、编码、探测          | 已随仓库提供：`..\shared\ffmpeg\bin`（构建时硬链接进 `asm-desktop\ffmpeg`）                                   |
| GDI+ / comctl32 / comdlg32 / shell32        | 系统组件（Windows 10/11 自带） | 无需安装                                                                                          |

静态链接：`-static` 把 MinGW 运行时（libgcc/libwinpthread/msvcrt 兼容层）全部编进 exe，
目标机不需要装任何 MinGW DLL。

---

## 四、构建

```powershell
cd asm-desktop
powershell -ExecutionPolicy Bypass -File .\build.ps1            # 全量：两个 exe + 两个单文件包
powershell -ExecutionPolicy Bypass -File .\build.ps1 -NoPack    # 只出两个 exe（约 30 秒）
```

构建脚本按顺序做的事见文件头注释。核心命令（也可手工执行，均已实测通过）：

```bat
:: 1. 生成数据表
python build\gen_strings.py                 :: src/xu_strings.txt → src/xu_strings.S
python build\gen_atlas.py                   :: shared/atlas_blob.h → src/xu_atlas_data.S

:: 2. 汇编（逐个）
gcc -c -O2 -I src src\xu_main.S        -o build\xu_main.o
gcc -c -O2 -I src src\xu_util.S        -o build\xu_util.o
gcc -c -O2 -I src src\xu_engine.S      -o build\xu_engine.o
gcc -c -O2 -I src src\xu_gdiplus.S     -o build\xu_gdiplus.o
gcc -c -O2 -I src src\xu_media.S       -o build\xu_media.o
gcc -c -O2 -I src src\xu_export.S      -o build\xu_export.o
gcc -c -O2 -I src src\xu_cli.S         -o build\xu_cli.o
gcc -c -O2 -I src src\xu_data.S        -o build\xu_data.o
gcc -c -O2 -I src src\xu_strings.S     -o build\xu_strings.o
gcc -c -O2 -I src src\xu_atlas_data.S  -o build\xu_atlas_data.o
gcc -c -O2 -I src src\xu_ui.S          -o build\xu_ui.o

:: 3. 图标资源（两份，只有图标不同）
windres src\xu_app1.rc -O coff -o build\app1.res.o
windres src\xu_app2.rc -O coff -o build\app2.res.o

:: 4. 静态链接（GUI 子系统）
gcc -static -mwindows -o dist\xu_ascii_asm.exe ^
    build\xu_main.o build\xu_util.o build\xu_engine.o build\xu_gdiplus.o ^
    build\xu_media.o build\xu_export.o build\xu_cli.o build\xu_data.o ^
    build\xu_strings.o build\xu_atlas_data.o build\xu_ui.o build\app1.res.o ^
    -lgdiplus -lcomctl32 -lshell32 -lole32 -luuid -lcomdlg32 -lgdi32 -luser32 -lkernel32

:: App2 版只换资源对象
gcc -static -mwindows -o dist\xu_ascii_asm_App2.exe ... build\app2.res.o ...（同上）

:: 5. 自检
dist\xu_ascii_asm.exe --selftest

:: 6. 单文件打包
python ..\shared\pack_sfx.py --folder <暂存目录> --entry xu_ascii_asm.exe ^
       --output dist_app\xu_ascii_asm_App.exe --icon assets\App.ico
```

产物大小（本机实测）：`dist\xu_ascii_asm.exe` **548.5 KB**、`dist\xu_ascii_asm_App2.exe` **549.0 KB**
（汇编体积小、零第三方依赖，是整个工程里最小的实现之一）。

---

## 五、命令行接口（自动化验证用）

```
程序 --selftest
程序 --render      <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
程序 --export-text <图片> <输出txt> [列数]
程序 --probe       <视频>
程序 --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
```

示例（实测输出见下文"验证记录"）：

```bat
dist\xu_ascii_asm.exe --probe "..\测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4"
dist\xu_ascii_asm.exe --render "..\测试视频图片\App.png" out.png 140
dist\xu_ascii_asm.exe --export-video probe_test.mp4 out.mp4 140 24 auto h264 1 1 mp4
dist\xu_ascii_asm.exe --selftest
```

退出码：`0` 成功；`2` 参数不对；`3` 打开/解码失败；`4` 渲染失败；`5` 导出失败。

---

## 六、长视频"没导完就说完成 / 同名覆盖"的修复

原版（以及早期移植）有两个真实事故：

1. **视频太长时管道被提前关闭**：只要源视频的**音频轨比视频轨长**，ffmpeg 会因为等音频而继续输出，
   而读取方按"视频帧数 × 每帧字节数"读完就收工，导致最后一段视频丢失，却依然打印"导出完成"。
2. **同名导出被直接覆盖**：输出路径固定为 `原名-ascii.mp4`，重复导出就覆盖旧文件，一旦失败连旧文件也没了。

本版的对策（`xu_export.S`）：

| 措施           | 实现                                                                                |
|--------------|-----------------------------------------------------------------------------------|
| 输出长度由视频决定    | 编码命令加 `-af apad` + `-shortest`，音频被补齐到视频长度，不会因为音频短而提前结束                            |
| 先写临时文件       | 输出写到 `.<主名>-ascii-<随机码>.<ext>`（隐藏风格的临时名），任何一步失败都不会碰到目标文件                          |
| 成功后原子改名      | 全部校验通过才 `xu_unique_path` 找一个不冲突的名字，再 `MoveFileW` 一次性改名；已存在则自动 `_1`/`_2`…，**绝不覆盖** |
| 校验 1：解码退出码   | 等待解码进程结束，退出码必须为 0                                                                 |
| 校验 2：帧数      | 实际写入帧数 ≥ 期望帧数（时长×fps）× **0.98**，不够判"导出中断"                                         |
| 校验 3：编码器正常收尾 | 关闭 stdin 后等编码器退出，退出码必须为 0（提前退出 = 管道写失败）                                           |
| 校验 4：产物大小    | 输出 ≥ 1024 字节，防止"零字节文件也算成功"                                                        |
| 校验 5：时长复核    | 用 `ffprobe` 复核产物时长，与源视频相差超过 **1.5%** 判失败                                          |
| 失败即清理        | 任一项不通过：删掉临时文件、`exp_running=0`、**绝不发"完成"消息**，状态栏给出具体原因                             |
| 64 位帧计数      | 帧数用 64 位寄存器累加，长视频不会溢出                                                             |
| 流式逐帧         | 读一帧→渲染一帧→写一帧，内存占用与视频长度无关                                                          |
| 取消立即生效       | 点"取消"：置标记 → 杀解码/编码进程 → 删临时文件 → 回报"已取消导出"                                          |

自检里的"导出"一项就是先导一次、再用同名导一次，确认第二个文件变成 `_1` 而不是覆盖。

---

## 七、目标机器零依赖验证

1. 把 `dist\xu_ascii_asm.exe` 单独复制到**任意一台 Windows 10/11 x64**（不需要 .NET、不需要 MinGW、
   不需要装 FFmpeg），双击即可打开界面。
2. 把 `ffmpeg\` 整个目录放在 exe 旁边（默认布局），或把 ffmpeg 装进 PATH，或在
   "导出视频 → 定位…"里手动指定 `ffmpeg.exe`；状态栏/导出面板会显示 `ffmpeg 状态：已就绪`。
3. 用 `dumpbin /dependents` 或 `objdump -p` 检查导入表，只会看到系统 DLL：
   `KERNEL32 / USER32 / GDI32 / GDIPLUS / COMCTL32 / SHELL32 / COMDLG32 / OLE32 / UUID`——
   没有任何 `libgcc*`、`libwinpthread*`、`msvcrt` 之外的第三方 DLL。
4. 单文件版 `dist_app\xu_ascii_asm_App.exe` 更彻底：**一个 exe 里就含 exe + ffmpeg 三件套**，
   双击后自动解压到同级的 `xu_ascii_asm_App_runtime\` 目录再启动（解压一次，之后复用）。

验证命令：

```powershell
# 1) 依赖检查
objdump -p dist\xu_ascii_asm.exe | Select-String 'DLL Name'
# 2) 自检（不需要任何素材）
dist\xu_ascii_asm.exe --selftest; $LASTEXITCODE
# 3) 探测、渲染、导出
dist\xu_ascii_asm.exe --probe <某个mp4>
dist\xu_ascii_asm.exe --render <某个png> out.png 140
```

---

## 八、验证记录（本机实测）

```
> dist\xu_ascii_asm.exe --probe "..\测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4"
视频1920x1080
时长30.10
音频 1                                    （退出码 0）

> dist\xu_ascii_asm.exe --render "..\测试视频图片\App.png" build\v_render.png 140
渲染560x560
输出 build\v_render.png                   （ffprobe 复核 PNG = 560x560，退出码 0）

> dist\xu_ascii_asm.exe --export-text "..\测试视频图片\App.png" build\v_text.txt 120
TXT120x60
输出 build\v_text.txt                     （实测 60 行 × 每行最长 120 字符，退出码 0）

> dist\xu_ascii_asm.exe --export-video probe_test.mp4 build\v_video.mp4 160 24 auto h264 1 1 mp4
输出 build\v_video.mp4
帧 96
结果 h264_nvenc                            （ffprobe 复核 640x360 / 96 帧 / 4.000000 秒，退出码 0）
再次同名导出 → 输出 build\v_video_1.mp4    （旧文件保持 1069344 字节不变，退出码 0）

> dist\xu_ascii_asm.exe --selftest
== 徐某 ASCII 汇编版自检开始 ==
图集 通过
渲染 通过
TXT 通过
PNG 通过
探测 通过
导出 通过
== 自检通过 ==                            （退出码 0）
```

GUI 自动化实测（`build\ui_test.ps1`，用 Win32 消息驱动，不依赖截图）覆盖：
菜单 4 项 12 个条目、21 个子控件的文字与矩形、拖放打开图片、列数滑块 300→140 触发重渲染
（状态栏 `140×70 · 输出 560×560`）、帧率滑块、背景填充复选框、保存 PNG（316 KB）、
导出 TXT（70 行 × 140 列）、拖放视频播放（`140×39 · 输出 560×312`）、空格暂停、停止、
导出视频全流程（检测编码器 → 渲染 100+ 帧 → 进度条 0→100% → "导出完成" → 结果弹窗）、
关于框、关闭主窗口（退出码 0）。完整报告见 `build\ui_test_out.txt`。

---

## 九、FAQ

**Q1：双击后提示"未找到 ffmpeg"？**
A：把 `ffmpeg.exe`/`ffprobe.exe`/`ffplay.exe` 放进 exe 同级的 `ffmpeg\` 目录；或装进 PATH；
或在"导出视频 → 定位…"里选一次（路径会记进注册表 `HKCU\Software\XuMou\AsciiRenderer`，下次自动用）。

**Q2：导出很慢 / 提示"使用 h264_nvenc 导出"却失败？**
A：程序会先探测硬件编码器（NVENC→QSV→AMF→libx264 回退）。显卡不支持时自动回退 CPU，
只是速度慢一些；也可以在导出面板"显卡加速"里手动选 `CPU`。

**Q3：为什么字符画是 4×8 像素一格？**
A：与原版一致：终端里 ASCII 字符的宽高比大约 1:2，4×8 能让画面不变形。

**Q4：列数调到 800 时卡顿？**
A：800 列 × 约 320 行 = 25 万字符/帧，纯汇编单线程渲染，属于正常现象；导出大列数建议先用较低列数预览。

**Q5：导出的 mp4 比源视频短一点点？**
A：允许 1.5% 的时长误差（音视频封装的时间基不同）。超过 1.5% 程序会直接判定失败而不会报"完成"。

**Q6：能不能只用命令行？**
A：可以，见第五节；`--selftest` 不需要任何素材，适合装完先跑一遍。

**Q7：改了 `xu_strings.txt` 后界面没变？**
A：文案被编译进 `xu_strings.S`，改完必须重新跑 `build.ps1`（或 `gen_strings.py` + 重新汇编）。

---

## 十、已知限制

1. 只支持 Windows 10/11 x64（汇编里直接用 Win64 ABI 与 Win32 API，没有跨平台抽象层）。
2. 播放与导出都依赖外部 `ffmpeg`，程序自己不做解码/编码（与原版一致）。
3. 导出的音轨是**直接复制**源音频（`-c:a aac` 重编码仅在不支持复制时），因此源音频异常时可能失败。
4. 图片只取静态首帧，GIF/APNG 不播放动画（与原版一致）。
5. 状态栏右侧在**尚未打开任何媒体**时行数显示 0（`300×0`），打开媒体后即正确；
   这是刻意保留的真实状态显示（导出面板则用 16:9 兜底估算）。
6. 界面用 GDI 自绘画布（`StretchDIBits`），不做硬件加速；画布很大时缩放由 CPU 完成。

---

## 十一、许可与致谢

- 代码：徐某，本工程内自由使用。
- FFmpeg：LGPL/GPL（见 `ffmpeg/` 内官方二进制自带的许可说明）。
- 字符图集：95 个可打印 ASCII 字符的 4×8 点阵，取自 `shared/atlas_blob.h`（与原版一致的 3391 字节）。
