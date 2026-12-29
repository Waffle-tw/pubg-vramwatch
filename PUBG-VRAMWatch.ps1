# Monitor PUBG VRAM and coordinate post-match Steam restarts.
[CmdletBinding()]
param(
    [switch]$Observe,
    [switch]$ListAdapters,
    [switch]$Check,
    [switch]$Portable,
    [switch]$CreateShortcut,
    [switch]$LaunchWithSteam,
    [ValidatePattern('^[a-zA-Z0-9_]+$')]
    [string]$AdapterInstance,
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9 ._()-]*$')]
    [string]$AdapterName
)

$ErrorActionPreference = 'Stop'
$adapterClass = 'Win32_PerfRawData_GPUPerformanceCounters_GPUAdapterMemory'
$actionCount = [int][bool]$ListAdapters + [int][bool]$Check + [int][bool]$CreateShortcut + [int][bool]$LaunchWithSteam
if ($actionCount -gt 1) { throw 'Choose only one operation.' }
if ($AdapterInstance -and $AdapterName) { throw 'Choose AdapterInstance or AdapterName.' }

if ($CreateShortcut) {
    $powershell = Join-Path $PSHOME 'powershell.exe'
    if ($PSVersionTable.PSEdition -ne 'Desktop') {
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $arguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "' + $PSCommandPath + '"'
    if ($Observe) { $arguments += ' -Observe' }
    if ($AdapterInstance) { $arguments += ' -AdapterInstance ' + $AdapterInstance }
    if ($AdapterName) { $arguments += ' -AdapterName "' + $AdapterName + '"' }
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
    $rows = @(Get-CimInstance -ClassName $adapterClass -Property Name,DedicatedUsage,SharedUsage -OperationTimeoutSec 5)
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
    param([string]$Path, [hashtable]$Tail, [switch]$ForceRead)
    $file = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $file) { $Tail.Clear(); return 'Waiting for game log' }
    if (-not $ForceRead -and $Tail.Created -eq $file.CreationTimeUtc -and $Tail.Offset -eq $file.Length) { return $Tail.Phase }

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

$diagnosticLabels = @{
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

function Write-Diagnostic {
    param(
        [ValidateSet('play_state', 'vram', 'close_gate', 'steam_restart', 'assistant')]
        [string]$Block,
        [string]$Kind,
        [System.Collections.IDictionary]$Data,
        [ValidateSet('info', 'warn', 'error')][string]$Level = 'info'
    )
    if (-not $Observe -and -not $state.ObservationWriter) { return }
    $message = if ($diagnosticLabels.ContainsKey($Kind)) { $diagnosticLabels[$Kind] } else { $Kind.Replace('_',' ') }
    if ($Data.message) { $message += '。' + ([string]$Data.message -replace '[\r\n]+',' ') }
    $flat = @{}
    foreach ($key in $Data.Keys) {
        if ($Data[$key] -is [System.Collections.IDictionary]) {
            foreach ($subkey in $Data[$key].Keys) { $flat["$key.$subkey"] = $Data[$key][$subkey] }
        } else { $flat[$key] = $Data[$key] }
    }
    $details = foreach ($key in ($flat.Keys | Sort-Object)) {
        if ($key -eq 'message') { continue }
        $value = $flat[$key]
        if ($null -eq $value) { continue }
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
    if ($state.ObservationError) { $Message += ' | Log write failed' }
    elseif ($state.ObservationLimitReached) { $Message += ' | Log size limit reached' }
    $tooltip = "顯存監控重啟助手｜$Message"
    $tooltip = $tooltip.Substring(0, [Math]::Min(63, $tooltip.Length))
    if ($tray.Text -ne $tooltip) { $tray.Text = $tooltip }
    if ($statusItem.Text -ne $Message) { $statusItem.Text = $Message }
}

function Write-MenuError {
    param($ErrorRecord)
    Write-Diagnostic 'assistant' 'menu_or_startup_error' @{ message = $ErrorRecord.Exception.Message; line = $ErrorRecord.InvocationInfo.ScriptLineNumber } -Level error
    Set-Status ('PUBG | Error: ' + $ErrorRecord.Exception.Message)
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
    $state.LaunchUntil = $clock.Elapsed.TotalSeconds + 180
    Set-Status 'PUBG | Steam launch requested'
}

# One background runspace owns all GPU queries; the UI only consumes completed samples.
function Get-AsyncAdapterMemory {
    param([int]$GameId, [string]$Key, [string]$GameIdentity)
    $state.GpuPending = $false
    if ($state.GpuWork) {
        $work = $state.GpuWork
        if (-not $work.Async.IsCompleted) { $state.GpuPending = $true; return }
        $state.GpuWork = $null
        $sameRequest = $work.Key -eq $Key
        try {
            $result = @($work.Pipeline.EndInvoke($work.Async))
            if ($sameRequest -and $work.Pipeline.HadErrors) { throw $work.Pipeline.Streams.Error[0] }
            if ($sameRequest) { return $result }
        } catch {
            if ($sameRequest) { throw }
        } finally { $work.Pipeline.Dispose() }
    }
    if (-not $state.GpuRunspace) {
        $initial = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
        foreach ($name in @('Get-DisplayAdapters', 'Get-AdapterMemory')) {
            $definition = (Get-Command $name -CommandType Function).Definition
            $initial.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, $definition))
        }
        foreach ($name in @('adapterClass', 'AdapterName', 'AdapterInstance', 'clock')) {
            $initial.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new($name, (Get-Variable $name -ValueOnly), ''))
        }
        $runspace = [RunspaceFactory]::CreateRunspace($initial)
        try { $runspace.Open(); $state.GpuRunspace = $runspace }
        catch { $runspace.Dispose(); throw }
    }
    $pipeline = [PowerShell]::Create()
    $pipeline.Runspace = $state.GpuRunspace
    try {
        [void]$pipeline.AddScript(({
            param($GameId, $Identity)
            $ErrorActionPreference = 'Stop'
            if ($script:gpuIdentity -ne $Identity) {
                $script:gpuIdentity = $Identity
                $script:displayAdapters = $null
                $script:adapterOwner = $null
                $script:boundAdapter = $null
                $script:adapterRetryAt = 0L
            }
            Get-AdapterMemory -GameId $GameId
        }).ToString()).AddArgument($GameId).AddArgument($GameIdentity)
        $async = $pipeline.BeginInvoke()
        $state.GpuWork = @{ Pipeline = $pipeline; Async = $async; Key = $Key }
        $state.GpuPending = $true
    } catch { $pipeline.Dispose(); throw }
}

function Close-GpuWorker {
    if ($state.GpuWork) {
        try { $state.GpuWork.Pipeline.Stop() } catch {}
        $state.GpuWork.Pipeline.Dispose()
        $state.GpuWork = $null
    }
    if ($state.GpuRunspace) { $state.GpuRunspace.Dispose(); $state.GpuRunspace = $null }
}

function Read-RoundMemory {
    param([int]$GameId, [hashtable]$Round)
    try {
        $stageKey = if ($null -ne $state.ArmedAt) { 'confirm' } elseif ($null -ne $Round.ExitAt) { 'exit' } else { 'play' }
        $identity = '{0}/{1:o}' -f $GameId, $state.GameStarted
        $key = '{0}/{1:o}/{2}/{3}' -f $identity, $Round.Match, $stageKey, $state.SampleEpoch
        $memory = Get-AsyncAdapterMemory -GameId $GameId -Key $key -GameIdentity $identity
        if ($state.GpuPending) { return }
        if (-not $memory) { throw 'GPU unavailable or ambiguous. Use -ListAdapters.' }
        if ($Round.Adapter -and $Round.Adapter -ne $memory.Name) { throw 'GPU adapter changed within the round.' }
        $Round.Adapter = $memory.Name
        $state.LastMemorySample = [ordered]@{
            dedicated_bytes = $memory.DedicatedUsage; shared_bytes = $memory.SharedUsage
            sample_ms = $clock.ElapsedMilliseconds; adapter = $memory.Name; round = $Round.Number
        }
        return $memory
    } catch {
        $state.GpuPending = $false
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
    $history = @($state.Trend | Where-Object { $_.Adapter -eq $Adapter -and $null -ne $_.Lobby } | Select-Object -Last 3)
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
        Round = $Round.Number; Mode = $Round.Mode; Adapter = $Round.Adapter; Lobby = $lobby
    }
    $state.Trend.Add($point)
    if ($state.Trend.Count -gt 120) { $state.Trend.RemoveAt(0) }
    $entryText = if ($null -ne $Round.Entry) { '{0:F2} GiB' -f ($Round.Entry / 1GB) } else { '未取得' }
    if ($null -eq $Round.Entry -and $null -ne $Round.FirstInGame) {
        $entryText += '（首筆場內讀值 {0:F2} GiB）' -f ($Round.FirstInGame / 1GB)
    }
    $exitText = if ($null -ne $lobby) { '{0:F2} GiB' -f ($lobby / 1GB) } else { '未取得' }
    $peakText = if ($null -ne $peak) { '{0:F2} GiB' -f ($peak / 1GB) } else { '未取得' }
    Write-Diagnostic 'vram' 'round_summary' @{
        message = '第 {0} 場，進場 {1}，離場 {2}，採樣峰值 {3}' -f $Round.Number, $entryText, $exitText, $peakText
        mode = $Round.Mode
    }
    if (-not $Observe) { Update-VramTrend }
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
    if ($null -ne $Value -and ([double]::IsNaN($Value) -or [double]::IsInfinity($Value) -or $Value -lt 0.1 -or $Value -gt 128)) {
        throw 'Invalid restart threshold.'
    }
    $stored = if ($null -eq $Value) { 'Off' }
    else { ([double]$Value).ToString([Globalization.CultureInfo]::InvariantCulture) }
    if ($Portable) {
        [IO.Directory]::CreateDirectory($observationRoot) | Out-Null
        [IO.File]::WriteAllText($portableThresholdPath, $stored, [Text.UTF8Encoding]::new($false))
    } else {
        [Microsoft.Win32.Registry]::SetValue($settingsKey, 'RestartGiB', $stored)
    }
    $state.RestartGiB = $Value
    if ($null -ne $state.ArmedAt -and $state.Round) { $state.Round.Completed = $true }
    $state.ArmedAt = $null
    $state.SampleEpoch++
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
    if ($state.LiveSamples.Count -ge 4096) { $state.LiveSamples.RemoveAt(0) }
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
        if ($Observe) {
            $area.AxisX.Title = '採樣序號'
            if ($state.LiveSamples.Count) {
                $first = $state.LiveSamples[0].Number
                while ($series.Points.Count -and $series.Points[0].XValue -lt $first) { $series.Points.RemoveAt(0) }
                $last = if ($series.Points.Count) { $series.Points[$series.Points.Count - 1].XValue } else { $first - 1 }
                $start = [int][Math]::Max(0, $last - $first + 1)
                for ($i = $start; $i -lt $state.LiveSamples.Count; $i++) {
                    $sample = $state.LiveSamples[$i]
                    $n = $series.Points.AddXY([double]$sample.Number, [double]($sample.Used / 1GB))
                    $series.Points[$n].ToolTip = '{0:HH:mm:ss}｜第 {1} 場｜{2}｜{3:F2} GiB' -f $sample.Time, $sample.Round, $sample.Phase, ($sample.Used / 1GB)
                }
            }
            $title = if ($series.Points.Count) { '顯存即時趨勢｜對局與離場採樣' } else { '等待進場與首次顯存採樣' }
            if (-not $chart.Titles.Count) { [void]$chart.Titles.Add($title) }
            elseif ($chart.Titles[0].Text -ne $title) { $chart.Titles[0].Text = $title }
            return
        }
        $series.Points.Clear()
        $chart.Titles.Clear()
        $area.AxisY.StripLines.Clear()
        $latest = if ($state.Trend.Count) { $state.Trend[$state.Trend.Count - 1] } else { $null }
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

function Invoke-SteamLifecycle {
    if ($null -ne $state.SteamWaitUntil) {
        $now = $clock.Elapsed.TotalSeconds
        $steamState = Get-SteamPubgState
        if ($steamState.Running -eq 1 -and -not $state.ClosingGame -and (Get-Game)) {
            $state.SteamWaitUntil = $null
            $state.SteamReadyAt = $null
            return $false
        }
        $ready = $steamState.Running -eq 0 -and $steamState.Updating -eq 0 -and
            (-not $state.ClosingGame -or $state.ClosingGame.HasExited)
        if (-not $ready) { $state.SteamReadyAt = $null }

        if ($ready -and $null -ne $state.SteamReadyAt -and $now - $state.SteamReadyAt -ge 0.250) {
            $state.SteamWaitUntil = $null
            $state.SteamReadyAt = $null
            $state.ClosingGame = $null
            Set-RestartStage 'launch_request' 'Steam readiness confirmed. Sending one launch request'
            try {
                Start-PubgThroughSteam
                Set-RestartStage 'game_window' 'Launch requested. Waiting for Steam and PUBG window'
            } catch {
                if ($state.RestartAttempt) {
                    Set-RestartStage 'launch_request' ('Steam launch request failed: ' + $_.Exception.Message) 'failed'
                } else { Set-Status ('PUBG | Error: ' + $_.Exception.Message) }
            }
        } elseif ($now -ge $state.SteamWaitUntil) {
            $state.SteamWaitUntil = $null
            $state.SteamReadyAt = $null
            $state.ClosingGame = $null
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
        return $true
    }

    if ($clock.Elapsed.TotalSeconds -lt $state.QuietUntil) { return $true }
    if ($null -ne $state.LaunchUntil) {
        $launchSteam = Get-SteamPubgState
        if ($launchSteam.Running -eq 1 -and $launchSteam.Updating -ne 1 -and (Get-Game)) {
            $state.LaunchUntil = $null
            if ($state.RestartAttempt) {
                Set-RestartStage 'game_window' 'Restart completed. PUBG game window detected' 'completed'
            } else {
                Write-Diagnostic 'steam_restart' 'game_window' @{ running = $launchSteam.Running }
                Set-Status 'PUBG | Game window detected'
            }
        } elseif ($clock.Elapsed.TotalSeconds -ge $state.LaunchUntil) {
            $state.LaunchUntil = $null
            $state.LaunchError = $true
            $message = 'PUBG startup timed out after 180 seconds. Check Steam and retry manually.'
            if ($state.RestartAttempt) { Set-RestartStage 'game_window' $message 'failed' }
            else { Write-Diagnostic 'steam_restart' 'launch_timeout' @{ message = $message } -Level error; Set-Status $message }
        } else {
            if ($launchSteam.Updating -eq 1) { Set-Status 'PUBG | Steam 正在更新遊戲' }
            else { Set-Status 'PUBG | 等待 Steam 與遊戲視窗' }
            return $true
        }
    }
    return $false
}

function Invoke-Monitor {
    if (Invoke-SteamLifecycle) { return }
    $game = Get-Game
    if (-not $game) {
        $state.GpuPending = $false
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
        $state.SampleEpoch++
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
        $state.GpuPending = $false
        $state.SampleEpoch++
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
        Invoke-InGame -Game $game -Match $match -NowMs $nowMs
    } else {
        Invoke-RoundExit -Game $game -Started $started -Phase $phase -Match $match -NowMs $nowMs
    }
}

function Invoke-InGame {
    param($Game, $Match, [long]$NowMs)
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
    $memory = Read-RoundMemory $game.Id $round
    if ($state.GpuPending) { $round.Attempts--; return }
    $nowMs = $clock.ElapsedMilliseconds
    $round.NextAt = if ($Observe) { $nowMs + 30000 } else { $nowMs + 120000 }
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

function Invoke-RoundExit {
    param($Game, $Started, [string]$Phase, $Match, [long]$NowMs)

    $round = $state.Round
    if ($phase -ne 'Exit logged' -or
        -not $round -or $round.Match -ne $match -or $round.Completed) {
        if ($null -ne $state.ArmedAt) {
            Write-Diagnostic 'close_gate' 'restart_cancelled' @{ reason = 'exit_state_changed'; phase = $phase }
        }
        $state.ArmedAt = $null
        $state.GpuPending = $false
        return
    }
    if ($null -eq $round.ExitAt) {
        $round.ExitAt = $nowMs
        $round.Probe = $null
        if ($null -ne $state.RestartGiB) {
            Write-Diagnostic 'close_gate' 'exit_confirmation_started' @{ round = $round.Number; phase = $phase; delay_ms = 5000 }
        }
    }
    if ($nowMs - $round.ExitAt -lt 5000) { return }
    if ($null -ne $state.ArmedAt -and $nowMs - $state.ArmedAt -lt 5000) { return }

    $memory = Read-RoundMemory $game.Id $round
    if ($state.GpuPending) { return }
    $nowMs = $clock.ElapsedMilliseconds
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
    try { $finalPhase = Get-MatchLogState -Path $gameLog -Tail $state.LogTail -ForceRead }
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
    $state.ClosingGame = $currentGame
    $state.SteamWaitUntil = $clock.Elapsed.TotalSeconds + 20
    Set-RestartStage 'wait_steam' 'Close request accepted; waiting for Steam'
}

$settingsKey = 'HKEY_CURRENT_USER\Software\PUBG-VRAM-Guardian'
$observationRoot = if ($Portable) { Join-Path $PSScriptRoot 'Data' }
else { Join-Path $env:LOCALAPPDATA 'PUBG-Telemetry\Guardian' }
$portableThresholdPath = Join-Path $observationRoot 'restart-threshold.txt'
$restartGiB = $null
try {
    $saved = if ($Portable) {
        if ([IO.File]::Exists($portableThresholdPath)) {
            [IO.File]::ReadAllText($portableThresholdPath).Trim()
        }
    } else {
        [Microsoft.Win32.Registry]::GetValue($settingsKey, 'RestartGiB', $null)
    }
    $number = 0.0
    if ($saved -and [double]::TryParse($saved, [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and $number -ge 0.1 -and $number -le 128) {
        $restartGiB = $number
    }
} catch { Write-Warning ('Could not read the saved restart threshold: ' + $_.Exception.Message) }

$sessionId = (Get-Process -Id $PID).SessionId
$gameLog = Join-Path $env:LOCALAPPDATA 'TslGame\Saved\Logs\TslGame.log'
$clock = [Diagnostics.Stopwatch]::StartNew()
$state = @{
    GameId = $null; GameStarted = $null; GameProcess = $null
    GpuWork = $null; GpuRunspace = $null; GpuPending = $false; SampleEpoch = 0L
    LogTail = @{}
    ArmedAt = $null; RestartGiB = $restartGiB
    RestartSequence = 0; RestartAttempt = $null; LastRestartResult = $null
    SteamWaitUntil = $null; SteamReadyAt = $null; QuietUntil = 0; LaunchError = $false
    LaunchUntil = $null; ClosingGame = $null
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
                    [Globalization.CultureInfo]::CurrentCulture, [ref]$value) -or [double]::IsNaN($value) -or [double]::IsInfinity($value) -or $value -lt 0.1 -or $value -gt 128) {
                [void][Windows.Forms.MessageBox]::Show('請輸入 0.1 到 128 GiB。', '顯存監控重啟助手')
                return
            }
            Set-RestartLimit $value
        } catch {
            Write-MenuError $_
        }
    })
    $offOption.add_Click({
        try { Set-RestartLimit $null }
        catch {
            Write-MenuError $_
        }
    })
    $adoptOption.add_Click({
        try {
            $suggested = Get-SuggestedThreshold
            if ($null -ne $suggested) { Set-RestartLimit $suggested }
        } catch {
            Write-MenuError $_
        }
    })
    $trendItem = $menu.Items.Add('本次顯存趨勢')
    $trendItem.add_Click({
        try { Show-VramTrend }
        catch {
            Write-MenuError $_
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
            Write-MenuError $_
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
            $state.SampleEpoch++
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
                $state.LaunchUntil = $null
                $state.ClosingGame = $null
                Set-RestartStage $state.RestartAttempt.Stage $_.Exception.Message 'failed'
            } else { Set-Status ('PUBG | Error: ' + $_.Exception.Message) }
        } finally {
            $timer.Interval = 2000
            if (($null -ne $state.SteamWaitUntil -and $null -ne $state.SteamReadyAt) -or $state.ClosingGame) { $timer.Interval = 250 }
            elseif ($null -ne $state.ArmedAt -or $state.GpuPending) { $timer.Interval = 1000 }
            $timer.Start()
        }
    })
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
            $state.SteamWaitUntil = $clock.Elapsed.TotalSeconds + 900
            Set-Status 'PUBG | Steam 正在更新遊戲'
        } elseif ($steam.Running -eq 1) {
            $state.LaunchUntil = $clock.Elapsed.TotalSeconds + 180
        } else {
            Set-Status 'PUBG | Steam 狀態無法確認，請從 Steam 啟動遊戲'
        }
    }
    $timer.Start()
    [System.Windows.Forms.Application]::Run($context)
} finally {
    if ($state.RestartAttempt) { Set-RestartStage $state.RestartAttempt.Stage 'Assistant exited before restart completed' 'cancelled' }
    if ($timer) { $timer.Dispose() }
    Close-GpuWorker
    Save-VramTrendImage
    if ($state.TrendWindow -and -not $state.TrendWindow.IsDisposed) { $state.TrendWindow.Dispose() }
    if ($tray) { $tray.Visible = $false; $tray.Dispose() }
    if ($menu) { $menu.Dispose() }
    if ($context) { $context.Dispose() }
    if ($state.Round -and -not $state.Round.SummarySaved) { Save-RoundSummary $state.Round $null }
    Complete-GameDiagnostic 'guardian_exited'
    Disable-DiagnosticLog
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
