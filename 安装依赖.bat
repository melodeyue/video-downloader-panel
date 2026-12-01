@echo off
chcp 65001 >nul
pushd "%~dp0"
title 视频下载面板 - 安装依赖
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0InstallDeps.ps1" %*
popd
exit /b 0
