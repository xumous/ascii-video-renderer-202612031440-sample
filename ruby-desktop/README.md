# 徐某 ASCII 视频渲染器 —— Ruby + Tk 桌面版

把视频或图片实时转换成**彩色字符画**的桌面工具：逐帧解码 → 按字符格（4×8 像素）采样 →
用内置 ASCII 图集拼出像素级字符画，并且可以把整段视频导出成字符画视频（H.264 / HEVC，
MP4 / MKV）、把画面导出成 PNG / TXT。

界面与功能对齐原始 Qt 版（task6_3），并针对原版“长视频导出被截断却提示已完成”的缺陷
做了强制修复。项目署名：**徐某**。

---

## 1. 功能一览

| 分类    | 能力                                                                              |
|-------|---------------------------------------------------------------------------------|
| 打开    | 打开视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v…）、打开图片（bmp/png/jpg/gif/webp）              |
| 拖入    | 把文件拖到**程序窗口**上即可打开（Win32 `WM_DROPFILES`，Fiddle 调用，无额外依赖）；也支持拖到 exe 图标上          |
| 播放    | 播放 / 暂停 / 停止 / 循环播放；ffmpeg 解码视频帧，ffplay 播放原声                                    |
| 参数    | 列数 10~800（默认 300）、帧率 1~60（默认 24）、音量 0~100（默认 50）、背景颜色填充开关                       |
| 显示    | Tk Canvas 黑底、等比最大填充、窗口缩放自适应、空状态提示                                               |
| 导出    | 保存当前字符画 PNG、导出 TXT 字符画、导出整段字符视频（编码/封装/帧率/列数/质量/GPU/音频/填充）                       |
| 快捷键   | `Ctrl+O` 打开、`Ctrl+S` 保存 PNG、`Ctrl+E` 导出视频、`Ctrl+T` 导出 TXT、`空格` 播放暂停、`Ctrl+Q` 退出 |
| 长视频修复 | 音频 `-af apad` + `-shortest`、帧数 98% 校验、ffprobe 时长 1.5% 校验、临时文件原子改名、同名自动 `_1`     |
| 命令行   | `--selftest`、`--render`、`--export-text`、`--probe`、`--export-video`              |

状态栏右侧始终显示：`列×行 · 字符 4×8 px · 输出 W×H · 播放位置 · 徐某`。

---

## 2. 目录结构

```
ruby-desktop/
  src/                 全部 Ruby 源码（每行可执行代码均有中文注释）
    xu_ascii.rb          渲染引擎：图集解码、亮度/颜色/蒙版插值、TXT、纯 Ruby PNG 编码
    xu_ffmpeg.rb         ffmpeg/ffprobe/ffplay 定位、媒体探测、导出（长视频修复）、播放引擎
    xu_app.rb            Tk 图形界面：菜单、画布、控制面板、导出对话框、状态栏
    xu_dnd.rb            Windows 文件拖放（Fiddle + SetWindowSubclass，失败自动降级）
    main.rb              入口：命令行子命令 + 图形界面分发
  native/
    launcher.c          原生启动器（gcc 编译）：定位运行时、启动 ruby、控制台处理、退出码透传
  assets/               App.ico / App2.ico / atlas_base64.txt（95 字符 4×8 图集）
  ffmpeg/               ffmpeg.exe / ffplay.exe / ffprobe.exe（从 shared/ffmpeg/bin 硬链接而来）
  runtime/ruby/         Ruby 3.3.6 便携运行时 + tk gem + Tcl/Tk 8.6（项目内，可删）
  build.ps1            一键构建（编译启动器 + 打单文件 exe），UTF-8 BOM
  build/                编译中间产物（launcher.exe）
  dist_app/             单文件 exe 产物（App.ico / App2.ico 两套）
  README.md             本文档
```

### 模块调用关系

```
                    ┌────────────────────────────┐
   命令行参数 ─────► │ main.rb                    │
   图形界面   ─────► │  ├─ 参数分发 / --selftest   │
                    │  └─ setup_tk_env + XuApp.run│
                    └───────┬────────────┬───────┘
                            │            │
                 ┌──────────▼───┐   ┌────▼───────────────┐
                 │ xu_app.rb    │   │ xu_ffmpeg.rb       │
                 │ (Tk 界面)    │──►│ probe / export     │
                 │  ├ Canvas    │   │ PlaybackEngine     │
                 │  ├ 控制面板  │   │ (ffmpeg/ffplay)    │
                 │  └ 导出对话框│   └────┬───────────────┘
                 └───┬──────┬───┘        │ render_grid
                     │      │            │
             ┌───────▼──┐ ┌─▼────────────▼────┐
             │ xu_dnd.rb│ │ xu_ascii.rb       │
             │ (拖放)   │ │ 图集/渲染/PNG/TXT │
             └──────────┘ └───────────────────┘
                     ▲
                     │ 启动 ruby.exe src/main.rb
             ┌───────┴──────────┐         ┌──────────────────────────┐
             │ native/launcher.c│ ◄────── │ 单文件 exe（pack_sfx.py）│
             └──────────────────┘         └──────────────────────────┘
```

数据流：`ffmpeg -f rawvideo` 输出 **列×行** 的 RGB 网格 → `xu_ascii.render_grid`
按 4×8 字符格插值成 **cols×4 × rows×8** 的位图 → 预览写 PPM 交给 TkPhotoImage，
导出则把位图直接写进编码器的 stdin。预览与导出使用同一套渲染代码，**逐像素一致**。

---

## 3. 依赖获取（本机实际执行过的命令）

### 3.1 Ruby 运行时（项目内安装，不影响系统）

```powershell
# 1) 下载 RubyInstaller 便携版（15 MB）
curl.exe --ssl-no-revoke -L -o runtime\rubyinstaller-3.3.6-2-x64.7z `
  https://github.com/oneclick/rubyinstaller2/releases/download/RubyInstaller-3.3.6-2/rubyinstaller-3.3.6-2-x64.7z

# 2) 解压到 runtime/ruby（7-Zip 已安装在 C:\Program Files\7-Zip）
& 'C:\Program Files\7-Zip\7z.exe' x -y -o runtime\ruby runtime\rubyinstaller-3.3.6-2-x64.7z
# 归档里多一层目录，把内容上移一级，最终 ruby.exe 位于 runtime\ruby\bin\ruby.exe
```

> RubyInstaller **不带 Tcl/Tk**，`require 'tk'` 会失败。本项目用系统已有的 MSYS2（UCRT 工具链）
> 编译官方 `tk` gem，并把 Tcl/Tk 运行库一起放进运行时目录：

```powershell
# 3) 编译并安装 tk gem（需要 Tcl/Tk 头文件与 import 库，来自 MSYS2 的 ucrt64）
$env:PATH = "$PWD\runtime\ruby\bin;C:\msys64\ucrt64\bin;C:\msys64\usr\bin;$env:PATH"
gem install tk --no-document --platform=ruby -- `
    --with-cppflags="-IC:/msys64/ucrt64/include" `
    --with-cflags="-std=gnu17 -Wno-error=incompatible-pointer-types" `
    --with-ldflags="-LC:/msys64/ucrt64/lib"

# 4) 把 Tcl/Tk 运行库与脚本库复制进运行时
Copy-Item C:\msys64\ucrt64\bin\tcl86.dll,C:\msys64\ucrt64\bin\tk86.dll,`
          C:\msys64\ucrt64\bin\zlib1.dll runtime\ruby\bin\ -Force
New-Item -ItemType Directory -Force runtime\ruby\lib\tcltk | Out-Null
Copy-Item C:\msys64\ucrt64\lib\tcl8.6 runtime\ruby\lib\tcltk\tcl8.6 -Recurse -Force
Copy-Item C:\msys64\ucrt64\lib\tk8.6 runtime\ruby\lib\tcltk\tk8.6 -Recurse -Force

# 5) 可选瘦身（文档/示例不影响运行，删掉可省 60 MB）
Remove-Item runtime\ruby\share\ri,runtime\ruby\share\doc,runtime\ruby\include -Recurse -Force
```

`main.rb` 会在 `require 'tk'` 之前自动设置 `TCL_LIBRARY` / `TK_LIBRARY`，并把
`runtime/ruby/bin` 前置到 `PATH`（`tcl86t.dll` / `tk86t.dll` 在那里），所以**不需要**改系统环境变量。

### 3.2 ffmpeg

```powershell
# 三个 exe 用硬链接放进项目（不额外占用磁盘；跨盘时脚本自动退化为复制）
New-Item -ItemType Directory -Force ruby-desktop\ffmpeg | Out-Null
foreach ($n in 'ffmpeg.exe','ffplay.exe','ffprobe.exe') {
  New-Item -ItemType HardLink -Path "ruby-desktop\ffmpeg\$n" -Target "shared\ffmpeg\bin\$n" -Force
}
```

### 3.3 编译工具（仅构建时需要）

* MinGW-w64 gcc：`C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe`（编译 `native/launcher.c`）
* Python 3：`shared/pack_sfx.py` 打单文件包（内部用同一套 gcc 编译自解压外壳）

---

## 4. 运行

```powershell
# 图形界面（可带一个视频/图片路径）
runtime\ruby\bin\ruby.exe src\main.rb
runtime\ruby\bin\ruby.exe src\main.rb "D:\video.mp4"

# 命令行（与 SPEC §7 一致）
runtime\ruby\bin\ruby.exe src\main.rb --selftest
runtime\ruby\bin\ruby.exe src\main.rb --probe "D:\video.mp4"
runtime\ruby\bin\ruby.exe src\main.rb --render  input.png out.png [列数] [格宽] [格高] [填充0/1]
runtime\ruby\bin\ruby.exe src\main.rb --export-text input.png out.txt [列数]
runtime\ruby\bin\ruby.exe src\main.rb --export-video in.mp4 out.mp4 [列数] [fps] `
    [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
```

`--selftest` 会验证：图集加载（95 字符 × 4×8）、渲染尺寸公式、TXT 非空、PNG 可被 ffprobe 识别、
错误路径（坏图片/坏输入）、**4 秒画面 + 1 秒音频导出后仍是 4 秒**、**同名导出自动改名 `_1` 且不覆盖**。

---

## 5. 构建单文件 exe（Release）

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1
# 产物：
#   dist_app\XyxAsciiRuby_App.exe     （图标 App.ico）
#   dist_app\XyxAsciiRuby_App2.exe    （图标 App2.ico）
```

构建脚本做的事：校验运行时 → 硬链接 ffmpeg → 复制图标/图集 → `gcc` 编译 `native/launcher.c`
→ 组装 `build/pack`（launcher + src + assets + ffmpeg + runtime/ruby）→ 调用
`shared/pack_sfx.py` 生成两个带图标的 SFX exe → 清理中间目录（`-KeepStaging` 可保留）。

* `-SkipPack`：只编译启动器（快速验证 C 代码）。
* 实测产物大小：**约 700 MB / 个**（其中 ffmpeg 三件套约 650 MB，Ruby 运行时约 62 MB）。

---

## 6. 目标机器零依赖运行验证

1. 把 `dist_app\XyxAsciiRuby_App.exe` 复制到一台**没有装 Ruby、没有装 ffmpeg** 的机器
   （只需 Windows 10/11 x64，UCRT 已内置）。
2. 双击运行：首次会在**同目录**解压出 `XyxAsciiRuby_App_runtime\`（不写系统目录、不写注册表）。
3. 打开视频即可播放；导出、截图、TXT 全部可用。
4. 命令行验证同样可用：
   ```cmd
   XyxAsciiRuby_App.exe --selftest
   ```
   自检输出会显示在一个控制台窗口里，退出码 0 表示通过。
5. 卸载 = 删除 exe 与 `<exe名>_runtime` 目录。

本机实测（本项目目录内）：

```
ruby 3.3.6 (2024-11-05 revision 75015d4c1f) [x64-mingw-ucrt]
Tk 8.6 可用（require 'tk' → TK_OK tcl=8.6 tk=8.6）
dist_app\XyxAsciiRuby_App.exe  700.4 MB
dist_app\XyxAsciiRuby_App2.exe 700.4 MB
```

---

## 7. 实现要点

### 7.1 渲染算法（与 SPEC 逐字一致）

* 图集：95 个可打印 ASCII、4×8 字符格、按墨量升序；`shared/atlas_base64.txt` 内嵌同一份数据。
* `luma = (0.2126R + 0.7152G + 0.0722B) / 255`
* `rows = round(cols * srcH * 4 / (srcW * 8))`（至少 1 行，保证比例不变）
* 每格：`wantFg = min(1, luma+0.26)`、`fg = scaleColor(src, wantFg)`；
  填充时 `bgY = clamp((luma - cov*wantFg)/(1-cov), 0, 1)`、`bg = scaleColor(src, bgY)`，否则黑；
  `out = bg + (fg-bg)*mask/255`。
* 输出位图 `cols*4 × rows*8`，不透明 RGB。

Ruby 没有向量化运算，因此用三张预计算表把每格开销压到最低：
亮度定点表（两次整数加法代替浮点乘）、256 项亮度查找表、511×256 的 `MUL` 混合表
（一次下标代替一次乘除）。实测 **300 列 × 84 行 一帧约 105 ms**（约 9 fps），
80~150 列时可稳定 24 fps 以上；渲染跟不上时自动丢帧，不会拖慢解码。
跨语言一致性：用同一份网格与 Python（numpy）版对比，**最大像素差 1**（四舍五入误差），
没有一处差异超过 1 级灰度。

### 7.2 长视频导出修复（原版 bug）

原版用 `-shortest` 且音频比视频短，ffmpeg 在音频结束处截断视频并正常退出，程序误报“完成”；
同名导出还会直接覆盖上一次的残缺文件。本版强制修复：

1. 音频 `-af apad`（无限补静音）+ `-shortest` → **由视频长度决定收尾**；
2. 逐帧计数（Ruby 整数无溢出），解码结束后校验 `实际帧数 ≥ 期望帧数(时长×fps) × 0.98`；
3. 解码器/编码器退出码必须为 0；任一异常 → 删临时文件并报“导出中断/不完整”，**绝不报完成**；
4. 导出完成再用 ffprobe 读产物时长，与“帧数/帧率”比对，容差 1.5% + 0.5 秒；
5. 全程写同目录临时文件 `.名字-ascii-随机码.ext`，成功后才 `File.rename` 原子改名；
6. 目标同名时自动追加 `_1`、`_2`…（`unique_path`），**不覆盖任何已有文件**；
7. 取消导出：置取消标志 → 杀两个子进程 → 删临时文件 → 提示“已取消”；
8. 流式逐帧处理，不缓存整段视频，长视频内存占用恒定。

### 7.3 编码器自动回退

`auto` 模式按 `h264_nvenc` → `h264_qsv` → `h264_amf` → `libx264` 依次尝试，
每个编码器先用 1 帧黑画面实测（比查 `-encoders` 列表可靠），失败自动换下一个并在界面上说明；
HEVC 同理（`hevc_*` → `libx265`）。质量三档：CPU 用 CRF（H.264 18/23/28，H.265 20/26/30），
硬件编码器用码率（10M/6M/3M）。

### 7.4 Windows 上的几个坑（已处理）

| 问题                                                    | 处理方式                                      |
|-------------------------------------------------------|-------------------------------------------|
| 管道默认文本模式把 `\r\n` 折成 `\n`，rawvideo 会少字节（实测少 3 字节，画面错位） | 所有 `IO.pipe` 两端都 `binmode`                |
| Ruby 进程作为控制台程序启动时 ffmpeg 子进程会各弹一个黑框                   | 启动器给 ruby 创建**隐藏**控制台，子进程继承               |
| Tk 后台回调异常只弹英文 “Application Error”                     | 接管 `bgerror`：中文提示 + 状态栏 + stderr 日志       |
| Tk photo 逐像素 `put` 太慢（1.5 s/帧）                        | 写 P6 PPM 再 `photo.read`（约 5 ms/帧），带 3 次重试 |
| RubyInstaller 不含 Tcl/Tk                               | 用 MSYS2 UCRT 工具链编译 `tk` gem，运行库随包分发       |

---

## 8. 常见问题（FAQ）

**Q1：提示“未找到 ffmpeg”？**
优先把 `ffmpeg.exe` 放到 `ffmpeg\` 子目录（随包就是如此）；也可以设环境变量 `XU_FFMPEG`
指向 ffmpeg 所在目录，或在导出对话框点“定位 ffmpeg”选中 `ffmpeg.exe`（程序会实测
`ffmpeg -version` 通过后才记住）。

**Q2：`require 'tk'` 报 “no such file to load -- tk”？**
说明运行时里缺 tk gem 或 Tcl/Tk 库。按 §3.1 的第 3、4 步补齐；确认
`runtime\ruby\lib\tcltk\tcl8.6\init.tcl` 与 `runtime\ruby\bin\tcl86.dll`、`tk86.dll` 存在。

**Q3：导出视频很长，中途失败并提示“导出中断”？**
这正是本版要防的情况：说明解码得到的帧数明显少于“时长×帧率”，文件被删掉了、不会冒充成品。
常见原因：源文件本身损坏、磁盘空间不足、导出过程中源文件被移动。

**Q4：导出成功但文件名多了 `_1`？**
目标同名文件已存在，程序自动改名以免覆盖（原版会直接覆盖，导致旧文件丢失）。

**Q5：播放不流畅 / 帧率不到 24？**
字符画渲染是纯 Ruby 计算，列数越大越慢（300 列约 9 fps）。想流畅可以调小列数（如 120~160）
或降低帧率；导出的视频不受预览速度影响，帧数由“时长×fps”决定。

**Q6：单文件 exe 第一次启动慢？**
需要把约 700 MB 内容解压到 `<exe名>_runtime`，第二次启动会复用（有完成标记，秒开）。
可以把 exe 放在磁盘剩余空间 ≥ 1 GB 的目录。

**Q7：能改成别的列数范围/字符格大小吗？**
列数范围与字符格 4×8 是 SPEC 统一契约（跨语言逐像素一致），请勿修改
`xu_ascii.rb` 顶部的 `CELL_W/CELL_H/MIN_COLUMNS/MAX_COLUMNS`。

**Q8：TXT 里为什么全是 ASCII 字符？**
这是设计如此：每个字符格对应一个可打印 ASCII 字符（95 个字符按“墨量”排序），
所以 TXT 在任何编辑器里都能保持原始宽高比例。

---

## 9. 已知限制

* 预览渲染为纯 Ruby 实现（无 C 扩展），300 列时约 9 fps；导出速度同理，长视频导出较慢，
  但正确性（帧数/时长校验）不受影响。
* 保存图片只支持 PNG（Tk 8.6 不能写 JPEG）；原版支持 JPEG 的差异见此处说明。
* 拖放仅 Windows 有效（Linux/macOS 走命令行参数打开）。
* 单文件 exe 体积约 700 MB，主要是随包分发的 ffmpeg 三件套。

---

作者：**徐某** · 版本 1.0.0 · 算法与 SPEC.md 第 2 节逐字一致
