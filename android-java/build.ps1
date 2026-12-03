# 徐某 ASCII 字符视频播放/导出器 —— Android 版一键构建脚本（PowerShell）。
#
# 作用（与 README 中的步骤一一对应）：
#   1. 调 gradlew 构建 debug + release（release 由 AGP 产出未签名包）；
#   2. 用 build-tools 的 zipalign 对齐；
#   3. 用 build-tools 的 apksigner 以 keystore/xumou-release.jks 签名（1000 年有效期）；
#   4. 把两个 APK 复制到 dist_app/，并用 aapt + apksigner verify 做最后校验。
#
# 用法（在 android-java 目录下）：
#   powershell -ExecutionPolicy Bypass -File build.ps1

# 出现任何错误立即停止，避免“看起来成功其实没产物”。
$ErrorActionPreference = "Stop"

# 当前脚本所在目录（android-java）。
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
# 切到项目目录，保证 gradlew 的相对路径正确。
Set-Location $root

# JDK 19（与 gradle.properties 里的 org.gradle.java.home 保持一致）。
$env:JAVA_HOME = "C:\Java2025\jdk-19.0.2"
# Android SDK 根目录。
$sdk = "C:\Users\Master Xu\AppData\Local\Android\Sdk"
# build-tools 版本（本机已安装 35.0.1）。
$bt = Join-Path $sdk "build-tools\35.0.1"
# 输出目录。
$dist = Join-Path $root "dist_app"
# keystore 与别名、口令（演示用；正式发布请自行替换并妥善保管）。
$ks = Join-Path $root "keystore\xumou-release.jks"
$alias = "xumou"
$pass = "xumouascii"

# 1) 构建 debug + release。
Write-Host "==> gradlew assembleDebug assembleRelease" -ForegroundColor Cyan
& (Join-Path $root "gradlew.bat") assembleDebug assembleRelease --console=plain
# gradlew 失败就直接退出，不要继续签名一个不存在的包。
if ($LASTEXITCODE -ne 0) { throw "Gradle 构建失败" }

# 准备输出目录。
New-Item -ItemType Directory -Force -Path $dist | Out-Null

# 2) 复制 debug 包（AGP 已用 debug 证书签名）。
Write-Host "==> 复制 debug APK" -ForegroundColor Cyan
Copy-Item (Join-Path $root "app\build\outputs\apk\debug\app-debug.apk") `
    (Join-Path $dist "XyxAsciiAndroid-debug.apk") -Force

# 3) release 包：先对齐再签名。
Write-Host "==> zipalign + apksigner 签名 release" -ForegroundColor Cyan
$unsigned = Join-Path $root "app\build\outputs\apk\release\app-release-unsigned.apk"
$aligned = Join-Path $root "app\build\outputs\apk\release\app-release-aligned.apk"
& (Join-Path $bt "zipalign.exe") -f -p 4 $unsigned $aligned
if ($LASTEXITCODE -ne 0) { throw "zipalign 失败" }
& (Join-Path $bt "apksigner.bat") sign `
    --ks $ks --ks-key-alias $alias --ks-pass "pass:$pass" --key-pass "pass:$pass" `
    --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true `
    --out (Join-Path $dist "XyxAsciiAndroid-release.apk") $aligned
if ($LASTEXITCODE -ne 0) { throw "apksigner 签名失败" }

# 4) 校验签名并打印 badging 关键信息。
Write-Host "==> apksigner verify" -ForegroundColor Cyan
& (Join-Path $bt "apksigner.bat") verify --verbose --print-certs (Join-Path $dist "XyxAsciiAndroid-release.apk")
Write-Host "==> aapt dump badging（关键行）" -ForegroundColor Cyan
& (Join-Path $bt "aapt.exe") dump badging (Join-Path $dist "XyxAsciiAndroid-release.apk") |
    Select-String -Pattern "^package|^sdkVersion|^targetSdkVersion|^launchable-activity|^application:"
Write-Host "==> 产物" -ForegroundColor Cyan
Get-ChildItem (Join-Path $dist "*.apk") | Select-Object Name, Length, @{n = 'MB'; e = { [math]::Round($_.Length / 1MB, 2) } }
