@echo off
rem serve.cmd: runs serve.ps1 without changing the PowerShell execution policy. Arguments pass through (a bare -- works here).
setlocal
set "ARGS= %*"
set "ARGS=%ARGS: -- = --- %"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0serve.ps1" %ARGS%
exit /b %ERRORLEVEL%
