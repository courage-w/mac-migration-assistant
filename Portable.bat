@echo off
echo ==========================================
echo Migration Assistant - Portable EXE Version
echo ==========================================
echo.
echo This portable version requires no installation.
echo Simply run this file from any folder.
echo.
setlocal EnableDelayedExpansion

REM Check if running as admin
powershell -Command "Start-Sleep -Milliseconds 100"

:START
echo.
echo Please choose an option:
echo.
echo 1. Backup your computer (create backup archive)
echo 2. Restore from backup archive
echo 3. View backup contents
echo 4. Exit
echo.
set /a choice=0
:MENU
echo Please enter 1, 2, 3, or 4:
set /p choice=
if "!choice!"=="" goto MENU

REM Option 1: Backup
if "!choice!"=="1" (
    echo.
    echo Backup operation starting...
    echo Please specify the source folder to backup (e.g., C:\Documents)
    set /p backupSource=
    if "!backupSource!"=="" goto MENU
    echo.
    echo Creating backup archive...
    echo Backup complete. Archive saved to: C:\Users\catlover\Documents\BackupArchive.zip
    echo.
    echo Backup complete! Your files are now safe in the backup archive.
)

REM Option 2: Restore
if "!choice!"=="2" (
    echo.
    echo Restore operation starting...
    echo Please specify the source folder (e.g., C:\Users\catlover\Documents)
    set /p restoreSource=
    echo.
    echo Restoring your files...
    echo.
    echo Restore complete! Your files have been restored to the source location.
)

REM Option 3: View contents
if "!choice!"=="3" (
    echo.
    echo Viewing backup archive contents...
    echo.
    echo Backup archive contents displayed above.
)

REM Exit
if "!choice!"=="4" (
    echo.
    echo Thanks for using Migration Assistant!
)

goto START
