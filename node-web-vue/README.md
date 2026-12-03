# 徐某 ASCII 字符视频播放器 · 网页版（Node.js + Vue3）

> 项目署名：**徐某**版本名：`V6 字符视频·网页版 Node+Vue3·视频/TXT导出`
> 本版本是 task6_3（Qt 原版"徐某 ASCII 视频渲染器"）的网页重写：后端纯 Node（只用
> `http` / `fs` / `child_process` / `stream` 原生模块，**零第三方依赖**），前端 Vue3 单页
> + Canvas 逐格绘制彩色字符画，监听 **0.0.0.0:17322**（SPEC 指定的非常用端口）。

---

## 1. 功能一览

| 功能                                      | 实现位置                                                 | 说明                                           |
|-----------------------------------------|------------------------------------------------------|----------------------------------------------|
| 打开视频（mp4/avi/mkv/mov/wmv/flv/webm/m4v…） | 前端 `打开` / 拖拽 → `POST /api/upload` → `GET /api/probe` | 本地文件先上传到 `uploads/`，后端 ffmpeg 才能读到           |
| 打开图片（bmp/png/jpg/gif/webp）              | 前端 `loadImage()` → `/api/media` + `imageToGrid()`    | 图片由浏览器缩放成网格后同样用图集绘制                          |
| 播放 / 暂停 / 停止                            | 前端 `play/pause/stop` + `GET /api/frames`             | 暂停会中断帧流并记住位置，继续播放从该秒续播                       |
| 帧率 1~60（默认 24）                          | 控制面板 / 导出对话框                                         | 改帧率会按当前位置重启帧流                                |
| 音量 0~100（默认 50）                         | `<audio>` → `GET /api/media`（支持 Range）               | 直接控制浏览器音频元素                                  |
| 字符列数 10~800（默认 300）                     | 控制面板滑块 + 数值框                                         | 字符格固定 4×8 px，行数按原比例换算                        |
| 背景颜色填充开关                                | 前端重绘（不重新解码）                                          | 开=同色暗光补底色；关=纯黑底只显示笔画                         |
| 保存 PNG                                  | 前端 `canvas.toBlob()`                                 | 与画面逐像素一致，不经过后端                               |
| 导出 TXT 字符画                              | 前端 `textArt()`                                       | UTF-8 + BOM，记事本直接可读                          |
| 导出字符视频                                  | `POST /api/export` + 轮询 `GET /api/export/status`     | H.264/HEVC、MP4/MKV、fps、列数、质量、GPU/CPU、音频、背景填充 |
| 导出进度 / 取消                               | 任务管理器 `jobs.js`                                      | 取消即杀子进程并删除临时文件                               |
| 状态栏 / 关于                                | `index.html` + `/api/version`                        | 右下角固定署名 **徐某**                               |

---

## 2. 目录结构

```
node-web-vue/
  build.ps1                   # 一键构建：语法检查 + 生成 src/public + 可选复制 ffmpeg
  start.ps1                   # 一键启动（默认 0.0.0.0:17322）
  README.md                   # 本文档
  src/
    server/                   # 后端（纯 Node，零依赖）
      server.js               # HTTP 入口 + 路由 + 静态文件 + 帧流 + 上传/下载
      config.js               # 端口、目录、列数/帧率范围、白名单、版本说明
      util.js                 # JSON 响应、路径白名单校验（防穿越）、MIME、唯一文件名
      atlas.js                # 图集 blob 解码（95×32 蒙版 + 95 顺序 + 256 查找表）
      atlas-data.js           # 内嵌图集 base64（与其它版本同一份数据）
      engine.js               # 字符画渲染引擎（XuMouAsciiEngine，逐格逐像素）
      ffmpeg.js               # 定位/探测/编码器自检/导出（含长视频截断修复）
      jobs.js                 # 导出任务管理（进度、取消、记录）
    web/                      # 前端源码（Vue3，无构建工具）
      index.html              # 单页界面（顶栏 + 画布 + 控制面板 + 状态栏 + 导出对话框）
      style.css               # 深色、默认系统样式
      app.js                  # Vue3 应用（交互、状态、轮询、音频）
      ascii-client.js         # 浏览器端字符画渲染器（与后端同一算法）
      atlas-data.js           # 内嵌图集（浏览器版）
      vendor/
        vue.global.prod.js    # Vue 3.5.13 运行时（随项目分发，**不依赖 CDN**）
    public/                   # 构建产物（build.ps1 从 web/ 复制，服务优先读这里）
  ffmpeg/                     # 可选：随包 ffmpeg/ffprobe/ffplay（build.ps1 -CopyFfmpeg）
  output/                     # 导出视频固定输出目录（服务自动创建）
  uploads/                    # 网页上传的媒体落地目录（服务自动创建）
  media/                      # 项目自带媒体目录（放素材即可直接播放）
```

---

## 3. 模块调用关系

```
浏览器 (Vue3 单页)
 ├─ index.html ── style.css
 ├─ vendor/vue.global.prod.js      （本地运行时，断网可用）
 ├─ atlas-data.js                  （内嵌图集 base64）
 ├─ ascii-client.js ── renderTo()  ── 逐格绘制 canvas / textArt() 生成 TXT
 └─ app.js （Vue.createApp）
      │  fetch
      ▼
Node HTTP 服务 (src/server/server.js)
 ├─ util.js            路径白名单校验、JSON 响应、MIME、唯一文件名
 ├─ config.js          端口/目录/范围/版本说明（单一数据源）
 ├─ atlas.js ── atlas-data.js     图集解码（启动一次）
 ├─ engine.js ── atlas.js         字符画渲染（导出视频逐帧使用）
 ├─ ffmpeg.js
 │    ├─ findFfmpeg()/findFfprobe()   环境变量 → 项目 ffmpeg → shared → PATH
 │    ├─ probeMedia()                 ffprobe JSON，失败用 `ffmpeg -i` 兜底
 │    ├─ probeEncoder()               实测 1 帧黑画面判断 GPU 编码器真可用
 │    ├─ encoderCandidates()          auto = NVENC → QSV → AMF → CPU
 │    ├─ qualityArgs()                CRF（CPU）/ 码率（显卡）
 │    └─ exportVideo()                解码管道 → 渲染 → 编码管道（异步背压）
 └─ jobs.js                           任务表：进度/取消/结果
```

数据流（播放）：

```
ffmpeg -re -i 源视频 -vf scale=列:行,fps=N -f rawvideo rgb24 pipe:1
        │ 每帧 cols*rows*3 字节
        ▼
server.js /api/frames  ──► 浏览器 fetch 流 ──► 按 X-Xu-Frame-Bytes 切帧
        │                                          │
        └── 响应头告诉前端网格尺寸                  ▼
                                         ascii-client.renderTo(canvas)
```

数据流（导出视频）：

```
ffmpeg 解码(scale→网格)  ──stdout──►  engine.renderGrid()  ──stdin──►  ffmpeg 编码(H.264/HEVC)
        ▲                                                                   │
        └──────── 逐帧计数 / 期望帧数×0.98 校验 / 时长 1.5% 校验 ────────────┘
                                        │
                          临时文件 .名字-ascii-随机码.ext → 原子改名（同名自动 _1）
```

---

## 4. 依赖获取与实际执行过的命令

```
# 1) 检查 Node（本机实测 v24.14.0；要求 >= 18）
node --version

# 2) 语法检查（每个后端脚本）
node --check src/server/server.js
node --check src/server/config.js
node --check src/server/util.js
node --check src/server/atlas.js
node --check src/server/atlas-data.js
node --check src/server/engine.js
node --check src/server/ffmpeg.js
node --check src/server/jobs.js

# 3) 下载 Vue3 运行时到项目内（只需一次；已随项目提供，断网时无需执行）
curl.exe -L -o src/web/vendor/vue.global.prod.js ^
  https://registry.npmmirror.com/vue/3.5.13/files/dist/vue.global.prod.js

# 4) 构建（生成 src/public、检查关键产物、准备运行目录）
powershell -ExecutionPolicy Bypass -File .\build.ps1

# 5) 启动（前台运行，Ctrl+C 结束）
powershell -ExecutionPolicy Bypass -File .\start.ps1
# 等价：node src\server\server.js
```

ffmpeg 获取（三选一，服务按优先级自动查找）：

1. 环境变量：`set XU_FFMPEG=D:\ffmpeg\bin`（或直接指向 `ffmpeg.exe`）；
2. 随包：`build.ps1 -CopyFfmpeg` 把 `shared/ffmpeg/bin` 复制到本项目 `ffmpeg/`；
3. 系统 PATH：`where ffmpeg` 能找到即可。

---

## 5. 项目特点与配置

* **零第三方依赖**：后端只用 `http/fs/path/child_process/stream/events/url/crypto`；
  前端只有一份本地 `vue.global.prod.js`，没有任何 CDN、外链字体或图标。
* **断网可用**：`index.html` 所有 `<script>`/`<link>` 都是相对路径。
* **单页交互**：画布 + 控制面板 + 状态栏，快捷键 `空格`（播放/暂停）、`Ctrl+O`（打开）、
  `Ctrl+S`（保存 PNG）、`Ctrl+T`（导出 TXT）、`Ctrl+E`（导出视频）。
* **端口**：`0.0.0.0:17322`（SPEC 要求），可用环境变量 `XU_PORT` 覆盖（默认值即 17322）。
* **白名单目录**：
    - `node-web-vue/uploads`、`node-web-vue/media`、`node-web-vue/output`、
      仓库内 `测试视频图片`（验证用素材）；
    - 需要追加时设置 `XU_MEDIA_DIRS="D:\素材1;E:\素材2"`（分号分隔）。
* **输出目录固定**：导出产物只能落在 `node-web-vue/output/`，下载接口只接受任务号，不接受任意路径。

### HTTP 接口

| 方法   | 路径                                      | 说明                                     |
|------|-----------------------------------------|----------------------------------------|
| GET  | `/`                                     | 单页界面（优先 `src/public`，未构建时回退 `src/web`） |
| GET  | `/api/version`                          | 应用名、版本说明、范围常量、图集摘要、ffmpeg 状态           |
| GET  | `/api/health`                           | 健康检查                                   |
| GET  | `/api/list`                             | 白名单目录下的媒体文件清单                          |
| POST | `/api/upload?name=xxx.mp4`              | 原始二进制请求体上传（限 2 GB，文件名自动净化/去重）          |
| GET  | `/api/probe?path=&columns=`             | 宽高/时长/音轨/字符行数/输出像素尺寸                   |
| GET  | `/api/frames?path=&columns=&fps=&seek=` | 常驻帧流（原始 RGB 网格帧）                       |
| GET  | `/api/media?path=`                      | 原文件流，支持 `Range`（206）                   |
| POST | `/api/export`                           | 创建导出任务，立即返回任务号                         |
| GET  | `/api/export/status?id=`                | 进度/状态/产物名/错误详情                         |
| POST | `/api/export/cancel?id=`                | 取消导出（杀子进程 + 删临时文件）                     |
| GET  | `/api/export/list`                      | 最近导出记录（最多 50 条）                        |
| GET  | `/api/download?job=`                    | 下载本任务的产物（只读任务记录里的路径）                   |

`/api/frames` 响应头：`X-Xu-Cols`、`X-Xu-Rows`、`X-Xu-Fps`、`X-Xu-Frame-Bytes`、`X-Xu-Duration`；
响应体是连续的定长帧（每帧 `cols*rows*3` 字节，rgb24）。

---

## 6. 渲染算法（与 SPEC 第 2 节逐条对齐）

1. 图集：95 个可打印 ASCII（32~126），等宽粗体 6× 超采样后缩到 4×8；
   alpha 均值即墨量 `coverage`，按 coverage 升序排列。
2. 查找表：`target = min(luma/255, 0.82)`，取 `coverage <= target` 的最后一个字符。
3. 亮度：`luma = (0.2126R + 0.7152G + 0.0722B)/255`（Rec.709）。
4. 行数：`rows = round(cols * srcH * 4 / (srcW * 8))`，至少 1 行。
5. 每格：
    - `wantFg = min(1, luma + 0.26)`，`fg = scaleColor(src, wantFg)`（保持色相，超 255 等比压回）；
    - 填充：`bgY = clamp((luma - coverage*fgY)/(1-coverage), 0, 1)`，`bg = scaleColor(src, bgY)`；
      不填充：`bg = 黑`；
    - 用 4×8 alpha 蒙版在 `bg→fg` 间线性插值，输出不透明像素。
6. 输出位图 `cols*4 × rows*8`；视频帧缩放统一用平滑采样（lanczos 用于解码，bilinear 用于预览）。

**跨版本一致性实测**（同一帧 120×34 网格，与 `python-tk/src/xu_ascii.py` 比对）：

* TXT 字符画：sha256 完全相同（字符选择 100% 一致）；
* 像素：98.6% 通道完全相同，其余最多差 1 级灰度（float32 与 double 的取整差异，肉眼不可见）；
* 前端 `ascii-client.js` 与后端 `engine.js`：**0 个通道差异**（逐像素完全一致）。

---

## 7. 长视频截断 bug 的修复（SPEC 第 3 节，逐条落实）

| 规范要求        | 实现位置与做法                                                    |
|-------------|------------------------------------------------------------|
| 音频不能决定截断    | 编码参数固定追加 `-af apad` + `-shortest`，音频补静音到视频结束               |
| 帧数校验        | 逐帧计数，`实际帧数 < 期望帧数(时长×fps) × 0.98` → 报「导出中断」，删除临时文件         |
| 时长二次校验      | 产物用 ffprobe 读时长，与 `帧数/fps` 及源视频时长比对，容差 **1.5%**（且至少 0.5 s） |
| 临时文件 + 原子改名 | 先写同目录 `.名字-ascii-随机码.ext`，全部校验通过才 `rename` 到正式名            |
| 同名不覆盖       | 目标存在时自动 `_1`、`_2`…（`util.uniquePath`）                      |
| 背压 / 管道错误   | 解码用异步迭代读取，编码 `write` 返回 false 时等 `drain`；管道破裂立即失败并清理       |
| 64 位帧计数     | 用 JS `Number`（安全整数 2^53），远超任何视频帧数                          |
| 流式处理        | 逐帧渲染，不缓存整段视频，长视频内存恒定                                       |
| 取消          | 置取消标志 + 立刻 `kill` 两个子进程 + 删除临时文件，状态显示「已取消」                 |

导出参数（`POST /api/export`）：`path`、`name`、`columns`、`fps`、`encoder`
（`auto|cpu|nvenc|qsv|amf`）、`hevc`、`matroska`、`quality`（0/1/2）、`fill`、`audio`。

---

## 8. 安全设计

* **白名单**：所有 `path` 参数都经过 `util.assertAllowedPath()`：
  解析成绝对路径 → `path.relative` 判断是否在允许目录内 → 必须存在且是文件；
  `?path=C:\Windows\win.ini` 直接返回 **403**（已实测）。
* **路径穿越**：静态文件同样做包含性检查，`../../etc/passwd` 一律 403。
* **上传**：文件名 `basename` + 非法字符替换 + 扩展名白名单 + 同名自动序号 + 2 GB 上限。
* **下载**：只接受任务号，路径来自任务记录并再次确认位于 `output/` 内。
* **输出隔离**：导出目录固定 `output/`，用户无法指定任意写盘路径。

---

## 9. 目标机器零依赖运行验证

目标机器只需要 **Node.js 18+**（不需要 npm install，也不需要系统 ffmpeg）：

```
# 1) 复制整个 node-web-vue 目录到目标机器（可带 ffmpeg/ 子目录）
# 2) 断网状态下启动
node src\server\server.js

# 3) 另开一个窗口验证
curl http://127.0.0.1:17322/api/health
curl -o NUL -w "%{http_code}" http://127.0.0.1:17322/
# 浏览器打开 http://127.0.0.1:17322/ ，页面标题、控制面板、状态栏“徐某”均正常即通过
```

本次实际验证的命令与结果（摘要）：

```
$ node --check  (全部 server/*.js)                     → 全部 OK
$ powershell -File .\build.ps1                          → 产物 6 个文件（含 vendor/vue.global.prod.js 157,924 B）
$ curl http://127.0.0.1:17322/                          → HTTP 200，14,805 B
$ curl /api/version                                     → ok=true，ffmpeg 已定位
$ curl "/api/probe?path=…\世界很温柔—《龙族》上杉绘梨衣~1.mp4"
   → 1920×1080，30 s，有音轨，300 列 → 84 行 → 输出 1200×672
$ curl "/api/probe?path=C:\Windows\win.ini"             → HTTP 403（白名单拦截）
$ POST /api/export（4 s 视频 + 1 s 音频，120 列 24 fps）  → 96/96 帧，编码器 h264_nvenc
   ffprobe 产物：h264 480×272，video 4.000000 s，audio 3.993991 s，nb_frames=96
   （音频被 apad 补到 4 s：证明“短音频不再截断视频”）
$ 同名再次导出                                           → 生成 short_audio_4s-ascii_1.mp4（原文件保留）
$ POST /api/export（HEVC + MKV + 关闭音频，CPU）          → libx265，320×184，4.000000 s，无音轨
$ /api/frames?columns=40&fps=2                          → 头 40 列/11 行/1320 B/帧，收到 3 个完整帧
$ /api/media + Range: bytes=100-199                     → HTTP 206，Content-Range bytes 100-199/38781
$ POST /api/upload?name=上传测试.mp4                    → ok=true，落 uploads/，探测正常
$ 无头 Chrome 打开首页                                   → 页面完整渲染，无 {{ }} 残留，状态栏含“徐某”
$ 前端/后端渲染比对（120×34 网格）                        → 0 个通道差异；TXT 完全一致
```

---

## 10. 常见问题（FAQ）

**Q1：页面提示"未找到 ffmpeg"，播放和导出都不可用？**
A：把 `ffmpeg.exe`（最好连同 `ffprobe.exe`）放到 `node-web-vue/ffmpeg/`，或设置
`XU_FFMPEG=D:\ffmpeg\bin` 后重启服务。`/api/version` 会显示当前实际使用的路径。

**Q2：导出很慢？**
A：导出是"解码 → CPU 逐像素渲染 → 编码"三段式，1080p 长视频建议先用较小列数
（如 160~300）。显卡编码（NVENC/QSV/AMF）只加速编码段，渲染段仍是 CPU。

**Q3：提示"导出中断：只得到 N 帧，期望约 M 帧"？**
A：这是长视频修复的防线之一——说明解码提前结束（源文件损坏、磁盘读错误、
或 ffmpeg 被杀）。程序会删除临时文件、不覆盖已有同名文件，请检查源文件后重试。

**Q4：导出完成但提示"时长异常/明显短于源视频"？**
A：产物与源时长偏差超过 1.5% 即判失败（残缺文件会被删除）。常见原因是编码器
收尾时被中断（磁盘满、进程被杀），换成 CPU 编码或换输出盘再试。

**Q5：为什么导出后文件名多了 `_1`？**
A：按 SPEC 要求"绝不覆盖"，同名目标已存在时自动追加 `_1`、`_2`…，原文件保留。

**Q6：GPU 编码选项选了 NVENC，但日志显示用了 libx264？**
A：`probeEncoder()` 会先实测编码器（编码 1 帧黑画面），显卡驱动/硬件不支持时自动
回退 CPU，任务快照里的 `encoder` 字段就是最终真正使用的编码器。

**Q7：端口 17322 被占用？**
A：用 `XU_PORT` 换端口：`set XU_PORT=18000 & node src\server\server.js`（SPEC 默认仍为 17322）。

**Q8：没有网络怎么准备 Vue3 运行时？**
A：`src/web/vendor/vue.global.prod.js` 已随项目提供（vue 3.5.13，157,924 字节），
`build.ps1` 会校验它存在，不需要任何下载。

**Q9：播放时画面比例不对/被拉伸？**
A：行数由 `row_count` 按源视频宽高比自动换算，字符格固定 4×8；如果源视频带旋转
元数据（手机竖拍），后端已按 90/270 度交换宽高，重新打开文件即可生效。
