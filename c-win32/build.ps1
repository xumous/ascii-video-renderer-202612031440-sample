# =============================================================================
# build.ps1 —— 徐某 ASCII 字符视频渲染器（c-win32 纯 C99 版）一键构建脚本
#
# 做的事（按顺序）：
#   1. 定位 MinGW gcc/windres 工具链；
#   2. 准备 build/dist/dist_app/assets/ffmpeg 目录，把 shared 里的 ffmpeg
#      三件套硬链接进来（不占双份磁盘），复制两个图标；
#   3. windres 分别编入 App.ico / App2.ico；
#   4. gcc 静态编译出两个单 exe（默认系统样式、零 DLL 依赖）；
#   5. 跑 --selftest 验证（失败立即报错退出）；
#   6. 用 shared/pack_sfx.py 把 exe+ffmpeg+图标打成真正的单文件 exe；
#   7. 打印文件清单与大小。
#
# 用法：在 c-win32 目录里执行
#   powershell -ExecutionPolicy Bypass -File .\build.ps1
# 可选环境变量：
#   MINGW_BIN    指定 MinGW 的 bin 目录（默认自动探测 C:\Qt2025\Tools\mingw1310_64\bin）
#   PYTHON       指定 python.exe（默认用 shared\tools-venv 或 PATH 里的 python）
# 跳过打包（只出两个 exe，快很多）：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -NoPack
# =============================================================================
param(
    [switch]$NoPack      # 只编译 exe，不生成单文件发行包
)

$ErrorActionPreference = 'Stop'

# --- 路径常量 ---------------------------------------------------------------
$Root        = $PSScriptRoot                                  # c-win32 目录
$Parent      = Split-Path $Root -Parent                       # 仓库根目录
$Src         = Join-Path $Root 'src'                          # 源码
$BuildDir    = Join-Path $Root 'build'                        # 中间产物
$Dist        = Join-Path $Root 'dist'                         # 两个 exe
$DistApp     = Join-Path $Root 'dist_app'                     # 单文件产物
$AssetsDir   = Join-Path $Root 'assets'                       # 图标
$FfmpegDir   = Join-Path $Root 'ffmpeg'                       # 随包 ffmpeg
$SharedFfm   = Join-Path $Parent 'shared\ffmpeg\bin'          # 共享 ffmpeg 源
$PackScript  = Join-Path $Parent 'shared\pack_sfx.py'         # 单文件打包器

Write-Host '== 徐某 ASCII c-win32 构建开始 ==' -ForegroundColor Cyan

# --- 1. 工具链 --------------------------------------------------------------
# 先看环境变量，再看两个常见安装位置，最后退回 PATH 里的 gcc。
$MingwBin = $env:MINGW_BIN
if (-not $MingwBin) {
    foreach ($cand in @('C:\Qt2025\Tools\mingw1310_64\bin', 'C:\mingw64\bin', 'C:\msys64\mingw64\bin')) {
        if (Test-Path (Join-Path $cand 'gcc.exe')) { $MingwBin = $cand; break }
    }
}
if (-not $MingwBin) {
    $g = Get-Command gcc.exe -ErrorAction SilentlyContinue
    if ($g) { $MingwBin = Split-Path $g.Source }
}
if (-not $MingwBin) {
    throw '未找到 MinGW 工具链：请设置环境变量 MINGW_BIN 指向含 gcc.exe 的目录。'
}
$Gcc     = Join-Path $MingwBin 'gcc.exe'
$Windres = Join-Path $MingwBin 'windres.exe'
Write-Host "工具链：$MingwBin"

# --- 2. 目录与素材 ----------------------------------------------------------
# build/dist/dist_app 每次都重建（避免旧对象文件混进来）。
foreach ($d in @($BuildDir, $Dist, $DistApp, $AssetsDir, $FfmpegDir)) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}

# 图标：仓库根有 App.ico / App2.ico，缺失时才复制（允许用户自定义后不被覆盖）。
foreach ($ico in @('App.ico', 'App2.ico')) {
    $dst = Join-Path $AssetsDir $ico
    $srcIco = Join-Path $Parent $ico
    if (-not (Test-Path $dst)) {
        if (-not (Test-Path $srcIco)) { throw "缺少图标：$srcIco" }
        Copy-Item $srcIco $dst -Force
        Write-Host "复制图标：$ico"
    }
}

# ffmpeg 三件套：硬链接（同一磁盘零拷贝）；跨盘等失败时退回复制。
foreach ($name in @('ffmpeg.exe', 'ffplay.exe', 'ffprobe.exe')) {
    $dst = Join-Path $FfmpegDir $name
    $srcExe = Join-Path $SharedFfm $name
    if (-not (Test-Path $srcExe)) { throw "缺少 ffmpeg：$srcExe" }
    if (Test-Path $dst) { Remove-Item $dst -Force }
    try {
        New-Item -ItemType HardLink -Path $dst -Target $srcExe | Out-Null
    } catch {
        Copy-Item $srcExe $dst -Force
    }
}
Write-Host 'ffmpeg 三件套已就位（硬链接）'

# --- 3. 编译资源（两个图标各一份） -----------------------------------------
# windres 把 .ico 编成 .o，再由 gcc 链接进 exe；资源 ID 1 即主图标。
& $Windres (Join-Path $Src 'xu_app1.rc') -O coff -o (Join-Path $BuildDir 'app1.res.o')
if ($LASTEXITCODE -ne 0) { throw 'windres 编译 xu_app1.rc 失败' }
& $Windres (Join-Path $Src 'xu_app2.rc') -O coff -o (Join-Path $BuildDir 'app2.res.o')
if ($LASTEXITCODE -ne 0) { throw 'windres 编译 xu_app2.rc 失败' }
Write-Host '图标资源编译完成'

# --- 4. 编译（纯 C99，静态链接，GUI 子系统） -------------------------------
# 源文件清单：顺序无关，gcc 会各自独立编译后链接。
$Sources = @(
    (Join-Path $Src 'xu_common.c'),
    (Join-Path $Src 'xu_engine.c'),
    (Join-Path $Src 'xu_media.c'),
    (Join-Path $Src 'xu_export.c'),
    (Join-Path $Src 'xu_cli.c'),
    (Join-Path $Src 'xu_ui.c'),
    (Join-Path $Src 'main.c')
)
# 编译参数说明：
#   -std=c99     纯 C99（工程里没有一行 C++）
#   -O2          发布优化
#   -static      静态链接 MinGW 运行时，目标机零 DLL 依赖
#   -municode    入口用 wWinMain（宽字符命令行，中文路径不乱码）
#   -mwindows    GUI 子系统，双击不弹黑框
$CommonFlags = @('-std=c99', '-O2', '-static', '-municode', '-mwindows',
                 "-I$Src", '-Wall', '-Wextra')
# 链接库说明：
#   gdiplus    PNG/JPEG 读写（GDI+ flat C 接口）
#   comctl32   状态栏 / 滑块 / 进度条
#   shell32    拖放 + CommandLineToArgvW
#   ole32/uuid GDI+ 与系统 COM 组件所需
#   comdlg32   打开/保存文件对话框
#   gdi32/user32/kernel32 基础 Win32
$Libs = @('-lgdiplus', '-lcomctl32', '-lshell32', '-lole32', '-luuid',
          '-lcomdlg32', '-lgdi32', '-luser32', '-lkernel32')

# 两个 exe：图标不同、程序完全相同。
$Targets = @(
    @{ Name = 'c-win32.exe';      Res = 'app1.res.o' },
    @{ Name = 'c-win32_App2.exe'; Res = 'app2.res.o' }
)
foreach ($t in $Targets) {
    $out = Join-Path $Dist $t.Name
    & $Gcc @CommonFlags @Sources (Join-Path $BuildDir $t.Res) '-o' $out @Libs
    if ($LASTEXITCODE -ne 0) { throw "编译 $($t.Name) 失败" }
    $size = [math]::Round((Get-Item $out).Length / 1KB, 1)
    Write-Host ("编译完成：dist\{0}（{1} KB）" -f $t.Name, $size)
}

# --- 5. 自检 ----------------------------------------------------------------
# 用发布 exe 跑 --selftest：验证图集、渲染、TXT、PNG、长视频/短音频导出与防覆盖。
$selftestLog = Join-Path $BuildDir 'selftest.log'
$p = Start-Process -FilePath (Join-Path $Dist 'c-win32.exe') -ArgumentList '--selftest' `
                   -NoNewWindow -Wait -PassThru -RedirectStandardOutput $selftestLog
# 自检输出是 UTF-8（程序检测到 stdout 是管道时用 UTF-8），这里按 UTF-8 读回来。
Get-Content $selftestLog -Encoding UTF8 | ForEach-Object { Write-Host "  $_" }
if ($p.ExitCode -ne 0) { throw "自检失败，退出码 $($p.ExitCode)" }
Write-Host '自检通过（退出码 0）' -ForegroundColor Green

# --- 6. 单文件打包 ----------------------------------------------------------
if ($NoPack) {
    Write-Host '已指定 -NoPack，跳过单文件打包' -ForegroundColor Yellow
    return
}

# 找 python（pack_sfx.py 只用标准库，任意 3.x 都行）。
$Python = $env:PYTHON
if (-not $Python) {
    $venv = Join-Path $Parent 'shared\tools-venv\Scripts\python.exe'
    if (Test-Path $venv) { $Python = $venv }
    else {
        $pc = Get-Command python.exe -ErrorAction SilentlyContinue
        if ($pc) { $Python = $pc.Source }
    }
}
if (-not $Python) { throw '未找到 python，无法打包单文件（可加 -NoPack 跳过）' }

# 两个暂存目录：每个包各自的入口 exe 与图标；ffmpeg 用硬链接避免多占磁盘。
$packs = @(
    @{ Stage = 'stage_app1'; Exe = 'c-win32.exe';      Ico = 'App.ico';  Out = 'c-win32_App.exe' },
    @{ Stage = 'stage_app2'; Exe = 'c-win32_App2.exe'; Ico = 'App2.ico'; Out = 'c-win32_App2.exe' }
)
foreach ($pk in $packs) {
    $stage = Join-Path $DistApp $pk.Stage
    if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    # 入口 exe 改名为固定名字，保证包内路径稳定。
    Copy-Item (Join-Path $Dist $pk.Exe) (Join-Path $stage 'c-win32.exe') -Force
    # 图标（运行期“另存/关于”等地方还能用到，也方便用户识别）。
    Copy-Item (Join-Path $AssetsDir 'App.ico')  (Join-Path $stage 'App.ico')  -Force
    Copy-Item (Join-Path $AssetsDir 'App2.ico') (Join-Path $stage 'App2.ico') -Force
    # ffmpeg 目录：硬链接，打包器会逐个读出来写进负载。
    $stageFf = Join-Path $stage 'ffmpeg'
    New-Item -ItemType Directory -Force -Path $stageFf | Out-Null
    foreach ($name in @('ffmpeg.exe', 'ffplay.exe', 'ffprobe.exe')) {
        $srcExe = Join-Path $FfmpegDir $name
        $dstExe = Join-Path $stageFf $name
        try { New-Item -ItemType HardLink -Path $dstExe -Target $srcExe | Out-Null }
        catch { Copy-Item $srcExe $dstExe -Force }
    }
    # 调 pack_sfx.py：stub + 负载 + 尾部，产出一个 exe。
    Write-Host "打包 $($pk.Out) …（约 670 MB，需要一点时间）"
    & $Python $PackScript --folder $stage --entry 'c-win32.exe' `
                          --output (Join-Path $DistApp $pk.Out) `
                          --icon (Join-Path $AssetsDir $pk.Ico)
    if ($LASTEXITCODE -ne 0) { throw "打包 $($pk.Out) 失败" }
    # 暂存目录用完删掉（内容已经打进 exe）。
    Remove-Item $stage -Recurse -Force
}

# --- 7. 汇总 ----------------------------------------------------------------
Write-Host ''
Write-Host '== 构建产物 ==' -ForegroundColor Cyan
Get-ChildItem $Dist -Filter *.exe | ForEach-Object {
    Write-Host ("  dist\{0}  {1:N1} MB" -f $_.Name, ($_.Length / 1MB))
}
Get-ChildItem $DistApp -Filter *.exe | ForEach-Object {
    Write-Host ("  dist_app\{0}  {1:N1} MB（单文件，含 ffmpeg）" -f $_.Name, ($_.Length / 1MB))
}
Write-Host '== 构建完成 ==' -ForegroundColor Green
