# Monitor PUBG VRAM and coordinate post-match Steam restarts.
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Observe,
    [switch]$ListAdapters,
    [switch]$Check,
    [switch]$Trace,
    [switch]$ConsoleDiagnostics,
    [switch]$ObservationLogging,
    [switch]$Portable,
    [switch]$CreateShortcut,
    [switch]$LaunchWithSteam,
    [ValidatePattern('^[a-zA-Z0-9_]+$')]
    [string]$AdapterInstance,
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9 ._()-]*$')]
    [string]$AdapterName,
    [ValidateRange(1, 100)][double]$VramThresholdPercent = 87.5
)

$ErrorActionPreference = 'Stop'
$taskName = 'PUBG VRAM Guardian'
$adapterClass = 'Win32_PerfRawData_GPUPerformanceCounters_GPUAdapterMemory'
$actionCount = [int][bool]$Install + [int][bool]$Uninstall + [int][bool]$ListAdapters +
    [int][bool]$Check + [int][bool]$Trace + [int][bool]$CreateShortcut + [int][bool]$LaunchWithSteam
if ($actionCount -gt 1) { throw 'Choose only one operation.' }
if ($AdapterInstance -and $AdapterName) { throw 'Choose AdapterInstance or AdapterName.' }

if ($Uninstall) {
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($task) {
        if ($task.State -eq 'Running') { Stop-ScheduledTask -InputObject $task }
        Unregister-ScheduledTask -InputObject $task -Confirm:$false
    }
    return
}

if ($Install -or $CreateShortcut) {
    $powershell = Join-Path $PSHOME 'powershell.exe'
    if ($PSVersionTable.PSEdition -ne 'Desktop') {
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $arguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "' + $PSCommandPath + '"'
    if ($Observe) { $arguments += ' -Observe' }
    if ($AdapterInstance) { $arguments += ' -AdapterInstance ' + $AdapterInstance }
    if ($AdapterName) { $arguments += ' -AdapterName "' + $AdapterName + '"' }
    if ($PSBoundParameters.ContainsKey('VramThresholdPercent')) {
        $arguments += ' -VramThresholdPercent ' + $VramThresholdPercent.ToString([Globalization.CultureInfo]::InvariantCulture)
    }
    if ($CreateShortcut) {
        $shortcutName = 'PUBG VRAMWatch.lnk'
        if ($Observe) { $shortcutName = 'PUBG VRAMWatch - 觀察模式.lnk' }
        $shortcutPath = Join-Path $PSScriptRoot $shortcutName
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = $powershell
        $shortcut.Arguments = "$arguments -LaunchWithSteam"
        $shortcut.WorkingDirectory = $PSScriptRoot
        $shortcut.WindowStyle = 7
        $shortcut.Description = 'PUBG VRAMWatch'
        $shortcut.Save()
        Write-Output $shortcutPath
        return
    }

    $account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute $powershell -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $account
    $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($existing -and $existing.State -eq 'Running') { Stop-ScheduledTask -InputObject $existing }
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Start-ScheduledTask -TaskName $taskName
    Write-Output '顯存監控重啟助手已啟動，並已設定登入時執行。'
    return
}

function Get-Game {
    param([switch]$Refresh)
    if (-not $Refresh -and $state.GameProcess) {
        if (-not $state.GameProcess.HasExited) { return $state.GameProcess }
    }
    $state.GameProcess = $null
    $games = @(Get-Process -Name TslGame -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $sessionId -and $_.MainWindowHandle -ne [IntPtr]::Zero })
    if ($games.Count -eq 1) {
        $state.GameProcess = $games[0]
        return $state.GameProcess
    }
}

function Get-DisplayAdapters {
    if (-not ('PubgGuardian.DisplayAdapters' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace PubgGuardian
{
    public static class DisplayAdapters
    {
        private const int AdapterNotFound = unchecked((int)0x887A0002);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct AdapterDescription
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
            public string Name;
            public uint VendorId, DeviceId, SubSystemId, Revision;
            public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
            public uint LuidLow;
            public int LuidHigh;
            public uint Flags;
        }

        public sealed class Adapter
        {
            public string Name { get; set; }
            public string Prefix { get; set; }
            public ulong DedicatedBytes { get; set; }
            public bool IsSoftware { get; set; }
        }

        [DllImport("dxgi.dll")]
        private static extern int CreateDXGIFactory1(ref Guid iid, out IntPtr factory);

        [UnmanagedFunctionPointer(CallingConvention.StdCall)]
        private delegate int EnumAdapters(IntPtr factory, uint index, out IntPtr adapter);

        [UnmanagedFunctionPointer(CallingConvention.StdCall)]
        private delegate int GetDescription(IntPtr adapter, out AdapterDescription description);

        private static IntPtr Method(IntPtr instance, int slot)
        {
            return Marshal.ReadIntPtr(Marshal.ReadIntPtr(instance), slot * IntPtr.Size);
        }

        public static Adapter[] Read()
        {
            var iid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
            IntPtr factory;
            Marshal.ThrowExceptionForHR(CreateDXGIFactory1(ref iid, out factory));
            var result = new List<Adapter>();
            try
            {
                var enumerate = (EnumAdapters)Marshal.GetDelegateForFunctionPointer(Method(factory, 12), typeof(EnumAdapters));
                for (uint index = 0; ; index++)
                {
                    IntPtr adapter;
                    int hr = enumerate(factory, index, out adapter);
                    if (hr == AdapterNotFound) break;
                    Marshal.ThrowExceptionForHR(hr);
                    try
                    {
                        var describe = (GetDescription)Marshal.GetDelegateForFunctionPointer(Method(adapter, 10), typeof(GetDescription));
                        AdapterDescription info;
                        Marshal.ThrowExceptionForHR(describe(adapter, out info));
                        result.Add(new Adapter {
                            Name = info.Name,
                            Prefix = String.Format("luid_0x{0:X8}_0x{1:X8}", unchecked((uint)info.LuidHigh), info.LuidLow),
                            DedicatedBytes = info.DedicatedVideoMemory.ToUInt64(),
                            IsSoftware = (info.Flags & 2) != 0
                        });
                    }
                    finally { Marshal.Release(adapter); }
                }
            }
            finally { Marshal.Release(factory); }
            return result.ToArray();
        }
    }
}
'@
    }
    [PubgGuardian.DisplayAdapters]::Read()
}

function Get-AdapterMemory {
    param([int]$GameId)
    if ($null -eq $script:displayAdapters) {
        $script:displayAdapters = @(Get-DisplayAdapters | Where-Object { -not $_.IsSoftware -and $_.DedicatedBytes -gt 0 })
    }
    $rows = @(Get-CimInstance -ClassName $adapterClass -Property Name,DedicatedUsage,SharedUsage,TotalCommitted -OperationTimeoutSec 5)
    $candidates = @(
        foreach ($adapter in $script:displayAdapters) {
            if ($AdapterName -and $adapter.Name.IndexOf($AdapterName, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            $adapterRows = @($rows | Where-Object {
                $_.Name -like ($adapter.Prefix + '_phys_*') -and (-not $AdapterInstance -or $_.Name -eq $AdapterInstance)
            })
            if ($adapterRows.Count -ne 1 -or $null -eq $adapterRows[0].DedicatedUsage) { continue }
            [pscustomobject]@{
                Name = $adapterRows[0].Name
                Model = $adapter.Name
                Capacity = $adapter.DedicatedBytes
                DedicatedUsage = $adapterRows[0].DedicatedUsage
                SharedUsage = $adapterRows[0].SharedUsage
                TotalCommitted = $adapterRows[0].TotalCommitted
            }
        }
    )
    if ($candidates.Count -eq 1) { return $candidates[0] }
    if ($candidates.Count -lt 2 -or $AdapterName -or $AdapterInstance) { return }

    # Only use process readings to distinguish adapters, not as the trigger.
    if ($GameId -gt 0) {
        if ($script:adapterOwner -ne $GameId) {
            $script:adapterOwner = $GameId
            $script:boundAdapter = $null
            $script:adapterRetryAt = 0L
        }
        if ($script:boundAdapter) {
            return $candidates | Where-Object Name -EQ $script:boundAdapter
        }
        $now = $clock.ElapsedMilliseconds
        if ($now -ge $script:adapterRetryAt) {
            $script:adapterRetryAt = $now + 5000
            $processMemory = @(Get-CimInstance -ClassName Win32_PerfRawData_GPUPerformanceCounters_GPUProcessMemory -Property Name,DedicatedUsage -Filter "Name LIKE 'pid_$($GameId)_%'" -OperationTimeoutSec 3 -ErrorAction SilentlyContinue)
            $used = @($candidates | Where-Object {
                $instance = $_.Name
                @($processMemory | Where-Object { $_.Name -eq "pid_$($GameId)_$instance" -and $_.DedicatedUsage -gt 0 }).Count -gt 0
            })
            if ($used.Count -eq 1) {
                $script:boundAdapter = $used[0].Name
                return $used[0]
            }
        }
    }
}

if ($ListAdapters) {
    $devices = @(Get-DisplayAdapters)
    Get-CimInstance -ClassName $adapterClass -Property Name,DedicatedUsage,SharedUsage |
        Select-Object Name,@{Name='GPU';Expression={
                $instance = $_.Name
                ($devices | Where-Object { $instance -like ($_.Prefix + '_phys_*') } | Select-Object -ExpandProperty Name) -join ', '
            }},
            @{Name='DedicatedGiB';Expression={[math]::Round($_.DedicatedUsage / 1GB, 2)}},
            @{Name='SharedGiB';Expression={[math]::Round($_.SharedUsage / 1GB, 2)}}
    return
}

function Get-MatchLogState {
    param([string]$Path, [hashtable]$Tail)
    $file = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $file) { $Tail.Clear(); return 'Waiting for game log' }

    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $length = $stream.Length
        if ($Tail.Created -ne $file.CreationTimeUtc -or $length -lt $Tail.Offset -or
            ($length - $Tail.Offset) -gt 256KB) {
            $Tail.Created = $file.CreationTimeUtc
            $Tail.Offset = $length
            $Tail.Partial = ''
            $Tail.Phase = 'Waiting for match'
            $Tail.JoinedUtc = $null
            $Tail.ModeAlias = $null
            return $Tail.Phase
        }
        if ($length -eq $Tail.Offset) { return $Tail.Phase }

        $stream.Position = $Tail.Offset
        $reader = New-Object IO.BinaryReader -ArgumentList $stream
        $added = $reader.ReadBytes([int]($length - $Tail.Offset))
        $Tail.Offset = $stream.Position
        $lines = ($Tail.Partial + [Text.Encoding]::ASCII.GetString($added)).Split([char]10)
        $Tail.Partial = $lines[-1]
        if ($Tail.Partial.Length -gt 256KB) {
            $Tail.Partial = ''
            $Tail.Phase = 'Waiting for match'
            $Tail.JoinedUtc = $null
            $Tail.ModeAlias = $null
            return $Tail.Phase
        }
        for ($i = 0; $i -lt $lines.Length - 1; $i++) {
            if ($lines[$i] -match '^\[([0-9.:\-]+)\]\[\s*\d+\]\[[0-9a-f]+\]UTslGameInstance::JoinToDedicatedServer\(\)(?:\s+\[GameModeAliase=([^\]]*)\])?') {
                $eventUtc = [datetime]::MinValue
                if (-not [datetime]::TryParseExact($Matches[1], 'yyyy.MM.dd-HH.mm.ss:fff',
                        [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal,
                        [ref]$eventUtc)) { continue }
                if ($null -ne $Tail.JoinedUtc -and $eventUtc -le $Tail.JoinedUtc) { continue }
                $Tail.JoinedUtc = $eventUtc
                $Tail.ModeAlias = $Matches[2]
                $Tail.Phase = 'In game'
            } elseif ($Tail.Phase -eq 'In game' -and
                $lines[$i] -match '^\[([0-9.:\-]+)\]\[\s*\d+\]\[[0-9a-f]+\]Command not recognized: Stat DumpHitches -stop\s*$') {
                $eventUtc = [datetime]::MinValue
                if (-not [datetime]::TryParseExact($Matches[1], 'yyyy.MM.dd-HH.mm.ss:fff',
                        [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal,
                        [ref]$eventUtc)) { continue }
                if ($eventUtc -ge $Tail.JoinedUtc) { $Tail.Phase = 'Exit logged' }
            }
        }
        return $Tail.Phase
    } finally { $stream.Dispose() }
}

function Clear-OldGuardianLogs {
    param([string]$Directory, [datetime]$NowUtc)
    $root = Get-Item -LiteralPath $Directory
    if ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }

    $cutoff = $NowUtc.AddDays(-14)
    $logs = @(Get-ChildItem -LiteralPath $root.FullName -File -Filter '*.log' |
        Where-Object {
            $_.Name -match '^VRAM-\d{8}-\d{4}(?:-\d+)?\.log$' -and
            -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
        } | Sort-Object -Property LastWriteTimeUtc, Name -Descending)
    $kept = 0
    foreach ($log in $logs) {
        if ($log.LastWriteTimeUtc -ge $cutoff -and $kept -lt 19) {
            $kept++
            continue
        }
        Remove-Item -LiteralPath $log.FullName -ErrorAction SilentlyContinue
    }
}

function Complete-GameDiagnostic {
    param([string]$Reason)
    if (-not $state.DiagnosticOpen) { return }
    Write-Diagnostic 'play_state' 'session_end' @{ reason = $Reason }
    $state.DiagnosticOpen = $false
}

function Enable-DiagnosticLog {
    New-Item -ItemType Directory -Path $observationRoot -Force | Out-Null
    Clear-OldGuardianLogs -Directory $observationRoot -NowUtc ([datetime]::UtcNow)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmm'
    $logPath = Join-Path $observationRoot "VRAM-$stamp.log"
    $sequence = 2
    while (Test-Path -LiteralPath $logPath) {
        $logPath = Join-Path $observationRoot "VRAM-$stamp-$sequence.log"
        $sequence++
    }
    $state.ObservationWriter = [IO.StreamWriter]::new($logPath, $false, [Text.UTF8Encoding]::new($false))
    $state.ObservationWriter.AutoFlush = $true
    $state.ObservationBytes = 0L
    $state.ObservationError = $null
    $state.ObservationLimitReached = $false
    Write-Diagnostic 'assistant' 'start' @{
        observe = [bool]$Observe; threshold_gib = $state.RestartGiB
        adapter = $AdapterInstance; adapter_name = $AdapterName
        gpu_sample = $state.LastMemorySample
    }
}

function Disable-DiagnosticLog {
    if (-not $state.ObservationWriter) { return }
    Write-Diagnostic 'assistant' 'end' @{}
    if ($state.ObservationWriter) {
        $writer = $state.ObservationWriter
        $state.ObservationWriter = $null
        $writer.Dispose()
    }
}

function Write-Diagnostic {
    param(
        [ValidateSet('play_state', 'vram', 'close_gate', 'steam_restart', 'assistant')]
        [string]$Block,
        [string]$Kind,
        [System.Collections.IDictionary]$Data,
        [ValidateSet('info', 'warn', 'error')][string]$Level = 'info'
    )
    if (-not $Trace -and -not $ConsoleDiagnostics -and -not $state.ObservationWriter) { return }
    $labels = @{
        assistant_started = '助手啟動'; start = '開始記錄'; end = '停止記錄'
        session_start = '偵測到 PUBG 開啟'; game_window_gone = 'PUBG 視窗已關閉'
        phase_changed = '助手判定遊戲狀態'; vram_sample = '顯存取樣'
        game_log_read_failed = '無法讀取遊戲日誌，暫停本次離場判定'
        exit_recheck_failed = '離場複查失敗，已取消重啟'
        monitor_error = '監控流程發生例外'
        diagnostic_start_failed = '無法開啟日誌'
        platform_detected = '確認顯存平台'
        restart_status = 'Steam 重啟狀態'
        round_summary = '已記錄逐場顯存'; gpu_query_failed = '顯卡計數器讀取失敗'
        restart_cancelled = '取消重啟'; would_restart = '已達重啟條件（觀察模式）'
    }
    $message = if ($labels.ContainsKey($Kind)) { $labels[$Kind] } else { $Kind.Replace('_',' ') }
    if ($Data.message) { $message += '。' + ([string]$Data.message -replace '[\r\n]+',' ') }
    $details = foreach ($key in ($Data.Keys | Sort-Object)) {
        if ($key -eq 'message') { continue }
        $value = $Data[$key]
        if ($null -eq $value -or $value -is [System.Collections.IDictionary]) { continue }
        if ($key -like '*_bytes') {
            '{0}={1:F2} GiB' -f ($key -replace '_bytes$',''), ([double]$value / 1GB)
        } else {
            '{0}={1}' -f $key, ([string]$value -replace '[\r\n]+',' ')
        }
    }
    $line = '[{0:yyyy-MM-dd HH:mm:ss zzz}] [{1}] [{2}] {3}' -f (Get-Date), $Level.ToUpperInvariant(), $Block, $message
    if ($details) { $line += ' | ' + ($details -join '  ') }
    try { [Console]::WriteLine($line) } catch {}
    if (-not $state.ObservationWriter) { return }
    try {
        $length = $state.ObservationWriter.Encoding.GetByteCount($line + $state.ObservationWriter.NewLine)
        if (($state.ObservationBytes + $length) -gt 5MB) {
            $state.ObservationWriter.Dispose()
            $state.ObservationWriter = $null
            $state.ObservationLimitReached = $true
            return
        }
        $state.ObservationWriter.WriteLine($line)
        $state.ObservationBytes += $length
    } catch {
        $state.ObservationError = $_.Exception.Message
        try { $state.ObservationWriter.Dispose() } catch {}
        $state.ObservationWriter = $null
    }
}

function Set-Status {
    param([string]$Message)
    if ($Trace) { return }
    if ($state.ObservationError) { $Message += ' | Log write failed' }
    elseif ($state.ObservationLimitReached) { $Message += ' | Log size limit reached' }
    $tooltip = "顯存監控重啟助手｜$Message"
    $tray.Text = $tooltip.Substring(0, [Math]::Min(63, $tooltip.Length))
    $statusItem.Text = $Message
}

function Get-SteamPubgState {
    Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam\Apps\578080' -ErrorAction SilentlyContinue
}

function Set-RestartStage {
    param([string]$Stage, [string]$Message, [string]$Result = 'running')
    if (-not $state.RestartAttempt) { return }
    $attempt = $state.RestartAttempt
    $attempt.Stage = $Stage
    $elapsed = $clock.ElapsedMilliseconds - $attempt.StartedMs
    $line = '[PUBG restart #{0}] {1} | {2} | {3:F1}s' -f $attempt.Id, $Result, $Message, ($elapsed / 1000)
    $level = if ($Result -eq 'failed') { 'error' } else { 'info' }
    Write-Diagnostic 'steam_restart' 'restart_status' @{
        attempt_id = $attempt.Id; round = $attempt.Round; stage = $Stage
        result = $Result; attempt_elapsed_ms = $elapsed; message = $Message
    } -Level $level
    if ($Result -ne 'running') {
        $state.LastRestartResult = $line
        $state.RestartAttempt = $null
    }
    Set-Status $line
}

function Start-PubgThroughSteam {
    $state.LaunchError = $true
    if (-not $state.RestartAttempt) { Write-Diagnostic 'steam_restart' 'launch_requested' @{ app_id = 578080 } }
    try { Start-Process 'steam://rungameid/578080' }
    catch {
        if (-not $state.RestartAttempt) {
            Write-Diagnostic 'steam_restart' 'launch_request_failed' @{ message = $_.Exception.Message } -Level error
        }
        Complete-GameDiagnostic 'steam_launch_request_failed'
        throw
    }
    $state.LaunchError = $false
    Complete-GameDiagnostic 'steam_launch_requested'
    $state.GameId = $null
    $state.GameStarted = $null
    $state.LaunchPending = $true
    Set-Status 'PUBG | Steam launch requested'
}

function Read-RoundMemory {
    param([int]$GameId, [hashtable]$Round)
    try {
        $memory = Get-AdapterMemory -GameId $GameId
        if (-not $memory) { throw 'GPU unavailable or ambiguous. Use -ListAdapters.' }
        if ($Round.Adapter -and $Round.Adapter -ne $memory.Name) { throw 'GPU adapter changed within the round.' }
        $Round.Adapter = $memory.Name
        $state.LastMemorySample = [ordered]@{
            dedicated_bytes = $memory.DedicatedUsage; shared_bytes = $memory.SharedUsage
            sample_ms = $clock.ElapsedMilliseconds; adapter = $memory.Name; round = $Round.Number
        }
        return $memory
    } catch {
        $state.LastMemorySample = $null
        $timedOut = $_.FullyQualifiedErrorId -like 'HRESULT 0x40004,*'
        $isExit = $null -ne $Round.ExitAt
        $isEntry = $Round.Attempts -eq 1
        if ($timedOut -and -not $isExit -and (-not $isEntry -or -not $Round.EntryReadRetried)) { return }
        $stage = if ($isExit) { '離場採樣' } elseif ($isEntry) { '進場採樣' } else { '場內採樣' }
        $action = if ($isExit -and -not $Round.ExitReadRetried -and $null -eq $state.ArmedAt) {
            '稍後重試一次'
        } elseif ($isExit) { '保留可用資料，取消本次重啟' }
        elseif ($isEntry -and -not $Round.EntryReadRetried) { '稍後重試一次' }
        elseif ($isEntry) { '進場顯存未取得，繼續場內監控' }
        else { '略過這筆讀值並繼續觀察' }
        $level = if ($timedOut -and -not $isExit) { 'warn' } else { 'error' }
        Write-Diagnostic 'vram' 'gpu_query_failed' @{
            message = '第 {0} 場{1}，{2}。處置：{3}' -f $Round.Number, $stage, $_.Exception.Message.Trim(), $action
            error_id = $_.FullyQualifiedErrorId
            line = $_.InvocationInfo.ScriptLineNumber
        } -Level $level
        Set-Status 'PUBG | 無法確認顯卡讀值'
    }
}

function Test-LobbyPlateau {
    param([string]$Adapter, [long]$Used)
    $history = @($state.Trend | Where-Object { $_.Adapter -eq $Adapter } | Select-Object -Last 3)
    if ($history.Count -lt 3) { return $false }
    $earlyGrowth = $history[1].Lobby - $history[0].Lobby
    $recentGrowth = $history[2].Lobby - $history[1].Lobby
    return $earlyGrowth -ge 192MB -and [Math]::Abs($recentGrowth) -le 96MB -and $Used -ge ($history[2].Lobby - 192MB)
}

function Get-PlatformSummary {
    param($Samples, [int]$RoundNumber, [string]$Adapter)
    $values = @($Samples | ForEach-Object { [long]$_.DedicatedUsage } | Sort-Object)
    $trimmed = $values[1..($values.Count - 2)]
    $low = $trimmed[0]
    $high = $trimmed[-1]
    $first = ($Samples | Select-Object -First 4 | Measure-Object -Property DedicatedUsage -Average).Average
    $last = ($Samples | Select-Object -Last 4 | Measure-Object -Property DedicatedUsage -Average).Average
    if ($high - $low -gt 192MB -or [Math]::Abs($last - $first) -gt 96MB) { return }
    $shared = @($Samples | ForEach-Object { $_.SharedUsage })
    $sharedRise = $false
    if ($shared.Count -eq $Samples.Count -and $null -notin $shared) {
        $early = ($shared[0..3] | Measure-Object -Average).Average
        $middle = ($shared[4..7] | Measure-Object -Average).Average
        $late = ($shared[8..11] | Measure-Object -Average).Average
        $sharedRise = $early -le $middle -and $middle -le $late -and ($late - $early) -ge 64MB
    }
    return @{
        Round = $RoundNumber; Adapter = $Adapter; Low = $low; High = $high
        Average = ($trimmed | Measure-Object -Average).Average; SharedRise = $sharedRise
    }
}

function Save-RoundSummary {
    param([hashtable]$Round, $Memory)
    if ($Round.SummarySaved) { return }
    $Round.SummarySaved = $true
    $lobby = if ($Memory) { [long]$Memory.DedicatedUsage } else { $null }
    $peak = if ($null -ne $Round.FirstInGame) { $Round.Peak } else { $null }
    $point = [pscustomobject]@{
        Round = $Round.Number; Mode = $Round.Mode; Adapter = $Round.Adapter; Entry = $Round.Entry
        Lobby = $lobby; SampledPeak = $peak; Utc = [datetime]::UtcNow.ToString('o')
    }
    $state.Trend.Add($point)
    if ($state.Trend.Count -gt 120) { $state.Trend.RemoveAt(0) }
    $entryText = if ($null -ne $point.Entry) { '{0:F2} GiB' -f ($point.Entry / 1GB) } else { '未取得' }
    if ($null -eq $point.Entry -and $null -ne $Round.FirstInGame) {
        $entryText += '（首筆場內讀值 {0:F2} GiB）' -f ($Round.FirstInGame / 1GB)
    }
    $exitText = if ($null -ne $lobby) { '{0:F2} GiB' -f ($lobby / 1GB) } else { '未取得' }
    $peakText = if ($null -ne $peak) { '{0:F2} GiB' -f ($peak / 1GB) } else { '未取得' }
    Write-Diagnostic 'vram' 'round_summary' @{
        message = '第 {0} 場，進場 {1}，離場 {2}，採樣峰值 {3}' -f $Round.Number, $entryText, $exitText, $peakText
        mode = $Round.Mode
    }
    Update-VramTrend
}
function Get-SuggestedThreshold {
    if (-not $state.Platform) { return }
    $confirmations = @($state.Trend | Where-Object {
        $null -ne $_.Lobby -and $_.Round -ge $state.Platform.Round -and $_.Adapter -eq $state.Platform.Adapter -and
        $_.Lobby -ge ($state.Platform.Low - 192MB) -and $_.Lobby -le ($state.Platform.High + 192MB)
    })
    if ($confirmations.Count -lt 2) { return }
    $floor = ($confirmations | Measure-Object -Property Lobby -Minimum).Minimum / 1GB
    return [Math]::Floor($floor * 100) / 100
}

function Set-RestartLimit {
    param($Value)
    $stored = if ($null -eq $Value) { 'Off' }
    else { ([double]$Value).ToString([Globalization.CultureInfo]::InvariantCulture) }
    if ($Portable) {
        [IO.Directory]::CreateDirectory($observationRoot) | Out-Null
        [IO.File]::WriteAllText($portableThresholdPath, $stored, [Text.UTF8Encoding]::new($false))
    } else {
        [Microsoft.Win32.Registry]::SetValue($settingsKey, 'RestartGiB', $stored)
    }
    $state.RestartGiB = $Value
    $state.LegacyPercent = $null
    if ($null -ne $state.ArmedAt -and $state.Round) { $state.Round.Completed = $true }
    $state.ArmedAt = $null
    Write-Diagnostic 'close_gate' 'threshold_changed' @{ threshold_gib = $Value }
}

function Show-VramTrend {
    param([switch]$Hidden)
    if ($state.TrendWindow -and -not $state.TrendWindow.IsDisposed) {
        if (-not $Hidden) { $state.TrendWindow.Activate() }
        return
    }
    Add-Type -AssemblyName System.Windows.Forms.DataVisualization
    $form = [Windows.Forms.Form]::new()
    try {
        $form.Text = '顯存監控重啟助手｜本次遊玩'
        $form.Size = [Drawing.Size]::new(760, 460)
        $form.StartPosition = 'CenterScreen'
        $chart = [Windows.Forms.DataVisualization.Charting.Chart]::new()
        $chart.Dock = 'Fill'
        $form.Controls.Add($chart)
        $area = [Windows.Forms.DataVisualization.Charting.ChartArea]::new('VRAM')
        $chart.ChartAreas.Add($area)
        $area.AxisX.Title = '場次'
        $area.AxisX.Interval = 1
        $area.AxisY.Title = '專用顯存（GiB）'
        $series = [Windows.Forms.DataVisualization.Charting.Series]::new('回大廳')
        $chart.Series.Add($series)
        $series.ChartType = 'Line'
        $series.BorderWidth = 2
        $series.MarkerStyle = 'Circle'
        $state.TrendWindow = $form
        $state.TrendChart = $chart
        Update-VramTrend
        if (-not $Hidden) { $form.Show() }
    } catch {
        $state.TrendWindow = $null
        $state.TrendChart = $null
        $form.Dispose()
        throw
    }
}

function Save-VramTrendImage {
    if (-not $Observe -or $state.LiveSamples.Count -eq 0) { return }
    try {
        Show-VramTrend -Hidden
        Update-VramTrend
        [void][IO.Directory]::CreateDirectory($observationRoot)
        $path = Join-Path $observationRoot ('Trend-{0:yyyyMMdd-HHmmssfff}-{1}.png' -f (Get-Date), $PID)
        $chart = $state.TrendChart
        $chart.Dock = 'None'
        $chart.Size = [Drawing.Size]::new(1600, 850)
        $chart.SaveImage($path, [Windows.Forms.DataVisualization.Charting.ChartImageFormat]::Png)
        Write-Diagnostic 'vram' 'trend_saved' @{ message = '顯存圖表已儲存'; path = $path }
    } catch {
        Write-Diagnostic 'vram' 'trend_save_failed' @{ message = $_.Exception.Message } -Level error
    }
}

function Add-LiveVramSample {
    param($Round, $Memory, [string]$Phase)
    if (-not $Observe) { return }
    $state.SampleNumber++
    $state.LiveSamples.Add([pscustomobject]@{
        Number = $state.SampleNumber; Round = $Round.Number
        Phase = $Phase; Used = $Memory.DedicatedUsage; Time = Get-Date
    })
    Write-Diagnostic 'vram' 'vram_sample' @{
        round = $Round.Number; phase = $Phase
        dedicated_bytes = $Memory.DedicatedUsage; shared_bytes = $Memory.SharedUsage
    }
    Update-VramTrend
}

function Update-VramTrend {
    if (-not $state.TrendWindow -or $state.TrendWindow.IsDisposed) { return }
    $chart = $state.TrendChart
    try {
        $area = $chart.ChartAreas[0]
        $series = $chart.Series[0]
        $series.Points.Clear()
        $chart.Titles.Clear()
        $area.AxisY.StripLines.Clear()
        $latest = if ($state.Trend.Count) { $state.Trend[$state.Trend.Count - 1] } else { $null }
        if ($Observe) {
            $area.AxisX.Title = '採樣序號'
            foreach ($sample in $state.LiveSamples) {
                $n = $series.Points.AddXY([double]$sample.Number, [double]($sample.Used / 1GB))
                $series.Points[$n].ToolTip = '{0:HH:mm:ss}｜第 {1} 場｜{2}｜{3:F2} GiB' -f $sample.Time, $sample.Round, $sample.Phase, ($sample.Used / 1GB)
            }
            $title = if ($series.Points.Count) { '顯存即時趨勢｜對局與離場採樣' } else { '等待進場與首次顯存採樣' }
            [void]$chart.Titles.Add($title)
            return
        }
        foreach ($point in $state.Trend) {
            if ($null -eq $point.Lobby) { continue }
            if ($point.Adapter -ne $latest.Adapter) { continue }
            $i = $series.Points.AddXY([double]$point.Round, [double]($point.Lobby / 1GB))
            $series.Points[$i].ToolTip = '第 {0} 場｜回大廳 {1:F2} GiB' -f $point.Round, ($point.Lobby / 1GB)
            if ($state.Platform -and $point.Round -eq $state.Platform.Round) {
                $series.Points[$i].Label = '平台'
            }
        }
        $title = '每場離場後的專用顯存'
        if ($latest.Mode -eq 'TRAINING') { $title += '｜訓練場' }
        elseif ($latest) { $title += '｜正式對局' }
        if ($state.Platform -and $state.Platform.Adapter -eq $latest.Adapter) {
            $title += '｜第 {0} 場平台 {1:F2}–{2:F2} GiB，平均 {3:F2} GiB' -f $state.Platform.Round,
                ($state.Platform.Low / 1GB), ($state.Platform.High / 1GB), ($state.Platform.Average / 1GB)
            if ($state.Platform.SharedRise) { $title += '｜共用量上升' }
        }
        if (-not $series.Points.Count) { $title = '等待第一場離場資料' }
        $suggested = Get-SuggestedThreshold
        if ($null -ne $suggested -and $state.Platform.Adapter -eq $latest.Adapter) {
            $line = [Windows.Forms.DataVisualization.Charting.StripLine]::new()
            $line.IntervalOffset = $suggested
            $line.BorderDashStyle = 'Dash'
            $line.BorderColor = [Drawing.Color]::DarkOrange
            $line.BorderWidth = 2
            $line.Text = '建議 {0:F2} GiB' -f $suggested
            $area.AxisY.StripLines.Add($line)
        }
        [void]$chart.Titles.Add($title)
    } catch {
        Write-Diagnostic 'vram' 'trend_render_failed' @{ message = $_.Exception.Message } -Level error
        $state.TrendWindow.Dispose()
        $state.TrendWindow = $null
        $state.TrendChart = $null
    }
}

function Invoke-Monitor {
    if ($null -ne $state.SteamWaitUntil) {
        $now = $clock.Elapsed.TotalSeconds
        $steamState = Get-SteamPubgState
        $ready = $steamState.Running -eq 0 -and $steamState.Updating -eq 0
        if (-not $ready) { $state.SteamReadyAt = $null }

        if ($ready -and $null -ne $state.SteamReadyAt -and $now - $state.SteamReadyAt -ge 0.250) {
            $state.SteamWaitUntil = $null
            $state.SteamReadyAt = $null
            Set-RestartStage 'launch_request' 'Steam readiness confirmed. Sending one launch request'
            try {
                Start-PubgThroughSteam
                Set-RestartStage 'steam_running' 'Launch requested. Regular monitoring will confirm Steam running'
            } catch {
                if ($state.RestartAttempt) {
                    Set-RestartStage 'launch_request' ('Steam launch request failed: ' + $_.Exception.Message) 'failed'
                } else { Set-Status ('PUBG | Error: ' + $_.Exception.Message) }
            }
        } elseif ($now -ge $state.SteamWaitUntil) {
            $state.SteamWaitUntil = $null
            $state.SteamReadyAt = $null
            $state.QuietUntil = $now + 30
            $detail = 'Steam readiness timed out (Running={0}, Updating={1})' -f $steamState.Running, $steamState.Updating
            if ($state.RestartAttempt) {
                Set-RestartStage 'wait_steam' $detail 'failed'
            } else {
                Write-Diagnostic 'steam_restart' 'steam_readiness_timeout' @{ message = $detail } -Level error
                Set-Status "PUBG | $detail"
            }
            if ($steamState.Updating -eq 1) { Set-Status 'PUBG | Steam 正在更新遊戲' }
            Complete-GameDiagnostic 'steam_readiness_timeout'
        } elseif ($ready -and $null -eq $state.SteamReadyAt) {
            $state.SteamReadyAt = $now
            Set-Status 'PUBG | Steam 已就緒，等候複查'
        } elseif ($steamState.Updating -eq 1) {
            Set-Status 'PUBG | Steam 正在更新遊戲'
        } elseif (-not $ready) {
            Set-Status 'PUBG | 等待 Steam 就緒'
        }
        return
    }

    if ($clock.Elapsed.TotalSeconds -lt $state.QuietUntil) { return }
    if ($state.LaunchPending) {
        $launchSteam = Get-SteamPubgState
        if ($launchSteam.Updating -eq 1) {
            Set-Status 'PUBG | Steam 正在更新遊戲'
            return
        }
        if ($launchSteam.Running -ne 1) { Set-Status 'PUBG | 等待 Steam 回報遊戲執行中'; return }
        $state.LaunchPending = $false
        if ($state.RestartAttempt) {
            Set-RestartStage 'steam_running' 'Restart completed. Steam reports PUBG running' 'completed'
        } else {
            Write-Diagnostic 'steam_restart' 'steam_running' @{ running = $launchSteam.Running }
            Set-Status 'PUBG | Steam reports PUBG running'
        }
    }
    $game = Get-Game
    if (-not $game) {
        if ($state.Round -and -not $state.Round.SummarySaved) {
            Save-RoundSummary $state.Round $null
        }
        $state.LastMemorySample = $null
        $state.ArmedAt = $null
        $state.LogTail.Clear()
        $steam = Get-SteamPubgState
        $steamRunning = $steam.Running
        if ($state.GameId -and $state.DiagnosticOpen) {
            Write-Diagnostic 'play_state' 'game_window_gone' @{ game_pid = $state.GameId; running = $steam.Running; updating = $steam.Updating }
            Complete-GameDiagnostic 'game_ended_without_guardian_close'
        }
        if ($steam.Updating -eq 1) {
            Set-Status 'PUBG | Steam 正在更新遊戲'
            return
        }
        if ($LaunchWithSteam -and $state.GameId -and $steamRunning -eq 0) {
            $context.ExitThread()
            return
        }
        if ($state.LaunchError) { Set-Status 'PUBG | Steam launch failed. Open Steam to retry.' }
        else { Set-Status 'PUBG | Waiting for a unique game window' }
        return
    }

    $state.LaunchError = $false
    $started = $game.StartTime
    $newGame = $state.GameId -ne $game.Id -or $state.GameStarted -ne $started
    if ($newGame -or -not $state.DiagnosticOpen) {
        Complete-GameDiagnostic 'game_process_changed'
        $state.DiagnosticOpen = $true
        Write-Diagnostic 'play_state' 'session_start' @{ game_pid = $game.Id; threshold_gib = $state.RestartGiB }
    }
    if ($newGame) {
        $state.MatchCount = 0
        $state.Round = $null
        $state.Platform = $null
        $state.Trend.Clear()
        Update-VramTrend
        $state.LastMemorySample = $null
        $state.ArmedAt = $null
        $state.LogTail.Clear()
        $script:adapterOwner = $null
        $script:boundAdapter = $null
        $script:displayAdapters = $null
    }
    $state.GameId = $game.Id
    $state.GameStarted = $started
    $nowMs = $clock.ElapsedMilliseconds
    try { $phase = Get-MatchLogState -Path $gameLog -Tail $state.LogTail }
    catch {
        if (-not $state.MatchReadFailed) {
            Write-Diagnostic 'play_state' 'game_log_read_failed' @{ message = $_.Exception.Message; game_pid = $game.Id } -Level error
        }
        $state.MatchReadFailed = $true
        $state.ArmedAt = $null
        $state.LogTail.Clear()
        Set-Status 'PUBG | 無法確認對局狀態'
        return
    }
    if ($state.MatchReadFailed) {
        Write-Diagnostic 'play_state' 'game_log_read_resumed' @{ game_pid = $game.Id }
        $state.MatchReadFailed = $false
    }
    $match = $state.LogTail.JoinedUtc
    $key = '{0}/{1:o}/{2}' -f $game.Id, $match, $phase
    if ($state.MatchPhaseKey -ne $key) {
        $state.MatchPhaseKey = $key
        $phaseMessage = switch ($phase) {
            'In game' { '偵測到進場事件，開始記錄顯存' }
            'Exit logged' { '偵測到離場訊號' }
            default { '等待可辨識的進場訊號' }
        }
        Write-Diagnostic 'play_state' 'phase_changed' @{ message = $phaseMessage; game_pid = $game.Id; mode_alias = $state.LogTail.ModeAlias }
        Set-Status "PUBG | $phase"
    }

    if ($phase -eq 'In game' -and $null -ne $match) {
        if (-not $state.Round -or $state.Round.Match -ne $match) {
            if ($state.Round -and -not $state.Round.SummarySaved) {
                Save-RoundSummary $state.Round $null
            }
            $state.MatchCount++
            $state.ArmedAt = $null
            $state.Round = @{
                Match = $match; Number = $state.MatchCount; Mode = $state.LogTail.ModeAlias; Adapter = $null
                NextAt = $nowMs + 3000; Attempts = 0; EntryReadRetried = $false; Budget = [Math]::Min(3, $state.MatchCount)
                Entry = $null; FirstInGame = $null; Previous = $null; Peak = 0L; HadRise = $false
                Probe = $null; ProbeStarted = $false; ExitAt = $null; Completed = $false
            }
        }
        $round = $state.Round
        if ($nowMs -lt $round.NextAt -or (-not $Observe -and -not $round.Probe -and $round.Attempts -ge $round.Budget)) { return }
        $round.Attempts++
        $round.NextAt = if ($Observe) { $nowMs + 30000 } else { $nowMs + 120000 }
        $memory = Read-RoundMemory $game.Id $round
        if (-not $memory) {
            $round.Probe = $null
            if ($round.Attempts -eq 1 -and -not $round.EntryReadRetried) {
                $round.EntryReadRetried = $true
                $round.Attempts--
                $round.NextAt = $clock.ElapsedMilliseconds + 3000
            }
            return
        }
        if ($round.Attempts -eq 1 -and -not $round.EntryReadRetried) {
            $round.Entry = [long]$memory.DedicatedUsage
        }
        if ($null -eq $round.FirstInGame) { $round.FirstInGame = [long]$memory.DedicatedUsage }
        Add-LiveVramSample $round $memory '對局中'
        $used = [long]$memory.DedicatedUsage
        $round.Peak = [Math]::Max([long]$round.Peak, $used)
        $change = if ($null -ne $round.Previous) { $used - $round.Previous } else { 0L }
        $withinPlateau = $null -ne $round.Previous -and [Math]::Abs($change) -le 96MB
        if (-not $state.Platform -and -not $round.ProbeStarted -and
            (($round.HadRise -and $withinPlateau) -or (Test-LobbyPlateau $memory.Name $used))) {
            $round.ProbeStarted = $true
            $round.Probe = [Collections.Generic.List[object]]::new()
            Write-Diagnostic 'vram' 'platform_probe_started' @{ round = $round.Number; dedicated_bytes = $used }
        }
        if ($change -ge 192MB) { $round.HadRise = $true }
        $round.Previous = $used
        if ($round.ProbeStarted -and $null -ne $round.Probe) {
            $round.Probe.Add($memory)
            if ($round.Probe.Count -ge 12) {
                $state.Platform = Get-PlatformSummary $round.Probe $round.Number $round.Adapter
                if ($state.Platform) {
                    Write-Diagnostic 'vram' 'platform_detected' $state.Platform
                    Update-VramTrend
                    Set-Status ('PUBG | 第 {0} 場平台 {1:F2}–{2:F2} GiB' -f $round.Number,
                        ($state.Platform.Low / 1GB), ($state.Platform.High / 1GB))
                }
                if (-not $state.Platform) {
                    Write-Diagnostic 'vram' 'platform_probe_completed' @{ round = $round.Number; result = 'not_stable' }
                }
                $round.Probe = $null
                return
            }
            $round.NextAt = $nowMs + 5000
        }
        Set-Status ('PUBG | 第 {0} 場 | 專用 {1:F2} GiB' -f $round.Number, ($used / 1GB))
        return
    }

    $round = $state.Round
    if ($phase -ne 'Exit logged' -or
        -not $round -or $round.Match -ne $match -or $round.Completed) {
        if ($null -ne $state.ArmedAt) {
            Write-Diagnostic 'close_gate' 'restart_cancelled' @{ reason = 'exit_state_changed'; phase = $phase }
        }
        $state.ArmedAt = $null
        return
    }
    if ($null -eq $round.ExitAt) {
        $round.ExitAt = $nowMs
        $round.Probe = $null
        if ($null -ne $state.RestartGiB -or $null -ne $state.LegacyPercent) {
            Write-Diagnostic 'close_gate' 'exit_confirmation_started' @{ round = $round.Number; phase = $phase; delay_ms = 5000 }
        }
    }
    if ($nowMs - $round.ExitAt -lt 5000) { return }
    if ($null -ne $state.ArmedAt -and $nowMs - $state.ArmedAt -lt 5000) { return }

    $memory = Read-RoundMemory $game.Id $round
    if (-not $memory) {
        if (-not $round.ExitReadRetried -and $null -eq $state.ArmedAt) {
            $round.ExitReadRetried = $true
            $round.ExitAt = $clock.ElapsedMilliseconds - 3000
            return
        }
        Save-RoundSummary $round $null
        $round.Completed = $true
        $state.ArmedAt = $null
        Write-Diagnostic 'close_gate' 'restart_cancelled' @{ reason = 'exit_gpu_read_failed'; round = $round.Number } -Level error
        return
    }
    if ($null -eq $state.ArmedAt) {
        Add-LiveVramSample $round $memory '離場'
        Save-RoundSummary $round $memory
    }
    $used = [long]$memory.DedicatedUsage
    $threshold = $state.RestartGiB
    if ($null -eq $threshold -and $null -ne $state.LegacyPercent) {
        $threshold = ($memory.Capacity / 1GB) * ($state.LegacyPercent / 100)
    }
    if ($null -eq $threshold -or $used -lt ($threshold * 1GB)) {
        if ($null -ne $threshold) {
            Write-Diagnostic 'close_gate' 'restart_skipped' @{ reason = 'below_threshold'; round = $round.Number; dedicated_bytes = $used; threshold_gib = $threshold }
        }
        $round.Completed = $true
        $state.ArmedAt = $null
        Set-Status ('PUBG | 離場 | 專用 {0:F2} GiB' -f ($used / 1GB))
        return
    }
    if ($Observe) {
        $round.Completed = $true
        Write-Diagnostic 'close_gate' 'would_restart' @{ round = $round.Number; dedicated_bytes = $used; threshold_gib = $threshold }
        Set-Status 'PUBG | 觀察模式 | 達到重啟條件'
        return
    }
    if ($null -eq $state.ArmedAt) {
        $state.ArmedAt = $nowMs
        Write-Diagnostic 'close_gate' 'threshold_recheck_started' @{ round = $round.Number; dedicated_bytes = $used; threshold_gib = $threshold; delay_ms = 5000 }
        Set-Status 'PUBG | 離場超標，等待複查'
        return
    }

    $round.Completed = $true
    $state.ArmedAt = $null
    $currentGame = Get-Game -Refresh
    if (-not $currentGame -or $currentGame.Id -ne $game.Id -or $currentGame.StartTime -ne $started) {
        Write-Diagnostic 'close_gate' 'restart_cancelled' @{ reason = 'game_identity_changed' }
        return
    }
    try { $finalPhase = Get-MatchLogState -Path $gameLog -Tail $state.LogTail }
    catch {
        Write-Diagnostic 'close_gate' 'exit_recheck_failed' @{ round = $round.Number; message = $_.Exception.Message } -Level error
        Set-Status 'PUBG | 離場複查失敗，已取消重啟'
        return
    }
    if ($finalPhase -ne $phase -or $state.LogTail.JoinedUtc -ne $match) {
        Write-Diagnostic 'close_gate' 'restart_cancelled' @{ reason = 'exit_state_changed' }
        return
    }

    if ((Get-SteamPubgState).Running -ne 1) {
        $state.QuietUntil = $clock.Elapsed.TotalSeconds + 5
        Set-Status 'PUBG | Steam running state not verified'
        Write-Diagnostic 'close_gate' 'close_skipped' @{ reason = 'steam_running_not_verified'; game_pid = $game.Id } -Level error
        return
    }
    $state.RestartSequence++
    $state.RestartAttempt = @{
        Id = $state.RestartSequence; Round = $round.Number; StartedMs = $clock.ElapsedMilliseconds
    }
    Set-RestartStage 'close_request' 'Sending the normal PUBG close request'
    try { $closeRequested = $currentGame.CloseMainWindow() }
    catch {
        Set-RestartStage 'close_request' ('Close request failed: ' + $_.Exception.Message) 'failed'
        return
    }
    if (-not $closeRequested) {
        Complete-GameDiagnostic 'normal_close_rejected'
        Set-RestartStage 'close_request' 'PUBG did not accept the close request' 'failed'
        return
    }
    $state.SteamWaitUntil = $clock.Elapsed.TotalSeconds + 20
    Set-RestartStage 'wait_steam' 'Close request accepted; waiting for Steam'
}

$settingsKey = 'HKEY_CURRENT_USER\Software\PUBG-VRAM-Guardian'
$observationRoot = if ($Portable) { Join-Path $PSScriptRoot 'Data' }
else { Join-Path $env:LOCALAPPDATA 'PUBG-Telemetry\Guardian' }
$portableThresholdPath = Join-Path $observationRoot 'restart-threshold.txt'
$restartGiB = $null
$legacyPercent = $null
if ($PSBoundParameters.ContainsKey('VramThresholdPercent')) { $legacyPercent = $VramThresholdPercent }
try {
    $saved = if ($Portable) {
        if ([IO.File]::Exists($portableThresholdPath)) {
            [IO.File]::ReadAllText($portableThresholdPath).Trim()
        }
    } else {
        [Microsoft.Win32.Registry]::GetValue($settingsKey, 'RestartGiB', $null)
    }
    $number = 0.0
    if ($saved -eq 'Off') { $legacyPercent = $null }
    elseif ($saved -and [double]::TryParse($saved, [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and $number -ge 0.1 -and $number -le 128) {
        $restartGiB = $number
        $legacyPercent = $null
    }
} catch { Write-Warning ('Could not read the saved restart threshold: ' + $_.Exception.Message) }

$sessionId = (Get-Process -Id $PID).SessionId
$gameLog = Join-Path $env:LOCALAPPDATA 'TslGame\Saved\Logs\TslGame.log'
$clock = [Diagnostics.Stopwatch]::StartNew()
$state = @{
    GameId = $null; GameStarted = $null; GameProcess = $null
    LogTail = @{}
    ArmedAt = $null; RestartGiB = $restartGiB; LegacyPercent = $legacyPercent
    RestartSequence = 0; RestartAttempt = $null; LastRestartResult = $null
    SteamWaitUntil = $null; SteamReadyAt = $null; QuietUntil = 0; LaunchError = $false
    LaunchPending = $false
    ObservationWriter = $null; ObservationError = $null; ObservationBytes = 0L; ObservationLimitReached = $false
    DiagnosticOpen = $false; MatchPhaseKey = $null
    MatchCount = 0; Round = $null; Platform = $null
    LiveSamples = [Collections.Generic.List[object]]::new(); SampleNumber = 0
    Trend = [Collections.Generic.List[object]]::new()
}
if ($Check) {
    $game = Get-Game
    $steam = Get-SteamPubgState
    $memory = $null
    $gpuError = $null
    try {
        $memory = Get-AdapterMemory -GameId $game.Id
        if (-not $memory) { $gpuError = 'GPU unavailable or ambiguous. Use -ListAdapters.' }
    } catch { $gpuError = $_.Exception.Message }
    $logInfo = Get-Item -LiteralPath $gameLog -ErrorAction SilentlyContinue
    $logReadable = $false
    if ($logInfo) {
        try {
            $logRead = [IO.File]::Open($gameLog, [IO.FileMode]::Open, [IO.FileAccess]::Read,
                ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            $logRead.Dispose()
            $logReadable = $true
        } catch { $logReadable = $false }
    }
    $dedicated = $null
    $capacityGiB = $null
    if ($memory) {
        $dedicated = [Math]::Round($memory.DedicatedUsage / 1GB, 2)
        $capacityGiB = [Math]::Round($memory.Capacity / 1GB, 2)
    }
    [pscustomobject]@{
        GamePid = $game.Id
        SteamRunning = $steam.Running
        SteamUpdating = $steam.Updating
        GpuInstance = $memory.Name
        GpuModel = $memory.Model
        VramCapacityGiB = $capacityGiB
        DedicatedGiB = $dedicated
        GpuError = $gpuError
        GameLog = $gameLog
        LogReadable = $logReadable
        LogLastWrite = $logInfo.LastWriteTime
    }
    return
}

if ($Trace) {
    $Observe = $true
    Write-Diagnostic 'assistant' 'trace_started' @{ observe = $true }
    while ($true) {
        try { Invoke-Monitor }
        catch {
            $state.ArmedAt = $null
                $state.LogTail.Clear()
            Write-Diagnostic 'assistant' 'trace_error' @{ message = $_.Exception.Message; error_id = $_.FullyQualifiedErrorId } -Level error
        }
        Start-Sleep -Milliseconds 2000
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$mutex = New-Object Threading.Mutex -ArgumentList $false,'Local\PUBG-VRAM-Guardian'
$ownsMutex = $false
try {
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) {
        Write-Diagnostic 'assistant' 'already_running' @{ message = 'Another assistant instance is running.' } -Level error
        return
    }
    Write-Diagnostic 'assistant' 'assistant_started' @{ observe = [bool]$Observe; pid = $PID }

    $context = New-Object System.Windows.Forms.ApplicationContext
    $tray = New-Object System.Windows.Forms.NotifyIcon
    $tray.Icon = [System.Drawing.SystemIcons]::Application
    $customTrayIcon = $null
    $trayIconStream = $null
    try {
        $iconData = @'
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
'@
        $trayIconStream = [IO.MemoryStream]::new([Convert]::FromBase64String($iconData))
        $customTrayIcon = [Drawing.Icon]::new($trayIconStream)
        $tray.Icon = $customTrayIcon
    } catch {
        Write-Warning ('Could not load the tray icon: ' + $_.Exception.Message)
    }
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $statusItem = $menu.Items.Add('Starting...')
    $statusItem.Enabled = $false
    $thresholdItem = $menu.Items.Add('設定重啟門檻')
    $editThreshold = $thresholdItem.DropDownItems.Add('輸入專用顯存門檻（GiB）')
    $offOption = $thresholdItem.DropDownItems.Add('停用自動重啟')
    $adoptOption = $thresholdItem.DropDownItems.Add('採用建議門檻')
    $editThreshold.add_Click({
        try {
            Add-Type -AssemblyName Microsoft.VisualBasic
            $initial = if ($null -ne $state.RestartGiB) { $state.RestartGiB }
            else { Get-SuggestedThreshold }
            $inputValue = [Microsoft.VisualBasic.Interaction]::InputBox(
                '目前使用量達到這個 GiB 數字，且確認離場後才允許重啟。', '顯存監控重啟助手｜重啟門檻', [string]$initial)
            if (-not $inputValue) { return }
            $value = 0.0
            if (-not [double]::TryParse($inputValue, [Globalization.NumberStyles]::Float,
                    [Globalization.CultureInfo]::CurrentCulture, [ref]$value) -or $value -lt 0.1 -or $value -gt 128) {
                [void][Windows.Forms.MessageBox]::Show('請輸入 0.1 到 128 GiB。', '顯存監控重啟助手')
                return
            }
            Set-RestartLimit $value
        } catch {
            Write-Diagnostic 'assistant' 'menu_or_startup_error' @{ message = $_.Exception.Message; line = $_.InvocationInfo.ScriptLineNumber } -Level error
            Set-Status ('PUBG | Error: ' + $_.Exception.Message)
        }
    })
    $offOption.add_Click({
        try { Set-RestartLimit $null }
        catch {
            Write-Diagnostic 'assistant' 'menu_or_startup_error' @{ message = $_.Exception.Message; line = $_.InvocationInfo.ScriptLineNumber } -Level error
            Set-Status ('PUBG | Error: ' + $_.Exception.Message)
        }
    })
    $adoptOption.add_Click({
        try {
            $suggested = Get-SuggestedThreshold
            if ($null -ne $suggested) { Set-RestartLimit $suggested }
        } catch {
            Write-Diagnostic 'assistant' 'menu_or_startup_error' @{ message = $_.Exception.Message; line = $_.InvocationInfo.ScriptLineNumber } -Level error
            Set-Status ('PUBG | Error: ' + $_.Exception.Message)
        }
    })
    $trendItem = $menu.Items.Add('本次顯存趨勢')
    $trendItem.add_Click({
        try { Show-VramTrend }
        catch {
            Write-Diagnostic 'assistant' 'menu_or_startup_error' @{ message = $_.Exception.Message; line = $_.InvocationInfo.ScriptLineNumber } -Level error
            Set-Status ('PUBG | Error: ' + $_.Exception.Message)
        }
    })
    $loggingItem = $menu.Items.Add('記錄診斷日誌')
    $loggingItem.add_Click({
        try {
            if ($state.ObservationWriter) {
                Disable-DiagnosticLog
                Set-Status 'PUBG | Diagnostic logging stopped'
            } else {
                Enable-DiagnosticLog
                if ($state.ObservationWriter) { Set-Status 'PUBG | Diagnostic logging started' }
            }
        } catch {
            $state.ObservationError = $_.Exception.Message
            Set-Status 'PUBG | Diagnostic log error'
        } finally {
            $loggingItem.Checked = $null -ne $state.ObservationWriter
        }
    })
    $menu.add_Opening({
        $loggingItem.Checked = $null -ne $state.ObservationWriter
        $thresholdItem.Text = if ($null -ne $state.RestartGiB) { '重啟門檻：{0:g} GiB' -f $state.RestartGiB }
        elseif ($null -ne $state.LegacyPercent) { '重啟門檻：{0:g}%' -f $state.LegacyPercent }
        else { '重啟門檻：停用' }
        $suggested = Get-SuggestedThreshold
        $adoptOption.Enabled = $null -ne $suggested
        $adoptOption.Text = if ($adoptOption.Enabled) { '採用建議門檻（{0:F2} GiB）' -f $suggested }
        else { '採用建議門檻（等待大廳樣本）' }
    })
    $diagMenu = $menu.Items.Add('診斷工具')
    $markItem = $diagMenu.DropDownItems.Add('標記卡頓')
    $markItem.add_Click({
        $sample = $state.LastMemorySample
        if (-not $sample -or -not $state.ObservationWriter) {
            Set-Status 'PUBG | No current GPU sample to mark'
            return
        }
        $data = @{
            label = 'stutter'
            sample_age_ms = $clock.ElapsedMilliseconds - $sample.sample_ms
            gpu_sample = $sample
        }
        Write-Diagnostic 'vram' 'marker' $data
        Set-Status 'PUBG | Stutter marked'
    })
    $logsItem = $diagMenu.DropDownItems.Add('開啟日誌資料夾')
    $logsItem.add_Click({
        try {
            if (Test-Path -LiteralPath $observationRoot -PathType Container) { Invoke-Item -LiteralPath $observationRoot }
            else { Set-Status 'PUBG | No logs saved yet' }
        } catch {
            Write-Diagnostic 'assistant' 'menu_or_startup_error' @{ message = $_.Exception.Message; line = $_.InvocationInfo.ScriptLineNumber } -Level error
            Set-Status ('PUBG | Error: ' + $_.Exception.Message)
        }
    })
    $restartResultItem = $diagMenu.DropDownItems.Add('尚無重啟結果')
    $restartResultItem.Enabled = $false
    $diagMenu.add_DropDownOpening({
        $restartResultItem.Text = if ($state.LastRestartResult) { $state.LastRestartResult }
        else { '尚無重啟結果' }
    })
    $exitItem = $menu.Items.Add('退出顯存監控重啟助手')
    $tray.ContextMenuStrip = $menu
    $tray.Visible = $true
    Set-Status 'PUBG | Starting'

    $exitItem.add_Click({ $context.ExitThread() })
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    $timer.add_Tick({
        $timer.Stop()
        try {
            Invoke-Monitor
            $state.MonitorErrorKey = $null
        } catch {
            $state.ArmedAt = $null
                $state.LogTail.Clear()
            $errorKey = '{0}/{1}' -f $_.FullyQualifiedErrorId, $_.InvocationInfo.ScriptLineNumber
            if ($state.MonitorErrorKey -ne $errorKey) {
                $state.MonitorErrorKey = $errorKey
                Write-Diagnostic 'assistant' 'monitor_error' @{
                    message = $_.Exception.Message
                    error_id = $_.FullyQualifiedErrorId
                    line = $_.InvocationInfo.ScriptLineNumber
                } -Level error
            }
            if ($state.RestartAttempt) {
                $state.SteamWaitUntil = $null
                $state.SteamReadyAt = $null
                $state.LaunchPending = $false
                Set-RestartStage $state.RestartAttempt.Stage $_.Exception.Message 'failed'
            } else { Set-Status ('PUBG | Error: ' + $_.Exception.Message) }
        } finally {
            $timer.Interval = 2000
            if ($null -ne $state.SteamWaitUntil) { $timer.Interval = 250 }
            elseif ($null -ne $state.ArmedAt) { $timer.Interval = 1000 }
            $timer.Start()
        }
    })
    if ($Observe -and $ObservationLogging) {
        try { Enable-DiagnosticLog }
        catch {
            $state.ObservationError = $_.Exception.Message
            Write-Diagnostic 'assistant' 'diagnostic_start_failed' @{ message = $_.Exception.Message } -Level error
        }
    }
    if ($Observe) {
        try { Show-VramTrend }
        catch { Write-Diagnostic 'vram' 'trend_start_failed' @{ message = $_.Exception.Message } -Level error }
    }
    if ($LaunchWithSteam -and -not (Get-Game)) {
        $steam = Get-SteamPubgState
        if ($steam.Running -eq 0 -and $steam.Updating -eq 0) {
            $state.SteamReadyAt = $clock.Elapsed.TotalSeconds
            $state.SteamWaitUntil = $state.SteamReadyAt + 20
            $timer.Interval = 250
            Set-Status 'PUBG | Steam 已就緒，等候複查'
        } elseif ($steam.Updating -eq 1) {
            Set-Status 'PUBG | Steam 正在更新遊戲'
        }
    }
    $timer.Start()
    [System.Windows.Forms.Application]::Run($context)
} finally {
    if ($state.RestartAttempt) { Set-RestartStage $state.RestartAttempt.Stage 'Assistant exited before restart completed' 'cancelled' }
    if ($timer) { $timer.Dispose() }
    Save-VramTrendImage
    if ($state.TrendWindow -and -not $state.TrendWindow.IsDisposed) { $state.TrendWindow.Dispose() }
    if ($tray) { $tray.Visible = $false; $tray.Dispose() }
    if ($customTrayIcon) { $customTrayIcon.Dispose() }
    if ($trayIconStream) { $trayIconStream.Dispose() }
    if ($menu) { $menu.Dispose() }
    if ($context) { $context.Dispose() }
    if ($state.Round -and -not $state.Round.SummarySaved) { Save-RoundSummary $state.Round $null }
    Complete-GameDiagnostic 'guardian_exited'
    Disable-DiagnosticLog
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
