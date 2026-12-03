# 쉬모우(徐某) ASCII 영상 렌더러 — Java Swing 桌面版

**전 플랫폼 재작성 · Java 19、Swing、jlink 运行时、C 启动器、自解压壳**

语言 / Language / 言語 / Langue / 언어 / Sprache / Язык: 中文 | English | 日本語 | Français | 한국어 | Deutsch | Русский

![ASCII sample](docs/ascii_sample.png)

## 기능 목록

- 영상(mp4/avi/mkv/mov/wmv/flv/webm/m4v…) 또는 이미지(bmp/png/jpg/gif/webp) 열기/드래그.
- ASCII 재생/일시정지/정지, 원음, 볼륨 0~100.
- 문자 열 10~800(기본 300), 문자 셀 4×8 고정, 화면 비율 유지.
- 새로고침 1~60fps(기본 24), 배경색 채우기 옵션.
- 현재 ASCII 화면을 PNG/JPEG로 저장, TXT로 내보내기.
- 전체 영상 내보내기: H.264/HEVC, MP4/MKV, 품질 3단계, NVENC/QSV/AMF→CPU 자동 대체, 오디오, 진행/취소.
- 긴 영상 수정: 오디오 무음 보충 후 영상 길이로 종료, 프레임/시간 이중 검증, 잘린 파일을 완료로 보고하지 않음.
- 같은 이름 내보내기는 _1/_2 자동 부여, 덮어쓰지 않음; 임시 파일+원자적 이름 변경.
- 드래그, 단축키(Ctrl+O/S/E/T, Space, Ctrl+Q), 정보 대화상자, 서명 徐某.

## 모듈과 호출 관계

| 모듈 / 파일                                 | 역할         | 책임                                                                        |
|-----------------------------------------|------------|---------------------------------------------------------------------------|
| `src/xumou/ascii/XuMouAsciiEngine.java` | 렌더 엔진      | Atlas lookup, brightness mapping, 4x8 cell composition and TXT generation |
| `src/xumou/ascii/FFmpegTools.java`      | 미디어/ffmpeg | Locate bundled ffmpeg, probe media, test encoders                         |
| `src/xumou/ascii/PlaybackEngine.java`   | 재생         | Decode rawvideo frames and play original audio                            |
| `src/xumou/ascii/VideoExporter.java`    | 내보내기       | Two-process export pipeline with frame/duration validation                |
| `src/xumou/ascii/MainWindow.java`       | 화면         | Window, canvas, controls, dialogs                                         |
| `src/xumou/ascii/ExportDialog.java`     | 화면         | Window, canvas, controls, dialogs                                         |
| `src/xumou/ascii/Main.java`             | 진입/CLI     | Entry point, command-line self-test and export                            |

호출 관계: UI → 재생 → 미디어 → 내장 ffmpeg; UI → 내보내기 → 렌더 엔진 → ffmpeg 이중 파이프; CLI → 엔진/내보내기. 모두 동일한 아틀라스와 렌더 함수를 공유합니다.

## 의존성 및 빌드 (Release / 정적 런타임)

의존성: ffmpeg/ffprobe/ffplay는 FFmpeg n9.0.2 호환 빌드로 각 버전 ffmpeg/ 폴더에 포함됩니다. 대상 PC에는 아무것도 설치할 필요가 없습니다.

실제 검증된 빌드 명령:

```bat
C:\Java2025\jdk-19.0.2\bin\javac.exe -encoding UTF-8 -d classes (源文件列表); C:\Java2025\jdk-19.0.2\bin\jar.exe --create --file app.jar --main-class xumou.ascii.Main -C classes .; jlink --add-modules java.desktop --output runtime; gcc -O2 -s -municode -mwindows native\launcher.c -o dist\xumou-launcher.exe; python ..\shared\pack_sfx.py --folder dist_pack --entry xumou-launcher.exe --output dist_app\XyxAsciiJava_App.exe --icon assets\App.ico
```

## 실행 및 무의존성 검증

소스 실행:

```bat
dist_app\XyxAsciiJava_App.exe
```

무의존성 검증(오프라인 Windows 10/11 x64): dist_app의 단일 exe를 새 PC 임의 폴더에 복사하고 --selftest 실행 시 종료 코드 0. 최초 실행 시 exe 옆에 <exe이름>_
runtime 폴더만 생성됩니다.

-
    1. dist_app의 단일 exe를 대상 PC로 복사(런타임 불필요).
-
    2. 더블클릭 후 테스트 영상을 드래그하면 ASCII 재생.
-
    3. 파일 → ASCII 영상 내보내기, 경로 선택 후 100%까지 대기.
-
    4. 명령줄: exe --selftest, 종료 코드 0이면 통과.

## 긴 영상 내보내기 수정

1. 원인: 원본은 -shortest만 사용해 더 짧은 오디오에서 출력이 잘렸지만 ffmpeg는 정상 종료했습니다.
2. 수정 1: -af apad로 오디오를 채우고 -shortest는 영상 길이에서 종료.
3. 수정 2: 프레임 수를 세어 기대값(duration×fps)×0.98 미만이면 '내보내기 중단'으로 부분 파일 삭제.
4. 수정 3: 인코딩 후 ffprobe로 길이 재확인(허용 1.5%).
5. 수정 4: 임시 파일+원자적 이름 변경, 같은 이름은 _1/_2로 덮어쓰기 금지.
6. 수정 5: 취소/오류 시 두 자식 프로세스 종료 및 정리, 64비트 카운터와 스트리밍으로 메모리 절약.

## 배포 산출물

프로젝트에 실제 존재하는 산출물(생성 시점 크기):

| File                                        | Size     |
|---------------------------------------------|----------|
| `java-swing/dist_app/XyxAsciiJava_App.exe`  | 678.4 MB |
| `java-swing/dist_app/XyxAsciiJava_App2.exe` | 678.4 MB |
| `java-swing/dist/xumou-launcher.exe`        | 0.0 MB   |

## 자주 묻는 질문

**ffmpeg를 찾을 수 없음**

exe 옆 또는 압축 해제된 _runtime 안에 ffmpeg/ffmpeg.exe가 있는지 확인. 내보내기 창에서 직접 지정 가능.

**내보내기가 오래 걸림**

긴 영상은 24fps로 한 프레임씩 렌더링합니다. 진행 표시와 취소가 있으며 취소 시 부분 파일이 남지 않습니다.

**출력이 원본보다 짧음**

이 버전은 프레임 수와 시간을 이중 검증하며 이상 시 '내보내기 중단'으로 명시합니다.

**Linux에서 실행?**

데스크톱 소스는 이식 가능하지만 이 빌드는 Windows에서 검증되었습니다. Linux에서는 네이티브 툴체인으로 재빌드하세요.

## 알려진 제한

jlink 运行时约 40MB；App2 图标版本同样提供。

---

徐某 생성 · 2026-12-03 · 버전 java-swing
