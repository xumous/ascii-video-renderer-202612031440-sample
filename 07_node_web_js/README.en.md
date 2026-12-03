# 徐某 ASCII 视频工坊 · Node.js 22 网页版（原生 JS）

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
node --experimental-sea-config sea-config.json
node -e "require('fs').copyFileSync(process.execPath,'XyxAscii_node.exe')"
npx postject XyxAscii_node.exe NODE_SEA_BLOB sea-prep.blob --sentinel-fuse NODE_SEA_FUSE_fce680ab2cc467b6e072b8b5df1996b2
build.bat   # 或 7z SFX 携带 node.exe + ffmpeg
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
XyxAscii_node.exe（自动打开 http://127.0.0.1:18763/）
curl http://127.0.0.1:18763/api/health
```

---
徐某 · 249050433 · 本项目为课程作业重写，FFmpeg 遵循 GPL/LGPL，字库来自公共领域 font8x8。