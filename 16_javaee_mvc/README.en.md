# 徐某 ASCII 视频工坊 · JavaEE MVC 网页版（纯 Servlet，无 JSP）

**README (English)**  
Author: Xu Mou (249050433)  
Version 1.0 · 2026-12

## 1. Overview

Converts videos or images into color ASCII art in real time, with audio playback, live controls for
columns/FPS/volume/background, and FFmpeg export to ASCII video, PNG and text. Each cell is 4x8 px and luminance maps to
a 48-level anti-aliased ramp, preserving the aspect ratio. Every language port shares the same glyph data for
pixel-identical output.

## 2. Modules & Flow

- **Core engine**：Glyph atlas, luminance mapping, hue-preserving color scaling, FFmpeg discovery/probing and the export
  pipeline.
- **UI layer**：Open/drag-drop, playback, parameter panel, progress and errors; it only calls public engine APIs.
- **Export flow**：FFmpeg decode -> scale to character grid -> render glyphs -> FFmpeg encode, streamed through pipes so
  memory use is independent of video length.

## 3. Features

- Open/drop MP4/MKV/AVI/MOV/WebM/images with rotation handling
- Play/pause/stop/seek with original audio
- Columns 10-800, FPS 1-60, volume and background fill take effect immediately
- Export MP4/MKV in H.264/HEVC with NVENC/QSV/AMF auto-detection and CPU fallback
- Export current frame as PNG and TXT ASCII art
- CLI: --probe / --render / --export-text / --export-video

## 4. Build & Release

Dependencies and release build: FFmpeg is a static build shipped compressed inside the app and extracted on first run to
a sibling XyxAscii_*_runtime folder; see the commands above for the rest.

```bat
javac -encoding UTF-8 -cp servlet-api.jar -d webapp/WEB-INF/classes src/xyx/core/*.java src/xyx/web/*.java
copy webapp 到 Tomcat webapps/ROOT；端口 18766
python tools/make_sfx.py payload XyxAscii_javaee_runtime ...（Tomcat + JRE + FFmpeg 单文件）
```

## 5. Zero-Dependency Check

Zero-dependency check: copy the single exe to an offline Windows machine without Python/JDK/.NET/FFmpeg; the GUI must
start, --probe must print resolution and duration, and the runtime folder must appear next to the exe.

## 6. Long-Video Fix

Long-video export fix: the old code ended muxing with -shortest, so a shorter audio track truncated the picture while
still reporting success. The new pipeline pads audio with apad, then verifies the real frame count against duration (
fails below 98%), and never overwrites an existing output file.

## 7. Usage

Usage and troubleshooting: confirm the status bar shows FFmpeg ready; failures are reported explicitly (encoder
unavailable, insufficient frames, disk write error). CLI flags mirror the GUI and are automation-friendly.

## 8. Run

```
XyxAscii_javaee.exe（自动打开 http://127.0.0.1:18766/）
curl http://127.0.0.1:18766/api/health
```

---
徐某 · 249050433 · 本项目为课程作业重写，FFmpeg 遵循 GPL/LGPL，字库来自公共领域 font8x8。