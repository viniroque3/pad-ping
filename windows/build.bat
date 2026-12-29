@echo off
setlocal
pip install -r requirements.txt pyinstaller
pyinstaller --noconsole --onefile --name PadPing --icon ..\assets\icon.ico padping_win.py
echo Built dist\PadPing.exe
