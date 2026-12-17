@echo off
chcp 65001 >nul
setlocal
set "ROOT=%~dp0..\.."
for %%I in ("%ROOT%") do set "ROOT=%%~fI"
cd /d "%ROOT%"

if exist "%ROOT%\dist\YajiMeeting\YajiMeeting.exe" (
    start "" "%ROOT%\dist\YajiMeeting\YajiMeeting.exe"
    exit /b 0
)

if not exist "%ROOT%\.venv\Scripts\python.exe" (
    echo [伢记] 尚未初始化环境，请先在 PowerShell 中运行：
    echo   .\scripts\windows\setup.ps1
    pause
    exit /b 1
)

set PYTHONUTF8=1
set PYTHONIOENCODING=utf-8
echo [伢记] 正在启动本地服务 http://127.0.0.1:8000 ...
start "" http://127.0.0.1:8000
"%ROOT%\.venv\Scripts\python.exe" -m uvicorn app.main:app --host 0.0.0.0 --port 8000
