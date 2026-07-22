@echo off
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ClaudeWatchdog.ps1" -StartHidden
pause
