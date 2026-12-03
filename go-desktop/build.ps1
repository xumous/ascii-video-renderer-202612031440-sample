# 徐某 ASCII 视频渲染器 · Go 桌面版 构建脚本
#
# 用法（在 PowerShell 里运行，推荐）：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -RunSelftest      # 构建后自检
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -SkipPack         # 只出单 exe，不做 SFX
#
# 做四件事：
#   1. 把 shared/ffmpeg/bin 的三个 exe 硬链接到 go-desktop/ffmpeg/（省磁盘，构建可复现）；
#   2. 用 mingw 的 windres 生成 src/rsrc.syso（exe 图标），没有 windres 就跳过；
#   3. go build -ldflags "-s -w -H=windowsgui" 产出 dist/XyxAsciiGo.exe（单文件、无控制台）；
#   4. 用 shared/pack_sfx.py 把 exe + ffmpeg 目录打成 dist_app/ 下的两个带图标单文件。

param(
    [switch]$SkipPack,     # 跳过 SFX 单文件打包
    [switch]$RunSelftest   # 构建完成后跑一次 --selftest
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

# ---- 0. 基本路径 ----
$goExe   = Join-Path $root 'runtime\go\bin\go.exe'
$srcDir  = Join-Path $root 'src'
$distDir = Join-Path $root 'dist'
$appDir  = Join-Path $root 'dist_app'
$packDir = Join-Path $root 'build_pack'
$ffmpegDir = Join-Path $root 'ffmpeg'
$assetsDir = Join-Path $root 'assets'
$sharedDir = Join-Path (Split-Path -Parent $root) 'shared'
$upDir     = Split-Path -Parent $root

Write-Host "== 徐某 ASCII 视频渲染器 · Go 桌面版构建 ==" -ForegroundColor Cyan
Write-Host "项目目录：$root"

if (-not (Test-Path $goExe)) {
    throw "未找到项目内置的 Go：$goExe`n请把 go1.23.x.windows-amd64.zip 解压到 go-desktop/runtime/go/（README 有下载地址）。"
}
# Go 的构建缓存与模块缓存都放项目内，避免污染用户目录，也方便清理。
$env:GOCACHE  = Join-Path $root 'runtime\gocache'
$env:GOPATH   = Join-Path $root 'runtime\gopath'
$env:GO111MODULE = 'on'
$env:GOPROXY  = 'off'   # 本版本零第三方依赖，直接关闭代理，构建全程离线

New-Item -ItemType Directory -Force -Path $distDir, $ffmpegDir, $assetsDir | Out-Null

# ---- 1. ffmpeg 三件套：优先硬链接（同一分卷、不额外占空间）----
$binSrc = Join-Path $sharedDir 'ffmpeg\bin'
if (Test-Path $binSrc) {
    foreach ($name in @('ffmpeg.exe', 'ffprobe.exe', 'ffplay.exe')) {
        $src = Join-Path $binSrc $name
        $dst = Join-Path $ffmpegDir $name
        if (Test-Path $dst) { continue }
        if (-not (Test-Path $src)) { throw "缺少 $src" }
        try {
            New-Item -ItemType HardLink -Path $dst -Target $src | Out-Null
            Write-Host "  硬链接 ffmpeg\$name"
        } catch {
            Copy-Item $src $dst -Force
            Write-Host "  复制 ffmpeg\$name（硬链接失败，已改为复制）"
        }
    }
} else {
    Write-Warning "未找到 $binSrc，ffmpeg 目录保持原样（程序运行时会提示手动定位）。"
}

# ---- 2. 图标资源：windres 生成 .syso，Go 会自动把它链进 exe ----
$iconSrc = Join-Path $upDir 'App.ico'
$iconSrc2 = Join-Path $upDir 'App2.ico'
if (Test-Path $iconSrc)  { Copy-Item $iconSrc  (Join-Path $assetsDir 'App.ico')  -Force }
if (Test-Path $iconSrc2) { Copy-Item $iconSrc2 (Join-Path $assetsDir 'App2.ico') -Force }

$windres = 'C:\Qt2025\Tools\mingw1310_64\bin\windres.exe'
if (-not (Test-Path $windres)) {
    $cmd = Get-Command windres.exe -ErrorAction SilentlyContinue
    if ($cmd) { $windres = $cmd.Source }
}
$syso = Join-Path $srcDir 'rsrc.syso'
if ((Test-Path $windres) -and (Test-Path (Join-Path $assetsDir 'App.ico'))) {
    $rc = Join-Path $root 'app.rc'
    # RC 里的路径必须用正斜杠：反斜杠在 RC 字符串里是转义字符，直接写会报
    # "unrecognized escape sequence"，图标就嵌不进去了。
    $icoPath = (Join-Path $assetsDir 'App.ico') -replace '\\', '/'
    # 资源脚本：主图标 + 版本信息（右键属性里能看到“徐某 ASCII 视频渲染器”）。
    $rcText = @"
1 ICON "$icoPath"
1 VERSIONINFO
FILEVERSION 6,0,0,0
PRODUCTVERSION 6,0,0,0
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "080404b0"
    BEGIN
      VALUE "CompanyName", "徐某"
      VALUE "FileDescription", "徐某 ASCII 视频渲染器（Go 桌面版）"
      VALUE "FileVersion", "6.0.0.0"
      VALUE "ProductName", "徐某 ASCII 视频渲染器"
      VALUE "LegalCopyright", "徐某"
    END
  END
  BLOCK "VarFileInfo"
  BEGIN
    VALUE "Translation", 0x804, 1200
  END
END
"@
    # 用 UTF-8（无 BOM）写资源脚本，并告诉 windres 代码页是 65001，中文字符串才不会乱码。
    [System.IO.File]::WriteAllText($rc, $rcText, (New-Object System.Text.UTF8Encoding($false)))
    & $windres -c 65001 -i $rc -O coff -o $syso
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "windres 生成图标资源失败，本次构建不带图标。"
        Remove-Item $syso -ErrorAction SilentlyContinue
    } else {
        Write-Host "  生成图标资源 src\rsrc.syso"
        # 资源脚本只是中间产物，生成 .syso 后删掉，保持目录干净。
        Remove-Item $rc -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "  跳过图标资源（未找到 windres，或缺 assets\App.ico）"
    Remove-Item $syso -ErrorAction SilentlyContinue
}

# ---- 3. 编译单文件 exe ----
# -s -w 去掉符号表和调试信息；-H=windowsgui 表示 GUI 子系统（双击不弹黑框）。
$outExe = Join-Path $distDir 'XyxAsciiGo.exe'
Push-Location $root
try {
    & $goExe build -trimpath -o $outExe -ldflags '-s -w -H=windowsgui' ./src
    if ($LASTEXITCODE -ne 0) { throw "go build 失败（退出码 $LASTEXITCODE）" }
} finally {
    Pop-Location
}
$sizeMB = [math]::Round((Get-Item $outExe).Length / 1MB, 2)
Write-Host "  产出 $outExe（$sizeMB MB）" -ForegroundColor Green

# ---- 4. 打包 SFX 单文件（带 App/App2 两个图标）----
if (-not $SkipPack) {
    $python = $null
    $cmdPy = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmdPy) { $python = $cmdPy.Source }
    if (-not $python) {
        Write-Warning "找不到 python.exe，跳过 SFX 打包。"
    } elseif (-not (Test-Path (Join-Path $sharedDir 'pack_sfx.py'))) {
        Write-Warning "找不到 shared/pack_sfx.py，跳过 SFX 打包。"
    } else {
        # 准备打包目录：exe 在根，ffmpeg/ 与 assets/ 在旁，和 dist 的目录结构一致。
        Remove-Item $packDir -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force -Path $packDir | Out-Null
        Copy-Item $outExe (Join-Path $packDir 'XyxAsciiGo.exe') -Force
        Copy-Item $ffmpegDir (Join-Path $packDir 'ffmpeg') -Recurse -Force
        Copy-Item $assetsDir (Join-Path $packDir 'assets') -Recurse -Force
        New-Item -ItemType Directory -Force -Path $appDir | Out-Null
        # 两个外壳只是图标不同，内容完全一致（对应原版 App/App2）。
        & $python (Join-Path $sharedDir 'pack_sfx.py') --folder $packDir --entry 'XyxAsciiGo.exe' `
            --output (Join-Path $appDir 'XyxAsciiGo_App.exe') --icon (Join-Path $assetsDir 'App.ico')
        if ($LASTEXITCODE -ne 0) { throw "打包 App 失败" }
        & $python (Join-Path $sharedDir 'pack_sfx.py') --folder $packDir --entry 'XyxAsciiGo.exe' `
            --output (Join-Path $appDir 'XyxAsciiGo_App2.exe') --icon (Join-Path $assetsDir 'App2.ico')
        if ($LASTEXITCODE -ne 0) { throw "打包 App2 失败" }
        Get-ChildItem $appDir -Filter *.exe | ForEach-Object {
            Write-Host ("  产出 {0}（{1} MB）" -f $_.FullName, [math]::Round($_.Length / 1MB, 2)) -ForegroundColor Green
        }
        # 打包用的临时目录里有 600MB 以上的 exe 副本，用完立刻删，避免重复占盘。
        Remove-Item $packDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---- 5. 可选自检 ----
if ($RunSelftest) {
    Write-Host "== 运行 --selftest ==" -ForegroundColor Cyan
    $p = Start-Process -FilePath $outExe -ArgumentList '--selftest' -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput (Join-Path $distDir 'selftest.out.txt') `
        -RedirectStandardError (Join-Path $distDir 'selftest.err.txt')
    Get-Content (Join-Path $distDir 'selftest.out.txt')
    if ($p.ExitCode -ne 0) { throw "自检失败（退出码 $($p.ExitCode)）" }
    Write-Host "自检通过（退出码 0）" -ForegroundColor Green
}

Write-Host "全部完成。" -ForegroundColor Cyan
