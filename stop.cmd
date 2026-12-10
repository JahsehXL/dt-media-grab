@echo off
chcp 65001 >nul 2>nul
setlocal
cd /d "%~dp0"

rem ============================================================
rem  双击我 = 停止抓取并还原系统代理
rem  已经在下完的视频不受影响，会继续下完
rem ============================================================

set "PWSH="
where pwsh.exe >nul 2>nul && set "PWSH=pwsh"
if not defined PWSH if exist "%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe" set "PWSH=%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe"

if not defined PWSH (
    echo   [需要 PowerShell 7]  winget install --id Microsoft.PowerShell -e
    pause
    exit /b 1
)

"%PWSH%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0start.ps1" -Stop

echo.
pause
endlocal