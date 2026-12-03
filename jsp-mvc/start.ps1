<#
  start.ps1 —— 启动内嵌 Tomcat 9，把 jsp-mvc 跑在 0.0.0.0:17324 上。

  为什么用脚本而不是直接跑 catalina.bat：
    * 需要固定 JAVA_HOME（本机是 C:\Java2025\jdk-19.0.2），否则容器可能用错 JDK；
    * 需要把 -Dxu.project.root 传给 JVM，让 Config 立刻知道项目根目录；
    * 需要把控制台输出重定向到 logs/ 下，方便出错时查看；
    * 需要等服务真正起来再输出访问地址，而不是启动完命令就返回。
  署名：徐某。
#>
param(
    # JDK 目录。
    [string]$Jdk = 'C:\Java2025\jdk-19.0.2',
    # 监听端口（与 conf/server.xml 中的 Connector 保持一致）。
    [int]$Port = 17324,
    # 等待启动的最长秒数。
    [int]$WaitSeconds = 90
)

# 出错即停。
$ErrorActionPreference = 'Stop'

# jsp-mvc 目录。
$Root = $PSScriptRoot
# 项目根目录。
$ProjRoot = Split-Path $Root -Parent
# Tomcat 目录。
$Tomcat = Join-Path $Root 'runtime\tomcat'
# 日志目录。
$LogDir = Join-Path $Root 'logs'

# 打印带时间戳的日志。
function Write-Step([string]$Msg) {
    # 统一格式。
    Write-Host ("[" + (Get-Date -Format 'HH:mm:ss') + "] " + $Msg) -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# 0. 前置检查
# ---------------------------------------------------------------------------
# Tomcat 必须已解压（build.ps1 之前应先准备好 runtime/tomcat）。
if (-not (Test-Path (Join-Path $Tomcat 'bin\catalina.bat'))) {
    throw "找不到 Tomcat：$Tomcat（请先把 apache-tomcat-9 解压到 jsp-mvc/runtime/tomcat）"
}
# JDK 必须存在。
if (-not (Test-Path (Join-Path $Jdk 'bin\java.exe'))) {
    throw "找不到 JDK：$Jdk（请用 -Jdk 指定）"
}
# 检查是否已经部署过（没有 WEB-INF/web.xml 说明没构建）。
$Deployed = Join-Path $Tomcat 'webapps\ROOT\WEB-INF\web.xml'
if (-not (Test-Path $Deployed)) {
    Write-Step "未检测到已部署的应用，先执行 build.ps1"
    # 直接调用构建脚本（同目录）。
    & (Join-Path $Root 'build.ps1') -Jdk $Jdk
}
# 端口已被占用时不要再启动（否则 Catalina 会报 BindException）。
$busy = $false
try {
    # 用 TcpClient 探测端口是否可连接。
    $client = New-Object System.Net.Sockets.TcpClient
    # 100ms 超时足够判断本地端口。
    $client.Connect('127.0.0.1', $Port)
    # 能连上说明已有服务在跑。
    $busy = $true
    # 关闭连接。
    $client.Close()
} catch {
    # 连接失败说明端口空闲，正是我们想要的。
    $busy = $false
}
if ($busy) {
    Write-Step "端口 $Port 已被占用：服务可能已在运行，直接访问 http://127.0.0.1:$Port/ 即可"
    return
}

# 确保日志目录存在。
New-Item -ItemType Directory -Force $LogDir | Out-Null

# ---------------------------------------------------------------------------
# 1. 设置环境变量
# ---------------------------------------------------------------------------
Write-Step "设置 JAVA_HOME / CATALINA_HOME"
# 子进程（catalina.bat）会继承这些环境变量。
$env:JAVA_HOME = $Jdk
# Tomcat 安装目录。
$env:CATALINA_HOME = $Tomcat
# 运行实例目录（日志、work 都放这里）。
$env:CATALINA_BASE = $Tomcat
# JVM 参数：UTF-8 编码 + 项目根目录 + 加大文件读取缓冲。
$env:JAVA_OPTS = "-Dfile.encoding=UTF-8 -Dsun.jnu.encoding=UTF-8 -Dxu.project.root=$ProjRoot -Xms128m -Xmx512m"
# 关掉 JSP 开发模式之外的噪声日志（保留 INFO）。
$env:CATALINA_OPTS = ""

# ---------------------------------------------------------------------------
# 2. 启动 Tomcat
# ---------------------------------------------------------------------------
Write-Step "启动 Tomcat（输出重定向到 logs\catalina.out）"
# 控制台输出文件。
$OutFile = Join-Path $LogDir 'catalina.out'
# 错误输出文件。
$ErrFile = Join-Path $LogDir 'catalina.err'
# 用 cmd /c 调 catalina.bat run：run 是前台模式，便于我们用进程句柄管理。
$Args = '/c', ('"' + (Join-Path $Tomcat 'bin\catalina.bat') + '" run')
# Start-Process 后台启动，窗口隐藏。
$proc = Start-Process -FilePath 'cmd.exe' -ArgumentList $Args -WindowStyle Hidden `
    -RedirectStandardOutput $OutFile -RedirectStandardError $ErrFile -PassThru
# 记录 PID，stop.ps1 与排查时用。
$PidFile = Join-Path $Root 'runtime\tomcat.pid'
# 当前时间感（用于区分多次启动）。
$StartTime = Get-Date
# 写入 PID 文件。
Set-Content -Path $PidFile -Value $proc.Id -Encoding ASCII
Write-Step ("Tomcat 进程 PID = " + $proc.Id)

# ---------------------------------------------------------------------------
# 3. 等待端口就绪
# ---------------------------------------------------------------------------
Write-Step "等待端口 $Port 就绪（最多 $WaitSeconds 秒）"
# 就绪标记。
$ready = $false
# 已等待秒数。
$waited = 0
# 轮询：每秒试一次 TCP 连接。
while ($waited -lt $WaitSeconds) {
    # 睡 1 秒，避免忙等占满 CPU。
    Start-Sleep -Seconds 1
    # 累加等待时间。
    $waited++
    # 进程已经退出说明启动失败，立刻报错并打印日志尾部。
    if ($proc.HasExited) {
        Write-Step "Tomcat 启动失败（进程已退出），日志尾部："
        # 打印最后 40 行控制台输出，足以看清异常原因。
        if (Test-Path $OutFile) { Get-Content $OutFile -Tail 40 }
        # 打印错误输出。
        if (Test-Path $ErrFile) { Get-Content $ErrFile -Tail 20 }
        # 抛出异常终止脚本。
        throw "Tomcat 启动失败"
    }
    # 尝试连接端口。
    try {
        # 建立客户端。
        $client = New-Object System.Net.Sockets.TcpClient
        # 连接 127.0.0.1。
        $client.Connect('127.0.0.1', $Port)
        # 关闭连接，避免占用。
        $client.Close()
        # 标记就绪。
        $ready = $true
        # 退出循环。
        break
    } catch {
        # 还没起来，继续等。
    }
}

# 超时未就绪：报错并保留进程（便于人工排查）。
if (-not $ready) {
    throw "端口 $Port 在 $WaitSeconds 秒内没有就绪，请查看 logs\catalina.out"
}

Write-Step ("启动成功，用时 " + $waited + " 秒")
# 输出访问地址（0.0.0.0 表示局域网也可访问）。
Write-Host ""
Write-Host "  徐某 ASCII 字符视频（JSP + Servlet MVC）已就绪" -ForegroundColor Green
Write-Host "  本机访问： http://127.0.0.1:$Port/" -ForegroundColor Green
Write-Host "  首页     ： http://127.0.0.1:$Port/" -ForegroundColor Green
Write-Host "  关于     ： http://127.0.0.1:$Port/about" -ForegroundColor Green
Write-Host "  探测接口 ： http://127.0.0.1:$Port/api/probe?id=xxxxxxxx" -ForegroundColor Green
Write-Host ("  日志     ： " + $OutFile) -ForegroundColor DarkGray
Write-Host ""
