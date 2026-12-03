# ============================================================
# 徐某 ASCII 视频渲染器 · PHP 网页版 —— 启动脚本
#
# 用随包 PHP 运行时启动内置服务器，监听 0.0.0.0:17323（SPEC 指定端口）。
# 为什么用内置服务器而不是 Apache/Nginx：网页版要求“零依赖运行”，
# php.exe -S 自带 HTTP 服务，拷走 php-web 目录即可在任意 Windows 机器上跑。
#
# 用法： powershell -ExecutionPolicy Bypass -File .\php-web\start.ps1 [-Port 17323]
# ============================================================

param(
    # 端口：默认 17323（SPEC 分配，非常用端口）
    [int]$Port = 17323,
    # 监听地址：0.0.0.0 表示允许局域网访问
    [string]$Bind = "0.0.0.0"
)

# 出错立即停
$ErrorActionPreference = "Stop"

# 脚本目录 = php-web 根
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
# php.exe
$phpExe = Join-Path $root "runtime\php\php.exe"
# 文档根
$publicDir = Join-Path $root "public"
# 路由脚本
$router = Join-Path $publicDir "router.php"

# 运行时缺失时提示先构建
if (-not (Test-Path $phpExe)) {
    Write-Host "未找到 PHP 运行时：$phpExe" -ForegroundColor Red
    Write-Host ('请先执行：powershell -ExecutionPolicy Bypass -File "' + $root + '\build.ps1"') -ForegroundColor Yellow
    exit 1
}

# 保证工作目录存在（php.ini 里的 session/error_log 指向它们）
foreach ($d in @("work", "work\uploads", "work\cache", "work\jobs", "work\logs", "work\media", "output")) {
    # 递归创建
    New-Item -ItemType Directory -Force -Path (Join-Path $root $d) | Out-Null
}

# 提示启动信息
Write-Host "== 徐某 ASCII 视频渲染器 · PHP 网页版 ==" -ForegroundColor Cyan
Write-Host "PHP   ：$(& $phpExe -r 'echo PHP_VERSION;')"
Write-Host ('监听  ：http://' + $Bind + ':' + $Port + '/   （本机可用 http://127.0.0.1:' + $Port + '/）')
Write-Host "文档根：$publicDir"
Write-Host "停止  ：Ctrl+C"
Write-Host ""

# 前台运行内置服务器；router.php 负责静态资源直出与接口转发
& $phpExe -S ($Bind + ':' + $Port) -t $publicDir $router
