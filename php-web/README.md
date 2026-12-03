# 徐某 ASCII 视频渲染器 · PHP 网页版（task6_3 重写）

把视频逐帧转成**彩色 ASCII 字符画**的网页版实现：浏览器里 Canvas 实时播放，
后端 PHP 调本机 ffmpeg 解码/编码，能把整段视频导出成字符画视频，或把当前画面导出成 TXT。

- 端口：`0.0.0.0:17323`（SPEC 第 10 节分配给 php-web 的端口）
- 署名：徐某
- 字体/字符：可打印 ASCII 32~126 共 95 个，字符格固定 **4×8 像素**
- 图集：与其它 22 个版本共用 `shared/ascii_atlas.json`（3391 字节 blob），
  前端 `app.js` 与后端 `XuAtlasData.php` 内嵌的是**同一串 base64**，保证逐像素一致

---

## 1. 快速开始（无需安装 PHP / ffmpeg）

```powershell
# 1) 准备运行时（首次执行会下载 PHP 8.3 NTS x64 到 php-web/runtime/php）
powershell -ExecutionPolicy Bypass -File .\php-web\build.ps1

# 2) 启动服务（前台运行，Ctrl+C 结束）
powershell -ExecutionPolicy Bypass -File .\php-web\start.ps1

# 3) 浏览器打开
#    http://127.0.0.1:17323/
```

ffmpeg 查找顺序：`XU_FFMPEG` 环境变量 → `php-web/ffmpeg` → `shared/ffmpeg` →
项目根 `ffmpeg` → `C:\ffmpeg\bin` → `C:\Program Files\ffmpeg\bin` → `PATH`。
本机已在 `C:\ffmpeg\bin`，页面顶栏会显示 `✓ ffmpeg version …`。

---

## 2. 目录结构

```
php-web/
  public/                  # 文档根（内置服务器 -t 指向这里）
    index.php              # 前台入口：/api/* 走接口，其它输出单页
    router.php             # 内置服务器路由：assets 静态直出，其余交给 index.php
    page.php               # 单页 HTML 骨架（控件 / 画布 / 状态栏 / 版本说明）
    assets/app.js          # 前端逻辑：内嵌图集 + Canvas 逐格渲染 + 接口调用
    assets/style.css       # 黑底等宽风格样式
  src/                     # 全部后端源码
    bootstrap.php          # 引导：自动加载 / 建目录 / 统一异常
    XuConfig.php           # 常量与目录（端口、列数范围、白名单根目录…）
    XuAtlasData.php        # 3391 字节图集 base64（由 shared 数据生成，勿手改）
    XuAtlas.php            # 图集解码（蒙版 / 字符顺序 / 查找表 / 墨量）
    XuAsciiRenderer.php    # ★字符画渲染核心（网格→像素、网格→TXT）
    XuFfmpeg.php           # ffmpeg/ffprobe 定位、命令执行、编码器候选与质量参数
    XuMediaProbe.php       # ffprobe JSON + `ffmpeg -i` 文本兜底探测
    XuPathGuard.php        # 白名单 / 拒绝路径穿越 / 同名序号 / 下载名校验
    XuStore.php            # 状态 JSON 与帧缓存的原子读写
    XuProcess.php          # 后台进程派发（start /B）
    XuPlayer.php           # 播放服务：启动/停止解码 worker、取最新帧
    XuExporter.php         # 导出服务：启动导出任务、TXT 导出、状态查询
    XuHttp.php             # JSON / 二进制帧 / Range 文件输出
    XuApi.php              # 接口路由
    bin/player_worker.php  # 后台解码 worker（-re 实时读帧，写最新帧缓存）
    bin/export_worker.php  # ★后台导出 worker（双管道 + 长视频校验）
  runtime/php/             # 随包 PHP 8.3（build.ps1 下载解压）
  work/                    # 运行时目录：uploads / cache / jobs / logs / media
  output/                  # 导出产物（视频 / TXT），下载只允许读这里
  build.ps1                # 一键准备运行时 + 全量语法检查
  start.ps1                # 启动 0.0.0.0:17323
```

调用关系：

```
浏览器 app.js ──HTTP──> public/index.php ──> XuApi ─┬─ XuPathGuard（路径校验）
                                                    ├─ XuMediaProbe（探测）
                                                    ├─ XuPlayer ──> XuProcess ──> bin/player_worker.php ──> ffmpeg(-re)
                                                    │                └─> work/cache/<token>.frame（最新帧）
                                                    ├─ XuExporter ─> XuProcess ──> bin/export_worker.php
                                                    │                              ├─ ffmpeg 解码(网格 rawvideo)
                                                    │                              ├─ XuAsciiRenderer 渲染
                                                    │                              └─ ffmpeg 编码(H.264/HEVC)
                                                    └─ XuHttp（JSON / 帧二进制 / Range 文件）
```

---

## 3. 功能对照（SPEC 第 1 节基线）

| 功能                       | 实现位置                                                            |
|--------------------------|-----------------------------------------------------------------|
| 打开视频/图片（上传 或 白名单本地路径）    | `XuApi::open` + `app.js#openFile/openPath`                      |
| 实时播放 / 暂停 / 停止（暂停可续播）    | `bin/player_worker.php` + `app.js#startPlay/pausePlay/stopPlay` |
| 帧率 1~60（默认 24）           | `XuConfig` + 解码 `fps=` 滤镜                                       |
| 音量 0~100（默认 50）          | `<audio>` + `app.js` 音量滑块                                       |
| 列数 10~800（默认 300），比例不变   | `XuAsciiRenderer::rowCount`                                     |
| 背景颜色填充开关                 | `renderGrid($fill)` / 前端同款分支                                    |
| 保存当前字符画 PNG              | `app.js#savePng`（Canvas → PNG）                                  |
| 导出当前画面 TXT               | `XuExporter::exportText`                                        |
| 导出整段字符视频                 | `bin/export_worker.php`（H.264/HEVC、MP4/MKV、三档质量、GPU 回退、音频、填充）   |
| 导出进度 + 取消                | `/api/export/status`、`/api/export/cancel`                       |
| 状态栏统计 + 署名               | `app.js#updateStat`（`列×行 · 字符 4×8 px · 输出 W×H · 徐某`）            |
| ffmpeg 自动定位 + ffprobe 兜底 | `XuFfmpeg` / `XuMediaProbe`                                     |

---

## 4. 字符画算法（与 SPEC 第 2 节逐项一致）

前端与后端各实现一份，公式完全相同（后端用于导出视频/TXT，前端用于预览）：

```
luma    = (0.2126R + 0.7152G + 0.0722B) / 255
luma255 = round(0.2126R + 0.7152G + 0.0722B)
idx     = lookup[luma255]                        # 256 项亮度查找表
wantFg  = min(1, luma + 0.26)
fg      = scaleColor(src, wantFg)                # 保色相缩放，峰值超 255 等比压回
cov     = coverage[idx]                          # 字符墨量
bgY     = clamp((luma - cov*wantFg)/(1-cov), 0, 1)
bg      = fill ? scaleColor(src, bgY) : 黑
pixel   = bg + (fg - bg) * mask/255              # 4×8 蒙版逐像素插值，不透明输出
```

后端 `scaleColor` 用**截断**（对齐 Python `astype(uint8)`），
最终插值用四舍五入（PHP `+0.5` 取整 / 前端 `Uint8ClampedArray` 赋值自动舍入）。

---

## 5. 长视频截断修复（SPEC 第 3 节，逐条落地）

| 编号 | 要求                               | 本实现                                                        |
|----|----------------------------------|------------------------------------------------------------|
| 1  | `-af apad` + `-shortest`，由视频决定长度 | `export_worker.php` 编码参数（音频段）                              |
| 2  | 临时文件 + 原子改名 + 同名 `_1`            | `.名字-ascii-随机码.ext` → `XuPathGuard::uniquePath` → `rename` |
| 3  | 帧数 ≥ 期望×0.98 且解码退出码 0            | 逐帧计数（64 位 int）+ `导出中断` 判定                                  |
| 4  | 产物时长复核（容差 1.5%）                  | `XuMediaProbe::durationOf` 与 `frames/fps` 比对               |
| 5  | 背压 + BrokenPipe + 立即清理           | 阻塞 `fwrite` 循环 + `writeAll` 返回 false → 终止双进程               |
| 6  | 64 位帧计数、逐帧流式                     | 只保留一帧缓冲，内存恒定                                               |
| 7  | 取消：杀进程 + 删临时文件                   | 取消标志文件 → worker 收尾写 `cancelled`                            |

任何一条不满足，状态 JSON 的 `state` 一定是 `error`/`cancelled`，**绝不会是 `done`**；
`done` 只会在 `rename` 成功之后写入。

---

## 6. 接口一览（全部 JSON，除帧/下载/Range 外）

| 方法   | 路径                          | 说明                                         |
|------|-----------------------------|--------------------------------------------|
| GET  | `/api/info`                 | 程序信息、ffmpeg 状态、默认值与白名单目录                   |
| GET  | `/api/probe?path=`          | 探测白名单内的媒体                                  |
| POST | `/api/open`                 | `multipart: file=` 上传，或 JSON `{path}` 打开   |
| POST | `/api/player/start`         | `{token,columns,fps,offset}` 启动/续播         |
| POST | `/api/player/pause`         | 暂停并返回 `offset`                             |
| POST | `/api/player/stop`          | 停止（位置归零、清帧缓存）                              |
| GET  | `/api/player/status?token=` | 播放状态                                       |
| GET  | `/api/frame?token=&since=`  | 二进制帧（16 字节头 `XFRM` + RGB），无新帧 204          |
| GET  | `/api/audio?token=`         | 原声（HTTP Range，`<audio>` 播放）                |
| POST | `/api/export/start`         | 创建导出任务（列数/帧率/编码/封装/质量/GPU/音频/填充/文件名）       |
| GET  | `/api/export/status?id=`    | 进度：`state/frames/expected/percent/message` |
| POST | `/api/export/cancel`        | 取消导出                                       |
| POST | `/api/text`                 | 当前画面导出 TXT，返回下载地址与预览                       |
| GET  | `/api/download?file=`       | 下载 `output/` 里的产物（支持 Range）                |

---

## 7. 安全策略

- 媒体白名单：`项目根/测试视频图片` 与 `php-web/work/uploads`（可用环境变量 `XU_MEDIA_ROOTS` 追加，`;` 分隔）；
- 任何路径先拒绝空字节与 `..` 段，再 `realpath` 展开，最后做“根 + 分隔符”前缀比较；
- 前端只持有 12 位十六进制 token，真实路径不出现在浏览器；
- 下载只接受 `output/` 下的**纯文件名**；
- 上传文件名会清洗（去目录、去 Windows 非法字符、限长、重名加序号）；
- 允许的扩展名：视频 `mp4/avi/mkv/mov/wmv/flv/webm/m4v/mpg/mpeg/ts`，图片 `bmp/png/jpg/jpeg/gif/webp`。

---

## 8. 常见问题

**Q1：页面顶栏显示“✗ 未找到 ffmpeg”？**
把 `ffmpeg.exe`、`ffprobe.exe` 放进 `php-web/ffmpeg/`（或 `shared/ffmpeg/`），
或设置环境变量 `XU_FFMPEG=D:\ffmpeg\bin`，然后刷新页面。

**Q2：上传大视频失败？**
`runtime/php/php.ini` 里已设 `upload_max_filesize=4096M`、`post_max_size=4096M`，
若改过该文件请确认这两项够大；也可改用“服务端路径”打开（免上传）。

**Q3：导出很慢？**
PHP 没有 numpy，逐像素渲染是解释器级循环（300 列约 0.3~0.8 秒/帧）。
导出长视频请耐心等待，或降低列数/帧率；`php.ini` 已开启 opcache + JIT 提速。
播放是“最新帧缓存 + 丢帧”模式，不受此影响。

**Q4：为什么导出的进度停住不动？**
先看 `work/logs/export_<id>-decode.log` / `-encode.log`；单线程内置服务器在
音频流式输出时会短暂排队，属正常现象。

**Q5：MKV 没有声音？**
浏览器对 MKV 内的音频支持参差不齐，`/api/audio` 输出的是原容器；
MP4(H.264/AAC) 兼容性最好。

**Q6：同名导出会覆盖吗？**
不会。目标存在时自动生成 `名字_1.mp4`、`名字_2.mp4`…（`XuPathGuard::uniquePath`）。

**Q7：怎么确认某次导出被截断？**
状态 JSON 的 `message` 会写“导出中断：只得到 X 帧，期望约 Y 帧”或
“导出结果时长异常”，同时临时文件已被删除，`output/` 里不会出现半成品。

---

## 9. 自检命令（本项目实际验证过的）

```powershell
$php = ".\php-web\runtime\php\php.exe"

# 1) 全量语法检查
Get-ChildItem .\php-web\src,.\php-web\public -Recurse -Filter *.php | ForEach-Object { & $php -l $_.FullName }

# 2) 启动服务（另开窗口）
.\php-web\runtime\php\php.exe -S 0.0.0.0:17323 -t .\php-web\public .\php-web\public\router.php

# 3) 首页
curl.exe -s -o NUL -w "%{http_code}`n" http://127.0.0.1:17323/

# 4) 探测示例视频
curl.exe -s "http://127.0.0.1:17323/api/probe?path=%E6%B5%8B%E8%AF%95%E8%A7%86%E9%A2%91%E5%9B%BE%E7%89%87%5C%E4%B8%96%E7%95%8C%E5%BE%88%E6%B8%A9%E6%9F%94%E2%80%94%E3%80%8A%E9%BE%99%E6%97%8F%E3%80%8B%E4%B8%8A%E6%9D%89%E7%BB%98%E6%A2%A8%E8%A1%A3~1.mp4"

# 5) 造 4 秒视频 + 1 秒音频，导出后校验时长应为 4 秒
ffmpeg -y -f lavfi -i testsrc2=s=320x240:r=24:d=4 -f lavfi -i sine=f=440:d=1 -map 0:v -map 1:a -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest .\php-web\work\uploads\showcase4s.mp4
```

端口固定为 17323，不占用 80/8080 等常用端口；停止服务直接 `Ctrl+C`。
