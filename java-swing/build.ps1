<#
徐某 ASCII 视频渲染器（Java 19 Swing 版）—— 一键构建脚本

构建流程（每一步都做了失败检查）：
  1. javac 编译 src/ 下全部源码到 classes/
  2. jar 打包成 app.jar（主类 xumou.ascii.Main）
  3. jlink 生成精简运行时 runtime/（只需要 java.desktop 及其依赖，约 40MB）
  4. 复制 assets（App.ico / App2.ico），并用硬链接把 shared/ffmpeg 的三个 exe 放到 ffmpeg/
  5. gcc 编译原生启动器（UTF-16 宽字符 API），负责启动 runtime\bin\javaw.exe -jar app.jar
  6. 用 shared/pack_sfx.py 把 [启动器 + runtime + app.jar + ffmpeg + assets] 打成两个单文件 exe
     （分别使用 App.ico / App2.ico 图标），产物在 dist_app/

用法：
  powershell -ExecutionPolicy Bypass -File build.ps1            # 完整构建（含单文件打包）
  powershell -ExecutionPolicy Bypass -File build.ps1 -SkipSfx   # 只编译 + 打 jar + jlink（快）
#>
param(
    # 跳过单文件打包（只做 javac / jar / jlink / 原生启动器），便于快速迭代
    [switch]$SkipSfx,
    # 复用已有 runtime/，不重新生成（jlink 比较慢）
    [switch]$SkipJlink
)

# 任何一条命令失败都立刻停止，避免“构建成功但产物是旧的”
$ErrorActionPreference = 'Stop'

# 脚本所在目录（java-swing/），所有相对路径都基于它
$root = $PSScriptRoot
# 工程根目录（所有版本共享 shared/ 与图标）
$proj = Split-Path -Parent $root
# JDK 19 路径（本机固定安装位置，无 Maven/Gradle）
$jdk = 'C:\Java2025\jdk-19.0.2'
# MinGW gcc（与 shared/pack_sfx.py 使用的工具链一致）
$gcc = 'C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe'
# Python（只用来跑 shared/pack_sfx.py）
$python = 'python'

# 统一的日志输出函数
function Write-Step([string]$text) {
    Write-Host ""
    Write-Host "==> $text" -ForegroundColor Cyan
}

# 统一的外部命令执行函数：失败就抛异常，附上完整命令行
function Invoke-Tool([string]$exe, [string[]]$arguments) {
    Write-Host "    $exe $($arguments -join ' ')" -ForegroundColor DarkGray
    & $exe @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "命令失败（退出码 $LASTEXITCODE）：$exe $($arguments -join ' ')"
    }
}

# ---------- 0. 环境检查 ----------
Write-Step "检查工具链"
# javac 必须存在
if (-not (Test-Path (Join-Path $jdk 'bin\javac.exe'))) { throw "找不到 JDK：$jdk" }
# jlink 必须存在（JDK 9+ 自带）
if (-not (Test-Path (Join-Path $jdk 'bin\jlink.exe'))) { throw "找不到 jlink：$jdk\bin\jlink.exe" }
# gcc 必须存在（编译原生启动器）
if (-not (Test-Path $gcc)) { throw "找不到 gcc：$gcc" }
# 版本信息打印出来，便于核对构建环境
& (Join-Path $jdk 'bin\javac.exe') -version
& $gcc --version | Select-Object -First 1

# ---------- 1. 编译 Java 源码 ----------
Write-Step "编译 Java 源码（javac，UTF-8）"
# 输出目录
$classes = Join-Path $root 'classes'
# 每次全量重编，避免残留旧 class 造成“改了没生效”
if (Test-Path $classes) { Remove-Item $classes -Recurse -Force }
# 建目录
New-Item -ItemType Directory -Path $classes | Out-Null
# 收集全部 .java 文件（包名 xumou.ascii）
$sources = Get-ChildItem (Join-Path $root 'src') -Recurse -Filter *.java | ForEach-Object { $_.FullName }
Write-Host ("    源文件 {0} 个" -f $sources.Count)
# 编译：-encoding UTF-8 保证中文注释与字符串不乱码
Invoke-Tool (Join-Path $jdk 'bin\javac.exe') (@('-encoding', 'UTF-8', '-d', $classes) + $sources)

# ---------- 2. 打 jar ----------
Write-Step "打包 app.jar"
# jar 放工程根，方便 `java -jar app.jar --selftest` 直接验证
$jarPath = Join-Path $root 'app.jar'
if (Test-Path $jarPath) { Remove-Item $jarPath -Force }
Invoke-Tool (Join-Path $jdk 'bin\jar.exe') @(
    '--create', '--file', $jarPath, '--main-class', 'xumou.ascii.Main', '-C', $classes, '.')
Write-Host ("    app.jar {0:N1} KB" -f ((Get-Item $jarPath).Length / 1KB))

# ---------- 3. jlink 精简运行时 ----------
$runtime = Join-Path $root 'runtime'
if (-not $SkipJlink) {
    Write-Step "jlink 生成精简运行时（java.desktop）"
    # 旧运行时先删掉，jlink 要求输出目录不存在或为空
    if (Test-Path $runtime) { Remove-Item $runtime -Recurse -Force }
    # --strip-debug 去掉调试信息、--no-header-files/--no-man-pages 去掉 C 头与手册，--compress=2 压缩
    Invoke-Tool (Join-Path $jdk 'bin\jlink.exe') @(
        '--module-path', (Join-Path $jdk 'jmods'),
        '--add-modules', 'java.desktop',
        '--output', $runtime,
        '--strip-debug', '--no-header-files', '--no-man-pages', '--compress=2')
} else {
    Write-Host "    （-SkipJlink）复用已有 runtime/ 目录" -ForegroundColor DarkGray
}
if (-not (Test-Path (Join-Path $runtime 'bin\javaw.exe'))) { throw "runtime 生成失败：缺少 javaw.exe" }

# ---------- 4. 资源与 ffmpeg ----------
Write-Step "复制图标 / 硬链接 ffmpeg"
# assets 目录（App.ico / App2.ico）
$assets = Join-Path $root 'assets'
New-Item -ItemType Directory -Path $assets -Force | Out-Null
# 从工程根复制两个图标（源文件只读使用，不修改）
Copy-Item (Join-Path $proj 'App.ico') (Join-Path $assets 'App.ico') -Force
Copy-Item (Join-Path $proj 'App2.ico') (Join-Path $assets 'App2.ico') -Force
# 随包 ffmpeg 目录：用硬链接，不额外占磁盘（同一分区才支持）
$ffDir = Join-Path $root 'ffmpeg'
New-Item -ItemType Directory -Path $ffDir -Force | Out-Null
foreach ($name in @('ffmpeg', 'ffprobe', 'ffplay')) {
    $srcExe = Join-Path $proj "shared\ffmpeg\bin\$name.exe"
    $dstExe = Join-Path $ffDir "$name.exe"
    if (-not (Test-Path $srcExe)) { throw "缺少随包 ffmpeg：$srcExe" }
    if (-not (Test-Path $dstExe)) {
        New-Item -ItemType HardLink -Path $dstExe -Target $srcExe | Out-Null
    }
    Write-Host ("    {0,-12} {1:N1} MB" -f "$name.exe", ((Get-Item $dstExe).Length / 1MB))
}

# ---------- 5. 原生启动器 ----------
Write-Step "编译原生启动器（gcc，UTF-16 宽字符 API）"
# 先编到 dist/ 下，便于单独测试
$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Path $dist -Force | Out-Null
$launcher = Join-Path $dist 'xumou-launcher.exe'
Invoke-Tool $gcc @('-O2', '-s', '-municode', '-mwindows', '-o', $launcher,
    (Join-Path $root 'native\launcher.c'), '-luser32', '-lshell32')
Write-Host ("    启动器 {0:N0} KB" -f ((Get-Item $launcher).Length / 1KB))

# ---------- 6. 单文件发行包 ----------
if ($SkipSfx) {
    Write-Step "跳过单文件打包（-SkipSfx）"
    Write-Host "    产物：app.jar / runtime/ / dist/xumou-launcher.exe" -ForegroundColor Green
    exit 0
}

Write-Step "组装发行目录并打成单文件 exe"
# 暂存目录：结构与最终 _runtime 完全一致
$pack = Join-Path $root 'dist_app\_pack'
if (Test-Path $pack) { Remove-Item $pack -Recurse -Force }
New-Item -ItemType Directory -Path $pack -Force | Out-Null
# app.jar
Copy-Item $jarPath (Join-Path $pack 'app.jar') -Force
# 原生启动器（发行包入口）
Copy-Item $launcher (Join-Path $pack 'xumou-launcher.exe') -Force
# 精简运行时
Copy-Item $runtime (Join-Path $pack 'runtime') -Recurse -Force
# assets（图标，窗口/关于对话框备用）
Copy-Item $assets (Join-Path $pack 'assets') -Recurse -Force
# ffmpeg 三个 exe：继续用硬链接，避免复制 600MB
$packFf = Join-Path $pack 'ffmpeg'
New-Item -ItemType Directory -Path $packFf -Force | Out-Null
foreach ($name in @('ffmpeg', 'ffprobe', 'ffplay')) {
    $srcExe = Join-Path $ffDir "$name.exe"
    $dstExe = Join-Path $packFf "$name.exe"
    New-Item -ItemType HardLink -Path $dstExe -Target $srcExe | Out-Null
}

# 产物目录
$outDir = Join-Path $root 'dist_app'
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
# 两个图标各打一个单文件 exe（入口 = 原生启动器）
$packer = Join-Path $proj 'shared\pack_sfx.py'
Invoke-Tool $python @($packer, '--folder', $pack, '--entry', 'xumou-launcher.exe',
    '--output', (Join-Path $outDir 'XyxAsciiJava_App.exe'), '--icon', (Join-Path $assets 'App.ico'))
Invoke-Tool $python @($packer, '--folder', $pack, '--entry', 'xumou-launcher.exe',
    '--output', (Join-Path $outDir 'XyxAsciiJava_App2.exe'), '--icon', (Join-Path $assets 'App2.ico'))

# 清理暂存目录（成品已经在 dist_app/ 下）
Remove-Item $pack -Recurse -Force

Write-Step "构建完成"
Get-ChildItem $outDir -File | ForEach-Object {
    Write-Host ("    {0,-26} {1:N1} MB" -f $_.Name, ($_.Length / 1MB)) -ForegroundColor Green
}
