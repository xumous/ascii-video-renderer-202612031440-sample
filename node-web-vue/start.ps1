# 徐某 ASCII 字符视频播放器 —— 网页版（Node.js + Vue3）启动脚本
#
# 作用：启动本地 HTTP 服务（0.0.0.0:17322），可选地自动打开浏览器。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\start.ps1
#   powershell -ExecutionPolicy Bypass -File .\start.ps1 -Open          # 启动后自动开浏览器
#   powershell -ExecutionPolicy Bypass -File .\start.ps1 -Port 17322    # 显式指定端口（默认就是 17322）
#   powershell -ExecutionPolicy Bypass -File .\start.ps1 -Ffmpeg "C:\ffmpeg\bin"   # 指定 ffmpeg 目录
#
# 说明：Ctrl+C 结束服务；脚本会先做一次语法自检，避免带着错误启动。

[CmdletBinding()]
param(
    # 监听端口（SPEC 固定 17322，除非有特殊需要不要改）
    [int]$Port = 17322,
    # 是否启动后自动用默认浏览器打开页面
    [switch]$Open,
    # ffmpeg 所在目录或 ffmpeg.exe 的完整路径（可选，等价于设置环境变量 XU_FFMPEG）
    [string]$Ffmpeg = ''
)

# 出错立即停止
$ErrorActionPreference = 'Stop'

# 项目根目录
$root = $PSScriptRoot
# 服务入口文件
$entry = Join-Path $root 'src\server\server.js'

Write-Host '============================================================' -ForegroundColor Cyan
Write-Host '  徐某 ASCII 字符视频播放器 · 网页版（Node + Vue3）' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan

# ---------- 1. 基本检查 ----------
if (-not (Test-Path $entry)) {
    throw "找不到服务入口：$entry"
}
try {
    # 确认 node 可用
    $nodeVersion = node --version
}
catch {
    throw '未找到 node，请先安装 Node.js 18 及以上版本并加入 PATH'
}
Write-Host "Node 版本：$nodeVersion"

# ---------- 2. 语法自检 ----------
node --check $entry
if ($LASTEXITCODE -ne 0) {
    throw 'server.js 语法检查失败，请先修复错误'
}
Write-Host '语法自检通过'

# ---------- 3. 环境变量：端口与 ffmpeg ----------
# 把端口通过环境变量传给服务（config.js 读 XU_PORT）
$env:XU_PORT = "$Port"
if ($Ffmpeg -ne '') {
    # 把 ffmpeg 路径通过环境变量传给服务（config/ffmpeg.js 读 XU_FFMPEG）
    $env:XU_FFMPEG = $Ffmpeg
    Write-Host "ffmpeg：$Ffmpeg"
}

# 构建产物不存在时给出提醒（服务会自动回退到 src/web 源码目录）
$publicIndex = Join-Path $root 'src\public\index.html'
if (-not (Test-Path $publicIndex)) {
    Write-Host '提示：src/public 还没构建，服务将直接使用 src/web 源码目录。' -ForegroundColor Yellow
    Write-Host '      需要构建产物时先执行：build.ps1' -ForegroundColor Yellow
}

# ---------- 4. 启动 ----------
Write-Host "监听地址：http://0.0.0.0:$Port/  本机访问：http://127.0.0.1:$Port/"
Write-Host '按 Ctrl+C 结束服务'
Write-Host '------------------------------------------------------------'

# 可选的浏览器自动打开（等服务起来后再开，避免打开空白页）
if ($Open) {
    Start-Job -ScriptBlock {
        param($url)
        # 等 1.5 秒让 node 先完成监听
        Start-Sleep -Milliseconds 1500
        # 用系统默认浏览器打开
        Start-Process $url
    } -ArgumentList "http://127.0.0.1:$Port/" | Out-Null
}

# 前台运行服务（Ctrl+C 会触发服务里的优雅退出逻辑）
node $entry
