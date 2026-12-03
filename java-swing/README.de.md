# XuMou ASCII-Videorenderer — Java Swing 桌面版

**Plattformübergreifende Neuimplementierung · Java 19、Swing、jlink 运行时、C 启动器、自解压壳**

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

| Modul / Datei                           | Rolle         | Aufgabe                                                                   |
|-----------------------------------------|---------------|---------------------------------------------------------------------------|
| `src/xumou/ascii/XuMouAsciiEngine.java` | Render-Engine | Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation |
| `src/xumou/ascii/FFmpegTools.java`      | Medien/ffmpeg | Locate bundled ffmpeg, probe media, test encoders                         |
| `src/xumou/ascii/PlaybackEngine.java`   | Wiedergabe    | Decode rawvideo frames and play original audio                            |
| `src/xumou/ascii/VideoExporter.java`    | Export        | Two-process export pipeline with frame/duration validation                |
| `src/xumou/ascii/MainWindow.java`       | Oberfläche    | Window, canvas, controls, dialogs                                         |
| `src/xumou/ascii/ExportDialog.java`     | Oberfläche    | Window, canvas, controls, dialogs                                         |
| `src/xumou/ascii/Main.java`             | Einstieg/CLI  | Entry point, command-line self-test and export                            |

Aufrufkette: UI → Wiedergabe → Medien → mitgeliefertes ffmpeg; UI → Export → Render-Engine → zwei ffmpeg-Pipes; CLI →
Engine/Export. Alle Pfade teilen Atlas und Renderfunktionen.

## Abhängigkeiten und Build (Release / statische Laufzeit)

Abhängigkeiten: ffmpeg/ffprobe/ffplay sind ein FFmpeg-n9.0.2-kompatibler Build im ffmpeg/-Ordner jeder Version. Auf dem
Zielrechner ist nichts zu installieren.

Tatsächlich verifizierte Build-Befehle:

```bat
C:\Java2025\jdk-19.0.2\bin\javac.exe -encoding UTF-8 -d classes (源文件列表); C:\Java2025\jdk-19.0.2\bin\jar.exe --create --file app.jar --main-class xumou.ascii.Main -C classes .; jlink --add-modules java.desktop --output runtime; gcc -O2 -s -municode -mwindows native\launcher.c -o dist\xumou-launcher.exe; python ..\shared\pack_sfx.py --folder dist_pack --entry xumou-launcher.exe --output dist_app\XyxAsciiJava_App.exe --icon assets\App.ico
```

## Ausführen und Null-Abhängigkeitsprüfung

Aus dem Quellcode starten:

```bat
dist_app\XyxAsciiJava_App.exe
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

| File                                        | Size     |
|---------------------------------------------|----------|
| `java-swing/dist_app/XyxAsciiJava_App.exe`  | 678.4 MB |
| `java-swing/dist_app/XyxAsciiJava_App2.exe` | 678.4 MB |
| `java-swing/dist/xumou-launcher.exe`        | 0.0 MB   |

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

jlink 运行时约 40MB；App2 图标版本同样提供。

---

Für XuMou erstellt · 2026-12-03 · Version java-swing
