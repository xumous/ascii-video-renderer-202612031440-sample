# 徐某 ASCII 字符视频播放/导出器 · Android 原生 Java 版

> 作者：**徐某**版本：1.0 包名：`com.xumou.ascii`最低系统：Android 9（API 28）

这是一个把视频/图片实时渲染成**彩色字符画**的 Android 应用，功能与桌面版 task6_3
（Qt「徐某 ASCII 视频渲染器」）保持一致：播放、暂停、停止、列数 10~800（默认 300）、
帧率 1~60（默认 24）、音量、背景颜色填充、保存 PNG、导出 TXT、导出整段字符视频。

字符画渲染使用与 `python-tk/src/xu_ascii.py` **完全相同**的图集（`shared/atlas_base64.txt`，
3391 字节）与公式，实测两边渲染结果**逐像素完全相同**（见第 7 节）。

---

## 1. 功能一览

| 功能                | 实现方式                                           | 说明                               |
|-------------------|------------------------------------------------|----------------------------------|
| 打开视频              | SAF `ACTION_OPEN_DOCUMENT`（`video/*`）          | 不需要读存储权限                         |
| 打开图片              | 同上（`image/*`），`BitmapFactory` 按需降采样            | 支持 bmp/png/jpg/gif/webp          |
| 播放视频              | `MediaExtractor` + `MediaCodec`（ByteBuffer 输出） | 逐帧解出 YUV，自己转 RGB（BT.601/709 自适应） |
| 声音                | 另一路 `MediaExtractor`+`MediaCodec`+`AudioTrack` | 音量滑块实时改音轨音量                      |
| 播放/暂停/停止          | 播放线程按 PTS 控速，暂停时音轨同步 pause                     | 支持循环播放                           |
| 列数 10~800（默认 300） | SeekBar，字符格固定 4×8 px                           | 行数按原视频宽高比换算，比例不变                 |
| 帧率 1~60（默认 24）    | SeekBar                                        | 播放节流 + 导出时间戳都用它                  |
| 背景颜色填充            | CheckBox（默认开）                                  | 关掉=纯黑底只显示彩色笔画                    |
| 保存 PNG            | `MediaStore.Images` → `Pictures/徐某字符画`         | 文件名冲突自动 `_1`、`_2`                |
| 导出 TXT            | `MediaStore.Downloads` → `Download/徐某字符画`      | UTF-8，逐格一个 ASCII 字符              |
| 导出字符视频            | `MediaCodec`(H.264, Surface 输入) + `MediaMuxer` | 源音轨原样复制，输出到 `Movies/徐某字符画`       |
| 进度 / 取消           | `AlertDialog` + `ProgressBar` + 取消按钮           | 取消会删除临时文件                        |
| 长视频修复             | 帧计数校验（< 98% 判“导出中断”）+ 时长二次校验                   | 失败删除半成品，绝不覆盖同名文件                 |
| 自检                | 界面“自检”按钮 + 启动时写入 logcat                        | 校验渲染尺寸、内容、TXT 结构、帧数换算、PNG 编码     |

界面沿用系统默认样式（`@android:style/Theme.DeviceDefault`），标题、状态栏、关于对话框都署名“徐某”。

---

## 2. 目录结构

```
android-java/
├─ app/src/main/
│  ├─ AndroidManifest.xml            清单（权限、Activity、图标）
│  ├─ assets/App.ico / App2.ico      原始图标（随包分发，两套图案）
│  ├─ res/
│  │  ├─ layout/activity_main.xml    单页布局：画布 + 状态栏 + 控制面板
│  │  ├─ values/{strings,colors,styles}.xml
│  │  ├─ mipmap-*/ic_launcher*.png   5 个密度的两套图标（含圆形、自适应前景）
│  │  └─ mipmap-anydpi-v26/*.xml     自适应图标（API 26+）
│  └─ java/com/xumou/ascii/
│     ├─ MainActivity.java           唯一 Activity：界面 + 交互 + 后台任务调度
│     ├─ AsciiView.java              自定义画布：等比最大填充、最近邻放大、空状态提示
│     ├─ AsciiPlayer.java            播放控制器：解码→渲染→回调，双缓冲位图
│     ├─ VideoFrameReader.java       MediaCodec 逐帧解码 + YUV→RGB + 旋转
│     ├─ AudioTrackPlayer.java       MediaCodec 音频解码 + AudioTrack 播放
│     ├─ XuMouAsciiEngine.java       字符画渲染引擎（与 Python 版逐像素一致）
│     ├─ AtlasData.java              图集 base64 常量（3391 字节，全平台同一份）
│     ├─ VideoExporter.java          字符视频导出（帧计数/时长双校验、取消、清理）
│     ├─ EglDrawer.java              EGL 环境：把字符画位图刷进编码器输入 Surface
│     ├─ MediaStoreHelper.java       公共目录写入（图片/文本/视频、重名加 _1）
│     ├─ MediaInfo.java              媒体探测（时长/尺寸/旋转/音轨）
│     └─ SelfTest.java               内置自检（渲染尺寸、内容、TXT、帧数、PNG）
├─ build.gradle / settings.gradle / gradle.properties / local.properties
├─ gradlew / gradlew.bat / gradle/wrapper/*    Gradle 8.9 wrapper
├─ keystore/xumou-release.jks        1000 年有效期签名（RSA 2048，365000 天）
├─ tools/make_icons.py               从 App.ico/App2.ico 生成全套 Android 图标
├─ tools/verify/                     跨语言一致性校验（Java 引擎 vs Python 引擎）
├─ build.ps1                         一键构建 + 签名 + 校验脚本
└─ dist_app/                         XyxAsciiAndroid-debug.apk / -release.apk
```

---

## 3. 模块调用关系

```
                        ┌──────────────────────────────┐
                        │        MainActivity          │
                        │  按钮/滑块/菜单/进度对话框    │
                        └───────┬──────────────┬───────┘
                   打开媒体      │              │  导出视频
                                ▼              ▼
                     ┌──────────────────┐  ┌───────────────────┐
                     │   AsciiPlayer    │  │   VideoExporter   │
                     │ 播放线程/静帧渲染 │  │ 帧循环+帧数校验    │
                     └───┬────────┬─────┘  └──┬──────┬─────┬───┘
                         │        │           │      │     │
             ┌───────────▼──┐  ┌──▼────────┐  │      │     └────────────┐
             │VideoFrameReader│ │AudioTrack │  │      │                  │
             │MediaCodec 解码 │ │Player     │  │      │                  │
             └───────┬───────┘ └───────────┘  │      │                  │
                     │ 位图                  │      │                  │
                     ▼                       ▼      ▼                  ▼
             ┌────────────────────────────────────────────────┐  ┌──────────────┐
             │            XuMouAsciiEngine                    │  │ MediaStore   │
             │  图集查找表 → 前景/背景色 → 4×8 蒙版插值        │  │ Helper       │
             └────────────────────────────────────────────────┘  └──────────────┘
                     ▲                       │
                     │                       ▼
             ┌───────┴───────┐        ┌──────────────┐
             │  AtlasData    │        │  AsciiView   │（显示）
             └───────────────┘        └──────────────┘
                                          ▲
                                   ┌──────┴───────┐
                                   │  EglDrawer   │（导出时画进编码器 Surface）
                                   └──────────────┘
```

---

## 4. 渲染算法（与桌面版逐字一致）

1. **图集**：可打印 ASCII 32~126 共 95 个，等宽粗体，6 倍超采样后缩到 4×8；
   95×32 字节 alpha 蒙版 + 95 字节字符顺序（按墨量升序）+ 256 字节亮度查找表，
   base64 内嵌为 `AtlasData.BASE64`（与其它语言版本**同一份字节**）。
2. **亮度**：`luma = (0.2126R + 0.7152G + 0.0722B)/255`（Rec.709，等价 Qt `QColor::luminance()`）。
3. **查表**：`luma255 = rint(luma*255)`，`glyph = LOOKUP[luma255]`。
4. **行数**：`rows = max(1, round(cols * srcH * 4 / (srcW * 8)))`。
5. **每格**：`wantFg = min(1, luma + 0.26)`；`fg = scaleColor(src, wantFg)`；
   填充时 `bgY = clamp((luma - cov*wantFg)/(1-cov), 0, 1)`，`bg = scaleColor(src, bgY)`，否则 `bg = 黑`；
   再用 4×8 蒙版在 `bg→fg` 之间线性插值，输出不透明像素。
6. **像素尺寸**：`cols*4 × rows*8`，缩放原帧用平滑（双线性）采样。

Java 版对这些细节做了两处“对齐 Python”的处理（否则每通道会差 1 级）：

* `scaleColor` 的通道值是**截断取整**（Python 用 `np.clip(...).astype(np.uint8)`），
  不是四舍五入；
* 字符格插值用 `Math.rint`（四舍六入五成双，等价 `np.rint`）。

---

## 5. 长视频修复（对应 SPEC 第 3 节）

原版 bug：`-shortest` 让音频决定输出长度、`-y` 覆盖旧文件、没有帧数校验。
Android 版把这三条全部堵死：

1. **音频永不决定结束**：音轨是“复制压缩样本”，只写到**最后一帧视频的时间戳**为止
   （`writeAudioUpTo(state, audio, lastVideoPtsUs)`），音频比视频短也不会截断视频。
2. **绝不覆盖**：所有输出先写进应用私有缓存 `xu-ascii-<时间戳>-<随机数>.mp4`，
   成功且校验通过后才复制进 `Movies/徐某字符画`；目标目录重名时由
   `MediaStoreHelper.uniqueName()` 自动追加 `_1`、`_2`（API 28 上用 `File.exists` 判重）。
3. **帧计数校验**：`expected = round(源时长 × 帧率)`，逐帧渲染计数 `writtenFrames`，
   若 `writtenFrames < ceil(expected * 0.98)` 立即抛“导出中断：实际写入 X 帧，期望 Y 帧”，
   删除临时文件，**绝不提示成功**。
4. **时长二次校验**：编码完成后再用 `MediaMetadataRetriever` 读产物时长，
   低于源时长 98% 同样判失败并删除。
5. **取消**：`Listener.isCancelled()` 每帧检查，取消后停编码器、停 Muxer、删临时文件，
   界面提示“已取消导出，临时文件已清理”。
6. **背压与内存**：编码器输入 Surface 由 EGL 提交，逐帧流式处理，不缓存整段视频；
   帧计数用 `long`（64 位），长视频不会溢出。
7. **渲染缓冲复用**：`XuMouAsciiEngine.FrameRenderer` 复用“缩放位图 + 网格数组 + 输出数组 +
   输出位图”。800 列时单帧输出位图就有 3200×1800（约 23 MB），不复用会在长视频里直接 OOM。

---

## 6. 构建、签名、安装

### 6.1 环境（本机实测）

| 项                               | 值                                                                                 |
|---------------------------------|-----------------------------------------------------------------------------------|
| JDK                             | `C:\Java2025\jdk-19.0.2`（JDK 19，`gradle.properties` 里用 `org.gradle.java.home` 写死） |
| Gradle                          | 8.9（wrapper 指向官方地址，本机 `~/.gradle/wrapper/dists` 已有缓存，无需联网）                        |
| AGP                             | 8.1.4（本机 Gradle 依赖缓存里已有，**不需要下载**）                                                |
| Android SDK                     | `C:\Users\Master Xu\AppData\Local\Android\Sdk`（见 `local.properties`）              |
| compileSdk / targetSdk / minSdk | 34 / 34 / **28**                                                                  |
| build-tools                     | 35.0.1（显式写死，避免 AGP 去下载 33.0.1）                                                    |

### 6.2 构建命令（实测通过）

```powershell
cd android-java
$env:JAVA_HOME = "C:\Java2025\jdk-19.0.2"
.\gradlew.bat assembleDebug assembleRelease --console=plain
```

产物：

* `app/build/outputs/apk/debug/app-debug.apk`（AGP 用 debug 证书自动签名）
* `app/build/outputs/apk/release/app-release-unsigned.apk`（未签名，交给 apksigner）

> 说明：`best effort` 的 `lint` 关闭了 `abortOnError`，因为离线环境缺规则集时 lint 会误报失败。

### 6.3 签名（1000 年有效期 + apksigner）

keystore 已生成并放在 `keystore/xumou-release.jks`：

```
alias      : xumou
storepass  : xumouascii
keypass    : xumouascii
keyalg     : RSA 2048
validity   : 365000 天（≈1000 年）
DN         : CN=XuMou, OU=XuMou ASCII, O=XuMou, L=Beijing, ST=Beijing, C=CN
SHA-256    : 5D:42:6C:1F:94:96:51:B4:D6:53:F1:11:A0:B5:16:C8:...
```

自行重建 keystore（可选）：

```powershell
& "C:\Java2025\jdk-19.0.2\bin\keytool.exe" -genkeypair -v `
  -keystore keystore\xumou-release.jks -alias xumou `
  -keyalg RSA -keysize 2048 -validity 365000 `
  -storepass xumouascii -keypass xumouascii `
  -dname "CN=XuMou, OU=XuMou ASCII, O=XuMou, L=Beijing, ST=Beijing, C=CN"
```

对齐 + 签名（release **用 apksigner 签名**）：

```powershell
$bt = "C:\Users\Master Xu\AppData\Local\Android\Sdk\build-tools\35.0.1"
& "$bt\zipalign.exe" -f -p 4 app\build\outputs\apk\release\app-release-unsigned.apk `
    app\build\outputs\apk\release\app-release-aligned.apk

& "$bt\apksigner.bat" sign --min-sdk-version 28 `
  --ks keystore\xumou-release.jks --ks-key-alias xumou `
  --ks-pass pass:xumouascii --key-pass pass:xumouascii `
  --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true `
  --out dist_app\XyxAsciiAndroid-release.apk `
  app\build\outputs\apk\release\app-release-aligned.apk
```

一键脚本（构建 + 签名 + 校验，已实测）：

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1
```

> `build.ps1` 必须存成 **UTF-8 with BOM**，否则 PowerShell 5 会把中文注释当 ANSI 读而报语法错误。

### 6.4 APK 位置

| 文件                                     | 大小      | 说明                    |
|----------------------------------------|---------|-----------------------|
| `dist_app/XyxAsciiAndroid-debug.apk`   | 2.20 MB | debug 证书签名（v2）        |
| `dist_app/XyxAsciiAndroid-release.apk` | 2.02 MB | apksigner 签名（v2+v3 块） |

### 6.5 安装

```powershell
adb install -r android-java\dist_app\XyxAsciiAndroid-release.apk
adb shell am start -n com.xumou.ascii/.MainActivity
```

* 模拟器：`avdmanager create avd -n xu28 -k "system-images;android-28;google_apis;x86"`，
  `emulator -avd xu28`，再 `adb install`。
* 本机目前**没有安装任何 AVD（`system-images` 目录为空）也没有连接真机**，
  因此安装验证改用 `aapt dump badging` / `apksigner verify` 做结构有效性证明（见第 7 节）。

---

## 7. 实测验证结果

### 7.1 `gradlew assembleDebug assembleRelease`

```
BUILD SUCCESSFUL in 3s
66 actionable tasks: 22 executed, 42 from cache, 2 up-to-date
```

（`compileDebugJavaWithJavac` / `compileReleaseJavaWithJavac` / `packageDebug` /
`packageRelease` 全部通过，无下载、无警告级错误。）

### 7.2 `apksigner verify`

```
Verifies
Verified using v3 scheme (APK Signature Scheme v3): true
Number of signers: 1
Signer #1 certificate DN: CN=XuMou, OU=XuMou ASCII, O=XuMou, L=Beijing, ST=Beijing, C=CN
Signer #1 key algorithm: RSA
Signer #1 key size (bits): 2048
```

APK Signing Block 里实际同时存在 v2（`0x7109871a`，1549 字节）与 v3（`0xf05368c0`，1549 字节）
两个签名块，`apksigner verify` 按 minSdk=28 报告 v3 生效（v3 已覆盖 API 28 及以上）。

### 7.3 `aapt dump badging`

```
package: name='com.xumou.ascii' versionCode='1' versionName='1.0' compileSdkVersion='34'
sdkVersion:'28'
targetSdkVersion:'34'
application: label='徐某 ASCII 字符视频' icon='res/BW.xml'
launchable-activity: name='com.xumou.ascii.MainActivity'
uses-permission: name='android.permission.WRITE_EXTERNAL_STORAGE' maxSdkVersion='28'
```

图标：debug 包里可读地列出两套图标 × 5 个密度 + 3 个自适应 XML：

```
res/mipmap-anydpi-v26/ic_launcher.xml / ic_launcher_round.xml / ic_launcher_alt.xml
res/mipmap-{m,h,xh,xxh,xxxh}dpi-v4/ic_launcher.png / ic_launcher_round.png / ic_launcher_alt.png
res/mipmap-{m,h,xh,xxh,xxxh}dpi-v4/ic_launcher_foreground.png / ic_launcher_alt_foreground.png
```

`res/BW.xml` 是 AGP 在 release 里做了资源路径压缩后的 `ic_launcher.xml`，属于正常现象。

### 7.4 跨语言一致性（Java 引擎 vs Python 引擎）

`tools/verify/verify_consistency.py` 会用桩类把 `XuMouAsciiEngine` 放到普通 JVM 上跑，
和 `python-tk/src/xu_ascii.py` 对同一份 57×23 网格求值后逐像素比较：

```
fill=1  cols=57 rows=23 out=228x184 pixels=41952
  像素：最大单通道误差 = 0，完全一致比例 = 100.0000%（差异 0 / 41952 像素）
  TXT ：一致 = True（Java 1334 字符 / Python 1334 字符）
fill=0  cols=57 rows=23 out=228x184 pixels=41952
  像素：最大单通道误差 = 0，完全一致比例 = 100.0000%（差异 0 / 41952 像素）
  TXT ：一致 = True（Java 1334 字符 / Python 1334 字符）
结论： PASS（Java 与 Python 引擎一致）
```

复现：

```powershell
# 1) 编译 JVM 侧（桩类 + 引擎 + 驱动）
cd android-java\tools\verify
& "C:\Java2025\jdk-19.0.2\bin\javac.exe" -encoding UTF-8 -d out `
  stubs\android\util\Base64.java stubs\android\graphics\Bitmap.java `
  stubs\android\graphics\Paint.java stubs\android\graphics\Rect.java `
  stubs\android\graphics\Canvas.java `
  ..\..\app\src\main\java\com\xumou\ascii\AtlasData.java `
  ..\..\app\src\main\java\com\xumou\ascii\XuMouAsciiEngine.java Harness.java
# 2) 跑对比（需要带 numpy 与 Pillow 的 Python）
cd ..\..\..
python android-java\tools\verify\verify_consistency.py
```

性能（同一套引擎，JVM 预热后）：1200×1352（300 列 × 169 行）**≈13 ms/帧**，
满足 24 fps 所需的 41 ms 预算；手机端 ARM 会慢一些，建议列数 ≤ 300 时播放更流畅。

### 7.5 自检（App 内）

点界面“自检”按钮（或首次启动时自动）会执行 `SelfTest.run()`，结果弹窗显示并写入
`adb logcat -s XuMouSelfTest`，检查项：

1. 1920×1080 + 300 列 → 行数 84（公式一致性）；
2. 输出位图 1200×672（列×4 / 行×8）；
3. 抽样非黑像素数量（渲染内容非空）；
4. TXT 结构：行数 = 字符行数、每行长度 = 列数；
5. 帧数换算：10 s × 24 fps = 240 帧（与导出器同一公式）；
6. PNG 编码输出非空字节流。

### 7.6 结构有效性（无模拟器时的替代验证）

```powershell
$bt = "C:\Users\Master Xu\AppData\Local\Android\Sdk\build-tools\35.0.1"
& "$bt\aapt.exe" list   dist_app\XyxAsciiAndroid-release.apk   # classes.dex / resources.arsc / assets/*.ico / 29 个 res
& "$bt\aapt.exe" dump badging dist_app\XyxAsciiAndroid-release.apk
& "$bt\apksigner.bat" verify --verbose --print-certs dist_app\XyxAsciiAndroid-release.apk
```

DEX 里可检索到业务字符串（“导出中断：实际写入 %d 帧”“徐某 ASCII 字符视频”等），
证明代码已正确打进包内。

---

## 8. 零依赖说明（为什么这台机器能离线构建）

* **不用 AndroidX / Kotlin / 任何第三方库**：`app/build.gradle` 的 `dependencies {}` 是空的，
  界面全是 `android.widget.*`，对话框是 `android.app.AlertDialog`，没有任何 AAR 依赖。
* **AGP 8.1.4 + Gradle 8.9 + build-tools 35.0.1 都取本机已有缓存**，
  `gradlew` 的 distributionUrl 指向官方地址但本机 `~/.gradle/wrapper/dists`
  已有同名缓存（`90cnw93cvbtalezasaz0blq0a`），因此不会触发下载。
* **`local.properties` 指定 SDK 路径**，`gradle.properties` 指定 JDK 19 与本项目需要的
  `android.useAndroidX=false`。
* 运行时零依赖：视频解码/编码用系统 `MediaCodec`，封装用 `MediaMuxer`，
  音频用 `AudioTrack`，**不需要 ffmpeg**，APK 只有约 2 MB。

---

## 9. 常见问题

**Q1：为什么不带 ffmpeg？桌面版不是用它吗？**
Android 系统自带 MediaCodec/MediaMuxer，硬解硬编更快、体积更小；字符画渲染本来就在
Java 层完成，与 ffmpeg 无关。音轨用“复制压缩样本”的方式合并，音质无损。

**Q2：导出的视频比源视频短一点？**
导出帧数按 `round(时长×帧率)` 计算，最后一帧的时间戳可能略小于容器时长，
但帧数校验（≥98%）与时长校验（≥98%）都通过才会报成功。

**Q3：提示“导出中断：实际写入 X 帧，期望 Y 帧”？**
说明解码器在预期时间之前就到了文件末尾（文件损坏、编码器异常、或源视频时长元数据偏大）。
此时半成品已删除，公共目录不会留下坏文件。可尝试降低列数/帧率后重试。

**Q4：Android 10 以上为什么不需要存储权限？**
写入公共目录走 `MediaStore` 的 `IS_PENDING` 流程，属于分区存储的标准做法；
只有 API 28 及以下才需要 `WRITE_EXTERNAL_STORAGE`（清单里用 `maxSdkVersion=28` 限定）。

**Q5：文件名为什么带 `_1`？**
为避免覆盖已有文件：同名时自动追加 `_1`、`_2`…（见 `MediaStoreHelper.uniqueName`）。

**Q6：怎么换成 App2 那套图标？**
`AndroidManifest.xml` 里把 `android:icon` / `android:roundIcon` 改成
`@mipmap/ic_launcher_alt`（圆形图标用 `@mipmap/ic_launcher_alt_foreground` 的自适应版本即可），
或在 `tools/make_icons.py` 里把两套图案对调后重新生成。

**Q7：播放卡顿？**
列数越大像素越多（800 列 ≈ 4.3 M 像素/帧）。中低端机建议列数 ≤ 300、
帧率 ≤ 24；导出时的编码分辨率也会自动按硬件上限（≤1920 宽）等比缩放。

---

## 10. 与桌面版的行为差异（有意为之）

| 项    | 桌面版                        | Android 版                                       |
|------|----------------------------|-------------------------------------------------|
| 编码格式 | H.264/HEVC、MP4/MKV、GPU 三选一 | 固定 H.264 MP4（系统硬编，兼容性最好）                        |
| 帧抽取  | ffmpeg `-r`                | `MediaCodec` 顺序解码 + 按 PTS 对齐                    |
| 文件选择 | 本地文件对话框                    | SAF（可访问网盘/其它应用提供的媒体）                            |
| 输出位置 | 用户指定路径                     | 固定 `Pictures/Download/Movies/徐某字符画`（MediaStore） |

其余（图集、亮度公式、行数换算、前景/背景色、TXT 结构、长视频校验规则）完全一致。
