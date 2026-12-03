# 徐某 ASCII 字符视频 · Android 版（Qt for Android C++）

> 本目录是 task6_3「徐某 ASCII 字符视频播放/导出器」的 Android 原生实现：
> 用 **Qt 6.9.2 Widgets + C++17** 写界面与字符画渲染内核，用 **JNI 调用 Android
> MediaCodec / MediaMuxer** 完成 H.264 MP4 导出。源码由徐某编写。

---

## 1. 功能一览

| 功能                                                   | 实现方式                                                                           | 代码位置                                                                                        |
|------------------------------------------------------|--------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------|
| 打开视频 / 图片                                            | `QFileDialog`（Android 走系统文档选择器）；`content://` URI 自动复制成真实文件                     | `src/xu_main_window.cpp`、`android/src/com/xumou/ascii/XuBridge.java`                        |
| 实时播放                                                 | `QMediaPlayer` + `QVideoSink` + `QAudioOutput`，QVideoSink 每帧回调转 `QImage`       | `src/xu_player.cpp`                                                                         |
| 逐帧渲染彩色字符画                                            | 内嵌图集（`shared/atlas_blob.h`，3391 字节）+ 与 Python 参考实现对齐的重采样与配色算法                  | `src/xu_renderer.cpp`、`src/atlas_blob.h`                                                    |
| 列数 10~800（默认 300）                                    | 滑块 + 数字框双向同步，字符格固定 4×8 px，行数按宽高比换算                                             | `src/xu_main_window.cpp`                                                                    |
| 帧率 1~60（默认 24）                                       | 控制播放渲染节流 + 导出时的时间戳步长                                                           | `src/xu_player.cpp`、`src/xu_export_worker.cpp`                                              |
| 音量 0~100（默认 50）                                      | `QAudioOutput::setVolume`                                                      | `src/xu_player.cpp`                                                                         |
| 背景颜色填充开关                                             | 关闭时纯黑底只画彩色笔画                                                                   | `src/xu_renderer.cpp`                                                                       |
| 播放 / 暂停 / 停止 / 循环                                    | `QMediaPlayer` 状态机；`EndOfMedia` 自动回到起点                                         | `src/xu_player.cpp`                                                                         |
| 保存 PNG                                               | `QImage::save` → 导出目录（同名自动加序号）                                                 | `src/xu_main_window.cpp`                                                                    |
| 导出 TXT 字符画                                           | 查表输出 95 个可打印字符 + 换行                                                            | `src/xu_renderer.cpp`                                                                       |
| 导出字符视频（H.264 MP4，含音频，带进度/取消）                         | JNI → `MediaCodec`(H.264) + `MediaMuxer`；音频用 `MediaExtractor` **原轨道复制**（不重新压缩） | `src/xu_export_worker.cpp`、`src/xu_jni.cpp`、`android/src/com/xumou/ascii/XuMp4Encoder.java` |
| 长视频修复（帧数 <98% 判中断并删半成品、同名 `_1` 不覆盖、临时文件+原子改名、产物时长复核） | 全部在导出线程实现                                                                      | `src/xu_export_worker.cpp`                                                                  |
| 界面                                                   | Qt 默认样式、全中文、状态栏署名“徐某”                                                          | `src/xu_main_window.cpp`                                                                    |

**为什么视频编码必须用 JNI**：Qt 6 在 Android 上只暴露了**解码**（`QMediaPlayer`/`QVideoSink`），
没有 H.264 编码与 MP4 封装接口（`QMediaRecorder` 只能录摄像头画面）。因此编码器与封装器
全部落在 Java 侧（`XuMp4Encoder`），C++ 只负责把字符画转成 NV12 后逐帧推过去。
逐帧导出取帧同理：`QVideoSink` 只能“播到哪取到哪”，无法按时间点随机取帧，
所以导出用 `MediaMetadataRetriever.getScaledFrameAtTime(..., OPTION_CLOSEST, w, h)`
（`XuFrameGrabber`）。

---

## 2. 目录结构

```
android-qt/
├── CMakeLists.txt              # Qt 6 工程（Widgets + Multimedia），Android 打包属性
├── build.ps1                   # 一键构建 debug/release + 签名 + 自检
├── README.md                   # 本文件
├── src/                        # C++ 源码（每行带中文注释）
│   ├── main.cpp                # 入口 + --render/--export-text 命令行自检
│   ├── xu_renderer.h/.cpp      # 字符画渲染内核（与 python-tk/src/xu_ascii.py 对齐）
│   ├── atlas_blob.h            # 图集原始字节（来自 shared/atlas_blob.h）
│   ├── xu_ascii_view.h/.cpp    # 字符画画布控件
│   ├── xu_player.h/.cpp        # QMediaPlayer + QVideoSink 播放器
│   ├── xu_jni.h/.cpp           # JNI 桥（探测/取帧/编码/内容 URI 落地）
│   ├── xu_export_worker.h/.cpp # 导出线程（帧数校验、临时文件、时长复核）
│   ├── xu_export_dialog.h/.cpp # 导出参数 + 进度/取消对话框
│   ├── xu_main_window.h/.cpp   # 主窗口（菜单/工具栏/控制面板/状态栏）
│   └── xu_util.h/.cpp          # 唯一文件名、可读大小、导出目录
├── android/                    # Android 打包自定义内容（由 androiddeployqt 合并）
│   ├── AndroidManifest.xml     # 中文应用名、启动图标、媒体读取权限
│   ├── build.gradle            # AGP 8.8.0，java.srcDirs 含 'src'
│   ├── src/com/xumou/ascii/    # Java 侧 JNI 桥
│   │   ├── XuBridge.java       # probe() / materialize(content://)
│   │   ├── XuFrameGrabber.java # MediaMetadataRetriever 逐帧取帧
│   │   └── XuMp4Encoder.java   # MediaCodec(H.264) + MediaMuxer 编码封装
│   ├── res/mipmap-*/           # 由 App.ico 生成的启动图标（48/72/96/144/192）
│   └── assets/App.ico, App2.ico# 原始图标随包分发
├── keystore/xumou-release.keystore  # 发布签名（有效期 365000 天）
├── build/                      # 构建中间产物（CMake/Ninja/Gradle）
└── dist_app/                   # 最终 APK
```

---

## 3. 构建环境（本机实际使用版本）

| 组件             | 版本 / 路径                                                                                                                |
|----------------|------------------------------------------------------------------------------------------------------------------------|
| Qt for Android | 6.9.2 `C:\Qt2025\6.9.2\android_arm64_v8a`（另有 armv7 / x86_64 包）                                                         |
| Qt Host 工具     | `C:\Qt2025\6.9.2\mingw_64\bin\androiddeployqt.exe` 6.9.2                                                               |
| Android SDK    | `C:\Users\Master Xu\AppData\Local\Android\Sdk`（platforms: android-28/30/33/34/35-ext14；build-tools 28.0.3/30.x/35.0.1） |
| Android NDK    | **r27c（27.2.12479018）**，安装在 `Sdk\ndk\27.2.12479018`（Qt 6.9.2 预编译库就是用它构建的）                                              |
| JDK            | `C:\Java2025\jdk-19.0.2`（JDK 19）                                                                                       |
| CMake / Ninja  | `C:\Qt2025\Tools\CMake_64` 3.30 / `C:\Qt2025\Tools\Ninja`                                                              |
| Gradle / AGP   | Gradle 8.12（wrapper 自动下载）/ AGP 8.8.0                                                                                   |
| 构建 ABI         | `arm64-v8a`（minSdk 28，targetSdk 28，compileSdk 35）                                                                      |

### 3.1 安装 NDK（本机原来没有）

```powershell
# 下载 NDK r27c（与 Qt 预编译库完全一致的版本，避免 STL/ABI 不匹配）
curl.exe -L -o android-ndk-r27c-windows.zip https://dl.google.com/android/repository/android-ndk-r27c-windows.zip
# 解压到 SDK 的 ndk 目录，目录名必须是版本号 27.2.12479018
tar.exe -xf android-ndk-r27c-windows.zip -C %TEMP%
Move-Item %TEMP%\android-ndk-r27c "C:\Users\Master Xu\AppData\Local\Android\Sdk\ndk\27.2.12479018"
# 校验
Get-Content "C:\Users\Master Xu\AppData\Local\Android\Sdk\ndk\27.2.12479018\source.properties"
# Pkg.Revision = 27.2.12479018
```

### 3.2 本机特有的两个“坑”（已在构建脚本里规避）

1. **Gradle 下载/依赖的 TLS 证书**
   本机有 HTTPS 拦截代理（Sangfor/SunnyNet 根证书），JDK 19 的 `cacerts` 不信任它，
   表现为 `gradle-wrapper` 报 `PKIX path building failed`。
   解决：把代理根证书导入 JDK 信任库（已备份原文件 `cacerts.bak_xu`）：

   ```powershell
   keytool -importcert -noprompt -trustcacerts -alias xu_proxy_1 `
     -file <导出的根证书.cer> `
     -keystore "C:\Java2025\jdk-19.0.2\lib\security\cacerts" -storepass changeit
   ```

2. **链接期缺少 C++ 运行时**
   Qt 的 Android toolchain 不会把 `-lc++_shared` 加进链接行，导致
   `undefined symbol: operator new(unsigned long)`。已在 `CMakeLists.txt` 里
   `if(ANDROID) target_link_libraries(... "-lc++_shared")` 显式补上。

3. **AndroidManifest 注释里不能出现连续两个 `-`**
   XML 规范禁止注释内出现 `--`，否则 androiddeployqt 报
   `Expected '>', but got '-'`（本项目已改成 `===` 分隔线）。

---

## 4. 实际执行的构建命令与输出

所有命令都在 `android-qt/` 目录下执行，环境变量：

```powershell
$env:ANDROID_SDK_ROOT = "C:/Users/Master Xu/AppData/Local/Android/Sdk"
$env:ANDROID_NDK_ROOT = "C:/Users/Master Xu/AppData/Local/Android/Sdk/ndk/27.2.12479018"
$env:JAVA_HOME        = "C:/Java2025/jdk-19.0.2"
$env:PATH = "C:/Java2025/jdk-19.0.2/bin;C:/Qt2025/Tools/Ninja;$env:PATH"
```

### 4.1 CMake 配置（release / debug 各一套目录）

```powershell
cmake -S . -B build/android-arm64-release -G Ninja `
      "-DCMAKE_BUILD_TYPE=Release" `
      "-DCMAKE_TOOLCHAIN_FILE=C:/Qt2025/6.9.2/android_arm64_v8a/lib/cmake/Qt6/qt.toolchain.cmake" `
      "-DCMAKE_PREFIX_PATH=C:/Qt2025/6.9.2/android_arm64_v8a" `
      "-DCMAKE_MAKE_PROGRAM=C:/Qt2025/Tools/Ninja/ninja.exe" `
      "-DANDROID_SDK_ROOT=$env:ANDROID_SDK_ROOT" `
      "-DANDROID_NDK_ROOT=$env:ANDROID_NDK_ROOT" `
      "-DANDROID_ABI=arm64-v8a" "-DANDROID_PLATFORM=android-28" `
      "-DANDROID_STL=c++_shared" -Wno-dev
```

实际输出（节选）：

```
-- Android toolchain file within NDK detected: C:/Users/Master Xu/AppData/Local/Android/Sdk/ndk/27.2.12479018/build/cmake/android.toolchain.cmake
-- Configuring 'XuMouAsciiAndroid' for the following Android ABIs: arm64-v8a (default)
-- Found android platform plugin at: C:/Qt2025/6.9.2/android_arm64_v8a/plugins/platforms/libplugins_platforms_qtforandroid_arm64-v8a.so
-- Configuring done (4.5s)
-- Generating done (0.2s)
-- Build files have been written to: D:/.../android-qt/build/android-arm64-release
```

### 4.2 编译 + 打包 APK

`cmake --build` 会顺带跑 `androiddeployqt`（Qt 自动生成的 `apk` 目标），
androiddeployqt 再用 Gradle 打包：

```powershell
cmake --build build/android-arm64-release      # release
cmake --build build/android-arm64-debug        # debug
```

实际输出（debug 变体，release 同构，见 `build/debug_build.log`）：

```
[1/16] Automatic MOC and UIC for target XuMouAsciiAndroid
...
[14/16] Linking CXX shared module libXuMouAsciiAndroid_arm64-v8a.so
[15/16] Copying XuMouAsciiAndroid binary to apk folder
[16/16] Creating APK for XuMouAsciiAndroid
Generating Android Package
  Input file: .../android-XuMouAsciiAndroid-deployment-settings.json
  Output directory: .../android-build/
  Application binary: XuMouAsciiAndroid
  Android build platform: android-35-ext14
  Install to device: No
Skipping createRCC
> Task :assembleDebug
BUILD SUCCESSFUL in 17s
33 actionable tasks: 33 executed
Android package built successfully in 20.819 ms.
  -- File: .../android-build/build/outputs/apk/debug/android-build-debug.apk
```

> Gradle 使用的是 wrapper 自动下载的 Gradle 8.12 + AGP 8.8.0，
> 依赖来自 `google()` / `mavenCentral()`（首次构建需要联网）。

### 4.4 一键脚本（已实测跑通）

```powershell
powershell -ExecutionPolicy Bypass -File .\build.ps1            # debug + release
powershell -ExecutionPolicy Bypass -File .\build.ps1 -Variant release
```

脚本依次执行「CMake 配置 → 编译 + androiddeployqt + Gradle → apksigner 签名 →
apksigner verify + aapt dump badging → 复制进 dist_app」，实测输出（节选）：

```
===== [debug] 1/4 CMake 配置 =====
===== [debug] 2/4 编译并打包 APK（androiddeployqt + Gradle）=====
BUILD SUCCESSFUL in 2s
Android package built successfully in 5.776 ms.
===== [debug] 3/4 apksigner 签名 =====
===== [debug] 4/4 apksigner verify + aapt dump badging =====
Verifies / Verified using v3 scheme (APK Signature Scheme v3): true
OK: ...\dist_app\XuMouAscii-Android-arm64-debug.apk (50.99 MB)
===== [release] 1/4 CMake 配置 =====
...
OK: ...\dist_app\XuMouAscii-Android-arm64-release.apk (49.61 MB)
全部完成，产物在 ...\android-qt\dist_app
```

> 注意：`build.ps1` 带中文，必须以 **UTF-8 带 BOM** 保存，否则 PowerShell 5 会按 ANSI
> 解析导致语法错误（本仓库文件已带 BOM）。

### 4.3 签名（release 与 debug 都用项目 keystore，有效期 1000 年）

```powershell
# 1) 生成 keystore（只做一次，有效期 365000 天）
keytool -genkeypair -v -keystore keystore/xumou-release.keystore -alias xumou `
        -keyalg RSA -keysize 4096 -validity 365000 `
        -storepass xumou2026 -keypass xumou2026 `
        -dname "CN=XuMou, OU=XuMou Studio, O=XuMou, L=Beijing, ST=Beijing, C=CN"

# 2) 用 apksigner 签名（build-tools 35.0.1）
apksigner sign --ks keystore/xumou-release.keystore --ks-key-alias xumou `
        --ks-pass pass:xumou2026 --key-pass pass:xumou2026 `
        --min-sdk-version 28 `
        --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true `
        --v4-signing-enabled false `
        dist_app/XuMouAscii-Android-arm64-release.apk
```

---

## 5. 产物与自检结果

| 文件                                              | 大小                       |
|-------------------------------------------------|--------------------------|
| `dist_app/XuMouAscii-Android-arm64-release.apk` | 52,014,749 字节（49.61 MiB） |
| `dist_app/XuMouAscii-Android-arm64-debug.apk`   | 53,462,036 字节（50.99 MiB） |

release APK 的 SHA-256：
`B21A818E9ACF23600989B01F1473F107FC6B97F9742FB6C6AA241D1A19B63C10`

### 5.1 `apksigner verify`

```
$ apksigner verify --verbose --print-certs dist_app/XuMouAscii-Android-arm64-release.apk
Verifies
Verified using v1 scheme (JAR signing): false
Verified using v2 scheme (APK Signature Scheme v2): false
Verified using v3 scheme (APK Signature Scheme v3): true
Verified using v3.1 scheme (APK Signature Scheme v3.1): false
Verified using v4 scheme (APK Signature Scheme v4): false
Number of signers: 1
Signer #1 certificate DN: CN=XuMou, OU=XuMou Studio, O=XuMou, L=Beijing, ST=Beijing, C=CN
Signer #1 certificate SHA-256 digest: 0edf5c1c49d620470572eadf67ed80c407844ea4140e326d9273573017fc4bf4
Signer #1 key algorithm: RSA
Signer #1 key size (bits): 4096
```

> apksigner 35.0.1 在 minSdk=28 且同时开启 v2/v3 时只写入 **v3** 签名块
> （API 28 及以上都能校验），因此 `v2: false` 属正常现象，不影响安装。

### 5.2 `aapt dump badging`

```
$ aapt dump badging dist_app/XuMouAscii-Android-arm64-release.apk
package: name='com.xumou.ascii' versionCode='6' versionName='6.0'
         platformBuildVersionName='15' platformBuildVersionCode='35'
         compileSdkVersion='35' compileSdkVersionCodename='15'
sdkVersion:'28'
targetSdkVersion:'28'
application-label:'徐某 ASCII 字符视频'
application: label='徐某 ASCII 字符视频' icon='res/9w.png'
launchable-activity: name='org.qtproject.qt.android.bindings.QtActivity' label='徐某 ASCII 字符视频'
native-code: 'arm64-v8a'
uses-permission: name='android.permission.READ_EXTERNAL_STORAGE' maxSdkVersion='32'
uses-permission: name='android.permission.READ_MEDIA_VIDEO'
uses-permission: name='android.permission.READ_MEDIA_IMAGES'
```

### 5.3 APK 内容抽查（确认 JNI 类与依赖库都在包里）

```
lib/arm64-v8a/libXuMouAsciiAndroid_arm64-v8a.so   212,400 B   ← 本项目
lib/arm64-v8a/libQt6Widgets_arm64-v8a.so        7,032,144 B
lib/arm64-v8a/libQt6Multimedia_arm64-v8a.so     1,161,352 B
lib/arm64-v8a/libplugins_multimedia_androidmediaplugin_arm64-v8a.so
lib/arm64-v8a/libplugins_multimedia_ffmpegmediaplugin_arm64-v8a.so
lib/arm64-v8a/libc++_shared.so                  1,292,904 B
assets/App.ico  416,534 B   assets/App2.ico 416,783 B
classes.dex 里找到 com/xumou/ascii/XuBridge、XuFrameGrabber、XuMp4Encoder
```

---

## 6. 安装与运行

```powershell
adb install -r dist_app/XuMouAscii-Android-arm64-release.apk
adb shell am start -n com.xumou.ascii/org.qtproject.qt.android.bindings.QtActivity
adb logcat -s XuMouAscii Qt
```

也可以把 APK 拷进手机，用文件管理器点击安装（需允许“未知来源”）。

**导出文件位置**：`/storage/emulated/0/Android/data/com.xumou.ascii/files/XyxAscii/`，
用文件管理器或 `adb pull` 取出：

```powershell
adb pull /storage/emulated/0/Android/data/com.xumou.ascii/files/XyxAscii
```

> 选这个目录的原因：Android 10+ 的分区存储下，应用私有外部目录**不需要任何存储权限**，
> 也不会被系统清理；缺点是相册里看不到，需要文件管理器/ADB 取。

---

## 7. 算法一致性自检（与 Python 参考实现对比）

渲染内核内置了命令行自检（桌面构建可用，Android 上也能跑但没控制台）：

```powershell
# 渲染一张图片为字符画 PNG
.\build\desktop\XuMouAsciiAndroid.exe --render 图片.bmp out.png 300 1
# 导出 TXT 字符画
.\build\desktop\XuMouAsciiAndroid.exe --export-text 图片.bmp out.txt 300
```

用 `测试视频图片/njzy.bmp`、300 列、开启背景填充，与
`python-tk/src/xu_ascii.py` 的输出逐像素对比：

```
PNG : 尺寸一致 1200×296；平均色差 0.0351/255；色差>0 的像素 2.7%；字符画选中字符
TXT : 11137 个字符里仅 8 个不同（99.93% 相同）
```

残差来自 Pillow 的定点（`PRECISION_BITS=22`）卷积权重与 numpy `float32` 中间精度，
视觉上不可分辨；为把差异压到这一步，`xu_renderer.cpp` 里的缩放没有用
`QImage::scaled(SmoothTransformation)`，而是按 Pillow 的三角形滤波器（缩小放大支撑域、
两遍分离、每遍量化到 8 位）自行实现。

**注意**：直接用 `QImage::scaled(SmoothTransformation)` 时与 Python 的平均色差是 3.93，
且 84% 的像素不同——所以这一步不是可有可无的优化，而是跨语言一致性的关键。

---

## 8. 长视频修复（SPEC 第 3 节）在 Android 上的落地

ffmpeg 的 `-shortest` 截断问题在 Android 上不存在（没有 ffmpeg 进程），
但“截断后仍报完成”和“覆盖旧文件”这两类风险依然存在，因此逐条对应实现了：

| 规范要求                       | 本实现                                                              |
|----------------------------|------------------------------------------------------------------|
| 期望帧数 = 时长 × fps，64 位计数     | `expectedFrames = llround(durationMs/1000*fps)`，`qint64`         |
| 逐帧流式处理，不缓存整段视频             | 取一帧 → 渲染 → 转 NV12 → 推给 MediaCodec → 丢弃，内存恒定                      |
| 实际帧数 ≥ 期望 × 0.98，否则判“导出中断” | `minimumFrames = floor(expected*0.98)`，取帧失败/推帧失败/封装帧数不足都走中断分支    |
| 取消即删半成品、提示“已取消”            | 取消标志 → `encoder.abort()` → `QFile::remove(temp)`                 |
| 先写临时文件，成功再原子改名             | `.<名字>-ascii-<随机码>.mp4` → `QFile::rename`（跨分区退化为复制）              |
| 同名自动 `_1`、`_2`，绝不覆盖        | `XuUtil::uniqueFilePath()`                                       |
| 产物时长复核（容差 1.5%）            | 封装完成后用 `MediaMetadataRetriever` 读产物时长与源时长比对                      |
| 音频不得决定截断                   | 音频用 `MediaExtractor` **原样复制**压缩样本，且只在视频帧全部写入后才发 EOS；音频比视频短只是提前静音 |

---

## 9. 已知限制

1. **未在真机/模拟器上运行验证。**
   本机 `adb devices` 为空，SDK 里也没有任何 `system-images`，`emulator -list-avds` 返回空，
   因此**无法安装验证**。所有验证止于：编译通过、APK 结构完整、签名校验通过、
   静态检查（`aapt dump badging`）、以及渲染内核与 Python 的逐像素对比。
   运行时行为（QMediaPlayer 解码、MediaCodec 编码、SAF 选文件）**均未经设备实测**。
2. **视频导出只实现了 H.264 + MP4。** 原版桌面版可选 HEVC/MKV/GPU 编码；
   Android 端 MediaCodec 若能取到 `video/hevc` 编码器也可扩展，但当前统一用兼容性最好的
   H.264，容器固定 MP4（`MediaMuxer` 只支持 MP4/WebM）。
3. **导出分辨率 16 对齐**：H.264 编码器要求宽高是 16 的倍数，不足的部分用边缘像素复制填充，
   因此视频尺寸可能比 PNG 大最多 15 px（例：1200×296 → 1200×304）。
4. **权限包含 Qt 默认项**：`INTERNET`、`CAMERA`、`RECORD_AUDIO` 等来自 Qt 模板的
   `%%INSERT_PERMISSIONS%%` 自动注入，本应用并不使用。若要去掉，删除
   `android/AndroidManifest.xml` 里的 `<!-- %%INSERT_PERMISSIONS -->` 一行即可（需重新打包）。
5. **`content://` 文件会被复制**：通过文档选择器选中的文件会先复制到
   `cache/` 再处理，选择超大视频（>1 GB）时会额外占用一份缓存空间。
6. **竖拍视频（旋转 90/270）** 按旋转元数据在 C++ 侧旋转，依赖
   `MediaMetadataRetriever` 返回未旋转帧这一平台约定；个别定制 ROM 行为不同可能导致画面横竖颠倒。
7. **APK 体积约 50 MB**：Qt 6 的 Android 依赖包含 Qt Core/Gui/Widgets/Multimedia
   以及 Qt 自带的 FFmpeg 解码库（`libavcodec` 12 MB），这是 Qt for Android 的基线体积。
8. **导出期间请保持应用在前台**：Android 会在后台限制硬件编解码器与 Java 线程调度。
9. 桌面构建（`build/desktop`）只用于算法自检，不能导出视频（会明确提示“当前构建不是 Android 版本”）。

---

## 10. 常见问题

| 现象                                                           | 原因与解决                                                   |
|--------------------------------------------------------------|---------------------------------------------------------|
| `PKIX path building failed`                                  | JDK 不信任代理根证书，见 3.2 第 1 条                                |
| `undefined symbol: operator new`                             | 缺 `-lc++_shared`，`CMakeLists.txt` 已补                    |
| `Expected '>', but got '-'`                                  | AndroidManifest 注释里出现了 `--`，删掉                          |
| `Cannot find the toolchain file .../android.toolchain.cmake` | NDK 没装或路径不对（必须是 `27.2.12479018`）                        |
| Gradle 报 `compileSdk 35` 相关告警                                | 使用了 SDK 里最高的 platform（android-35-ext14）编译，minSdk 仍是 28  |
| 导出提示“导出中断”                                                   | 帧数未达 98%（取帧失败/编码器来不及），半成品已被删除，可降低列数或帧率重试                |
| 找不到导出文件                                                      | 在 `Android/data/com.xumou.ascii/files/XyxAscii/`，见第 6 节 |
