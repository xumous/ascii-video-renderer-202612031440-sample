# =============================================================================
# 徐某 ASCII 视频渲染器 · R + tcltk 桌面版 构建脚本
# 文件：build.ps1            作者：徐某
#
# 用法（PowerShell）：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1                # 完整构建（含单文件 exe）
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -SkipPack      # 只编译启动器，不打包
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -RunSelftest   # 构建后跑一次 --selftest
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -InstallR      # 只安装 / 修复 R 运行时
#
# 做五件事：
#   1. 准备 R 运行时：r-desktop/runtime/R 不存在时，从 CRAN（失败自动换清华镜像）
#      下载 R-4.6.2-win.exe 并静默安装到该目录（Inno Setup 的 /VERYSILENT /DIR=…）；
#   2. 把 shared/ffmpeg/bin 的 ffmpeg/ffprobe/ffplay 硬链接到 r-desktop/ffmpeg/
#      （硬链接不占额外空间；失败自动改成复制）；
#   3. 复制图标到 assets/，并用 mingw 的 windres + gcc 编译 native/launcher.c，
#      产出 dist/XyxAsciiR.exe（带图标、GUI 子系统、双击无黑框）；
#   4. 用 shared/pack_sfx.py 把 [启动器 + src + ffmpeg + R 运行时 + assets]
#      打成两个单文件 exe（App.ico / App2.ico 两个图标），放进 dist_app/；
#   5. 可选跑一次自检，确认 R/tcltk、图集、渲染、长视频修复全部通过。
#
# 注意：本脚本必须以 UTF-8 with BOM 保存，否则 PowerShell 5 会把中文读成乱码。
# =============================================================================

param(
    [switch]$SkipPack,      # 跳过单文件 exe 打包（只想快速验证时用）
    [switch]$RunSelftest,   # 构建完成后跑一次 --selftest
    [switch]$InstallR       # 只准备 R 运行时
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path        # r-desktop 目录
$upDir = Split-Path -Parent $root                              # 项目根目录
$sharedDir = Join-Path $upDir 'shared'                          # 公共资源目录

$srcDir = Join-Path $root 'src'                                 # R 源码
$nativeDir = Join-Path $root 'native'                           # C 启动器源码
$assetsDir = Join-Path $root 'assets'                           # 图标
$ffmpegDir = Join-Path $root 'ffmpeg'                           # 随包 ffmpeg
$runtimeDir = Join-Path $root 'runtime'                         # 运行时根目录
$rDir = Join-Path $runtimeDir 'R'                               # R 安装目录
$distDir = Join-Path $root 'dist'                               # 本版本产物
$appDir = Join-Path $root 'dist_app'                            # 单文件 exe 产物
$packDir = Join-Path $root 'build_pack'                         # 打包临时目录
$rscript = Join-Path $rDir 'bin\Rscript.exe'                    # R 脚本解释器

Write-Host "== 徐某 ASCII 视频渲染器 · R/tcltk 桌面版构建 ==" -ForegroundColor Cyan
Write-Host "项目目录：$root"

# -----------------------------------------------------------------------------
# 0. R 运行时的临时目录：R for Windows 要求 TMP 路径里不能有空格，
#    否则直接 Fatal error: 'R_TempDir' contains space。
#    本脚本内所有 R 调用都统一用 runtime\tmp。
# -----------------------------------------------------------------------------
$xuTmp = Join-Path $runtimeDir 'tmp'
New-Item -ItemType Directory -Force -Path $xuTmp | Out-Null
$env:TMP = $xuTmp
$env:TEMP = $xuTmp
$env:TMPDIR = $xuTmp

# -----------------------------------------------------------------------------
# 1. 准备 R 运行时（缺了才装；已存在就跳过，节省时间）
# -----------------------------------------------------------------------------
if (-not (Test-Path $rscript)) {
    Write-Host "== 1/5 安装 R 运行时 ==" -ForegroundColor Cyan
    $installer = Join-Path $runtimeDir 'R-4.6.2-win.exe'
    if (-not (Test-Path $installer)) {
        # CRAN 主站优先，失败换清华镜像（国内网络更稳）。两个地址都记录在 README。
        $urls = @(
            'https://cloud.r-project.org/bin/windows/base/R-4.6.2-win.exe',
            'https://mirrors.tuna.tsinghua.edu.cn/CRAN/bin/windows/base/R-4.6.2-win.exe'
        )
        $got = $false
        foreach ($u in $urls) {
            Write-Host "  下载 $u"
            try {
                # curl.exe 自带进度，且比 Invoke-WebRequest 稳定（不会有 IE 引擎问题）。
                & curl.exe -L --fail --retry 2 -o $installer $u
                if ($LASTEXITCODE -eq 0 -and (Test-Path $installer) -and (Get-Item $installer).Length -gt 50MB) {
                    $got = $true
                    break
                }
            } catch {
                Write-Warning "  下载失败：$($_.Exception.Message)"
            }
        }
        if (-not $got) {
            throw "下载 R 安装包失败，请手动下载 R-4.6.2-win.exe 放到 $runtimeDir 后重跑本脚本。"
        }
    } else {
        Write-Host "  已存在安装包：$installer"
    }
    # 静默安装到项目内目录（Inno Setup 参数）：/DIR 必须带引号，路径里有空格也不会断。
    Write-Host "  静默安装到 $rDir"
    $p = Start-Process -FilePath $installer -Wait -PassThru -ArgumentList @(
        '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/DIR=`"$rDir`""
    )
    if ($p.ExitCode -ne 0) { throw "R 安装失败（退出码 $($p.ExitCode)）" }
    if (-not (Test-Path $rscript)) { throw "安装后仍找不到 $rscript" }
} else {
    Write-Host "== 1/5 R 运行时已就绪：$rscript" -ForegroundColor DarkGray
}

# 记录一下 R 版本与 tcltk 能力（构建日志里能看到，出问题好排查）。
$rInfo = & $rscript -e 'cat(R.version.string, "| tcltk:", capabilities("tcltk"))'
Write-Host "  $rInfo"

if ($InstallR) {
    Write-Host "只装运行时，结束。" -ForegroundColor Green
    exit 0
}

# -----------------------------------------------------------------------------
# 2. 随包 ffmpeg：硬链接（同一分卷不额外占空间），失败则复制
# -----------------------------------------------------------------------------
Write-Host "== 2/5 准备 ffmpeg ==" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $ffmpegDir, $assetsDir, $distDir, $appDir | Out-Null
$binSrc = Join-Path $sharedDir 'ffmpeg\bin'
if (-not (Test-Path $binSrc)) { throw "缺少 $binSrc（ffmpeg 二进制目录）" }
foreach ($name in @('ffmpeg.exe', 'ffprobe.exe', 'ffplay.exe')) {
    $src = Join-Path $binSrc $name
    $dst = Join-Path $ffmpegDir $name
    if (-not (Test-Path $src)) { throw "缺少 $src" }
    if (Test-Path $dst) {
        # 已存在就不重复创建（硬链接重建会报“文件已存在”）。
        Write-Host "  已存在 ffmpeg\$name"
        continue
    }
    try {
        New-Item -ItemType HardLink -Path $dst -Target $src | Out-Null
        Write-Host "  硬链接 ffmpeg\$name"
    } catch {
        Copy-Item $src $dst -Force
        Write-Host "  复制 ffmpeg\$name（硬链接失败，已改为复制）"
    }
}

# -----------------------------------------------------------------------------
# 3. 图标 + 编译原生启动器
# -----------------------------------------------------------------------------
Write-Host "== 3/5 编译启动器 ==" -ForegroundColor Cyan
# 图标从项目根复制到 assets（两个图标对应原版 App/App2）。
foreach ($ico in @('App.ico', 'App2.ico')) {
    $s = Join-Path $upDir $ico
    if (Test-Path $s) { Copy-Item $s (Join-Path $assetsDir $ico) -Force }
}
$iconApp = Join-Path $assetsDir 'App.ico'
if (-not (Test-Path $iconApp)) { throw "缺少图标 $iconApp" }

# 找 gcc / windres：优先用 Qt 自带的 mingw（和 shared/pack_sfx.py 保持一致）。
$gccCandidates = @(
    'C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe',
    'C:\msys64\ucrt64\bin\gcc.exe'
)
$gcc = $null
foreach ($c in $gccCandidates) { if (Test-Path $c) { $gcc = $c; break } }
if (-not $gcc) {
    $cmd = Get-Command gcc.exe -ErrorAction SilentlyContinue
    if ($cmd) { $gcc = $cmd.Source }
}
if (-not $gcc) { throw "找不到 gcc.exe（请安装 MinGW-w64 或 Qt 自带 mingw）" }
$windres = Join-Path (Split-Path -Parent $gcc) 'windres.exe'
if (-not (Test-Path $windres)) {
    $cmd = Get-Command windres.exe -ErrorAction SilentlyContinue
    if ($cmd) { $windres = $cmd.Source }
}
if (-not (Test-Path $windres)) { throw "找不到 windres.exe" }
Write-Host "  gcc=$gcc"

# 生成资源脚本：主图标 + 版本信息（右键属性里能看到“徐某”）。
$rcFile = Join-Path $nativeDir 'launcher.rc'
$icoForRc = $iconApp -replace '\\', '/'            # RC 里反斜杠是转义符，必须用正斜杠
$rcText = @"
1 ICON "$icoForRc"
1 VERSIONINFO
FILEVERSION 6,0,0,0
PRODUCTVERSION 6,0,0,0
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "080404b0"
    BEGIN
      VALUE "CompanyName", "徐某"
      VALUE "FileDescription", "徐某 ASCII 视频渲染器（R + tcltk 桌面版）"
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
# 用无 BOM 的 UTF-8 写，并告诉 windres 代码页是 65001，中文字符串才不会乱码。
[System.IO.File]::WriteAllText($rcFile, $rcText, (New-Object System.Text.UTF8Encoding($false)))
$resObj = Join-Path $nativeDir 'launcher.res.o'
& $windres -c 65001 -i $rcFile -O coff -o $resObj
if ($LASTEXITCODE -ne 0) { throw "windres 编译资源失败" }

# 编译启动器：-municode 用 wWinMain，-mwindows 生成 GUI 子系统（双击不弹黑框）。
$launcherExe = Join-Path $distDir 'XyxAsciiR.exe'
& $gcc -O2 -s -municode -mwindows (Join-Path $nativeDir 'launcher.c') $resObj -o $launcherExe -luser32 -lshell32
if ($LASTEXITCODE -ne 0) { throw "gcc 编译启动器失败" }
# 顺手再编译一个控制台版本：命令行调试/自动化更直观（不算交付物，只是方便开发）。
$launcherCon = Join-Path $distDir 'XyxAsciiR_console.exe'
& $gcc -O2 -s -municode (Join-Path $nativeDir 'launcher.c') $resObj -o $launcherCon -luser32 -lshell32
$sizeMB = [math]::Round((Get-Item $launcherExe).Length / 1MB, 2)
Write-Host "  产出 $launcherExe（$sizeMB MB，含控制台版 $launcherCon）" -ForegroundColor Green

# -----------------------------------------------------------------------------
# 4. 单文件 exe（自解压外壳 + 整个程序目录）
# -----------------------------------------------------------------------------
if (-not $SkipPack) {
    Write-Host "== 4/5 打包单文件 exe ==" -ForegroundColor Cyan
    $python = $null
    $cmdPy = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmdPy) { $python = $cmdPy.Source }
    if (-not $python) { throw "找不到 python.exe（打包脚本 shared/pack_sfx.py 需要它）" }

    # 4.1 准备打包目录：布局必须和运行时一致
    #     <pack>\XyxAsciiR.exe  ← 入口（启动器）
    #     <pack>\src\…          ← R 源码
    #     <pack>\ffmpeg\…       ← 三个 ffmpeg exe
    #     <pack>\runtime\R\…    ← R 运行时
    #     <pack>\assets\…       ← 图标（界面不强制，但保持一致）
    Remove-Item $packDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $packDir | Out-Null

    # 用“硬链接镜像”代替复制：R 运行时 190MB + ffmpeg 660MB，复制太慢太占盘。
    function Mirror-Tree([string]$source, [string]$target) {
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        Get-ChildItem $source -Recurse -File | ForEach-Object {
            $rel = $_.FullName.Substring($source.Length + 1)
            $dst = Join-Path $target $rel
            $dstDir = Split-Path -Parent $dst
            if (-not (Test-Path $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }
            try {
                New-Item -ItemType HardLink -Path $dst -Target $_.FullName | Out-Null
            } catch {
                Copy-Item $_.FullName $dst -Force
            }
        }
    }

    Write-Host "  镜像 src / assets / ffmpeg / runtime\R 到 build_pack（硬链接优先）"
    Mirror-Tree $srcDir (Join-Path $packDir 'src')
    Mirror-Tree $assetsDir (Join-Path $packDir 'assets')
    Mirror-Tree $ffmpegDir (Join-Path $packDir 'ffmpeg')
    Mirror-Tree $rDir (Join-Path $packDir 'runtime\R')
    Copy-Item $launcherExe (Join-Path $packDir 'XyxAsciiR.exe') -Force

    # 4.2 打包两个图标版本
    foreach ($pair in @(@('XyxAsciiR_App.exe', 'App.ico'), @('XyxAsciiR_App2.exe', 'App2.ico'))) {
        $outExe = Join-Path $appDir $pair[0]
        $ico = Join-Path $assetsDir $pair[1]
        Write-Host "  打包 $($pair[0])（约 900MB，请耐心等待）"
        & $python (Join-Path $sharedDir 'pack_sfx.py') --folder $packDir --entry 'XyxAsciiR.exe' `
            --output $outExe --icon $ico
        if ($LASTEXITCODE -ne 0) { throw "打包 $($pair[0]) 失败" }
        $mb = [math]::Round((Get-Item $outExe).Length / 1MB, 1)
        Write-Host "  产出 $outExe（$mb MB）" -ForegroundColor Green
    }

    # 4.3 清理临时目录（里面有 850MB 的硬链接/副本，用完立刻删）
    Remove-Item $packDir -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host "== 4/5 跳过单文件打包（-SkipPack）" -ForegroundColor DarkGray
}

# -----------------------------------------------------------------------------
# 5. 自检（可选）：直接调用源码版 Rscript，验证引擎与长视频修复
# -----------------------------------------------------------------------------
if ($RunSelftest) {
    Write-Host "== 5/5 运行 --selftest ==" -ForegroundColor Cyan
    $mainR = Join-Path $srcDir 'main.R'
    & $rscript --vanilla $mainR --selftest
    if ($LASTEXITCODE -ne 0) { throw "自检失败（退出码 $LASTEXITCODE）" }
    Write-Host "自检通过（退出码 0）" -ForegroundColor Green
}

Write-Host "全部完成。" -ForegroundColor Cyan
Write-Host "  启动器：$launcherExe"
if (-not $SkipPack) { Write-Host "  单文件：$appDir\XyxAsciiR_App.exe / XyxAsciiR_App2.exe" }
