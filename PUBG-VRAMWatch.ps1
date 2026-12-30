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
