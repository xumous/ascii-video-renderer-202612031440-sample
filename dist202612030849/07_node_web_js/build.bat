@echo off
rem 徐某 ASCII 视频工坊 · Node 网页版（JS / Vue）一键构建
rem 需要：Node.js 22（自带 node.exe 可一起打包）、7-Zip、MinGW gcc/windres、FFmpeg
cd /d %~dp0
if exist payload rmdir /s /q payload
mkdir payload
xcopy /e /i /y src payload\src\
xcopy /e /i /y public payload\public\
copy /y "C:\Users\Master Xu\.workbuddy\binaries\node\versions\22.22.2-6\node.exe" payload\
copy /y C:\ffmpeg\bin\ffmpeg.exe payload\
copy /y C:\ffmpeg\bin\ffplay.exe payload\
if not exist ..\..\dist\07_node_web_js mkdir ..\..\dist\07_node_web_js
python ..\..\tools\make_sfx.py payload XyxAscii_node_runtime "node.exe" "src\server.js" ..\..\App.ico ..\..\dist\07_node_web_js\XyxAscii_node_App.exe
python ..\..\tools\make_sfx.py payload XyxAscii_node_runtime "node.exe" "src\server.js" ..\..\App2.ico ..\..\dist\07_node_web_js\XyxAscii_node_App2.exe
echo 完成：dist\07_node_web_js（默认端口 18763，绑定 0.0.0.0）
pause
