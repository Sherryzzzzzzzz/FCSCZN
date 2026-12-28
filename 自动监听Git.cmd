@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\git-auto-push.ps1" -Watch %*
set "EXITCODE=%ERRORLEVEL%"
if not "%EXITCODE%"=="0" (
  echo.
  echo [git-push] watch stopped, exit code %EXITCODE%
  pause
)
exit /b %EXITCODE%
