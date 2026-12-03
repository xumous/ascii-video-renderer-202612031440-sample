# =============================================================================
# build.ps1 —— 徐某 ASCII 字符视频渲染器（x86-64 GAS 汇编版）一键构建脚本
#
# 做的事（严格按顺序）：
#   1. 定位 MinGW 工具链（gcc.exe / windres.exe），没有就报错并给出解决提示；
#   2. 准备 build / dist / dist_app / assets / ffmpeg 目录；
#   3. 把仓库根的 App.ico / App2.ico 复制到 assets（已存在则不覆盖，方便自定义）；
#   4. 把 shared/ffmpeg/bin 下的 ffmpeg/ffplay/ffprobe 硬链接进 ffmpeg 目录
#      （同盘零拷贝；跨盘失败才退化成复制）；
#   5. 生成两张"代码里的数据表"：
#        build/gen_strings.py  src/xu_strings.txt → src/xu_strings.S（UTF-16LE 文案表）
#        build/gen_atlas.py    shared/atlas_blob.h → src/xu_atlas_data.S（95 字符图集）
#   6. 逐个汇编 10 个 .S（gcc -c，Intel 语法，-O2），再一次性静态链接；
#   7. windres 把 xu_app1.rc / xu_app2.rc 编译成两份资源对象，
#      分别链接出 dist\xu_ascii_asm.exe（App.ico）与 dist\xu_ascii_asm_App2.exe（App2.ico）；
#   8. 用发布出来的 exe 跑 --selftest（图集/渲染/TXT/PNG/探测/导出/防覆盖七项），
#      退出码非 0 立即失败；
#   9. 用 shared/pack_sfx.py 把 exe+ffmpeg+图标打成两个真正的单文件 exe（dist_app）；
#  10. 打印产物清单与大小。
#
# 用法（在 asm-desktop 目录里执行）：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1
# 只编 exe、不打包单文件（快很多）：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -NoPack
# 可选环境变量：
#   MINGW_BIN  指定 MinGW 的 bin 目录（默认自动探测 C:\Qt2025\Tools\mingw1310_64\bin）
#   PYTHON     指定 python.exe（默认用 shared\tools-venv 或 PATH 里的 python）
# =============================================================================
param(
    [switch]$NoPack      # 只编译两个 exe，不生成单文件发行包
)

$ErrorActionPreference = 'Stop'

# --- 路径常量 ---------------------------------------------------------------
$Root      = $PSScriptRoot                              # asm-desktop 目录
$Parent    = Split-Path $Root -Parent                   # 仓库根目录
$Src       = Join-Path $Root 'src'                      # 汇编源码
$BuildDir  = Join-Path $Root 'build'                    # 中间产物（.o / 日志）
$Dist      = Join-Path $Root 'dist'                     # 两个 exe
$DistApp   = Join-Path $Root 'dist_app'                 # 单文件产物
$AssetsDir = Join-Path $Root 'assets'                   # 图标
$FfmpegDir = Join-Path $Root 'ffmpeg'                   # 随包 ffmpeg
$SharedFfm = Join-Path $Parent 'shared\ffmpeg\bin'      # 共享 ffmpeg 源
$PackPy    = Join-Path $Parent 'shared\pack_sfx.py'     # 单文件打包器

Write-Host '== 徐某 ASCII 字符视频渲染器 · x86-64 汇编版 构建开始 ==' -ForegroundColor Cyan

# --- 1. 工具链 --------------------------------------------------------------
# 先看环境变量，再试几个常见安装位置，最后退回 PATH 里的 gcc。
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
    throw '未找到 MinGW 工具链：请安装 MinGW-w64 并设置环境变量 MINGW_BIN 指向含 gcc.exe 的目录。'
}
$Gcc     = Join-Path $MingwBin 'gcc.exe'
$Windres = Join-Path $MingwBin 'windres.exe'
if (-not (Test-Path $Windres)) { throw "缺少 windres.exe：$Windres" }
Write-Host "工具链：$MingwBin"

# python：生成脚本与打包器都只用标准库，任意 3.x 都行
$Python = $env:PYTHON
if (-not $Python) {
    $venv = Join-Path $Parent 'shared\tools-venv\Scripts\python.exe'
    if (Test-Path $venv) { $Python = $venv }
    else {
        $pc = Get-Command python.exe -ErrorAction SilentlyContinue
        if ($pc) { $Python = $pc.Source }
    }
}
if (-not $Python) { throw '未找到 python，无法生成文案表/图集（可设置环境变量 PYTHON）' }
Write-Host "python：$Python"

# --- 2. 目录 ----------------------------------------------------------------
foreach ($d in @($BuildDir, $Dist, $AssetsDir, $FfmpegDir)) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}

# --- 3. 图标 ----------------------------------------------------------------
# 两个 exe 只有图标不同：App.ico / App2.ico 由 windres 分别编进资源。
foreach ($ico in @('App.ico', 'App2.ico')) {
    $dstIco = Join-Path $AssetsDir $ico
    $srcIco = Join-Path $Parent $ico
    if (-not (Test-Path $dstIco)) {
        if (-not (Test-Path $srcIco)) { throw "缺少图标：$srcIco" }
        Copy-Item $srcIco $dstIco -Force
        Write-Host "复制图标：$ico"
    }
}

# --- 4. ffmpeg 三件套 -------------------------------------------------------
# 硬链接零拷贝；已存在就跳过（避免每次构建都删了重建）。
foreach ($name in @('ffmpeg.exe', 'ffplay.exe', 'ffprobe.exe')) {
    $dstExe = Join-Path $FfmpegDir $name
    if (Test-Path $dstExe) { continue }
    $srcExe = Join-Path $SharedFfm $name
    if (-not (Test-Path $srcExe)) { throw "缺少 ffmpeg：$srcExe" }
    try { New-Item -ItemType HardLink -Path $dstExe -Target $srcExe | Out-Null }
    catch { Copy-Item $srcExe $dstExe -Force }
    Write-Host "ffmpeg：$name 已就位"
}

# --- 5. 生成数据表（文案 + 图集） -------------------------------------------
# 文案表：src/xu_strings.txt（UTF-8，一行一个 key = 文案）→ src/xu_strings.S
#         生成的表是 UTF-16LE 的 .short 序列，符号名 xu_s_<key>，Win32 直接当 LPCWSTR 用。
& $Python (Join-Path $BuildDir 'gen_strings.py')
if ($LASTEXITCODE -ne 0) { throw '生成文案表失败（gen_strings.py）' }
# 图集：shared/atlas_blob.h 里内嵌的 95 字符 × 4×8 蒙版 → src/xu_atlas_data.S
& $Python (Join-Path $BuildDir 'gen_atlas.py')
if ($LASTEXITCODE -ne 0) { throw '生成字符图集失败（gen_atlas.py）' }

# --- 6. 汇编 ----------------------------------------------------------------
# 源文件顺序无关，gcc 各自独立汇编成 .o 后再链接。
# -O2：开优化（gcc 对 .S 只做基础整理，但保持一致）
# -I src：让 .include "xu_cn.inc" / "xu_defs.h" 能被找到
# -masm=intel 由源码里的 .intel_syntax 指令自己保证，不依赖命令行
$Modules = @(
    'xu_main.S',        # WinMain + 模式分派
    'xu_util.S',        # 宽字符/路径/状态栏/控制台等工具
    'xu_engine.S',      # 图集 + 亮度 → 网格 → 字符画（渲染算法核心）
    'xu_gdiplus.S',     # GDI+ 读写图片（PNG/JPEG/BMP）
    'xu_media.S',       # ffmpeg 进程/管道/探测/进度
    'xu_export.S',      # 字符视频导出（含长视频校验与原子改名）
    'xu_cli.S',         # --selftest / --render / --export-text / --probe / --export-video
    'xu_data.S',        # 全局变量（.bss）
    'xu_strings.S',     # 生成的文案表
    'xu_atlas_data.S',  # 生成的字符图集
    'xu_ui.S'           # Win32 界面：菜单/画布/面板/状态栏/播放/导出窗口
)
foreach ($m in $Modules) {
    $srcFile = Join-Path $Src $m
    if (-not (Test-Path $srcFile)) { throw "缺少源文件：$srcFile" }
    $obj = Join-Path $BuildDir ([System.IO.Path]::GetFileNameWithoutExtension($m) + '.o')
    & $Gcc '-c' '-O2' "-I$Src" $srcFile '-o' $obj
    if ($LASTEXITCODE -ne 0) { throw "汇编失败：$m" }
}
Write-Host ("汇编完成：" + $Modules.Count + " 个模块")

# --- 7. 资源 + 链接 ---------------------------------------------------------
# windres：把 .ico 编成 COFF 目标文件，链接进 exe（资源 ID 1 = 主图标）。
& $Windres (Join-Path $Src 'xu_app1.rc') -O coff -o (Join-Path $BuildDir 'app1.res.o')
if ($LASTEXITCODE -ne 0) { throw 'windres 编译 xu_app1.rc 失败' }
& $Windres (Join-Path $Src 'xu_app2.rc') -O coff -o (Join-Path $BuildDir 'app2.res.o')
if ($LASTEXITCODE -ne 0) { throw 'windres 编译 xu_app2.rc 失败' }
Write-Host '图标资源编译完成'

# 链接参数说明：
#   -static    静态链接 MinGW 运行时，目标机零 DLL 依赖（SysWOW/系统 DLL 除外）
#   -mwindows  GUI 子系统，双击不弹黑框
# 链接库说明：
#   gdiplus    PNG/JPEG 编解码（GDI+ flat C 接口）
#   comctl32   状态栏 / 轨道条 / 进度条
#   shell32    拖放（DragAcceptFiles/DragQueryFile）
#   ole32/uuid GDI+ 初始化所需 COM
#   comdlg32   打开/保存文件对话框
#   gdi32/user32/kernel32  基础 Win32
$Libs = @('-lgdiplus', '-lcomctl32', '-lshell32', '-lole32', '-luuid',
          '-lcomdlg32', '-lgdi32', '-luser32', '-lkernel32')
$ObjList = @()
foreach ($m in $Modules) {
    $ObjList += (Join-Path $BuildDir ([System.IO.Path]::GetFileNameWithoutExtension($m) + '.o'))
}
$Targets = @(
    @{ Name = 'xu_ascii_asm.exe';      Res = 'app1.res.o' },
    @{ Name = 'xu_ascii_asm_App2.exe'; Res = 'app2.res.o' }
)
foreach ($t in $Targets) {
    $out = Join-Path $Dist $t.Name
    & $Gcc '-static' '-mwindows' '-o' $out @ObjList (Join-Path $BuildDir $t.Res) @Libs
    if ($LASTEXITCODE -ne 0) { throw "链接 $($t.Name) 失败" }
    $size = [math]::Round((Get-Item $out).Length / 1KB, 1)
    Write-Host ("链接完成：dist\{0}（{1} KB）" -f $t.Name, $size)
}

# --- 8. 自检 ----------------------------------------------------------------
# 用发布出来的 exe 跑 --selftest：六项（图集/渲染/TXT/PNG/探测/导出），
# 其中"导出"一项会连导两次并检查第二个文件是否自动改名成 _1（防覆盖）。
# 程序检测到 stdout 是管道时输出 UTF-8，所以这里按 UTF-8 读回来。
$selftestLog = Join-Path $BuildDir 'selftest.log'
$p = Start-Process -FilePath (Join-Path $Dist 'xu_ascii_asm.exe') -ArgumentList '--selftest' `
                   -NoNewWindow -Wait -PassThru -RedirectStandardOutput $selftestLog
Get-Content $selftestLog -Encoding UTF8 | ForEach-Object { Write-Host "  $_" }
if ($p.ExitCode -ne 0) { throw "自检失败，退出码 $($p.ExitCode)" }
Write-Host '自检通过（退出码 0）' -ForegroundColor Green

# --- 9. 单文件打包 ----------------------------------------------------------
if ($NoPack) {
    Write-Host '已指定 -NoPack，跳过单文件打包' -ForegroundColor Yellow
    return
}
New-Item -ItemType Directory -Force -Path $DistApp | Out-Null

# 两个暂存目录：入口 exe 改名成固定名字（保证包内路径稳定），
# ffmpeg 用硬链接避免多占磁盘；打完就把暂存目录删掉。
$packs = @(
    @{ Stage = 'stage_app1'; Exe = 'xu_ascii_asm.exe';      Ico = 'App.ico';  Out = 'xu_ascii_asm_App.exe'  },
    @{ Stage = 'stage_app2'; Exe = 'xu_ascii_asm_App2.exe'; Ico = 'App2.ico'; Out = 'xu_ascii_asm_App2.exe' }
)
foreach ($pk in $packs) {
    $stage = Join-Path $DistApp $pk.Stage
    if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    Copy-Item (Join-Path $Dist $pk.Exe) (Join-Path $stage 'xu_ascii_asm.exe') -Force
    Copy-Item (Join-Path $AssetsDir 'App.ico')  (Join-Path $stage 'App.ico')  -Force
    Copy-Item (Join-Path $AssetsDir 'App2.ico') (Join-Path $stage 'App2.ico') -Force
    $stageFf = Join-Path $stage 'ffmpeg'
    New-Item -ItemType Directory -Force -Path $stageFf | Out-Null
    foreach ($name in @('ffmpeg.exe', 'ffplay.exe', 'ffprobe.exe')) {
        $srcExe = Join-Path $FfmpegDir $name
        $dstExe = Join-Path $stageFf $name
        try { New-Item -ItemType HardLink -Path $dstExe -Target $srcExe | Out-Null }
        catch { Copy-Item $srcExe $dstExe -Force }
    }
    Write-Host "打包 $($pk.Out) …（含 ffmpeg，约 670 MB，需要几分钟）"
    & $Python $PackPy --folder $stage --entry 'xu_ascii_asm.exe' `
                      --output (Join-Path $DistApp $pk.Out) `
                      --icon (Join-Path $AssetsDir $pk.Ico)
    if ($LASTEXITCODE -ne 0) { throw "打包 $($pk.Out) 失败" }
    Remove-Item $stage -Recurse -Force
}

# --- 10. 汇总 ---------------------------------------------------------------
Write-Host ''
Write-Host '== 构建产物 ==' -ForegroundColor Cyan
Get-ChildItem $Dist -Filter *.exe | ForEach-Object {
    Write-Host ("  dist\{0}  {1:N1} MB" -f $_.Name, ($_.Length / 1MB))
}
Get-ChildItem $DistApp -Filter *.exe | ForEach-Object {
    Write-Host ("  dist_app\{0}  {1:N1} MB（单文件，含 ffmpeg）" -f $_.Name, ($_.Length / 1MB))
}
Write-Host '== 构建完成 ==' -ForegroundColor Green
