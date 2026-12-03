# 徐某 ASCII 视频渲染器 · Go 桌面版（go-desktop）

> 作者：徐某。纯 Go + Win32 syscall（不依赖 cgo、不引用任何第三方 GUI 库）实现的 Windows
> 原生桌面程序，功能与 Qt 原版 task6_3 完全对齐：打开/拖入视频或图片、实时把每一帧转成彩色
> 字符画、播放原声、保存 PNG、导出 TXT、导出整段字符视频（H.264/HEVC、MP4/MKV、GPU 加速
> 自动回退 CPU），并**彻底修复原版“长视频导出中途截断却提示完成、同名文件被覆盖”的缺陷**。

---

## 一、功能一览

| 分类   | 能力                                                                                           |
|------|----------------------------------------------------------------------------------------------|
| 打开   | 菜单/按钮/拖拽/命令行参数打开视频（mp4 mkv avi mov wmv flv webm m4v mpg ts…）或图片（png jpg jpeg bmp gif webp …） |
| 播放   | 播放 / 暂停（记住位置续播）/ 停止 / 循环播放；帧率 1~60（默认 24）；音量 0~100（默认 50）                                    |
| 显示   | 字符列数 10~800（默认 300），字符格固定 4×8 px，行数按源画面比例换算；背景颜色填充开关                                         |
| 保存   | 当前字符画保存 PNG（Go 标准库 `image/png`）、当前画面导出 TXT 字符画                                               |
| 导出视频 | H.264/HEVC、MP4/MKV、帧率、列数、质量三档、NVENC/QSV/AMF→CPU 自动回退、保留音频、背景填充、进度条、取消                        |
| 界面   | 系统默认样式；顶部菜单、左侧自绘画布、右侧控制面板（原生按钮/滑块/复选框）、底部状态栏；标题与状态栏署名“徐某”                                    |
| 快捷键  | Ctrl+O / Ctrl+S / Ctrl+E / Ctrl+T / Ctrl+Q、空格（播放/暂停）                                         |
| 命令行  | `--selftest` `--render` `--export-text` `--probe` `--export-video` `--ui-snapshot`           |

---

## 二、目录结构

```
go-desktop/
  src/                 全部源码（每行都有中文注释）
    main.go            程序入口：命令行分发 / 进 GUI
    cli.go             命令行实现：selftest、render、export-text、probe、export-video、ui-snapshot
    gui.go             主窗口：菜单、原生控件、画布自绘、拖放、快捷键、状态栏
    dialog.go          对话框：打开/保存文件、导出视频对话框（参数+进度+取消）、窗口截图
    win32.go           Win32 绑定：user32/gdi32/comctl32/comdlg32/shell32 的 syscall 封装与结构体
    ascii.go           渲染引擎：图集解码、平滑缩放、亮度查表、彩色字符格合成、TXT
    atlas.go           3391 字节图集（与其它 22 个版本完全相同的同一份数据）
    imageio.go         图片读写：PNG/JPEG/GIF 标准库 + 自制 BMP 解码 + ffmpeg 兜底，PNG 保存
    ffmpeg.go          ffmpeg 定位/探测/编码器实测/长视频安全导出/播放引擎
    rsrc.syso          windres 生成的图标与版本信息资源（build.ps1 自动生成）
  ffmpeg/              随包分发的 ffmpeg.exe / ffprobe.exe / ffplay.exe（硬链接，构建时生成）
  assets/              App.ico / App2.ico
  runtime/go/          项目内置的 Go 工具链（go1.23.4 windows/amd64）
  runtime/gocache/     Go 构建缓存（放项目内，不污染用户目录）
  dist/                构建产物：XyxAsciiGo.exe（单文件，3.37 MB）
  dist_app/            SFX 单文件发行包：XyxAsciiGo_App.exe / XyxAsciiGo_App2.exe（两个图标）
  output/              导出示例视频（验证用，可删）
  build.ps1            一键构建脚本
  README.md            本文档
```

---

## 三、模块逻辑与调用关系

```
                    ┌──────────────┐
   命令行参数 ─────▶ │   main.go    │ ──无参数──▶ gui.go (xuRunGui)
                    └──────┬───────┘
                           │ --selftest / --render / --export-text / --probe /
                           │ --export-video / --ui-snapshot
                           ▼
                    ┌──────────────┐
                    │   cli.go     │
                    └──────┬───────┘
          ┌────────────────┼─────────────────┬───────────────────┐
          ▼                ▼                 ▼                   ▼
   ascii.go(渲染)   imageio.go(读图/存PNG)  ffmpeg.go(导出/播放)  dialog.go(截图)
          │                │                 │
          │                │        ┌────────┴─────────┐
          ▼                ▼        ▼                  ▼
   atlas.go(3391B)   image/png  xuExportVideo      xuPlayer
                                   │                  │
                                   ▼                  ▼
                            ffmpeg 解码进程      ffmpeg 解码 + ffplay 放音
                                   │                  │
                                   └──▶ ascii.go 渲染 ◀── gui.go 画布

   界面层：gui.go ──▶ win32.go（user32/gdi32/comctl32 全部经 syscall 调用，无 cgo）
           dialog.go ──▶ win32.go + ffmpeg.go
```

关键数据流：

1. **预览**：`xuLoadImageRGB`/`xuPlayer` 拿到 RGB 或“列×行”网格 → `xuRender`/`xuRenderGrid`
   （ascii.go）→ RGB 位图 → `xuRGBToBGRA` → `StretchDIBits` 直接画到画布。
2. **导出视频**：ffmpeg 解码进程（`scale=列:行,fps=N` + rawvideo rgb24）→ Go 逐帧
   `xuRenderGrid` → 编码进程 stdin → 临时文件 → 帧数/时长双校验 → 原子改名。
3. **播放音视频**：ffmpeg 解码画面（`-re` 实时速率）+ ffplay 播放原声，两者用同一 `-ss` 起点。

---

## 四、渲染算法（与 SPEC / 其它版本逐像素对齐）

* 图集：`src/atlas.go` 内嵌 3391 字节 = 95×32 蒙版 + 95 字符顺序 + 256 亮度查找表；
  与 `shared/atlas_base64.txt`、`shared/atlas_blob.h` 完全同一份数据。
* 行数：`rows = round(cols * srcH * 4 / (srcW * 8))`，至少 1 行。
* 字符选择：`luma = (0.2126R + 0.7152G + 0.0722B)/255`，`idx = lookup[round(0.2126R+0.7152G+0.0722B)]`
  （取整用 np.rint 同款“四舍六入五取偶”，避免与 Python 版在 0.5 边界差 1 级亮度）。
* 每格颜色：`wantFg = min(1, luma+0.26)`，`fg = scaleColor(src, wantFg)`（保持色相，
  峰值 >255 时等比压回）；背景填充时 `bgY = clamp((luma - cov*wantFg)/(1-cov), 0, 1)`，
  `bg = scaleColor(src, bgY)`，否则纯黑。
* 合成：`out = bg + (fg-bg) * mask/255`，输出 `cols*4 × rows*8` 不透明 RGB。
* 缩放：分离式三角滤波（filterScale 随缩小倍数放大），与 PIL `Image.BILINEAR` 的核一致。

---

## 五、长视频不截断：五道防线（原版 bug 的修复）

| # | 措施                                                           | 代码位置                            |
|---|--------------------------------------------------------------|---------------------------------|
| 1 | 音频 `-af apad`（无限补静音）+ `-shortest`，输出长度由**视频**决定              | `ffmpeg.go: xuBuildEncoderArgs` |
| 2 | 逐帧计数（`int64`），解码结束后要求 `实际帧数 ≥ 期望帧数×0.98`，否则报“导出中断”并删除临时文件    | `ffmpeg.go: xuExportVideo`      |
| 3 | 全程写同目录临时文件 `.名字-ascii-随机码.ext`，成功后才 `os.Rename` 原子改名         | 同上                              |
| 4 | 目标同名时自动追加 `_1`、`_2`…（`xuUniquePath`），**绝不覆盖**旧文件             | `ffmpeg.go: xuUniquePath`       |
| 5 | 完成后用 ffprobe 复测产物时长，与 `帧数/帧率` 比对，容差 1.5% + 0.5 秒，不一致同样判失败并删除 | 同上                              |

补充：编码器退出码、解码器退出码、产物大小（<1KB）都会检查；写管道失败（编码器提前退出）
会被捕获；取消导出会杀掉两个子进程并删除临时文件；渲染逐帧流式处理，长视频不占内存。

---

## 六、依赖获取与构建（本次实际验证过的命令）

### 6.1 获取 Go（只能下载到项目内）

官方下载页 `https://go.dev/dl/` 在本机不可达（超时），因此使用官方中国镜像
**`https://golang.google.cn/dl/`**（内容与 go.dev 完全一致），版本 `go1.23.4 windows/amd64`：

```powershell
# 下载（约 82 MB）
Start-BitsTransfer -Source "https://golang.google.cn/dl/go1.23.4.windows-amd64.zip" `
                   -Destination "go-desktop\runtime\go1.23.4.windows-amd64.zip"
# 解压到项目内 go-desktop\runtime\go\
Expand-Archive go-desktop\runtime\go1.23.4.windows-amd64.zip -DestinationPath go-desktop\runtime\_tmp -Force
Move-Item go-desktop\runtime\_tmp\go go-desktop\runtime\go
& go-desktop\runtime\go\bin\go.exe version      # go version go1.23.4 windows/amd64
```

> 备用镜像（同样可用）：`https://mirrors.aliyun.com/golang/go1.23.4.windows-amd64.zip`。
> `mirrors.ustc.edu.cn` 返回 403，已放弃。

### 6.2 一键构建

```powershell
cd go-desktop
powershell -ExecutionPolicy Bypass -File .\build.ps1 -RunSelftest
```

脚本依次完成：硬链接 ffmpeg 三件套 → `windres` 生成 `src/rsrc.syso`（图标+版本信息）→
`go build` 单 exe → `shared/pack_sfx.py` 打两个带图标的单文件 → 可选 `--selftest`。

### 6.3 手工构建（同样验证过）

```powershell
$env:GOCACHE="<绝对路径>\go-desktop\runtime\gocache"
$env:GOPATH="<绝对路径>\go-desktop\runtime\gopath"
$env:GO111MODULE="on"; $env:GOPROXY="off"        # 零第三方依赖，全程离线
cd go-desktop
.\runtime\go\bin\go.exe build -trimpath -o dist\XyxAsciiGo.exe `
    -ldflags "-s -w -H=windowsgui" ./src
```

产物：`go-desktop/dist/XyxAsciiGo.exe`，**3.37 MB**，静态链接、无需任何 DLL、双击无黑框。

---

## 七、命令行契约

```
程序 --selftest
程序 --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
程序 --export-text <图片> <输出txt> [列数]
程序 --probe <视频>
程序 --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
程序 --ui-snapshot <图片> <输出png> [列数]
```

`--selftest` 检查项（退出码 0 表示全部通过）：

1. 图集加载（3391 字节 / 95 字符）；
2. 渐变测试图渲染尺寸符合 `rows` 公式、像素非全黑；
3. TXT 字符画行数正确、非空；
4. 错误路径（不存在文件）正确报错而不是崩溃；
5. 4 秒视频 + **1 秒音频** 导出后时长必须≈4 秒（原 bug 的回归测试）；
6. 同名再导出必须生成 `_1`，原文件不被覆盖。

本次实测输出：

```
[ok] 图集加载 3391 字节，95 个字符，字符格 4x8
[ok] 渲染尺寸 480x272（120 列 × 34 行）
[ok] TXT 字符画 1863 字符，23 行
[ok] 错误路径（不存在的图片）已正确报错
[ok] 测试视频 320x240 4.00s 含音频（音频仅 1 秒）
[ok] 长视频/短音频导出 4.00s，40 帧，编码器 libx264
[ok] 同名导出自动改名为 out_1.mp4，未覆盖旧文件
== 自检全部通过 ==
```

---

## 八、单文件策略与发行包

Go 本身可以编译成**单个静态 exe**，但程序需要 ffmpeg 三件套来解码/编码/放音，所以按 SPEC
采用“`pack_sfx.py` 自解压壳”打成真正的单文件：

```
dist_app/XyxAsciiGo_App.exe   641.2 MB（图标 App.ico）
dist_app/XyxAsciiGo_App2.exe  641.2 MB（图标 App2.ico）
```

体积来自 ffmpeg（三个 exe 合计约 667 MB），属于随包工具的固有成本。

运行机制（`shared/sfx_launcher.c`）：exe 启动后把内嵌文件释放到
**与自己同级的 `<exe 去扩展名>_runtime` 目录**（例如 `dist_app\XyxAsciiGo_App_runtime\`），
再以该目录为工作目录启动 `XyxAsciiGo.exe`，命令行参数原样透传；第二次启动因为
`.payload_<大小>` 标记存在而跳过解压。

> 注意：外壳启动器**不等待**子进程，所以外壳进程自身的退出码恒为 0；
> 真正的自检结论要看解压后的 `XyxAsciiGo_App_runtime\XyxAsciiGo.exe --selftest`。
> 本次实测该退出码为 **0**。

---

## 九、目标机器零依赖验证

目标机器只需要 **Windows 10/11 x64**，不需要安装 Go、.NET、Qt、VCRuntime：

1. 把 `XyxAsciiGo_App.exe` 拷到任意可写目录，双击运行 → 出现窗口，说明外壳释放与启动成功；
2. 同日录下 `dir`，会看到 `XyxAsciiGo_App_runtime\`（内含 `XyxAsciiGo.exe` 与 `ffmpeg\`）；
3. 在该目录执行 `XyxAsciiGo_App_runtime\XyxAsciiGo.exe --selftest`，退出码 0 即可判定
   “不依赖外部环境、自带 ffmpeg、长视频校验逻辑正常”；
4. 拖入任意视频 → 画面立即变成彩色字符画、能听到原声；点“导出字符视频…”→ 进度条走完，
   目标目录出现 mp4，`ffprobe` 时长与源视频一致。

---

## 十、常见问题（FAQ）

**Q1：提示“未找到 ffmpeg”怎么办？**
程序按“exe 同级 `ffmpeg\` → `ffmpeg\bin\` → 环境变量 `XU_FFMPEG` → `xu_ffmpeg.conf` 记忆路径 →
`C:\ffmpeg\bin` → PATH”的顺序查找。手动解决两种方式：
① 把 `ffmpeg.exe`/`ffprobe.exe`/`ffplay.exe` 放到 exe 同级的 `ffmpeg\` 目录；
② 在导出对话框点“定位 ffmpeg…”，选一个 `ffmpeg.exe`，程序会执行 `ffmpeg -version` 校验，
通过后把所在目录写入 exe 同级的 `xu_ffmpeg.conf`，下次自动使用。

**Q2：导出到一半失败，提示“导出中断：只得到 X 帧，期望约 Y 帧”？**
这是**故意的保护**。原版就是因为不看帧数而把截断的文件当成完成品。出现该提示说明解码端提前
结束（源文件损坏、磁盘满、显卡编码器中途退出等），程序已删除临时文件，不会留下半成品；
换 `仅 CPU` 再导一次通常即可（显卡编码器在高负载/驱动不匹配时容易掉）。

**Q3：导出完成但时长比源视频短一点点？**
只要在容差内（1.5% + 0.5 秒）都算成功；音频用 `-af apad` 补齐到视频长度，所以**不会再出现
“被 1 分钟的音轨截断成 1 分钟”**这种原版问题。

**Q4：同名文件会不会被覆盖？**
不会。目标存在时自动改成 `名字_1.mp4`、`名字_2.mp4`…；导出成功后界面提示的是真实文件名。
临时文件在导出期间叫 `.名字-ascii-随机码.mp4`，成功后才原子改名，失败/取消一律删除。

**Q5：单文件版把程序释放到哪？**
释放到 **单文件 exe 同级** 的 `<exe 去扩展名>_runtime` 目录（不写系统目录、不写注册表）。
删除该目录即可彻底清理；想换目录就整体移动那个 exe，下次会重新释放。

**Q6：播不出声音 / 改音量没反应？**
声音由 `ffplay` 播放，音量在**下一次开始播放**时生效（ffplay 命令行音量不支持热改）；
先“停止”再“播放”即可应用新音量。

**Q7：为什么画面里的字符有点糊或有点锯齿？**
字符画本身是“一格 4×8 像素”的硬边位图，画布缩放使用 `COLORONCOLOR`（最近邻）以保证字符
清晰不发虚；列数越高细节越多（300 列是原版默认值）。

**Q8：Go 写 Win32 界面时最容易踩的坑？**
`runtime.LockOSThread()`。窗口有线程亲和性，Go 的 goroutine 一旦迁移到别的 OS 线程，
`SendMessage` 给自己的控件就会永久等待 → 界面假死。本程序在 `xuRunGui` 第一行就锁定了线程。

---

## 十一、本次实测记录

| 项目      | 命令 / 方式                                                                | 结果                                                                                  |
|---------|------------------------------------------------------------------------|-------------------------------------------------------------------------------------|
| 编译      | `go build -trimpath -ldflags "-s -w -H=windowsgui" ./src`              | 成功，`dist\XyxAsciiGo.exe` **3.37 MB**                                                |
| 图标/版本   | `windres -c 65001 -i app.rc -O coff -o src/rsrc.syso`                  | exe 内可见 ProductName「徐某 ASCII 视频渲染器」、CompanyName「徐某」                                 |
| 探测      | `--probe 测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4`                                 | `video 1920x1080 duration=30.000 audio=1`                                           |
| 渲染      | `--render ...png dist\render300.png 300`                               | `rendered ... 1200x672`                                                             |
| 渲染（无填充） | `--render ...png ... 120 4 8 0`                                        | `rendered ... 480x272`                                                              |
| TXT     | `--export-text ...png ...txt 300`                                      | `exported ... (25284 chars)`，与 Python 版 25284 字符中 25283 个一致（1 个字符因浮点取整差 1 级亮度）      |
| 自检      | `--selftest`                                                           | 全部 `[ok]`，退出码 **0**                                                                 |
| 真实视频导出  | `--export-video ...mp4 output\ascii_demo.mp4 200 24 auto h264 1 1 mp4` | `encoder=h264_nvenc frames=720`（30s×24fps），产物 `800x448 30.000s 含音频`，19.8 MB，无残留临时文件 |
| 界面截图    | `--ui-snapshot ...png dist\ui.png 160` / 视频版                           | 生成 2018×1210 截图（150% DPI 下窗口按 DPI 放大），控件与画布显示正常                                     |
| 单文件打包   | `build.ps1`                                                            | `dist_app\XyxAsciiGo_App.exe` / `_App2.exe` 各 **641.2 MB**                          |
| 解压验证    | 双击外壳 → 释放到 `XyxAsciiGo_App_runtime\` → 内部 exe `--selftest`             | 退出码 **0**，运行期只依赖自带 `ffmpeg\`                                                        |
