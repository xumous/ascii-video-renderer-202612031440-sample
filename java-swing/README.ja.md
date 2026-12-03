# 徐某 ASCII 動画レンダラー — Java Swing 桌面版

**全プラットフォーム書き直し · Java 19、Swing、jlink 运行时、C 启动器、自解压壳**

语言 / Language / 言語 / Langue / 언어 / Sprache / Язык: 中文 | English | 日本語 | Français | 한국어 | Deutsch | Русский

![ASCII sample](docs/ascii_sample.png)

## 機能一覧

- 動画（mp4/avi/mkv/mov/wmv/flv/webm/m4v…）や画像（bmp/png/jpg/gif/webp）を開く／ドラッグ＆ドロップ。
- ASCII 再生／一時停止／停止、元音声、音量 0〜100。
- 文字列数 10〜800（既定 300）、文字セルは 4×8 固定、縦横比を維持。
- 更新フレームレート 1〜60 fps（既定 24）、背景色塗りつぶしの切替。
- 現在の ASCII 画を PNG/JPEG で保存、TXT で出力。
- 動画全体を出力：H.264/HEVC、MP4/MKV、品質 3 段階、NVENC/QSV/AMF から CPU へ自動フォールバック、音声、進捗とキャンセル。
- 長動画の修正：音声を無音で補間し動画長で終了、フレーム数と再生時間を二重検証、途中ファイルを「完了」と誤報告しない。
- 同名出力は _1/_2 を自動付与し上書きしない。一時ファイル＋原子的リネーム。
- ドラッグ＆ドロップ、ショートカット（Ctrl+O/S/E/T、Space、Ctrl+Q）、About ダイアログ、作者「徐某」。

## モジュールと呼び出し関係

| モジュール / ファイル                            | 役割          | 責務                                                                        |
|-----------------------------------------|-------------|---------------------------------------------------------------------------|
| `src/xumou/ascii/XuMouAsciiEngine.java` | 描画エンジン      | Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation |
| `src/xumou/ascii/FFmpegTools.java`      | メディア/ffmpeg | Locate bundled ffmpeg, probe media, test encoders                         |
| `src/xumou/ascii/PlaybackEngine.java`   | 再生          | Decode rawvideo frames and play original audio                            |
| `src/xumou/ascii/VideoExporter.java`    | 出力          | Two-process export pipeline with frame/duration validation                |
| `src/xumou/ascii/MainWindow.java`       | 画面          | Window, canvas, controls, dialogs                                         |
| `src/xumou/ascii/ExportDialog.java`     | 画面          | Window, canvas, controls, dialogs                                         |
| `src/xumou/ascii/Main.java`             | 入口/CLI      | Entry point, command-line self-test and export                            |

呼び出し関係：UI → 再生 → メディア → 同梱 ffmpeg；UI → 出力 → 描画エンジン → ffmpeg 二重パイプ；CLI →
エンジン/出力。すべて同じ図集と描画関数を共有します。

## 依存関係とビルド（Release / 静的ランタイム）

依存：ffmpeg/ffprobe/ffplay は FFmpeg n9.0.2 互換ビルドを各版の ffmpeg/ に同梱。ターゲット PC に何もインストール不要です。

実際に検証したビルドコマンド：

```bat
C:\Java2025\jdk-19.0.2\bin\javac.exe -encoding UTF-8 -d classes (源文件列表); C:\Java2025\jdk-19.0.2\bin\jar.exe --create --file app.jar --main-class xumou.ascii.Main -C classes .; jlink --add-modules java.desktop --output runtime; gcc -O2 -s -municode -mwindows native\launcher.c -o dist\xumou-launcher.exe; python ..\shared\pack_sfx.py --folder dist_pack --entry xumou-launcher.exe --output dist_app\XyxAsciiJava_App.exe --icon assets\App.ico
```

## 実行とゼロ依存検証

ソースから実行：

```bat
dist_app\XyxAsciiJava_App.exe
```

ゼロ依存検証（オフライン Windows 10/11 x64）：dist_app の単一 exe を新しい PC の任意フォルダへコピーし、--selftest で終了コード
0 を確認。初回のみ exe と同じ場所に <exe名>_runtime を作成します。

-
    1. dist_app の単一 exe を対象 PC へコピー（ランタイム不要）。
-
    2. ダブルクリックしてテスト動画をドラッグすると ASCII 再生が始まります。
-
    3. ファイル→ASCII 動画を出力 で保存先を選び、100% まで待ちます。
-
    4. コマンドライン：exe --selftest が 0 を返せば合格。

## 長動画出力の修正

1. 原因：元版は裸の -shortest を使い、短い音声ストリームで出力が切れても ffmpeg は正常終了していました。
2. 修正 1：-af apad で音声を補間し、-shortest で動画長を終了条件にします。
3. 修正 2：フレーム数を数え、期待値(duration×fps)×0.98 未満なら「出力中断」として部分ファイルを削除。
4. 修正 3：出力後に ffprobe で再生時間を再確認（許容 1.5%）。
5. 修正 4：一時ファイル＋原子的リネーム、同名は _1/_2 で上書き禁止。
6. 修正 5：キャンセル/異常時は二つの子プロセスを終了し一時ファイルを削除。64 ビット計数とストリーム処理で省メモリ。

## 配布物

プロジェクトに実在する成果物（サイズは生成時点）：

| File                                        | Size     |
|---------------------------------------------|----------|
| `java-swing/dist_app/XyxAsciiJava_App.exe`  | 678.4 MB |
| `java-swing/dist_app/XyxAsciiJava_App2.exe` | 678.4 MB |
| `java-swing/dist/xumou-launcher.exe`        | 0.0 MB   |

## よくある質問

**ffmpeg が見つからない**

exe と同じ場所か解凍した _runtime に ffmpeg/ffmpeg.exe があるか確認。出力ダイアログで手動指定も可能。

**出力が長い**

長動画は 24fps で 1 フレームずつ描画します。進捗表示とキャンセルがあり、途中ファイルは残りません。

**出力が元より短い**

本版はフレーム数と時間を二重検証し、異常なら「出力中断」と明示します。

**Linux で動く？**

デスクトップ版のソースは移植可能です。本ビルドは Windows で検証済み。Linux ではネイティブツールチェーンで再ビルドしてください。

## 既知の制限

jlink 运行时约 40MB；App2 图标版本同样提供。

---

徐某 作成 · 2026-12-03 · バージョン java-swing
