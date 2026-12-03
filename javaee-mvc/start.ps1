# =====================================================================
# 徐某 ASCII 字符视频渲染器 · Java EE Servlet 版 —— 启动 / 停止脚本
#
# 作用：
#   1. 设置 JAVA_HOME（JDK 19）与 CATALINA_HOME/BASE，避免依赖系统环境变量；
#   2. 把 server.xml 的 HTTP 端口改成 17325 并显式绑定 0.0.0.0（SPEC 要求）；
#   3. 指向项目自带的 ffmpeg（shared/ffmpeg/bin），保证零依赖；
#   4. 没部署过就先调用 build.ps1；
#   5. 前台运行 Tomcat（Ctrl+C 停止），或用 -Background 后台运行、-Stop 关闭。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\start.ps1
#   powershell -ExecutionPolicy Bypass -File .\start.ps1 -Background
#   powershell -ExecutionPolicy Bypass -File .\start.ps1 -Stop
# =====================================================================

param(
    # 后台运行（不占用当前终端）
    [switch]$Background,
    # 停止已运行的 Tomcat
    [switch]$Stop
)

$ErrorActionPreference = 'Stop'

# 项目根目录
$root = $PSScriptRoot

# JDK 19 与 Tomcat 位置
$jdk = 'C:\Java2025\jdk-19.0.2'
$tomcat = Join-Path $root 'runtime\tomcat'

# 端口：网页版固定 17325（SPEC 表），关闭端口用 17326 避免与其它 Tomcat 冲突
$httpPort = 17325
$shutdownPort = 17326

# 环境变量：catalina.bat 依赖 JAVA_HOME / CATALINA_HOME / CATALINA_BASE
$env:JAVA_HOME = $jdk
$env:JRE_HOME = $jdk
$env:CATALINA_HOME = $tomcat
$env:CATALINA_BASE = $tomcat
$env:CATALINA_TMPDIR = Join-Path $tomcat 'temp'

# 统一 UTF-8 + 显式告诉程序项目根在哪（WebConfig 优先读这个属性）
$env:JAVA_OPTS = "-Dfile.encoding=UTF-8 -Dxu.project.dir=$root"

# 项目自带的 ffmpeg：优先 shared/ffmpeg/bin，其次 javaee-mvc/ffmpeg
$ffmpegCandidate = Join-Path $root '..\shared\ffmpeg\bin\ffmpeg.exe'
if (Test-Path $ffmpegCandidate) {
    # 环境变量优先级最高，FFmpegTools 会用它
    $env:XU_FFMPEG = (Resolve-Path $ffmpegCandidate).Path
    Write-Host ('ffmpeg：' + $env:XU_FFMPEG)
} else {
    Write-Host 'ffmpeg：未在 shared/ffmpeg/bin 找到，将尝试 PATH 与常见安装目录' -ForegroundColor Yellow
}

# 没有部署过（或 classes 丢失）时先构建一次
$classesDir = Join-Path $tomcat 'webapps\xu\WEB-INF\classes'
if (-not (Test-Path $classesDir)) {
    Write-Host '检测到尚未部署，先执行构建…' -ForegroundColor Cyan
    & (Join-Path $root 'build.ps1')
    if ($LASTEXITCODE -ne 0) { throw '构建失败，无法启动' }
}

# 停止模式：调用 catalina.bat stop
if ($Stop) {
    Write-Host '正在停止 Tomcat…' -ForegroundColor Cyan
    & (Join-Path $tomcat 'bin\catalina.bat') stop
    exit $LASTEXITCODE
}

# ---------------- 修改 server.xml：端口 + 绑定地址 ----------------
$serverXml = Join-Path $tomcat 'conf\server.xml'
$xml = [System.IO.File]::ReadAllText($serverXml, [System.Text.Encoding]::UTF8)
$original = $xml

# 默认 8080 → 17325，并加上 address="0.0.0.0"
$xml = $xml -replace '<Connector port="8080" protocol="HTTP/1.1"', ('<Connector address="0.0.0.0" port="' + $httpPort + '" protocol="HTTP/1.1"')

# 已经是 17325 但缺 address（例如上次脚本被改坏）时补齐
if ($xml -match '<Connector port="' + $httpPort + '" protocol="HTTP/1.1"') {
    $xml = $xml -replace ('<Connector port="' + $httpPort + '" protocol="HTTP/1.1"'), ('<Connector address="0.0.0.0" port="' + $httpPort + '" protocol="HTTP/1.1"')
}

# 关闭端口换成 17326，避免和多实例 Tomcat 抢 8005
$xml = $xml -replace 'port="8005" shutdown="SHUTDOWN"', ('port="' + $shutdownPort + '" shutdown="SHUTDOWN"')

# 有变化才写回（用无 BOM UTF-8，Tomcat 解析 XML 更稳）
if ($xml -ne $original) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($serverXml, $xml, $utf8NoBom)
    Write-Host ('已配置连接器：0.0.0.0:' + $httpPort + '（关闭端口 ' + $shutdownPort + '）')
}

# 取一个可达的局域网地址用于提示
$lanIp = '127.0.0.1'
try {
    $lanIp = (Get-NetIPAddress -AddressFamily IPv4 |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
        Select-Object -First 1).IPAddress
    if (-not $lanIp) { $lanIp = '127.0.0.1' }
} catch {
    # 老系统没有 Get-NetIPAddress 时退回本机回环
    $lanIp = '127.0.0.1'
}

Write-Host ''
Write-Host '徐某 ASCII 字符视频渲染器（Java EE Servlet 版）' -ForegroundColor Green
Write-Host ('  本机访问：http://127.0.0.1:' + $httpPort + '/xu/')
Write-Host ('  局域网  ：http://' + $lanIp + ':' + $httpPort + '/xu/')
Write-Host '  停止：Ctrl+C，或另开终端执行 start.ps1 -Stop'
Write-Host ''

# ---------------- 启动 Tomcat ----------------
if ($Background) {
    # 后台启动：窗口隐藏，日志写 logs/catalina.<日期>.log（Tomcat 自己会写）
    Start-Process -FilePath (Join-Path $tomcat 'bin\catalina.bat') -ArgumentList 'run' -WindowStyle Hidden
    Write-Host 'Tomcat 已在后台启动。' -ForegroundColor Cyan
    exit 0
}

# 前台启动：run 会把日志直接打到当前终端，Ctrl+C 即可停止
& (Join-Path $tomcat 'bin\catalina.bat') run
