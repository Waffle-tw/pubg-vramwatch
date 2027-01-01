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
    if ($AdapterInstance) { $arguments += ' -AdapterInstance ' + $AdapterInstance }
    if ($AdapterName) { $arguments += ' -AdapterName "' + $AdapterName + '"' }
    $shortcutName = 'PUBG VRAMWatch.lnk'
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
        if (-not $state.GameProcess.HasExited) {
            Initialize-PubgWindowEvents
            if ([VRAMWatch.WindowFocus]::IsWindow($state.GameProcess.MainWindowHandle)) { return $state.GameProcess }
        }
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
            public ulong SharedBytes { get; set; }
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
                            SharedBytes = info.SharedSystemMemory.ToUInt64(),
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
                SharedCapacity = $adapter.SharedBytes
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
    $namePattern = '^VRAM-\d{8}-\d{4}(?:-\d+)?\.log
        Where-Object {
            $_.Name -match $namePattern -and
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

function Open-DiagnosticLog {
    if ($state.ObservationWriter -or $state.ObservationLimitReached) { return }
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
}

$diagnosticLabels = @{
    assistant_started = '助手啟動'; start = '開始記錄'; end = '停止記錄'
    session_start = '偵測到 PUBG 開啟'; game_window_gone = 'PUBG 視窗已關閉'
    phase_changed = '助手判定遊戲狀態'; vram_sample = '顯存取樣'
    game_log_read_failed = '無法讀取遊戲日誌，暫停本次離場判定'
    exit_recheck_failed = '離場複查失敗，已取消重啟'
    monitor_error = '監控流程發生例外'
    diagnostic_start_failed = '無法開啟日誌'
    platform_detected = '確認顯存平台'; stutter_marked = '卡頓標記'
    restart_status = 'Steam 重啟狀態'
    round_summary = '已記錄逐場顯存'; gpu_query_failed = '顯卡計數器讀取失敗'
    restart_cancelled = '取消重啟'; session_end = '本次遊玩結束'
    threshold_changed = '已更新重啟門檻'; launch_request_failed = 'Steam 啟動請求失敗'
    game_log_read_resumed = '已恢復讀取遊戲日誌'; restart_skipped = '本場不重啟'
    exit_recheck_started = '等待離場複查'; close_skipped = '略過關閉遊戲'
}

$diagnosticCategories = @{
    assistant = '助手'; play_state = '遊戲'; vram = '顯存'
    close_gate = '重啟'; steam_restart = '啟動'
}

function Write-Diagnostic {
    param(
        [ValidateSet('play_state', 'vram', 'close_gate', 'steam_restart', 'assistant')]
        [string]$Block,
        [string]$Kind,
        [System.Collections.IDictionary]$Data,
        [ValidateSet('info', 'warn', 'error')][string]$Level = 'info'
    )
    if (-not $Observe) { return }
    $message = if ($Data.message) { ([string]$Data.message -replace '[\r\n]+',' ').Trim() }
    elseif ($diagnosticLabels.ContainsKey($Kind)) { $diagnosticLabels[$Kind] }
    else { $Kind.Replace('_',' ') }
    $flat = @{}
    foreach ($key in $Data.Keys) {
        if ($Data[$key] -is [System.Collections.IDictionary]) {
            foreach ($subkey in $Data[$key].Keys) { $flat["$key.$subkey"] = $Data[$key][$subkey] }
        } else { $flat[$key] = $Data[$key] }
    }
    $details = foreach ($key in ($flat.Keys | Sort-Object)) {
        if ($key -eq 'message') { continue }
        $value = $flat[$key]
        if ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) { continue }
        if ($key -like '*_bytes') {
            $key = $key -replace '_bytes$', '_gib'
            $value = ([double]$value / 1GB).ToString('F2', [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($value -is [IFormattable]) {
            $value = $value.ToString($null, [Globalization.CultureInfo]::InvariantCulture)
        } else {
            $value = [string]$value -replace '[\r\n]+',' '
        }
        if ($value -match '[\s="|\\]') { $value = ConvertTo-Json -InputObject $value -Compress }
        '{0}={1}' -f $key, $value
    }
    $category = if ($Level -eq 'info') { $diagnosticCategories[$Block] } else { "$Block.$Kind" }
    $line = '[{0:yyyy-MM-dd HH:mm:ss.fff zzz}] [{1}] [{2}] {3}' -f
        (Get-Date), $Level.ToUpperInvariant(), $category, $message
    if ($details) { $line += ' | ' + ($details -join '  ') }
    try { [Console]::WriteLine($line) } catch {}
    if ($Level -eq 'info') { return }
    try {
        Open-DiagnosticLog
        if (-not $state.ObservationWriter) { return }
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
    $tooltip = "VRAMWatch｜$modeLabel`n$Message"
    $tooltip = $tooltip.Substring(0, [Math]::Min(63, $tooltip.Length))
    if ($tray.Text -ne $tooltip) { $tray.Text = $tooltip }
    if ($statusItem.Text -ne $Message) {
        $statusItem.Text = $Message
        if ($Observe) { Write-Diagnostic 'assistant' 'status_changed' @{ message = $Message } }
    }
}

function Write-MenuError {
    param($ErrorRecord)
    Write-Diagnostic 'assistant' 'menu_or_startup_error' @{ message = $ErrorRecord.Exception.Message; line = $ErrorRecord.InvocationInfo.ScriptLineNumber } -Level error
    Set-Status ('PUBG | Error: ' + $ErrorRecord.Exception.Message)
}

function Test-SteamClientRunning {
    [bool](Get-Process -Name steam -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $sessionId } | Select-Object -First 1)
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

function Initialize-PubgWindowEvents {
    if ('VRAMWatch.WindowFocus' -as [type]) { return }
    Add-Type -Namespace VRAMWatch -Name WindowFocus -MemberDefinition @'
private delegate void WindowEvent(System.IntPtr hook, uint eventId, System.IntPtr hwnd,
    int objectId, int childId, uint threadId, uint eventTime);
private static WindowEvent callback;
private static System.Runtime.InteropServices.GCHandle callbackRoot;
private static System.IntPtr showHook;

[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
private static extern System.IntPtr SetWinEventHook(uint firstEvent, uint lastEvent,
    System.IntPtr module, WindowEvent handler, uint process, uint thread, uint flags);
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
private static extern bool UnhookWinEvent(System.IntPtr hook);
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool IsWindowVisible(System.IntPtr hwnd);

[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool IsWindow(System.IntPtr hwnd);
[System.Runtime.InteropServices.DllImport("user32.dll")]
private static extern uint GetWindowThreadProcessId(System.IntPtr hwnd, out uint processId);
public static uint GetWindowProcessId(System.IntPtr hwnd) {
    uint processId;
    GetWindowThreadProcessId(hwnd, out processId);
    return processId;
}
[System.Runtime.InteropServices.DllImport("user32.dll")]
private static extern System.IntPtr GetAncestor(System.IntPtr hwnd, uint flags);

[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
private struct WindowRect { public int Left, Top, Right, Bottom; }
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
private struct MonitorInfo {
    public int Size;
    public WindowRect Monitor, Work;
    public uint Flags;
}
[System.Runtime.InteropServices.DllImport("user32.dll")]
private static extern bool GetWindowRect(System.IntPtr hwnd, out WindowRect bounds);
[System.Runtime.InteropServices.DllImport("user32.dll")]
private static extern System.IntPtr MonitorFromWindow(System.IntPtr hwnd, uint flags);
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Auto)]
private static extern bool GetMonitorInfo(System.IntPtr monitor, ref MonitorInfo info);

public static int[] GetWindowDimensions(System.IntPtr hwnd) {
    WindowRect bounds;
    var monitor = new MonitorInfo();
    monitor.Size = System.Runtime.InteropServices.Marshal.SizeOf(typeof(MonitorInfo));
    if (!GetWindowRect(hwnd, out bounds) || !GetMonitorInfo(MonitorFromWindow(hwnd, 2), ref monitor))
        return null;
    return new[] { bounds.Right - bounds.Left, bounds.Bottom - bounds.Top,
        monitor.Monitor.Right - monitor.Monitor.Left, monitor.Monitor.Bottom - monitor.Monitor.Top };
}
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool IsIconic(System.IntPtr hwnd);
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
private static extern int GetClassName(System.IntPtr hwnd, System.Text.StringBuilder name, int capacity);

public static string ReadWindowClass(System.IntPtr hwnd) {
    var name = new System.Text.StringBuilder(256);
    return GetClassName(hwnd, name, name.Capacity) > 0 ? name.ToString() : "-";
}

public static void Watch(System.Action<System.IntPtr> onVisibleWindow) {
    if (showHook != System.IntPtr.Zero) return;
    const uint EVENT_OBJECT_SHOW = 0x8002;
    const uint EVENT_OBJECT_LOCATIONCHANGE = 0x800B;
    const uint WINEVENT_SKIPOWNPROCESS = 0x0002;
    const uint GA_ROOT = 2;
    callback = (hook, eventId, hwnd, objectId, childId, threadId, eventTime) => {
        if (objectId == 0 && childId == 0 && hwnd != System.IntPtr.Zero &&
            (eventId == EVENT_OBJECT_SHOW || eventId == EVENT_OBJECT_LOCATIONCHANGE) &&
            IsWindowVisible(hwnd) && GetAncestor(hwnd, GA_ROOT) == hwnd)
            onVisibleWindow(hwnd);
    };
    callbackRoot = System.Runtime.InteropServices.GCHandle.Alloc(callback);
    showHook = SetWinEventHook(EVENT_OBJECT_SHOW, EVENT_OBJECT_LOCATIONCHANGE, System.IntPtr.Zero,
        callback, 0, 0, WINEVENT_SKIPOWNPROCESS);
    if (showHook == System.IntPtr.Zero) {
        int error = System.Runtime.InteropServices.Marshal.GetLastWin32Error();
        StopWatching();
        throw new System.ComponentModel.Win32Exception(error);
    }
}

public static void StopWatching() {
    if (showHook != System.IntPtr.Zero && UnhookWinEvent(showHook))
        showHook = System.IntPtr.Zero;
    if (showHook == System.IntPtr.Zero && callbackRoot.IsAllocated) {
        callbackRoot.Free();
        callback = null;
    }
}
'@
}

function Write-PubgLaunchTrace {
    param([string]$Message, [string]$Level = 'info')
    Write-Diagnostic 'steam_restart' 'startup_window' @{ message = $Message } -Level $Level
}

function Confirm-PubgLaunchWindow {
    param($Game, [IntPtr]$Handle)
    if ([VRAMWatch.WindowFocus]::GetWindowProcessId($Handle) -ne $Game.Id -or
        -not [VRAMWatch.WindowFocus]::IsWindowVisible($Handle) -or
        [VRAMWatch.WindowFocus]::IsIconic($Handle)) { return }
    $size = [VRAMWatch.WindowFocus]::GetWindowDimensions($Handle)
    if (-not $size -or $size[0] -le 0 -or $size[1] -le 0) { return }
    if ($size[0] * 3 -lt $size[2] -and $size[1] * 3 -lt $size[3]) {
        if (-not $state.LastSmallLaunchWindow) {
            $state.LastSmallLaunchWindow = $Handle
            Write-PubgLaunchTrace '已略過小型啟動畫面。'
        }
        return
    }
    if ([VRAMWatch.WindowFocus]::ReadWindowClass($Handle) -ne 'UnrealWindow') { return }
    if ($state.LaunchWindowGame) { return }
    $state.LaunchWindowGame = $Game
    Stop-PubgLaunchWindowWatch
    Write-PubgLaunchTrace "確認 PUBG 主視窗，HWND=$Handle，尺寸=$($size[0])×$($size[1])"
}

function Stop-PubgLaunchWindowWatch {
    if ('VRAMWatch.WindowFocus' -as [type]) { [VRAMWatch.WindowFocus]::StopWatching() }
    $state.LaunchWindowHookActive = $false
}

function Watch-PubgLaunchWindow {
    param([int]$TimeoutSeconds = 180)
    Stop-PubgLaunchWindowWatch
    $state.LaunchWindowGame = $null
    $state.LaunchWindowHookActive = $false
    $state.LastSmallLaunchWindow = [IntPtr]::Zero
    Write-PubgLaunchTrace "開始等待 PUBG 視窗通知，等候上限 $TimeoutSeconds 秒。"
    try {
        Initialize-PubgWindowEvents
        [VRAMWatch.WindowFocus]::Watch([Action[IntPtr]]{
            param([IntPtr]$Handle)
            try {
                if ($state.LaunchWindowGame -or
                    [VRAMWatch.WindowFocus]::ReadWindowClass($Handle) -ne 'UnrealWindow') { return }
                $ownerId = [VRAMWatch.WindowFocus]::GetWindowProcessId($Handle)
                if ($ownerId -eq 0) { return }
                $game = Get-Process -Id $ownerId -ErrorAction SilentlyContinue
                if ($game -and $game.ProcessName -eq 'TslGame' -and $game.SessionId -eq $sessionId) {
                    Confirm-PubgLaunchWindow $game $Handle
                }
            } catch {
                Stop-PubgLaunchWindowWatch
                Write-PubgLaunchTrace ('視窗事件處理失敗。' + $_.Exception.Message) -Level error
            }
        })
        $state.LaunchWindowHookActive = $true
    } catch {
        Stop-PubgLaunchWindowWatch
        Write-PubgLaunchTrace ('無法註冊視窗顯示通知。' + $_.Exception.Message) -Level error
    }
}

function Start-PubgThroughSteam {
    param([switch]$StartClient)
    $timeoutSeconds = if ($StartClient) { 300 } else { 180 }
    $state.LaunchTimeoutSeconds = $timeoutSeconds
    $state.LaunchError = $true
    $state.LaunchUntil = $clock.Elapsed.TotalSeconds + $timeoutSeconds
    Watch-PubgLaunchWindow -TimeoutSeconds $timeoutSeconds
    try {
        if ($StartClient) {
            $steamInstall = Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue
            $steamExe = $steamInstall.SteamExe
            if (-not $steamExe -and $steamInstall.SteamPath) {
                $steamExe = Join-Path $steamInstall.SteamPath 'steam.exe'
            }
            if (-not $steamExe -or -not (Test-Path -LiteralPath $steamExe -PathType Leaf)) {
                throw '找不到 Steam 用戶端，請確認 Steam 已安裝。'
            }
            Start-Process -FilePath $steamExe -ArgumentList '-silent', '-applaunch', '578080' -ErrorAction Stop
        } else {
            Start-Process 'steam://rungameid/578080' -ErrorAction Stop
        }
    }
    catch {
        $state.LaunchUntil = $null
        Stop-PubgLaunchWindowWatch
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
    if ($StartClient) { Set-Status 'PUBG | 等待 Steam 啟動與遊戲視窗' }
    else { Set-Status 'PUBG | Steam launch requested' }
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
            if ($sameRequest) {
                if ($work.Pipeline.Streams.Error.Count) { throw $work.Pipeline.Streams.Error[0] }
                if ($_.Exception.InnerException -and $_.Exception.InnerException.ErrorRecord) {
                    throw $_.Exception.InnerException.ErrorRecord
                }
                throw
            }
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
        $identity = '{0}/{1:o}' -f $GameId, $state.GameStarted
        $key = '{0}/{1:o}/{2}' -f $identity, $Round.Match, $state.SampleEpoch
        $memory = Get-AsyncAdapterMemory -GameId $GameId -Key $key -GameIdentity $identity
        if ($state.GpuPending) { return }
        if (-not $memory) { throw 'GPU unavailable or ambiguous. Use -ListAdapters.' }
        if ($Round.Adapter -and $Round.Adapter -ne $memory.Name) { throw 'GPU adapter changed within the round.' }
        $Round.Adapter = $memory.Name
        if ($state.DetectedAdapter.Name -ne $memory.Name) {
            $state.DetectedAdapter = @{ Name = $memory.Name; Model = $memory.Model; Capacity = $memory.Capacity }
            $selection = if ($AdapterInstance -or $AdapterName) { '已確認指定顯卡' } else { '已自動辨識遊玩顯卡' }
            Write-Diagnostic 'vram' 'adapter_detected' @{
                message = ('{0}：{1}' -f $selection, $memory.Model); dedicated_capacity_bytes = $memory.Capacity
            }
        }
        $state.LastMemorySample = [ordered]@{
            dedicated_bytes = $memory.DedicatedUsage; shared_bytes = $memory.SharedUsage
            sample_ms = $clock.ElapsedMilliseconds; round = $Round.Number
        }
        return $memory
    } catch {
        $state.GpuPending = $false
        $state.LastMemorySample = $null
        $timedOut = $_.FullyQualifiedErrorId -like 'HRESULT 0x40004*' -or
            $_.CategoryInfo.Category -eq 'OperationTimeout' -or $_.Exception.Message -match '已逾時|timed? out'
        if ($timedOut) { return }
        $detail = $_.Exception.Message.Trim()
        Write-Diagnostic 'vram' 'gpu_query_failed' @{
            message = '第 {0} 場顯存採樣失敗。{1}，已略過此次讀值' -f $Round.Number, $detail
            error_id = $_.FullyQualifiedErrorId
            line = $_.InvocationInfo.ScriptLineNumber
        } -Level error
        Set-Status 'PUBG | 無法確認顯卡讀值'
    }
}

function Save-RoundSummary {
    param([hashtable]$Round)
    if ($Round.SummarySaved) { return }
    $Round.SummarySaved = $true
    $count = $Round.Samples.Count
    if ($count -lt 3) {
        Write-Diagnostic 'vram' 'round_summary' @{
            message = '第 {0} 場，只有 {1} 筆有效樣本，略過本場' -f $Round.Number, $count
            attempts = $Round.Attempts; mode = $Round.Mode
        }
        return
    }

    $baseline = @($Round.Samples | Select-Object -First 3)
    $Round.SampleUsed = [long]($baseline | Measure-Object -Property DedicatedUsage -Average).Average
    Add-LiveVramSample $Round $Round.Samples.ToArray()
    Write-Diagnostic 'vram' 'round_summary' @{
        message = '第 {0} 場，已保存前三筆基準與 {1} 筆後段樣本' -f $Round.Number, ($count - 3)
        attempts = $Round.Attempts; mode = $Round.Mode
        baseline_bytes = $Round.SampleUsed
    }
}

function Set-RestartLimit {
    param($Value, [switch]$StableUsage)
    if ($null -ne $Value -and ([double]::IsNaN($Value) -or [double]::IsInfinity($Value) -or $Value -lt 0.1 -or $Value -gt 128)) {
        throw 'Invalid restart threshold.'
    }
    $stored = if ($StableUsage) {
        'Stable80:' + ([double]$Value).ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    }
    elseif ($null -eq $Value) { 'Off' }
    else { ([double]$Value).ToString([Globalization.CultureInfo]::InvariantCulture) }
    if ($Portable) {
        [IO.Directory]::CreateDirectory($observationRoot) | Out-Null
        [IO.File]::WriteAllText($portableThresholdPath, $stored, [Text.UTF8Encoding]::new($false))
    } else {
        [Microsoft.Win32.Registry]::SetValue($settingsKey, 'RestartGiB', $stored)
    }
    $state.RestartGiB = $Value
    $state.RestartStable80 = [bool]$StableUsage
    if ($null -ne $state.ArmedAt -and $state.Round) { $state.Round.Completed = $true }
    $state.ArmedAt = $null
    $state.SampleEpoch++
    Write-Diagnostic 'close_gate' 'threshold_changed' @{ threshold_gib = $Value; stable_80 = [bool]$StableUsage }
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
        $form.Size = [Drawing.Size]::new(800, 640)
        $form.StartPosition = 'CenterScreen'
        $chart = [Windows.Forms.DataVisualization.Charting.Chart]::new()
        $chart.Dock = 'Fill'
        $form.Controls.Add($chart)
        $saveButton = [Windows.Forms.Button]::new()
        $saveButton.Text = '儲存圖表（PNG）'
        $saveButton.Dock = 'Bottom'
        $saveButton.Height = 34
        $form.Controls.Add($saveButton)
        $saveButton.add_Click({ Save-VramTrendImage })
        $panels = @(
            @{ Name = 'Dedicated'; Label = '專用顯存（GB）'; Color = [Drawing.Color]::RoyalBlue; Marker = 'Circle' }
            @{ Name = 'Shared'; Label = '共用 GPU 記憶體（GB）'; Color = [Drawing.Color]::DarkOrange; Marker = 'Diamond' }
        )
        foreach ($panel in $panels) {
            $area = [Windows.Forms.DataVisualization.Charting.ChartArea]::new($panel.Name)
            $chart.ChartAreas.Add($area)
            $area.AxisX.Title = '場次'
            $area.AxisX.Interval = 1
            $area.AxisY.Title = $panel.Label
            $area.AxisY.LabelStyle.Format = '0.#'
            $area.AxisY.Minimum = 0
            $trend = [Windows.Forms.DataVisualization.Charting.Series]::new($panel.Name + 'Trend')
            $chart.Series.Add($trend)
            $trend.ChartArea = $panel.Name
            $trend.ChartType = 'Line'
            $trend.Color = $panel.Color
            $trend.BorderWidth = 2
            $trend.MarkerStyle = $panel.Marker
            $trend.EmptyPointStyle.Color = [Drawing.Color]::Transparent

            $series = [Windows.Forms.DataVisualization.Charting.Series]::new($panel.Name)
            $chart.Series.Add($series)
            $series.ChartArea = $panel.Name
            $series.ChartType = 'Point'
            $series.Color = $panel.Color
            $series.MarkerStyle = $panel.Marker
        }
        $state.TrendWindow = $form
        $state.TrendChart = $chart
        $chart.add_SizeChanged({ Update-VramTrend })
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
    if (-not $state.LiveSamples.Count) { Set-Status 'PUBG | 尚無圖表資料'; return }
    $dialog = $null
    try {
        Show-VramTrend -Hidden
        $dialog = [Windows.Forms.SaveFileDialog]::new()
        $dialog.Title = '儲存顯存趨勢圖表'
        $dialog.FileName = 'Trend-{0:yyyyMMdd-HHmmssfff}-{1}.png' -f (Get-Date), $PID
        $dialog.Filter = 'PNG 圖片 (*.png)|*.png'
        $dialog.DefaultExt = 'png'
        $dialog.AddExtension = $true
        $dialog.OverwritePrompt = $true
        $dialog.RestoreDirectory = $true
        if ($dialog.ShowDialog($state.TrendWindow) -ne [Windows.Forms.DialogResult]::OK) { return }

        $path = $dialog.FileName
        $chart = $state.TrendChart
        if (-not $state.TrendWindow.Visible) { $chart.Size = [Drawing.Size]::new(1600, 850) }
        $chart.SaveImage($path, [Windows.Forms.DataVisualization.Charting.ChartImageFormat]::Png)
        Set-Status 'PUBG | 圖表已儲存'
        Write-Diagnostic 'vram' 'trend_saved' @{ message = '顯存圖表已儲存'; path = $path }
    } catch {
        $message = $_.Exception.Message
        Write-Diagnostic 'vram' 'trend_save_failed' @{ message = $message } -Level error
        [void][Windows.Forms.MessageBox]::Show($message, '無法儲存顯存圖表')
    } finally {
        if ($dialog) { $dialog.Dispose() }
    }
}

function Add-LiveVramSample {
    param($Round, [object[]]$Samples)
    if ($state.LiveSamples.Count -ge 4096) { $state.LiveSamples.RemoveAt(0) }
    $state.TrendDedicatedCapacity = [Math]::Max([long]$state.TrendDedicatedCapacity, [long]$Samples[0].Capacity)
    $state.TrendSharedCapacity = [Math]::Max([long]$state.TrendSharedCapacity, [long]$Samples[0].SharedCapacity)
    $state.LiveSamples.Add([pscustomobject]@{
        Round = $Round.Number
        Samples = $Samples
    })
    Update-VramTrend
}

function Update-VramTrend {
    if (-not $state.TrendWindow -or $state.TrendWindow.IsDisposed) { return }
    $chart = $state.TrendChart
    try {
        $area = $chart.ChartAreas['Dedicated']
        $sharedArea = $chart.ChartAreas['Shared']
        $series = $chart.Series['Dedicated']
        $sharedSeries = $chart.Series['Shared']
        if ($state.TrendDedicatedCapacity -gt 0) { $area.AxisY.Maximum = $state.TrendDedicatedCapacity / 1GB }
        if ($state.TrendSharedCapacity -gt 0) { $sharedArea.AxisY.Maximum = $state.TrendSharedCapacity / 1GB }
        if ($state.LiveSamples.Count) {
            $first = $state.LiveSamples[0].Round
            $end = $state.LiveSamples[$state.LiveSamples.Count - 1].Round
            $visibleWidth = [Math]::Max(1, $chart.ClientSize.Width - 110)
            $span = $end - $first + 2
            $compact = $visibleWidth / $span -lt 18
            $labelInterval = [Math]::Max(1, [Math]::Ceiling(64 * $span / $visibleWidth))
            foreach ($panelArea in $area, $sharedArea) {
                $panelArea.AxisX.Minimum = $first
                $panelArea.AxisX.Maximum = $end + 1
                $panelArea.AxisX.Interval = $labelInterval
            }
            $modeChanged = $chart.Tag -ne $compact
            $chart.Tag = $compact
            foreach ($panelSeries in $series, $sharedSeries, $chart.Series['DedicatedTrend'], $chart.Series['SharedTrend']) {
                if ($modeChanged) { $panelSeries.Points.Clear() }
                while ($panelSeries.Points.Count -and $panelSeries.Points[0].XValue -lt $first) {
                    $panelSeries.Points.RemoveAt(0)
                }
            }
            $dedicatedTrend = $chart.Series['DedicatedTrend']
            $last = if ($dedicatedTrend.Points.Count) { $dedicatedTrend.Points[$dedicatedTrend.Points.Count - 1].XValue } else { $first - 1 }
            $start = $state.LiveSamples.Count
            while ($start -gt 0 -and $state.LiveSamples[$start - 1].Round -gt $last) { $start-- }
            for ($i = $start; $i -lt $state.LiveSamples.Count; $i++) {
                $group = $state.LiveSamples[$i]
                foreach ($panelSeries in $series, $sharedSeries) {
                    $metric = if ($panelSeries.Name -eq 'Dedicated') { 'DedicatedUsage' } else { 'SharedUsage' }
                    $samples = @($group.Samples | Where-Object { $null -ne $_.$metric })
                    if (-not $samples.Count) { continue }
                    $initial = @($group.Samples | Select-Object -First 3 | Where-Object { $null -ne $_.$metric })
                    if ($initial.Count -eq 3) {
                        $representative = ($initial | Measure-Object -Property $metric -Average).Average / 1GB
                        $trend = $chart.Series[$panelSeries.Name + 'Trend']
                        if ($trend.Points.Count) {
                            $previous = $trend.Points[$trend.Points.Count - 1].XValue
                            if ($group.Round -gt $previous + 1) {
                                $gap = $trend.Points.AddXY([double]($previous + 1), 0.0)
                                $trend.Points[$gap].IsEmpty = $true
                            }
                        }
                        $n = $trend.Points.AddXY([double]$group.Round, [double]$representative)
                        $range = $samples | Measure-Object -Property $metric -Minimum -Maximum
                        $trend.Points[$n].ToolTip = '第 {0} 場｜前三筆平均 {1:0.#} GB｜{2} 筆，最低 {3:0.#}、最高 {4:0.#} GB' -f
                            $group.Round, $representative, $samples.Count, ($range.Minimum / 1GB), ($range.Maximum / 1GB)
                    }
                    if ($compact -and $initial.Count -eq 3) { continue }
                    $later = @($group.Samples | Select-Object -Skip 3 | Where-Object { $null -ne $_.$metric })
                    foreach ($sample in $later) {
                        $n = $panelSeries.Points.AddXY([double]$group.Round, [double]($sample.$metric / 1GB))
                        $panelSeries.Points[$n].ToolTip = '{0:HH:mm:ss}｜第 {1} 場｜{2:0.#} GB' -f
                            $sample.Time, $group.Round, ($sample.$metric / 1GB)
                    }
                }
            }
        }
        $title = if (-not $chart.Series['DedicatedTrend'].Points.Count) { '等待進場與首次顯存採樣' }
        elseif ($chart.Tag) { '每場 GPU 記憶體｜代表讀值' }
        else { '每場 GPU 記憶體｜基準與後段採樣' }
        if (-not $chart.Titles.Count) { [void]$chart.Titles.Add($title) }
        elseif ($chart.Titles[0].Text -ne $title) { $chart.Titles[0].Text = $title }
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
        $launchGame = $state.LaunchWindowGame
        if ($launchGame -and $launchGame.HasExited) { $launchGame = $null }
        if ($launchSteam.Running -eq 1 -and $launchSteam.Updating -ne 1 -and $launchGame) {
            $state.LaunchUntil = $null
            if ($state.RestartAttempt) {
                Set-RestartStage 'game_window' 'Restart completed. PUBG game window detected' 'completed'
            } else {
                Set-Status 'PUBG | Game window detected'
            }
        } elseif ($clock.Elapsed.TotalSeconds -ge $state.LaunchUntil) {
            $state.LaunchUntil = $null
            Stop-PubgLaunchWindowWatch
            $state.LaunchError = $true
            Write-PubgLaunchTrace "啟動等待逾時，已收到 PUBG 視窗=$([bool]$launchGame)，Steam Running=$($launchSteam.Running)"
            $message = "PUBG startup timed out after $($state.LaunchTimeoutSeconds) seconds. Check Steam and retry manually."
            if ($state.RestartAttempt) { Set-RestartStage 'game_window' $message 'failed' }
            else { Write-Diagnostic 'steam_restart' 'launch_timeout' @{ message = $message } -Level error; Set-Status $message }
        } else {
            if (-not (Test-SteamClientRunning)) { Set-Status 'PUBG | 等待 Steam 啟動' }
            elseif ($launchSteam.Updating -eq 1) { Set-Status 'PUBG | Steam 正在更新遊戲' }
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
            Save-RoundSummary $state.Round
        }
        $state.LastMemorySample = $null
        $state.ArmedAt = $null
        $state.LogTail.Clear()
        if ($state.GameId) {
            $now = $clock.ElapsedMilliseconds
            if ($null -eq $state.GameWindowMissingSince) {
                $state.GameWindowMissingSince = $now
                return
            }
            if ($now - $state.GameWindowMissingSince -ge 1000) {
                Write-Diagnostic 'play_state' 'game_window_gone' @{ game_pid = $state.GameId }
                Complete-GameDiagnostic 'game_ended_without_guardian_close'
                $context.ExitThread()
            }
            return
        }
        if ((Get-SteamPubgState).Updating -eq 1) {
            Set-Status 'PUBG | Steam 正在更新遊戲'
            return
        }
        if ($state.LaunchError) { Set-Status 'PUBG | Steam launch failed. Open Steam to retry.' }
        else { Set-Status 'PUBG | Waiting for a unique game window' }
        return
    }

    $state.GameWindowMissingSince = $null
    $state.LaunchError = $false
    $started = $game.StartTime
    $newGame = $state.GameId -ne $game.Id -or $state.GameStarted -ne $started
    if ($newGame -or -not $state.DiagnosticOpen) {
        Complete-GameDiagnostic 'game_process_changed'
        $state.DiagnosticOpen = $true
        if ($state.LaunchWindowGame.Id -ne $game.Id) {
            Write-Diagnostic 'play_state' 'session_start' @{ game_pid = $game.Id; threshold_gib = $state.RestartGiB }
        }
    }
    if ($newGame) {
        $state.Round = $null
        if (-not $Observe) { Update-VramTrend }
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
            'In game' { if ($Observe) { '偵測到進場事件' } else { '偵測到進場事件，開始記錄顯存' } }
            'Exit logged' { '偵測到離場訊號' }
            default { '等待可辨識的進場訊號' }
        }
        Write-Diagnostic 'play_state' 'phase_changed' @{ message = $phaseMessage; game_pid = $game.Id; mode_alias = $state.LogTail.ModeAlias }
        Set-Status "PUBG | $phase"
    }

    if ($Observe) { return }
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
            Save-RoundSummary $state.Round
        }
        $state.MatchCount++
        $state.ArmedAt = $null
        $state.LastMemorySample = $null
        $state.Round = @{
            Match = $match; Number = $state.MatchCount; Mode = $state.LogTail.ModeAlias
            NextAt = $nowMs + 60000; SupplementalAt = $nowMs + 300000; Attempts = 0; Samples = [Collections.Generic.List[object]]::new()
            SampleUsed = $null; Completed = $false
        }
    }
    $round = $state.Round
    if ($round.SummarySaved -or ($nowMs -lt $round.NextAt -and -not $round.SamplePending)) { return }
    $memory = Read-RoundMemory $game.Id $round
    $round.SamplePending = $state.GpuPending
    if ($round.SamplePending) { return }
    $round.Attempts++
    if ($memory) {
        $round.Samples.Add([pscustomobject]@{
            DedicatedUsage = $memory.DedicatedUsage; SharedUsage = $memory.SharedUsage; Time = Get-Date
            Capacity = $memory.Capacity; SharedCapacity = $memory.SharedCapacity
        })
        if ($round.Samples.Count -ge 3) {
            if ($round.Samples.Count -eq 3) {
                $round.BaselineBytes = ($round.Samples | Measure-Object -Property DedicatedUsage -Average).Average
                $state.RestartReferenceGiB = $round.BaselineBytes / 1GB
            } elseif ($memory.DedicatedUsage -ge ($round.BaselineBytes + 128MB)) {
                $state.RestartReferenceGiB = [Math]::Max(
                    [double]$state.RestartReferenceGiB, [double]($memory.DedicatedUsage / 1GB))
            }
            $state.RestartReferenceReady = Test-StableVramRestart $round.Samples $null
        }
    }
    if ($round.Samples.Count -eq 5) {
        Save-RoundSummary $round
        return
    }

    $delay = if (-not $memory) { 45000 }
    elseif ($round.Samples.Count -lt 3) { 15000 }
    else { Get-Random -Minimum 28000 -Maximum 33001 }
    $round.NextAt = [Math]::Max([long]$round.NextAt, [long]($nowMs + $delay))
    if ($round.Samples.Count -eq 3) {
        $round.NextAt = [Math]::Max([long]$round.NextAt, [long]$round.SupplementalAt)
    }
}

function Test-StableVramRestart {
    param($Samples, $AppliedGiB)
    if ($Samples.Count -lt 3) { return $false }
    $recent = @($Samples | Select-Object -Last 3)
    $capacity = [long]$recent[0].Capacity
    if ($capacity -le 0) { return $false }
    $minimum = [Math]::Max([double]($capacity * 0.8), [double]($AppliedGiB * 1GB))
    foreach ($sample in $recent) {
        if ($sample.Capacity -ne $capacity -or $sample.DedicatedUsage -lt $minimum) {
            return $false
        }
    }
    $range = $recent | Measure-Object -Property DedicatedUsage -Minimum -Maximum
    return ($range.Maximum - $range.Minimum) -le 128MB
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
    $state.GpuPending = $false
    Save-RoundSummary $round
    if ($null -eq $round.SampleUsed) {
        $round.Completed = $true
        $state.ArmedAt = $null
        Write-Diagnostic 'close_gate' 'restart_skipped' @{ reason = 'no_in_game_sample'; round = $round.Number }
        Set-Status 'PUBG | 離場 | 無場內顯存樣本'
        return
    }
    if ($null -ne $state.ArmedAt -and $nowMs - $state.ArmedAt -lt 5000) { return }

    $used = [long]$round.SampleUsed
    $threshold = $state.RestartGiB
    $stableMode = $state.RestartStable80
    $eligible = if ($stableMode) { Test-StableVramRestart $round.Samples $threshold }
    else { $null -ne $threshold -and $used -ge ($threshold * 1GB) }
    if (-not $eligible) {
        if ($stableMode -or $null -ne $threshold) {
            $reason = if ($stableMode) { 'stable_80_not_met' } else { 'below_threshold' }
            Write-Diagnostic 'close_gate' 'restart_skipped' @{ reason = $reason; round = $round.Number; dedicated_bytes = $used; threshold_gib = $threshold }
        }
        $round.Completed = $true
        $state.ArmedAt = $null
        Set-Status ('PUBG | 離場 | 本場前三筆平均 {0:F2} GB' -f ($used / 1GB))
        return
    }
    if ($null -eq $state.ArmedAt) {
        $state.ArmedAt = $nowMs
        Write-Diagnostic 'close_gate' 'exit_recheck_started' @{ round = $round.Number; dedicated_bytes = $used; threshold_gib = $threshold; stable_80 = $stableMode; delay_ms = 5000 }
        Set-Status 'PUBG | 場內基準達標，等待離場複查'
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
        Write-Diagnostic 'close_gate' 'close_skipped' @{ reason = 'steam_running_not_verified'; game_pid = $game.Id } -Level warn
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
$observationRoot = if ($Portable) { Join-Path $PSScriptRoot 'Log' }
else { Join-Path $env:LOCALAPPDATA 'PUBG-VRAMWatch\Log' }
$portableThresholdPath = Join-Path $observationRoot 'restart-threshold.txt'
$restartGiB = $null
$restartStable80 = $false
try {
    $saved = if ($Portable) {
        if ([IO.File]::Exists($portableThresholdPath)) {
            [IO.File]::ReadAllText($portableThresholdPath).Trim()
        }
    } else {
        [Microsoft.Win32.Registry]::GetValue($settingsKey, 'RestartGiB', $null)
    }
    $restartStable80 = $saved -eq 'Stable80' -or $saved -like 'Stable80:*'
    if ($saved -like 'Stable80:*') { $saved = $saved.Substring(9) }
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
    GameId = $null; GameStarted = $null; GameWindowMissingSince = $null; GameProcess = $null
    GpuWork = $null; GpuRunspace = $null; GpuPending = $false; SampleEpoch = 0L
    LogTail = @{}
    ArmedAt = $null; RestartGiB = $restartGiB; RestartStable80 = $restartStable80; RestartReferenceGiB = $null; RestartReferenceReady = $false; DetectedAdapter = $null
    RestartSequence = 0; RestartAttempt = $null; LastRestartResult = $null
    SteamWaitUntil = $null; SteamReadyAt = $null; QuietUntil = 0; LaunchError = $false
    LaunchUntil = $null; LaunchTimeoutSeconds = 180; ClosingGame = $null
    LaunchWindowGame = $null; LaunchWindowHookActive = $false; LastSmallLaunchWindow = $null
    ObservationWriter = $null; ObservationError = $null; ObservationBytes = 0L; ObservationLimitReached = $false
    DiagnosticOpen = $false; MatchPhaseKey = $null
    MatchCount = 0; Round = $null
    LiveSamples = [Collections.Generic.List[object]]::new(); TrendDedicatedCapacity = 0L; TrendSharedCapacity = 0L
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
        Write-Diagnostic 'assistant' 'already_running' @{ message = '已有另一個助手實例在執行。' } -Level warn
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
AAABAAgAEBAAAAEAIACCAgAAhgAAABQUAAABACAA+AIAAAgDAAAYGAAAAQAgAIcDAAAABgAAICAAAAEAIADuBAAAhwkAACgoAAAB
ACAA6gUAAHUOAAAwMAAAAQAgAO8GAABfFAAAQEAAAAEAIAD5CAAAThsAAICAAAABACAA4xEAAEckAACJUE5HDQoaCgAAAA1JSERS
AAAAEAAAABAIBgAAAB/z/2EAAAABc1JHQgCuzhzpAAAABGdBTUEAALGPC/xhBQAAAAlwSFlzAAAOwwAADsMBx2+oZAAAAhdJREFU
OE+1U01LG1EUzdKluwpuBKF0YU0ptlRRHBREU2YmMzZp1VoFI0oWmoKS2tY23VQCbdOamRYFibSlmEbIyo+FMmae4sfGYheaVQhY
JMlIfkHfLfeVGZLRLnvgwGXmnnPPu2/G4fhfED8Va/hoPsCrhRBjNB8QI8VKe98FoFBQDY1XjIygnkdMA1YrRgbr1limwq5jEJXc
DUEp7IrRAmd/h8AEzEwxkhdMXEquqm1KOxp//i6azuZC/+JxJjeIx8FEZQaI6lonN//5+1Y6m4e9wxPoHx4Hl/yI8WtiBfB5OpvX
sFdQz2O8YgxeaoDiulscXL/dDiPBMFTX1rP6w9wXy4D/aNzB4zKhqEFNqcFY8BU8GAmCs7EDXoRVEB+OwvDEa6hraLUMcAe8Wig6
BjSokAg9lbao3zRw9/qY2Ot7zGLPLiyxFEiyf7TDErA9GIDTK2XyOyHrNFKaoMvjYymmwwq4vEPgf/oGGlpcVgKEoBrPWCHr4JYI
TZoGqf2fwN3tgavOJvD6JliaazdbIDQzW2ZgwaNBlUToWektJNdT4O4ZguZOD3Bd98wFXm6A6N6mM40vl+bv9/uX36qxxc1vUwfb
8ckfdsbjiWnsx6F2D4dM6Jqk006sf632Bc7W+kJ2bmy8vyIRGnOn4Ild/3ehOj3EBvNqS4G7wiFyCso/IDuwQSL0WNapZpHQIi66
m0DZf/IHNBSIjLa0/McAAAAASUVORK5CYIKJUE5HDQoaCgAAAA1JSERSAAAAFAAAABQIBgAAAI2JHQ0AAAABc1JHQgCuzhzpAAAA
BGdBTUEAALGPC/xhBQAAAAlwSFlzAAAOwwAADsMBx2+oZAAAAo1JREFUOE/Fkk9IFFEcxz169CjYwRJqDU0lS5MFVyPZVWdm55m5
sKCLaK5gpiVsGeGi/SEQttwZpRDWCpL+QHVpg4LJef07BOtNPS2eZHZGPHR/v/i9dmt2dDO69IXv4c3vvc/8vr/3ior+hzrnTJcU
Nz1oZ+2vhRBR3Y6JqrWWtZY1CIqVFhQr5DxTUGI8ExBUKyXEM2MIdtalhZ1yUd1OIHjfrkXFvCKo1nJzIl3srDn1E2wlBcXwOmtc
GKOq/SI9f+Hq0samEd3Pa2kjhD/GUQjzVqOTx1VWUR198OjZh43NDKDf0W8wPD4J7aQXevqGYSHxlH/PWsMzkmLUior5Zc9UdiAe
PlhZD25vNwSGIlBeWQ9lFcc42A5E4Zhw9vk0G/Brah2qG1rh6HEPVJ88DUOROxzWEQjzdfT2XD5QMbw4T74gGrjQduC9+4/B1z3A
QZ6OADx8/gZGIjMwOHELWsQgNLfJv4DtilHqj2c6BdX8zoGyzj4Rna33aVCcA05Oz8LhmiaoOdUGN+8u8ojvP6/yLtFHapp+zzC2
U4JPCN9oUbcGpbLOXsmUpaSPUGvvEONixP6xKVhcfg3hy1Mwcj3G52nvkEeetxpF1Zzmiy4KHqIzXrTPsLFVgv7xGThU1QDnBiag
zu3jHTed6do1wzxhVELZjj1y7pZddW4eEWfn7x0teMu7RChblnUW+Jd3uKckDcplytYOuOpvnHB7X7T4yNK10bNvn8z2rBZyaPDS
AJ7FZE4eF3aInebWW8mgZysZjBYy7sGLxPkXhJIVCMmUvcSOnTWnZJ15EbbvXqKDn1CWlilLODfjM/OvsDCCCGVJSYMSe/2Pwm4R
TChAzjJlW4SyBXxqzv2oH+7PLLOrJtc/AAAAAElFTkSuQmCCiVBORw0KGgoAAAANSUhEUgAAABgAAAAYCAYAAADgdz34AAAAAXNS
R0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAMcSURBVEhL3VRdSBRRFPbRR98SJDIF+6H8IW0r
JP9I/NmZ3ZnI3TJYw0zbTPbBcFsopAdFMpbcmbaEXElJsmghKKOCaXcM7WkjH1J8WITI3B3psQfhnjh3d4bZ2bXdXvvgwJ175p7v
nvOdc/Py/ntYvL8KWDHexwpKkBWVTVZUIGnf6J4vZq8LRPON53ICBmYEJcoIit8sxq1twlah6jNPxA/iHiMqc8l/ulJPZwEGRcMM
jD4jkJgVtwNoRl8aEiVRFvD2Rl82YBZZSVhx21tS3fbuyvWb02sbW8O52mr0pytxnpbVb4ybgqLS8sDkk/mPaxsxUC30eQXu+qag
+9oN8NwZh9nnrzVf0qLqeVZUJIsvXp8aVQcjwfDoBOw/VA1HjzdBk9UBZRWnoKi0HM6YbZTYSGARtioZUYmkRtVBT3D/0QwNhtZu
74P+W15KsLesCipONkNdMwcr699TCBCsEF9iHign9HsaVAI8WG5qhAtODxw+Vk8z6B0a08hwjWQj9/xpBIwv5kI96cc5CQqtIXAb
CYJvQ1BTx9BbY7D2jm6Qlr/CxOM56BkcoSRIYHNcTdVAiLsZMTbLivF1usHLZJKXAfgwWPUEankwCJbj4cxLTdQDSR3QsEx6gkS7
0mnfobfnw0TmZbLDySTokCBfnwEGwOBspxP6PWPw4VMEvJOzNCvHwDA0sJ1pGSBwHsy+2G1tg5PJbwyOa70G1afbwOkZpyXBTDou
D1LCqtpWWjbUJpMGae8THyZLnEyo6vou8geeganRQgXGbNTa47rkiIm2aqYuSgMXIi5+kVDVd5sDbE177xDwl1yUwHq+G5Yjq2lz
kBFUC5lE9RpkmmScYrT5V+81X04ECGzVs4tkFAlqalteNLTy02hPx21fslnPgNtpjJcRqIXJPWXbs6+iWN378eailM3Uf/GSWG4t
oBEWCQr4MJFUwXMFlpaXyRxWwOhLQ5JkiZeJH9dGvxEWCYrppcLEbvT9FdYQ6eNkssnJJMCFSYtlESpVH2aY9AexOf41Yw009RB0
8TJZ4MMkQp8U+qwkMlSfl93wB21l3R1pbEzBAAAAAElFTkSuQmCCiVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAA
AXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAASDSURBVFhH7VZdbBRVFO6jj30kISZFElIM
WrGsQKl0S1PSSnd2dyppoeBWESlFKiQQsNGw/oRKrK7Qna6ayNYfIPKTTQyyJDysu9NETDSQIFGicUNC2JSZpvGpDyb3mO/u3unM
3Zl1Cq9+yUln7zn3nO+en3tbV/c/HgLhCSOoJI2jStLMKJqZK8tsOqQZ8VBypiucmKuX9zwyek4ZjQiiJM15RTOppnCb2XQ4OfOM
7GfRwGlCmnnOFiCraMaQm3OQ7NGMiNN+Nv3QGQlNmusUzSzBEZyGU3MNso0XXkjOLOEZ43uNOZRGtqkJbEAqsRmnkvV+YR0CvvyS
EME3Hs6Wmrd90CrrFwuUCwfxTQJdHUqaxaXLn6bX9r85defuTPxRBD5BApkAEZRHjukADNA4IPD5V+d/uHP3AbnJNf1nOvnZ1/TN
he/pl9t/VemFCL98fCuN6YzoAS8C8bFTtGzlGoLeLuvbeyhzNe9JABCN6TZFVZAJXL/xO3X29PFgTzYHafvwKL3+doLalQEHkdF3
xz0JlKfDZxZkAjt3v+EItPvQcU4g0BbivxtWrqGnnuvg3yiLGwGA35xJc74tXXxM1jlgJ/DFmQw9vmI1RV4a4YGg6976KiewoqmF
6/r3HOGknli1llYFgnTrj3uuBEJJc5BnYeJBv7UYzlFDLEcORnYCOH1LZy8P+MrB96jx2eepeUMXnTx9ido2R0kZGOY6CIjZs2D3
CaDBK5fbmLWoFtgNdZol7IZ2As0bOrnj4dFxHmTPkROUuVqw0nxi8gxt6R+ySmDvBeEPKV94wIx/MJZcEcmzIVUngvTqFHQjYK89
UhzYuMXRaMc//tRhA9m173BVBnCrLrwTxt91W3O0JKqzkiCAb6zJBDBiwnHT+s085d9ezvEAv/55n95JTFFsJE7qyweoIxLjPYFx
lQkAijabqBpFVWcpELAb2gngNOh21B8lQLOh+UbeGqeWjignhbJABxLYe/67a64EeCk0Y8ixGNUpDgLi9ICdAJwh9QiMPhC1RlBk
A99oTBDEHYGMeU2BK9QCRXgZ8jQo1uwEIHsPjvIsrN0UtnpBNCRSjjXx134jOiN5ACMY1dm8qrOsWJMJ4ESRbbusXljd2m2NniCF
K/rDidOOBnVGqoGoztL2MsgEhOABwuwjAxARuC+2lz9Qsr0cxxMYQV6Gyn0Ax+9/NHkd9XeTs5eu8PFLpL6s0gnJ/3TLPwFA1dm5
yjiuA4FAa9fF9m51CjK488WLZ8f7bvqViWN90/sOHTsgx6gJpF/V2Zyqs+KyQOcnS5c3WRdTKTsQLGV3kF+5f2VHTuwN56heLbAf
cUArmBeiBdZfvphYEW+EWC9mYvVlEv7k3uXt/KJBg6sFluOZLbCFB6gWMI6ChJqjRlnvF9hbPjlRJE9HZX1NgARGsywUl1/LWoAt
3hhrf54trhcEKifg6av0RgoNKtsJYJJ6p9mYeF+iOvutlr1vlG9KlhWPlnDOyZWFp9kS/M7T4GKy5gtoStQSd4UteFl0lkLaw9P0
3/9wVvAvuXtJdN4kUeYAAAAASUVORK5CYIKJUE5HDQoaCgAAAA1JSERSAAAAKAAAACgIBgAAAIz+uG0AAAABc1JHQgCuzhzpAAAA
BGdBTUEAALGPC/xhBQAAAAlwSFlzAAAOwwAADsMBx2+oZAAABX9JREFUWEftmG1MHEUYx/uxH/1oQkxQkkoNhVZaa/GFwxZjgd3j
jiK0WA6ltYKUUkWhlxBPayBNm14su2I1eGhjqviBxKTBxOgBS4I1Gkwago1JSROTC9wSPpKYuGP+szvL7OzeC3eXxg/+kye9m5nb
57fPy8zQHTv+139E1bGVnf7RpM9hYxvF4roHJn904yFpdK1PUvWbsqovy6pOPE3RN2VVj8tKcrBOWX1YfE7B1XAtWSop+pjl2A3C
maQmN1zAqj4tKasvic/NW0ihpOojbmd6h19Z3SuuZ0KkG9Rko6yux5wvtR4rWESlj/Wn+TQigrnUF2CRagZKIzy61iqu25aQDu7N
lwErrtmuEDlEn3vhDnFNVnLCrccQAXFNPpLUZCRnSGwTgKu58CMpqzunFZVU+MQ1hVDOkKwhyuWBxaKScvL62QsTd++vRgppW74s
SEXfzLq2USeot6KSPREAfvrl5Mzd+2skk936aYH8vPiHa9zLeH/WfopIxvnxjMoEeOfPv0j4gyukLthOsI5Z2QEfaTzeScZi37h+
4wVoNU5i26lOBzj1/Sw5VNNgQ+156jCpOPQieaLS54A9efoc+W3pXlpACGBWFBPiXEqlAkRkeIjG9l7SMxSlFny1zzHHIjp7+05a
QIhFEU0qznnKCxA19nhFlQNg37NHbcAauc0eL33yOTqHzyiDTICsOXEYiHOe8gJEbT1WdpAcbT5FHtm1jzrHv6f7hynggWqJjhXv
3k9eO3+RdIev0PRj7PLo52kBcWyyUwbHqzjvkgiILsX3+tY3KMyJ7jCFxRiAMbaroooCt54ZsKN68uwQXYOaTQcISaq+SNPMn/Gh
ONkZ0Iwpx0oPwI+u36DOERXmHFFCY1z/4lvqGA3x3uVPHPOHG0N2tFnDiL6YZEWfMtPM3XqC80Y0qBES0Ii9gUIiYO/A+zRCiBYi
dGbgEoW4+tmko76W7iXIsY4+V0fDJr/7wQXIbzO2KfrfdNI/T/YGNGMTgCakYV8IREDUn+gQKb40Ou4AhB1paHGthSELIiBkXsu2
ACVV1+hEUDOmGZxpxoo/TujFQATsHxp2OUQD9AwOO+B+XVohnW9dpFsO0otORuSxHnXsBQjJ6nrUAtRpk6D2mjTiO6YZfSbcP7fx
vTlO6GVSBBz/aoo6gTM4Rn2xOmsOdZFbM78QZfxrckQ+YaefGSAf3b2fnj6pAAElK8kFRNMx4Y+TYiu9y/y4CIg9EN/RlcwxGobV
GqDktm76GXtgqDdC12ALQpPUNrTYUeb98PK8aSOSVno3+HERkKUZQAyQ7XuoRQbMOhZ7IZrp4At++h3HYybAlApoRgKQaBo25gWI
FGE/q6ptcpwa/GnCgHjDi/F16vSehZrmjREaxXkjysa8AGEodJyvPMDz9cdtwJdP9Tvm0P2s9nIGDMZJqVWHCaQcY6kAYdhwO998
xxFBNA6MRRBnNttWRBP9Z6XgnLFAozhL6J0sHSAzRDMyco20hLpI5TO1tBG6zofpuZvu8ir6zkoAY1HEVsMA3w5/+DsupoUynCai
76wVnDPiFmSMARaVlE+Yn03raa+euDFcP5OL4bd5/RGGWmRHX2XP1XdNKOcDE9NtkcT0KyQ3a3Oc99iDsf8iIPx4WuHSYEVxMzBn
uP4vJTHd5jMhczL7Zc0DwlhhGXN6ySD8IB1kvuLh0Jxs59iW2N4IyMZZMpjTQzxkNqOxYcEtsstJTgKYeQyaZzV/HduurHqbYs/D
TSovOCZAAc5+MDp9lnRkG1H8PqgZN7kXpRkR1+UlejWjKbdSY10uKOy8EYVDNBdvmOMvwxZcDDuF+PyCid58UEPWfpmdGSt4OXbP
fGCCQ1xwzYgZMTNiWxHEXD419i/dU+/8Nyzg3wAAAABJRU5ErkJggolQTkcNChoKAAAADUlIRFIAAAAwAAAAMAgGAAAAVwL5hwAA
AAFzUkdCAK7OHOkAAAAEZ0FNQQAAsY8L/GEFAAAACXBIWXMAAA7DAAAOwwHHb6hkAAAGhElEQVRoQ+1YW2wUVRjuI488GqoJsgmC
oZRbRRCkiBCk3ds0hEsp5SJQKmCJVbCBZL2kjUrSCDMWMVgiCIpiIwmWiHHZTpNqIkJCTCUaNxihaXeafXPf5pjv7JzhzD+z3ele
iA98yZ/snDkz833n/LezFRWP8Aj/H4R70tPrtVQkqBldIc2Ie1lQNXpCaupw+ESqdkVvcgp9x0PHOnX0saCWioU0YySkGWxSphqZ
kDbeG/zIeJa+t+yoP56ahY9nSbjIQUx21VWjDwKzZlywxul8FlSNZFA1ttHvlAVwAUoc5OA+cCM63wuYZ7mac+fU1BAWh84vCfiq
q6mhB6RT6ZA23u2XdC5AeEgzhh+IMDIQR+cVBf4R56r3w//pvEKBgHbv7HgvnVcQguroWvFirHo5fZXuctEiKPmy+acEvhua0V+0
iLA6Ok+Qr9mu/huoqTtZGaiupfPKASoC9YPOyQsrv/OVf3zmwnuVgbls9/43z9y5OxorpyWT6an4PhWB4kc5Tohwd3pq8MRYG9ym
MlCVhIBTn128fufuGCunDSdH7KxmFcq0JWK44OrtV8CN3/5iH358lm1o3ssWPrea4RnYijVRtvOV19npz/tcz1CTBQBIGrYraamY
fM83/Ag499UVNqem1iady1bXb2DX9F9cz+cSANgVXDUyBSWSiQRg1bG6guD02YvYsrXrWd3GFrZxzyFuVMSTsxexWNdxF/lcAlAs
pWw4+V2YSMA6ZauD3BMz57PWjmNs39Fubs0HYi4BwjrePuZLACACGn0TvZcXuQR8cOJTFylYqLHVFqBsb3Pcq16yhs1f9hL/jZ24
8uOQLwGOWJhsB+slIPHzbU4ALvN83SYHSRAUAlaGGu3xmdVL2Z5D73F7emE2XhDgt//4J6+AbLsh3GiSvZKXgKZdr3IC8HUQjWw9
wN1HkN3V3snHa1YE+TWE7jj4ji2saf9Rey52Mp8AwGrJeUql9yrCcTZ9fZx5NmhUAFYMq48VFYRgm1s7OFHMbdzdzs72/cDaj3Sx
2QuW82CW58KEKyGO/AjgDZ+Vjei9iqhu9ikDZpyOA1TAxcvX+IfhHpQUVrnx5TZ2+897Nqlbd/5mb3SetO+vUXawWQuWO9wulwD0
Y/ahSB37WsRBvTZ2zJ6kDLCIojMGiybMNvkFABWAYoVrkEDKBCGsMHwbJPUbvzsCE/bJ+cus6plVDtKyIaa8BKAauw4+PBuN3+cT
muNsSlQ3R2wBupmJ6qYjynMJ8DK40K/DSZeA0+f7XHP9CADQB1EBIc3I7kDDoNklyD8wMxmOM95UAVRAT++XLgLCkCYvXR1wCVDP
fMNT6qpIM/d9xI/83E83s7vmJQAQzaVlOj9QgaSim/3wfUU3Mw0gP2Dew7XsSlQAcrf8cbgS3EhkmdbD77Nvv9dt8qfOXbLdSzZR
pZ+qXmrPzSUAsP4oyHieBrMi+Or303tUAAzN2ow5i3k6lEmhCoscf/Ct4yyyZZ8tUk6jMFEj0Ir4EcC701wnQkU3e6wYcOVYLwHo
ZTBGBYi8D3G4xsqL+oD4QKoV45iD8b6rCV8CJkQkwQ6LIKb3vASgFqCK5qq68vjiF8L2OMSg6C1d3cCv9x7scMRKwQKiA+ZaEcQN
OnOcfrwEwBALKGggA1KCJAzthRBA+yFhcEO5jShKANKpoptpKw4cZ9BcAmDClajJDR3iQriLMAQuCiJ9X8ECgKhu9loC0hAkxicS
AIMPL1lZ7yAoxwb8XgQ2LLJpp502qRUnQHIj/Bbj+QTA4ArtRzu5S9HdEIYTG4ogfbZkAgC7Kg+YN8WYHwGyEBQ6HFZk83IXLyte
QMJsE7uAzIQxIeC1jndvUWKlNIgsWgCA1RcpFW22EFAZmHumMlAVk+1Iy4tfnO2su16sbVaWle6Ps/AgmwfylivFKwNVF6bNmBuf
NqPKVQXvf9fUO9K/hZXAXO9GU4m+TBk0u+m9vJCbPGQnel+gXAKwiCKte3UHecHrguVK+USUGoR8Rs6IkwLvVh+yCHQBJSEv4CFi
mB54SgHsOHHb4skLWCKGxMuzZvbIh55iwIPVuUgjtB8rCbI1QvRL1ocGzS6kWjrXD5QE20YXBn8ulGphPIG/XhTdvODcDb4j/VGd
xUAKqyf3UgIYR3EESfkcLhYDz9JnygZsO4LarheFGlznYRKnwHZHEmYLP0f7FQO3GTS7y+LnxQKCQAzxApcSBtcpNeH/ABxcVbG7
XgxGAAAAAElFTkSuQmCCiVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8
YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAiOSURBVHhe7VprbBRVFOYnP/0nCTEiJIgGWhCQh2h5BMKj++giUOTRyiOUirXEKtik
SZWkjRHSQHcpSLQoSOWhjSa0CIa1u5hiRGuCpBCTriTGpuyQ/iQanWu+mbnbO+fOzM4+pluTnuRL27l37r3nu+ece86dTpgwLuMy
LuMyChIID832R5JVvojS4QsrCX9EYTYY9EeUqC+iNKN/oDW5tKQ9MZGO978Qf+uDcn9E6faHlUcWirqGL5Ic9kcetvuOKwvpHGNO
1oaHJvkiyUZjJyVl8oB+fzh5EPPQuQsqpceSM7BLFgs2Lx47GVYqYdpWgNUYBHbr/aUxdMCqwsmDdB0FESikm6m8UPh8aSQZDLQM
P0bfcyN4D7HAgYz+grkGzNDYKaJ0chhBLNA2PIW+k4vAynxhpc2a7Ict2ZKclfjCQ6upn+sLS1Z5HbVtiQ8riXyTbikweTq5P5zs
HZXJBbHcBK9JMCYVFC9sMNJjxMMWiYTw0GzaN2fRlBfOdJi8JxNlIcbJYXLHvK6NKo/fCxZ9bcQzEhDUxMhbVFr3z+RpRUzHrEba
v5AikRBWEjkHZT3JGdn5qfPWXuUEtJ767Nt79x9EC4m7iaHV4nolEiJKs9ielfhaH9T6w0onsrXJ04raOQFfdF3vu3f/ASsk+hND
ldJ6I0qHuGl5cQUuuRJws+8uO3vxMqt/77AJF76+prXR/ulgRYCRK4wckeFkL+2TtWRDwO3f/mAftH7MVpZuMmKHPdaGtrOjJ89I
Y9jBigAIzVdgxbRPVpIpAW3t59ncF1ZKiqYD3sG7dDwKOwIguFsQXSEvVaRbArDre/fXS4o9MX0OK160iq0IVqSAv2k/jpoD70pj
uyUAWaH5PiJZRftkLG4IgPLBzTslZaYXL2b7GlokLFm9QeorAmPROdwQADEFxIgSpe0ZixsCdr72lqQER/meAxIBs55fIfWjsLOE
dAQYN1OpWJCzG6QjAMGOLl7E4pXrJQLgFrTfqtAOiRir4JiOACRC5iw2x9rFiQCY/sz5S7W2qTMXsGfn6r+LmPLMPFZdfzilfEVN
o9QHLoG2PQfeZzOeezH1HGNjjkwIgJhuq3I9Ep0IgJnyttCrtZqi80t8koLB7TUpAtBPbJuzZI2JoB37D5kspK6hKWMCaBWbU8ns
RADf/QXLAyYTf2ndZklJ3rbMvyX1HLuNXacuIr6POTIlgNYziAu0jyYbomxSWVx1rPLsCOi80pNapFWg82+pTu0kfh45+Tk73xVn
R0+dY9t21Wiugd2m7wG765pMBGKuTAiAwPQ5AbZJUSiudoTiaiIQZbb3a3YENDYf055BEaoAxyvV9Vr7R+c6TbsIXLoSl/qDSMQD
vCMSgLkyJ0DpHHGDhy20fcL6OFsaijMGlMXVdtrOxY4AfvQhqUFgo8pwHP9EVp7jWPuX2rtwC+QMotIikGClIwAXqKLfU8AlUp0r
omxiKKb2cQI09DDLge0I2FSxV1ooyMCxhyMNuwn/vvr9L5LiHJ9evCyNYQXMlY4A7fizv043u0FZj1prUl63gkehKJthGtWBABQx
dKFW6IrelBTnOHvJHQFiZmhHAES7y7D4NOcLK3+nOhmB7xElQENM7YV1iIPaEeCU/YloOSEnMxwfnvtKqw1wSji5AOZyQwDE+LBi
IiAQSVanOuiBz0J5jhuqKWDYEYDzmS6UA8pAMUT5t5tOsJ/7f5eU//HXAfbmoYgpXiAfgOus2bBLI4WPJ+YC6QiAkABojm8IfhzB
+L9/ccVfjqu1/LnY344AlK6i0ojciOCI/FSpxSuCrO30BdbXf5/dujOg/b5wuc/2GAQQS/jYYpnshgD9+lwZROBzrAVwBKZ2PsMg
iBT1KeO4wo6J2ZwInhkiVeaE8PwApFnlEOjDj0LMIabDbgiA4DrP9vznEoqpUU5AWZxZ3vjaEQBs2/2G9hyZG1UCELM+EMGfI3Pk
z0EGkibxPTFdxhzinG4JcCU4/0cIsM4FnAi4fL03pcS21xtMSiD/5+8BIIO3bdxVZ2oTScTuw1rwDLuPOTwkgDWmXCCm9tF2iBMB
AM8HUMpyN0AcoCWvWBABXEkRsBLR963uBPJKQCjGguIJEIgyqWpKR8BPdwbYomWlWjsiNwKblXLUQkT3sELJqjKpFM47AVpGGFeH
neJAOgKAnh9us6eNc5zm8Rw0SIIQ2ocDF6QYk86TdwIgobjaJsSBftruhgDgWvxWyhIocFEiKs9hdYGCnbdT3hMCxKLIIMFUHrsl
AIA78JNBBGoEHHcc68qrtJyBugrexRh0XE8JgJjyAZeZoBPw1Qc7SYmwA+oKseZ3gicErL+hNo9YgTqMeoG3ZUMAB9yi6UibpiCA
OIEbHv432pzM3QqeEIAq0FwgqR28LRcCvIAnBEBMOQFiQUzVPkOLBPg3Vg5Q8x1N7KtrSNDP43kTHIk4BYRgOIhnIgGTpxWdxj9J
WOFM07rvvIQ+T7GpUMu70BMBAdFMgP1/iAx2b2Vegs4ninbBg7rGpqDLSMT6ACg58s07YB54/MliKVPkQhecb9D5uIiuC6ul7RkL
bogxkMkSXDD7Z9fWqJeg80Fo3IIV0D5ZCQKgdG3mgoTRFPleU7vet7XQjGUskxDsUas8VZ6LFQnBHnaQXpyOliBBC8XVbnE9cFdP
lOdiRQKOS1ozeC166T5SuRo7Pxy4wfL3H2F2AhLkyfVj0umzWj4Eu0tPJg0xtdfqO4ZnYnxP6KQLgQmilsi3GRqWJ82nzynfW4ya
GNYwUj3SXelhldlaBdwK0V3MSAnZo+56loIgaK4graAmcC5jtxC1xe8RHPBrbRzhdtoKsDKMU6jgaytwC5wKthaRKwyLovOOSdHM
VwtWFsEyI6gJjDMmTD1b0ciIqeV6qqp22/m0hpga1d2ABcWLmHHxQP4D7IZ7Sff8O/MAAAAASUVORK5CYIKJUE5HDQoaCgAAAA1J
SERSAAAAgAAAAIAIBgAAAMM+YcsAAAABc1JHQgCuzhzpAAAABGdBTUEAALGPC/xhBQAAAAlwSFlzAAAOwwAADsMBx2+oZAAAEXhJ
REFUeF7tXW2MHVUZ5ic/+WlsjEgTBMO2fArUKuWr4aP7idjyUVoohIKIJZaA1SaLJK0KuNrey7YqLEkpC6hZUGElNCy7t7olwZSI
pBIiG6Nx09672fhr4w9nzHNm5nb2Pec9c87M3HvPvXee5Ema7TnzdZ55z/txztwzzihQoECBAgUKFChQoECBAgU6B/0ji2f176+u
691/akdvuTrcW6qN9pVrU4Kl6mxfueZH7C3V5ur/F3BS9ClXh3EMkB6/gEPAYG8oVwf6ygsjGMDecnUxPsC5UQhnYaRv/6lN/aOL
Z9PrKNBE9D5bu6KvVH2cvs1N5nxfeWEM4qPXV6ABwFvXW67tDU02HYyWMrA6hRhyx1Vjc2f2lmpbMS/Th+4w5+E/3FQ6+Rl6PwUM
gXk9dMQaM583ib3l2jimK3p/BRg0aODnl3v5CyORly+zNi4cyZynmd5y7XgRTWggTH0OA48HjZAP4R8eOI5Lz2UDmPHe0skbcG1B
CFlboue0Yqk2sWFf9Tx6nq6GeMAp3zj0EzE+QrORxbPosRuB/tLJC4P8Qu04vR5zLow063qdBd4uvBHyw0nkPKIBF94kcQ/l6vZw
eqHXqaWwdvtPbaLH7AqEGTorc4/52eUwS4SpmH4s7wvhY9dYg8DJE46W4kFwXBhrp8wb7hFWwWZaE1NZp0cLMNl95doJevM822vg
VQinB0QhivuTCWeTHqMjgLnO2IMuVWddmN/zQhTaGt9/eWEsa/TiFMIQSnGjy4m5E1k/2r9TYOn0TnaEXxBW6OjNKdg9jhBEbuIo
Isxs63QyBpXelMRSbamT33oO8G1MKplwDttyOjQa/HLtBJIqtG83QZS05eeyXATl6mJbicBo8Eu1iW4x+UkwcZBhCdoiIkKGjl68
zIUx2q/bIZavJfsFJ5x+acKYl170MnZsnJsDRI0hIXkEx9DJEBEFHXqxEkvVx2m/Asshqo/JRaZJp0QgMnzMHHbFtgP+ZXc+4593
zd2vrVjZM3yaq4vaOIOgBK23BAivab+WQRfOnHPxen/FylUK9hRTgQbB+ke9TwCrS/u1BPTC4vz8BWv/Iw9+IQATCJ9AL4J5JxJF
7EWWahMrVvbMyYO/yn/nTx/MffyPU36388TcvDa0E74VM72GnKJ9mg5lrr9UnYWjUghAzyQBAInRlQvONS5C1LSDgs5o5KUWAtDT
RACAtohUqi05m1EtBKCnqQCCRSbadQWtnwpUcEEAb1fe91/97dv+rh88Lbjtm4/6Nw3dVefDjz0h/r7nmVHR7tjxv0nHaBRNBQAg
W6gY+DqdXC7XKgG88c6sv3P3Hv/KqzdI5zYhhAFBTL/3oXTsPGkjAECXancyS9hMAfz5o0/FoF/yleul82XhVesH/Z8dPCSdLw/a
CiDcKscmibDYlvZpKZohgA8/+Zc/vHef/8XVa6Tz5ElYk+cOT0jnz0JbAQDBVnh58EPOO1UwarQAntr/vH/BZeuk4zeS12/YKHwF
ei1pmEYAgK5egGmCtm8ZGiUAmPuNWx6QjttMwnGk12XLtAJA2EcHPm4FnPEFGiEAOGaYl+kxOZ67eo2/+sr1/rUDW/ybN233N93/
WJ3rh+4Rf8f/034mhAghRnqNpkwrAECbG3Blx1HeApj4w7TRXP+5cy/yb7z1Xn/Lw8P+Q7tHEnn5Nf3SMUwJMaaNFrIIQGsFStVZ
2r4lyFMAL/7qDf8L518qHYsj3nA60BzPu/irUn8bQpRpRJBFAIDOF3AiO5iXAJDMMXnz41xz/S3SQKv44K6npb5piCjBdjrIKgCx
nlAx+CBS8rR905GHAPBQ08T2Z59/qRhcOuCUm7+1W+qblgO3bZOuX8esAoCzx6aIS7WlljuDWQWAGB9ZOdrflAN3PSwNOGXfHQ9K
/TjCoQTp3+NEapneB8esAgB02cGWp4ezCgCZPdrXhhetvVEacMqv3Xyb1E9FOJawFnAsYV3o/8dpmjDKQwBik4li8AO2eAV2FgGg
KGPj9KmIQbtv5x5p0OOESGg/FYfu3lHvAyHg2LRNRExZsF70nijzEADAOYNIG9O2TUUWAcCU0n7g1X13aB8+JcJBOuhxnnPB5VIf
SuQLaL9v3LtTex0oJtF7osxPAIpFOSFbGg2kFQCqebQPGHn2eAOT5uKIPV++Vhq8iLAOtD2lLprQ+Q9IUSdZgdwEgC+nKgZfWIFW
7sVIKwBVmhdvatyc498YXNpORS4hhLeYto0TGcKkSOKyq3qlfhGTrEBeAgDYaKCVi0XSCABzP20Pqjx6DI5JFg/TBu0LYnqgbSPC
wtz/2I+kPpS6MBJWgN5f4wTA7Mks1ZZo26YhjQBQ4aPt8ZbRBx8n8vm0T5wYTNoHhHmnbUF4+ZzVUFFnBZC+pvfYCAHoysQt212c
RgCquP+eR56UHjolLITOKVOlhr90ibqUjKmBttVRZwUQytJ7bIgAgm8wSYMvBJAmHzBY8cb6p/xMiwtsBYCsHw39MA/TB87x9gd3
sV493vYDh3/v/+atP/pHj38szvfq7474wz/c5w9s2lZvh4ohPa4JOSuAkJDeZyMEALB7CGyXjg/OeJuGKr4PEdD/s4GtALD0iraF
p00fto6wFvTNRp7+9bdmpPPFue/nh/wbvi6He0mE6NbecKs2OYRaBj0fmLcA2HxAuTZO27LYMuWfOVjx5iEAwWk/9SdcbAWAFbu0
rYn5p4RzGL2RNw1tTgzHIr7/0Zz/nSfL0vEocU3wO0xDUfg19FxgAwSg/AYjhEHbshg66o3UBz+wAktDU34qJ8JWACimxNtxzpsp
rx3YbF2mff3IMek4IMJOTA+moWec3OohGwGEsX78t41U/Hs/kj+EfeXq/6I2WmvQf9S/UAx4TACCM94sLANtnwRbAdCVPpj/TUIx
jq+8WZHOYcKnDr4i+sOSwLnk5ndTwrLRc4A2AgC0q4AMqXUIh2a8KWnwIx71rPek2wqAW+CJ+RViQDwPn0Dl0at47C+fSOcw4eHX
jginUTev25ArE9sKQHx0UrMs3ICT9Jh1RI6fjoMzntWedFsB0HZJxEoevJ2Yj1GsicfumMvp8U3JpaLTEpaNngO0FQCgS/tqWar9
l80HSI4fQ7S5dco33pNuIwDM1bRdWsJa3P3Qd6UHbkN6zCzkQsE0AgB0xR+OvaXaYXqcOqjjp+WMZ5xbthEAPHXaLgsR+tFzmJJL
R6dl3gIAbH+jYEPp5GZ6DAHW8dNwcNoz2oJkIwDQdt1fEm3X6EV87qUJ6VhZiOwmPQeYRQAmn5GJk/0iq9bxYwjBDFa8xO/b2wog
7WZOjuOvvSWdw4S/fPlN4Wgi7MOKIUwpujRzEjff923pHGAWAQC6/H+dpYX32E/JmDh+PL25pNDQVgCqOoAtkQpGZg75+SdGXvA/
+nReOo+OiBx2DO+TIgoQuQAIA04nqpA048iRWyeYVQBA+LvI8sCLwa8tZXb8dExKFdsKQJUJNCUGRFUyPjRxRDqPjk/uPyQdI4lI
B+Pc3PIybF6l5wHzEEC4Mlj5QxzafYJWjp+OmlSxrQCQMaNtdURWDmZalyzC27zvuXHpXJTHPvjYf3T4J1J/G3JrE7CphZ4PzEMA
APOtxnR7BHmfwOOTCAxsBYCiCW1LifQwTLBpjQBvJvpdt2Gj/+Kv5YGAo/h06fm6A4o5nx7DhMgaqvwEVDe5WkReAgDwbYC4ALQZ
Px2GKt64PPh24V8EWwGAKkcQGTlk5mBq6YPXEe3poEAQMPN7n33J/96Pf6EsHyO5pLMqKnLLyzgHMG8BALFUsfXLWgfmdWnwAwGY
V5RCpBEA3QsARytpXZ6KsBCqwYVzGG/H7QvAeU2tDMitLhode0W6x0YJIEoVs46fCQam/celwQ9DP9o2CWkEgCVUtD0dtCRCMJyH
TsWkW80DAZlaHZXYYP51uYi8BQBk/kLI0Iw/QAe/TsuycBoBgHQaSFoTSMlV7yAK2hbU7Q7GFKKKLuLklodjdTO9t0YLIDMwyNLA
16cB38qxSCsAbK2ifUytACqGtG9EeOm0PYiNH7QtJRxP2g9EbkD19oMoKtF7c14AAJcaxvRA2+qQVgAgXRtgYgUij5+jaodPNIi0
rYoQEJ1CuLn/gUd2SfdE6awA4PDRwQ/o8atJFMgiAJUV0K3WVXn8lPH9fZSmn4nBNBJtUEFWkP4/iLnf5IOT7gqACwUrntVmwywC
AOkSsWiHLh08eOsmizd0Xj03j6uIXAQEx60J5FK/lM4KgIsEQFQPaXsOWQWANQK0Qkg3bSBe1zlx8X500OPkEjm2tPlSiLMCwCDT
gY84WPGNNxtmFQCIb/LRvQJ486K3mcu/U+o2iUbkUrmmtP1WkLMCANhC0Yxn/AWqPAQAqraLYS5G1Y/+nSPa0gGn5LJ5JoRIbT8g
6boA1BnBiu+bLgvLSwAg970AUyZ9JyAiF9IlkVv7r6PTAtAmhDQVwDjyFAAKKgit6LFMabqSWJdH4Ji0DZyj0wLAvkAuH2BaGcxT
ABFV04EJTYs7utQwJeZ8W7Mfp9MCAPjSsFlauBECAPHQaXSgI8w6HWiOusxenPD2bRw+FZ0XABZ/SgMf0WCjSKMEAGLtgOkSMjiM
mAJUeQD8HRlEmH6ugESJqcg01NPReQFg2dhQxVuUBl/QW8x7TWAaImNI08aNIoo7Sfl9GzovAEC3dGxg2ttO28fRDAFExNbyNF8U
NSEsTZa5nmN7CEBbHdQvEmmmACJioGCis4oBVgVrFLm9/XmwLQQAwOuXBr8uAr5E3AoBxAlzjfxB9AthnOMIseD/UXtoxo9FRWwf
AWhyAsgYcr5AqwXAEQ5cI0y6LdtGAABfIua3irkqAFfYZgLgrQAiAlV6mBPATw8emo9+yLEbGVmfthIAoPUFKp70AwWcADZu2f5P
+rdu4kM7d8MCTv11jtmz5yp0ZWKQfkCCE8CKlT3vyn/rJvYYl9Sdg65KSD8gwQtg1Qt4CDb8/vbrXj605+Z325W3D609cPp+Vq9b
/lTbCBhgvkgEni4U8QKwfwP+/ebmsfnJO/02plEFlQO2499S8df1T/mt9xu0NYJYVFAIYBlTCQBVWVqU46KupkLnEEYfkFixsmf8
s+esmpLZY/0wulEAohbDVGRt1mY2BOFUoF42JugtmpSMTdGNAuBXZ9vv0WgIMCfRCyMimMtrzuo2AWDxrfw8YzRcldVw3HLU2ytd
XJwz3vGsXx0HukkAGFzpOcaoS783HeE8NUsvkohgypkLdhwosUvPb/ngL8Hy0n4tRbh+8AS9WCKC2TwsQScj0ewHyTY3fhmcAnM9
5nx6wcsuvuKdyMsn6DQkTqWuOH46BKlibglZRG+x5SGMQwi/1sZmV2PPTaq1OAnMT/pMYZgnsPzwdCcCoXSi/2TwOT7ngMFNEgEI
s9etzmEQQidZyzYc/AjIBJrcoHgDckwYtQN0u6/jxAtC+7YVggWlescQhLVIWmHcCRAvhWZl1fJnYr4L22mE85zRTSNf0IkOoijo
VLxR6X4V7MiXIdxgwhaPZHrjqiVm7Qhk9fQ1k9NEO5OvsLctMPeZOIfhw1jCppR2zRsE6dzk6a/OGW+2U0SvBRSemDUkHKx4E86l
PxlYDzxosM+yoxBOCUZzYpxCONP+VtdCx9DZHTWKesj9dHU+BDdv/bZE0wNq5dP+1lbVF8RP7Ux7O2ytWXT9mA5dE3LLECwxs3t7
ltObRNiEaaJRD1XUOgLzPm7q1KnpTbarX9NQ4E1G4sPUSdRShJ3eKESB6pnpYspo4aVIZweiHOWWZFlzxptqFz+mpRB5A7ElPYtF
cIjFwKcDLEKwOMLeR3CB7RS5OA/sS8QDpQ/ZPXpzcO66Ip5vBURKNcisOSOGMHs31tEZPBcRiSF01MxqDTkwDEEnhZPYZVVMp4Hw
L1iMgnV13qTJQotkenNw4sQxp/2txZzepqiHdggLOYbholioUbzZBQoU6Fj8H45lnTp3G18WAAAAAElFTkSuQmCC
'@
        $trayIconStream = [IO.MemoryStream]::new([Convert]::FromBase64String($iconData))
        $customTrayIcon = [Drawing.Icon]::new($trayIconStream)
        $tray.Icon = $customTrayIcon
    } catch {
        Write-Warning ('Could not load the tray icon: ' + $_.Exception.Message)
    }
    $modeLabel = if ($Portable) { '可攜觀察版' } else { '安裝版' }
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $modeItem = $menu.Items.Add("VRAMWatch｜$modeLabel")
    $modeItem.Enabled = $false
    $statusItem = $menu.Items.Add('Starting...')
    $statusItem.Enabled = $false
    $thresholdItem = $menu.Items.Add('設定重啟門檻')
    $editThreshold = $thresholdItem.DropDownItems.Add('輸入專用顯存門檻（GiB）')
    $stableOption = $thresholdItem.DropDownItems.Add('專用顯存達 80% 且趨穩')
    $offOption = $thresholdItem.DropDownItems.Add('停用自動重啟')
    $editThreshold.add_Click({
        try {
            Add-Type -AssemblyName Microsoft.VisualBasic
            $initial = $state.RestartGiB
            $inputValue = [Microsoft.VisualBasic.Interaction]::InputBox(
                '本場前三筆有效讀值的平均達到此門檻，並確認離場後才允許重啟。', '顯存監控重啟助手｜重啟門檻', [string]$initial)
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
    $stableOption.add_Click({
        try {
            if ($state.RestartReferenceReady -and $null -ne $state.RestartReferenceGiB) {
                Set-RestartLimit $state.RestartReferenceGiB -StableUsage
            }
        }
        catch { Write-MenuError $_ }
    })
    $offOption.add_Click({
        try { Set-RestartLimit $null }
        catch {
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
    $thresholdItem.Visible = -not $Observe
    $trendItem.Visible = -not $Observe
    $menu.add_Opening({
        $reference = $state.RestartReferenceGiB
        $stableOption.Enabled = $state.RestartReferenceReady -and $null -ne $reference
        $stableOption.Text = if ($stableOption.Enabled) { '套用參考值 {0:0.##} GB（80% 且趨穩）' -f $reference }
        elseif ($null -ne $reference) { '參考 {0:0.##} GB（未達 80% 且趨穩條件）' -f $reference }
        else { '套用參考值（等待三筆有效讀值）' }
        $stableOption.Checked = [bool]$state.RestartStable80
        $thresholdItem.Text = if ($state.RestartStable80 -and $null -ne $state.RestartGiB) {
            '重啟門檻：{0:0.##} GB 且趨穩' -f $state.RestartGiB
        } elseif ($state.RestartStable80) { '重啟門檻：80% 且趨穩' }
        elseif ($null -ne $state.RestartGiB) { '重啟門檻：{0:g} GiB' -f $state.RestartGiB }
        elseif ($null -ne $reference) { '重啟停用｜參考 {0:0.##} GB' -f $reference }
        else { '重啟門檻：停用' }
    })
    $diagMenu = $menu.Items.Add('診斷工具')
    $markItem = $diagMenu.DropDownItems.Add('標記卡頓')
    $markItem.add_Click({
        if ($Observe) {
            Write-Diagnostic 'play_state' 'stutter_marked' @{
                message = '手動標記卡頓'; game_pid = $state.GameId; phase = $state.LogTail.Phase
            } -Level warn
            return
        }
        $round = $state.Round
        if ($state.LogTail.Phase -eq 'In game' -and $round -and -not $round.SummarySaved) {
            $round.NextAt = [Math]::Max([long]$round.NextAt, [long]($clock.ElapsedMilliseconds + 45000))
            Write-Diagnostic 'vram' 'sample_deferred' @{
                message = '已標記卡頓，下一筆採樣至少暫緩至標記後 45 秒'; round = $round.Number
            }
        }
        Set-Status 'PUBG | 已標記卡頓'
    })
    $logsItem = $diagMenu.DropDownItems.Add('開啟日誌資料夾')
    $logsItem.Visible = [bool]$Observe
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
    $restartResultItem.Visible = -not $Observe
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
                Stop-PubgLaunchWindowWatch
                $state.ClosingGame = $null
                Set-RestartStage $state.RestartAttempt.Stage $_.Exception.Message 'failed'
            } else { Set-Status ('PUBG | Error: ' + $_.Exception.Message) }
        } finally {
            $timer.Interval = 2000
            if (($null -ne $state.SteamWaitUntil -and $null -ne $state.SteamReadyAt) -or $state.ClosingGame) { $timer.Interval = 250 }
            elseif ($null -ne $state.LaunchUntil -or $null -ne $state.ArmedAt -or $state.GpuPending -or $null -ne $state.GameWindowMissingSince) { $timer.Interval = 1000 }
            $timer.Start()
        }
    })
    if ($LaunchWithSteam -and -not (Get-Game)) {
        $steam = Get-SteamPubgState
        if (-not (Test-SteamClientRunning)) {
            Write-PubgLaunchTrace 'Steam 尚未執行，將以靜默模式啟動 Steam 並開啟 PUBG。'
            try { Start-PubgThroughSteam -StartClient }
            catch { Set-Status ('PUBG | 無法啟動 Steam：' + $_.Exception.Message) }
        } elseif ($steam.Running -eq 0 -and $steam.Updating -eq 0) {
            $state.SteamReadyAt = $clock.Elapsed.TotalSeconds
            $state.SteamWaitUntil = $state.SteamReadyAt + 20
            $timer.Interval = 250
            Set-Status 'PUBG | Steam 已就緒，等候複查'
        } elseif ($steam.Updating -eq 1) {
            $state.SteamWaitUntil = $clock.Elapsed.TotalSeconds + 900
            Set-Status 'PUBG | Steam 正在更新遊戲'
        } elseif ($steam.Running -eq 1) {
            $state.LaunchUntil = $clock.Elapsed.TotalSeconds + 180
            Watch-PubgLaunchWindow
            # Steam could have shown the window between the initial probe and hook registration.
            if ($state.LaunchWindowHookActive) {
                $existingWindow = Get-Game -Refresh
                if ($existingWindow) { Confirm-PubgLaunchWindow $existingWindow $existingWindow.MainWindowHandle }
            }
        } else {
            Write-Diagnostic 'steam_restart' 'steam_state_unknown' @{ message = 'Steam 狀態無法確認'; running = $steam.Running; updating = $steam.Updating } -Level warn
            Set-Status 'PUBG | Steam 狀態無法確認，請從 Steam 啟動遊戲'
        }
    }
    $timer.Start()
    [System.Windows.Forms.Application]::Run($context)
} finally {
    if ($state.RestartAttempt) { Set-RestartStage $state.RestartAttempt.Stage 'Assistant exited before restart completed' 'cancelled' }
    if ($timer) { $timer.Dispose() }
    Stop-PubgLaunchWindowWatch
    Close-GpuWorker
    if ($state.TrendWindow -and -not $state.TrendWindow.IsDisposed) { $state.TrendWindow.Dispose() }
    if ($tray) { $tray.Visible = $false; $tray.Dispose() }
    if ($customTrayIcon) { $customTrayIcon.Dispose() }
    if ($trayIconStream) { $trayIconStream.Dispose() }
    if ($menu) { $menu.Dispose() }
    if ($context) { $context.Dispose() }
    if ($state.Round -and -not $state.Round.SummarySaved) { Save-RoundSummary $state.Round }
    Complete-GameDiagnostic 'guardian_exited'
    if ($state.ObservationWriter) { $state.ObservationWriter.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

    $logs = @(Get-ChildItem -LiteralPath $root.FullName -File -Filter '*.log' |
        Where-Object {
            $_.Name -match $namePattern -and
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

function Open-DiagnosticLog {
    if ($state.ObservationWriter -or $state.ObservationLimitReached) { return }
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
}

$diagnosticLabels = @{
    assistant_started = '助手啟動'; start = '開始記錄'; end = '停止記錄'
    session_start = '偵測到 PUBG 開啟'; game_window_gone = 'PUBG 視窗已關閉'
    phase_changed = '助手判定遊戲狀態'; vram_sample = '顯存取樣'
    game_log_read_failed = '無法讀取遊戲日誌，暫停本次離場判定'
    exit_recheck_failed = '離場複查失敗，已取消重啟'
    monitor_error = '監控流程發生例外'
    diagnostic_start_failed = '無法開啟日誌'
    platform_detected = '確認顯存平台'; stutter_marked = '卡頓標記'
    restart_status = 'Steam 重啟狀態'
    round_summary = '已記錄逐場顯存'; gpu_query_failed = '顯卡計數器讀取失敗'
    restart_cancelled = '取消重啟'; session_end = '本次遊玩結束'
    threshold_changed = '已更新重啟門檻'; launch_request_failed = 'Steam 啟動請求失敗'
    game_log_read_resumed = '已恢復讀取遊戲日誌'; restart_skipped = '本場不重啟'
    exit_recheck_started = '等待離場複查'; close_skipped = '略過關閉遊戲'
}

$diagnosticCategories = @{
    assistant = '助手'; play_state = '遊戲'; vram = '顯存'
    close_gate = '重啟'; steam_restart = '啟動'
}

function Write-Diagnostic {
    param(
        [ValidateSet('play_state', 'vram', 'close_gate', 'steam_restart', 'assistant')]
        [string]$Block,
        [string]$Kind,
        [System.Collections.IDictionary]$Data,
        [ValidateSet('info', 'warn', 'error')][string]$Level = 'info'
    )
    if (-not $Observe) { return }
    $message = if ($Data.message) { ([string]$Data.message -replace '[\r\n]+',' ').Trim() }
    elseif ($diagnosticLabels.ContainsKey($Kind)) { $diagnosticLabels[$Kind] }
    else { $Kind.Replace('_',' ') }
    $flat = @{}
    foreach ($key in $Data.Keys) {
        if ($Data[$key] -is [System.Collections.IDictionary]) {
            foreach ($subkey in $Data[$key].Keys) { $flat["$key.$subkey"] = $Data[$key][$subkey] }
        } else { $flat[$key] = $Data[$key] }
    }
    $details = foreach ($key in ($flat.Keys | Sort-Object)) {
        if ($key -eq 'message') { continue }
        $value = $flat[$key]
        if ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) { continue }
        if ($key -like '*_bytes') {
            $key = $key -replace '_bytes$', '_gib'
            $value = ([double]$value / 1GB).ToString('F2', [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($value -is [IFormattable]) {
            $value = $value.ToString($null, [Globalization.CultureInfo]::InvariantCulture)
        } else {
            $value = [string]$value -replace '[\r\n]+',' '
        }
        if ($value -match '[\s="|\\]') { $value = ConvertTo-Json -InputObject $value -Compress }
        '{0}={1}' -f $key, $value
    }
    $category = if ($Level -eq 'info') { $diagnosticCategories[$Block] } else { "$Block.$Kind" }
    $line = '[{0:yyyy-MM-dd HH:mm:ss.fff zzz}] [{1}] [{2}] {3}' -f
        (Get-Date), $Level.ToUpperInvariant(), $category, $message
    if ($details) { $line += ' | ' + ($details -join '  ') }
    try { [Console]::WriteLine($line) } catch {}
    if ($Level -eq 'info') { return }
    try {
        Open-DiagnosticLog
        if (-not $state.ObservationWriter) { return }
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
    $tooltip = "VRAMWatch｜$modeLabel`n$Message"
    $tooltip = $tooltip.Substring(0, [Math]::Min(63, $tooltip.Length))
    if ($tray.Text -ne $tooltip) { $tray.Text = $tooltip }
    if ($statusItem.Text -ne $Message) {
        $statusItem.Text = $Message
        if ($Observe) { Write-Diagnostic 'assistant' 'status_changed' @{ message = $Message } }
    }
}

function Write-MenuError {
    param($ErrorRecord)
    Write-Diagnostic 'assistant' 'menu_or_startup_error' @{ message = $ErrorRecord.Exception.Message; line = $ErrorRecord.InvocationInfo.ScriptLineNumber } -Level error
    Set-Status ('PUBG | Error: ' + $ErrorRecord.Exception.Message)
}

function Test-SteamClientRunning {
    [bool](Get-Process -Name steam -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $sessionId } | Select-Object -First 1)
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

function Initialize-PubgWindowEvents {
    if ('VRAMWatch.WindowFocus' -as [type]) { return }
    Add-Type -Namespace VRAMWatch -Name WindowFocus -MemberDefinition @'
private delegate void WindowEvent(System.IntPtr hook, uint eventId, System.IntPtr hwnd,
    int objectId, int childId, uint threadId, uint eventTime);
private static WindowEvent callback;
private static System.Runtime.InteropServices.GCHandle callbackRoot;
private static System.IntPtr showHook;

[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
private static extern System.IntPtr SetWinEventHook(uint firstEvent, uint lastEvent,
    System.IntPtr module, WindowEvent handler, uint process, uint thread, uint flags);
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
private static extern bool UnhookWinEvent(System.IntPtr hook);
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool IsWindowVisible(System.IntPtr hwnd);

[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool IsWindow(System.IntPtr hwnd);
[System.Runtime.InteropServices.DllImport("user32.dll")]
private static extern uint GetWindowThreadProcessId(System.IntPtr hwnd, out uint processId);
public static uint GetWindowProcessId(System.IntPtr hwnd) {
    uint processId;
    GetWindowThreadProcessId(hwnd, out processId);
    return processId;
}
[System.Runtime.InteropServices.DllImport("user32.dll")]
private static extern System.IntPtr GetAncestor(System.IntPtr hwnd, uint flags);

[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
private struct WindowRect { public int Left, Top, Right, Bottom; }
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
private struct MonitorInfo {
    public int Size;
    public WindowRect Monitor, Work;
    public uint Flags;
}
[System.Runtime.InteropServices.DllImport("user32.dll")]
private static extern bool GetWindowRect(System.IntPtr hwnd, out WindowRect bounds);
[System.Runtime.InteropServices.DllImport("user32.dll")]
private static extern System.IntPtr MonitorFromWindow(System.IntPtr hwnd, uint flags);
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Auto)]
private static extern bool GetMonitorInfo(System.IntPtr monitor, ref MonitorInfo info);

public static int[] GetWindowDimensions(System.IntPtr hwnd) {
    WindowRect bounds;
    var monitor = new MonitorInfo();
    monitor.Size = System.Runtime.InteropServices.Marshal.SizeOf(typeof(MonitorInfo));
    if (!GetWindowRect(hwnd, out bounds) || !GetMonitorInfo(MonitorFromWindow(hwnd, 2), ref monitor))
        return null;
    return new[] { bounds.Right - bounds.Left, bounds.Bottom - bounds.Top,
        monitor.Monitor.Right - monitor.Monitor.Left, monitor.Monitor.Bottom - monitor.Monitor.Top };
}
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool IsIconic(System.IntPtr hwnd);
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
private static extern int GetClassName(System.IntPtr hwnd, System.Text.StringBuilder name, int capacity);

public static string ReadWindowClass(System.IntPtr hwnd) {
    var name = new System.Text.StringBuilder(256);
    return GetClassName(hwnd, name, name.Capacity) > 0 ? name.ToString() : "-";
}

public static void Watch(System.Action<System.IntPtr> onVisibleWindow) {
    if (showHook != System.IntPtr.Zero) return;
    const uint EVENT_OBJECT_SHOW = 0x8002;
    const uint EVENT_OBJECT_LOCATIONCHANGE = 0x800B;
    const uint WINEVENT_SKIPOWNPROCESS = 0x0002;
    const uint GA_ROOT = 2;
    callback = (hook, eventId, hwnd, objectId, childId, threadId, eventTime) => {
        if (objectId == 0 && childId == 0 && hwnd != System.IntPtr.Zero &&
            (eventId == EVENT_OBJECT_SHOW || eventId == EVENT_OBJECT_LOCATIONCHANGE) &&
            IsWindowVisible(hwnd) && GetAncestor(hwnd, GA_ROOT) == hwnd)
            onVisibleWindow(hwnd);
    };
    callbackRoot = System.Runtime.InteropServices.GCHandle.Alloc(callback);
    showHook = SetWinEventHook(EVENT_OBJECT_SHOW, EVENT_OBJECT_LOCATIONCHANGE, System.IntPtr.Zero,
        callback, 0, 0, WINEVENT_SKIPOWNPROCESS);
    if (showHook == System.IntPtr.Zero) {
        int error = System.Runtime.InteropServices.Marshal.GetLastWin32Error();
        StopWatching();
        throw new System.ComponentModel.Win32Exception(error);
    }
}

public static void StopWatching() {
    if (showHook != System.IntPtr.Zero && UnhookWinEvent(showHook))
        showHook = System.IntPtr.Zero;
    if (showHook == System.IntPtr.Zero && callbackRoot.IsAllocated) {
        callbackRoot.Free();
        callback = null;
    }
}
'@
}

function Write-PubgLaunchTrace {
    param([string]$Message, [string]$Level = 'info')
    Write-Diagnostic 'steam_restart' 'startup_window' @{ message = $Message } -Level $Level
}

function Confirm-PubgLaunchWindow {
    param($Game, [IntPtr]$Handle)
    if ([VRAMWatch.WindowFocus]::GetWindowProcessId($Handle) -ne $Game.Id -or
        -not [VRAMWatch.WindowFocus]::IsWindowVisible($Handle) -or
        [VRAMWatch.WindowFocus]::IsIconic($Handle)) { return }
    $size = [VRAMWatch.WindowFocus]::GetWindowDimensions($Handle)
    if (-not $size -or $size[0] -le 0 -or $size[1] -le 0) { return }
    if ($size[0] * 3 -lt $size[2] -and $size[1] * 3 -lt $size[3]) {
        if (-not $state.LastSmallLaunchWindow) {
            $state.LastSmallLaunchWindow = $Handle
            Write-PubgLaunchTrace '已略過小型啟動畫面。'
        }
        return
    }
    if ([VRAMWatch.WindowFocus]::ReadWindowClass($Handle) -ne 'UnrealWindow') { return }
    if ($state.LaunchWindowGame) { return }
    $state.LaunchWindowGame = $Game
    Stop-PubgLaunchWindowWatch
    Write-PubgLaunchTrace "確認 PUBG 主視窗，HWND=$Handle，尺寸=$($size[0])×$($size[1])"
}

function Stop-PubgLaunchWindowWatch {
    if ('VRAMWatch.WindowFocus' -as [type]) { [VRAMWatch.WindowFocus]::StopWatching() }
    $state.LaunchWindowHookActive = $false
}

function Watch-PubgLaunchWindow {
    param([int]$TimeoutSeconds = 180)
    Stop-PubgLaunchWindowWatch
    $state.LaunchWindowGame = $null
    $state.LaunchWindowHookActive = $false
    $state.LastSmallLaunchWindow = [IntPtr]::Zero
    Write-PubgLaunchTrace "開始等待 PUBG 視窗通知，等候上限 $TimeoutSeconds 秒。"
    try {
        Initialize-PubgWindowEvents
        [VRAMWatch.WindowFocus]::Watch([Action[IntPtr]]{
            param([IntPtr]$Handle)
            try {
                if ($state.LaunchWindowGame -or
                    [VRAMWatch.WindowFocus]::ReadWindowClass($Handle) -ne 'UnrealWindow') { return }
                $ownerId = [VRAMWatch.WindowFocus]::GetWindowProcessId($Handle)
                if ($ownerId -eq 0) { return }
                $game = Get-Process -Id $ownerId -ErrorAction SilentlyContinue
                if ($game -and $game.ProcessName -eq 'TslGame' -and $game.SessionId -eq $sessionId) {
                    Confirm-PubgLaunchWindow $game $Handle
                }
            } catch {
                Stop-PubgLaunchWindowWatch
                Write-PubgLaunchTrace ('視窗事件處理失敗。' + $_.Exception.Message) -Level error
            }
        })
        $state.LaunchWindowHookActive = $true
    } catch {
        Stop-PubgLaunchWindowWatch
        Write-PubgLaunchTrace ('無法註冊視窗顯示通知。' + $_.Exception.Message) -Level error
    }
}

function Start-PubgThroughSteam {
    param([switch]$StartClient)
    $timeoutSeconds = if ($StartClient) { 300 } else { 180 }
    $state.LaunchTimeoutSeconds = $timeoutSeconds
    $state.LaunchError = $true
    $state.LaunchUntil = $clock.Elapsed.TotalSeconds + $timeoutSeconds
    Watch-PubgLaunchWindow -TimeoutSeconds $timeoutSeconds
    try {
        if ($StartClient) {
            $steamInstall = Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue
            $steamExe = $steamInstall.SteamExe
            if (-not $steamExe -and $steamInstall.SteamPath) {
                $steamExe = Join-Path $steamInstall.SteamPath 'steam.exe'
            }
            if (-not $steamExe -or -not (Test-Path -LiteralPath $steamExe -PathType Leaf)) {
                throw '找不到 Steam 用戶端，請確認 Steam 已安裝。'
            }
            Start-Process -FilePath $steamExe -ArgumentList '-silent', '-applaunch', '578080' -ErrorAction Stop
        } else {
            Start-Process 'steam://rungameid/578080' -ErrorAction Stop
        }
    }
    catch {
        $state.LaunchUntil = $null
        Stop-PubgLaunchWindowWatch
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
    if ($StartClient) { Set-Status 'PUBG | 等待 Steam 啟動與遊戲視窗' }
    else { Set-Status 'PUBG | Steam launch requested' }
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
            if ($sameRequest) {
                if ($work.Pipeline.Streams.Error.Count) { throw $work.Pipeline.Streams.Error[0] }
                if ($_.Exception.InnerException -and $_.Exception.InnerException.ErrorRecord) {
                    throw $_.Exception.InnerException.ErrorRecord
                }
                throw
            }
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
        $identity = '{0}/{1:o}' -f $GameId, $state.GameStarted
        $key = '{0}/{1:o}/{2}' -f $identity, $Round.Match, $state.SampleEpoch
        $memory = Get-AsyncAdapterMemory -GameId $GameId -Key $key -GameIdentity $identity
        if ($state.GpuPending) { return }
        if (-not $memory) { throw 'GPU unavailable or ambiguous. Use -ListAdapters.' }
        if ($Round.Adapter -and $Round.Adapter -ne $memory.Name) { throw 'GPU adapter changed within the round.' }
        $Round.Adapter = $memory.Name
        if ($state.DetectedAdapter.Name -ne $memory.Name) {
            $state.DetectedAdapter = @{ Name = $memory.Name; Model = $memory.Model; Capacity = $memory.Capacity }
            $selection = if ($AdapterInstance -or $AdapterName) { '已確認指定顯卡' } else { '已自動辨識遊玩顯卡' }
            Write-Diagnostic 'vram' 'adapter_detected' @{
                message = ('{0}：{1}' -f $selection, $memory.Model); dedicated_capacity_bytes = $memory.Capacity
            }
        }
        $state.LastMemorySample = [ordered]@{
            dedicated_bytes = $memory.DedicatedUsage; shared_bytes = $memory.SharedUsage
            sample_ms = $clock.ElapsedMilliseconds; round = $Round.Number
        }
        return $memory
    } catch {
        $state.GpuPending = $false
        $state.LastMemorySample = $null
        $timedOut = $_.FullyQualifiedErrorId -like 'HRESULT 0x40004*' -or
            $_.CategoryInfo.Category -eq 'OperationTimeout' -or $_.Exception.Message -match '已逾時|timed? out'
        if ($timedOut) { return }
        $detail = $_.Exception.Message.Trim()
        Write-Diagnostic 'vram' 'gpu_query_failed' @{
            message = '第 {0} 場顯存採樣失敗。{1}，已略過此次讀值' -f $Round.Number, $detail
            error_id = $_.FullyQualifiedErrorId
            line = $_.InvocationInfo.ScriptLineNumber
        } -Level error
        Set-Status 'PUBG | 無法確認顯卡讀值'
    }
}

function Save-RoundSummary {
    param([hashtable]$Round)
    if ($Round.SummarySaved) { return }
    $Round.SummarySaved = $true
    $count = $Round.Samples.Count
    if ($count -lt 3) {
        Write-Diagnostic 'vram' 'round_summary' @{
            message = '第 {0} 場，只有 {1} 筆有效樣本，略過本場' -f $Round.Number, $count
            attempts = $Round.Attempts; mode = $Round.Mode
        }
        return
    }

    $baseline = @($Round.Samples | Select-Object -First 3)
    $Round.SampleUsed = [long]($baseline | Measure-Object -Property DedicatedUsage -Average).Average
    Add-LiveVramSample $Round $Round.Samples.ToArray()
    Write-Diagnostic 'vram' 'round_summary' @{
        message = '第 {0} 場，已保存前三筆基準與 {1} 筆後段樣本' -f $Round.Number, ($count - 3)
        attempts = $Round.Attempts; mode = $Round.Mode
        baseline_bytes = $Round.SampleUsed
    }
}

function Set-RestartLimit {
    param($Value, [switch]$StableUsage)
    if ($null -ne $Value -and ([double]::IsNaN($Value) -or [double]::IsInfinity($Value) -or $Value -lt 0.1 -or $Value -gt 128)) {
        throw 'Invalid restart threshold.'
    }
    $stored = if ($StableUsage) {
        'Stable80:' + ([double]$Value).ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    }
    elseif ($null -eq $Value) { 'Off' }
    else { ([double]$Value).ToString([Globalization.CultureInfo]::InvariantCulture) }
    if ($Portable) {
        [IO.Directory]::CreateDirectory($observationRoot) | Out-Null
        [IO.File]::WriteAllText($portableThresholdPath, $stored, [Text.UTF8Encoding]::new($false))
    } else {
        [Microsoft.Win32.Registry]::SetValue($settingsKey, 'RestartGiB', $stored)
    }
    $state.RestartGiB = $Value
    $state.RestartStable80 = [bool]$StableUsage
    if ($null -ne $state.ArmedAt -and $state.Round) { $state.Round.Completed = $true }
    $state.ArmedAt = $null
    $state.SampleEpoch++
    Write-Diagnostic 'close_gate' 'threshold_changed' @{ threshold_gib = $Value; stable_80 = [bool]$StableUsage }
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
        $form.Size = [Drawing.Size]::new(800, 640)
        $form.StartPosition = 'CenterScreen'
        $chart = [Windows.Forms.DataVisualization.Charting.Chart]::new()
        $chart.Dock = 'Fill'
        $form.Controls.Add($chart)
        $saveButton = [Windows.Forms.Button]::new()
        $saveButton.Text = '儲存圖表（PNG）'
        $saveButton.Dock = 'Bottom'
        $saveButton.Height = 34
        $form.Controls.Add($saveButton)
        $saveButton.add_Click({ Save-VramTrendImage })
        $panels = @(
            @{ Name = 'Dedicated'; Label = '專用顯存（GB）'; Color = [Drawing.Color]::RoyalBlue; Marker = 'Circle' }
            @{ Name = 'Shared'; Label = '共用 GPU 記憶體（GB）'; Color = [Drawing.Color]::DarkOrange; Marker = 'Diamond' }
        )
        foreach ($panel in $panels) {
            $area = [Windows.Forms.DataVisualization.Charting.ChartArea]::new($panel.Name)
            $chart.ChartAreas.Add($area)
            $area.AxisX.Title = '場次'
            $area.AxisX.Interval = 1
            $area.AxisY.Title = $panel.Label
            $area.AxisY.LabelStyle.Format = '0.#'
            $area.AxisY.Minimum = 0
            $trend = [Windows.Forms.DataVisualization.Charting.Series]::new($panel.Name + 'Trend')
            $chart.Series.Add($trend)
            $trend.ChartArea = $panel.Name
            $trend.ChartType = 'Line'
            $trend.Color = $panel.Color
            $trend.BorderWidth = 2
            $trend.MarkerStyle = $panel.Marker
            $trend.EmptyPointStyle.Color = [Drawing.Color]::Transparent

            $series = [Windows.Forms.DataVisualization.Charting.Series]::new($panel.Name)
            $chart.Series.Add($series)
            $series.ChartArea = $panel.Name
            $series.ChartType = 'Point'
            $series.Color = $panel.Color
            $series.MarkerStyle = $panel.Marker
        }
        $state.TrendWindow = $form
        $state.TrendChart = $chart
        $chart.add_SizeChanged({ Update-VramTrend })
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
    if (-not $state.LiveSamples.Count) { Set-Status 'PUBG | 尚無圖表資料'; return }
    try {
        Show-VramTrend -Hidden
        [void][IO.Directory]::CreateDirectory($observationRoot)
        Clear-OldGuardianLogs -Directory $observationRoot -NowUtc ([datetime]::UtcNow) -Images
        $path = Join-Path $observationRoot ('Trend-{0:yyyyMMdd-HHmmssfff}-{1}.png' -f (Get-Date), $PID)
        $chart = $state.TrendChart
        if (-not $state.TrendWindow.Visible) { $chart.Size = [Drawing.Size]::new(1600, 850) }
        $chart.SaveImage($path, [Windows.Forms.DataVisualization.Charting.ChartImageFormat]::Png)
        Set-Status 'PUBG | 圖表已儲存'
        Write-Diagnostic 'vram' 'trend_saved' @{ message = '顯存圖表已儲存'; path = $path }
    } catch {
        Write-Diagnostic 'vram' 'trend_save_failed' @{ message = $_.Exception.Message } -Level error
    }
}

function Add-LiveVramSample {
    param($Round, [object[]]$Samples)
    if ($state.LiveSamples.Count -ge 4096) { $state.LiveSamples.RemoveAt(0) }
    $state.TrendDedicatedCapacity = [Math]::Max([long]$state.TrendDedicatedCapacity, [long]$Samples[0].Capacity)
    $state.TrendSharedCapacity = [Math]::Max([long]$state.TrendSharedCapacity, [long]$Samples[0].SharedCapacity)
    $state.LiveSamples.Add([pscustomobject]@{
        Round = $Round.Number
        Samples = $Samples
    })
    Update-VramTrend
}

function Update-VramTrend {
    if (-not $state.TrendWindow -or $state.TrendWindow.IsDisposed) { return }
    $chart = $state.TrendChart
    try {
        $area = $chart.ChartAreas['Dedicated']
        $sharedArea = $chart.ChartAreas['Shared']
        $series = $chart.Series['Dedicated']
        $sharedSeries = $chart.Series['Shared']
        if ($state.TrendDedicatedCapacity -gt 0) { $area.AxisY.Maximum = $state.TrendDedicatedCapacity / 1GB }
        if ($state.TrendSharedCapacity -gt 0) { $sharedArea.AxisY.Maximum = $state.TrendSharedCapacity / 1GB }
        if ($state.LiveSamples.Count) {
            $first = $state.LiveSamples[0].Round
            $end = $state.LiveSamples[$state.LiveSamples.Count - 1].Round
            $visibleWidth = [Math]::Max(1, $chart.ClientSize.Width - 110)
            $span = $end - $first + 2
            $compact = $visibleWidth / $span -lt 18
            $labelInterval = [Math]::Max(1, [Math]::Ceiling(64 * $span / $visibleWidth))
            foreach ($panelArea in $area, $sharedArea) {
                $panelArea.AxisX.Minimum = $first
                $panelArea.AxisX.Maximum = $end + 1
                $panelArea.AxisX.Interval = $labelInterval
            }
            $modeChanged = $chart.Tag -ne $compact
            $chart.Tag = $compact
            foreach ($panelSeries in $series, $sharedSeries, $chart.Series['DedicatedTrend'], $chart.Series['SharedTrend']) {
                if ($modeChanged) { $panelSeries.Points.Clear() }
                while ($panelSeries.Points.Count -and $panelSeries.Points[0].XValue -lt $first) {
                    $panelSeries.Points.RemoveAt(0)
                }
            }
            $dedicatedTrend = $chart.Series['DedicatedTrend']
            $last = if ($dedicatedTrend.Points.Count) { $dedicatedTrend.Points[$dedicatedTrend.Points.Count - 1].XValue } else { $first - 1 }
            $start = $state.LiveSamples.Count
            while ($start -gt 0 -and $state.LiveSamples[$start - 1].Round -gt $last) { $start-- }
            for ($i = $start; $i -lt $state.LiveSamples.Count; $i++) {
                $group = $state.LiveSamples[$i]
                foreach ($panelSeries in $series, $sharedSeries) {
                    $metric = if ($panelSeries.Name -eq 'Dedicated') { 'DedicatedUsage' } else { 'SharedUsage' }
                    $samples = @($group.Samples | Where-Object { $null -ne $_.$metric })
                    if (-not $samples.Count) { continue }
                    $initial = @($group.Samples | Select-Object -First 3 | Where-Object { $null -ne $_.$metric })
                    if ($initial.Count -eq 3) {
                        $representative = ($initial | Measure-Object -Property $metric -Average).Average / 1GB
                        $trend = $chart.Series[$panelSeries.Name + 'Trend']
                        if ($trend.Points.Count) {
                            $previous = $trend.Points[$trend.Points.Count - 1].XValue
                            if ($group.Round -gt $previous + 1) {
                                $gap = $trend.Points.AddXY([double]($previous + 1), 0.0)
                                $trend.Points[$gap].IsEmpty = $true
                            }
                        }
                        $n = $trend.Points.AddXY([double]$group.Round, [double]$representative)
                        $range = $samples | Measure-Object -Property $metric -Minimum -Maximum
                        $trend.Points[$n].ToolTip = '第 {0} 場｜前三筆平均 {1:0.#} GB｜{2} 筆，最低 {3:0.#}、最高 {4:0.#} GB' -f
                            $group.Round, $representative, $samples.Count, ($range.Minimum / 1GB), ($range.Maximum / 1GB)
                    }
                    if ($compact -and $initial.Count -eq 3) { continue }
                    $later = @($group.Samples | Select-Object -Skip 3 | Where-Object { $null -ne $_.$metric })
                    foreach ($sample in $later) {
                        $n = $panelSeries.Points.AddXY([double]$group.Round, [double]($sample.$metric / 1GB))
                        $panelSeries.Points[$n].ToolTip = '{0:HH:mm:ss}｜第 {1} 場｜{2:0.#} GB' -f
                            $sample.Time, $group.Round, ($sample.$metric / 1GB)
                    }
                }
            }
        }
        $title = if (-not $chart.Series['DedicatedTrend'].Points.Count) { '等待進場與首次顯存採樣' }
        elseif ($chart.Tag) { '每場 GPU 記憶體｜代表讀值' }
        else { '每場 GPU 記憶體｜基準與後段採樣' }
        if (-not $chart.Titles.Count) { [void]$chart.Titles.Add($title) }
        elseif ($chart.Titles[0].Text -ne $title) { $chart.Titles[0].Text = $title }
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
        $launchGame = $state.LaunchWindowGame
        if ($launchGame -and $launchGame.HasExited) { $launchGame = $null }
        if ($launchSteam.Running -eq 1 -and $launchSteam.Updating -ne 1 -and $launchGame) {
            $state.LaunchUntil = $null
            if ($state.RestartAttempt) {
                Set-RestartStage 'game_window' 'Restart completed. PUBG game window detected' 'completed'
            } else {
                Set-Status 'PUBG | Game window detected'
            }
        } elseif ($clock.Elapsed.TotalSeconds -ge $state.LaunchUntil) {
            $state.LaunchUntil = $null
            Stop-PubgLaunchWindowWatch
            $state.LaunchError = $true
            Write-PubgLaunchTrace "啟動等待逾時，已收到 PUBG 視窗=$([bool]$launchGame)，Steam Running=$($launchSteam.Running)"
            $message = "PUBG startup timed out after $($state.LaunchTimeoutSeconds) seconds. Check Steam and retry manually."
            if ($state.RestartAttempt) { Set-RestartStage 'game_window' $message 'failed' }
            else { Write-Diagnostic 'steam_restart' 'launch_timeout' @{ message = $message } -Level error; Set-Status $message }
        } else {
            if (-not (Test-SteamClientRunning)) { Set-Status 'PUBG | 等待 Steam 啟動' }
            elseif ($launchSteam.Updating -eq 1) { Set-Status 'PUBG | Steam 正在更新遊戲' }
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
            Save-RoundSummary $state.Round
        }
        $state.LastMemorySample = $null
        $state.ArmedAt = $null
        $state.LogTail.Clear()
        if ($state.GameId) {
            $now = $clock.ElapsedMilliseconds
            if ($null -eq $state.GameWindowMissingSince) {
                $state.GameWindowMissingSince = $now
                return
            }
            if ($now - $state.GameWindowMissingSince -ge 1000) {
                Write-Diagnostic 'play_state' 'game_window_gone' @{ game_pid = $state.GameId }
                Complete-GameDiagnostic 'game_ended_without_guardian_close'
                $context.ExitThread()
            }
            return
        }
        if ((Get-SteamPubgState).Updating -eq 1) {
            Set-Status 'PUBG | Steam 正在更新遊戲'
            return
        }
        if ($state.LaunchError) { Set-Status 'PUBG | Steam launch failed. Open Steam to retry.' }
        else { Set-Status 'PUBG | Waiting for a unique game window' }
        return
    }

    $state.GameWindowMissingSince = $null
    $state.LaunchError = $false
    $started = $game.StartTime
    $newGame = $state.GameId -ne $game.Id -or $state.GameStarted -ne $started
    if ($newGame -or -not $state.DiagnosticOpen) {
        Complete-GameDiagnostic 'game_process_changed'
        $state.DiagnosticOpen = $true
        if ($state.LaunchWindowGame.Id -ne $game.Id) {
            Write-Diagnostic 'play_state' 'session_start' @{ game_pid = $game.Id; threshold_gib = $state.RestartGiB }
        }
    }
    if ($newGame) {
        $state.Round = $null
        if (-not $Observe) { Update-VramTrend }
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
            'In game' { if ($Observe) { '偵測到進場事件' } else { '偵測到進場事件，開始記錄顯存' } }
            'Exit logged' { '偵測到離場訊號' }
            default { '等待可辨識的進場訊號' }
        }
        Write-Diagnostic 'play_state' 'phase_changed' @{ message = $phaseMessage; game_pid = $game.Id; mode_alias = $state.LogTail.ModeAlias }
        Set-Status "PUBG | $phase"
    }

    if ($Observe) { return }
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
            Save-RoundSummary $state.Round
        }
        $state.MatchCount++
        $state.ArmedAt = $null
        $state.LastMemorySample = $null
        $state.Round = @{
            Match = $match; Number = $state.MatchCount; Mode = $state.LogTail.ModeAlias
            NextAt = $nowMs + 60000; SupplementalAt = $nowMs + 300000; Attempts = 0; Samples = [Collections.Generic.List[object]]::new()
            SampleUsed = $null; Completed = $false
        }
    }
    $round = $state.Round
    if ($round.SummarySaved -or ($nowMs -lt $round.NextAt -and -not $round.SamplePending)) { return }
    $memory = Read-RoundMemory $game.Id $round
    $round.SamplePending = $state.GpuPending
    if ($round.SamplePending) { return }
    $round.Attempts++
    if ($memory) {
        $round.Samples.Add([pscustomobject]@{
            DedicatedUsage = $memory.DedicatedUsage; SharedUsage = $memory.SharedUsage; Time = Get-Date
            Capacity = $memory.Capacity; SharedCapacity = $memory.SharedCapacity
        })
        if ($round.Samples.Count -ge 3) {
            if ($round.Samples.Count -eq 3) {
                $round.BaselineBytes = ($round.Samples | Measure-Object -Property DedicatedUsage -Average).Average
                $state.RestartReferenceGiB = $round.BaselineBytes / 1GB
            } elseif ($memory.DedicatedUsage -ge ($round.BaselineBytes + 128MB)) {
                $state.RestartReferenceGiB = [Math]::Max(
                    [double]$state.RestartReferenceGiB, [double]($memory.DedicatedUsage / 1GB))
            }
            $state.RestartReferenceReady = Test-StableVramRestart $round.Samples $null
        }
    }
    if ($round.Samples.Count -eq 5) {
        Save-RoundSummary $round
        return
    }

    $delay = if (-not $memory) { 45000 }
    elseif ($round.Samples.Count -lt 3) { 15000 }
    else { Get-Random -Minimum 28000 -Maximum 33001 }
    $round.NextAt = [Math]::Max([long]$round.NextAt, [long]($nowMs + $delay))
    if ($round.Samples.Count -eq 3) {
        $round.NextAt = [Math]::Max([long]$round.NextAt, [long]$round.SupplementalAt)
    }
}

function Test-StableVramRestart {
    param($Samples, $AppliedGiB)
    if ($Samples.Count -lt 3) { return $false }
    $recent = @($Samples | Select-Object -Last 3)
    $capacity = [long]$recent[0].Capacity
    if ($capacity -le 0) { return $false }
    $minimum = [Math]::Max([double]($capacity * 0.8), [double]($AppliedGiB * 1GB))
    foreach ($sample in $recent) {
        if ($sample.Capacity -ne $capacity -or $sample.DedicatedUsage -lt $minimum) {
            return $false
        }
    }
    $range = $recent | Measure-Object -Property DedicatedUsage -Minimum -Maximum
    return ($range.Maximum - $range.Minimum) -le 128MB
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
    $state.GpuPending = $false
    Save-RoundSummary $round
    if ($null -eq $round.SampleUsed) {
        $round.Completed = $true
        $state.ArmedAt = $null
        Write-Diagnostic 'close_gate' 'restart_skipped' @{ reason = 'no_in_game_sample'; round = $round.Number }
        Set-Status 'PUBG | 離場 | 無場內顯存樣本'
        return
    }
    if ($null -ne $state.ArmedAt -and $nowMs - $state.ArmedAt -lt 5000) { return }

    $used = [long]$round.SampleUsed
    $threshold = $state.RestartGiB
    $stableMode = $state.RestartStable80
    $eligible = if ($stableMode) { Test-StableVramRestart $round.Samples $threshold }
    else { $null -ne $threshold -and $used -ge ($threshold * 1GB) }
    if (-not $eligible) {
        if ($stableMode -or $null -ne $threshold) {
            $reason = if ($stableMode) { 'stable_80_not_met' } else { 'below_threshold' }
            Write-Diagnostic 'close_gate' 'restart_skipped' @{ reason = $reason; round = $round.Number; dedicated_bytes = $used; threshold_gib = $threshold }
        }
        $round.Completed = $true
        $state.ArmedAt = $null
        Set-Status ('PUBG | 離場 | 本場前三筆平均 {0:F2} GB' -f ($used / 1GB))
        return
    }
    if ($null -eq $state.ArmedAt) {
        $state.ArmedAt = $nowMs
        Write-Diagnostic 'close_gate' 'exit_recheck_started' @{ round = $round.Number; dedicated_bytes = $used; threshold_gib = $threshold; stable_80 = $stableMode; delay_ms = 5000 }
        Set-Status 'PUBG | 場內基準達標，等待離場複查'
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
        Write-Diagnostic 'close_gate' 'close_skipped' @{ reason = 'steam_running_not_verified'; game_pid = $game.Id } -Level warn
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
$observationRoot = if ($Portable) { Join-Path $PSScriptRoot 'Log' }
else { Join-Path $env:LOCALAPPDATA 'PUBG-VRAMWatch\Log' }
$portableThresholdPath = Join-Path $observationRoot 'restart-threshold.txt'
$restartGiB = $null
$restartStable80 = $false
try {
    $saved = if ($Portable) {
        if ([IO.File]::Exists($portableThresholdPath)) {
            [IO.File]::ReadAllText($portableThresholdPath).Trim()
        }
    } else {
        [Microsoft.Win32.Registry]::GetValue($settingsKey, 'RestartGiB', $null)
    }
    $restartStable80 = $saved -eq 'Stable80' -or $saved -like 'Stable80:*'
    if ($saved -like 'Stable80:*') { $saved = $saved.Substring(9) }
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
    GameId = $null; GameStarted = $null; GameWindowMissingSince = $null; GameProcess = $null
    GpuWork = $null; GpuRunspace = $null; GpuPending = $false; SampleEpoch = 0L
    LogTail = @{}
    ArmedAt = $null; RestartGiB = $restartGiB; RestartStable80 = $restartStable80; RestartReferenceGiB = $null; RestartReferenceReady = $false; DetectedAdapter = $null
    RestartSequence = 0; RestartAttempt = $null; LastRestartResult = $null
    SteamWaitUntil = $null; SteamReadyAt = $null; QuietUntil = 0; LaunchError = $false
    LaunchUntil = $null; LaunchTimeoutSeconds = 180; ClosingGame = $null
    LaunchWindowGame = $null; LaunchWindowHookActive = $false; LastSmallLaunchWindow = $null
    ObservationWriter = $null; ObservationError = $null; ObservationBytes = 0L; ObservationLimitReached = $false
    DiagnosticOpen = $false; MatchPhaseKey = $null
    MatchCount = 0; Round = $null
    LiveSamples = [Collections.Generic.List[object]]::new(); TrendDedicatedCapacity = 0L; TrendSharedCapacity = 0L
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
        Write-Diagnostic 'assistant' 'already_running' @{ message = '已有另一個助手實例在執行。' } -Level warn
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
    $modeLabel = if ($Portable) { '可攜觀察版' } else { '安裝版' }
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $modeItem = $menu.Items.Add("VRAMWatch｜$modeLabel")
    $modeItem.Enabled = $false
    $statusItem = $menu.Items.Add('Starting...')
    $statusItem.Enabled = $false
    $thresholdItem = $menu.Items.Add('設定重啟門檻')
    $editThreshold = $thresholdItem.DropDownItems.Add('輸入專用顯存門檻（GiB）')
    $stableOption = $thresholdItem.DropDownItems.Add('專用顯存達 80% 且趨穩')
    $offOption = $thresholdItem.DropDownItems.Add('停用自動重啟')
    $editThreshold.add_Click({
        try {
            Add-Type -AssemblyName Microsoft.VisualBasic
            $initial = $state.RestartGiB
            $inputValue = [Microsoft.VisualBasic.Interaction]::InputBox(
                '本場前三筆有效讀值的平均達到此門檻，並確認離場後才允許重啟。', '顯存監控重啟助手｜重啟門檻', [string]$initial)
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
    $stableOption.add_Click({
        try {
            if ($state.RestartReferenceReady -and $null -ne $state.RestartReferenceGiB) {
                Set-RestartLimit $state.RestartReferenceGiB -StableUsage
            }
        }
        catch { Write-MenuError $_ }
    })
    $offOption.add_Click({
        try { Set-RestartLimit $null }
        catch {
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
    $thresholdItem.Visible = -not $Observe
    $trendItem.Visible = -not $Observe
    $menu.add_Opening({
        $reference = $state.RestartReferenceGiB
        $stableOption.Enabled = $state.RestartReferenceReady -and $null -ne $reference
        $stableOption.Text = if ($stableOption.Enabled) { '套用參考值 {0:0.##} GB（80% 且趨穩）' -f $reference }
        elseif ($null -ne $reference) { '參考 {0:0.##} GB（未達 80% 且趨穩條件）' -f $reference }
        else { '套用參考值（等待三筆有效讀值）' }
        $stableOption.Checked = [bool]$state.RestartStable80
        $thresholdItem.Text = if ($state.RestartStable80 -and $null -ne $state.RestartGiB) {
            '重啟門檻：{0:0.##} GB 且趨穩' -f $state.RestartGiB
        } elseif ($state.RestartStable80) { '重啟門檻：80% 且趨穩' }
        elseif ($null -ne $state.RestartGiB) { '重啟門檻：{0:g} GiB' -f $state.RestartGiB }
        elseif ($null -ne $reference) { '重啟停用｜參考 {0:0.##} GB' -f $reference }
        else { '重啟門檻：停用' }
    })
    $diagMenu = $menu.Items.Add('診斷工具')
    $markItem = $diagMenu.DropDownItems.Add('標記卡頓')
    $markItem.add_Click({
        if ($Observe) {
            Write-Diagnostic 'play_state' 'stutter_marked' @{
                message = '手動標記卡頓'; game_pid = $state.GameId; phase = $state.LogTail.Phase
            } -Level warn
            return
        }
        $round = $state.Round
        if ($state.LogTail.Phase -eq 'In game' -and $round -and -not $round.SummarySaved) {
            $round.NextAt = [Math]::Max([long]$round.NextAt, [long]($clock.ElapsedMilliseconds + 45000))
            Write-Diagnostic 'vram' 'sample_deferred' @{
                message = '已標記卡頓，下一筆採樣至少暫緩至標記後 45 秒'; round = $round.Number
            }
        }
        Set-Status 'PUBG | 已標記卡頓'
    })
    $logsItem = $diagMenu.DropDownItems.Add('開啟日誌資料夾')
    $logsItem.Visible = [bool]$Observe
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
    $restartResultItem.Visible = -not $Observe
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
                Stop-PubgLaunchWindowWatch
                $state.ClosingGame = $null
                Set-RestartStage $state.RestartAttempt.Stage $_.Exception.Message 'failed'
            } else { Set-Status ('PUBG | Error: ' + $_.Exception.Message) }
        } finally {
            $timer.Interval = 2000
            if (($null -ne $state.SteamWaitUntil -and $null -ne $state.SteamReadyAt) -or $state.ClosingGame) { $timer.Interval = 250 }
            elseif ($null -ne $state.LaunchUntil -or $null -ne $state.ArmedAt -or $state.GpuPending -or $null -ne $state.GameWindowMissingSince) { $timer.Interval = 1000 }
            $timer.Start()
        }
    })
    if ($LaunchWithSteam -and -not (Get-Game)) {
        $steam = Get-SteamPubgState
        if (-not (Test-SteamClientRunning)) {
            Write-PubgLaunchTrace 'Steam 尚未執行，將以靜默模式啟動 Steam 並開啟 PUBG。'
            try { Start-PubgThroughSteam -StartClient }
            catch { Set-Status ('PUBG | 無法啟動 Steam：' + $_.Exception.Message) }
        } elseif ($steam.Running -eq 0 -and $steam.Updating -eq 0) {
            $state.SteamReadyAt = $clock.Elapsed.TotalSeconds
            $state.SteamWaitUntil = $state.SteamReadyAt + 20
            $timer.Interval = 250
            Set-Status 'PUBG | Steam 已就緒，等候複查'
        } elseif ($steam.Updating -eq 1) {
            $state.SteamWaitUntil = $clock.Elapsed.TotalSeconds + 900
            Set-Status 'PUBG | Steam 正在更新遊戲'
        } elseif ($steam.Running -eq 1) {
            $state.LaunchUntil = $clock.Elapsed.TotalSeconds + 180
            Watch-PubgLaunchWindow
            # Steam could have shown the window between the initial probe and hook registration.
            if ($state.LaunchWindowHookActive) {
                $existingWindow = Get-Game -Refresh
                if ($existingWindow) { Confirm-PubgLaunchWindow $existingWindow $existingWindow.MainWindowHandle }
            }
        } else {
            Write-Diagnostic 'steam_restart' 'steam_state_unknown' @{ message = 'Steam 狀態無法確認'; running = $steam.Running; updating = $steam.Updating } -Level warn
            Set-Status 'PUBG | Steam 狀態無法確認，請從 Steam 啟動遊戲'
        }
    }
    $timer.Start()
    [System.Windows.Forms.Application]::Run($context)
} finally {
    if ($state.RestartAttempt) { Set-RestartStage $state.RestartAttempt.Stage 'Assistant exited before restart completed' 'cancelled' }
    if ($timer) { $timer.Dispose() }
    Stop-PubgLaunchWindowWatch
    Close-GpuWorker
    if ($state.TrendWindow -and -not $state.TrendWindow.IsDisposed) { $state.TrendWindow.Dispose() }
    if ($tray) { $tray.Visible = $false; $tray.Dispose() }
    if ($customTrayIcon) { $customTrayIcon.Dispose() }
    if ($trayIconStream) { $trayIconStream.Dispose() }
    if ($menu) { $menu.Dispose() }
    if ($context) { $context.Dispose() }
    if ($state.Round -and -not $state.Round.SummarySaved) { Save-RoundSummary $state.Round }
    Complete-GameDiagnostic 'guardian_exited'
    if ($state.ObservationWriter) { $state.ObservationWriter.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
