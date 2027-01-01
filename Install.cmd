@echo off
setlocal
set "VRAMWATCH_BUILD=%~dp0Build-Exe.ps1"
if not exist "%VRAMWATCH_BUILD%" (
    echo Extract the full VRAMWatch source ZIP before running Install.cmd.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy RemoteSigned -File "%VRAMWATCH_BUILD%" -Install
if errorlevel 1 (
    pause
    exit /b 1
)
