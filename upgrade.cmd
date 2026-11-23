@echo off
setlocal

:: Double-click entry point for upgrade.ps1 -- self-elevates (UAC prompt) since the
:: underlying script needs admin rights to stop/start the OpenClaw Gateway scheduled task.

net session >nul 2>&1
if %errorlevel% == 0 goto :elevated

echo Requesting administrator rights...
powershell -NoProfile -Command "Start-Process cmd -ArgumentList '/c \"%~f0\"' -Verb RunAs"
exit /b

:elevated
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0upgrade.ps1"
echo.
echo ============================================
echo  Done. Close this window when you're ready.
echo ============================================
pause >nul
