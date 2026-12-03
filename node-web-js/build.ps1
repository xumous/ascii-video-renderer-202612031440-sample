# 徐某 ASCII 字符视频播放/导出器 · Node.js 网页版 —— 构建 / 自检脚本（PowerShell）
# 用法：
#   powershell -ExecutionPolicy Bypass -File build.ps1              # 语法检查 + 目录准备 + 图集校验
#   powershell -ExecutionPolicy Bypass -File build.ps1 -CopyFfmpeg  # 额外把 ffmpeg 复制到本版本 ffmpeg/
# 说明：本版本是“源码即部署”，没有编译产物，因此 build 的职责是“保证源码可运行”。

# 参数定义：-CopyFfmpeg 开关用于把共享目录里的 ffmpeg/ffprobe/ffplay 复制到本版本，便于整目录分发
param(
  [switch]$CopyFfmpeg   # 是否复制 ffmpeg 二进制（约 660MB，默认不复制，运行时自动去 shared 目录找）
)

# 遇到任何错误立即终止，避免“部分成功”造成误判
$ErrorActionPreference = 'Stop'

# 脚本所在目录（= node-web-js/），后续所有相对路径都基于它
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

# 切换到版本根目录，保证命令与用户手动执行时一致
Set-Location $root

# 打印标题，方便在终端里定位输出
Write-Host '============================================================'
Write-Host '  徐某 ASCII 字符视频播放/导出器 · Node.js 网页版 · 构建自检'
Write-Host '============================================================'

# ---------- 1. 检查 Node.js ----------
# 查询 node 版本；找不到会抛错（说明本机没装 Node，需要先安装）
$nodeVersion = (& node --version) 2>$null
if (-not $nodeVersion) { throw '未找到 node，请先安装 Node.js 18+ 并加入 PATH' }
Write-Host "[1/5] Node.js 版本：$nodeVersion"

# 解析主版本号，本项目的 async 迭代器 / fs.rm 等特性在 18+ 才稳定
$major = [int](($nodeVersion -replace '^v','') -split '\.')[0]
if ($major -lt 18) { throw "Node.js 版本过低（$nodeVersion），请升级到 18 或更高" }

# ---------- 2. 语法检查所有 JS 源码 ----------
# 收集 src 下（含 public）所有 .js 文件
$jsFiles = Get-ChildItem -Path (Join-Path $root 'src') -Recurse -Filter '*.js' | Sort-Object FullName
Write-Host "[2/5] 语法检查 $($jsFiles.Count) 个 JS 文件（node --check）"
foreach ($f in $jsFiles) {
  # 逐个做语法检查；任何语法错误都会让 node 以非 0 退出
  & node --check $f.FullName
  if ($LASTEXITCODE -ne 0) { throw "语法检查失败：$($f.FullName)" }
  Write-Host "      OK  $($f.FullName.Substring($root.Length + 1))"
}

# ---------- 3. 校验内嵌图集长度 ----------
# 后端与前端必须内嵌同一份 3391 字节 blob，这里用正则把 base64 抽出来比对长度
$backendAtlas = Get-Content -Path (Join-Path $root 'src\atlas.js') -Raw -Encoding UTF8
$frontendAtlas = Get-Content -Path (Join-Path $root 'src\public\atlas.js') -Raw -Encoding UTF8
# 后端：const BLOB_BASE64 = '...'
$mBack = [regex]::Match($backendAtlas, "BLOB_BASE64 = '([A-Za-z0-9+/=]+)'")
# 前端：window.XU_ATLAS_BLOB = '...'
$mFront = [regex]::Match($frontendAtlas, "XU_ATLAS_BLOB = '([A-Za-z0-9+/=]+)'")
if (-not $mBack.Success -or -not $mFront.Success) { throw '未能在源码中找到内嵌图集 base64' }
# base64 解码后必须是 3391 字节（95*32 蒙版 + 95 字符 + 256 查找表）
$backBytes = [Convert]::FromBase64String($mBack.Groups[1].Value)
$frontBytes = [Convert]::FromBase64String($mFront.Groups[1].Value)
if ($backBytes.Length -ne 3391) { throw "后端图集长度异常：$($backBytes.Length)" }
if ($frontBytes.Length -ne 3391) { throw "前端图集长度异常：$($frontBytes.Length)" }
if ($mBack.Groups[1].Value -ne $mFront.Groups[1].Value) { throw '前后端图集数据不一致' }
Write-Host "[3/5] 内嵌图集校验通过：3391 字节，前后端一致"

# ---------- 4. 准备运行目录 ----------
# uploads：上传文件落盘位置；output：导出视频/TXT 输出位置
foreach ($dir in @('uploads', 'output')) {
  # 路径拼接
  $p = Join-Path $root $dir
  # 不存在就创建（-Force 让已存在时也不报错）
  if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
  Write-Host "      目录就绪：$p"
}
Write-Host '[4/5] 运行目录准备完成'

# ---------- 5. 探测 ffmpeg（可选复制） ----------
# 优先本版本 ffmpeg 目录，其次仓库 shared/ffmpeg/bin
$localFfmpeg = Join-Path $root 'ffmpeg\ffmpeg.exe'
$sharedFfmpeg = Join-Path (Split-Path -Parent $root) 'shared\ffmpeg\bin\ffmpeg.exe'

# 需要复制并且本版本还没有 ffmpeg 时执行复制
if ($CopyFfmpeg -and -not (Test-Path $localFfmpeg)) {
  # 共享目录必须存在
  if (-not (Test-Path $sharedFfmpeg)) { throw "未找到共享 ffmpeg：$sharedFfmpeg" }
  # 创建本版本 ffmpeg 目录
  New-Item -ItemType Directory -Path (Join-Path $root 'ffmpeg') -Force | Out-Null
  # 逐个复制三个可执行文件（ffmpeg 编解码、ffprobe 探测、ffplay 桌面版放音）
  foreach ($exe in @('ffmpeg.exe', 'ffprobe.exe', 'ffplay.exe')) {
    # 源文件
    $src = Join-Path (Split-Path -Parent $sharedFfmpeg) $exe
    # 存在才复制（ffplay 可能没有）
    if (Test-Path $src) { Copy-Item $src (Join-Path $root 'ffmpeg') -Force }
  }
  Write-Host "      已复制 ffmpeg 到 $root\ffmpeg"
}

# 最终探测顺序与运行时一致
if (Test-Path $localFfmpeg) {
  # 本版本自带
  Write-Host "[5/5] ffmpeg：$localFfmpeg"
} elseif (Test-Path $sharedFfmpeg) {
  # 仓库共享
  Write-Host "[5/5] ffmpeg：$sharedFfmpeg（来自 shared）"
} else {
  # 交给运行时去 PATH 里找
  Write-Host '[5/5] 警告：未找到随包 ffmpeg，运行时将尝试 PATH / 常见安装目录'
}

# 打印完成信息与启动方式
Write-Host '------------------------------------------------------------'
Write-Host '构建自检完成。启动命令：'
Write-Host '  node src/server.js'
Write-Host '或：'
Write-Host '  powershell -ExecutionPolicy Bypass -File start.ps1'
Write-Host '访问地址：http://127.0.0.1:17321/   （监听 0.0.0.0:17321）'
Write-Host '============================================================'
