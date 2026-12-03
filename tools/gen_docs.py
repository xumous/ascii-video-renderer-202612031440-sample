# -*- coding: utf-8 -*-
"""徐某 ASCII 视频工坊 · 多版本文档生成器
为每个版本生成 7 种语言 × (md / docx / pptx) 的 README，内容包含模块说明、构建命令、
零依赖验证、长视频导出修复说明。所有文档由同一份内容生成，保证多语言一致。
"""
import os
from pathlib import Path

from docx import Document
from docx.shared import Pt, Inches, RGBColor
from docx.enum.text import WD_ALIGN_PARAGRAPH
from pptx import Presentation
from pptx.util import Inches as PInches, Pt as PPt

ROOT = Path(__file__).resolve().parents[1]

# 各版本信息：目录、标题、构建命令、运行命令、截图
VERSIONS = [
    dict(dir="01_python_tk", name="Python 3.14 + Tkinter 桌面版", short="Python/Tkinter",
         build="py -3.14 -m venv .venv\n.venv\\Scripts\\pip install numpy pillow pyinstaller\nbuild.bat   # PyInstaller 打包 + 7z SFX 封装成单文件 exe",
         run="XyxAscii_python.exe 或 .venv\\Scripts\\python src\\main.py",
         cli="XyxAscii_python.exe --probe demo.mp4", shot=""),
    dict(dir="02_java_swing", name="Java 17 + Swing 桌面版", short="Java/Swing",
         build="javac -encoding UTF-8 -d build/classes src/*.java\njar --create --file build/xyx-ascii.jar --main-class Main -C build/classes .\njlink --add-modules java.desktop --strip-debug --compress=2 --output jre\nbuild.bat   # 7z SFX 封装（自带 JRE + FFmpeg）",
         run="XyxAscii_java.exe", cli="XyxAscii_java.exe（GUI）；jre\\bin\\java -jar app.jar --probe demo.mp4",
         shot="assets/screenshot.png"),
    dict(dir="06_vb_winforms", name="Visual Basic .NET 10 + WinForms 桌面版", short="VB.NET",
         build="dotnet publish src/XyxAscii.vbproj -c Release -r win-x64 --self-contained true ^\n  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true ^\n  -p:EnableCompressionInSingleFile=true -o publish/App",
         run="XyxAsciiVb.exe", cli="XyxAsciiVb.exe --probe demo.mp4", shot="assets/screenshot.png"),
    dict(dir="15_jsp_mvc", name="JSP MVC 网页版（Tomcat 10）", short="JSP MVC",
         build="javac -encoding UTF-8 -cp servlet-api.jar -d webapp/WEB-INF/classes src/xyx/core/*.java src/xyx/web/*.java\ncopy webapp 到 Tomcat webapps/ROOT；端口 18767\npython tools/make_sfx.py payload XyxAscii_jsp_runtime ...（Tomcat + JRE + FFmpeg 单文件）",
         run="XyxAscii_jsp.exe（自动打开 http://127.0.0.1:18767/index.jsp）",
         cli="curl http://127.0.0.1:18767/api/health"),
    dict(dir="16_javaee_mvc", name="JavaEE MVC 网页版（纯 Servlet，无 JSP）", short="JavaEE MVC",
         build="javac -encoding UTF-8 -cp servlet-api.jar -d webapp/WEB-INF/classes src/xyx/core/*.java src/xyx/web/*.java\ncopy webapp 到 Tomcat webapps/ROOT；端口 18766\npython tools/make_sfx.py payload XyxAscii_javaee_runtime ...（Tomcat + JRE + FFmpeg 单文件）",
         run="XyxAscii_javaee.exe（自动打开 http://127.0.0.1:18766/）", cli="curl http://127.0.0.1:18766/api/health"),
    dict(dir="05_csharp_winforms", name="C# .NET 10 + WinForms 桌面版", short="C#/WinForms",
         build="dotnet publish src/XyxAscii.csproj -c Release -r win-x64 --self-contained true ^\n  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true ^\n  -p:EnableCompressionInSingleFile=true -o publish/App",
         run="XyxAscii.exe", cli="XyxAscii.exe --probe demo.mp4", shot="assets/screenshot.png"),
    dict(dir="07_node_web_js", name="Node.js 22 网页版（原生 JS）", short="Node/JS",
         build="node --experimental-sea-config sea-config.json\nnode -e \"require('fs').copyFileSync(process.execPath,'XyxAscii_node.exe')\"\nnpx postject XyxAscii_node.exe NODE_SEA_BLOB sea-prep.blob --sentinel-fuse NODE_SEA_FUSE_fce680ab2cc467b6e072b8b5df1996b2\nbuild.bat   # 或 7z SFX 携带 node.exe + ffmpeg",
         run="XyxAscii_node.exe（自动打开 http://127.0.0.1:18763/）", cli="curl http://127.0.0.1:18763/api/health",
         shot=""),
    dict(dir="08_node_web_vue", name="Node.js 22 + Vue 3 网页版", short="Node/Vue",
         build="与 JS 版相同的服务端；前端为本地 vue.global.prod.js，无需 npm install\nbuild.bat 生成单文件 exe（内嵌 node + Vue 页面 + FFmpeg）",
         run="XyxAscii_vue.exe（自动打开 http://127.0.0.1:18764/）", cli="curl http://127.0.0.1:18764/api/health",
         shot=""),
]

# 七种语言的文案：title/intro/modules/features/buildnote/verify/fix/run
L = {
    "zh": dict(
        doc="README（简体中文）", author="作者：徐某（249050433）", version="版本：1.0 · 2026-12",
        intro="把视频或图片实时转换成彩色字符画，支持带声音播放、列数/帧率/音量/背景实时调节，并用 FFmpeg 导出字符视频、当前帧 PNG 与文本字符画。字符格固定 4×8 像素，亮度映射到 48 级抗锯齿梯度，保证画面比例不变；所有语言版本共用同一份字库，效果逐像素一致。",
        modules=[("核心引擎", "负责字库、亮度到字符的映射、颜色缩放（保持色相）、FFmpeg 定位与探测、导出流水线。"),
                 ("界面层", "负责打开/拖放、播放控制、参数面板、进度与错误提示，只通过公开接口调用引擎。"),
                 ("导出流程",
                  "FFmpeg 解码 → 缩放到字符网格 → 本程序渲染字符画 → FFmpeg 编码，两个进程通过管道流式衔接，内存占用与视频长度无关。")],
        features=["打开/拖入 MP4/MKV/AVI/MOV/WebM/图片，自动识别旋转角度", "播放/暂停/停止/拖动进度，原视频声音同步输出",
                  "字符列数 10–800、帧率 1–60、音量、背景填充即时生效",
                  "导出 MP4/MKV：H.264/HEVC，NVENC/QSV/AMF 自动探测，失败回退 CPU", "导出当前帧 PNG 与 TXT 字符画",
                  "命令行模式：--probe / --render / --export-text / --export-video"],
        build="依赖获取与构建（Release）：FFmpeg 采用静态构建，程序内置压缩副本，首次运行释放到 exe 同级的 XyxAscii_*_runtime 目录；其它依赖见上方命令。",
        verify="零依赖验证：把单文件 exe 复制到一台没有安装 Python/JDK/.NET/FFmpeg 的断网 Windows，双击应直接出界面；命令行执行 --probe 应输出分辨率与时长，并在 exe 同级看到运行时目录。",
        fix="长视频导出修复：旧实现用 -shortest 结束封装，音轨比画面短时会把画面截断却仍报完成；新实现先用 apad 把音频补长再取最短流，导出结束校验实际帧数与时长（低于 98% 直接报错），并且同名输出自动改名、绝不覆盖旧文件。",
        usage="使用与排错：先确认状态栏显示“FFmpeg 就绪”；导出失败时界面会给出具体原因（编码器不可用/帧数不足/磁盘写入失败）。命令行参数与图形界面完全等价，便于批处理与自动化测试。",
        slides=["项目简介", "功能清单", "模块与调用关系", "构建与发布", "零依赖验证", "长视频修复"])
    ,
    "en": dict(
        doc="README (English)", author="Author: Xu Mou (249050433)", version="Version 1.0 · 2026-12",
        intro="Converts videos or images into color ASCII art in real time, with audio playback, live controls for columns/FPS/volume/background, and FFmpeg export to ASCII video, PNG and text. Each cell is 4x8 px and luminance maps to a 48-level anti-aliased ramp, preserving the aspect ratio. Every language port shares the same glyph data for pixel-identical output.",
        modules=[("Core engine",
                  "Glyph atlas, luminance mapping, hue-preserving color scaling, FFmpeg discovery/probing and the export pipeline."),
                 ("UI layer",
                  "Open/drag-drop, playback, parameter panel, progress and errors; it only calls public engine APIs."),
                 ("Export flow",
                  "FFmpeg decode -> scale to character grid -> render glyphs -> FFmpeg encode, streamed through pipes so memory use is independent of video length.")],
        features=["Open/drop MP4/MKV/AVI/MOV/WebM/images with rotation handling",
                  "Play/pause/stop/seek with original audio",
                  "Columns 10-800, FPS 1-60, volume and background fill take effect immediately",
                  "Export MP4/MKV in H.264/HEVC with NVENC/QSV/AMF auto-detection and CPU fallback",
                  "Export current frame as PNG and TXT ASCII art",
                  "CLI: --probe / --render / --export-text / --export-video"],
        build="Dependencies and release build: FFmpeg is a static build shipped compressed inside the app and extracted on first run to a sibling XyxAscii_*_runtime folder; see the commands above for the rest.",
        verify="Zero-dependency check: copy the single exe to an offline Windows machine without Python/JDK/.NET/FFmpeg; the GUI must start, --probe must print resolution and duration, and the runtime folder must appear next to the exe.",
        fix="Long-video export fix: the old code ended muxing with -shortest, so a shorter audio track truncated the picture while still reporting success. The new pipeline pads audio with apad, then verifies the real frame count against duration (fails below 98%), and never overwrites an existing output file.",
        usage="Usage and troubleshooting: confirm the status bar shows FFmpeg ready; failures are reported explicitly (encoder unavailable, insufficient frames, disk write error). CLI flags mirror the GUI and are automation-friendly.",
        slides=["Overview", "Features", "Modules & Flow", "Build & Release", "Zero-Dependency Check", "Long-Video Fix"])
    ,
    "ja": dict(
        doc="README（日本語）", author="作者：徐某（249050433）", version="バージョン 1.0 · 2026-12",
        intro="動画や画像をリアルタイムでカラー文字アートに変換します。音声再生、列数・フレームレート・音量・背景の即時調整、FFmpeg による文字動画・PNG・テキスト出力に対応。文字セルは 4×8 ピクセル、輝度を 48 段階のアンチエイリアス済み階調へ割り当て、縦横比を維持します。全言語版が同じ字形データを共有し、画素単位で同一の結果になります。",
        modules=[
            ("コアエンジン", "字形アトラス、輝度マッピング、色相を保つ色スケーリング、FFmpeg の検出と出力パイプライン。"),
            ("UI 層", "ファイルを開く／ドラッグ＆ドロップ、再生、パラメータ、進捗とエラー表示。公開 API のみを呼びます。"),
            ("出力フロー",
             "FFmpeg でデコード → 文字グリッドへ縮小 → 文字画を描画 → FFmpeg でエンコード。パイプで接続するためメモリ使用量は動画の長さに依存しません。")],
        features=["MP4/MKV/AVI/MOV/WebM/画像を開く・ドロップ（回転情報も補正）",
                  "再生／一時停止／停止／シーク、元音声を同期再生", "列数 10〜800、FPS 1〜60、音量、背景塗りを即時反映",
                  "MP4/MKV 出力（H.264/HEVC、NVENC/QSV/AMF 自動判定、失敗時 CPU）", "現在フレームを PNG と TXT で保存",
                  "コマンドライン：--probe / --render / --export-text / --export-video"],
        build="依存関係と Release ビルド：FFmpeg は静的ビルドを圧縮して同梱し、初回起動時に exe と同じ階層の XyxAscii_*_runtime へ展開します。その他は上記コマンドを参照。",
        verify="ゼロ依存の確認：Python/JDK/.NET/FFmpeg の入っていないオフライン Windows に exe をコピーし、GUI が起動、--probe が解像度と長さを表示、exe の隣にランタイムフォルダが作成されることを確認します。",
        fix="長い動画の修正：旧実装は -shortest で終了するため、音声が短いと映像が途中で切れても成功と表示されました。新実装は apad で音声を延長してから最短ストリームで終了し、実フレーム数を検証（98% 未満は失敗）します。同名ファイルは上書きしません。",
        usage="使い方とトラブル対応：ステータスに FFmpeg 準備完了と表示されることを確認してください。失敗時は理由（エンコーダ不可、フレーム不足、書き込み失敗）を明示します。CLI は GUI と同等で自動化に適します。",
        slides=["概要", "機能一覧", "モジュール構成", "ビルドと配布", "ゼロ依存の確認", "長動画の修正"])
    ,
    "fr": dict(
        doc="README (Français)", author="Auteur : Xu Mou (249050433)", version="Version 1.0 · 2026-12",
        intro="Convertit en temps réel vidéos et images en art ASCII couleur, avec lecture audio, réglage immédiat des colonnes/FPS/volume/fond, et export FFmpeg en vidéo ASCII, PNG et texte. Chaque cellule fait 4×8 px et la luminance est mappée sur 48 niveaux anticrénelés, en conservant le ratio. Tous les ports partagent les mêmes données de glyphes pour un rendu identique au pixel près.",
        modules=[("Moteur",
                  "Atlas de glyphes, mappage de luminance, mise à l'échelle des couleurs à teinte constante, détection FFmpeg et pipeline d'export."),
                 ("Interface",
                  "Ouverture/glisser-déposer, lecture, panneau de paramètres, progression et erreurs ; elle n'appelle que l'API publique."),
                 ("Flux d'export",
                  "Décodage FFmpeg → réduction à la grille → rendu des glyphes → encodage FFmpeg, en flux par tubes : la mémoire ne dépend pas de la durée.")],
        features=["Ouvrir/glisser MP4/MKV/AVI/MOV/WebM/images avec correction de rotation",
                  "Lecture/pause/stop/déplacement, audio d'origine synchronisé",
                  "Colonnes 10–800, FPS 1–60, volume et fond appliqués immédiatement",
                  "Export MP4/MKV H.264/HEVC, NVENC/QSV/AMF auto puis repli CPU",
                  "Export de l'image courante en PNG et TXT",
                  "Ligne de commande : --probe / --render / --export-text / --export-video"],
        build="Dépendances et build Release : FFmpeg est une version statique embarquée compressée, extraite au premier lancement dans un dossier XyxAscii_*_runtime à côté de l'exe ; voir les commandes ci-dessus.",
        verify="Vérification zéro dépendance : copier l'exe sur un Windows hors ligne sans Python/JDK/.NET/FFmpeg ; l'interface doit démarrer, --probe doit afficher résolution et durée, et le dossier d'exécution doit apparaître à côté de l'exe.",
        fix="Correctif des longues vidéos : l'ancien code terminait avec -shortest, ce qui coupait l'image si l'audio était plus court tout en annonçant un succès. Le nouveau pipeline complète l'audio avec apad, vérifie le nombre réel d'images (échec sous 98 %) et n'écrase jamais un fichier existant.",
        usage="Utilisation et dépannage : vérifiez que la barre d'état indique FFmpeg prêt ; les erreurs sont explicites (encodeur indisponible, images insuffisantes, écriture disque). La CLI est équivalente à l'interface.",
        slides=["Présentation", "Fonctionnalités", "Modules et flux", "Build et diffusion",
                "Vérification zéro dépendance", "Correctif longues vidéos"])
    ,
    "ko": dict(
        doc="README (한국어)", author="저자: 쒸모우(徐某, 249050433)", version="버전 1.0 · 2026-12",
        intro="동영상과 이미지를 실시간으로 컬러 문자 아트로 변환합니다. 소리 재생, 열 수/프레임률/음량/배경 즉시 조절, FFmpeg를 이용한 문자 동영상·PNG·텍스트 내보내기를 지원합니다. 문자 셀은 4×8픽셀이며 밝기를 48단계 안티에일리어싱 그라데이션에 매핑해 화면 비율을 유지합니다. 모든 언어 버전이 같은 글리프 데이터를 공유해 픽셀 단위로 동일하게 보입니다.",
        modules=[("핵심 엔진", "글리프 아틀라스, 밝기 매핑, 색상 유지 색조정, FFmpeg 탐색과 내보내기 파이프라인."),
                 ("UI 계층", "열기/드래그 앤 드롭, 재생, 파라미터 패널, 진행률과 오류 표시. 공개 API만 호출합니다."),
                 ("내보내기 흐름", "FFmpeg 디코드 → 문자 그리드로 축소 → 문자 렌더 → FFmpeg 인코드. 파이프로 연결해 메모리 사용량이 영상 길이와 무관합니다.")],
        features=["MP4/MKV/AVI/MOV/WebM/이미지 열기·드롭(회전 보정)", "재생/일시정지/정지/탐색, 원본 소리 동기 재생",
                  "열 수 10–800, FPS 1–60, 음량, 배경 채우기 즉시 반영", "MP4/MKV 내보내기(H.264/HEVC, NVENC/QSV/AMF 자동, 실패 시 CPU)",
                  "현재 프레임을 PNG와 TXT로 저장", "명령줄: --probe / --render / --export-text / --export-video"],
        build="의존성과 Release 빌드: FFmpeg 정적 빌드를 압축해 내장하고 첫 실행 시 exe 옆의 XyxAscii_*_runtime 폴더로 풉니다. 나머지는 위 명령을 참고하세요.",
        verify="무의존성 검증: Python/JDK/.NET/FFmpeg가 없는 오프라인 Windows에 exe를 복사합니다. GUI가 실행되고 --probe가 해상도와 길이를 출력하며 exe 옆에 런타임 폴더가 생성되어야 합니다.",
        fix="긴 영상 수정: 기존 코드는 -shortest로 종료해 오디오가 짧으면 영상이 잘려도 성공으로 표시했습니다. 새 구현은 apad로 오디오를 늘린 뒤 실제 프레임 수를 검증(98% 미만 실패)하고 같은 이름 파일을 덮어쓰지 않습니다.",
        usage="사용과 문제 해결: 상태 표시줄에 FFmpeg 준비 완료가 보이는지 확인하세요. 실패 시 이유(인코더 불가, 프레임 부족, 디스크 쓰기 실패)를 명확히 표시합니다. CLI는 GUI와 동일합니다.",
        slides=["소개", "기능 목록", "모듈과 흐름", "빌드와 배포", "무의존성 검증", "긴 영상 수정"])
    ,
    "de": dict(
        doc="README (Deutsch)", author="Autor: Xu Mou (249050433)", version="Version 1.0 · 2026-12",
        intro="Wandelt Videos und Bilder in Echtzeit in farbige ASCII-Kunst um: Audiowiedergabe, sofortige Regelung von Spalten/FPS/Lautstärke/Hintergrund sowie FFmpeg-Export als ASCII-Video, PNG und Text. Jede Zelle ist 4×8 px, die Helligkeit wird auf 48 geglättete Stufen abgebildet, das Seitenverhältnis bleibt erhalten. Alle Sprachversionen teilen dieselben Glyphdaten für pixelgleiche Ergebnisse.",
        modules=[("Kern-Engine",
                  "Glyphenatlas, Helligkeitszuordnung, farbtongerechte Farbskalierung, FFmpeg-Erkennung und Export-Pipeline."),
                 ("UI-Schicht",
                  "Öffnen/Drag-and-Drop, Wiedergabe, Parameter, Fortschritt und Fehler; ruft nur öffentliche APIs auf."),
                 ("Exportablauf",
                  "FFmpeg-Dekodierung → Skalierung aufs Zeichenraster → Glyphenrendering → FFmpeg-Encoding, per Pipe verbunden; der Speicherbedarf ist unabhängig von der Videolänge.")],
        features=["MP4/MKV/AVI/MOV/WebM/Bilder öffnen oder ziehen (Rotation wird korrigiert)",
                  "Abspielen/Pause/Stopp/Spulen mit Originalton",
                  "Spalten 10–800, FPS 1–60, Lautstärke und Hintergrund wirken sofort",
                  "Export als MP4/MKV (H.264/HEVC, NVENC/QSV/AMF automatisch, CPU-Fallback)",
                  "Aktuelles Bild als PNG und TXT",
                  "Kommandozeile: --probe / --render / --export-text / --export-video"],
        build="Abhängigkeiten und Release-Build: FFmpeg liegt als komprimierte statische Version bei und wird beim ersten Start in einen Ordner XyxAscii_*_runtime neben der exe entpackt; Rest siehe Befehle oben.",
        verify="Null-Abhängigkeits-Test: exe auf ein Offline-Windows ohne Python/JDK/.NET/FFmpeg kopieren; GUI muss starten, --probe Auflösung und Dauer ausgeben und der Laufzeitordner neben der exe entstehen.",
        fix="Korrektur für lange Videos: Der alte Code beendete mit -shortest, wodurch eine kürzere Tonspur das Bild abschnitt, aber Erfolg meldete. Die neue Pipeline verlängert Audio mit apad, prüft die tatsächliche Bildanzahl (Fehler unter 98 %) und überschreibt keine vorhandene Datei.",
        usage="Nutzung und Fehlersuche: Statusleiste muss FFmpeg bereit zeigen; Fehler werden konkret gemeldet (Encoder nicht verfügbar, zu wenige Frames, Schreibfehler). Die CLI entspricht der GUI.",
        slides=["Überblick", "Funktionen", "Module und Ablauf", "Build und Release", "Null-Abhängigkeits-Test",
                "Langvideo-Korrektur"])
    ,
    "ru": dict(
        doc="README (Русский)", author="Автор: Сюй Моу (徐某, 249050433)", version="Версия 1.0 · 2026-12",
        intro="Преобразует видео и изображения в цветную ASCII-графику в реальном времени: воспроизведение со звуком, мгновенная настройка столбцов/FPS/громкости/фона и экспорт через FFmpeg в ASCII-видео, PNG и текст. Ячейка символа 4×8 px, яркость отображается на 48 сглаженных уровней, пропорции сохраняются. Все языковые версии используют одни и те же данные глифов, поэтому результат совпадает попиксельно.",
        modules=[("Ядро",
                  "Атлас глифов, отображение яркости, масштабирование цвета с сохранением оттенка, поиск FFmpeg и конвейер экспорта."),
                 ("Интерфейс",
                  "Открытие/перетаскивание, воспроизведение, панель параметров, прогресс и ошибки; вызывает только публичный API."),
                 ("Экспорт",
                  "Декодирование FFmpeg → масштабирование к сетке → отрисовка символов → кодирование FFmpeg; обмен через каналы, память не зависит от длительности.")],
        features=["Открытие/перетаскивание MP4/MKV/AVI/MOV/WebM/изображений с учётом поворота",
                  "Воспроизведение/пауза/стоп/перемотка со звуком",
                  "Столбцы 10–800, FPS 1–60, громкость и фон применяются сразу",
                  "Экспорт MP4/MKV (H.264/HEVC, авто NVENC/QSV/AMF, откат на CPU)",
                  "Сохранение текущего кадра в PNG и TXT",
                  "Командная строка: --probe / --render / --export-text / --export-video"],
        build="Зависимости и Release-сборка: FFmpeg поставляется сжатым статическим бинарником и при первом запуске распаковывается в папку XyxAscii_*_runtime рядом с exe; остальное — в командах выше.",
        verify="Проверка нулевых зависимостей: скопируйте exe на офлайн-Windows без Python/JDK/.NET/FFmpeg; интерфейс должен запуститься, --probe вывести разрешение и длительность, а рядом появиться папка среды выполнения.",
        fix="Исправление длинных видео: старый код завершал мультиплексирование через -shortest, поэтому короткая дорожка обрезала видео, но сообщалось об успехе. Новый конвейер удлиняет звук через apad, проверяет фактическое число кадров (ошибка ниже 98%) и никогда не перезаписывает файл.",
        usage="Использование и устранение неполадок: в строке состояния должно быть «FFmpeg готов»; причины сбоев выводятся явно (кодек недоступен, мало кадров, ошибка записи). CLI полностью соответствует GUI.",
        slides=["Обзор", "Возможности", "Модули и поток", "Сборка и выпуск", "Проверка зависимостей",
                "Исправление длинных видео"])
}


def md_for(v, t):
    """生成 Markdown 文本。"""
    out = [f"# 徐某 ASCII 视频工坊 · {v['name']}", ""]
    out.append(f"**{t['doc']}**  ")
    out.append(f"{t['author']}  ")
    out.append(f"{t['version']}")
    out.append("")
    out.append("## 1. " + ("项目简介" if t is L['zh'] else t['slides'][0]))
    out.append(t['intro'])
    out.append("")
    out.append("## 2. " + ("模块与调用关系" if t is L['zh'] else t['slides'][2]))
    for name, desc in t['modules']:
        out.append(f"- **{name}**：{desc}")
    out.append("")
    out.append("## 3. " + ("功能清单" if t is L['zh'] else t['slides'][1]))
    for f in t['features']:
        out.append(f"- {f}")
    out.append("")
    out.append("## 4. " + ("依赖获取与构建" if t is L['zh'] else t['slides'][3]))
    out.append(t['build'])
    out.append("")
    out.append("```bat")
    out.append(v['build'])
    out.append("```")
    out.append("")
    out.append("## 5. " + ("零依赖运行验证" if t is L['zh'] else t['slides'][4]))
    out.append(t['verify'])
    out.append("")
    out.append("## 6. " + ("长视频导出修复" if t is L['zh'] else t['slides'][5]))
    out.append(t['fix'])
    out.append("")
    out.append("## 7. " + ("使用与排错" if t is L['zh'] else "Usage"))
    out.append(t['usage'])
    out.append("")
    out.append("## 8. " + ("运行命令" if t is L['zh'] else "Run"))
    out.append("```")
    out.append(v['run'])
    out.append(v['cli'])
    out.append("```")
    out.append("")
    out.append("---")
    out.append("徐某 · 249050433 · 本项目为课程作业重写，FFmpeg 遵循 GPL/LGPL，字库来自公共领域 font8x8。")
    return "\n".join(out)


def docx_for(v, t, path, img):
    """生成 Word 文档。"""
    d = Document()
    st = d.styles['Normal']
    st.font.name = 'Microsoft YaHei'
    st.font.size = Pt(10.5)
    d.add_heading(f"徐某 ASCII 视频工坊 · {v['name']}", 0)
    p = d.add_paragraph(f"{t['doc']}\n{t['author']}\n{t['version']}")
    p.alignment = WD_ALIGN_PARAGRAPH.LEFT
    d.add_heading(t['slides'][0], level=1)
    d.add_paragraph(t['intro'])
    if img and Path(img).is_file():
        d.add_picture(str(img), width=Inches(6.0))
        d.add_paragraph("图 1  运行界面")
    d.add_heading(t['slides'][2], level=1)
    for name, desc in t['modules']:
        d.add_paragraph(f"{name}：{desc}", style='List Bullet')
    d.add_heading(t['slides'][1], level=1)
    for f in t['features']:
        d.add_paragraph(f, style='List Bullet')
    d.add_heading(t['slides'][3], level=1)
    d.add_paragraph(t['build'])
    for line in v['build'].splitlines():
        r = d.add_paragraph(line)
        r.runs[0].font.name = 'Consolas'
        r.runs[0].font.size = Pt(9)
    d.add_heading(t['slides'][4], level=1)
    d.add_paragraph(t['verify'])
    d.add_heading(t['slides'][5], level=1)
    d.add_paragraph(t['fix'])
    d.add_heading("Usage" if t is not L['zh'] else "使用与排错", level=1)
    d.add_paragraph(t['usage'])
    d.add_heading("Run" if t is not L['zh'] else "运行命令", level=1)
    for line in (v['run'] + "\n" + v['cli']).splitlines():
        r = d.add_paragraph(line)
        r.runs[0].font.name = 'Consolas'
        r.runs[0].font.size = Pt(9)
    d.add_paragraph("")
    d.add_paragraph("徐某 · 249050433 · FFmpeg GPL/LGPL · font8x8 public domain")
    d.save(path)


def pptx_for(v, t, path, img):
    """生成 PPT。"""
    prs = Presentation()
    s = prs.slides.add_slide(prs.slide_layouts[0])
    s.shapes.title.text = "徐某 ASCII 视频工坊"
    s.placeholders[1].text = f"{v['name']}\n{t['author']}\n{t['version']}"
    s2 = prs.slides.add_slide(prs.slide_layouts[1])
    s2.shapes.title.text = t['slides'][0]
    s2.placeholders[1].text = t['intro']
    s3 = prs.slides.add_slide(prs.slide_layouts[1])
    s3.shapes.title.text = t['slides'][1]
    tf = s3.placeholders[1].text_frame
    tf.text = t['features'][0]
    for f in t['features'][1:]:
        p = tf.add_paragraph();
        p.text = f;
        p.level = 0
    s4 = prs.slides.add_slide(prs.slide_layouts[1])
    s4.shapes.title.text = t['slides'][2]
    tf = s4.placeholders[1].text_frame
    tf.text = f"{t['modules'][0][0]}: {t['modules'][0][1]}"
    for name, desc in t['modules'][1:]:
        p = tf.add_paragraph();
        p.text = f"{name}: {desc}"
    s5 = prs.slides.add_slide(prs.slide_layouts[1])
    s5.shapes.title.text = t['slides'][3]
    tf = s5.placeholders[1].text_frame
    tf.text = t['build']
    for line in v['build'].splitlines()[:6]:
        p = tf.add_paragraph();
        p.text = line;
        p.level = 1
    s6 = prs.slides.add_slide(prs.slide_layouts[1])
    s6.shapes.title.text = t['slides'][4]
    s6.placeholders[1].text = t['verify']
    s7 = prs.slides.add_slide(prs.slide_layouts[1])
    s7.shapes.title.text = t['slides'][5]
    s7.placeholders[1].text = t['fix']
    if img and Path(img).is_file():
        s8 = prs.slides.add_slide(prs.slide_layouts[5])
        s8.shapes.title.text = "Screenshot / 运行截图"
        s8.shapes.add_picture(str(img), PInches(0.8), PInches(1.4), width=PInches(8.4))
    prs.save(path)


if __name__ == "__main__":
    for v in VERSIONS:
        d = ROOT / "versions" / v['dir']
        d.mkdir(parents=True, exist_ok=True)
        img = (ROOT / "versions" / v['dir'] / v.get('shot', '')) if v.get('shot') else ""
        for code, t in L.items():
            md = md_for(v, t)
            (d / ("README.md" if code == "zh" else f"README.{code}.md")).write_text(md, encoding="utf-8")
            docx_for(v, t, d / ("README.docx" if code == "zh" else f"README.{code}.docx"), img)
            pptx_for(v, t, d / ("README.ppt" if code == "zh" else f"README.{code}.ppt"), img)
        print("docs ->", d)
