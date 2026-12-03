<#
  stop.ps1 —— 关闭内嵌 Tomcat（监听 17324 的实例）。

  两种关闭方式：
    1. 优先用 Tomcat 自带的 shutdown.bat（发 SHUTDOWN 命令到 17391 管理端口），
       这样容器能优雅地销毁 Servlet、关闭线程池；
    2. 如果 shutdown.bat 失败（例如进程卡死），再按 PID 文件强杀 java 进程。
  署名：徐某。
#>
param(
    # JDK 目录（shutdown.bat 也需要 JAVA_HOME）。
    [string]$Jdk = 'C:\Java2025\jdk-19.0.2'
)

# 出错即停。
$ErrorActionPreference = 'Stop'

# jsp-mvc 目录。
$Root = $PSScriptRoot
# Tomcat 目录。
$Tomcat = Join-Path $Root 'runtime\tomcat'
# PID 文件。
$PidFile = Join-Path $Root 'runtime\tomcat.pid'

# 日志输出。
function Write-Step([string]$Msg) {
    # 统一格式。
    Write-Host ("[" + (Get-Date -Format 'HH:mm:ss') + "] " + $Msg) -ForegroundColor Cyan
}

# Tomcat 不存在就没必要继续。
if (-not (Test-Path (Join-Path $Tomcat 'bin\shutdown.bat'))) {
    throw "找不到 Tomcat：$Tomcat"
}

# 设置 JAVA_HOME，shutdown.bat 需要它才能找到 java。
$env:JAVA_HOME = $Jdk
# 设置 CATALINA_HOME。
$env:CATALINA_HOME = $Tomcat
# 设置 CATALINA_BASE。
$env:CATALINA_BASE = $Tomcat

Write-Step "发送关闭命令（管理端口 17391）"
# 调用 shutdown.bat；它只负责发命令，不等待进程退出。
& cmd /c ('"' + (Join-Path $Tomcat 'bin\shutdown.bat') + '"')
# 关闭命令本身的退出码不一定是 0（没在运行时返回 1），这里不强制检查。
Start-Sleep -Seconds 3

# 检查端口是否已经释放。
$still = $false
# 尝试连接。
try {
    # 建立客户端。
    $client = New-Object System.Net.Sockets.TcpClient
    # 连接端口。
    $client.Connect('127.0.0.1', 17324)
    # 关连接。
    $client.Close()
    # 还活着。
    $still = $true
} catch {
    # 连不上说明已关闭。
    $still = $false
}

# 仍占用端口时按 PID 强杀（可能 shutdown 端口被防火墙挡了）。
if ($still) {
    Write-Step "端口 17324 仍被占用，尝试按 PID 强制结束"
    # PID 文件存在才按它杀。
    if (Test-Path $PidFile) {
        # 读 PID。
        $procId = (Get-Content $PidFile -Raw).Trim()
        # 非空才杀。
        if ($procId) {
            # 杀掉 cmd 外壳进程与它启动的 java 子进程。
            Get-Process -Id $procId -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }
    # 再扫一遍占用 17324 的 java 进程（兜底：PID 文件丢失的情况）。
    $conns = Get-NetTCPConnection -LocalPort 17324 -State Listen -ErrorAction SilentlyContinue
    # 逐个结束。
    foreach ($c in $conns) {
        # 只杀 java（避免误杀别的程序）。
        $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        # 判断进程名。
        if ($p -and $p.ProcessName -like 'java*') {
            # 强杀。
            $p | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }
    # 再等一会让端口释放。
    Start-Sleep -Seconds 2
}

# 删除 PID 文件，避免下次误用。
if (Test-Path $PidFile) { Remove-Item $PidFile -Force }

Write-Step "Tomcat 已停止"
