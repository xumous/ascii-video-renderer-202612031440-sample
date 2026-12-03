# ============================================================
# 徐某 ASCII 视频渲染器 · PHP 网页版 —— 一键构建/自检脚本
#
# 做的事（不联网也能跑，只是缺 PHP 时会尝试下载）：
#   1) 确保 runtime/php/php.exe 存在（缺失则从 windows.php.net 下载并解压）
#   2) 建立运行时目录（work/uploads、work/cache、work/jobs、work/logs、work/media、output）
#   3) 对 src/ 与 public/ 下所有 PHP 文件执行 php -l 语法检查
#   4) 检查 ffmpeg/ffprobe 是否可定位，并给出提示
#
# 用法： powershell -ExecutionPolicy Bypass -File .\php-web\build.ps1
# ============================================================

param(
    # PHP 版本（NTS x64 Windows 版）
    [string]$PhpVersion = "8.3.37",
    # 下载镜像前缀，默认官方；国内可换清华/阿里镜像
    [string]$Mirror = "https://windows.php.net/downloads/releases/",
    # 是否强制重新下载 PHP
    [switch]$Force
)

# 任何错误都立即终止，避免“看起来成功实际没做完”
$ErrorActionPreference = "Stop"
# 静默下载进度条（PowerShell 的进度条会显著拖慢 Invoke-WebRequest）
$ProgressPreference = "SilentlyContinue"

# 脚本所在目录 = php-web 根目录
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
# PHP 运行时目录
$phpDir = Join-Path $root "runtime\php"
# php.exe 路径
$phpExe = Join-Path $phpDir "php.exe"
# 压缩包缓存路径
$zipPath = Join-Path $root ("runtime\php-" + $PhpVersion + "-nts.zip")

Write-Host "== 徐某 ASCII 视频渲染器 · PHP 网页版 构建自检 ==" -ForegroundColor Cyan
Write-Host "项目目录：$root"

# ---------- 1. 准备 PHP 运行时 ----------
if ((Test-Path $phpExe) -and (-not $Force)) {
    Write-Host "[1/4] 已存在 PHP 运行时：$phpExe" -ForegroundColor Green
} else {
    Write-Host "[1/4] 未找到 PHP 运行时，开始下载 PHP $PhpVersion (NTS x64)…" -ForegroundColor Yellow
    # 保证 runtime 目录存在
    New-Item -ItemType Directory -Force -Path (Join-Path $root "runtime") | Out-Null
    # 官方文件名规则：php-<版本>-nts-Win32-vs16-x64.zip
    $fileName = "php-$PhpVersion-nts-Win32-vs16-x64.zip"
    # 依次尝试多个镜像，任一成功即可
    $mirrors = @(
        $Mirror,
        "https://mirrors.tuna.tsinghua.edu.cn/php/",
        "https://mirrors.ustc.edu.cn/php/"
    )
    # 记录是否下载成功
    $downloaded = $false
    # 逐个镜像尝试
    foreach ($m in $mirrors) {
        try {
            # 拼接下载地址
            $url = $m.TrimEnd('/') + "/" + $fileName
            Write-Host "    尝试 $url"
            # 下载到项目内（只允许写项目目录）
            Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing -TimeoutSec 600
            # 校验文件大小（至少 10MB 才算正常）
            if ((Get-Item $zipPath).Length -gt 10MB) {
                $downloaded = $true
                Write-Host "    下载成功：$([math]::Round((Get-Item $zipPath).Length/1MB,1)) MB" -ForegroundColor Green
                break
            }
        } catch {
            Write-Host "    失败：$($_.Exception.Message)" -ForegroundColor DarkYellow
        }
    }
    # 全部镜像失败就明确报错并给出手工方案
    if (-not $downloaded) {
        throw "PHP 运行时下载失败。请手动下载 $fileName 解压到 $phpDir（或安装 PHP 8.x 并加入 PATH 后修改 start.ps1）。"
    }
    Write-Host "    解压到 $phpDir …"
    # 解压（覆盖已有文件）
    Expand-Archive -Path $zipPath -DestinationPath $phpDir -Force
    # 再确认一次
    if (-not (Test-Path $phpExe)) {
        throw "解压完成但未找到 php.exe，请检查压缩包内容。"
    }
    Write-Host "    PHP 就绪：$(& $phpExe -v | Select-Object -First 1)" -ForegroundColor Green
}

# 若用户没有改动过 php.ini，这里补齐关键项（上传上限、opcache…）
$iniPath = Join-Path $phpDir "php.ini"
if (-not (Test-Path $iniPath)) {
    # 我们的仓库里已经带了一份最小 php.ini；没有的话给出警告
    Write-Host "    警告：缺少 php.ini（上传上限会退回 2MB），请从仓库恢复 runtime/php/php.ini" -ForegroundColor DarkYellow
}

# ---------- 2. 建立运行时目录 ----------
Write-Host "[2/4] 建立运行时目录…"
# 需要存在的目录清单
$dirs = @(
    "work", "work\uploads", "work\cache", "work\jobs", "work\logs", "work\media", "output"
)
foreach ($d in $dirs) {
    # 递归创建，已存在则跳过
    New-Item -ItemType Directory -Force -Path (Join-Path $root $d) | Out-Null
}
Write-Host "    ok：work/{uploads,cache,jobs,logs,media}、output" -ForegroundColor Green

# ---------- 3. 语法检查 ----------
Write-Host "[3/4] PHP 语法检查（php -l）…"
# 收集 src 与 public 下所有 php 文件
$files = @(Get-ChildItem -Path (Join-Path $root "src"), (Join-Path $root "public") -Recurse -Filter *.php)
# 失败计数
$failed = 0
foreach ($f in $files) {
    # 逐个执行 php -l
    $out = & $phpExe -l $f.FullName 2>&1
    # 退出码非 0 即失败
    if ($LASTEXITCODE -ne 0) {
        $failed++
        Write-Host "    FAIL $($f.Name)" -ForegroundColor Red
        Write-Host "         $out"
    }
}
# 汇总
if ($failed -eq 0) {
    Write-Host "    ok：$($files.Count) 个文件全部通过" -ForegroundColor Green
} else {
    throw "$failed 个 PHP 文件语法检查失败"
}

# ---------- 4. ffmpeg 检查 ----------
Write-Host "[4/4] 检查 ffmpeg / ffprobe…"
# 查找顺序与 src/XuFfmpeg.php 保持一致（这里只做提示，不阻断构建）
$ffCandidates = @(
    $env:XU_FFMPEG,
    (Join-Path $root "ffmpeg\ffmpeg.exe"),
    (Join-Path (Split-Path -Parent $root) "shared\ffmpeg\ffmpeg.exe"),
    (Join-Path (Split-Path -Parent $root) "shared\ffmpeg\bin\ffmpeg.exe"),
    "C:\ffmpeg\bin\ffmpeg.exe",
    "C:\Program Files\ffmpeg\bin\ffmpeg.exe"
)
# 找到的第一个有效路径
$ffFound = $null
foreach ($c in $ffCandidates) {
    # 跳过空值
    if ([string]::IsNullOrEmpty($c)) { continue }
    # 命中即用
    if (Test-Path $c) { $ffFound = $c; break }
}
# PATH 兜底
if (-not $ffFound) {
    # Get-Command 会搜索 PATH
    $cmd = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue
    if ($cmd) { $ffFound = $cmd.Source }
}
# 输出结果
if ($ffFound) {
    Write-Host "    ok：$ffFound" -ForegroundColor Green
} else {
    Write-Host "    未找到 ffmpeg：请把 ffmpeg.exe/ffprobe.exe 放到 php-web\ffmpeg\ 或加入 PATH" -ForegroundColor DarkYellow
}

# ---------- 完成 ----------
Write-Host ""
Write-Host "构建自检完成。启动命令：" -ForegroundColor Cyan
Write-Host ('  powershell -ExecutionPolicy Bypass -File "' + $root + '\start.ps1"') -ForegroundColor White
Write-Host "  然后访问 http://127.0.0.1:17323/" -ForegroundColor White
