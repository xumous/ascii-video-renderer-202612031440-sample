# XuMou ASCII-Videorenderer — C++17 Win32 桌面版（VS/MinGW 双构建）

**Plattformübergreifende Neuimplementierung · C++17、Win32 API、GDI+、MinGW 静态链接、VS2022 工程**

语言 / Language / 言語 / Langue / 언어 / Sprache / Язык: 中文 | English | 日本語 | Français | 한국어 | Deutsch | Русский

![ASCII sample](docs/ascii_sample.png)

## Funktionen

- Video (mp4/avi/mkv/mov/wmv/flv/webm/m4v…) oder Bild (bmp/png/jpg/gif/webp) öffnen bzw. hineinziehen.
- ASCII-Wiedergabe / Pause / Stopp mit Originalton und Lautstärke 0-100.
- 10-800 Zeichenspalten (Standard 300), feste 4×8-Zellen, Seitenverhältnis bleibt erhalten.
- Bildrate 1-60 fps (Standard 24); optionale Hintergrundfüllung.
- Aktuelles ASCII-Bild als PNG/JPEG speichern; aktuelles Bild als TXT exportieren.
- Gesamtes Video exportieren: H.264/HEVC, MP4/MKV, 3 Qualitätsstufen, NVENC/QSV/AMF mit CPU-Fallback, Audio, Fortschritt
  und Abbruch.
- Langvideo-Fix: Audio wird aufgefüllt, die Videolänge bestimmt das Ende; Frame- und Dauerprüfung, abgeschnittene
  Dateien werden nie als fertig gemeldet.
- Gleichnamige Exporte werden zu _1/_2, nie überschrieben; Temp-Datei plus atomares Umbenennen.
- Drag & Drop, Tastenkürzel (Ctrl+O/S/E/T, Leertaste, Ctrl+Q), Info-Dialog, signiert von XuMou.

## Module und Aufrufbeziehungen

| Modul / Datei                  | Rolle         | Aufgabe                                                                   |
|--------------------------------|---------------|---------------------------------------------------------------------------|
| `src/Engine/XuAsciiEngine.cpp` | Render-Engine | Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation |
| `src/Media/XuFfmpeg.cpp`       | Medien/ffmpeg | Locate bundled ffmpeg, probe media, test encoders                         |
| `src/Media/XuPlayback.cpp`     | Wiedergabe    | Decode rawvideo frames and play original audio                            |
| `src/Export/XuExport.cpp`      | Export        | Two-process export pipeline with frame/duration validation                |
| `src/Ui/XuMainWindow.cpp`      | Oberfläche    | Window, canvas, controls, dialogs                                         |
| `src/Ui/XuExportDialog.cpp`    | Oberfläche    | Window, canvas, controls, dialogs                                         |
| `src/Main/main.cpp`            | Einstieg/CLI  | Entry point, command-line self-test and export                            |

Aufrufkette: UI → Wiedergabe → Medien → mitgeliefertes ffmpeg; UI → Export → Render-Engine → zwei ffmpeg-Pipes; CLI →
Engine/Export. Alle Pfade teilen Atlas und Renderfunktionen.

## Abhängigkeiten und Build (Release / statische Laufzeit)

Abhängigkeiten: ffmpeg/ffprobe/ffplay sind ein FFmpeg-n9.0.2-kompatibler Build im ffmpeg/-Ordner jeder Version. Auf dem
Zielrechner ist nichts zu installieren.

Tatsächlich verifizierte Build-Befehle:

```bat
powershell -ExecutionPolicy Bypass -File .\build.ps1
```

## Ausführen und Null-Abhängigkeitsprüfung

Aus dem Quellcode starten:

```bat
dist\XyxAsciiWin32.exe
```

Offline-Prüfung (Windows 10/11 x64): die einzelne EXE aus dist_app in einen beliebigen Ordner eines sauberen Rechners
kopieren, --selftest ausführen, Exitcode 0. Beim ersten Start entsteht nur ein Nachbarordner <exe>_runtime.

-
    1. Die einzelne EXE aus dist_app auf den Zielrechner kopieren (keine Laufzeit nötig).
-
    2. Doppelklicken und ein Testvideo hineinziehen.
-
    3. Datei → ASCII-Video exportieren, Pfad wählen, bis 100 % warten.
-
    4. CLI: exe --selftest; Exitcode 0 bedeutet bestanden.

## Fix für lange Videoexporte

1. Ursache: das Original nutzte nur -shortest, die Ausgabe endete an der kürzeren Audiospur, ffmpeg beendete sich aber
   normal.
2. Fix 1: -af apad füllt Audio auf, -shortest beendet an der Videolänge.
3. Fix 2: Frames zählen; weniger als erwartet (Dauer×fps)×0,98 → „Export unterbrochen“, Teilfile löschen.
4. Fix 3: Nach dem Encodieren Dauer erneut prüfen (1,5 % Toleranz).
5. Fix 4: Temp-Datei + atomares Umbenennen; gleicher Name wird _1/_2.
6. Fix 5: Abbruch/Fehler beendet beide Prozesse und räumt auf; 64-Bit-Zähler und Streaming.

## Release-Artefakte

Tatsächlich vorhandene Artefakte (Größen zum Generierungszeitpunkt):

| File                                           | Size     |
|------------------------------------------------|----------|
| `cpp-win32-vs/dist_app/XyxAsciiWin32_App.exe`  | 637.8 MB |
| `cpp-win32-vs/dist_app/XyxAsciiWin32_App2.exe` | 637.8 MB |
| `cpp-win32-vs/dist/XyxAsciiWin32.exe`          | 0.8 MB   |
| `cpp-win32-vs/dist/XyxAsciiWin32_App2.exe`     | 0.8 MB   |

## FAQ

**ffmpeg nicht gefunden?**

Prüfen, ob ffmpeg/ffmpeg.exe neben der EXE bzw. im entpackten _runtime liegt; im Exportdialog auch manuell wählbar.

**Export dauert lange?**

Lange Videos werden Bild für Bild (24 fps) gerendert; Fortschritt sichtbar, Abbruch ohne Teilfile.

**Ausgabe kürzer als Quelle?**

Diese Version prüft Frames und Dauer; bei Anomalie meldet sie „Export unterbrochen“.

**Läuft es unter Linux?**

Desktop-Quellen sind portabel; dieser Build wurde unter Windows geprüft. Unter Linux mit nativer Toolchain neu bauen.

## Bekannte Einschränkungen

exe 仅 0.82MB，静态链接；所有图片读写用系统 GDI+。

---

Für XuMou erstellt · 2026-12-03 · Version cpp-win32-vs
