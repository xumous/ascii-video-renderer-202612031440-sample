@echo off
rem 徐某 ASCII 视频工坊 · Python/Tkinter 版一键构建（Windows）
rem 需要：Python 3.14（带 tkinter）、7-Zip、MinGW gcc/windres（仅打包单文件用）
cd /d %~dp0
if not exist .venv314 py -3.14 -m venv .venv314
call .venv314\Scripts\python.exe -m pip install numpy pillow pyinstaller -i https://pypi.tuna.tsinghua.edu.cn/simple
.venv314\Scripts\pyinstaller.exe --noconfirm --windowed --name XyxAscii --icon assets\App.ico --distpath dist --workpath build src\main.py
if exist payload rmdir /s /q payload
mkdir payload
xcopy /e /i /y dist\XyxAscii\* payload\
copy /y C:\ffmpeg\bin\ffmpeg.exe payload\
copy /y C:\ffmpeg\bin\ffplay.exe payload\
if not exist ..\..\dist\01_python_tk mkdir ..\..\dist\01_python_tk
python ..\..\tools\make_sfx.py payload XyxAscii_python_runtime "XyxAscii.exe" "" ..\..\App.ico ..\..\dist\01_python_tk\XyxAscii_python_App.exe
python ..\..\tools\make_sfx.py payload XyxAscii_python_runtime "XyxAscii.exe" "" ..\..\App2.ico ..\..\dist\01_python_tk\XyxAscii_python_App2.exe
echo 完成：dist\01_python_tk
pause
