@echo off
setlocal
cd /d "%~dp0"

powershell.exe -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0import-camera.ps1" %*
set RC=%ERRORLEVEL%

echo.
if not "%RC%"=="0" echo Exit code: %RC%
pause
endlocal
