@echo off
REM Houseguest, Windows side. See houseguest.ps1 (or "houseguest help").
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0houseguest.ps1" %*
exit /b %ERRORLEVEL%
