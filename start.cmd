@echo off
chcp 65001 >nul 2>nul
setlocal
cd /d "%~dp0"

rem ============================================================
rem  双击我 = 开始抓取
rem  停止：双击 stop.cmd    带参数：start.cmd -Course math
rem ============================================================

set "PWSH="
where pwsh.exe >nul 2>nul && set "PWSH=pwsh"
if not defined PWSH if exist "%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe" set "PWSH=%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe"

if not defined PWSH (
    echo.
    echo   [需要 PowerShell 7] 当前系统没找到 pwsh.exe
    echo.
    echo   安装方法：以管理员身份打开 PowerShell，执行
    echo       winget install --id Microsoft.PowerShell -e
    echo   或到 https://aka.ms/powershell 下载安装包
    echo.
    pause
    exit /b 1
)

"%PWSH%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0start.ps1" %*

echo.
echo   ---- 本次运行结束，窗口可以关闭 ----
pause
endlocal