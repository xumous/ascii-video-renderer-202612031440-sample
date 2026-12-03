# ============================================================================
# 徐某 ASCII 视频渲染器（VB.NET WinForms 版）一键构建脚本
#   1) 确保 ffmpeg/ffprobe/ffplay 硬链接就位（同一份磁盘数据多个文件名，不额外占空间）；
#   2) dotnet publish 生成自包含单文件 exe（net8.0-windows / win-x64 / PublishSingleFile）；
#   3) 把“单文件 exe + 随包 ffmpeg”整体用 shared/pack_sfx.py 打成真正的单个 exe；
#   4) 分别产出 App.ico 与 App2.ico 两个图标版本到 dist_app\；
#   5) 可选跑一次 --selftest 验收（-Verify，退出码必须是 0）。
# 用法：
#   powershell -ExecutionPolicy Bypass -File build.ps1             # 完整构建（两个图标版本）
#   powershell -ExecutionPolicy Bypass -File build.ps1 -Verify     # 构建后自检
#   powershell -ExecutionPolicy Bypass -File build.ps1 -KeepPublish # 保留中间发布目录
# ============================================================================
param(
    # 构建完成后自动跑 --selftest 验收（退出码必须是 0）。
    [switch]$Verify,
    # 保留 dist\publish_* 中间目录，便于排查打包问题。
    [switch]$KeepPublish
)

# 任何一条外部命令失败都立刻中止，避免带着半成品继续打包。
$ErrorActionPreference = 'Stop'

# 脚本所在目录 = 工程根目录（vb-desktop），所有相对路径都基于它。
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root
Write-Host "== 工程目录：$root" -ForegroundColor Cyan

# —— 1. 检查 dotnet SDK ——
# 为什么先检查：SDK 不在 PATH 时 dotnet publish 会以很难懂的错误中断。
$dotnetVersion = (dotnet --version) 2>$null
if ($LASTEXITCODE -ne 0 -or -not $dotnetVersion) {
    throw "未找到 dotnet SDK，请先安装 .NET 8 SDK（dotnet --info 应能输出版本号）。"
}
Write-Host "== dotnet SDK：$dotnetVersion" -ForegroundColor Cyan

# —— 2. ffmpeg 硬链接（目标机器零依赖的关键）——
# 硬链接：同一份磁盘数据两个文件名，删掉任意一边都不影响另一边，也不额外占空间。
New-Item -ItemType Directory -Force -Path "ffmpeg" | Out-Null
$ffmpegSource = "..\shared\ffmpeg\bin"
foreach ($tool in @('ffmpeg', 'ffprobe', 'ffplay')) {
    $src = Join-Path $ffmpegSource "$tool.exe"
    $dst = Join-Path "ffmpeg" "$tool.exe"
    if (-not (Test-Path $src)) { throw "缺少共享 ffmpeg：$src" }
    if (-not (Test-Path $dst)) {
        New-Item -ItemType HardLink -Path $dst -Target (Resolve-Path $src) | Out-Null
        Write-Host "   已建立硬链接：ffmpeg\$tool.exe" -ForegroundColor DarkGray
    }
}

# —— 3. 两个图标版本：发布 → 打包 ——
# 每个版本单独发布，确保 exe 图标（ApplicationIcon）与启动器图标一致。
$variants = @(
    @{ Name = 'XuMouAsciiVb_App';  Icon = 'App.ico'  },
    @{ Name = 'XuMouAsciiVb_App2'; Icon = 'App2.ico' }
)
New-Item -ItemType Directory -Force -Path "dist_app" | Out-Null
foreach ($v in $variants) {
    $publishDir = "dist\publish_$($v.Name)"
    Write-Host "== 发布 $($v.Name)（图标 $($v.Icon)）…" -ForegroundColor Cyan
    # 清掉旧产物，避免残留旧版本文件被打进包里。
    if (Test-Path $publishDir) { Remove-Item $publishDir -Recurse -Force }
    # 自包含单文件发布：目标机器不需要安装 .NET 运行时。
    dotnet publish src\XuMouAscii.vbproj `
        -c Release `
        -r win-x64 `
        --self-contained true `
        -p:PublishSingleFile=true `
        -p:IncludeNativeLibrariesForSelfExtract=true `
        -p:ApplicationIcon="..\assets\$($v.Icon)" `
        -o $publishDir
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish 失败（$($v.Name)）" }

    # 把随包 ffmpeg 放进发布目录的 ffmpeg\ 子目录（程序启动时优先从这里找）。
    New-Item -ItemType Directory -Force -Path (Join-Path $publishDir "ffmpeg") | Out-Null
    foreach ($tool in @('ffmpeg', 'ffprobe', 'ffplay')) {
        Copy-Item "ffmpeg\$tool.exe" (Join-Path $publishDir "ffmpeg\$tool.exe") -Force
    }

    # 用单文件打包器把“exe + ffmpeg”封成一个可执行文件（运行时自解压到 <名字>_runtime）。
    # 注意：这里的图标路径是相对脚本工作目录（vb-desktop），与 publish 参数里的相对路径基准不同。
    $outExe = "dist_app\$($v.Name).exe"
    Write-Host "== 打包单文件：$outExe" -ForegroundColor Cyan
    python "..\shared\pack_sfx.py" --folder $publishDir --entry "XuMouAscii.exe" `
        --output $outExe --icon "assets\$($v.Icon)"
    if ($LASTEXITCODE -ne 0) { throw "单文件打包失败（$($v.Name)）" }
    $sizeMb = [math]::Round((Get-Item $outExe).Length / 1MB, 1)
    Write-Host "   产物：$outExe（$sizeMb MB）" -ForegroundColor Green
}

# —— 4. 清理中间目录（默认清理，-KeepPublish 保留）——
if (-not $KeepPublish) {
    Remove-Item "dist\publish_*" -Recurse -Force -ErrorAction SilentlyContinue
}

# —— 5. 可选验收：跑正式产物的 --selftest ——
if ($Verify) {
    Write-Host "== 运行自检 dist_app\XuMouAsciiVb_App.exe --selftest …" -ForegroundColor Cyan
    # 首次运行需要解压 600MB+ 运行时，给足等待时间；用 Start-Process 拿壳的退出码。
    $proc = Start-Process -FilePath "dist_app\XuMouAsciiVb_App.exe" -ArgumentList "--selftest" `
        -Wait -PassThru -NoNewWindow
    if ($proc.ExitCode -ne 0) { throw "自检失败，退出码 $($proc.ExitCode)" }
    # 自解压壳不等待子进程（退出码恒为 0），所以再轮询 console.log 拿真实结论。
    $log = "dist_app\XuMouAsciiVb_App_runtime\console.log"
    for ($i = 0; $i -lt 90; $i++) {
        Start-Sleep -Seconds 2
        if ((Test-Path $log) -and (Select-String -Path $log -Pattern '自检通过|自检失败' -Quiet)) { break }
    }
    if (-not (Select-String -Path $log -Pattern '自检通过' -Quiet)) {
        throw "自检未通过，详见 $log"
    }
    Write-Host "== 自检通过（console.log 显示 0 项失败）" -ForegroundColor Green
}

Write-Host "== 构建完成。产物目录：$root\dist_app" -ForegroundColor Green
Get-ChildItem "dist_app" | Select-Object Name, @{N = '大小MB'; E = { [math]::Round($_.Length / 1MB, 1) } } | Format-Table
