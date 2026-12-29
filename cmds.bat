@echo off
rem Opens cmds. The app gets its own hidden console: with plain "start", closing this window could kill it while it was still opening.
set "CMDS_APP=%~dp0launcher.ps1"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -WindowStyle Hidden -ArgumentList ('-NoProfile -STA -ExecutionPolicy Bypass -File \"' + $env:CMDS_APP + '\"')"
