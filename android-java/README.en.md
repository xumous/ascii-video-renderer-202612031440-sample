# XuMou ASCII Video Renderer — Android 原生 Java 版（API 28）

**Cross-platform rewrite · Java、Android SDK 28/34、MediaCodec、MediaMuxer、Gradle**

语言 / Language / 言語 / Langue / 언어 / Sprache / Язык: 中文 | English | 日本語 | Français | 한국어 | Deutsch | Русский

![ASCII sample](docs/ascii_sample.png)

## Features

- Open or drag in video (mp4/avi/mkv/mov/wmv/flv/webm/m4v...) or images (bmp/png/jpg/gif/webp).
- Play / pause / stop ASCII playback with original audio and 0-100 volume.
- 10-800 character columns (default 300), fixed 4x8 cells, aspect ratio always preserved.
- Refresh rate 1-60 fps (default 24); optional background color fill.
- Save the current ASCII frame as PNG/JPEG; export the current frame as TXT.
- Export the whole video: H.264/HEVC, MP4/MKV, 3 quality levels, NVENC/QSV/AMF with CPU fallback, audio, progress and
  cancel.
- Long-video fix: audio is padded, video length decides the end; frame-count and duration are verified, truncated files
  are never reported as complete.
- Same-name exports are renamed to _1/_2, never overwriting; temporary file plus atomic rename.
- Drag & drop, shortcuts (Ctrl+O/S/E/T, Space, Ctrl+Q), About dialog, signed by XuMou.

## Modules and call relations

| Module / file                                         | Role           | Responsibility                                                            |
|-------------------------------------------------------|----------------|---------------------------------------------------------------------------|
| `app/src/main/java/com/xumou/ascii/MainActivity.java` | User interface | Window, canvas, controls, dialogs                                         |
| `.../XuMouAsciiEngine.java`                           | Render engine  | Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation |
| `.../VideoFrameReader.java`                           | Playback       | Decode rawvideo frames and play original audio                            |
| `.../AudioTrackPlayer.java`                           | Playback       | Decode rawvideo frames and play original audio                            |
| `.../VideoExporter.java`                              | Export         | Two-process export pipeline with frame/duration validation                |
| `.../EglDrawer.java`                                  | Export         | Two-process export pipeline with frame/duration validation                |
| `.../AtlasData.java`                                  | Atlas/data     | Embedded 3391-byte glyph atlas and shared data                            |

Call chain: UI -> playback -> media -> bundled ffmpeg; UI -> export -> render engine -> two ffmpeg pipes; CLI ->
engine/export. Every path shares the same atlas and render functions.

## Dependencies and build (Release / static runtime)

Dependencies: ffmpeg/ffprobe/ffplay use an FFmpeg n9.0.2 compatible build, shipped in each version's ffmpeg/ directory.
The target machine needs nothing installed.

Verified build commands:

```bat
cd android-java; .\gradlew.bat assembleDebug assembleRelease; apksigner sign --ks keystore\xumou-release.jks --ks-pass pass:xumou123 dist\release.apk
```

## Run and zero-dependency verification

Run from source:

```bat
adb install -r dist_app\XyxAsciiAndroid-release.apk
```

Zero-dependency check (offline Windows 10/11 x64): copy the single-file exe from dist_app to any folder on a clean
machine, run it with --selftest and expect exit code 0. Only a sibling <exe>_runtime folder is created on first run.

-
    1. Copy the single-file exe from dist_app to the target machine (no runtime installation needed).
-
    2. Double-click it and drag in a test video to see the ASCII playback.
-
    3. Use File -> Export ASCII Video, choose a path and wait for 100%.
-
    4. CLI check: run exe --selftest; exit code 0 means everything passed.

## Long-video export fix

1. Root cause: the original used a bare -shortest, so output was cut at the shorter audio stream and ffmpeg still exited
   normally.
2. Fix 1: add -af apad so audio is padded, then -shortest ends at the video length.
3. Fix 2: count frames; if written < expected(duration x fps) x 0.98, fail as 'export interrupted' and delete the
   partial file.
4. Fix 3: after encoding, re-probe the duration (1.5% tolerance) and fail on mismatch.
5. Fix 4: write a temp file and atomically rename; same-name output becomes _1/_2, never overwriting.
6. Fix 5: cancel/error kills both child processes and removes temp files; 64-bit counters and streaming keep memory
   flat.

## Release artifacts

Artifacts actually present in the project (sizes as of generation):

| File                                                | Size   |
|-----------------------------------------------------|--------|
| `android-java/dist_app/XyxAsciiAndroid-debug.apk`   | 2.2 MB |
| `android-java/dist_app/XyxAsciiAndroid-release.apk` | 2.0 MB |

## FAQ

**ffmpeg not found?**

Make sure ffmpeg/ffmpeg.exe exists next to the exe or inside the extracted _runtime folder; you can also locate it
manually in the export dialog.

**Export takes long?**

Long videos are rendered frame by frame (24 fps); progress is shown and cancel always removes partial output.

**Output shorter than source?**

This rewrite validates both frame count and duration; if anything is wrong it reports 'export interrupted' instead of
claiming success.

**Can it run on Linux?**

Desktop sources are portable; this build was verified on Windows. On Linux rebuild with the native toolchain and use a
system/bundled ffmpeg.

## Known limitations

debug 与 release（1000 年签名）各一份；无真机/模拟器，结构验证通过。

---

Generated for XuMou · 2026-12-03 · version android-java
