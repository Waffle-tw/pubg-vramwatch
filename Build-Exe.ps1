[CmdletBinding()]
param([switch]$Install, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    throw 'Run this build with Windows PowerShell 5.1.'
}

function New-DesktopIcon {
    param([byte[]]$IconBytes, [string]$Path)

    $count = [BitConverter]::ToUInt16($IconBytes, 4)
    $largestOffset = 0
    $largestSize = 0
    for ($index = 0; $index -lt $count; $index++) {
        $entry = 6 + $index * 16
        $width = [int]$IconBytes[$entry]
        if ($width -eq 0) {
            [IO.File]::WriteAllBytes($Path, $IconBytes)
            return
        }
        if ($width -gt $largestSize) {
            $largestSize = $width
            $largestOffset = $entry
        }
    }

    Add-Type -AssemblyName System.Drawing
    $offset = [BitConverter]::ToInt32($IconBytes, $largestOffset + 12)
    $length = [BitConverter]::ToInt32($IconBytes, $largestOffset + 8)
    $frame = [IO.MemoryStream]::new($IconBytes, $offset, $length, $false)
    $png = [IO.MemoryStream]::new()
    $icon = [IO.MemoryStream]::new()
    try {
        $picture = [Drawing.Image]::FromStream($frame)
        try {
            $bitmap = [Drawing.Bitmap]::new(256, 256, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
            try {
                $graphics = [Drawing.Graphics]::FromImage($bitmap)
                try {
                    $graphics.CompositingMode = [Drawing.Drawing2D.CompositingMode]::SourceCopy
                    $graphics.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                    $graphics.PixelOffsetMode = [Drawing.Drawing2D.PixelOffsetMode]::HighQuality
                    $graphics.DrawImage($picture, 0, 0, 256, 256)
                } finally { $graphics.Dispose() }
                $bitmap.Save($png, [Drawing.Imaging.ImageFormat]::Png)
            } finally { $bitmap.Dispose() }
        } finally { $picture.Dispose() }

        $writer = [IO.BinaryWriter]::new($icon)
        try {
            $writer.Write([uint16]0)
            $writer.Write([uint16]1)
            $writer.Write([uint16]($count + 1))
            for ($index = 0; $index -lt $count; $index++) {
                $entry = 6 + $index * 16
                $writer.Write($IconBytes, $entry, 12)
                $writer.Write([uint32]([BitConverter]::ToUInt32($IconBytes, $entry + 12) + 16))
            }
            $writer.Write([uint32]0) # Zero width and height encode a 256x256 icon.
            $writer.Write([uint16]1)
            $writer.Write([uint16]32)
            $writer.Write([uint32]$png.Length)
            $writer.Write([uint32]($IconBytes.Length + 16))
            $dataStart = 6 + $count * 16
            $writer.Write($IconBytes, $dataStart, $IconBytes.Length - $dataStart)
            $writer.Write($png.ToArray())
            [IO.File]::WriteAllBytes($Path, $icon.ToArray())
        } finally { $writer.Dispose() }
    } finally {
        $frame.Dispose()
        $png.Dispose()
        $icon.Dispose()
    }
}

$destination = if ($OutputDirectory) { [IO.Path]::GetFullPath($OutputDirectory) } elseif ($Install) { [Environment]::GetFolderPath('DesktopDirectory') } else { $PSScriptRoot }
if (-not $destination -or -not (Test-Path -LiteralPath $destination -PathType Container)) {
    throw 'The destination folder does not exist.'
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('VRAMWatchBuild-' + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($work)
$iconPath = Join-Path $work 'VRAMWatch.ico'
$built = Join-Path $work 'PUBG-VRAMWatch.exe'
$target = Join-Path $destination 'PUBG-VRAMWatch.exe'
$staged = Join-Path $destination ('.VRAMWatch-' + [guid]::NewGuid() + '.exe')
try {
    $bundled = Join-Path $PSScriptRoot 'PUBG-VRAMWatch.exe'
    if ($Install -and [IO.File]::Exists($bundled)) {
        if ((Get-Item -LiteralPath $bundled).VersionInfo.ProductName -ne 'PUBG VRAMWatch') {
            throw 'The bundled EXE is not identified as PUBG VRAMWatch.'
        }
        [IO.File]::Copy($bundled, $built, $false)
    } else {
        $csc = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'csc.exe'
        $automation = [System.Management.Automation.PowerShell].Assembly.Location
        $source = Join-Path $PSScriptRoot 'PUBG-VRAMWatch.ps1'
        $hostSource = Join-Path $PSScriptRoot 'VRAMWatchHost.cs'
        $script = [IO.File]::ReadAllText($source)
        $icon = [regex]::Match($script, '(?m)^\s*\$iconData = @\x27\r?\n(?<bytes>[\sA-Za-z0-9+/=]+?)\r?\n\x27@')
        if (-not $icon.Success) { throw 'The embedded tray icon could not be found.' }
        New-DesktopIcon -IconBytes ([Convert]::FromBase64String($icon.Groups['bytes'].Value)) -Path $iconPath
        & $csc /nologo /target:winexe /platform:x64 "/out:$built" "/win32icon:$iconPath" "/resource:$source,PUBG-VRAMWatch.ps1" "/reference:$automation" /reference:System.Windows.Forms.dll $hostSource
        if ($LASTEXITCODE -ne 0 -or -not [IO.File]::Exists($built)) { throw 'EXE build failed.' }
    }

    $test = Start-Process -FilePath $built -ArgumentList '--self-test' -PassThru
    if (-not $test.WaitForExit(20000)) {
        $test.Kill()
        $test.WaitForExit()
        throw 'EXE self-test timed out.'
    }
    if ($test.ExitCode -ne 0) { throw 'EXE self-test failed.' }

    if (Test-Path -LiteralPath $target) {
        $existing = Get-Item -LiteralPath $target
        if ($existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $existing.VersionInfo.ProductName -ne 'PUBG VRAMWatch') {
            throw 'A different file already uses the destination name.'
        }
    }
    [IO.File]::Copy($built, $staged, $false)
    if ([IO.File]::Exists($target)) {
        $backup = $staged + '.bak'
        [IO.File]::Replace($staged, $target, $backup)
        [IO.File]::Delete($backup)
    } else {
        [IO.File]::Move($staged, $target)
    }

    if ($Install -and -not $OutputDirectory) {
        $legacyLink = Join-Path $destination 'PUBG VRAMWatch.lnk'
        $legacyScript = Join-Path $env:LOCALAPPDATA 'PUBG-VRAMWatch\PUBG-VRAMWatch.ps1'
        if (Test-Path -LiteralPath $legacyLink -PathType Leaf) {
            $linkItem = Get-Item -LiteralPath $legacyLink -Force
            if (-not ($linkItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                $legacy = (New-Object -ComObject WScript.Shell).CreateShortcut($legacyLink)
                if ($legacy.Arguments.Contains(('"' + $legacyScript + '"'))) {
                    Remove-Item -LiteralPath $legacyLink -Force
                }
            }
        }
    }
    Write-Host $target
} finally {
    [IO.File]::Delete($staged)
    [IO.File]::Delete($built)
    [IO.File]::Delete($iconPath)
    [IO.Directory]::Delete($work)
}
