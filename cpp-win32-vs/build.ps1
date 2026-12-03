# ============================================================================
# build.ps1 —— 徐某 ASCII 字符视频播放器（C++17 + Win32）一键构建脚本
#
# 用法（在 cpp-win32-vs 目录下执行）：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1              # 全量构建 + 打包单文件
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -NoPack      # 只编译，不打包
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -Clean       # 先清理再构建
#
# 产物：
#   build\XyxAsciiWin32.exe        调试/直跑用的 exe（App.ico）
#   build\XyxAsciiWin32_App2.exe   第二个图标版本
#   dist\                          未打包的两个 exe
#   dist_app\XyxAsciiWin32_App.exe  单文件发行包（App.ico，内含 ffmpeg/ffprobe/ffplay）
#   dist_app\XyxAsciiWin32_App2.exe 单文件发行包（App2.ico）
#
# 关键点：全部静态链接（-static -static-libgcc -static-libstdc++），
# 目标机器不需要任何 VC 运行库/DLL；GDI+/comctl32 都是 Windows 自带组件。
# ============================================================================
param(
    [switch]$NoPack,          # 跳过单文件打包
    [switch]$Clean,           # 构建前清理 build/dist/dist_app
    [string]$MinGW = "C:\Qt2025\Tools\mingw1310_64\bin"  # MinGW 工具链目录
)

$ErrorActionPreference = "Stop"
$root = $PSScriptRoot                     # 本脚本所在目录（cpp-win32-vs）
Set-Location $root

$GXX     = Join-Path $MinGW "g++.exe"     # C++ 编译器
$WINDRES = Join-Path $MinGW "windres.exe" # 资源编译器
$PYTHON  = "python"                       # 打包器用 Python（shared/pack_sfx.py）

# --- 工具链检查 -------------------------------------------------------------
if (-not (Test-Path $GXX))     { throw "找不到 g++：$GXX（可用 -MinGW 指定 MinGW 目录）" }
if (-not (Test-Path $WINDRES)) { throw "找不到 windres：$WINDRES" }

# --- 目录准备 ---------------------------------------------------------------
if ($Clean) {
    foreach ($d in @("build", "dist", "dist_app")) {
        if (Test-Path $d) { Remove-Item $d -Recurse -Force }
    }
}
foreach ($d in @("build", "dist", "dist_app", "assets", "ffmpeg")) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d | Out-Null }
}

# --- 1) ffmpeg 三个 exe 用硬链接指向 shared/ffmpeg/bin（不占额外磁盘） --------
$sharedBin = Join-Path (Split-Path $root -Parent) "shared\ffmpeg\bin"
foreach ($tool in @("ffmpeg", "ffplay", "ffprobe")) {
    $dst = Join-Path $root "ffmpeg\$tool.exe"
    if (-not (Test-Path $dst)) {
        $src = Join-Path $sharedBin "$tool.exe"
        if (-not (Test-Path $src)) { throw "缺少 $src，无法随包分发 $tool" }
        New-Item -ItemType HardLink -Path $dst -Target $src | Out-Null
        Write-Host "[link] $tool.exe -> $src"
    }
}

# --- 2) 编译所有源码（每个 cpp 一个 .o，方便增量） ---------------------------
$srcFiles = @(
    "src\Engine\XuAsciiEngine.cpp",
    "src\Media\XuUtil.cpp",
    "src\Media\XuImage.cpp",
    "src\Media\XuFfmpeg.cpp",
    "src\Media\XuPlayback.cpp",
    "src\Export\XuExport.cpp",
    "src\Ui\XuMainWindow.cpp",
    "src\Ui\XuExportDialog.cpp",
    "src\Main\main.cpp"
)
$cxxFlags = @(
    "-std=c++17", "-O2", "-Wall", "-Wextra",
    "-DUNICODE", "-D_UNICODE", "-municode",   # 宽字符 + wWinMain 入口
    "-fno-exceptions"                          # 本项目不用异常，体积更小
)
$objects = @()
foreach ($f in $srcFiles) {
    $obj = Join-Path "build" ((Split-Path $f -Leaf).Replace(".cpp", ".o"))
    Write-Host "[cxx ] $f"
    & $GXX @cxxFlags -c $f -o $obj
    if ($LASTEXITCODE -ne 0) { throw "编译失败：$f" }
    $objects += $obj
}

# --- 3) 编译两份资源（同一份源码，只换图标） --------------------------------
Push-Location "src\res"
& $WINDRES "app1.rc" -O coff -o "..\..\build\app1_res.o"
if ($LASTEXITCODE -ne 0) { Pop-Location; throw "资源编译失败：app1.rc" }
& $WINDRES "app2.rc" -O coff -o "..\..\build\app2_res.o"
if ($LASTEXITCODE -ne 0) { Pop-Location; throw "资源编译失败：app2.rc" }
Pop-Location

# --- 4) 链接两个 exe（静态运行时 + GUI 子系统） -----------------------------
# -mwindows 生成 GUI 子系统（双击不弹黑框）；-municode 配合 wWinMain。
$linkFlags = @(
    "-static", "-static-libgcc", "-static-libstdc++",
    "-mwindows", "-municode", "-s",
    "-lgdiplus", "-lcomctl32", "-lshlwapi", "-lole32", "-luuid",
    "-lgdi32", "-lcomdlg32", "-lshell32", "-luser32", "-ladvapi32"
)
Write-Host "[link] build\XyxAsciiWin32.exe"
& $GXX -o "build\XyxAsciiWin32.exe" @objects "build\app1_res.o" @linkFlags
if ($LASTEXITCODE -ne 0) { throw "链接失败（App.ico 版本）" }

Write-Host "[link] build\XyxAsciiWin32_App2.exe"
& $GXX -o "build\XyxAsciiWin32_App2.exe" @objects "build\app2_res.o" @linkFlags
if ($LASTEXITCODE -ne 0) { throw "链接失败（App2.ico 版本）" }

# --- 5) 复制到 dist（未打包产物） -------------------------------------------
Copy-Item "build\XyxAsciiWin32.exe" "dist\XyxAsciiWin32.exe" -Force
Copy-Item "build\XyxAsciiWin32_App2.exe" "dist\XyxAsciiWin32_App2.exe" -Force

$exeSize = [math]::Round((Get-Item "build\XyxAsciiWin32.exe").Length / 1MB, 2)
Write-Host "[ok  ] 单个 exe：$exeSize MB（静态链接，零 DLL 依赖）"

# --- 6) 打包成真正的单文件（exe + ffmpeg/ffprobe/ffplay） -------------------
if (-not $NoPack) {
    $packer = Join-Path (Split-Path $root -Parent) "shared\pack_sfx.py"
    if (-not (Test-Path $packer)) { throw "找不到打包器：$packer" }

    foreach ($variant in @(
        @{ Stage = "stage_app";  Exe = "XyxAsciiWin32.exe";       Out = "XyxAsciiWin32_App.exe";  Icon = "assets\App.ico" },
        @{ Stage = "stage_app2"; Exe = "XyxAsciiWin32_App2.exe";  Out = "XyxAsciiWin32_App2.exe"; Icon = "assets\App2.ico" }
    )) {
        $stage = Join-Path "build" $variant.Stage
        if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
        New-Item -ItemType Directory -Path $stage | Out-Null
        # 程序本体（入口名固定为 XyxAsciiWin32.exe，两个包只差图标与负载）
        Copy-Item (Join-Path "build" $variant.Exe) (Join-Path $stage "XyxAsciiWin32.exe") -Force
        # ffmpeg 目录：用硬链接，避免复制 600MB+
        $ffStage = Join-Path $stage "ffmpeg"
        New-Item -ItemType Directory -Path $ffStage | Out-Null
        foreach ($tool in @("ffmpeg", "ffplay", "ffprobe")) {
            New-Item -ItemType HardLink -Path (Join-Path $ffStage "$tool.exe") `
                -Target (Join-Path $root "ffmpeg\$tool.exe") | Out-Null
        }
        Write-Host "[pack] $($variant.Out) （内含 ffmpeg + ffprobe + ffplay）"
        & $PYTHON $packer --folder $stage --entry "XyxAsciiWin32.exe" `
            --output (Join-Path "dist_app" $variant.Out) --icon $variant.Icon
        if ($LASTEXITCODE -ne 0) { throw "打包失败：$($variant.Out)" }
    }
}

# --- 7) 结果汇总 -----------------------------------------------------------
Write-Host ""
Write-Host "==== 构建完成 ===="
Get-ChildItem "dist\*.exe" -ErrorAction SilentlyContinue |
    ForEach-Object { Write-Host ("dist\" + $_.Name + "  " + [math]::Round($_.Length / 1MB, 2) + " MB") }
Get-ChildItem "dist_app\*.exe" -ErrorAction SilentlyContinue |
    ForEach-Object { Write-Host ("dist_app\" + $_.Name + "  " + [math]::Round($_.Length / 1MB, 2) + " MB") }
Write-Host ""
Write-Host "自检：dist\XyxAsciiWin32.exe --selftest （退出码 0 表示全部通过）"
