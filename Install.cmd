@echo off
setlocal
set "VRAMWATCH_EXE=%~dp0PUBG-VRAMWatch.exe"
if not exist "%VRAMWATCH_EXE%" (
    echo Put Install.cmd next to PUBG-VRAMWatch.exe.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "$ErrorActionPreference='Stop'; $desktop=[Environment]::GetFolderPath('DesktopDirectory'); if (-not $desktop) { throw 'Desktop folder was not found.' }; $target=Join-Path $desktop 'PUBG-VRAMWatch.exe'; if ($target -ne $env:VRAMWATCH_EXE) { $existing=Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue; if ($existing -and ($existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $existing.VersionInfo.ProductName -ne 'PUBG VRAMWatch')) { throw 'A different file already uses the desktop name.' }; Copy-Item -LiteralPath $env:VRAMWATCH_EXE -Destination $target -Force }"
if errorlevel 1 (
    pause
    exit /b 1
)
