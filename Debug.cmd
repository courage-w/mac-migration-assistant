@echo off
cd /d "%~dp0"
echo Running Mac Migration Assistant in diagnostic mode...
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0MacMigrationAssistant.ps1" > "%~dp0debug-output.txt" 2>&1
echo Exit code %ERRORLEVEL% >> "%~dp0debug-output.txt"
copy /y "%LOCALAPPDATA%\MacMigrationAssistant\app.log" "%~dp0app-log-copy.txt" >nul 2>&1
