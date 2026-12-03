# 徐某 ASCII 字符视频播放/导出器 · 微信小程序版

> 作者：**徐某**| 版本：v1.0.0 | 字符格固定 **4×8 px**，列数 **10~800**（默认 300）
>
> 本目录是 task6_3「徐某 ASCII 视频渲染器」的**微信小程序**实现。渲染算法（图集、亮度、
> 前景/背景色、4×8 蒙版插值）与 `python-tk/`、`node-web-js/` 逐像素一致，共用
> `shared/ascii_atlas.json` 里那份 3391 字节图集。

---

## 1. 这个版本做了什么

| 功能                         | 实现方式                                                              |
|----------------------------|-------------------------------------------------------------------|
| 选择视频 / 图片                  | `wx.chooseMedia`（相册 + 拍摄）                                         |
| 播放原声                       | 页面里的 `<video>` 原生播放，声音来自源视频                                       |
| 逐帧彩色字符画                    | `<canvas type="2d">` + `putImageData`，按 play 时间驱动                 |
| 列数滑块 10~800（默认 300）        | `slider` + `bindchange` 重绘                                        |
| 帧率 1~60（默认 12）             | `slider`，影响抓帧密度与导出帧率                                              |
| 背景颜色填充                     | `switch`，纯本地重算，不重新抓帧                                              |
| 播放 / 暂停 / 停止               | `wx.createVideoContext` + `timeupdate`                            |
| 保存 PNG                     | `wx.canvasToTempFilePath` → `wx.saveImageToPhotosAlbum`           |
| 导出 TXT                     | `FileSystemManager.writeFile` 写入 `wx.env.USER_DATA_PATH`，可分享/复制路径 |
| 导出字符视频（H.264/HEVC、MP4/MKV） | **局域网导出服务**（`server/`，端口 **17326**）用 ffmpeg 完成                    |
| 导出进度 / 取消                  | `wx.request` 轮询 `/api/job`，`/api/cancel` 取消                       |

### 为什么导出要做成“服务端”

小程序运行在沙箱里：**没有 ffmpeg、不能启动进程、不能任意读写磁盘、也拿不到 `<video>` 的像素**。
而“导出字符视频”必须做 解码 → 渲染 → 编码 三段，因此本版本内置一个可独立运行的
Node.js 服务端（零 npm 依赖，只用 Node 内置模块 + 本机 ffmpeg）：

```
┌──────────────── 微信小程序（pages/index）────────────────┐
│  选择视频 → wx.uploadFile ─────────────┐                 │
│  <video> 播原声      ← 播放时间驱动     │                 │
│  canvas 画字符画 ← /api/frame 抓帧网格 ─┼──┐              │
│  导出/取消/下载   → /api/export|job|cancel|download ──┐  │
└────────────────────────────────────────┼──┼──────────┘  │
                                         │  │              │
┌──────────────── server/（Node 0.0.0.0:17326）─────────────┐
│  server.js   路由/上传解析/任务表/抓帧缓存                │
│  ffmpeg.js   探测、编码器实测、导出（H.264/HEVC、MP4/MKV）│
│  ascii.js    与小程序同一套渲染算法（逐图像素一致）       │
│  atlas.js    3391 字节图集（与 shared/ascii_atlas.json 相同）│
└──────────────────────────────────────────────────────────┘
```

---

## 2. 文件清单

```
wechat-miniprogram/
├─ app.js                     小程序入口（globalData：服务地址、版本、署名）
├─ app.json                   页面注册、窗口样式、相册权限声明
├─ app.wxss                   全局样式（黑底、按钮、提示文字）
├─ sitemap.json               收录规则
├─ project.config.json        开发者工具工程配置（appid 为 touristappid，urlCheck=false）
├─ pages/index/
│   ├─ index.wxml             页面结构（服务条/画布/状态栏/原片/面板/关于）
│   ├─ index.wxss             页面样式
│   ├─ index.json             页面配置
│   └─ index.js               页面逻辑（选片、抓帧、绘制、PNG/TXT/视频导出）
├─ utils/
│   ├─ atlas.js               内嵌图集 base64 + 惰性解码（wx.base64ToArrayBuffer）
│   ├─ ascii.js               渲染算法：rowCount / scaleColor / renderGridRgba / textGrid
│   └─ ffmpeg-service.js      导出服务客户端（health/upload/grabFrame/export/job/cancel/download）
├─ server/
│   ├─ server.js              HTTP 服务：上传解析、抓帧、导出任务、下载、取消（0.0.0.0:17326）
│   ├─ ffmpeg.js              复用 node-web-js/src/ffmpeg.js：探测/编码器实测/导出/抓单帧
│   ├─ ascii.js               复用 node-web-js/src/ascii.js（渲染算法）
│   ├─ atlas.js               复用 node-web-js/src/atlas.js（图集数据）
│   ├─ package.json           `npm start` 即启动，无任何依赖
│   ├─ uploads/               上传的源视频（运行时生成）
│   └─ output/                导出的字符视频（运行时生成，下载接口只认这里）
└─ README.md                  本文件
```

---

## 3. 快速开始

### 3.1 启动导出服务（电脑上）

要求：**Node.js ≥ 18**，并且有 **ffmpeg / ffprobe**。服务端按下面的顺序找 ffmpeg：

1. 环境变量 `XU_FFMPEG`（可以是 ffmpeg 可执行文件，也可以是所在目录）
2. `wechat-miniprogram/server/ffmpeg/`（把 ffmpeg 拷进来即可随服务一起分发）
3. 仓库里的 `shared/ffmpeg/bin/`
4. `python-tk/ffmpeg/`
5. `C:\ffmpeg\bin`、`C:\Program Files\ffmpeg\bin`、`/usr/bin`、`/usr/local/bin`、系统 `PATH`

```powershell
# 进入服务端目录
cd wechat-miniprogram\server

# 启动（默认监听 0.0.0.0:17326）
node server.js
# 或者
npm start
```

启动后终端会打印：

```
==================================================
 徐某 ASCII 字符视频导出服务（微信小程序版）
 监听：http://0.0.0.0:17326/
 本机：http://127.0.0.1:17326/api/health
 ffmpeg：D:\...\shared\ffmpeg\bin\ffmpeg.exe
 上传：D:\...\wechat-miniprogram\server\uploads
 输出：D:\...\wechat-miniprogram\server\output
==================================================
```

浏览器打开 `http://127.0.0.1:17326/` 可以看到服务状态页（ffmpeg 路径、目录、上传上限、任务数）。

可用环境变量：

| 变量                 | 默认        | 说明              |
|--------------------|-----------|-----------------|
| `XU_HOST`          | `0.0.0.0` | 监听地址            |
| `XU_PORT`          | `17326`   | 端口              |
| `XU_MAX_UPLOAD_MB` | `512`     | 单次上传大小上限（MB）    |
| `XU_FFMPEG`        | 空         | 指定 ffmpeg 路径/目录 |

### 3.2 导入微信开发者工具

1. 打开「微信开发者工具」→ **导入项目**；
2. 目录选择本文件夹 `wechat-miniprogram`（注意：**选这一层**，不要选仓库根目录）；
3. AppID：没有测试号就选「**测试号**」（工程里 `appid` 写的是 `touristappid`）；
4. 打开「详情 → 本地设置」，勾选 **不校验合法域名、web-view（业务域名）、TLS 版本以及 HTTPS 证书**
   （本工程连的是 `http://127.0.0.1:17326`，不勾选会直接被拦）；
5. 编译，页面顶部状态条显示 **“导出服务已连接”** 即打通。

真机预览（手机）需要额外注意：

- 手机与电脑必须在**同一局域网**；
- 页面顶部「设置」里把地址改成电脑的局域网 IP，例如 `http://192.168.1.10:17326`；
- 微信客户端默认校验 `request/uploadFile/downloadFile` 合法域名，`http://IP:端口` 在真机上
  通常会被拒绝。可行做法二选一：
    - 用**已备案域名 + HTTPS 反向代理**（nginx 转 17326），并在公众平台把该域名加入
      `request`、`uploadFile`、`downloadFile` 三个白名单；
    - 或在开发者工具里「真机调试」（走调试通道，不受域名白名单限制）。

---

## 4. 使用流程

1. **选择视频** → 小程序自动把源视频上传到导出服务（画布上有上传进度）；
2. 上传完成后服务端返回宽高/时长/是否有音轨，画布上出现第 0 帧字符画；
3. 点「播放」：下方 `<video>` 出原声，上方字符画按帧率实时重绘；
4. 拖动「列数 / 帧率」滑块 → 松手后按新参数重绘；
5. 「背景颜色填充」开关 → 立即用同一帧重算，不发请求；
6. 「保存 PNG」→ 相册；「导出 TXT」→ 用户目录 + 分享/复制路径；
7. 选 **H.264·MP4 / HEVC·MP4 / H.264·MKV** 之一导出字符视频，进度条实时刷新，可随时取消；
8. 导出完成后点「下载并保存到相册」。

选择图片时不需要导出服务：图片在本地用隐藏 canvas 缩到“列×行”，再用同一套算法渲染。

---

## 5. 服务端接口

| 方法   | 路径                                | 说明                                                                     |
|------|-----------------------------------|------------------------------------------------------------------------|
| GET  | `/`                               | 状态页（浏览器自测用）                                                            |
| GET  | `/api/health`                     | 服务信息：ffmpeg/ffprobe 路径、目录、图集、列数范围                                      |
| GET  | `/api/probe?id=`                  | 探测上传记录；也可 `?path=`（仅允许 `uploads/`、`output/` 内）                         |
| POST | `/api/upload`                     | multipart/form-data，字段名 `file`（也支持裸二进制），返回 `id` 与媒体信息                  |
| POST | `/api/export`                     | 创建导出任务，返回 `jobId`                                                      |
| GET  | `/api/job?id=`                    | 任务进度：`status/frames/expected/percent/message/result`                   |
| POST | `/api/cancel`                     | 取消任务（终止 ffmpeg + 删除临时文件）                                               |
| GET  | `/api/download?id=`               | 下载结果（只允许 `output/` 内文件，`filename*` 传中文名）                               |
| GET  | `/api/frame?id=&i=&fps=&columns=` | 抓第 `i` 帧，返回 `rows*columns*3` 字节原始 RGB + `X-Rows/X-Columns/X-Frame` 响应头 |

`/api/export` 请求体：

```json
{
  "id": "上传返回的 id",
  "columns": 300,
  "fps": 24,
  "quality": 1,
  "hevc": false,
  "matroska": false,
  "includeAudio": true,
  "fillBackground": true,
  "encoder": "auto"
}
```

`encoder`：`auto`（默认，NVENC→QSV→AMF→CPU）/ `cpu` / `nvenc` / `qsv` / `amf`。
`quality`：0 高、1 中、2 低（H.264 CRF 18/23/28，HEVC CRF 20/26/30）。

命令行自测示例（Windows PowerShell / CMD 均可）：

```bash
curl http://127.0.0.1:17326/api/health

# 上传（会自动探测并返回 id）
curl -F "file=@d:/test4.mp4" -F "name=test4.mp4" http://127.0.0.1:17326/api/upload

# 抓一帧（二进制，落到文件里用 ffmpeg 可转 png 看效果）
curl -o frame.rgb "http://127.0.0.1:17326/api/frame?id=<ID>&i=24&fps=12&columns=120"
ffmpeg -f rawvideo -pix_fmt rgb24 -s 120x45 -i frame.rgb frame.png

# 创建导出任务（把 JSON 存成文件，避免命令行转义问题）
curl -X POST -H "Content-Type: application/json" --data-binary "@export.json" http://127.0.0.1:17326/api/export
curl "http://127.0.0.1:17326/api/job?id=<JOBID>"
curl -o out.mp4 "http://127.0.0.1:17326/api/download?id=<JOBID>"
```

---

## 6. 长视频截断 bug 的修复（与 SPEC 第 3 节一一对应）

原版 bug：`-shortest` 让输出在**较短的音频流**结束处截断，程序还报“已完成”，同名导出会覆盖旧文件。
服务端 `server/ffmpeg.js` 的做法：

1. **音频 `-af apad` + `-shortest`**：音轨不够长就补静音，输出长度由**视频帧数**决定；
2. **逐帧计数 + 98% 校验**：`frames < 期望(时长×fps) × 0.98` 判“导出中断”，删除临时文件，绝不报完成；
3. **临时文件 + 原子改名**：产物先写 `.名字-ascii-随机码.ext`，成功后 `rename`；
   目标同名时自动追加 `_1`、`_2`…（`uniquePath()`），**绝不覆盖**；
4. **导出后 ffprobe 复查时长**：与“写入帧数/帧率”比、与源视频时长比，容差 1.5%（且至少 0.5 秒），
   不一致同样判失败并删除残缺文件；
5. **背压与清理**：编码器 stdin 按 `drain` 背压写入，捕获 BrokenPipe；任何异常都杀两个子进程并删临时文件；
6. **取消**：`/api/cancel` 置取消位 → 下一帧抛 `Cancelled` → 杀进程、删临时文件、状态置 `cancelled`；
7. **流式处理**：解码器 stdout 按“一帧字节数”切分，不缓存整段视频，长视频内存不膨胀。

---

## 7. 实测记录（本机 Windows + Node v24.14.0 + ffmpeg n9.0.2）

### 7.1 服务端

```powershell
node wechat-miniprogram\server\server.js        # 监听 0.0.0.0:17326
```

> 以下为多次实测的输出摘录（每次运行的上传 ID / 任务 ID 都会变，数值来自同一段 4 秒素材）。

```
 GET /api/health → ok=true, ffmpeg=D:\...\shared\ffmpeg\bin\ffmpeg.exe,
                   cell={w:4,h:8}, columns={min:10,max:800}

 POST /api/upload（test4.mp4：4 秒视频 + 1 秒音轨，故意让音频比视频短）
 → { ok:true, id:"84fde5b77e55bf7a",
      info:{width:320, height:240, duration:4, videoDuration:4, hasAudio:true},
      rows300:112, out300:{width:1200,height:896} }

 GET /api/probe?id=84fde5b77e55bf7a → duration=4, videoDuration=4, hasAudio=true

 GET /api/frame?id=...&i=24&fps=12&columns=120
 → 200, Content-Length:16200, X-Rows:45, X-Columns:120, X-Frame:24

 POST /api/export {columns:120, fps:12, includeAudio:true}
 → jobId, expected:48, name:"test4_ascii.mp4"
 GET /api/job → status:"done", frames:48/48, result:{ name:"test4_ascii.mp4",
                frames:48, duration:4, encoder:"h264_nvenc" }
 ffprobe 产物：format.duration = 4.000000；video 4.000000s；audio 3.993991s（apad 补齐）
   ⇒ 1 秒的音轨没有把 4 秒的视频截断 ✅

 再导出一次：result.name = "test4_ascii_1.mp4"，原文件 880586 字节保持不变
   ⇒ 同名自动 _1，绝不覆盖 ✅

 HEVC + MKV：encoder:"hevc_nvenc"，name:"test4_ascii.mkv"，32 帧 / 4 秒
 GET /api/download?id=… → Content-Type: video/x-matroska, Content-Length 524557
 ffprobe 下载结果：matroska,webm, duration 4.017

 取消：30 秒素材、300 列、30fps（expected 900）导出 2 秒后 POST /api/cancel
 → status:"cancelled", frames:48/900；output/ 内无临时文件残留，ffmpeg 进程数 0 ✅
```

### 7.2 小程序端

本机**没有安装微信开发者工具（无 CLI）**，因此无法自动编译/预览小程序包。已做的静态检查：

```powershell
# 全部 JS 语法检查（Node v24）
node --check wechat-miniprogram\app.js
node --check wechat-miniprogram\utils\atlas.js
node --check wechat-miniprogram\utils\ascii.js
node --check wechat-miniprogram\utils\ffmpeg-service.js
node --check wechat-miniprogram\pages\index\index.js
node --check wechat-miniprogram\server\server.js
node --check wechat-miniprogram\server\ffmpeg.js
node --check wechat-miniprogram\server\ascii.js
node --check wechat-miniprogram\server\atlas.js
→ 全部 OK

# 5 个 JSON 配置全部可解析：app.json / project.config.json / sitemap.json /
#   pages/index/index.json / server/package.json → 全部 OK
```

另外用一个临时脚本（打桩 `global.wx.base64ToArrayBuffer`）把小程序的 `utils/ascii.js`
与 `server/ascii.js` 做了逐字节对拍：

```
blob 长度：client=4524 server=4524，完全相同：true
rows(40列, 320x240) = 15 / server = 15
fill=true  像素字节数=57600 不一致字节=0 最大差=0 alpha异常=0
fill=false 像素字节数=57600 不一致字节=0 最大差=0 alpha异常=0
TXT 一致：true（615 字符）
```

即：**小程序端渲染与服务端导出用的是同一份图集、同一套数学，逐像素一致。**

再打桩 `wx` / `Page` / `App`（用假的 `wx.request`、`wx.uploadFile`、假 canvas）把
`pages/index/index.js` 的完整交互跑了一遍：`onLoad → 健康检查 → openVideo（上传+抓首帧）
→ 装画布重绘 → 导出 TXT → 切背景填充 → 改列数 → 创建导出任务+轮询 → 停止/清空`，结果：

```
2) 健康检查 -> serviceOk=true / 导出服务已连接：徐某导出服务
3) openVideo：uploadId=UP1 canExport=true uploading=false
   缓存帧数=2 wantedKey=300|12|0 挂起网格=true
4) 重绘：hasFrame=true metaText=300×112 · 字符 4×8 px · 输出 1200×896
   canvas 位图=1200x896 画布CSS高=273   lastGrid=100800 字节（300×112×3）
5) 导出 TXT：txtPreview 长度=400（前 400 字符预览），首行正常输出字符画
6) 背景填充=false 本地重绘通过
7) 列数=120 → metaText=120×45 · 输出 480×360
8) 导出：exporting=false message=导出完成：v_ascii.mp4（48 帧，4.00 秒，编码器 libx264）
9) 清空：hasMedia=false
全部流程跑通 ✅
```

（这类打桩测试只能证明逻辑接线与算法调用没问题；**真机/开发者工具里的原生组件行为、
画布性能、域名白名单仍需在微信开发者工具中实测**。）

---

## 8. 限制与已知问题

1. **预览依赖导出服务**。小程序没有任何“从 `<video>` 取像素”的接口（Canvas 2D 的
   `drawImage` 不接受 `video` 组件，也没有帧数据 API），所以字符画由服务端 `/api/frame`
   逐帧抓取。服务未启动时只能做图片模式；视频模式会提示“导出服务不可用”。
2. **预览帧率受网络限制**。默认 12 fps（可调到 60），实际流畅度取决于局域网与电脑 CPU；
   服务端对每帧做缓存（最多 180 帧）并把并发抓帧限制在 3 个。
3. **800 列很吃内存**：输出位图 = 800×4 = 3200 px 宽，高按比例（16:9 约 1800 px），
   Canvas 位图约 23 MB。低端机建议 ≤ 400 列。
4. **上传有上限**（默认 512MB，`XU_MAX_UPLOAD_MB` 可调）。超长视频建议先用桌面版导出，
   小程序这条链路定位是“短视频演示”。
5. **MKV 存不进系统相册**：`wx.saveVideoToPhotosAlbum` 只认常见视频容器，MKV 会退化成
   “分享文件”；MP4（H.264）最稳。
6. **TXT 不能用 `wx.openDocument` 打开**（官方只支持 doc/docx/xls/xlsx/ppt/pptx/pdf），
   本工程改成“分享文件 / 复制路径”，并在页面里给出前 400 字符预览。
7. **无音量滑块**：`<video>` 组件不提供音量控制接口（只有 `muted`），原版 0~100 音量
   在小程序端无法等价实现，播放时使用系统媒体音量。
8. **真机需要合法域名**：见 3.2 节。开发者工具里勾选“不校验合法域名”只是为了本机联调。
9. **服务端无持久化**：上传记录与任务表都在内存里，服务重启后小程序需要重新选择素材。
10. **图集必须一致**：`utils/atlas.js` 与 `server/atlas.js` 里的 base64 都来自
    `shared/ascii_atlas.json` 的 `blobBase64`（4524 字符 → 3391 字节）。任何一处改动
    都要同步三处（含其它语言版本），否则预览与导出会不一致。

---

## 9. 常见问题

**Q：状态条一直显示“导出服务不可用”？**
A：① 服务端是否真的在跑（浏览器打开 `http://127.0.0.1:17326/api/health`）；
② 端口是否被占用（`XU_PORT=17327 node server.js` 换端口）；
③ 开发者工具是否勾了“不校验合法域名”；④ 真机地址是否填了局域网 IP。

**Q：服务报“未找到 ffmpeg”？**
A：把 ffmpeg 放进 `server/ffmpeg/`（或 `server/ffmpeg/bin/`），或设 `XU_FFMPEG`，
或保证 `ffmpeg` 在 PATH 里。健康检查里 `ok:false` 时小程序不会去抓帧。

**Q：导出结束提示“导出中断：只得到 xxx 帧”？**
A：这是**故意**的报错：帧数不到期望的 98%，说明解码/管道提前结束，产物不完整。
服务端会删除残缺文件，不会留下半成品，也不会覆盖同名文件。请检查源视频是否损坏、
磁盘空间是否足够，或换 CPU 编码（`encoder:"cpu"`）。

**Q：导出完成后找不到文件？**
A：在 `server/output/` 下，文件名形如 `源名_ascii.mp4`，同名时会变成 `_ascii_1.mp4`。

**Q：为什么拖进度条时字符画会“追”一下？**
A：抓帧是异步请求，拖动后先显示旧帧、缓存命中后立刻更新，属正常现象。

---

## 10. 与其它版本的关系

| 目录                        | 技术                    | 渲染实现                          | 导出实现                              |
|---------------------------|-----------------------|-------------------------------|-----------------------------------|
| `python-tk/`              | Python + tkinter      | numpy 向量化                     | 自带 ffmpeg 双管道                     |
| `node-web-js/`            | Node http + 原生 JS 前端  | 纯 JS 逐格                       | 本机 ffmpeg                         |
| **`wechat-miniprogram/`** | **微信小程序 + Node 导出服务** | **`utils/ascii.js`（纯 JS 逐格）** | **`server/ffmpeg.js`（本机 ffmpeg）** |

三者的图集、行数公式、亮度公式、前景/背景色推导、蒙版插值完全相同，所以同一段视频在
任意版本里得到的字符画与导出视频在视觉上一致。
