# 徐某 ASCII 视频工坊 · JavaEE MVC 网页版（纯 Servlet，无 JSP）

**README (Deutsch)**  
Autor: Xu Mou (249050433)  
Version 1.0 · 2026-12

## 1. Überblick

Wandelt Videos und Bilder in Echtzeit in farbige ASCII-Kunst um: Audiowiedergabe, sofortige Regelung von
Spalten/FPS/Lautstärke/Hintergrund sowie FFmpeg-Export als ASCII-Video, PNG und Text. Jede Zelle ist 4×8 px, die
Helligkeit wird auf 48 geglättete Stufen abgebildet, das Seitenverhältnis bleibt erhalten. Alle Sprachversionen teilen
dieselben Glyphdaten für pixelgleiche Ergebnisse.

## 2. Module und Ablauf

- **Kern-Engine**：Glyphenatlas, Helligkeitszuordnung, farbtongerechte Farbskalierung, FFmpeg-Erkennung und
  Export-Pipeline.
- **UI-Schicht**：Öffnen/Drag-and-Drop, Wiedergabe, Parameter, Fortschritt und Fehler; ruft nur öffentliche APIs auf.
- **Exportablauf**：FFmpeg-Dekodierung → Skalierung aufs Zeichenraster → Glyphenrendering → FFmpeg-Encoding, per Pipe
  verbunden; der Speicherbedarf ist unabhängig von der Videolänge.

## 3. Funktionen

- MP4/MKV/AVI/MOV/WebM/Bilder öffnen oder ziehen (Rotation wird korrigiert)
- Abspielen/Pause/Stopp/Spulen mit Originalton
- Spalten 10–800, FPS 1–60, Lautstärke und Hintergrund wirken sofort
- Export als MP4/MKV (H.264/HEVC, NVENC/QSV/AMF automatisch, CPU-Fallback)
- Aktuelles Bild als PNG und TXT
- Kommandozeile: --probe / --render / --export-text / --export-video

## 4. Build und Release

Abhängigkeiten und Release-Build: FFmpeg liegt als komprimierte statische Version bei und wird beim ersten Start in
einen Ordner XyxAscii_*_runtime neben der exe entpackt; Rest siehe Befehle oben.

```bat
javac -encoding UTF-8 -cp servlet-api.jar -d webapp/WEB-INF/classes src/xyx/core/*.java src/xyx/web/*.java
copy webapp 到 Tomcat webapps/ROOT；端口 18766
python tools/make_sfx.py payload XyxAscii_javaee_runtime ...（Tomcat + JRE + FFmpeg 单文件）
```

## 5. Null-Abhängigkeits-Test

Null-Abhängigkeits-Test: exe auf ein Offline-Windows ohne Python/JDK/.NET/FFmpeg kopieren; GUI muss starten, --probe
Auflösung und Dauer ausgeben und der Laufzeitordner neben der exe entstehen.

## 6. Langvideo-Korrektur

Korrektur für lange Videos: Der alte Code beendete mit -shortest, wodurch eine kürzere Tonspur das Bild abschnitt, aber
Erfolg meldete. Die neue Pipeline verlängert Audio mit apad, prüft die tatsächliche Bildanzahl (Fehler unter 98 %) und
überschreibt keine vorhandene Datei.

## 7. Usage

Nutzung und Fehlersuche: Statusleiste muss FFmpeg bereit zeigen; Fehler werden konkret gemeldet (Encoder nicht
verfügbar, zu wenige Frames, Schreibfehler). Die CLI entspricht der GUI.

## 8. Run

```
XyxAscii_javaee.exe（自动打开 http://127.0.0.1:18766/）
curl http://127.0.0.1:18766/api/health
```

---
徐某 · 249050433 · 本项目为课程作业重写，FFmpeg 遵循 GPL/LGPL，字库来自公共领域 font8x8。