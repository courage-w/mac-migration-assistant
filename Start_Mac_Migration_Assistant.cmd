@echo off
rem Opens Mac Migration Assistant without a console window.
start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0MacMigrationAssistant.ps1"
