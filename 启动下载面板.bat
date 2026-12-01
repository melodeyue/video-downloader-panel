@echo off
chcp 65001 >nul
pushd "%~dp0"
start "" powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0Downloader.ps1"
popd
exit /b 0
