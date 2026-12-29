@echo off
rem Run portable observation without restarting PUBG.
setlocal
set "PUBG_VRAMWATCH_SCRIPT=%~dp0PUBG-VRAMWatch.ps1"
if not exist "%PUBG_VRAMWATCH_SCRIPT%" (
    echo PUBG-VRAMWatch.ps1 was not found.
    echo Place this launcher and PUBG-VRAMWatch.ps1 in the same folder.
    pause
    exit /b 1
)

start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy RemoteSigned -Command "try { Unblock-File -LiteralPath $env:PUBG_VRAMWATCH_SCRIPT -ErrorAction Stop; & $env:PUBG_VRAMWATCH_SCRIPT -Observe -ConsoleDiagnostics -Portable } catch { Add-Type -AssemblyName System.Windows.Forms; [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'PUBG VRAMWatch') }"
