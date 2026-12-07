@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0record-gamepad.ps1" %*
pause
