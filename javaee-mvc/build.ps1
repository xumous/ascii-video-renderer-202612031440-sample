# =====================================================================
# 徐某 ASCII 字符视频渲染器 · Java EE Servlet 版 —— 一键构建脚本
#
# 作用：
#   1. 用 JDK 19 的 javac 编译 src/xu/web/*.java（只依赖 Tomcat 自带的 servlet-api.jar）；
#   2. 把 web/ 下的模板、样式、脚本与编译产物组装成 exploded webapp；
#   3. 生成 dist/xu-ascii-javaee.war；
#   4. 部署到 runtime/tomcat/webapps/xu（exploded 目录，启动即可访问）；
#   5. 自检：全项目不得出现 .jsp 文件、atlas 图集数据长度必须正确。
#
# 用法（在 javaee-mvc 目录或任意位置执行）：
#   powershell -ExecutionPolicy Bypass -File .\build.ps1
# =====================================================================

$ErrorActionPreference = 'Stop'

# 项目根目录（脚本所在目录），所有相对路径都以它为基准
$root = $PSScriptRoot

# 指定的 JDK 19（环境里没有 JAVA_HOME 也能构建）
$jdk = 'C:\Java2025\jdk-19.0.2'
$javac = Join-Path $jdk 'bin\javac.exe'
$jar = Join-Path $jdk 'bin\jar.exe'

# Tomcat 目录与 servlet-api.jar（编译期唯一依赖）
$tomcat = Join-Path $root 'runtime\tomcat'
$servletApi = Join-Path $tomcat 'lib\servlet-api.jar'

Write-Host '[1/6] 检查构建环境…' -ForegroundColor Cyan

# javac 必须存在，否则后面编译会以非常难懂的方式失败
if (-not (Test-Path $javac)) {
    throw "未找到 javac：$javac（请确认 JDK 19 安装在 C:\Java2025\jdk-19.0.2）"
}

# servlet-api.jar 必须存在；没有它就说明 Tomcat 还没下载/解压
if (-not (Test-Path $servletApi)) {
    throw "未找到 servlet-api.jar：$servletApi（请先把 Tomcat 9 解压到 javaee-mvc/runtime/tomcat）"
}

Write-Host ('      JDK  ：' + (& $javac -version 2>&1))
Write-Host ('      Tomcat servlet-api：' + $servletApi)

# 构建目录：全部产物都放这里，dist 只留最终 WAR
$build = Join-Path $root 'build'
$classes = Join-Path $build 'classes'
$webapp = Join-Path $build 'webapp'
$dist = Join-Path $root 'dist'

# 每次构建都清理旧产物，避免删掉的类残留在 WAR 里
if (Test-Path $build) { Remove-Item $build -Recurse -Force }
New-Item -ItemType Directory -Force -Path $classes, $webapp, $dist | Out-Null

Write-Host '[2/6] 收集源码并编译…' -ForegroundColor Cyan

# 递归收集所有 .java（当前只有 src/xu/web 一个包，但脚本不写死目录）
$sources = Get-ChildItem -Path (Join-Path $root 'src') -Recurse -Filter *.java -File | ForEach-Object { $_.FullName }

# 一个源文件都没有说明目录结构被破坏
if (-not $sources -or $sources.Count -eq 0) {
    throw 'src 目录下没有找到任何 .java 文件'
}

# 把文件清单写入临时文件：命令行太长时 Windows 有 32K 限制，用 @文件 最稳
$srcList = Join-Path $build 'sources.txt'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllLines($srcList, $sources, $utf8NoBom)

# -encoding UTF-8：源码里有大量中文注释；-d classes：输出 class 文件
& $javac -encoding UTF-8 -d $classes -cp $servletApi "@$srcList"
if ($LASTEXITCODE -ne 0) {
    throw "javac 编译失败（退出码 $LASTEXITCODE）"
}
Write-Host ('      编译成功：' + $sources.Count + ' 个源文件')

Write-Host '[3/6] 组装 exploded webapp…' -ForegroundColor Cyan

# 复制 web/ 下的模板、静态资源与 WEB-INF/web.xml
Copy-Item -Path (Join-Path $root 'web\*') -Destination $webapp -Recurse -Force

# 创建 WEB-INF/classes 并放入编译产物（Servlet 容器从这里加载类）
$webInfClasses = Join-Path $webapp 'WEB-INF\classes'
New-Item -ItemType Directory -Force -Path $webInfClasses | Out-Null
Copy-Item -Path (Join-Path $classes '*') -Destination $webInfClasses -Recurse -Force

Write-Host '[4/6] 打包 WAR…' -ForegroundColor Cyan

# jar --create 生成标准 WAR（本质就是 zip，扩展名不同而已）
$war = Join-Path $dist 'xu-ascii-javaee.war'
if (Test-Path $war) { Remove-Item $war -Force }
& $jar --create --file $war -C $webapp .
if ($LASTEXITCODE -ne 0) {
    throw "WAR 打包失败（退出码 $LASTEXITCODE）"
}
Write-Host ('      WAR：' + $war + '（' + [math]::Round((Get-Item $war).Length / 1KB, 1) + ' KB）')

Write-Host '[5/6] 部署到 runtime/tomcat/webapps/xu（exploded）…' -ForegroundColor Cyan

# 删除 Tomcat 自带的示例/管理应用：它们含有大量 .jsp，本版本要求整个工程目录内没有 .jsp。
# 同时也能减少 Tomcat 启动时的无谓部署，提升启动速度。
$builtinApps = @('ROOT', 'docs', 'examples', 'manager', 'host-manager')
foreach ($app in $builtinApps) {
    $p = Join-Path $tomcat ('webapps\' + $app)
    if (Test-Path $p) { Remove-Item $p -Recurse -Force -ErrorAction SilentlyContinue }
}

# Tomcat 的部署目录：context path 就是 /xu
$deploy = Join-Path $tomcat 'webapps\xu'
if (Test-Path $deploy) { Remove-Item $deploy -Recurse -Force }
Copy-Item -Path $webapp -Destination $deploy -Recurse -Force

# 同时清掉旧的 work 缓存，避免 Tomcat 用旧 class
$workXu = Join-Path $tomcat 'work\Catalina\localhost\xu'
if (Test-Path $workXu) { Remove-Item $workXu -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host ('      已部署：' + $deploy)

Write-Host '[6/6] 自检…' -ForegroundColor Cyan

# 全项目禁止 .jsp：本版本要求纯 Servlet + 模板渲染。
# 扫描范围排除 build（构建中间产物），其余目录（含部署后的 webapp）都必须没有 .jsp。
$jspFiles = Get-ChildItem -Path $root -Recurse -Filter *.jsp -File -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -notlike (Join-Path $build '*') }
if ($jspFiles) {
    throw ('发现 JSP 文件（本版本禁止使用 JSP）：' + ($jspFiles.FullName -join ', '))
}
Write-Host '      ✓ 全项目（源码 + 部署目录）无 .jsp 文件'

# 图集必须与 shared/atlas_base64.txt 一致（3391 字节 → base64 长度 4524）
$atlasSource = Join-Path $root 'src\xu\web\AtlasData.java'
$atlasText = Get-Content -Path $atlasSource -Raw -Encoding UTF8
$quoted = [regex]::Matches($atlasText, '"([A-Za-z0-9+/=]{8,})"')
if ($quoted.Count -eq 0) {
    throw 'AtlasData.java 里没有找到 base64 图集数据'
}
$base64 = ($quoted | ForEach-Object { $_.Groups[1].Value }) -join ''
$atlasBytes = [Convert]::FromBase64String($base64)
if ($atlasBytes.Length -ne 3391) {
    throw ('图集长度错误：' + $atlasBytes.Length + ' 字节，应为 3391')
}
Write-Host ('      ✓ 图集数据长度正确：' + $atlasBytes.Length + ' 字节')

# 输出目录 / 上传目录提前建好，首页可以直接用
New-Item -ItemType Directory -Force -Path (Join-Path $root 'output'), (Join-Path $root 'uploads') | Out-Null

Write-Host ''
Write-Host '构建完成。启动方式：' -ForegroundColor Green
Write-Host '  powershell -ExecutionPolicy Bypass -File .\start.ps1'
Write-Host '  然后访问 http://127.0.0.1:17325/xu/'
Write-Host ''
