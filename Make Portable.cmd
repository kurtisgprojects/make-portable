@echo off
rem Make Portable - opens the window.
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "%~dp0src\Gui.ps1"
