@echo off
rem DSH Windows Installer - canonical source: https://github.com/AonzOG/deepseek-harness-installer
rem Copyright (c) 2026 ChatFiji. All rights reserved. Proprietary - ChatFiji internal use only.
rem Managed by AonzOG/deepseek-harness-installer.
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
