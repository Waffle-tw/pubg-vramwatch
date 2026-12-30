@echo off
rem Install VRAMWatch for the current user.
setlocal
set "PUBG_VRAMWATCH_SOURCE=%~dp0PUBG-VRAMWatch.ps1"
if not exist "%PUBG_VRAMWATCH_SOURCE%" (
    echo Put Install.cmd and PUBG-VRAMWatch.ps1 in the same folder.
    pause
    exit /b 1
)

"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy RemoteSigned -Command "$ErrorActionPreference='Stop'; $folder=Join-Path $env:LOCALAPPDATA 'PUBG-VRAMWatch'; $desktop=[Environment]::GetFolderPath('DesktopDirectory'); if(-not $desktop -or -not (Test-Path -LiteralPath $desktop -PathType Container)){throw 'Desktop folder was not found.'}; New-Item -ItemType Directory -Path $folder -Force | Out-Null; $installed=Join-Path $folder 'PUBG-VRAMWatch.ps1'; if([IO.Path]::GetFullPath($env:PUBG_VRAMWATCH_SOURCE) -ne [IO.Path]::GetFullPath($installed)){Copy-Item -LiteralPath $env:PUBG_VRAMWATCH_SOURCE -Destination $installed -Force}; $iconSource=Join-Path (Split-Path -Parent $env:PUBG_VRAMWATCH_SOURCE) 'VRAMWatch-GPU.ico'; $iconDestination=Join-Path $folder 'VRAMWatch-GPU.ico'; if((Test-Path -LiteralPath $iconSource -PathType Leaf) -and $iconSource -ne $iconDestination){Copy-Item -LiteralPath $iconSource -Destination $iconDestination -Force}; Unblock-File -LiteralPath $installed; $normal=& $installed -CreateShortcut; $debug=& $installed -CreateShortcut -Observe; $desktopLink=Join-Path $desktop 'PUBG VRAMWatch.lnk'; if(Test-Path -LiteralPath $desktopLink){$shell=New-Object -ComObject WScript.Shell; $existing=$shell.CreateShortcut($desktopLink); if(-not $existing.Arguments.Contains(([string][char]34 + $installed + [char]34))){throw 'A different shortcut already uses the desktop name PUBG VRAMWatch.'}}; Move-Item -LiteralPath $normal -Destination $desktopLink -Force; Write-Host ('Desktop shortcut: '+$desktopLink); Write-Host ('Observation shortcut: '+$debug)"
if errorlevel 1 pause
