# ==========================================================================
# 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— 一键构建脚本
# 文件名：build.ps1
# 作用：1) 校验项目内仓颉 SDK；2) 准备 ffmpeg 硬链接与图标资源；
#       3) 用 cjc 静态编译单文件 exe；4) 跑自检；5) 用 shared/pack_sfx.py 打包单文件 exe。
# 用法：powershell -ExecutionPolicy Bypass -File build.ps1 [-SkipTest] [-SkipPack]
# 说明：脚本以 UTF-8 BOM 保存，避免 Windows PowerShell 5 把中文注释按 GBK 解析。
# ==========================================================================

param(
    [switch]$SkipTest,
    [switch]$SkipPack
)

$ErrorActionPreference = "Stop"
# 脚本所在目录（cangjie-desktop）。
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
# 项目根目录（上一级，含 shared/）。
$Project = Split-Path -Parent $Root

Write-Host "== 徐某 ASCII 视频渲染器 · 仓颉版构建 ==" -ForegroundColor Cyan
Write-Host "项目目录：$Root"

# --------------------------------------------------------------------------
# 1. 检查仓颉 SDK（已随项目放在 runtime/cangjie 下）
# --------------------------------------------------------------------------
$CjHome = Join-Path $Root "runtime\cangjie"
$Cjc = Join-Path $CjHome "bin\cjc.exe"
if (-not (Test-Path $Cjc)) {
    Write-Host "未找到仓颉 SDK：$CjHome" -ForegroundColor Red
    Write-Host "请下载 cangjie-sdk-windows-x64-1.2.1.exe 并解压到 runtime\cangjie（见 README.md）。"
    exit 1
}
# 配置环境变量（与官方 envsetup.bat 一致）。
$env:CANGJIE_HOME = $CjHome
$env:PATH = "$CjHome\runtime\lib\windows_x86_64_cjnative;$CjHome\bin;$CjHome\tools\bin;$CjHome\tools\lib;$env:PATH"

# 打印编译器版本，便于记录构建环境。
$ver = & $Cjc --version 2>&1
Write-Host "编译器：$ver"

# --------------------------------------------------------------------------
# 2. 准备 ffmpeg 硬链接（三个 exe，不额外占磁盘）
# --------------------------------------------------------------------------
$FfmpegDir = Join-Path $Root "ffmpeg"
New-Item -ItemType Directory -Force -Path $FfmpegDir | Out-Null
foreach ($name in @("ffmpeg.exe", "ffprobe.exe", "ffplay.exe")) {
    $src = Join-Path $Project "shared\ffmpeg\bin\$name"
    $dst = Join-Path $FfmpegDir $name
    if (-not (Test-Path $src)) {
        Write-Host "缺少源文件：$src" -ForegroundColor Red
        exit 1
    }
    if (-not (Test-Path $dst)) {
        # 硬链接：同一卷内不复制数据，构建快、省空间。
        New-Item -ItemType HardLink -Path $dst -Target $src | Out-Null
        Write-Host "硬链接 $name -> $src"
    } else {
        Write-Host "已存在 $name"
    }
}

# --------------------------------------------------------------------------
# 3. 准备资源：图标与图集
# --------------------------------------------------------------------------
$Assets = Join-Path $Root "assets"
New-Item -ItemType Directory -Force -Path $Assets | Out-Null
Copy-Item (Join-Path $Project "App.ico") (Join-Path $Assets "App.ico") -Force
Copy-Item (Join-Path $Project "App2.ico") (Join-Path $Assets "App2.ico") -Force
Copy-Item (Join-Path $Project "shared\atlas_base64.txt") (Join-Path $Assets "atlas_base64.txt") -Force
Write-Host "资源已就绪：assets\App.ico, assets\App2.ico, assets\atlas_base64.txt"

# --------------------------------------------------------------------------
# 4. 静态编译单文件 exe
# --------------------------------------------------------------------------
$Dist = Join-Path $Root "dist"
New-Item -ItemType Directory -Force -Path $Dist | Out-Null
$OutExe = Join-Path $Dist "xu_ascii_cangjie.exe"
$Sources = (Get-ChildItem (Join-Path $Root "src\*.cj") | ForEach-Object { $_.FullName })
Write-Host "源文件数：$($Sources.Count)"
$sw = [Diagnostics.Stopwatch]::StartNew()
& $Cjc $Sources -o $OutExe -O2 -s --static --static-std `
    --link-options "-luser32 -lgdi32 -lcomdlg32 -lshell32 -static"
if ($LASTEXITCODE -ne 0) {
    Write-Host "编译失败" -ForegroundColor Red
    exit $LASTEXITCODE
}
$sw.Stop()
$size = (Get-Item $OutExe).Length
Write-Host ("编译成功：{0}（{1:N1} MB，{2:N1} 秒）" -f $OutExe, ($size / 1MB), $sw.Elapsed.TotalSeconds) -ForegroundColor Green

# --------------------------------------------------------------------------
# 5. 运行自检（可选）
# --------------------------------------------------------------------------
if (-not $SkipTest) {
    Write-Host "== 运行 --selftest ==" -ForegroundColor Cyan
    & $OutExe --selftest
    if ($LASTEXITCODE -ne 0) {
        Write-Host "自检失败" -ForegroundColor Red
        exit $LASTEXITCODE
    }
}

# --------------------------------------------------------------------------
# 6. 打包单文件 exe（启动器 + 程序 + ffmpeg + 资源）
# --------------------------------------------------------------------------
if ($SkipPack) {
    Write-Host "已跳过打包"
    exit 0
}
# dist 目录本身就是“可运行目录”，同时作为打包源。
$DistFfmpeg = Join-Path $Dist "ffmpeg"
New-Item -ItemType Directory -Force -Path $DistFfmpeg | Out-Null
foreach ($name in @("ffmpeg.exe", "ffprobe.exe", "ffplay.exe")) {
    $src = Join-Path $FfmpegDir $name
    $dst = Join-Path $DistFfmpeg $name
    if (-not (Test-Path $dst)) {
        New-Item -ItemType HardLink -Path $dst -Target $src | Out-Null
    }
}
$DistAssets = Join-Path $Dist "assets"
New-Item -ItemType Directory -Force -Path $DistAssets | Out-Null
Copy-Item (Join-Path $Assets "App.ico") $DistAssets -Force
Copy-Item (Join-Path $Assets "App2.ico") $DistAssets -Force
Copy-Item (Join-Path $Assets "atlas_base64.txt") $DistAssets -Force

# 清掉编译产生的 .cjo，避免被打进发行包。
Get-ChildItem $Dist -Filter *.cjo | Remove-Item -Force -ErrorAction SilentlyContinue
$DistApp = Join-Path $Root "dist_app"
New-Item -ItemType Directory -Force -Path $DistApp | Out-Null
$Single = Join-Path $DistApp "xu_ascii_cangjie_single.exe"
Write-Host "== 打包单文件 exe（含 ffmpeg，体积较大，请稍候）==" -ForegroundColor Cyan
python (Join-Path $Project "shared\pack_sfx.py") --folder $Dist --entry "xu_ascii_cangjie.exe" `
    --output $Single --icon (Join-Path $Assets "App.ico")
if ($LASTEXITCODE -ne 0) {
    Write-Host "打包失败" -ForegroundColor Red
    exit $LASTEXITCODE
}
$ssize = (Get-Item $Single).Length
Write-Host ("单文件 exe：{0}（{1:N1} MB）" -f $Single, ($ssize / 1MB)) -ForegroundColor Green
Write-Host "构建完成"
