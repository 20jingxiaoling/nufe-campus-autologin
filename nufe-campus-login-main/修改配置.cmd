@echo off
set "ROOT=%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%ROOT%app\ConfigGui.ps1" -InstallDir "%LOCALAPPDATA%\NufeCampusLogin" -CreateStartup -StartMonitorAfterSave
pause
