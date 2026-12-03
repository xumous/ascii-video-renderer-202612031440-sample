@echo off
rem 徐某 ASCII 视频工坊 · C# WinForms 版一键构建
rem 需要：.NET 10 SDK；无需额外安装 FFmpeg（已内嵌压缩副本）
cd /d %~dp0
dotnet publish src\XyxAscii.csproj -c Release -r win-x64 --self-contained true ^
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true ^
  -p:EnableCompressionInSingleFile=true -p:DebugType=None -o publish\App
dotnet publish src\XyxAscii.csproj -c Release -r win-x64 --self-contained true ^
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true ^
  -p:EnableCompressionInSingleFile=true -p:DebugType=None ^
  -p:ApplicationIcon=App2.ico -p:AssemblyName=XyxAsciiApp2 -o publish\App2
if not exist ..\..\dist\05_csharp_winforms mkdir ..\..\dist\05_csharp_winforms
copy /y publish\App\XyxAscii.exe ..\..\dist\05_csharp_winforms\XyxAscii_csharp_App.exe
copy /y publish\App2\XyxAsciiApp2.exe ..\..\dist\05_csharp_winforms\XyxAscii_csharp_App2.exe
echo 完成：dist\05_csharp_winforms
pause
