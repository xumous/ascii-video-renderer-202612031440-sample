# ASCII-видеорендерер Сюй Моу — Java Swing 桌面版

**Кроссплатформенная переработка · Java 19、Swing、jlink 运行时、C 启动器、自解压壳**

语言 / Language / 言語 / Langue / 언어 / Sprache / Язык: 中文 | English | 日本語 | Français | 한국어 | Deutsch | Русский

![ASCII sample](docs/ascii_sample.png)

## Возможности

- Открытие или перетаскивание видео (mp4/avi/mkv/mov/wmv/flv/webm/m4v…) и изображений (bmp/png/jpg/gif/webp).
- Воспроизведение ASCII / пауза / стоп, исходный звук, громкость 0-100.
- 10-800 столбцов символов (по умолчанию 300), ячейки 4×8, пропорции сохраняются.
- Частота обновления 1-60 fps (по умолчанию 24); заливка фона.
- Сохранение текущего ASCII-кадра в PNG/JPEG; экспорт кадра в TXT.
- Экспорт всего видео: H.264/HEVC, MP4/MKV, три уровня качества, NVENC/QSV/AMF с откатом на CPU, звук, прогресс и
  отмена.
- Исправление длинных видео: звук дополняется, длительность видео определяет конец; двойная проверка кадров и времени,
  обрезанный файл не считается готовым.
- Одинаковые имена получают _1/_2, перезапись запрещена; временный файл и атомарное переименование.
- Перетаскивание, горячие клавиши (Ctrl+O/S/E/T, пробел, Ctrl+Q), окно «О программе», подпись 徐某.

## Модули и связи вызовов

| Модуль / файл                           | Роль            | Назначение                                                                |
|-----------------------------------------|-----------------|---------------------------------------------------------------------------|
| `src/xumou/ascii/XuMouAsciiEngine.java` | Движок рендера  | Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation |
| `src/xumou/ascii/FFmpegTools.java`      | Медиа/ffmpeg    | Locate bundled ffmpeg, probe media, test encoders                         |
| `src/xumou/ascii/PlaybackEngine.java`   | Воспроизведение | Decode rawvideo frames and play original audio                            |
| `src/xumou/ascii/VideoExporter.java`    | Экспорт         | Two-process export pipeline with frame/duration validation                |
| `src/xumou/ascii/MainWindow.java`       | Интерфейс       | Window, canvas, controls, dialogs                                         |
| `src/xumou/ascii/ExportDialog.java`     | Интерфейс       | Window, canvas, controls, dialogs                                         |
| `src/xumou/ascii/Main.java`             | Вход/CLI        | Entry point, command-line self-test and export                            |

Цепочка вызовов: UI → воспроизведение → медиа → встроенный ffmpeg; UI → экспорт → движок рендера → два канала ffmpeg;
CLI → движок/экспорт. Все пути используют один атлас и функции рендера.

## Зависимости и сборка (Release / статическая среда)

Зависимости: ffmpeg/ffprobe/ffplay — сборка, совместимая с FFmpeg n9.0.2, лежит в папке ffmpeg/ каждой версии. На
целевой машине ничего устанавливать не нужно.

Проверенные команды сборки:

```bat
C:\Java2025\jdk-19.0.2\bin\javac.exe -encoding UTF-8 -d classes (源文件列表); C:\Java2025\jdk-19.0.2\bin\jar.exe --create --file app.jar --main-class xumou.ascii.Main -C classes .; jlink --add-modules java.desktop --output runtime; gcc -O2 -s -municode -mwindows native\launcher.c -o dist\xumou-launcher.exe; python ..\shared\pack_sfx.py --folder dist_pack --entry xumou-launcher.exe --output dist_app\XyxAsciiJava_App.exe --icon assets\App.ico
```

## Запуск и проверка без зависимостей

Запуск из исходников:

```bat
dist_app\XyxAsciiJava_App.exe
```

Проверка офлайн (Windows 10/11 x64): скопировать одиночный exe из dist_app в любую папку чистой машины, запустить
--selftest, код возврата 0. При первом запуске создаётся только папка <exe>_runtime рядом с exe.

-
    1. Скопировать одиночный exe из dist_app на целевую машину (среда не нужна).
-
    2. Дважды щёлкнуть и перетащить тестовое видео.
-
    3. Файл → Экспорт ASCII-видео, выбрать путь, дождаться 100%.
-
    4. CLI: exe --selftest; код 0 означает успех.

## Исправление экспорта длинных видео

1. Причина: в оригинале был только -shortest, вывод обрезался на более короткой аудиодорожке, но ffmpeg завершался
   нормально.
2. Исправление 1: -af apad дополняет звук, -shortest завершает по длине видео.
3. Исправление 2: подсчёт кадров; меньше ожидаемого (длительность×fps)×0,98 → «экспорт прерван», частичный файл
   удаляется.
4. Исправление 3: после кодирования повторная проверка длительности (допуск 1,5%).
5. Исправление 4: временный файл и атомарное переименование; одинаковые имена получают _1/_2.
6. Исправление 5: отмена/ошибка завершает оба процесса и очищает файлы; 64-битные счётчики и потоковая обработка.

## Артефакты выпуска

Реально присутствующие артефакты (размеры на момент генерации):

| File                                        | Size     |
|---------------------------------------------|----------|
| `java-swing/dist_app/XyxAsciiJava_App.exe`  | 678.4 MB |
| `java-swing/dist_app/XyxAsciiJava_App2.exe` | 678.4 MB |
| `java-swing/dist/xumou-launcher.exe`        | 0.0 MB   |

## Частые вопросы

**ffmpeg не найден?**

Проверьте ffmpeg/ffmpeg.exe рядом с exe или в распакованной _runtime; можно указать вручную в окне экспорта.

**Экспорт идёт долго?**

Длинные видео рендерятся покадрово (24 fps); прогресс виден, отмена не оставляет частичных файлов.

**Результат короче источника?**

Версия проверяет и кадры, и длительность; при аномалии сообщает «экспорт прерван».

**Работает ли в Linux?**

Исходники переносимы; эта сборка проверена в Windows. В Linux пересоберите нативной цепочкой.

## Известные ограничения

jlink 运行时约 40MB；App2 图标版本同样提供。

---

Создано для Сюй Моу · 2026-12-03 · версия java-swing
