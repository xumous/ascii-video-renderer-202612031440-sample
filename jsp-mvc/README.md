# 徐某 ASCII 字符视频渲染器 · JSP + Servlet MVC 网页版

> 项目署名：**徐某**。本目录是 task6_3「徐某 ASCII 字符视频播放/导出器」的 **JSP + Servlet MVC** 重写版，
> 与 python-tk / qt-cpp / c-win32 / csharp-winforms 等版本共用同一套图集与渲染算法，
> 逐像素一致；部署形态为 **WAR / exploded 目录**，监听 **`0.0.0.0:17324`**。

---

## 1. 功能总览

| 分类      | 能力                                                                                                   |
|---------|------------------------------------------------------------------------------------------------------|
| 打开媒体    | 浏览器上传（mp4/avi/mkv/mov/wmv/flv/webm/m4v + bmp/png/jpg/gif/webp）；或直接填项目内路径（免上传，大文件友好）                  |
| 播放      | 播放 / 暂停 / 停止，快捷键 空格 = 播放暂停、Esc = 停止；音量 0~100；循环由浏览器原生控制条负责                                           |
| 渲染      | Canvas 前端逐格绘制彩色字符画；列数 10~800（默认 300）；帧率 1~60（默认 24）；字符格固定 4×8 px，画面比例不变                              |
| 背景填充    | 开 = 每个字符格用同色暗光补齐底色；关 = 纯黑底只显示彩色笔画                                                                    |
| 导出图片/文本 | 保存 PNG（服务端渲染，原始分辨率）、导出 TXT 字符画（同一套算法）                                                                |
| 导出视频    | H.264/HEVC、MP4/MKV、帧率/列数/质量三档、GPU 加速（NVENC/QSV/AMF，失败自动回退 libx264/libx265）、是否保留音频、背景填充；进度条 + 取消 + 下载 |
| 长视频修复   | `-af apad` + `-shortest`（由视频帧数决定收尾）、帧数校验（≥期望×98%）、时长校验（容差 1.5%）、临时文件 + 原子改名、同名自动 `_1` 绝不覆盖           |
| 安全      | 路径白名单（项目根 / uploads / output / shared）、扩展名白名单、路径穿越拦截、下载只允许 output 目录                                 |

---

## 2. 模块逻辑与调用关系

### 2.1 分层结构（MVC）

```
                 ┌──────────────────────── 浏览器 ────────────────────────┐
                 │ player.jsp  ← Canvas 逐格绘制（js/xu-ascii.js + atlas.js）│
                 │   ↑ /media（Range 视频流）      ↓ fetch JSON / 下载       │
                 └───────────────────────────┬──────────────────────────────┘
                                             │ HTTP
      ┌──────────────────────────────────────▼──────────────────────────────────────┐
      │ Filter：EncodingFilter（UTF-8） → SecurityFilter（穿越/危险方法拦截）          │
      ├─────────────────────────────────────────────────────────────────────────────┤
      │ Servlet（控制器）                                                             │
      │  IndexServlet "/"        PlayerServlet "/player"     UploadServlet "/upload"  │
      │  OpenServlet "/open"     ProbeServlet "/api/probe"   MediaServlet "/media"    │
      │  FrameServlet "/frame.png"  TextServlet "/api/text"  AtlasServlet "/atlas.js" │
      │  ExportServlet "/export"   ExportStatusServlet "/api/export/status"           │
      │  ExportCancelServlet "/api/export/cancel"  DownloadServlet "/download"        │
      │  JobsServlet "/jobs"  AboutServlet "/about"  HelpServlet "/help"              │
      ├─────────────────────────────────────────────────────────────────────────────┤
      │ Service / DAO（JavaBean + 单例）                                              │
      │  MediaRegistry（id→媒体记录）   MediaProbe（ffprobe 探测 DAO）                 │
      │  XuMouAsciiEngine（渲染引擎）   XuMouAtlas / AtlasData（图集）                 │
      │  VideoExporter（导出流水线）    ExportService（线程池 + 任务表 + 取消）         │
      │  FfmpegTools（定位/执行/探测编码器/抽帧）  PathGuard（白名单）  Config（路径）   │
      ├─────────────────────────────────────────────────────────────────────────────┤
      │ 视图：index.jsp / player.jsp / export.jsp / jobs.jsp / about.jsp / help.jsp    │
      │       + WEB-INF/views/*.jsp（header、footer、toolbar、control_panel、          │
      │         canvas_panel、status_bar、media_info、export_form、export_progress、   │
      │         job_table、recent_list、form_upload、form_open、env_info、error）       │
      └─────────────────────────────────────────────────────────────────────────────┘
                                             │
                                   本机 ffmpeg / ffprobe
```

### 2.2 关键调用链

1. **打开媒体**：`upload/open` → `PathGuard`（白名单）→ `MediaRegistry.register` → `MediaProbe.probe`
   （ffprobe JSON，失败退回 `ffmpeg -i` 文本解析）→ 302 跳 `/player?id=…`。
2. **实时播放**：`player.jsp` 内 `<video src="/media?id=…">`（`MediaServlet` 支持 Range/206）
   → `js/player.js` 每帧把视频缩到 `cols×rows` 离屏画布 → `getImageData`
   → `js/xu-ascii.js` 用图集渲染成 `cols*4 × rows*8` 像素 → `putImageData` 上屏。
3. **保存 PNG / 导出 TXT**：`/frame.png`、`/api/text` → `FfmpegTools.grabFrame`（`-ss` 快速定位 + `scale` 到网格）
   → `XuMouAsciiEngine.renderGrid/textArtGrid` → `ImageIO` 输出 PNG / UTF-8 文本。
4. **导出视频**：`POST /export` → `ExportConfig` → `ExportService.submit`（线程池，守护线程）
   → `VideoExporter.export`：
   `ffmpeg 解码（rawvideo rgb24 pipe）` → `renderGridRgb` 逐帧 → `ffmpeg 编码（stdin pipe）`
   → 帧数/时长双重校验 → 原子改名 → 任务状态 `DONE`。
   前端 `js/export.js` 每 800ms 轮询 `/api/export/status` 刷新进度；`/api/export/cancel` 取消；
   `/download?job=…` 下载。
5. **图集**：`AtlasData.BASE64`（3391 字节）→ `XuMouAtlas` 解码（Java）/ `AtlasServlet` 输出 JS（浏览器），
   两端使用**同一份数据**，保证跨语言逐像素一致。

---

## 3. 目录结构

```
jsp-mvc/
├─ src/com/xumou/xuascii/                 # 模型 / 引擎 / DAO（无第三方依赖）
│  ├─ AtlasData.java                      # 内嵌 3391 字节图集 base64（与 shared/AtlasData.java 一致）
│  ├─ XuMouAtlas.java                     # 图集解码 + 校验
│  ├─ XuMouAsciiEngine.java               # 渲染算法（照抄 xu_ascii.py）
│  ├─ MediaInfo.java                      # 媒体信息 JavaBean
│  ├─ MediaProbe.java                     # 探测 DAO（ffprobe / ffmpeg -i 双路径）
│  ├─ FfmpegTools.java                    # ffmpeg 定位、执行、编码器实测、抽帧
│  ├─ VideoExporter.java                  # 导出流水线（含长视频修复全部校验）
│  ├─ ExportConfig.java / ExportJob.java  # 导出参数 Bean / 任务状态 Bean
│  ├─ ExportService.java                  # 线程池 + 任务表 + 取消
│  ├─ MediaRegistry.java                  # 媒体 ID 登记表
│  ├─ PathGuard.java                      # 路径白名单与文件名清洗
│  ├─ Config.java                         # 项目根/ffmpeg/输出/白名单配置
│  ├─ Json.java                           # 极简 JSON 解析与生成
│  └─ web/                                # 控制器（Servlet/Filter/Listener）
├─ webapp/                                # Web 资源（视图层）
│  ├─ index.jsp player.jsp export.jsp jobs.jsp about.jsp help.jsp not_found.jsp
│  ├─ WEB-INF/web.xml                     # 路由表（Filter/Servlet/错误页/JSP 编码）
│  ├─ WEB-INF/views/*.jsp                 # 15 个视图片段（header/footer/控制面板…）
│  ├─ css/xu.css  js/xu-ascii.js  js/player.js  js/export.js
├─ build.ps1   start.ps1   stop.ps1        # 构建 / 启动 / 停止
├─ runtime/tomcat/                        # 内嵌 Tomcat 9.0.124（zip 解压，端口改 17324）
├─ dist/xu-ascii.war                      # 构建产物
├─ output/                                # 导出产物（下载只允许读这里）
├─ uploads/                               # 上传文件
├─ logs/                                  # 容器与导出子进程日志
└─ README.md
```

**JSP 文件清单（共 23 个）**：
`index.jsp`、`player.jsp`、`export.jsp`、`jobs.jsp`、`about.jsp`、`help.jsp`、`not_found.jsp`；
`WEB-INF/views/` 下：`header.jsp`、`footer.jsp`、`toolbar.jsp`、`media_info.jsp`、`canvas_panel.jsp`、
`control_panel.jsp`、`status_bar.jsp`、`export_form.jsp`、`export_progress.jsp`、`job_table.jsp`、
`recent_list.jsp`、`form_upload.jsp`、`form_open.jsp`、`env_info.jsp`、`error.jsp`。

---

## 4. 依赖获取与构建（本机实际验证过的命令）

### 4.1 依赖

| 依赖               | 说明 / 获取方式                                                                                                                    |
|------------------|------------------------------------------------------------------------------------------------------------------------------|
| JDK 19           | 本机 `C:\Java2025\jdk-19.0.2`（`javac 19.0.2`）。也可用 `-Jdk` 参数指定别的 JDK 17+                                                        |
| Tomcat 9（zip）    | 已下载到 `runtime/tomcat/`：`https://dlcdn.apache.org/tomcat/tomcat-9/v9.0.124/bin/apache-tomcat-9.0.124.zip`（官方源可用，无需镜像）         |
| ffmpeg / ffprobe | 使用仓库自带 `..\shared\ffmpeg\bin\`（`ffmpeg version 2026-02-15-git-33b215d155-full_build`）。也可放到 `<项目>\ffmpeg\bin\` 或设 `XU_FFMPEG` |
| servlet-api.jar  | 只用 Tomcat 自带 `runtime/tomcat/lib/servlet-api.jar`，**无任何第三方 jar**                                                             |

### 4.2 构建

```powershell
# 在 jsp-mvc 目录下
powershell -ExecutionPolicy Bypass -File .\build.ps1

# 只打包不部署
powershell -ExecutionPolicy Bypass -File .\build.ps1 -Deploy:$false

# 额外把 ffmpeg/ffprobe 打进 WAR（目标机器零依赖，WAR 会到 600MB+）
powershell -ExecutionPolicy Bypass -File .\build.ps1 -BundleFfmpeg
```

`build.ps1` 实际执行的等价命令（便于手工复现）：

```powershell
# 1) 编译（-encoding UTF-8 必加，源码含大量中文注释）
& C:\Java2025\jdk-19.0.2\bin\javac.exe -encoding UTF-8 -source 19 -target 19 -g `
    -cp jsp-mvc\runtime\tomcat\lib\servlet-api.jar `
    -d jsp-mvc\build\webapp\WEB-INF\classes "@jsp-mvc\build\sources.txt"

# 2) 打 WAR
& C:\Java2025\jdk-19.0.2\bin\jar.exe --create --file jsp-mvc\dist\xu-ascii.war -C jsp-mvc\build\webapp .
```

### 4.3 启动 / 停止

```powershell
powershell -ExecutionPolicy Bypass -File .\start.ps1     # 启动并把日志写到 logs\catalina.out
powershell -ExecutionPolicy Bypass -File .\stop.ps1      # 通过 17391 管理端口优雅关闭
```

也可以把 `dist/xu-ascii.war` 直接丢进任意 Tomcat 9 的 `webapps/`（本版本默认按 ROOT 部署，
所以访问 `http://127.0.0.1:17324/` 就是首页）。

---

## 5. 项目特点与配置

* **零第三方依赖**：Servlet API 之外只用 JDK 自带能力（ImageIO、ProcessBuilder、正则）。
* **算法完全照抄参考实现**：`XuMouAsciiEngine` 与 `python-tk/src/xu_ascii.py` 一一对应
  （Rec.709 亮度、`min(luma+0.26,1)` 前景、`clamp((luma-cov*fg)/(1-cov),0,1)` 背景、保色相缩放、`rint` 舍入）。
* **前端本地渲染**：`js/xu-ascii.js` 用 `/atlas.js` 下发的同一份图集在浏览器逐格绘制，
  实时 24fps 不依赖服务端往返。
* **可配置项**：`build.ps1` 生成的 `WEB-INF/xu-config.properties`

  | 键 | 含义 |
                |---|---|
  | `project.root` | 项目根目录（相对路径解析、默认白名单根） |
  | `ffmpeg.dir` | ffmpeg/ffprobe 所在目录 |
  | `upload.dir` | 上传保存目录（默认 `jsp-mvc/uploads`） |
  | `output.dir` | 导出产物目录（默认 `jsp-mvc/output`，下载只允许读这里） |
  | `allow.dirs` | 追加只读白名单目录，`;` 或 `,` 分隔 |

  也可用 `-Dxu.project.root=…` 或环境变量 `XU_PROJECT_ROOT` / `XU_FFMPEG` 覆盖。

---

## 6. 验证记录（本机实跑）

```powershell
# 首页
curl.exe -s -o NUL -w "%{http_code}\n" http://127.0.0.1:17324/                       # 200
# 探测接口（中文路径 + 中文文件名）
curl.exe -s -G --data-urlencode "path=测试视频图片/世界很温柔—《龙族》上杉绘梨衣~1.mp4" `
     http://127.0.0.1:17324/api/probe
# → {"ok":true,"width":1920,"height":1080,"duration":30.0,"hasAudio":true,"columns":300,
#    "rows":84,"outWidth":1200,"outHeight":672,...}
```

导出（4 秒视频 + 1 秒音频，验证“长视频被短音轨截断”的修复）：

```powershell
# 源：视频 4.000s，音频 1.000s（故意让音轨更短）
shared\ffmpeg\bin\ffprobe.exe -v error -show_entries format=duration:stream=codec_type,duration `
    -of default=nw=1 jsp-mvc\uploads\test_4s_v1s.mp4
# codec_type=video duration=4.000000 / codec_type=audio duration=1.000000 / duration=4.000000

# 导出（HTTP）
POST /export  id=<id> name=export_test.mp4 columns=120 fps=12 encoder=cpu codec=h264 quality=1 container=mp4 audio=1 fill=1
# → 状态 DONE，48/48 帧，encoder=libx264
ffprobe jsp-mvc\output\export_test.mp4
# codec_type=video duration=4.000000
# codec_type=audio duration=3.993991   ← apad 把 1 秒音轨补到 4 秒，视频没被截断
# duration=4.000000
```

同名再导一次：`encoder=auto` 实际选中 `h264_nvenc`（GPU 可用），产物自动变成
`export_test_1.mp4`（4.000s），`export_test.mp4` 原文件保留 → **绝不覆盖**。

截断保护：把源文件裁掉 55% 字节（moov 仍在，ffprobe 仍报 4 秒 / 96 帧）后导出：

```
state=FAILED  frames=19/48
error=导出中断：只得到 19 帧，期望约 48 帧（视频未导出完整，已删除残缺文件）
```

取消：导出 30 秒 1080p（300 列）过程中取消 → `state=CANCELLED`，
`output/` 目录**没有**残留 `.xxx-ascii-*.mp4` 临时文件。

前端引擎自检（无浏览器环境，脚本在 `tools/verify-front.js`）：

```powershell
# 先把 /atlas.js 下载到本地，再交给 Node 沙箱执行
curl.exe -s -o build\atlas.js http://127.0.0.1:17324/atlas.js
node tools\verify-front.js build\atlas.js
# 图集 base64 长度 = 4524 / init = true / 字符顺序长度 = 95
# 左半平均 = 39.88  右半平均 = 229.97（灰→暗字符、白→亮字符，分级正确）
# TXT 行数 = 24 首行长度 = 40
```

---

## 7. 目标机器零依赖运行

1. 目标机器安装 **JRE/JDK 17+**（本版本用 19 编译，`-source/-target 19`）；
2. 把 `runtime/tomcat` 整个目录拷过去，或把 `dist/xu-ascii.war` 放进已有 Tomcat 9；
3. **ffmpeg**：要么放在 `<项目>\ffmpeg\bin\ffmpeg.exe`、`ffprobe.exe`，
   要么部署时用 `build.ps1 -BundleFfmpeg`（放进 `WEB-INF/ffmpeg/bin`，代码会自动识别），
   要么设置环境变量 `XU_FFMPEG`；
4. 执行 `start.ps1`，浏览器打开 `http://<机器IP>:17324/`；
5. 首页“运行环境”一栏会显示实际使用的 ffmpeg 版本与路径，确认没有误用系统里的旧版本。

---

## 8. 常见问题（FAQ）

1. **提示“未找到 ffmpeg”** → 按第 7 节放置 ffmpeg；判断顺序为
   `-Dxu.project.root`/`XU_FFMPEG` → `project/ffmpeg/bin` → `shared/ffmpeg/bin` → 常见安装目录 → `PATH`。
2. **导出提示“导出中断：只得到 N 帧”** → 这是长视频保护：帧数 < 期望×0.98 即判失败并删除残缺文件。
   常见原因：磁盘空间不足、源文件损坏、GPU 编码器中途失败（改用“仅 CPU”重试）。
3. **导出时长与源视频差一点点** → 输出长度由视频帧数决定（`apad` + `-shortest`），
   完后再用 ffprobe 复核，容差 1.5% 且至少 0.5 秒，超出即失败并删除文件。
4. **同名文件会不会被覆盖** → 不会。先写 `.名字-ascii-随机码.ext`，成功后 ATOMIC_MOVE；
   目标已存在则自动 `_1`、`_2`…；失败/取消会删临时文件（带重试，避免 Windows 句柄占用残留）。
5. **视频画面空白 / 无法播放** → 浏览器 `<video>` 只支持部分编码（H.264 MP4 最稳）。
   MKV/HEVC/AVI 可能解不出来，但**导出不受影响**（ffmpeg 负责）；需要预览请先转 H.264 MP4。
6. **ID 失效（403）** → 媒体 ID 存在内存里，Tomcat 重启后会清空，重新从首页打开即可。
7. **上传 4GB 以上文件失败** → `@MultipartConfig` 与 `server.xml` 的 `maxPostSize` 已调到 4GB/1GB 级别，
   再大请改用“打开项目内文件”方式（不经过 HTTP 上传）。
8. **JSP 中文乱码** → 已在 `web.xml` 用 `jsp-property-group` 统一 `page-encoding=UTF-8`，
   并用 `EncodingFilter` 设置请求/响应编码；请不要用记事本以 GBK 另存 JSP。

---

## 9. 许可与署名

本项目为学习/自用工具，署名 **徐某**。渲染算法与图集数据在 `shared/` 下与其它语言版本共享，
修改图集会导致所有版本渲染结果不一致，请谨慎。
