@echo off
setlocal
set "KIT=%~dp0"
if not exist "%KIT%installer\Installer.ps1" (
  echo Installer component missing: %KIT%installer\Installer.ps1
  pause
  exit /b 2
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%KIT%installer\Installer.ps1" %*
set "CODE=%ERRORLEVEL%"
if not "%CODE%"=="0" pause
exit /b %CODE%
