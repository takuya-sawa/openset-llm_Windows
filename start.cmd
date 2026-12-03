@echo off
rem start.cmd: runs start.ps1 without changing the PowerShell execution policy. Arguments pass through (a bare -- works here).
setlocal
set "ARGS= %*"
set "ARGS=%ARGS: -- = --- %"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start.ps1" %ARGS%
exit /b %ERRORLEVEL%
