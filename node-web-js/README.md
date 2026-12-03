# 徐某 ASCII 字符视频播放/导出器 · Node.js 网页版（node-web-js）

> 项目署名：**徐某**监听端口：**0.0.0.0:17321**技术栈：Node.js 内置模块 + 原生 JS（零第三方依赖）

本目录是 `task6_3`（徐某 ASCII 视频渲染器）的 Node.js 网页版实现：后端用 Node 内置
`http/fs/child_process` 调本机 ffmpeg 完成探测、解码、渲染、编码，前端用原生 JS + Canvas
逐格绘制彩色字符画，做到 **浏览器里看到的字符画 = 导出的视频 = 桌面版导出的视频**（同一份图集、
同一套算法）。原版“长视频导出中途被截断却提示已完成”“同名导出覆盖旧文件”的 bug 已按 SPEC 强制修复。

---

## 1. 功能总览

| 功能     | 说明                                                                   |
|--------|----------------------------------------------------------------------|
| 打开视频   | ① 浏览器选择文件 → multipart 上传到 `uploads/`；② 直接填服务器本地绝对路径（不复制文件）           |
| 实时播放   | 后端 `ffmpeg -re` 解码成 `列×行` rawvideo，只保留最新一帧；前端按帧率轮询 `/api/frame` 逐格绘制 |
| 原声播放   | `/api/media` 支持 HTTP Range，浏览器 `<audio>` 播放；音量滑杆 0~100 同步            |
| 播放控制   | 播放 / 暂停（记录位置，续播精确到帧）/ 停止                                             |
| 列数     | 10~800，默认 300；字符格固定 4×8 px，行数按原视频宽高比换算，画面比例不变                        |
| 帧率     | 1~60 fps，默认 24                                                       |
| 背景填充   | 开 = 每格用同色暗光补齐底色；关 = 纯黑底只显示彩色笔画                                       |
| 保存 PNG | 直接把画布（真实分辨率 = 列×4 × 行×8）导出为 PNG，所见即所得                                |
| 导出视频   | 解码 → 渲染 → 编码双管道流式处理；H.264/HEVC、MP4/MKV、质量三档、自动实测 GPU 编码器、可选音频与背景填充   |
| 导出 TXT | 当前画面（或当前播放位置的一帧）导出为 TXT 字符画，行尾 `\n`                                  |
| 进度与取消  | 进度轮询显示“已渲染帧数/期望帧数”，可随时取消（杀子进程 + 删临时文件）                               |
| 结果下载   | 导出完成后通过 `/api/download` 下载，输出目录固定在 `output/`                         |

界面布局与桌面版一致：左侧黑底画布等比最大填充，右侧控制面板，底部状态栏右侧固定显示
`列×行 · 字符 4×8 px · 输出 W×H · 徐某`。

---

## 2. 目录与模块逻辑

```
node-web-js/
  src/
    server.js        HTTP 服务：路由、静态资源、multipart 上传、播放控制、导出任务、下载、安全校验
    ffmpeg.js        ffmpeg 工具层：定位、ffprobe 探测（ffmpeg -i 兜底）、编码器实测、导出核心、抓单帧
    ascii.js         渲染引擎：亮度/查表/保色相缩放/背景反解/蒙版插值，网格 → RGB 位图、网格 → 文本
    atlas.js         后端图集：内嵌 3391 字节 blob（95×32 蒙版 + 95 字符顺序 + 256 查找表）
    playback.js      实时播放引擎：-re 解码、按帧切分、只保留最新帧、位置换算
    public/
      index.html     单页界面（顶栏 / 画布 / 控制面板 / 状态栏 / 音频元素）
      style.css      默认系统风格样式（黑底画布、紧凑面板）
      app.js         前端逻辑：图集解码、Canvas 逐格绘制、轮询取帧、按钮与快捷键
      atlas.js       前端内嵌图集（与 src/atlas.js 同一份 base64，build.ps1 会校验一致性）
  uploads/          上传文件（运行时创建，白名单目录）
  output/           导出视频/TXT（运行时创建，白名单目录）
  ffmpeg/           可选：build.ps1 -CopyFfmpeg 把 ffmpeg/ffprobe 复制到这里
  build.ps1         构建自检：Node 版本、node --check、图集一致性、目录准备、ffmpeg 探测
  start.ps1         启动脚本：定位 node 并运行 src/server.js
  README.md         本文档
```

### 2.1 调用关系图（请求 → 模块）

```
浏览器 index.html + app.js
   │  GET  /                      ──► server.serveStatic ──► src/public/*
   │  POST /api/upload            ──► server.parseMultipart ──► uploads/
   │                                  └─► server.openMedia ──► playback.open ──► ffmpeg.probeMedia
   │  POST /api/open              ──► server.resolveMediaInput（白名单校验）──► 同上
   │  POST /api/play              ──► playback.start ──► spawn ffmpeg -re -vf scale,fps -f rawvideo
   │  GET  /api/frame?after=seq   ──► playback.grid（最新一帧网格）
   │  GET  /api/media (Range)     ──► server.serveFileStream（当前媒体文件）
   │  POST /api/export            ──► 建任务 → ffmpeg.exportVideo
   │                                    ├─ probeMedia（分辨率/时长/音轨）
   │                                    ├─ probeEncoder（1 帧黑画面实测 NVENC/QSV/AMF）
   │                                    ├─ spawn 解码器  ── rawvideo(列×行) ──┐
   │                                    ├─ ascii.renderGrid（逐帧渲染）◄───────┘
   │                                    ├─ spawn 编码器（stdin 背压写入）
   │                                    ├─ 帧数 ≥ 期望×0.98 校验
   │                                    ├─ ffprobe 复查时长（容差 1.5%）
   │                                    └─ 原子改名（同名自动 _1）
   │  GET  /api/export/status     ──► 任务进度 / 结果 / 错误
   │  POST /api/export/cancel     ──► 取消令牌 → 杀子进程 → 删临时文件
   │  POST /api/export-txt        ──► playback.grid 或 ffmpeg.grabGrid ──► ascii.textGrid ──► output/*.txt
   │  GET  /api/download?name=    ──► output/ 内文件（附件下载）
   │  GET  /api/status|about|encoders|outputs ──► 状态 / 版本说明 / 编码器实测 / 输出列表
```

### 2.2 渲染算法（与桌面版逐项一致）

```
luma   = (0.2126R + 0.7152G + 0.0722B) / 255          Rec.709
idx    = lookup[round(luma*255)]                       亮度 → 字符序号
wantFg = min(1, luma + 0.26)                           笔画比底色亮一点
fg     = scaleColor(src, wantFg)                       保色相缩放到目标亮度，峰值超 255 等比压回
bgY    = clamp((luma - cov*wantFg)/(1-cov), 0, 1)      背景填充时的反解公式（cov = 字符墨量）
bg     = scaleColor(src, bgY) 或 黑
pixel  = round(bg + (fg-bg) * alpha/255)               4×8 蒙版线性插值
rows   = round(cols * srcH * 4 / (srcW * 8))           至少 1 行
```

图集 blob 布局：`[0,3040)` 95×32 蒙版、`[3040,3135)` 95 个字符顺序、`[3135,3391)` 256 字节查找表。
取整采用“四舍六入五取偶”，与 Python 的 `round()/numpy.rint()` 一致。

---

## 3. 长视频导出修复（本版本实现细节）

| SPEC 要求         | 实现位置             | 做法                                                             |
|-----------------|------------------|----------------------------------------------------------------|
| 音频不得截断视频        | `ffmpeg.js` 编码参数 | `-af apad` + `-shortest`：音轨不足补静音，由**视频帧数**决定结束                 |
| 逐帧计数 + 98% 校验   | `ffmpeg.js` 导出循环 | 期望帧数 = 时长×fps；`frames < expected*0.98` → 抛“导出中断：只得到 N 帧…”      |
| 解码器退出码必须为 0     | `ffmpeg.js`      | 非 0 → “视频解码失败” + 日志尾部 4000 字                                   |
| 导出后时长复查         | `ffmpeg.js`      | 与 `帧数/fps` 和**源视频流时长**双向比对，容差 `max(0.5s, 1.5%)`                |
| 临时文件 + 原子改名     | `ffmpeg.js`      | 同目录 `.名字-ascii-随机码.ext`，成功后 `renameSync` 原子改名                  |
| 同名不覆盖           | `uniquePath()`   | 已存在则自动 `_1`、`_2`…（视频与 TXT 都适用）                                 |
| 背压 / BrokenPipe | `ffmpeg.js`      | `stdin.write()` 返回 false 时 `await drain`；stdin 监听 error 防未捕获异常 |
| 取消清理            | `ffmpeg.js`      | 每帧检查取消令牌；异常路径统一 kill 两个子进程 + 删除临时文件                            |
| 流式处理不爆内存        | `readFrames()`   | 按固定字节数切帧的 async 生成器，内存恒定                                       |

---

## 4. 依赖获取与运行（本机已验证命令）

本版本**不需要 npm install、不需要任何第三方包**，只需要 Node.js 18+ 与 ffmpeg。

### 4.1 Node.js

已验证版本：`node v24.14.0`（Windows 11）。

```powershell
node --version          # v24.14.0
```

### 4.2 ffmpeg（已随仓库提供）

仓库 `shared/ffmpeg/bin/` 内有 `ffmpeg.exe / ffprobe.exe / ffplay.exe`（FFmpeg 9.0.2 构建），
本版本按以下顺序自动定位，**无需安装到系统 PATH**：

1. 环境变量 `XU_FFMPEG`（可指向目录或 ffmpeg 可执行文件）
2. `node-web-js/ffmpeg/`、`node-web-js/ffmpeg/bin/`
3. `shared/ffmpeg/bin/`、`shared/ffmpeg/`
4. `python-tk/ffmpeg/`（开发态复用）
5. `C:\ffmpeg\bin`、`C:\Program Files\ffmpeg\bin`、`/usr/bin`、`/usr/local/bin`、`PATH`

需要把 ffmpeg 一起分发时：

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1 -CopyFfmpeg
```

### 4.3 构建自检

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1
```

实际输出（节选）：

```
[1/5] Node.js 版本：v24.14.0
[2/5] 语法检查 7 个 JS 文件（node --check）
      OK  src\ascii.js / src\atlas.js / src\ffmpeg.js / src\playback.js / src\server.js
      OK  src\public\app.js / src\public\atlas.js
[3/5] 内嵌图集校验通过：3391 字节，前后端一致
[4/5] 运行目录准备完成
[5/5] ffmpeg：D:\...\shared\ffmpeg\bin\ffmpeg.exe（来自 shared）
```

### 4.4 启动

```powershell
node src/server.js
# 或
powershell -ExecutionPolicy Bypass -File start.ps1
```

访问 `http://127.0.0.1:17321/`（局域网用 `http://<本机IP>:17321/`）。

---

## 5. 项目特点与配置

- **零第三方依赖**：只用 `http / fs / path / child_process`，拷到任意装了 Node 18+ 的机器即可跑。
- **单页应用**：`index.html + app.js + style.css + atlas.js`，无构建步骤，源码即部署。
- **图集内嵌**：前后端各自内嵌同一份 3391 字节 blob，`build.ps1` 校验一致，杜绝跨语言渲染差异。
- **流式双管道导出**：解码与编码两个 ffmpeg 进程 + Node 中间渲染，长视频内存占用恒定。
- **渲染与预览一致**：预览、导出视频、导出 TXT 共用同一套亮度/查表/插值算法。
- **安全边界**：上传只落 `uploads/`，导出只落 `output/`，下载与媒体流只允许白名单目录；
  文件名统一清洗（去目录、去 Windows 非法字符），彻底阻断路径穿越。
- **可配置项**（前端面板）：列数、帧率、音量、背景填充；
  `/api/export` 还支持 `hevc / quality / encoderPreference / matroska / includeAudio / outputName`。

### 5.1 HTTP 接口

| 方法   | 路径                       | 说明                                                                |
|------|--------------------------|-------------------------------------------------------------------|
| GET  | `/`                      | 单页界面                                                              |
| GET  | `/api/status`            | 当前媒体、布局、播放状态、ffmpeg 路径                                            |
| GET  | `/api/about`             | 版本名与版本说明                                                          |
| POST | `/api/open`              | `{path}` 打开服务器本地媒体（绝对路径或 uploads 内相对路径）                           |
| POST | `/api/upload`            | multipart 上传，字段名任意（取第一个文件）                                        |
| POST | `/api/play`              | `{offset, columns, fps, volume}` 开始/续播                            |
| POST | `/api/pause`             | 暂停并返回精确位置                                                         |
| POST | `/api/stop`              | 停止并回到 0                                                           |
| GET  | `/api/frame?after=seq`   | 最新网格（`application/octet-stream`，`X-Frame-*` 头带尺寸/序号/位置）；无新帧返回 204 |
| GET  | `/api/media`             | 当前媒体流（支持 Range，供 `<audio>`）                                       |
| POST | `/api/export`            | 启动导出任务，返回 `{id}`                                                  |
| GET  | `/api/export/status?id=` | 任务进度、结果、错误                                                        |
| POST | `/api/export/cancel`     | `{id}` 取消导出                                                       |
| POST | `/api/export-txt`        | `{columns}` 导出当前画面 TXT                                            |
| GET  | `/api/outputs`           | 输出目录文件列表                                                          |
| GET  | `/api/encoders`          | 编码器实测结果（libx264 / NVENC / QSV / AMF / libx265 …）                  |
| GET  | `/api/download?name=`    | 下载 `output/` 内文件                                                  |

### 5.2 Release / 分发方式

本版本是“源码即部署”，没有编译步骤，分发时直接复制整个 `node-web-js/` 目录：

```powershell
# 1) 自检 + 准备目录（可选附带 ffmpeg）
powershell -ExecutionPolicy Bypass -File build.ps1 -CopyFfmpeg
# 2) 打包（目标机器解压后直接运行）
Compress-Archive -Path .\* -DestinationPath ..\dist\node-web-js.zip -Force
```

目标机器只需要：解压后的目录 + Node.js 18+（无需 npm/联网/管理员权限）。

---

## 6. 目标机器零依赖运行验证

在干净机器（只装了 Node.js）上：

```powershell
# 1. 语法与图集自检
powershell -ExecutionPolicy Bypass -File build.ps1

# 2. 启动服务
node src/server.js
#  控制台应打印：监听地址 http://0.0.0.0:17321/、ffmpeg 路径、项目署名：徐某

# 3. 页面可用（另开一个终端）
curl.exe -s -o page.html -w "%{http_code}" http://127.0.0.1:17321/      # 200

# 4. 探测媒体
curl.exe -s -X POST -H "Content-Type: application/json" ^
  --data-binary "@open.json" http://127.0.0.1:17321/api/open            # 返回 width/height/duration/hasAudio

# 5. 导出并校验时长（open.json 指向要导出的视频，export.json 是导出参数）
curl.exe -s -X POST -H "Content-Type: application/json" --data-binary "@export.json" ^
  http://127.0.0.1:17321/api/export                                     # {"ok":true,"id":"1"}
curl.exe -s "http://127.0.0.1:17321/api/export/status?id=1"             # state=done, frames=...
ffprobe.exe -v error -show_entries format=duration -of json output\xxx_ascii.mp4
```

本机实际验证结果（详见第 7 节）：
`4 秒视频 + 1 秒音频` 导出后产物时长 **4.000s**（视频 4.000s / 音频 3.994s），不再被短音轨截断；
同名再导出生成 `xxx_ascii_1.mp4`；截断的 8 秒视频导出被判“导出中断：只得到 78 帧，期望约 192 帧”，
且 `output/` 中不残留半成品。

---

## 7. 本机验证记录（命令与输出）

| 验证项      | 命令                                                                | 结果                                                                            |
|----------|-------------------------------------------------------------------|-------------------------------------------------------------------------------|
| 语法检查     | `node --check src\*.js src\public\*.js`                           | 全部通过（退出码 0）                                                                   |
| 首页       | `curl.exe http://127.0.0.1:17321/`                                | `HTTP=200 BYTES=6773 TYPE=text/html`                                          |
| 探测示例视频   | `POST /api/open` → `测试视频图片\世界很温柔—《龙族》上杉绘梨衣~1.mp4`                 | 1920×1080 / 30s / 含音轨 / 300 列 → 84 行 / 输出 1200×672                            |
| 播放取帧     | `POST /api/play {columns:120,fps:10}` + `GET /api/frame`          | `X-Frame-Cols=120 X-Frame-Rows=34 X-Position=1.700`，12240 字节（120×34×3）        |
| 原声 Range | `GET /api/media` + `Range: bytes=0-1023`                          | `206`，`Content-Range: bytes 0-1023/54074351`                                  |
| 4 秒导出    | `POST /api/export {columns:200,fps:24}`                           | `done`，`h264_nvenc`，96/96 帧，800×448，`elapsed=2s`                              |
| 产物时长     | `ffprobe output\test4s_ascii.mp4`                                 | 视频 4.000s / 音频 3.993991s / 容器 4.000s（apad 生效）                                 |
| 同名导出     | 再执行一次同样的导出                                                        | 生成 `test4s_ascii_1.mp4`，原文件未被覆盖                                               |
| 截断防护     | 把 8 秒视频截断到 40% 后导出                                                | `error`：`导出中断：只得到 78 帧，期望约 192 帧`，`output/` 无残留                               |
| 取消导出     | 导出 30 秒视频中途 `POST /api/export/cancel`                             | `cancelled`，临时文件已删除                                                           |
| 上传       | `curl -F file=@tmp_test/test4s.mp4 POST /api/upload`              | 落盘 `uploads/test4s.mp4` 并自动打开                                                 |
| 导出 TXT   | `POST /api/export-txt {columns:80}`                               | `80×22`，1782 字节；再导出得到 `test4s_ascii_1.txt`                                    |
| 路径穿越     | `GET /api/download?name=../src/server.js`                         | 被清洗为 `server.js` → 404，未泄露源码                                                  |
| 渲染一致性    | 独立 Python 参考实现 vs `ascii.js`（3×2 网格，填充开/关）                        | 两次输出 hex 完全一致（1152 字符）                                                        |
| 页面渲染（截图） | Chrome `--headless=new --screenshot` 打开 `http://127.0.0.1:17321/` | 左侧字符画等比填满黑底舞台，右侧按钮/滑块齐全，底部状态栏 `200×56 · 字符 4×8 px · 输出 800×448 · 徐某`，提示“播放中…” |

---

## 8. 常见问题（FAQ）

**Q1. 页面能打开但播放/导出报“未找到 ffmpeg”？**
把 ffmpeg 放到 `node-web-js/ffmpeg/`（`build.ps1 -CopyFfmpeg` 可自动复制），
或设置环境变量 `XU_FFMPEG=D:\ffmpeg\bin`，或装到 PATH。页面状态栏与 `/api/status` 的
`ffmpeg.found` 会明确告知是否找到。

**Q2. 导出很长的视频会不会又“没导完却说完成”？**
不会。本版本做了四道闸门：① 音频 `apad` + `-shortest` 由视频帧数收尾；② 逐帧计数，
少于期望 98% 直接判“导出中断”并删临时文件；③ 解码器退出码必须为 0；④ 导出后 ffprobe
复查时长（与 `帧数/fps` 及源视频时长比对，容差 1.5%）。任何一道不通过都不会报“已完成”。

**Q3. 同名文件会被覆盖吗？**
不会。所有产物先写同目录临时文件 `.名字-ascii-随机码.ext`，成功后原子改名；目标已存在则
自动追加 `_1`、`_2`…，默认文件名也带序号语义（`<源名>_ascii`）。

**Q4. 端口 17321 被占用怎么办？**
`node src/server.js` 会打印 `端口 17321 已被占用`。用
`Get-NetTCPConnection -LocalPort 17321 | Select-Object OwningProcess` 找到进程并关闭；
如需换端口，修改 `src/server.js` 顶部的 `PORT` 常量（SPEC 规定本版本使用 17321，一般不建议改）。

**Q5. 浏览器提示无法播放原声？**
浏览器的自动播放策略要求用户手势，点击“播放”按钮即可（该按钮回调内调用 `audio.play()`）。
若源视频没有音轨，`X-frames`/状态里的 `hasAudio=false`，前端不会尝试播放。

**Q6. 列数/帧率改了画面没变化？**
播放中修改列数会触发 300ms 防抖后自动重启解码（网格尺寸变化必须重建管道）；
帧率改动在下一轮轮询立即生效。暂停状态下改动会在下次播放时生效。

**Q7. 上传很大的视频会爆内存吗？**
不会。multipart 解析是流式落盘的（滚动缓冲只保留一个边界长度），导出也是逐帧流式处理，
内存占用与视频大小无关。

**Q8. 为什么浏览器里看到的和导出的视频一样？**
两边使用同一份图集 blob、同一套公式（亮度 → 查表 → 前景/背景 → 蒙版插值），
前端 Canvas 与后端 `renderGrid` 的数组布局、取整规则都刻意写成一致，`build.ps1` 还会校验
前后端图集 base64 完全相同。

---

## 9. 快捷键

| 快捷键    | 功能          |
|--------|-------------|
| 空格     | 播放 / 暂停     |
| Ctrl+O | 打开文件（上传）    |
| Ctrl+S | 保存当前字符画 PNG |
| Ctrl+T | 导出当前画面 TXT  |

---

## 10. 安全说明

- 绑定 `0.0.0.0:17321`（SPEC 要求，便于局域网访问）；如只需本机使用，可把 `HOST` 改为 `127.0.0.1`。
- 可读目录白名单：`uploads/`、`output/`；`/api/open` 额外允许用户显式传入的**绝对路径**
  （本机工具场景，由使用者自己负责）。
- 上传文件名统一 `safeName()` 清洗（取 basename、替换 `\/:*?"<>|` 与控制字符、限制长度），
  上传目标路径只在 `uploads/` 内。
- 下载与媒体流按 `path.relative` 判断是否越界，`..` 与跨盘符路径一律拒绝。
- 不存在“任意文件读取”接口：`/api/media` 只服务当前打开的那一个文件，`/api/download` 只读 `output/`。

---

## 11. 版本说明（与桌面版一致的文案）

```
播放：后端调用本机 ffmpeg 解码，逐帧缩放成“列×行”网格，前端用 Canvas 逐格绘制彩色字符画，原声由浏览器 <audio> 播放。
帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps；画面比例始终与原视频一致，字符格固定 4×8 像素。
显示：列数滑块 10~800（默认 300），画布等比最大填充，黑底显示。
导出视频：解码→渲染→编码双管道流式处理，自动实测 NVENC / QSV / AMF，失败回退 libx264 / libx265；
        可选 H.264/HEVC、MP4/MKV、质量三档、音频与背景填充。
导出文本：把当前字符画导出为 TXT（每格一个字符，行尾 \n）。
长视频修复：音频 apad 补静音 + shortest 由视频帧数收尾；帧数少于期望 98% 判“导出中断”并删除临时文件；
          导出后 ffprobe 复查时长（容差 1.5%）；临时文件原子改名，同名自动 _1 绝不覆盖。
```

—— 徐某
