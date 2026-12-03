# 徐某 ASCII 视频渲染器 · Electron 桌面版（node-desktop）

把视频/图片实时转换成**彩色 ASCII 字符画**并播放，还能把整段字符画导出成视频或 TXT。
本目录是 task6_3 的 Electron 重写版，渲染算法、ffmpeg 参数、长视频修复逻辑与 `SPEC.md`
以及其它 22 个平台版本完全一致，产物在视觉上互通。项目署名：**徐某**。

---

## 1. 功能一览

| 分类  | 能力                                                                                           |
|-----|----------------------------------------------------------------------------------------------|
| 打开  | 文件对话框或**拖入窗口**；视频 mp4/avi/mkv/mov/wmv/flv/webm/m4v…，图片 bmp/png/jpg/jpeg/gif/webp             |
| 播放  | 播放 / 暂停 / 停止 / 循环；帧率 1~60（默认 24）；音量 0~100（默认 50，控制原视频声音）                                     |
| 显示  | 列数 10~800（默认 300），字符格固定 4×8 像素，行数按源比例换算；画面黑底、等比最大填充、窗口缩放自适应                                  |
| 背景  | “背景颜色填充”开关：开=每个字符格用同色暗光补齐底色；关=纯黑底只显示彩色笔画                                                     |
| 输出  | 保存当前字符画 PNG；导出 TXT 字符画；导出整段字符视频（H.264/HEVC、MP4/MKV、质量三档、NVENC/QSV/AMF→CPU 回退、音频、进度+取消）       |
| 长视频 | `-af apad` + `-shortest`；帧数 < 期望×0.98 判“导出中断”；ffprobe 时长 1.5% 复核；临时文件原子改名；同名自动 `_1` 绝不覆盖     |
| 命令行 | `--selftest` / `--render` / `--export-text` / `--probe` / `--export-video` / `--ui-snapshot` |
| 界面  | 顶部原生菜单（文件/播放/视图/帮助）、左侧字符画画布、右侧控制面板、底部状态栏（含“徐某”署名）、导出对话框（进度条+取消）                              |
| 快捷键 | Ctrl+O 打开、Ctrl+S 保存 PNG、Ctrl+T 导出 TXT、Ctrl+E 导出视频、空格 播放/暂停、Ctrl+Q 退出                         |

---

## 2. 目录结构与模块调用关系

```
node-desktop/
  package.json                  # 应用清单（main = src/main.js，devDependencies: electron / electron-builder）
  electron-builder-app.json     # portable 单文件打包配置（图标 App.ico）
  electron-builder-app2.json    # portable 单文件打包配置（图标 App2.ico）
  build.ps1                     # 一键构建：装依赖 → 硬链接 ffmpeg → 自检 → 打两个 portable exe
  README.md                     # 本文件
  ffmpeg/                       # ffmpeg.exe / ffprobe.exe / ffplay.exe（构建时从 shared/ffmpeg/bin 硬链接）
  assets/                       # App.ico / App2.ico
  dist_app/                     # 打包产物（单文件 exe）
  output/                       # 命令行自检/导出产物、cli.log
  src/
    main.js                     # 主进程：窗口/菜单/IPC/ffmpeg 记忆路径/命令行分流
    preload.js                  # 预加载：contextBridge 暴露 window.xu.*（受控 IPC 通道）
    ascii.js                    # 渲染引擎（主进程与渲染进程共用同一份，双环境导出）
    atlas.js                    # 图集数据（3391 字节 blob 内嵌，双环境导出）
    ffmpeg.js                   # ffmpeg 定位/探测/编码器实测/导出（长视频修复都在这里）
    playback.js                 # 播放引擎：ffmpeg 解码 rawvideo + ffplay 放声音
    png.js                      # 零依赖 PNG 编码（zlib + CRC32）
    cli.js                      # 命令行自检与批量导出
    renderer/
      index.html                # 界面结构（原生 HTML，CSP 只允许本地资源）
      style.css                 # 默认系统风格样式
      app.js                    # 界面逻辑：canvas 绘制、播放控制、导出对话框
```

调用关系：

```
                 ┌──────────────── 渲染进程（src/renderer）────────────────┐
                 │ index.html + style.css + app.js                          │
                 │   ↳ <script src="../atlas.js">  window.XuAtlas           │
                 │   ↳ <script src="../ascii.js">  window.XuAsciiEngine     │
                 │   ↳ window.xu.*（preload 暴露的受控 IPC）                │
                 └───────────────┬─────────────────────────────────────────┘
                                 │ IPC（invoke / send）
                 ┌───────────────▼──────────────── 主进程 ──────────────────┐
                 │ main.js                                                  │
                 │  ├─ playback.js ── ffmpeg(-re, rawvideo rgb24) ──► 帧网格 │
                 │  │                └ ffplay(-nodisp, -volume) ──► 原声    │
                 │  ├─ ffmpeg.js  ── probe / probeEncoder / exportVideo     │
                 │  │      └─ 解码进程 ─► ascii.renderGrid ─► 编码进程       │
                 │  ├─ png.js     ── 保存当前字符画                         │
                 │  ├─ ascii.js / atlas.js（与渲染进程同一份算法与图集）     │
                 │  └─ cli.js     ── --selftest / --render / --export-* …   │
                 └──────────────────────────────────────────────────────────┘
```

数据流要点：

- 主进程把 ffmpeg 输出的画面直接缩放成 **“列×行”网格**（一格一个像素，约 75 KB），
  通过 IPC 发给渲染进程；渲染进程用**同一份** `ascii.js` 渲成位图（列×4 × 行×8）画到 canvas。
  这样 IPC 流量比“传最终位图”小 30 倍，24 fps 播放也不卡。
- 导出视频走“解码 → 渲染 → 编码”双管道，**逐帧流式**处理，长视频不占内存。

---

## 3. 环境要求与依赖获取

- Node.js ≥ 18（本机验证：**v24.14.0**，npm 11.14.1）
- Electron 33 与 electron-builder 25（`devDependencies`，只用于构建，不进入运行时）
- ffmpeg / ffprobe / ffplay：随包分发，来源 `../shared/ffmpeg/bin`（构建时硬链接，不复制）

安装依赖（已验证命令）：

```powershell
cd node-desktop
$env:ELECTRON_MIRROR="https://npmmirror.com/mirrors/electron/"   # 国内下载 Electron 慢时用镜像
npm install --no-audit --no-fund
```

本机实测：`npm install` 安装 **405 个包**，耗时约 18 秒，`node_modules/electron/dist/electron.exe` 就绪。

---

## 4. 构建与运行

### 4.1 开发态直接运行

```powershell
cd node-desktop
npx electron .            # 打开界面
npx electron . --selftest # 命令行自检（不开窗口）
```

### 4.2 一键构建单文件 exe

```powershell
cd node-desktop
powershell -ExecutionPolicy Bypass -File build.ps1
# 只重打包（已装依赖、已自检过）：
powershell -ExecutionPolicy Bypass -File build.ps1 -SkipInstall -SkipTest
```

`build.ps1` 依次完成：

1. 检查 Node，`npm install`（已装可 `-SkipInstall`）；
2. 把 `shared/ffmpeg/bin/{ffmpeg,ffprobe,ffplay}.exe` **硬链接**到 `node-desktop/ffmpeg/`；
3. 复制 `App.ico` / `App2.ico` 到 `assets/`；
4. 运行 `npx electron . --selftest`，失败即终止；
5. 分别用 `electron-builder-app.json`（App 图标）与 `electron-builder-app2.json`（App2 图标）
   执行 `electron-builder --win portable`，产物写入 `dist_app/`；
6. 若 portable 未生成，自动退回 `shared/pack_sfx.py` 把整个 `win-unpacked` 目录打成自解压单文件。

### 4.3 只打某一个图标版本

```powershell
npx electron-builder --win portable --config electron-builder-app.json
npx electron-builder --win portable --config electron-builder-app2.json
```

### 4.4 本机实测结果（Windows 11 x64，无管理员权限）

| 项目                                               | 结果                                                                                                                                     |
|--------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------|
| `npm install`                                    | 405 个包，约 18 秒                                                                                                                          |
| `npx electron . --selftest`                      | 全部 8 项 OK，退出码 0（导出耗时 0.8 秒）                                                                                                            |
| `npx electron . --probe <30s mp4>`               | `1920×1080 / 30s / 有音轨 / 300 列 → 84 行 → 1200×672`                                                                                      |
| `npx electron . --render <bmp> out.png 300`      | 300×234 字符 → 1200×1872 像素 PNG                                                                                                          |
| `npx electron . --export-video … auto h264`      | 720 帧、30.00 秒、编码器 `h264_nvenc`（本机有 NVIDIA 显卡）                                                                                          |
| `npx electron . --ui-snapshot <bmp> out.png 200` | 界面截图成功（画布+面板+状态栏齐全）                                                                                                                    |
| `electron-builder --win portable`                | `dist_app/XuMouAsciiVideo-6.3.0-App.exe` **238,415,531 字节 ≈ 227.4 MB**；`-App2.exe` **238,415,539 字节**，两个 exe 图标分别为 App.ico / App2.ico  |
| 单文件运行验证                                          | `XuMouAsciiVideo-6.3.0-App.exe --selftest` 退出码 0、12.2 秒；日志显示 ffmpeg 位于解压目录 `…\Temp\<随机>\resources\ffmpeg\ffmpeg.exe`，证明**无需旁置 ffmpeg** |

> 构建环境注意：没有管理员权限的 Windows 上，electron-builder 解包 `winCodeSign`
> 会因“无法创建符号链接（darwin 的 dylib）”失败。因此两个配置里都设置了
> `"signAndEditExecutable": false`（跳过 rcedit 与签名）；可执行文件图标由 NSIS
> 使用 `win.icon` 写入，实测两个 exe 的图标不同、显示正常。

---

## 5. 单文件策略

- **首选**：`electron-builder --win portable` 产出**一个 exe**。ffmpeg 三个 exe 通过
  `extraResources` 打进包内，运行时解压到临时目录，程序通过
  `process.resourcesPath/ffmpeg`、`exe 同级/ffmpeg` 等候选路径自动找到，**无需旁置**。
- **兜底**：若 portable 因体积/环境限制失败，`build.ps1` 用 `shared/pack_sfx.py` 把整个
  `dist_app/win-unpacked` 打成自解压 exe（入口 `徐某ASCII视频渲染器.exe`），
  运行时解压到 `<exe名>_runtime`，程序在 `_runtime/ffmpeg/` 下找到 ffmpeg。

---

## 6. 命令行契约（自动化验证用）

```text
程序 --selftest
程序 --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
程序 --export-text <图片> <输出txt> [列数]
程序 --probe <视频|图片>
程序 --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
程序 --ui-snapshot <图片> <输出png> [列数]
```

`--selftest` 逐项验证（全部输出到控制台并同时写入 `output/cli.log`）：

1. 图集加载：3391 字节 / 95 字符 / 查找表 256 项、第 0 位是空格；
2. 渐变测试图（640×360）渲染非空、非全黑，并保存 PNG；
3. TXT 非空，行数=字符行数、每行字符数=列数；
4. 错误路径：不存在的图片必须报错而不是崩溃；
5. 用 ffmpeg 合成 **4 秒画面 + 1 秒音频** 的测试视频，导出后**帧数 ≥ 96×0.98**、
   产物时长仍为 **4 秒**（证明音频没有截断视频）；
6. **同名再导出**必须生成 `..._1.mp4`，且第一次的文件大小不变（证明绝不覆盖）；
7. 图片 → 网格 → 渲染 PNG 的图片打开链路。

退出码：0=全部通过，1=有失败项，2=参数错误。

本机实测（节选）：

```text
[OK] 图集加载：3391 字节 / 95 字符 / 查找表 256 项
[OK] 渲染渐变图：160×45 字符 → 640×360 像素，PNG 538218 字节
[OK] 导出 TXT：22 行 × 80 列，1782 字节
[OK] 错误路径：不存在的图片已正确报错
[OK] 生成测试视频：320×180，时长 4.00s，音轨 有
[OK] 导出视频（4s 画面 + 1s 音频）：编码器 libx264，96 帧，时长 4.00s，耗时 0.8s
[OK] 同名不覆盖：第二次导出 → selftest-ascii_1.mp4，第一次文件大小保持 102535 字节
[OK] 图片打开：selftest-gradient.png → 100×28 网格 → 400×224 像素
=== 自检结果：全部通过 ===
```

---

## 7. 长视频截断 bug：根因与修复对照

| 原版问题                                             | 本版修复（`src/ffmpeg.js`）                                                      |
|--------------------------------------------------|----------------------------------------------------------------------------|
| `-shortest` 让较短的**音频**结束处截断视频，ffmpeg 正常退出，程序误判成功 | 音频加 `-af apad`（无限补静音）再 `-shortest`，输出长度由**视频帧数**决定                         |
| 输出直接 `-y` 覆盖同名文件，截断产物被当成结果                       | 全部写同目录临时文件 `.名字-ascii-随机码.ext`，成功后 `fs.renameSync` 原子改名；目标已存在自动 `_1`/`_2`… |
| 不校验帧数/时长，错误被吞                                    | 逐帧计数，结束校验 `实际帧数 ≥ 期望帧数×0.98` 且解码器退出码 0；否则删临时文件并报“导出中断/不完整”                 |
| 无产物复查                                            | 导出完成后 `ffprobe` 读产物时长，与 `帧数/帧率` 比对（容差 max(0.5s, 1.5%)），不一致判失败并删文件          |
| 管道异常/取消留半成品                                      | `writeFrame` 背压写入 + BrokenPipe 捕获；任何异常立即终止两个子进程并清理临时文件；取消同样清理              |

帧计数使用 JS number（安全整数上限 2^53），远大于任何视频的帧数；
渲染逐帧流式处理，内存占用与视频时长无关。

---

## 8. 目标机器零依赖运行验证

1. 把 `dist_app/XuMouAsciiVideo-6.3.0-App.exe` 复制到任意全新 Windows 10/11 x64 机器
   （**不需要**安装 Node、Electron、ffmpeg、VC 运行库）；
2. 双击运行 → 出现“徐某 ASCII 视频渲染器”窗口（首次会解压约 900MB 内容，本机实测
   解压+启动约 10 秒，包体 227.4MB）；
3. 拖入任意 mp4 → 点“播放”能看到彩色字符画并有原声；
4. 或命令行验证（不打开界面）：
   ```powershell
   .\XuMouAsciiVideo-6.3.0-App.exe --probe D:\demo.mp4
   .\XuMouAsciiVideo-6.3.0-App.exe --selftest
   ```
   打包后命令行日志写在 `%APPDATA%\xu-ascii-video-desktop\output\cli.log`
   （因为 app.asar 是只读的，开发态才写 `node-desktop/output/cli.log`），
   内容与第 6 节一致即说明运行时自带的 ffmpeg 定位成功。

---

## 9. 常见问题（FAQ）

**Q1：提示“未找到可用的 ffmpeg / ffprobe”？**
导出对话框右下角点 **“定位 ffmpeg…”**，选择 `ffmpeg.exe`，程序会执行
`ffmpeg -version` 校验后把路径记到
`%APPDATA%\xu-ascii-video-desktop\xu-settings.json`，下次自动使用。
候选顺序：`XU_FFMPEG` 环境变量 → 记忆路径 → `程序目录/ffmpeg` → `resources/ffmpeg`
→ 开发态 `shared/ffmpeg/bin` → `C:\ffmpeg\bin` → `PATH`。

**Q2：导出的视频比原视频短？**
不会。程序在编码前自适应计算 `期望帧数 = 时长 × fps`，结束后校验实际帧数
（≥98%）和产物时长（容差 1.5%），任何不满足都会**报“导出中断”并删除残缺文件**，
绝不会显示“已完成”。如果真遇到该提示，多半是源视频本身损坏或解复用失败，
可用 `--probe` 先确认时长。

**Q3：为什么同名导出多出一个 `_1`？**
这是刻意的：**绝不覆盖**已有文件。想覆盖请自己先删除旧文件。

**Q4：portable exe 为什么这么大、第一次启动慢？**
包内自带 ffmpeg/ffprobe/ffplay（三个 exe 合计约 640MB）与整个 Electron 运行时，
压缩后单文件 **227.4MB**。portable 每次启动会把内容解压到临时目录，本机实测
解压+启动约 10 秒；之后系统缓存会快一些。
若想更快，可用 `build.ps1 -Fast`（store 压缩，构建快、体积更大）或改用 SFX 方案。

**Q4-1：构建时报 “Cannot create symbolic link … libcrypto.dylib”？**
这是 electron-builder 解压 `winCodeSign` 压缩包时，Windows 非管理员账号无权创建
symlink 导致的（包里含 macOS 用的 dylib 符号链接，与 Windows 打包完全无关）。
本仓库的两个 `electron-builder-*.json` 已经设置 `"signAndEditExecutable": false`
绕过 rcedit/签名步骤，图标由 NSIS 依据 `win.icon` 写入，实测产物图标正常。
若你希望恢复 exe 版本信息编辑，可开启 Windows“开发者模式”或管理员终端后再去掉该选项。

**Q5：显卡编码不可用怎么办？**
`GPU 加速 = 自动` 时会依次**实测** `h264_nvenc/hevc_nvenc` → `h264_qsv/hevc_qsv` →
`h264_amf/hevc_amf`，用 1 帧黑画面验证真正能编码；全部失败自动回退
`libx264/libx265`，并在导出完成时告诉你实际使用的编码器。

**Q6：界面是空的、没有画面？**
确认已选中文件并且是视频/图片；图片只显示一帧（不需要播放）。列数滑块拖动后
会在 250ms 后重建画面（视频会自动从当前位置续播）。

---

## 10. 许可

本项目仅用于技术演示与学习，ffmpeg 二进制遵循其自身许可证（GPL/LGPL，见 `shared/ffmpeg`）。
作者：**徐某**。
