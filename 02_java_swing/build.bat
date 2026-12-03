@echo off
rem 徐某 ASCII 视频工坊 · Java/Swing 版一键构建
rem 需要：JDK 17（jlink）、7-Zip、MinGW gcc/windres
cd /d %~dp0
set JDK=C:\Users\Master Xu\.jdks\corretto-17.0.16
if not exist build\classes mkdir build\classes
"%JDK%\bin\javac.exe" -encoding UTF-8 -d build\classes src\*.java
"%JDK%\bin\jar.exe" --create --file build\app.jar --main-class Main -C build\classes .
if exist dist_build rmdir /s /q dist_build
mkdir dist_build
"%JDK%\bin\jlink.exe" --add-modules java.desktop --strip-debug --no-header-files --no-man-pages --compress=2 --output dist_build\jre
copy /y build\app.jar dist_build\
copy /y C:\ffmpeg\bin\ffmpeg.exe dist_build\
copy /y C:\ffmpeg\bin\ffplay.exe dist_build\
if not exist ..\..\dist\02_java_swing mkdir ..\..\dist\02_java_swing
python ..\..\tools\make_sfx.py dist_build XyxAscii_java_runtime "jre\bin\javaw.exe" "-jar app.jar" ..\..\App.ico ..\..\dist\02_java_swing\XyxAscii_java_App.exe
python ..\..\tools\make_sfx.py dist_build XyxAscii_java_runtime "jre\bin\javaw.exe" "-jar app.jar" ..\..\App2.ico ..\..\dist\02_java_swing\XyxAscii_java_App2.exe
echo 完成：dist\02_java_swing
pause
