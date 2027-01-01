@echo off
rem Remove the installed helper and its launch shortcuts.
setlocal
set "VRAMWATCH_UNINSTALL_CMD=%~f0"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "$ErrorActionPreference='Stop'; $source=[IO.File]::ReadAllText($env:VRAMWATCH_UNINSTALL_CMD); $body=($source -split '\r?\n# POWERSHELL BODY\r?\n',2)[1]; & ([scriptblock]::Create($body))"
if errorlevel 1 (
    pause
    exit /b 1
)
exit /b 0
# POWERSHELL BODY
$ErrorActionPreference = 'Stop'
$folder = Join-Path $env:LOCALAPPDATA 'PUBG-VRAMWatch'
$installed = Join-Path $folder 'PUBG-VRAMWatch.ps1'
$desktop = [Environment]::GetFolderPath('DesktopDirectory')
$desktopLink = if ($desktop) { Join-Path $desktop 'PUBG VRAMWatch.lnk' }
if ($desktop) {
    $exe = Join-Path $desktop 'PUBG-VRAMWatch.exe'
    $item = Get-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue
    if ($item -and -not $item.PSIsContainer -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        $item.VersionInfo.ProductName -eq 'PUBG VRAMWatch') {
        Remove-Item -LiteralPath $exe -ErrorAction Stop
    }
}
$pathPattern = '(?i)(?:^|\s)-File\s+' + [regex]::Escape(([string][char]34 + $installed + [char]34)) + '(?:\s|$)'
$directory = Get-Item -LiteralPath $folder -Force -ErrorAction SilentlyContinue
if ($directory -and (-not $directory.PSIsContainer -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
    throw 'Unexpected installation directory. No files were removed.'
}

$task = Get-ScheduledTask -TaskName 'PUBG VRAM Guardian' -TaskPath '\' -ErrorAction SilentlyContinue
if ($task -and @($task.Actions).Count -eq 1 -and $task.Actions[0].Arguments -match $pathPattern) {
    if ($task.State -eq 'Running') { Stop-ScheduledTask -InputObject $task }
    Unregister-ScheduledTask -InputObject $task -Confirm:$false
}

if ($directory) {
    $running = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'"
    foreach ($process in $running) {
        if ($process.CommandLine -match $pathPattern) {
            Stop-Process -Id $process.ProcessId -ErrorAction Stop
        }
    }
}

$links = @()
if ($desktopLink -and (Test-Path -LiteralPath $desktopLink -PathType Leaf)) { $links += $desktopLink }
if ($directory) {
    $links += @(Get-ChildItem -LiteralPath $folder -Filter 'PUBG VRAMWatch*.lnk' -File |
        Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        Select-Object -ExpandProperty FullName)
}
if ($links.Count) {
    $shell = New-Object -ComObject WScript.Shell
    foreach ($link in $links) {
        if ((Get-Item -LiteralPath $link -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        if ($shell.CreateShortcut($link).Arguments -match $pathPattern) { Remove-Item -LiteralPath $link -ErrorAction Stop }
    }
}
if ($directory) {
    $expected = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'PUBG-VRAMWatch'))
    if ($directory.FullName -ne $expected) { throw 'Unexpected installation path.' }
    $logPath = Join-Path $expected 'Log'
    $logDir = Get-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
    if ($logDir) {
        if (-not $logDir.PSIsContainer -or ($logDir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Unexpected Log directory.'
        }
        [IO.Directory]::Delete($logPath, $true)
    }
}
if (Test-Path -LiteralPath $installed -PathType Leaf) { Remove-Item -LiteralPath $installed -ErrorAction Stop }
$installedIcon = Join-Path $folder 'VRAMWatch-GPU.ico'
if (Test-Path -LiteralPath $installedIcon -PathType Leaf) { Remove-Item -LiteralPath $installedIcon -ErrorAction Stop }
if ($directory -and -not (Get-ChildItem -LiteralPath $folder -Force | Select-Object -First 1)) {
    [IO.Directory]::Delete($folder)
}
Write-Host 'PUBG VRAMWatch uninstall complete.'
