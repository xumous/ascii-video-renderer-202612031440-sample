# =============================================================================
# 徐某 ASCII 字符视频 · Android(Qt for Android) 一键构建脚本
# -----------------------------------------------------------------------------
# 做四件事：
#   1. 用 Qt 6.9.2 的 Android toolchain 配置 CMake 工程（debug / release 各一套）；
#   2. 编译 libXuMouAsciiAndroid_<abi>.so，并调用 androiddeployqt + Gradle 打出 APK；
#   3. 用项目自带 keystore（有效期 365000 天）通过 apksigner 给 APK 签名；
#   4. 复制到 dist_app/，并用 apksigner verify / aapt dump badging 做自检。
#
# 用法（在 android-qt 目录下）：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1              # 打 debug + release
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -Variant debug
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -Variant release
# =============================================================================
param(
    # 构建类型：all / debug / release
    [string]$Variant = "all"
)

# 出错立即停止，避免带着半截产物继续往下走。
$ErrorActionPreference = "Stop"

# ---- 环境路径（如与本机不同，改这里即可）----
$QtAndroid   = "C:/Qt2025/6.9.2/android_arm64_v8a"                      # Qt for Android 预编译包
$QtHostBin   = "C:/Qt2025/6.9.2/mingw_64/bin"                          # androiddeployqt.exe 所在目录（host 工具）
$Cmake       = "C:/Qt2025/Tools/CMake_64/bin/cmake.exe"                # CMake
$Ninja       = "C:/Qt2025/Tools/Ninja/ninja.exe"                       # Ninja
$SdkRoot     = "C:/Users/Master Xu/AppData/Local/Android/Sdk"          # Android SDK
$NdkRoot     = "$SdkRoot/ndk/27.2.12479018"                            # NDK r27c（与 Qt 预编译库一致）
$JdkHome     = "C:/Java2025/jdk-19.0.2"                                # JDK 19
$BuildTools  = "$SdkRoot/build-tools/35.0.1"                           # apksigner / aapt2 所在目录

# 工程根目录（脚本所在目录）。
$ProjectDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# 签名参数：keystore 放在项目内，口令写在脚本里仅供本机使用。
$KeyStore    = Join-Path $ProjectDir "keystore\xumou-release.keystore"
$KeyAlias    = "xumou"
$KeyStorePwd = "xumou2026"
$KeyPwd      = "xumou2026"

# 导出 APK 的目录。
$DistDir = Join-Path $ProjectDir "dist_app"
New-Item -ItemType Directory -Force -Path $DistDir | Out-Null

# 把工具链变量写进环境，CMake / androiddeployqt / Gradle 都靠它们定位 SDK、NDK、JDK。
$env:ANDROID_SDK_ROOT = $SdkRoot
$env:ANDROID_NDK_ROOT = $NdkRoot
$env:JAVA_HOME = $JdkHome
$env:PATH = "$QtHostBin;$JdkHome/bin;$BuildTools;$env:PATH"

# 需要构建的类型列表。
$variants = @()
if ($Variant -eq "all") { $variants = @("debug", "release") } else { $variants = @($Variant) }

foreach ($v in $variants) {
    # debug 用 Debug 构建类型，release 用 Release。
    $buildType = if ($v -eq "debug") { "Debug" } else { "Release" }
    # 构建目录：每个变体一套，互不干扰。
    $buildDir = Join-Path $ProjectDir "build/android-arm64-$v"

    Write-Host "===== [$v] 1/4 CMake 配置 =====" -ForegroundColor Cyan
    & $Cmake -S $ProjectDir -B $buildDir -G Ninja `
        "-DCMAKE_BUILD_TYPE=$buildType" `
        "-DCMAKE_TOOLCHAIN_FILE=$QtAndroid/lib/cmake/Qt6/qt.toolchain.cmake" `
        "-DCMAKE_PREFIX_PATH=$QtAndroid" `
        "-DCMAKE_MAKE_PROGRAM=$Ninja" `
        "-DANDROID_SDK_ROOT=$SdkRoot" `
        "-DANDROID_NDK_ROOT=$NdkRoot" `
        "-DANDROID_ABI=arm64-v8a" `
        "-DANDROID_PLATFORM=android-28" `
        "-DANDROID_STL=c++_shared" `
        "-Wno-dev"
    # 配置失败就退出（$LASTEXITCODE 由原生程序设置）。
    if ($LASTEXITCODE -ne 0) { throw "CMake 配置失败（$v）" }

    Write-Host "===== [$v] 2/4 编译并打包 APK（androiddeployqt + Gradle）=====" -ForegroundColor Cyan
    & $Cmake --build $buildDir
    if ($LASTEXITCODE -ne 0) { throw "构建失败（$v）" }

    # androiddeployqt 生成的未签名 APK 路径。
    $apk = Join-Path $buildDir "android-build/XuMouAsciiAndroid.apk"
    if (!(Test-Path $apk)) { throw "找不到 APK：$apk" }

    # 复制到 dist_app，文件名带上变体，便于区分。
    $target = Join-Path $DistDir "XuMouAscii-Android-arm64-$v.apk"
    Copy-Item $apk $target -Force

    Write-Host "===== [$v] 3/4 apksigner 签名 =====" -ForegroundColor Cyan
    & "$BuildTools/apksigner.bat" sign `
        --ks $KeyStore --ks-key-alias $KeyAlias `
        --ks-pass "pass:$KeyStorePwd" --key-pass "pass:$KeyPwd" `
        --min-sdk-version 28 `
        --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true `
        --v4-signing-enabled false `
        $target
    if ($LASTEXITCODE -ne 0) { throw "apksigner 签名失败（$v）" }

    Write-Host "===== [$v] 4/4 apksigner verify + aapt dump badging =====" -ForegroundColor Cyan
    & "$BuildTools/apksigner.bat" verify --verbose --print-certs $target
    & "$BuildTools/aapt.exe" dump badging $target | Select-String -Pattern "package:|application-label|sdkVersion|targetSdkVersion|native-code|launchable-activity"

    # 打印文件大小，方便汇报。
    $size = [math]::Round((Get-Item $target).Length / 1MB, 2)
    Write-Host "OK: $target ($size MB)" -ForegroundColor Green
}

Write-Host "全部完成，产物在 $DistDir" -ForegroundColor Green
