@echo off
rem Migration Assistant: back up this PC, or restore a backup onto it.
rem The window stays open at the end so any error stays readable.
cd /d "%~dp0"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0migrate.ps1" %*
echo.
pause
