# 徐某 ASCII 视频工坊 · Node.js 22 网页版（原生 JS）

**README (한국어)**  
저자: 쒸모우(徐某, 249050433)  
버전 1.0 · 2026-12

## 1. 소개

동영상과 이미지를 실시간으로 컬러 문자 아트로 변환합니다. 소리 재생, 열 수/프레임률/음량/배경 즉시 조절, FFmpeg를 이용한 문자 동영상·PNG·텍스트 내보내기를 지원합니다. 문자 셀은 4×8픽셀이며 밝기를
48단계 안티에일리어싱 그라데이션에 매핑해 화면 비율을 유지합니다. 모든 언어 버전이 같은 글리프 데이터를 공유해 픽셀 단위로 동일하게 보입니다.

## 2. 모듈과 흐름

- **핵심 엔진**：글리프 아틀라스, 밝기 매핑, 색상 유지 색조정, FFmpeg 탐색과 내보내기 파이프라인.
- **UI 계층**：열기/드래그 앤 드롭, 재생, 파라미터 패널, 진행률과 오류 표시. 공개 API만 호출합니다.
- **내보내기 흐름**：FFmpeg 디코드 → 문자 그리드로 축소 → 문자 렌더 → FFmpeg 인코드. 파이프로 연결해 메모리 사용량이 영상 길이와 무관합니다.

## 3. 기능 목록

- MP4/MKV/AVI/MOV/WebM/이미지 열기·드롭(회전 보정)
- 재생/일시정지/정지/탐색, 원본 소리 동기 재생
- 열 수 10–800, FPS 1–60, 음량, 배경 채우기 즉시 반영
- MP4/MKV 내보내기(H.264/HEVC, NVENC/QSV/AMF 자동, 실패 시 CPU)
- 현재 프레임을 PNG와 TXT로 저장
- 명령줄: --probe / --render / --export-text / --export-video

## 4. 빌드와 배포

의존성과 Release 빌드: FFmpeg 정적 빌드를 압축해 내장하고 첫 실행 시 exe 옆의 XyxAscii_*_runtime 폴더로 풉니다. 나머지는 위 명령을 참고하세요.

```bat
node --experimental-sea-config sea-config.json
node -e "require('fs').copyFileSync(process.execPath,'XyxAscii_node.exe')"
npx postject XyxAscii_node.exe NODE_SEA_BLOB sea-prep.blob --sentinel-fuse NODE_SEA_FUSE_fce680ab2cc467b6e072b8b5df1996b2
build.bat   # 或 7z SFX 携带 node.exe + ffmpeg
```

## 5. 무의존성 검증

무의존성 검증: Python/JDK/.NET/FFmpeg가 없는 오프라인 Windows에 exe를 복사합니다. GUI가 실행되고 --probe가 해상도와 길이를 출력하며 exe 옆에 런타임 폴더가 생성되어야 합니다.

## 6. 긴 영상 수정

긴 영상 수정: 기존 코드는 -shortest로 종료해 오디오가 짧으면 영상이 잘려도 성공으로 표시했습니다. 새 구현은 apad로 오디오를 늘린 뒤 실제 프레임 수를 검증(98% 미만 실패)하고 같은 이름 파일을
덮어쓰지 않습니다.

## 7. Usage

사용과 문제 해결: 상태 표시줄에 FFmpeg 준비 완료가 보이는지 확인하세요. 실패 시 이유(인코더 불가, 프레임 부족, 디스크 쓰기 실패)를 명확히 표시합니다. CLI는 GUI와 동일합니다.

## 8. Run

```
XyxAscii_node.exe（自动打开 http://127.0.0.1:18763/）
curl http://127.0.0.1:18763/api/health
```

---
徐某 · 249050433 · 本项目为课程作业重写，FFmpeg 遵循 GPL/LGPL，字库来自公共领域 font8x8。