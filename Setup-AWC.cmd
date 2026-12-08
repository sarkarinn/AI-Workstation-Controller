@echo off
rem AWC setup: double-click this file. It runs Setup-AWC.ps1 in Windows PowerShell.
rem Windows marks files from a downloaded ZIP as "from the internet", and by default PowerShell
rem scripts open in Notepad instead of running. This unblocks the AWC files in this folder,
rem then runs setup for this session only (no system setting is changed).
cd /d "%~dp0"
title AWC setup
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-ChildItem -LiteralPath '%~dp0.' -Recurse -File | Unblock-File"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-AWC.ps1" %*
echo.
pause
