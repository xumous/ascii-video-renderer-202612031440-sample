# 徐某 ASCII 字符视频播放/导出器 · Node.js 网页版 —— 启动脚本（PowerShell）
# 用法：powershell -ExecutionPolicy Bypass -File start.ps1
# 作用：定位 node → 切到版本目录 → 启动 HTTP 服务（监听 0.0.0.0:17321）

# 任何错误立即终止，避免“服务没起来但脚本显示成功”
$ErrorActionPreference = 'Stop'

# 脚本所在目录（= node-web-js/）
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

# 切到版本根目录：server.js 用 __dirname 定位 uploads/output，所以其实与 cwd 无关，
# 但统一 cwd 能让日志里的相对路径更直观
Set-Location $root

# 先尝试 PATH 里的 node
$node = (Get-Command node -ErrorAction SilentlyContinue).Source

# PATH 里没有就找常见安装位置（Windows 默认安装器 / nvm / 程序目录）
if (-not $node) {
  # 候选路径列表
  $candidates = @(
    "$env:ProgramFiles\nodejs\node.exe",
    "${env:ProgramFiles(x86)}\nodejs\node.exe",
    "$env:LOCALAPPDATA\Programs\nodejs\node.exe",
    "$env:APPDATA\npm\node.exe",
    "C:\Program Files\nodejs\node.exe",
    "C:\nodejs\node.exe"
  )
  # 逐个检查
  foreach ($c in $candidates) {
    # 存在即采用
    if (Test-Path $c) { $node = $c; break }
  }
}

# 仍然找不到就明确报错，告诉用户怎么装
if (-not $node) {
  Write-Host '未找到 Node.js。请安装 Node.js 18 或更高版本，并确保 node 在 PATH 中。'
  Write-Host '下载地址：https://nodejs.org/'
  exit 1
}

# 打印启动信息
Write-Host '============================================================'
Write-Host '  徐某 ASCII 字符视频播放/导出器 · Node.js 网页版'
Write-Host "  Node：$node"
Write-Host '  访问：http://127.0.0.1:17321/   （局域网用本机 IP + 17321）'
Write-Host '  停止：按 Ctrl+C'
Write-Host '============================================================'

# 启动服务（前台运行，Ctrl+C 会触发 server.js 的优雅退出逻辑）
& $node (Join-Path $root 'src\server.js')

# 把 node 的退出码透传给调用方（批处理/CI 能据此判断成败）
exit $LASTEXITCODE
