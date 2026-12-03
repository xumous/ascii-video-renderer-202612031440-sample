# 徐某 ASCII 视频工坊 · Node.js 22 网页版（原生 JS）

**README（简体中文）**  
作者：徐某（249050433）  
版本：1.0 · 2026-12

## 1. 项目简介

把视频或图片实时转换成彩色字符画，支持带声音播放、列数/帧率/音量/背景实时调节，并用 FFmpeg 导出字符视频、当前帧 PNG
与文本字符画。字符格固定 4×8 像素，亮度映射到 48 级抗锯齿梯度，保证画面比例不变；所有语言版本共用同一份字库，效果逐像素一致。

## 2. 模块与调用关系

- **核心引擎**：负责字库、亮度到字符的映射、颜色缩放（保持色相）、FFmpeg 定位与探测、导出流水线。
- **界面层**：负责打开/拖放、播放控制、参数面板、进度与错误提示，只通过公开接口调用引擎。
- **导出流程**：FFmpeg 解码 → 缩放到字符网格 → 本程序渲染字符画 → FFmpeg 编码，两个进程通过管道流式衔接，内存占用与视频长度无关。

## 3. 功能清单

- 打开/拖入 MP4/MKV/AVI/MOV/WebM/图片，自动识别旋转角度
- 播放/暂停/停止/拖动进度，原视频声音同步输出
- 字符列数 10–800、帧率 1–60、音量、背景填充即时生效
- 导出 MP4/MKV：H.264/HEVC，NVENC/QSV/AMF 自动探测，失败回退 CPU
- 导出当前帧 PNG 与 TXT 字符画
- 命令行模式：--probe / --render / --export-text / --export-video

## 4. 依赖获取与构建

依赖获取与构建（Release）：FFmpeg 采用静态构建，程序内置压缩副本，首次运行释放到 exe 同级的 XyxAscii_*_runtime 目录；其它依赖见上方命令。

```bat
node --experimental-sea-config sea-config.json
node -e "require('fs').copyFileSync(process.execPath,'XyxAscii_node.exe')"
npx postject XyxAscii_node.exe NODE_SEA_BLOB sea-prep.blob --sentinel-fuse NODE_SEA_FUSE_fce680ab2cc467b6e072b8b5df1996b2
build.bat   # 或 7z SFX 携带 node.exe + ffmpeg
```

## 5. 零依赖运行验证

零依赖验证：把单文件 exe 复制到一台没有安装 Python/JDK/.NET/FFmpeg 的断网 Windows，双击应直接出界面；命令行执行 --probe
应输出分辨率与时长，并在 exe 同级看到运行时目录。

## 6. 长视频导出修复

长视频导出修复：旧实现用 -shortest 结束封装，音轨比画面短时会把画面截断却仍报完成；新实现先用 apad
把音频补长再取最短流，导出结束校验实际帧数与时长（低于 98% 直接报错），并且同名输出自动改名、绝不覆盖旧文件。

## 7. 使用与排错

使用与排错：先确认状态栏显示“FFmpeg 就绪”；导出失败时界面会给出具体原因（编码器不可用/帧数不足/磁盘写入失败）。命令行参数与图形界面完全等价，便于批处理与自动化测试。

## 8. 运行命令

```
XyxAscii_node.exe（自动打开 http://127.0.0.1:18763/）
curl http://127.0.0.1:18763/api/health
```

---
徐某 · 249050433 · 本项目为课程作业重写，FFmpeg 遵循 GPL/LGPL，字库来自公共领域 font8x8。