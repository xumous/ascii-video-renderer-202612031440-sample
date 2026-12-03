@echo off
rem 徐某 ASCII 视频工坊 · Node + Vue 网页版一键构建（服务端与 JS 版共用，前端为本地 vue.global.prod.js）
rem 需要：Node.js 22、7-Zip、MinGW gcc/windres、FFmpeg
cd /d %~dp0
if exist payload rmdir /s /q payload
mkdir payload
xcopy /e /i /y src payload\src\
xcopy /e /i /y public-vue payload\public-vue\
copy /y "C:\Users\Master Xu\.workbuddy\binaries\node\versions\22.22.2-6\node.exe" payload\
copy /y C:\ffmpeg\bin\ffmpeg.exe payload\
copy /y C:\ffmpeg\bin\ffplay.exe payload\
if not exist ..\..\dist\08_node_web_vue mkdir ..\..\dist\08_node_web_vue
python ..\..\tools\make_sfx.py payload XyxAscii_vue_runtime "node.exe" "src\server.js" ..\..\App.ico ..\..\dist\08_node_web_vue\XyxAscii_vue_App.exe
python ..\..\tools\make_sfx.py payload XyxAscii_vue_runtime "node.exe" "src\server.js" ..\..\App2.ico ..\..\dist\08_node_web_vue\XyxAscii_vue_App2.exe
echo 完成：dist\08_node_web_vue（默认端口 18764，绑定 0.0.0.0）
pause
