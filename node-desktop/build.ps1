# 徐某 ASCII 视频渲染器 · Electron 桌面版一键构建脚本
# 用法（在 node-desktop 目录或任意位置）： powershell -ExecutionPolicy Bypass -File build.ps1
# 参数： -SkipInstall  跳过 npm install； -SkipTest  跳过自检； -Fast  用 store 压缩（打包更快、体积更大）
param(
    [switch]$SkipInstall,   # 已经装好 node_modules 时可跳过
    [switch]$SkipTest,      # 跳过 electron --selftest
    [switch]$Fast           # 使用 store 压缩（不压缩 ffmpeg，构建更快）
)

# 任何命令失败都立即停止，避免打出一个缺文件的包
$ErrorActionPreference = 'Stop'

# 切换到脚本所在目录（即 node-desktop/）
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $Root

Write-Host "=== 徐某 ASCII 视频渲染器 · Electron 构建 ===" -ForegroundColor Cyan

# 1) 检查 Node.js 与 npm
$nodeVersion = (node --version) 2>$null
if (-not $nodeVersion) { throw "未找到 Node.js，请先安装 Node 18+（本机验证版本 24）" }
Write-Host "Node: $nodeVersion"

# 2) 安装依赖（electron / electron-builder 属于 devDependencies，不会进最终包）
if (-not $SkipInstall) {
    Write-Host "→ npm install（Electron 下载慢时可用镜像）" -ForegroundColor Yellow
    # 国内网络建议走 npmmirror 下载 Electron 二进制
    if (-not $env:ELECTRON_MIRROR) { $env:ELECTRON_MIRROR = "https://npmmirror.com/mirrors/electron/" }
    npm install --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) { throw "npm install 失败" }
} else {
    Write-Host "→ 跳过 npm install"
}

# 3) ffmpeg / ffprobe / ffplay 硬链接到 node-desktop/ffmpeg/
#    用硬链接而不是复制：三个 exe 合计约 640MB，复制会白占一倍磁盘。
$ffSrc = (Resolve-Path "..\shared\ffmpeg\bin").Path
$ffDst = Join-Path $Root "ffmpeg"
if (-not (Test-Path $ffDst)) { New-Item -ItemType Directory -Path $ffDst | Out-Null }
foreach ($name in @("ffmpeg.exe", "ffprobe.exe", "ffplay.exe")) {
    $src = Join-Path $ffSrc $name
    $dst = Join-Path $ffDst $name
    if (-not (Test-Path $src)) { throw "缺少 $src（请确认 shared/ffmpeg/bin 存在）" }
    if (Test-Path $dst) {
        # 已有同名文件：如果是硬链接且指向同一个源，直接复用
        $item = Get-Item $dst
        if ($item.LinkType -eq 'HardLink') { Write-Host "→ 已存在硬链接 $name"; continue }
        Remove-Item $dst -Force
    }
    New-Item -ItemType HardLink -Path $dst -Target $src | Out-Null
    Write-Host "→ 硬链接 $name"
}

# 4) 图标：App.ico / App2.ico 复制到 assets（打包与窗口图标都要用）
Copy-Item ..\App.ico  assets\App.ico  -Force
Copy-Item ..\App2.ico assets\App2.ico -Force
Write-Host "→ 图标已就绪 assets\App.ico / assets\App2.ico"

# 5) 自检：命令行全链路（图集/渲染/TXT/4 秒视频+1 秒音频导出/同名 _1）
if (-not $SkipTest) {
    Write-Host "→ 运行命令行自检（npx electron . --selftest）" -ForegroundColor Yellow
    npx electron . --selftest
    if ($LASTEXITCODE -ne 0) { throw "自检失败，构建终止（详见 output\cli.log）" }
} else {
    Write-Host "→ 跳过自检"
}

# 6) 清理旧产物
if (Test-Path dist_app) { Remove-Item dist_app -Recurse -Force }
New-Item -ItemType Directory -Path dist_app | Out-Null

# 7) 使用 electron-builder 打 portable 单文件（App / App2 两个图标各打一次）
if (-not $env:ELECTRON_MIRROR) { $env:ELECTRON_MIRROR = "https://npmmirror.com/mirrors/electron/" }
$configs = @("electron-builder-app.json", "electron-builder-app2.json")
foreach ($cfg in $configs) {
    Write-Host "→ electron-builder portable ($cfg)" -ForegroundColor Yellow
    if ($Fast) {
        # -Fast：生成一个临时配置，把 compression 改成 store。
        # 为什么不直接用命令行开关：electron-builder 的 `-c.xxx=yyy` 短参数会被当成
        # `--config <文件>` 解析，导致 “ENOENT …\.win.compression=store”。
        $tmpCfg = Join-Path $Root ("tmp-" + $cfg)
        $json = Get-Content (Join-Path $Root $cfg) -Raw | ConvertFrom-Json
        $json | Add-Member -NotePropertyName compression -NotePropertyValue "store" -Force
        $json | ConvertTo-Json -Depth 12 | Set-Content -Path $tmpCfg -Encoding UTF8
        npx electron-builder --win portable --config $tmpCfg
        Remove-Item $tmpCfg -Force -ErrorAction SilentlyContinue
    } else {
        npx electron-builder --win portable --config $cfg
    }
    # 单次失败不直接终止：先看另一个是否成功，最后统一判断
    if ($LASTEXITCODE -ne 0) { Write-Warning "electron-builder 使用 $cfg 打包失败（退出码 $LASTEXITCODE）" }
}

# 8) 检查 portable 产物；如果 electron-builder 因体积/环境失败，退回 SFX 自解压单文件
$portables = Get-ChildItem dist_app -Filter *.exe -ErrorAction SilentlyContinue
if (-not $portables) {
    Write-Host "→ portable 未生成，改用 shared/pack_sfx.py 打包整个 app 目录" -ForegroundColor Yellow
    # 先确保有“未压缩目录”，electron-builder 失败时可能没生成 win-unpacked
    npx electron-builder --win dir --config electron-builder-app.json
    if (-not (Test-Path "dist_app\win-unpacked")) { throw "生成 win-unpacked 目录失败，无法继续 SFX 打包" }
    # 入口 exe 名与 productName 一致（electron-builder 用 productName 作为 exe 名）
    $entry = "徐某ASCII视频渲染器.exe"
    python ..\shared\pack_sfx.py --folder "dist_app\win-unpacked" --entry $entry `
        --output "dist_app\XuMouAsciiVideo-6.3.0-App-sfx.exe" --icon "assets\App.ico"
    if ($LASTEXITCODE -ne 0) { throw "SFX 打包失败" }
    # 第二个图标再打一次，得到 App2 版本
    python ..\shared\pack_sfx.py --folder "dist_app\win-unpacked" --entry $entry `
        --output "dist_app\XuMouAsciiVideo-6.3.0-App2-sfx.exe" --icon "assets\App2.ico"
    if ($LASTEXITCODE -ne 0) { throw "SFX 打包失败" }
}

# 9) 打印产物清单与体积
Write-Host ""
Write-Host "=== 构建产物（dist_app/）===" -ForegroundColor Cyan
Get-ChildItem dist_app -Filter *.exe | ForEach-Object {
    "{0,-48} {1,8:N1} MB" -f $_.Name, ($_.Length / 1MB)
}
Write-Host "完成。" -ForegroundColor Green
