@echo off
setlocal
chcp 65001 >nul
title Lenovo P8 (TB-8703F / TB-8703N / TB-8703X) LineageOS 22.2 Flasher
pushd "%~dp0"

where powershell >nul 2>nul
if errorlevel 1 (
    echo [ERROR] PowerShell not found. Please run on Windows 10/11.
    pause
    popd
    exit /b 1
)

powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0p8-flash-win.ps1" %*
set "RC=%ERRORLEVEL%"

echo.
if not "%RC%"=="0" (
    echo [p8-flash] Exit code: %RC%. Please check the error message above.
) else (
    echo [p8-flash] Done.
)
pause
popd
exit /b %RC%
