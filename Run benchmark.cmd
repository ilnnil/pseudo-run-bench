@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\run-bench.ps1" %*
set "result=%errorlevel%"
pause
exit /b %result%
