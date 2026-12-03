<#
  build.ps1 —— 徐某 ASCII 字符视频（JSP + Servlet MVC）一键构建脚本。

  做四件事：
    1. 用 JDK 19 的 javac 编译 src/ 下全部 Java 源码（classpath 只有 Tomcat 自带的 servlet-api.jar，
       不引入任何第三方依赖，保证 WAR 纯天然可移植）；
    2. 把 webapp/ 复制成 exploded 目录，写入 WEB-INF/xu-config.properties（项目根、ffmpeg 路径等）；
    3. 用 JDK 的 jar 工具打包成 dist/xu-ascii.war；
    4. 把 exploded 目录部署到 runtime/tomcat/webapps/ROOT（这样访问 / 就是本应用）。

  用法：
    powershell -ExecutionPolicy Bypass -File .\build.ps1
    powershell -ExecutionPolicy Bypass -File .\build.ps1 -Deploy:$false     # 只打包，不部署
    powershell -ExecutionPolicy Bypass -File .\build.ps1 -BundleFfmpeg      # 额外把 ffmpeg 复制进 webapp

  署名：徐某。
#>
param(
    # JDK 19 安装目录（本项目验证过的版本：19.0.2）。
    [string]$Jdk = 'C:\Java2025\jdk-19.0.2',
    # 是否把编译结果部署到内嵌 Tomcat 的 webapps/ROOT。
    [bool]$Deploy = $true,
    # 是否把 ffmpeg/ffprobe 复制到 webapp/WEB-INF/ffmpeg/bin（默认不复制，避免 WAR 变成 600MB+）。
    [switch]$BundleFfmpeg
)

# 任何命令失败都立刻停止，避免“编译失败但脚本继续打包空 WAR”。
$ErrorActionPreference = 'Stop'

# 本脚本所在目录（jsp-mvc）。
$Root = $PSScriptRoot
# 项目根目录（jsp-mvc 的上一级），里面有 shared/ 与 测试视频图片/。
$ProjRoot = Split-Path $Root -Parent
# 内嵌 Tomcat 目录。
$Tomcat = Join-Path $Root 'runtime\tomcat'
# 构建中间目录。
$Build = Join-Path $Root 'build'
# exploded Web 应用目录。
$WebApp = Join-Path $Build 'webapp'
# class 输出目录。
$Classes = Join-Path $WebApp 'WEB-INF\classes'
# 发布目录。
$Dist = Join-Path $Root 'dist'

# 打印一行带时间戳的日志，方便判断哪一步慢。
function Write-Step([string]$Msg) {
    # 统一格式：时间 + 内容。
    Write-Host ("[" + (Get-Date -Format 'HH:mm:ss') + "] " + $Msg) -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# 0. 环境自检
# ---------------------------------------------------------------------------
Write-Step "检查构建环境"
# javac 必须存在，否则直接给出明确提示而不是一堆找不到命令的错误。
$Javac = Join-Path $Jdk 'bin\javac.exe'
if (-not (Test-Path $Javac)) {
    throw "找不到 javac：$Javac（请用 -Jdk 指定 JDK 目录，例如 -Jdk C:\Java2025\jdk-19.0.2）"
}
# jar 工具用来打 WAR。
$Jar = Join-Path $Jdk 'bin\jar.exe'
if (-not (Test-Path $Jar)) {
    throw "找不到 jar：$Jar"
}
# servlet-api.jar 是编译 Servlet 的唯一依赖，由 Tomcat 提供。
$ServletApi = Join-Path $Tomcat 'lib\servlet-api.jar'
if (-not (Test-Path $ServletApi)) {
    throw "找不到 servlet-api.jar：$ServletApi（请确认 runtime\tomcat 已解压）"
}

# ---------------------------------------------------------------------------
# 1. 清理并复制 Web 资源
# ---------------------------------------------------------------------------
Write-Step "清理 build 目录"
# 删除旧的构建结果（不存在也不报错）。
if (Test-Path $Build) { Remove-Item $Build -Recurse -Force }
# 新建 exploded 目录。
New-Item -ItemType Directory -Force $WebApp | Out-Null
# 新建 class 目录。
New-Item -ItemType Directory -Force $Classes | Out-Null
# 新建 dist 目录。
New-Item -ItemType Directory -Force $Dist | Out-Null

Write-Step "复制 webapp 资源（JSP / CSS / JS / web.xml）"
# 递归复制 JSP、静态资源与 WEB-INF。
Copy-Item (Join-Path $Root 'webapp\*') $WebApp -Recurse -Force

# 复制 favicon（复用根目录 App.ico），失败不影响功能。
$Icon = Join-Path $ProjRoot 'App.ico'
if (Test-Path $Icon) {
    # 目标文件名必须是 favicon.ico，浏览器才会自动请求。
    Copy-Item $Icon (Join-Path $WebApp 'favicon.ico') -Force
}

# ---------------------------------------------------------------------------
# 2. 编译 Java 源码
# ---------------------------------------------------------------------------
Write-Step "生成源码清单"
# 收集全部 .java 文件（递归）。
$JavaFiles = Get-ChildItem (Join-Path $Root 'src') -Recurse -Filter *.java | ForEach-Object { $_.FullName }
# 至少要有文件，否则说明源码目录被清空了。
if (-not $JavaFiles -or $JavaFiles.Count -eq 0) {
    throw "src/ 下没有找到任何 .java 文件"
}
# 写 argfile：Windows 命令行有 32KB 上限，文件多时必须用 @file 传参。
$ArgFile = Join-Path $Build 'sources.txt'
# 每行一个路径，用引号包住避免空格问题；
# 注意 1：javac 的 argfile 会把反斜杠当转义符，所以路径必须统一换成正斜杠；
# 注意 2：文件必须是无 BOM 的 UTF-8，否则 javac 会把 BOM 当成第一个文件名的字符。
$ArgLines = $JavaFiles | ForEach-Object { '"' + ($_ -replace '\\', '/') + '"' }
[System.IO.File]::WriteAllLines($ArgFile, $ArgLines, (New-Object System.Text.UTF8Encoding($false)))

Write-Step ("编译 " + $JavaFiles.Count + " 个 Java 文件")# -encoding UTF-8：源码里有大量中文注释，必须显式声明编码。
# -source/-target 19：与运行用的 JDK 19 一致。
# -Xlint:all 之外不加重试逻辑，编译失败就停。
& $Javac -encoding UTF-8 -source 19 -target 19 -g -Xlint:-options `
    -cp $ServletApi -d $Classes "@$ArgFile"
# 检查退出码（PowerShell 不会因为原生命令失败而抛异常）。
if ($LASTEXITCODE -ne 0) {
    throw "javac 编译失败（退出码 $LASTEXITCODE）"
}
Write-Step "编译成功"

# ---------------------------------------------------------------------------
# 3. 写配置文件（让运行期知道项目根与 ffmpeg 在哪）
# ---------------------------------------------------------------------------
Write-Step "生成 WEB-INF/xu-config.properties"
# Properties 规范里反斜杠是转义符，所以路径统一用正斜杠，Java File 在 Windows 上也认。
$CfgPath = Join-Path $WebApp 'WEB-INF\xu-config.properties'
# ffmpeg 目录：优先 shared/ffmpeg/bin（本仓库自带），其次 project/ffmpeg/bin。
$FfmpegBin = Join-Path $ProjRoot 'shared\ffmpeg\bin'
if (-not (Test-Path (Join-Path $FfmpegBin 'ffmpeg.exe'))) {
    # 退化到随包目录。
    $FfmpegBin = Join-Path $ProjRoot 'ffmpeg\bin'
}
# 把路径里的反斜杠换成正斜杠，避免 Properties 转义（这里声明成函数，避免管道/表达式歧义）。
function ConvertTo-Fwd([string]$p) {
    # -replace 返回替换后的字符串。
    return ($p -replace '\\', '/')
}
# 逐个算出最终值，先赋值再拼文本，逻辑最清晰也最不容易出错。
$CfgRoot = ConvertTo-Fwd $ProjRoot
# ffmpeg 目录。
$CfgFfmpeg = ConvertTo-Fwd $FfmpegBin
# 上传目录（jsp-mvc/uploads）。
$CfgUpload = ConvertTo-Fwd (Join-Path $Root 'uploads')
# 输出目录（jsp-mvc/output）。
$CfgOutput = ConvertTo-Fwd (Join-Path $Root 'output')
# 配置文件内容：每行一个 key=value，注释行以 # 开头（Properties 规范）。
$CfgText = @"
# 徐某 ASCII 网页版运行配置（build.ps1 自动生成，勿手改）
# project.root：项目根目录，用于解析相对路径与默认白名单
project.root=$CfgRoot
# ffmpeg.dir：ffmpeg/ffprobe 所在目录（探测与导出都从这里找）
ffmpeg.dir=$CfgFfmpeg
# upload.dir：网页上传文件的保存目录
upload.dir=$CfgUpload
# output.dir：导出产物目录（下载接口只允许读这里）
output.dir=$CfgOutput
# allow.dirs：只读白名单，分号分隔；留空表示只用默认（项目根/上传/输出/shared）
allow.dirs=
"@
# 写文件（UTF-8 无 BOM，Java 的 Properties 读取对 BOM 敏感）。
[System.IO.File]::WriteAllText($CfgPath, $CfgText, (New-Object System.Text.UTF8Encoding($false)))
# 顺手确保上传/输出目录存在，方便用户直接往里放测试文件。
New-Item -ItemType Directory -Force (Join-Path $Root 'uploads') | Out-Null
New-Item -ItemType Directory -Force (Join-Path $Root 'output') | Out-Null

# 可选：把 ffmpeg 复制进 WAR（用于“目标机器零依赖”场景）。
if ($BundleFfmpeg) {
    Write-Step "复制 ffmpeg 到 WEB-INF/ffmpeg/bin（WAR 会变大）"
    # 目标目录。
    $DestFf = Join-Path $WebApp 'WEB-INF\ffmpeg\bin'
    # 建目录。
    New-Item -ItemType Directory -Force $DestFf | Out-Null
    # 只复制 ffmpeg.exe 与 ffprobe.exe（ffplay 网页端用不到）。
    Copy-Item (Join-Path $FfmpegBin 'ffmpeg.exe') $DestFf -Force
    Copy-Item (Join-Path $FfmpegBin 'ffprobe.exe') $DestFf -Force
}

# ---------------------------------------------------------------------------
# 4. 打 WAR
# ---------------------------------------------------------------------------
Write-Step "打包 dist/xu-ascii.war"
# 已存在的 WAR 先删除，jar 不会自动覆盖。
$War = Join-Path $Dist 'xu-ascii.war'
if (Test-Path $War) { Remove-Item $War -Force }
# -C 指定工作目录，"." 表示把 exploded 目录内容打到包根（WAR 结构要求）。
& $Jar --create --file $War -C $WebApp .
# 检查退出码。
if ($LASTEXITCODE -ne 0) {
    throw "jar 打包失败（退出码 $LASTEXITCODE）"
}
# 报告大小。
$WarSize = [math]::Round((Get-Item $War).Length / 1MB, 2)
Write-Step ("WAR 生成成功：" + $War + "（" + $WarSize + " MB）")

# ---------------------------------------------------------------------------
# 5. 部署到内嵌 Tomcat（可选）
# ---------------------------------------------------------------------------
if ($Deploy) {
    Write-Step "部署到 runtime/tomcat/webapps/ROOT"
    # 目标目录。
    $RootApp = Join-Path $Tomcat 'webapps\ROOT'
    # 删除 Tomcat 自带的 ROOT（它只是欢迎页，占着上下文会冲突）。
    if (Test-Path $RootApp) { Remove-Item $RootApp -Recurse -Force }
    # 复制 exploded 目录。
    Copy-Item $WebApp $RootApp -Recurse -Force
    # 顺手清掉 Tomcat 自带示例应用，减少无意义的上下文与端口占用。
    foreach ($Sample in @('docs', 'examples', 'host-manager', 'manager')) {
        # 示例目录路径。
        $p = Join-Path $Tomcat ('webapps\' + $Sample)
        # 存在就删。
        if (Test-Path $p) { Remove-Item $p -Recurse -Force }
    }
    Write-Step "部署完成：http://127.0.0.1:17324/"
}

Write-Step "全部完成"
