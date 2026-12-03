<#
    徐某 ASCII 字符视频渲染器 —— Rust 桌面版一键构建脚本
    ------------------------------------------------------------------
    用法：
        powershell -ExecutionPolicy Bypass -File build.ps1
        powershell -ExecutionPolicy Bypass -File build.ps1 -SkipPack    # 只出 exe，不打包单文件
        powershell -ExecutionPolicy Bypass -File build.ps1 -SkipIcon    # 不嵌入图标资源

    步骤：
        1. 把 shared\ffmpeg\bin 下的三个 exe 硬链接到 rust-desktop\ffmpeg\（不占额外磁盘）
        2. cargo build --release（零第三方依赖，离线可构建）
        3. 用 rc.exe 编译 assets\app1.rc / app2.rc，把 App.ico / App2.ico 链进 exe
        4. 产物复制到 dist\（带图标的两份 exe）
        5. 用 shared\pack_sfx.py 打两个自解压单文件 exe 到 dist_app\
#>
param(
    [switch]$SkipPack,   # 跳过单文件打包（省时间/磁盘）
    [switch]$SkipIcon    # 跳过图标嵌入（没有 Windows SDK 时用）
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
Set-Location $Root

Write-Host "== 徐某 ASCII · Rust 桌面版构建 ==" -ForegroundColor Cyan

# ---------------------------------------------------------------- 0) 环境准备
# cargo 默认装在用户目录，这里显式加进 PATH，避免某些终端找不到。
$cargoBin = Join-Path $env:USERPROFILE ".cargo\bin"
if (Test-Path $cargoBin) { $env:Path = "$cargoBin;$env:Path" }
# 检查 rustc/cargo 是否存在，缺失就明确报错而不是后面莫名其妙失败。
$cargo = Get-Command cargo -ErrorAction SilentlyContinue
if (-not $cargo) { throw "未找到 cargo，请先安装 Rust (https://rustup.rs)" }
Write-Host ("cargo: " + (& cargo -V)) -ForegroundColor DarkGray

# 构建目录（中间产物）。
$buildDir = Join-Path $Root "build"
$distDir = Join-Path $Root "dist"
$distApp = Join-Path $Root "dist_app"
New-Item -ItemType Directory -Force -Path $buildDir, $distDir | Out-Null

# ---------------------------------------------------------------- 1) ffmpeg 硬链接
# 三个 exe 总共约 660MB，用硬链接既省磁盘又能让程序目录自带 ffmpeg。
$ffDir = Join-Path $Root "ffmpeg"
New-Item -ItemType Directory -Force -Path $ffDir | Out-Null
$srcFf = Join-Path (Split-Path $Root -Parent) "shared\ffmpeg\bin"
foreach ($name in @("ffmpeg.exe", "ffprobe.exe", "ffplay.exe")) {
    $src = Join-Path $srcFf $name
    $dst = Join-Path $ffDir $name
    if (-not (Test-Path $src)) { throw "缺少源文件：$src" }
    if (Test-Path $dst) { Remove-Item $dst -Force }
    New-Item -ItemType HardLink -Path $dst -Target $src | Out-Null
    Write-Host ("  ffmpeg: 已硬链接 " + $name)
}

# ---------------------------------------------------------------- 2) 编译
Write-Host "[1/4] cargo build --release ..." -ForegroundColor Yellow
& cargo build --release
if ($LASTEXITCODE -ne 0) { throw "cargo build 失败" }
$plainExe = Join-Path $Root "target\release\xu-ascii.exe"
if (-not (Test-Path $plainExe)) { throw "未生成 $plainExe" }

# ---------------------------------------------------------------- 3) 图标资源
# rc.exe 在 Windows SDK 里；找到就用 rc → .res，再由 link.exe 链进 exe。
function Find-Rc {
    $candidates = @()
    if ($env:WindowsSdkDir) { $candidates += (Join-Path $env:WindowsSdkDir "bin") }
    $candidates += "C:\Program Files (x86)\Windows Kits\10\bin"
    foreach ($base in $candidates) {
        if (-not (Test-Path $base)) { continue }
        # 取版本号最大的 x64 目录。
        $dirs = Get-ChildItem $base -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending
        foreach ($d in $dirs) {
            $p = Join-Path $d.FullName "x64\rc.exe"
            if (Test-Path $p) { return $p }
        }
    }
    return $null
}

$rcExe = $null
if (-not $SkipIcon) { $rcExe = Find-Rc }
$builtWithIcon = $false
if ($rcExe) {
    Write-Host "[2/4] 编译图标资源并重新链接（$rcExe）..." -ForegroundColor Yellow
    $assets = Join-Path $Root "assets"
    foreach ($n in @("app1", "app2")) {
        $rcFile = Join-Path $assets "$n.rc"
        $resFile = Join-Path $buildDir "$n.res"
        Push-Location $assets
        & $rcExe /nologo /fo $resFile "$n.rc" | Out-Null
        $rcOk = ($LASTEXITCODE -eq 0)
        Pop-Location
        if (-not $rcOk -or -not (Test-Path $resFile)) { throw "rc.exe 编译 $n.rc 失败" }
    }
    # 用 link-arg 把 .res 交给 MSVC 链接器（link.exe 直接支持 .res 输入）。
    $res1 = (Resolve-Path (Join-Path $buildDir "app1.res")).Path
    & cargo rustc --release -- -C "link-arg=$res1"
    if ($LASTEXITCODE -ne 0) { throw "带图标链接失败" }
    Copy-Item $plainExe (Join-Path $distDir "xu-ascii.exe") -Force
    # 第二份：换成 App2 图标再链接一次。
    $res2 = (Resolve-Path (Join-Path $buildDir "app2.res")).Path
    & cargo rustc --release -- -C "link-arg=$res2"
    if ($LASTEXITCODE -ne 0) { throw "带图标链接失败（App2）" }
    Copy-Item $plainExe (Join-Path $distDir "xu-ascii_App2.exe") -Force
    $builtWithIcon = $true
} else {
    Write-Host "[2/4] 未找到 rc.exe，跳过图标嵌入（单文件版仍会用 pack_sfx 的外壳图标）" -ForegroundColor DarkYellow
    Copy-Item $plainExe (Join-Path $distDir "xu-ascii.exe") -Force
    Copy-Item $plainExe (Join-Path $distDir "xu-ascii_App2.exe") -Force
}

# ---------------------------------------------------------------- 4) 单文件打包
if ($SkipPack) {
    Write-Host "[3/4] 已跳过单文件打包（-SkipPack）" -ForegroundColor DarkYellow
} else {
    Write-Host "[3/4] 打包自解压单文件（shared\pack_sfx.py）..." -ForegroundColor Yellow
    $python = (Get-Command python -ErrorAction SilentlyContinue)
    $gcc = "C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe"
    if (-not $python) {
        Write-Host "  未找到 python，跳过打包" -ForegroundColor DarkYellow
    } elseif (-not (Test-Path $gcc)) {
        Write-Host "  未找到 MinGW gcc（$gcc），跳过打包" -ForegroundColor DarkYellow
    } else {
        # 暂存目录：入口 exe + ffmpeg 目录（全部硬链接，避免复制 660MB）。
        $stage = Join-Path $buildDir "stage"
        if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $stage, (Join-Path $stage "ffmpeg") | Out-Null
        New-Item -ItemType HardLink -Path (Join-Path $stage "xu-ascii.exe") -Target (Join-Path $distDir "xu-ascii.exe") | Out-Null
        foreach ($name in @("ffmpeg.exe", "ffprobe.exe", "ffplay.exe")) {
            New-Item -ItemType HardLink -Path (Join-Path $stage "ffmpeg\$name") -Target (Join-Path $ffDir $name) | Out-Null
        }
        New-Item -ItemType Directory -Force -Path $distApp | Out-Null
        $packer = Join-Path (Split-Path $Root -Parent) "shared\pack_sfx.py"
        foreach ($pair in @(@("xu-ascii_App.exe", "App.ico"), @("xu-ascii_App2.exe", "App2.ico"))) {
            $outExe = Join-Path $distApp $pair[0]
            $icon = Join-Path (Join-Path $Root "assets") $pair[1]
            if (Test-Path $outExe) { Remove-Item $outExe -Force }
            & $python.Source $packer --folder $stage --entry "xu-ascii.exe" --output $outExe --icon $icon
            if ($LASTEXITCODE -ne 0) { throw "pack_sfx 打包失败：$outExe" }
        }
    }
}

# ---------------------------------------------------------------- 5) 汇总
Write-Host "[4/4] 产物清单：" -ForegroundColor Green
Get-ChildItem $distDir -Filter *.exe | ForEach-Object {
    Write-Host ("  dist\" + $_.Name + "  " + [math]::Round($_.Length / 1KB, 1) + " KB")
}
if (Test-Path $distApp) {
    Get-ChildItem $distApp -Filter *.exe | ForEach-Object {
        Write-Host ("  dist_app\" + $_.Name + "  " + [math]::Round($_.Length / 1MB, 1) + " MB")
    }
}
if ($builtWithIcon) { Write-Host "  图标：已通过 rc.exe + link.exe 嵌入 App.ico / App2.ico" -ForegroundColor DarkGray }
Write-Host "构建完成。" -ForegroundColor Cyan
