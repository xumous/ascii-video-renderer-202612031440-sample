# 徐某网页版单文件 exe 构建脚本（Node/PHP/微信服务端通用）
# 作用：把运行时 + 源码 + ffmpeg + 启动器硬链接到 staging 目录，再用 shared/pack_sfx.py 打包。
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path          # shared/
$proj = Split-Path -Parent $root                                  # 项目根
$gcc = 'C:\Qt2025\Tools\mingw1310_64\bin\gcc.exe'                 # MinGW 编译器
$py = Join-Path $root 'tools-venv\Scripts\python.exe'             # 打包器所用 Python
$node = 'C:\ProgramsFiles\nodejs24\node.exe'                      # 系统 Node 运行时
$ff = Join-Path $root 'ffmpeg\bin'                                # 共享 ffmpeg 目录

# 编译通用网页启动器（只做一次）
$launcher = Join-Path $root '_sfx_build\web_launcher.exe'
New-Item -ItemType Directory -Force -Path (Split-Path $launcher) | Out-Null
if (-not (Test-Path $launcher)) {
    & $gcc -O2 -s -municode -mwindows (Join-Path $root 'web_launcher.c') -o $launcher -lshell32 -luser32
}

# 递归硬链接一棵目录树；相同卷上不额外占空间。
function Link-Tree([string]$src, [string]$dst) {
    if (-not (Test-Path $src)) { return }
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Get-ChildItem $src -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($src.Length).TrimStart('\')
        $target = Join-Path $dst $rel
        New-Item -ItemType Directory -Force -Path (Split-Path $target) | Out-Null
        if (-not (Test-Path $target)) {
            New-Item -ItemType HardLink -Path $target -Target $_.FullName | Out-Null
        }
    }
}

# 把 ffmpeg 三件套硬链接进 staging。
function Link-Ffmpeg([string]$stage) {
    New-Item -ItemType Directory -Force -Path (Join-Path $stage 'ffmpeg') | Out-Null
    foreach ($n in @('ffmpeg', 'ffprobe', 'ffplay')) {
        $t = Join-Path $stage "ffmpeg\$n.exe"
        if (-not (Test-Path $t)) {
            New-Item -ItemType HardLink -Path $t -Target (Join-Path $ff "$n.exe") | Out-Null
        }
    }
}

# 打包一个版本：staging 目录 + 入口 exe + 两个 ico。
function Pack-Web([string]$version, [string]$entry, [string]$argsLine, [string]$url, [string]$outName) {
    $stage = Join-Path $proj "$version\dist_single"
    $dist = Join-Path $proj "$version\dist_app"
    New-Item -ItemType Directory -Force -Path $dist | Out-Null
    # 写启动配置（UTF-8 无 BOM）。
    $cfg = "exe=$entry`nargs=$argsLine`nurl=$url`n"
    [System.IO.File]::WriteAllText((Join-Path $stage 'launch.cfg'), $cfg, (New-Object System.Text.UTF8Encoding($false)))
    Copy-Item $launcher (Join-Path $stage 'web_launcher.exe') -Force
    foreach ($ico in @(@('App.ico', 'App'), @('App2.ico', 'App2'))) {
        $out = Join-Path $dist "$outName`_$($ico[1]).exe"
        if (Test-Path $out) { Remove-Item $out -Force }
        & $py (Join-Path $root 'pack_sfx.py') --folder $stage --entry 'web_launcher.exe' `
            --output $out --icon (Join-Path $proj $ico[0])
    }
}

# ---------------- 1. node-web-js (17321) ----------------
$v = 'node-web-js'
$stage = Join-Path $proj "$v\dist_single"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $stage | Out-Null
if (-not (Test-Path (Join-Path $stage 'node.exe'))) { New-Item -ItemType HardLink -Path (Join-Path $stage 'node.exe') -Target $node | Out-Null }
Link-Tree (Join-Path $proj "$v\src") (Join-Path $stage 'src')
Link-Ffmpeg $stage
Pack-Web $v 'node.exe' 'src/server.js' 'http://127.0.0.1:17321/' 'XyxAsciiWebJs'

# ---------------- 2. node-web-vue (17322) ----------------
$v = 'node-web-vue'
$stage = Join-Path $proj "$v\dist_single"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $stage | Out-Null
if (-not (Test-Path (Join-Path $stage 'node.exe'))) { New-Item -ItemType HardLink -Path (Join-Path $stage 'node.exe') -Target $node | Out-Null }
Link-Tree (Join-Path $proj "$v\src") (Join-Path $stage 'src')
Link-Ffmpeg $stage
Pack-Web $v 'node.exe' 'src/server/server.js' 'http://127.0.0.1:17322/' 'XyxAsciiWebVue'

# ---------------- 3. php-web (17323) ----------------
$v = 'php-web'
$stage = Join-Path $proj "$v\dist_single"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $stage | Out-Null
Link-Tree (Join-Path $proj "$v\runtime\php") (Join-Path $stage 'runtime\php')
Link-Tree (Join-Path $proj "$v\src") (Join-Path $stage 'src')
Link-Tree (Join-Path $proj "$v\public") (Join-Path $stage 'public')
foreach ($d in @('work\uploads', 'work\cache', 'work\jobs', 'work\logs', 'work\media', 'output')) {
    New-Item -ItemType Directory -Force -Path (Join-Path $stage $d) | Out-Null
}
Link-Ffmpeg $stage
Pack-Web $v 'runtime\php\php.exe' '-S 0.0.0.0:17323 -t public public/router.php' 'http://127.0.0.1:17323/' 'XyxAsciiPhp'

# ---------------- 4. wechat-miniprogram 导出服务 (17326) ----------------
$v = 'wechat-miniprogram'
$stage = Join-Path $proj "$v\dist_single"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $stage | Out-Null
if (-not (Test-Path (Join-Path $stage 'node.exe'))) { New-Item -ItemType HardLink -Path (Join-Path $stage 'node.exe') -Target $node | Out-Null }
Link-Tree (Join-Path $proj "$v\server") (Join-Path $stage 'server')
Link-Ffmpeg $stage
Pack-Web $v 'node.exe' 'server/server.js' 'http://127.0.0.1:17326/' 'XyxAsciiWechatServer'

Write-Host '网页版单文件 exe 构建完成' -ForegroundColor Green
