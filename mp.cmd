@echo off
rem Make Portable command line. Run "mp help".
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\mp.ps1" %*
