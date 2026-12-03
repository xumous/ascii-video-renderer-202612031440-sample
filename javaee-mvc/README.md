# 徐某 ASCII 字符视频渲染器 —— Java EE Servlet 版（javaee-mvc）

把视频/图片实时转换成**彩色 ASCII 字符画**的网页版程序：服务端用随项目分发的 ffmpeg 解码、
渲染算法与 Qt / Python / Java Swing 等版本**逐像素一致**，浏览器用内嵌图集在 Canvas 上逐格绘制，
并支持把整段视频导出成 H.264/HEVC 的字符视频。

- 技术栈：**Java 19 + Servlet 4.0（Tomcat 9）+ 自研轻量模板引擎**
- **全项目没有任何 `.jsp` 文件**（视图是 `templates/*.html`，由 Servlet 渲染后输出）
- 监听 **`0.0.0.0:17325`**，部署形态为 WAR / exploded 目录
- 署名：**徐某**

---

## 1. 功能一览

| 分类     | 功能                                                                                                                  |
|--------|---------------------------------------------------------------------------------------------------------------------|
| 打开     | 上传文件（`multipart`，存 `uploads/`）、填写项目内本地路径、从“项目内媒体”下拉框选择；图片/视频自动识别                                                    |
| 探测     | ffprobe 读取分辨率、时长、音轨、旋转角；没有 ffprobe 时用 `ffmpeg -i` 文本兜底                                                              |
| 播放     | 播放 / 暂停 / 停止；服务端 ffmpeg `-re` 按原速解码，前端按帧率轮询最新帧；声音由浏览器 `<audio>` 播放（`/media` 支持 Range）                               |
| 参数     | 列数 10~800（默认 300）、帧率 1~60（默认 24）、音量 0~100（默认 50）、背景颜色填充开关                                                           |
| 显示     | Canvas 逐格绘制，字符格固定 4×8 像素，行数按原宽高比换算；画布等比最大填充；状态栏显示 `列×行 · 输出尺寸 · 徐某`                                                 |
| 保存     | 当前画面保存 **PNG**（Canvas 原生分辨率，前端直接下载）、导出 **TXT** 字符画（前端用同一份图集生成）                                                      |
| 导出视频   | H.264 / HEVC、MP4 / MKV、帧率、列数、质量三档、GPU 加速（NVENC / QSV / AMF，实测失败自动回退 CPU）、保留音频、背景填充；进度条 + 取消 + 下载                    |
| 长视频修复  | `-af apad` + `-shortest`、帧数 ≥ 期望×98% 校验、ffprobe 时长 1.5% 校验、临时文件原子改名、同名自动 `_1` 绝不覆盖                                  |
| ffmpeg | 环境变量 `XU_FFMPEG` → 页面记住的路径 → `javaee-mvc/ffmpeg` → `shared/ffmpeg/bin` → PATH → 常见安装目录；页面可手动指定并校验 `ffmpeg -version` |
| 安全     | 媒体白名单（项目目录 / `uploads` / `output` / `测试视频图片`）+ 真实路径前缀校验 + 扩展名白名单，禁止路径穿越                                             |

---

## 2. 目录结构

```
javaee-mvc/
  src/xu/web/                 全部 Java 源码（包名 xu.web，16 个文件）
    AtlasData.java            内嵌图集数据（由 shared 的 3391 字节 blob 生成）
    XuMouAsciiEngine.java     字符画渲染引擎（亮度/查表/前景背景/蒙版插值/重采样）
    FFmpegTools.java          ffmpeg 定位、探测、编码器实测、命令行生成
    VideoExporter.java        字符视频导出（流式管道 + 全部完整性校验）
    PlaybackSession.java      网页播放会话（ffmpeg 解码线程 + 最新帧快照）
    ExportJob.java            单次导出任务（状态/进度/取消/结果）
    ExportManager.java        导出任务表（并发上限、过期清理、停止时收尾）
    MediaLibrary.java         媒体白名单、路径校验、媒体列表
    WebConfig.java            项目根/output/uploads/runtime 目录约定
    TemplateEngine.java       轻量模板引擎（`${var}` / `${var:raw}` / `${#if}` 子集）
    Json.java                 极简 JSON 构造器（不引第三方库）
    HomeServlet.java          首页控制器（渲染 templates/index.html）
    ApiServlet.java           统一 API（探测/取帧/TXT/播放/导出/上传/ffmpeg）
    MediaServlet.java         媒体流（Range 分段，供 `<audio>` 使用）
    AppListener.java          启动建目录、停止杀子进程
  web/
    WEB-INF/web.xml           部署描述符（Servlet 映射、multipart、MIME）
    templates/index.html      主界面模板（唯一页面，无 JSP）
    static/app.js             前端：图集解码、Canvas 绘制、播放轮询、导出任务
    static/style.css          深色界面样式
  runtime/
    tomcat/                   Tomcat 9.0.109（下载到项目内，端口由 start.ps1 配置）
  build.ps1                   一键构建（javac → webapp → WAR → 部署 → 自检）
  start.ps1                   启动 / 后台启动 / 停止（`-Background` / `-Stop`）
  dist/xu-ascii-javaee.war    构建产物（WAR）
  output/                     导出视频固定输出目录
  uploads/                    网页上传的媒体目录
```

### 模块调用关系

```
浏览器 index.html + app.js
   │  ① 上传/路径/下拉选择
   ▼
ApiServlet ──► MediaLibrary（白名单校验） ──► FFmpegTools（探测/单帧解码）
   │                                      └─► PlaybackSession（-re 解码线程，取最新帧）
   │  ② 导出
   ▼
ExportManager ──► ExportJob（后台线程 + 进度字段 + 取消标志）
                        │
                        ▼
                  VideoExporter ──► ffmpeg 解码进程 → XuMouAsciiEngine.renderGrid → ffmpeg 编码进程
                        │                                      │
                        └── 帧数校验 / ffprobe 时长校验 / 原子改名 / 同名 _1

PlaybackSession / ApiServlet 的网格字节 ──► 浏览器 Canvas（AtlasData 图集逐格绘制）
```

---

## 3. 渲染算法（与 Qt 原版 / Python 版一致）

1. 图集：95 个可打印 ASCII（32~126），每个字符栅格化成 **4×8 alpha 蒙版**（3040 字节），
   后接 95 字节字符顺序表与 256 字节亮度查找表，共 **3391 字节**，内嵌在 `AtlasData.java`。
2. 亮度：`luma = (0.2126R + 0.7152G + 0.0722B) / 255`（Rec.709，与 `QColor::luminance` 相同）。
3. 行数：`rows = round(cols × srcH × 4 / (srcW × 8))`，最少 1 行 → 画面比例不变。
4. 每格：`wantFg = min(1, luma + 0.26)`；前景 `scaleColor(src, wantFg)`（保色相缩放，峰值超 255 等比压回）；
   背景填充时 `bgY = clamp((luma - cov×fgY)/(1-cov), 0, 1)`，否则纯黑；
   最后用该字符的 4×8 蒙版在 `bg → fg` 之间线性插值，输出不透明 RGB。
5. 输出位图：`cols×4 × rows×8`；缩到网格时用三角/面积平均重采样（服务端 `flags=bilinear`，
   与 Pillow BILINEAR / Qt SmoothTransformation 视觉等价）。
6. 前端 `app.js` 里用同一份图集、同一套公式逐格绘制，所以“预览看到的”和“导出的”一致。

---

## 4. 长视频导出修复（SPEC 第 3 节，强制项）

| 要求                                               | 实现位置                              |
|--------------------------------------------------|-----------------------------------|
| 音频 `-af apad` + `-shortest`，由**视频**决定长度          | `VideoExporter.encoderCommand`    |
| 逐帧计数（64 位），结束校验 `实际帧数 ≥ 期望×0.98`，不足报“导出中断”并删临时文件 | `VideoExporter.export`            |
| 全部写临时文件（`.名字-ascii-随机码.mp4`），成功后才**原子改名**        | `VideoExporter.moveAtomically`    |
| 同名自动 `_1/_2…`，绝不覆盖                               | `VideoExporter.uniqueOutput`      |
| ffprobe 二次校验产物时长，容差 `max(0.5s, 1.5%)`            | `VideoExporter.export` 第 4 步      |
| 背压写管道、BrokenPipe 捕获、异常杀两个子进程并清理                  | `VideoExporter.export`            |
| 取消：杀进程 + 删临时文件（Windows 句柄延迟用退避重试，绝不留半成品）         | `VideoExporter.kill/cleanupFiles` |
| 逐帧流式处理，不缓存整段视频                                   | 解码 → 渲染 → 编码 三段流水线                |

---

## 5. 依赖获取与构建

### 5.1 JDK 与 Tomcat

- JDK：`C:\Java2025\jdk-19.0.2`（脚本里写死该路径，无需配置 `JAVA_HOME`）
- Tomcat 9（本项目实测版本 **9.0.109**，已下载到 `javaee-mvc/runtime/tomcat/`）：

```powershell
# 下载（archive.apache.org 官方归档，13.6 MB）
curl.exe -L -o javaee-mvc\runtime\apache-tomcat-9.0.109.zip `
  https://archive.apache.org/dist/tomcat/tomcat-9/v9.0.109/bin/apache-tomcat-9.0.109.zip
# 解压到 runtime/tomcat
Expand-Archive javaee-mvc\runtime\apache-tomcat-9.0.109.zip javaee-mvc\runtime\tomcat-tmp -Force
Move-Item javaee-mvc\runtime\tomcat-tmp\apache-tomcat-9.0.109 javaee-mvc\runtime\tomcat
```

> 编译期唯一依赖是 Tomcat 自带的 `runtime/tomcat/lib/servlet-api.jar`，**没有 Maven、没有第三方 jar**。

### 5.2 ffmpeg

随项目分发的是 `shared/ffmpeg/bin/ffmpeg.exe`（ffmpeg 2026-02-15 gyan.dev full build）与 ffprobe。
`start.ps1` 会把它写入环境变量 `XU_FFMPEG`，`FFmpegTools` 的定位顺序里也包含
`javaee-mvc/ffmpeg`、`shared/ffmpeg/bin`、`FFmpeg-n9.0.2/bin`、PATH 等位置。

### 5.3 一键构建（实际执行过的命令）

```powershell
cd javaee-mvc
powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1
```

构建脚本做 6 件事：编译 16 个 java 文件 → 组装 exploded webapp → 打 WAR →
部署到 `runtime/tomcat/webapps/xu` → 校验无 `.jsp` → 校验图集 3391 字节。

---

## 6. 启动与访问

```powershell
cd javaee-mvc
# 前台运行（Ctrl+C 停止）
powershell -NoProfile -ExecutionPolicy Bypass -File .\start.ps1
# 后台运行
powershell -NoProfile -ExecutionPolicy Bypass -File .\start.ps1 -Background
# 停止
powershell -NoProfile -ExecutionPolicy Bypass -File .\start.ps1 -Stop
```

访问：`http://127.0.0.1:17325/xu/`（局域网用本机 IP）。
`start.ps1` 会把 `conf/server.xml` 的 HTTP 连接器改成 `address="0.0.0.0" port="17325"`，
关闭端口改成 `17326`，避免与其它 Tomcat 冲突。

---

## 7. HTTP 接口

| 方法   | 路径                                         | 说明                                                 |
|------|--------------------------------------------|----------------------------------------------------|
| GET  | `/xu/`                                     | 首页（模板渲染，内嵌图集 base64）                               |
| GET  | `/xu/api/status`                           | 版本、ffmpeg 路径/版本、项目根、输出目录                           |
| GET  | `/xu/api/list`                             | 白名单内媒体文件列表（JSON）                                   |
| GET  | `/xu/api/probe?path=&columns=`             | 探测媒体信息（宽高/时长/音轨/行数/输出尺寸）                           |
| GET  | `/xu/api/grid?path=&columns=&time=`        | 单帧 RGB24 网格（二进制，尺寸信息在响应头）                          |
| GET  | `/xu/api/text?path=&columns=&time=`        | 单帧 TXT 字符画（UTF-8 附件下载）                             |
| POST | `/xu/api/upload`                           | 上传媒体（multipart，字段名 `file`，重名自动 `_1`）               |
| POST | `/xu/api/play/start`                       | 开始播放（path/columns/fps/volume/time）                 |
| GET  | `/xu/api/play/frame`                       | 最新帧网格（`X-Seq`/`X-Frames`/`X-Position`/`X-Playing`） |
| GET  | `/xu/api/play/pause` / `/xu/api/play/stop` | 暂停（返回位置）/ 停止                                       |
| POST | `/xu/api/export/start`                     | 提交导出任务，返回任务号                                       |
| GET  | `/xu/api/export/status?id=`                | 查询进度（status/current/total/percent/message/file）    |
| POST | `/xu/api/export/cancel?id=`                | 取消任务（杀进程 + 清理临时文件）                                 |
| GET  | `/xu/api/export/download?id=`              | 下载导出视频（只允许 output 目录）                              |
| POST | `/xu/api/ffmpeg`                           | 手动指定 ffmpeg 路径（校验 `-version` 后记住）                  |
| GET  | `/xu/media?path=`                          | 媒体流（支持 Range，供 `<audio>` 播放原声）                     |

---

## 8. 安全边界

- 只允许访问：`javaee-mvc/`（含 `uploads`、`output`）与 `<task6_3 根>/测试视频图片`；
- 相对路径先按项目根解析、再按任务根解析，随后统一 `toRealPath()` 并做**前缀比较**，
  `../` 与符号链接都无法逃逸；
- 扩展名白名单：视频 `mp4/avi/mkv/mov/wmv/flv/webm/m4v/mpg/mpeg/ts`，图片 `bmp/png/jpg/jpeg/gif/webp`；
- 下载接口只接受 `output` 目录里的文件名，且再次做真实路径校验；
- 导出文件名会清洗 Windows 非法字符并限制 80 字符，扩展名由封装格式决定；
- 所有错误都以中文 JSON `{"ok":false,"error":"…"}` 返回，不泄露堆栈。

---

## 9. 实测记录（本机实际执行的验证）

| 验证项             | 命令 / 结果                                                                                                                                                     |
|-----------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------|
| 编译              | `javac -encoding UTF-8 -d build\classes -cp runtime\tomcat\lib\servlet-api.jar @sources.txt` → **16 个源文件编译成功**                                              |
| WAR             | `jar --create --file dist\xu-ascii-javaee.war -C build\webapp .` → **88.9 KB（91,050 字节）**                                                                   |
| 启动              | `start.ps1 -Background` → `0.0.0.0:17325`，`http://127.0.0.1:17325/xu/` 返回 **HTTP 200**                                                                      |
| 首页              | 含标题、图集（base64 4524 字符）、ffmpeg 状态、39 个媒体选项                                                                                                                   |
| probe           | `GET /api/probe?path=测试视频图片/世界很温柔—《龙族》上杉绘梨衣~1.mp4&columns=300` → `1920×1080, 30.000s, hasAudio=true, rows=84, out=1200×672`                                 |
| 前端绘制            | 无头 Chrome 打开页面 → 300 列时 Canvas 1200×672、非黑像素 714176；切到 60 列后字符笔画清晰可见；播放 1.6s 画面哈希变化；暂停位置 1.96s；关闭背景填充后非黑像素降为 507509                                         |
| 4 秒视频 + 1 秒音频导出 | 输入 `uploads/test4s.mp4`（video 4.000s / audio 1.000s），导出 `test4s_export.mp4` → **96 帧**，ffprobe `format duration=4.000000`，**未被 1 秒音轨截断**（音频被 apad 补到 3.99s） |
| 同名导出            | 再次同名导出 → 生成 `test4s_export_1.mp4`，原文件仍在，**绝不覆盖**                                                                                                            |
| GPU 回退          | `encoder=auto` → 实测选用 `h264_nvenc`；`encoder=cpu` → `libx264`；候选顺序 NVENC→QSV→AMF→CPU，失败自动回退                                                                  |
| HEVC/MKV        | `codec=hevc&format=mkv` → `libx265`，ffprobe `codec_name=hevc`、`format_name=matroska`、duration 4.017s                                                        |
| 取消              | 30 秒视频导出 3 秒后取消 → 状态 `cancelled`，`output` 目录**无残留临时文件**（退避删除生效）                                                                                             |
| 路径穿越            | `path=C:\Windows\win.ini` → `{"ok":false,"error":"拒绝访问：只允许项目目录、uploads、output 内的媒体文件"}`                                                                     |
| 无 JSP           | `build.ps1` 自检 + 手工 `Get-ChildItem -Recurse -Filter *.jsp` → **0 个**                                                                                        |
| 关闭              | `start.ps1 -Stop` 正常停止 Tomcat                                                                                                                               |

---

## 10. 常见问题（FAQ）

**Q1：首页提示“ffmpeg：未找到”，导出报“未找到 ffmpeg”？**
把 `ffmpeg.exe` / `ffprobe.exe` 放进 `javaee-mvc/ffmpeg/`（或保持 `shared/ffmpeg/bin` 原样），
或在页面底部“ffmpeg”输入框填写 `ffmpeg.exe` 绝对路径点“指定”——服务端会执行
`ffmpeg -version` 校验，成功后写入 `runtime/ffmpeg-path.txt`，重启 Tomcat 仍有效。

**Q2：端口 17325 被占用？**
`start.ps1` 每次启动都会把 `server.xml` 改成 `0.0.0.0:17325`；若端口被别的程序占用，
先结束占用进程（`netstat -ano | findstr 17325`），再重新启动。关闭端口用 17326。

**Q3：上传时报“临时上传路径无效”？**
`web.xml` 的 `multipart-config` 已去掉自定义 `location`，改用容器默认临时目录；
如果仍报错，检查 `runtime/tomcat/work` 是否可写。

**Q4：导出的视频比源视频短？**
本版本强制校验：帧数不足期望的 98% 会报“导出中断”，产物时长误差超过 1.5% 会报“导出结果时长异常”，
两种情况都会删除临时文件、**绝不提示完成**。若真遇到，请把 ffmpeg 升级到与项目自带版本一致。

**Q5：为什么导出目录里出现了 `_1` 后缀？**
目标文件已存在时程序自动改用 `名字_1.mp4`，这是“绝不覆盖同名文件”的设计；
默认输出名为 `源文件名_ascii`。

**Q6：为什么找不到 JSP？**
本版本要求纯 Servlet + 模板渲染：视图在 `web/templates/*.html`，由 `TemplateEngine` 渲染 `HomeServlet`
输出；构建脚本会扫描整个工程，发现 `.jsp` 直接构建失败。

**Q7：视频没有声音？**
浏览器播放声音走 `/media` 的 `<audio>`；如果源视频没有音轨（probe `hasAudio=false`）则无声，
导出时“保留音频”也会自动忽略。部分浏览器不支持 MKV 里的 AAC 音轨，改用 MP4 源文件即可。

**Q8：中文路径/文件名乱码？**
Servlet 里统一 `request.setCharacterEncoding("UTF-8")`，页面以 UTF-8 输出；
用 curl 测试时请用 `[uri]::EscapeDataString(...)` 先把中文百分号编码，否则会被控制台代码页破坏。

---

## 11. 版本与署名

- 版本名：`V6 字符视频·Java EE Servlet·视频/TXT导出`
- 图集与算法与其它 22 个版本共用 `shared/atlas_base64.txt`（3391 字节），跨平台逐像素一致
- 程序署名：**徐某**
