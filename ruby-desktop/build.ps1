# 徐某 ASCII 视频渲染器（Ruby + Tk 版）一键构建脚本
#   用法： powershell -ExecutionPolicy Bypass -File build.ps1              # 全量构建（含单文件 exe）
#          powershell -ExecutionPolicy Bypass -File build.ps1 -SkipPack    # 只编译启动器、不打包
#          powershell -ExecutionPolicy Bypass -File build.ps1 -KeepStaging # 打包完保留中间目录
#   说明： 所有产物都写在本目录内（build/ 与 dist_app/），不会动系统目录。
#          运行时不写注册表、不需要管理员权限，删掉目录即卸载。

param(
    [switch]$SkipPack,      # 跳过单文件打包（只做启动器编译/资源准备）
    [switch]$KeepStaging    # 保留 build/pack 中间目录，便于排查
)

$ErrorActionPreference = 'Stop'   # 任何一步失败立刻停止，避免打出半成品

# 项目根目录（本脚本所在目录）
$root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
# 常用子目录
$srcDir     = Join-Path $root 'src'          # Ruby 源码
$assetsDir  = Join-Path $root 'assets'       # 图标与图集
$ffDir      = Join-Path $root 'ffmpeg'       # 随包分发的三个 ffmpeg 可执行文件
$runtimeDir = Join-Path $root 'runtime'      # Ruby 运行时（含 tk gem 与 Tcl/Tk）
$buildDir   = Join-Path $root 'build'        # 编译中间产物
$packDir    = Join-Path $buildDir 'pack'     # 打包用的暂存目录
$distDir    = Join-Path $root 'dist_app'     # 最终单文件 exe

# 工具链位置（本机实测路径；缺失时脚本会给出明确提示）
$gcc      = 'C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe'
$python   = 'python'
$packSfx  = Join-Path (Split-Path $root -Parent) 'shared\pack_sfx.py'

Write-Host '=== 徐某 ASCII 视频渲染器（Ruby + Tk）构建开始 ===' -ForegroundColor Cyan

# ---------------------------------------------------------------------------
# 1. 环境检查
# ---------------------------------------------------------------------------
if (-not (Test-Path $gcc)) { throw "找不到 gcc：$gcc（用于编译 native/launcher.c）" }
if (-not (Test-Path $packSfx) -and -not $SkipPack) { throw "找不到打包脚本：$packSfx" }
$rubyExe = Join-Path $runtimeDir 'ruby\bin\ruby.exe'
if (-not (Test-Path $rubyExe)) {
    throw @"
缺少 Ruby 运行时：$rubyExe
请按 README 的“依赖获取”一节把 RubyInstaller 便携版解压到 runtime/ruby：
  1) 下载 https://github.com/oneclick/rubyinstaller2/releases/download/RubyInstaller-3.3.6-2/rubyinstaller-3.3.6-2-x64.7z
  2) 用 7-Zip 解压，把其中的 bin/ lib/ share/ 等内容放到 runtime/ruby/ 下（ruby.exe 位于 runtime/ruby/bin）
  3) 安装 tk gem（需要 Tcl/Tk 头文件，见 README）
"@
}

# ---------------------------------------------------------------------------
# 2. 资源准备：ffmpeg 三件套用硬链接（不占额外磁盘）、图标与图集复制到 assets
# ---------------------------------------------------------------------------
New-Item -ItemType Directory -Force -Path $ffDir, $assetsDir, $buildDir, $distDir | Out-Null

$sharedFf = Join-Path (Split-Path $root -Parent) 'shared\ffmpeg\bin'
foreach ($name in 'ffmpeg.exe', 'ffplay.exe', 'ffprobe.exe') {
    $target = Join-Path $ffDir $name
    $source = Join-Path $sharedFf $name
    if (-not (Test-Path $target)) {
        if (Test-Path $source) {
            # 同一磁盘用硬链接，几乎不占空间；跨磁盘时自动退化为复制
            try { New-Item -ItemType HardLink -Path $target -Target $source | Out-Null }
            catch { Copy-Item $source $target -Force }
            Write-Host "  链接 ffmpeg：$name"
        } else {
            Write-Warning "  缺少 ffmpeg 源文件：$source（运行时将回退到系统 PATH 里的 ffmpeg）"
        }
    }
}

# 仓库根目录（本项目上一级，图标与 shared 目录在那里）
$repoRoot = Split-Path $root -Parent
foreach ($name in 'App.ico', 'App2.ico') {
    $dst = Join-Path $assetsDir $name
    $src = Join-Path $repoRoot $name
    if (-not (Test-Path $dst) -and (Test-Path $src)) { Copy-Item $src $dst -Force; Write-Host "  复制图标：$name" }
}
$atlasDst = Join-Path $assetsDir 'atlas_base64.txt'
$atlasSrc = Join-Path (Join-Path $repoRoot 'shared') 'atlas_base64.txt'
if (-not (Test-Path $atlasDst) -and (Test-Path $atlasSrc)) { Copy-Item $atlasSrc $atlasDst -Force; Write-Host '  复制图集：atlas_base64.txt' }

# ---------------------------------------------------------------------------
# 3. 编译原生启动器（GUI 子系统，双击不弹黑框）
# ---------------------------------------------------------------------------
$launcher = Join-Path $buildDir 'launcher.exe'
Write-Host '  编译 native/launcher.c ...'
& $gcc -O2 -s -municode -mwindows (Join-Path $root 'native\launcher.c') -o $launcher
if ($LASTEXITCODE -ne 0) { throw '启动器编译失败' }
Write-Host "  启动器：$launcher ($([math]::Round((Get-Item $launcher).Length / 1KB, 1)) KB)" -ForegroundColor Green

# 开发/调试用：把启动器放到项目根目录，直接双击就能跑（等价于打包后的目录结构）
Copy-Item $launcher (Join-Path $root 'launcher.exe') -Force

if ($SkipPack) {
    Write-Host '=== 已跳过单文件打包（-SkipPack）===' -ForegroundColor Yellow
    exit 0
}

# ---------------------------------------------------------------------------
# 4. 组装打包目录：launcher.exe + src + assets + ffmpeg + runtime/ruby
# ---------------------------------------------------------------------------
Write-Host '  组装打包目录 ...'
if (Test-Path $packDir) { Remove-Item $packDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $packDir | Out-Null

# 4.1 启动器
Copy-Item $launcher (Join-Path $packDir 'launcher.exe') -Force

# 4.2 源码（只带 Ruby 源文件，避免把临时脚本打进去）
$packSrc = Join-Path $packDir 'src'
New-Item -ItemType Directory -Force -Path $packSrc | Out-Null
Get-ChildItem $srcDir -Filter '*.rb' | Copy-Item -Destination $packSrc -Force

# 4.3 资产（图标与图集）
Copy-Item $assetsDir (Join-Path $packDir 'assets') -Recurse -Force

# 4.4 ffmpeg：硬链接进打包目录，不额外占磁盘
$packFf = Join-Path $packDir 'ffmpeg'
New-Item -ItemType Directory -Force -Path $packFf | Out-Null
foreach ($name in 'ffmpeg.exe', 'ffplay.exe', 'ffprobe.exe') {
    $source = Join-Path $ffDir $name
    if (Test-Path $source) {
        $target = Join-Path $packFf $name
        try { New-Item -ItemType HardLink -Path $target -Target $source | Out-Null }
        catch { Copy-Item $source $target -Force }
    }
}

# 4.5 Ruby 运行时（含 tk gem 与 Tcl/Tk 脚本库）
Write-Host '  复制 Ruby 运行时（约 62MB，请稍候）...'
$packRuntime = Join-Path $packDir 'runtime'
Copy-Item $runtimeDir (Join-Path $packDir 'runtime') -Recurse -Force

# ---------------------------------------------------------------------------
# 5. 生成两个单文件 exe（分别用 App.ico / App2.ico）
# ---------------------------------------------------------------------------
$targets = @(
    @{ Icon = Join-Path $assetsDir 'App.ico';  Out = Join-Path $distDir 'XyxAsciiRuby_App.exe' },
    @{ Icon = Join-Path $assetsDir 'App2.ico'; Out = Join-Path $distDir 'XyxAsciiRuby_App2.exe' }
)
foreach ($t in $targets) {
    Write-Host "  打包 $($t.Out) ..."
    & $python $packSfx --folder $packDir --entry 'launcher.exe' --output $t.Out --icon $t.Icon
    if ($LASTEXITCODE -ne 0) { throw "打包失败：$($t.Out)" }
    $size = [math]::Round((Get-Item $t.Out).Length / 1MB, 1)
    Write-Host "  产物：$($t.Out)  ($size MB)" -ForegroundColor Green
}

# ---------------------------------------------------------------------------
# 6. 清理中间目录（默认删除，-KeepStaging 可保留）
# ---------------------------------------------------------------------------
if (-not $KeepStaging) {
    Remove-Item $packDir -Recurse -Force
    Write-Host '  已清理 build/pack'
}

Write-Host '=== 构建完成 ===' -ForegroundColor Cyan
Write-Host "单文件 exe 目录：$distDir"
Write-Host '首次运行会把内容解压到 <exe名>_runtime 目录（同一目录下），之后启动会复用。'
