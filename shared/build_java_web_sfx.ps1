# 徐某 JSP / JavaEE 网页版单文件 exe 构建脚本
# 组成：精简 JRE(jlink) + Tomcat + 已部署应用 + 随包 ffmpeg + 通用网页启动器。
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$proj = Split-Path -Parent $root
$gcc = 'C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe'
$py = Join-Path $root 'tools-venv\Scripts\python.exe'
$ff = Join-Path $root 'ffmpeg\bin'
$jdk = 'C:\Java2025\jdk-19.0.2'
$jre = Join-Path $root 'jre-tomcat'
$launcher = Join-Path $root '_sfx_build\web_launcher.exe'

# 编译启动器（若不存在）。
New-Item -ItemType Directory -Force -Path (Split-Path $launcher) | Out-Null
if (-not (Test-Path $launcher)) {
    & $gcc -O2 -s -municode -mwindows (Join-Path $root 'web_launcher.c') -o $launcher -lshell32 -luser32
}

# 生成精简 JRE：Tomcat 需要完整的 Java SE 与 jdk.unsupported（NIO/加密）。
if (-not (Test-Path (Join-Path $jre 'bin\java.exe'))) {
    & (Join-Path $jdk 'bin\jlink.exe') --module-path (Join-Path $jdk 'jmods') `
        --add-modules java.se,jdk.unsupported,jdk.crypto.ec `
        --output $jre --strip-debug --no-header-files --no-man-pages --compress=2
}

function Link-Tree([string]$src, [string]$dst) {
    if (-not (Test-Path $src)) { return }
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Get-ChildItem $src -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($src.Length).TrimStart('\')
        $target = Join-Path $dst $rel
        New-Item -ItemType Directory -Force -Path (Split-Path $target) | Out-Null
        if (-not (Test-Path $target)) { New-Item -ItemType HardLink -Path $target -Target $_.FullName | Out-Null }
    }
}

function Build-JavaWeb([string]$version, [int]$port, [string]$url, [string]$outName) {
    $stage = Join-Path $proj "$version\dist_single"
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    Link-Tree (Join-Path $proj "$version\runtime\tomcat") (Join-Path $stage 'runtime\tomcat')
    Link-Tree $jre (Join-Path $stage 'runtime\jre')
    Link-Tree $ff (Join-Path $stage 'ffmpeg')
    # 启动配置：直接拉起 jre\bin\java.exe 运行 Tomcat Bootstrap，避免 cmd/bat 在隐藏控制台里退出。
    $cpArgs = '-Dcatalina.home=%DIR%\runtime\tomcat -Dcatalina.base=%DIR%\runtime\tomcat ' +
              '-Djava.io.tmpdir=%DIR%\runtime\tomcat\temp ' +
              '-Djava.util.logging.config.file=%DIR%\runtime\tomcat\conf\logging.properties ' +
              '-Djava.util.logging.manager=org.apache.juli.ClassLoaderLogManager ' +
              '-classpath %DIR%\runtime\tomcat\bin\bootstrap.jar;%DIR%\runtime\tomcat\bin\tomcat-juli.jar ' +
              'org.apache.catalina.startup.Bootstrap start'
    $cfg = "exe=runtime\jre\bin\java.exe`nargs=$cpArgs`nurl=$url`n" +
           "env=JAVA_HOME=%DIR%\runtime\jre;CATALINA_HOME=%DIR%\runtime\tomcat;" +
           "CATALINA_BASE=%DIR%\runtime\tomcat;XU_FFMPEG=%DIR%\ffmpeg\ffmpeg.exe`n"
    [System.IO.File]::WriteAllText((Join-Path $stage 'launch.cfg'), $cfg, (New-Object System.Text.UTF8Encoding($false)))
    Copy-Item $launcher (Join-Path $stage 'web_launcher.exe') -Force
    $dist = Join-Path $proj "$version\dist_app"
    New-Item -ItemType Directory -Force -Path $dist | Out-Null
    foreach ($ico in @(@('App.ico', 'App'), @('App2.ico', 'App2'))) {
        $out = Join-Path $dist "$outName`_$($ico[1]).exe"
        if (Test-Path $out) { Remove-Item $out -Force }
        & $py (Join-Path $root 'pack_sfx.py') --folder $stage --entry 'web_launcher.exe' `
            --output $out --icon (Join-Path $proj $ico[0])
    }
}

Build-JavaWeb 'jsp-mvc' 17324 'http://127.0.0.1:17324/' 'XyxAsciiJsp'
Build-JavaWeb 'javaee-mvc' 17325 'http://127.0.0.1:17325/xu/' 'XyxAsciiJavaee'
Write-Host 'JSP/JavaEE 单文件 exe 构建完成' -ForegroundColor Green
