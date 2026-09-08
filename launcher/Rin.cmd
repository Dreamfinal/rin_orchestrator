@echo off
rem Rin Control Panel - portable launcher.
setlocal
set "RIN_DIR=%~dp0.."
start "" powershell -NoProfile -ExecutionPolicy Bypass -Sta -WindowStyle Hidden -File "%RIN_DIR%\rin-panel.ps1"
