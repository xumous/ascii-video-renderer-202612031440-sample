# 徐某 ASCII 视频工坊 · Node.js 22 网页版（原生 JS）

**README（日本語）**  
作者：徐某（249050433）  
バージョン 1.0 · 2026-12

## 1. 概要

動画や画像をリアルタイムでカラー文字アートに変換します。音声再生、列数・フレームレート・音量・背景の即時調整、FFmpeg
による文字動画・PNG・テキスト出力に対応。文字セルは 4×8 ピクセル、輝度を 48
段階のアンチエイリアス済み階調へ割り当て、縦横比を維持します。全言語版が同じ字形データを共有し、画素単位で同一の結果になります。

## 2. モジュール構成

- **コアエンジン**：字形アトラス、輝度マッピング、色相を保つ色スケーリング、FFmpeg の検出と出力パイプライン。
- **UI 層**：ファイルを開く／ドラッグ＆ドロップ、再生、パラメータ、進捗とエラー表示。公開 API のみを呼びます。
- **出力フロー**：FFmpeg でデコード → 文字グリッドへ縮小 → 文字画を描画 → FFmpeg でエンコード。パイプで接続するためメモリ使用量は動画の長さに依存しません。

## 3. 機能一覧

- MP4/MKV/AVI/MOV/WebM/画像を開く・ドロップ（回転情報も補正）
- 再生／一時停止／停止／シーク、元音声を同期再生
- 列数 10〜800、FPS 1〜60、音量、背景塗りを即時反映
- MP4/MKV 出力（H.264/HEVC、NVENC/QSV/AMF 自動判定、失敗時 CPU）
- 現在フレームを PNG と TXT で保存
- コマンドライン：--probe / --render / --export-text / --export-video

## 4. ビルドと配布

依存関係と Release ビルド：FFmpeg は静的ビルドを圧縮して同梱し、初回起動時に exe と同じ階層の XyxAscii_*_runtime
へ展開します。その他は上記コマンドを参照。

```bat
node --experimental-sea-config sea-config.json
node -e "require('fs').copyFileSync(process.execPath,'XyxAscii_node.exe')"
npx postject XyxAscii_node.exe NODE_SEA_BLOB sea-prep.blob --sentinel-fuse NODE_SEA_FUSE_fce680ab2cc467b6e072b8b5df1996b2
build.bat   # 或 7z SFX 携带 node.exe + ffmpeg
```

## 5. ゼロ依存の確認

ゼロ依存の確認：Python/JDK/.NET/FFmpeg の入っていないオフライン Windows に exe をコピーし、GUI が起動、--probe
が解像度と長さを表示、exe の隣にランタイムフォルダが作成されることを確認します。

## 6. 長動画の修正

長い動画の修正：旧実装は -shortest で終了するため、音声が短いと映像が途中で切れても成功と表示されました。新実装は apad
で音声を延長してから最短ストリームで終了し、実フレーム数を検証（98% 未満は失敗）します。同名ファイルは上書きしません。

## 7. Usage

使い方とトラブル対応：ステータスに FFmpeg 準備完了と表示されることを確認してください。失敗時は理由（エンコーダ不可、フレーム不足、書き込み失敗）を明示します。CLI
は GUI と同等で自動化に適します。

## 8. Run

```
XyxAscii_node.exe（自动打开 http://127.0.0.1:18763/）
curl http://127.0.0.1:18763/api/health
```

---
徐某 · 249050433 · 本项目为课程作业重写，FFmpeg 遵循 GPL/LGPL，字库来自公共领域 font8x8。