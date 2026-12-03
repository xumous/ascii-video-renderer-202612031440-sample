# 徐某 ASCII 字符视频播放器 —— 网页版（Node.js + Vue3）一键构建脚本
#
# 作用：
#   1) 检查 Node.js 是否可用、版本是否够（需要 18+，用到 AbortController / 全局 fetch）；
#   2) 对所有服务端脚本做语法检查（node --check）；
#   3) 把 src/web 的前端源码 + vendor/vue.global.prod.js 复制成 src/public 构建产物；
#   4) 可选地把 shared/ffmpeg/bin 下的 ffmpeg/ffprobe 复制到本项目 ffmpeg/ 目录（随包分发）；
#   5) 创建 output / uploads / media 运行目录，并打印启动方式。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1
#   powershell -ExecutionPolicy Bypass -File .\build.ps1 -CopyFfmpeg
#
# 说明：-CopyFfmpeg 会复制约 660MB 的二进制，默认不复制（本机 PATH 里已有 ffmpeg 时不需要）。

[CmdletBinding()]
param(
    # 是否把 shared/ffmpeg/bin 下的 ffmpeg 系列复制到本项目 ffmpeg 目录（随包分发时用）
    [switch]$CopyFfmpeg
)

# 出错立即停止，避免"脚本继续跑但产物是坏的"
$ErrorActionPreference = 'Stop'

# 项目根目录（本脚本所在目录）
$root = $PSScriptRoot
# 前端源码目录
$webDir = Join-Path $root 'src\web'
# 构建产物目录
$publicDir = Join-Path $root 'src\public'
# 服务端源码目录
$serverDir = Join-Path $root 'src\server'
# 仓库根目录（用于找 shared/ffmpeg）
$repoRoot = Split-Path $root -Parent

Write-Host '============================================================' -ForegroundColor Cyan
Write-Host '  徐某 ASCII 字符视频播放器 · 网页版（Node + Vue3）构建' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan

# ---------- 1. 检查 Node.js ----------
Write-Host '[1/5] 检查 Node.js …'
try {
    # 输出版本号，同时验证 node 已安装
    $nodeVersion = node --version
}
catch {
    throw '未找到 node，请先安装 Node.js 18 及以上版本并加入 PATH'
}
Write-Host "      Node 版本：$nodeVersion"
# 主版本号必须 >= 18：需要 fetch / AbortController / stream.Readable 异步迭代
$major = [int]($nodeVersion.TrimStart('v').Split('.')[0])
if ($major -lt 18) {
    throw "Node 版本过低（$nodeVersion），请升级到 18 及以上"
}

# ---------- 2. 服务端语法检查 ----------
Write-Host '[2/5] 校验服务端脚本语法（node --check）…'
# 逐个检查 server 目录下的 js 文件
$serverFiles = Get-ChildItem -Path $serverDir -Filter '*.js' -File
foreach ($file in $serverFiles) {
    # node --check 只做语法解析，不执行代码
    node --check $file.FullName
    if ($LASTEXITCODE -ne 0) {
        throw "语法检查失败：$($file.Name)"
    }
    Write-Host "      OK  $($file.Name)"
}

# ---------- 3. 重建 public 构建产物 ----------
Write-Host '[3/5] 生成静态产物 src/public …'
# 先删掉旧产物，避免残留已删除的文件
if (Test-Path $publicDir) {
    Remove-Item -Path $publicDir -Recurse -Force
}
# 新建空目录
New-Item -ItemType Directory -Path $publicDir | Out-Null
# 递归复制前端源码（index.html / app.js / ascii-client.js / atlas-data.js / style.css / vendor）
Copy-Item -Path (Join-Path $webDir '*') -Destination $publicDir -Recurse -Force
# 统计产物文件，便于确认没有漏拷
$built = Get-ChildItem -Path $publicDir -Recurse -File
Write-Host "      产物文件数：$($built.Count)"
foreach ($item in $built) {
    # 展示相对路径与大小
    $rel = $item.FullName.Substring($publicDir.Length + 1)
    Write-Host ("      {0,-34} {1,10:N0} B" -f $rel, $item.Length)
}
# 关键文件必须存在：Vue3 运行时（断网可用）与图集数据
$mustHave = @('index.html', 'app.js', 'ascii-client.js', 'atlas-data.js', 'style.css', 'vendor\vue.global.prod.js')
foreach ($name in $mustHave) {
    $path = Join-Path $publicDir $name
    if (-not (Test-Path $path)) {
        throw "构建产物缺少关键文件：$name"
    }
}

# ---------- 4. 复制 ffmpeg（可选） ----------
Write-Host '[4/5] 检查随包 ffmpeg …'
# 项目内 ffmpeg 目录
$ffmpegDir = Join-Path $root 'ffmpeg'
# shared 里的 ffmpeg 源目录
$sharedFfmpeg = Join-Path $repoRoot 'shared\ffmpeg\bin'
if ($CopyFfmpeg) {
    if (-not (Test-Path $sharedFfmpeg)) {
        throw "找不到 $sharedFfmpeg，请确认仓库里存在 shared/ffmpeg/bin"
    }
    # 创建目标目录
    New-Item -ItemType Directory -Path $ffmpegDir -Force | Out-Null
    # 复制三个可执行文件（存在才复制，ffplay 缺失不影响导出）
    foreach ($exe in @('ffmpeg.exe', 'ffprobe.exe', 'ffplay.exe')) {
        $src = Join-Path $sharedFfmpeg $exe
        if (Test-Path $src) {
            Copy-Item -Path $src -Destination $ffmpegDir -Force
            Write-Host "      已复制 $exe"
        }
    }
}
else {
    # 没指定 -CopyFfmpeg 时只做存在性提示
    if (Test-Path (Join-Path $ffmpegDir 'ffmpeg.exe')) {
        Write-Host '      项目内已有 ffmpeg，跳过复制'
    }
    elseif (Test-Path $sharedFfmpeg) {
        Write-Host "      未复制随包 ffmpeg（需要时加 -CopyFfmpeg，源：$sharedFfmpeg）"
    }
    else {
        Write-Host '      未找到随包 ffmpeg 源目录，将使用系统 PATH 或 XU_FFMPEG 指定的 ffmpeg'
    }
}

# ---------- 5. 运行目录 + 自检提示 ----------
Write-Host '[5/5] 准备运行目录 …'
# 输出/上传/媒体三个目录（服务启动时也会自动创建，这里提前建好便于放素材）
foreach ($dir in @('output', 'uploads', 'media')) {
    $full = Join-Path $root $dir
    New-Item -ItemType Directory -Path $full -Force | Out-Null
    Write-Host "      $full"
}

Write-Host ''
Write-Host '构建完成。启动方式：' -ForegroundColor Green
Write-Host '  powershell -ExecutionPolicy Bypass -File .\start.ps1'
Write-Host '  或直接：node src\server\server.js'
Write-Host '访问地址：http://127.0.0.1:17322/ （服务监听 0.0.0.0:17322）'
Write-Host '============================================================' -ForegroundColor Cyan
