# Run on Windows PowerShell 5.1. No game, Steam account or real GPU queries are needed.
$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot '..\PUBG-VRAMWatch.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($node in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($node.Extent.Text))
}
function Assert-Equal($Actual, $Expected, [string]$Message) {
    if ($Actual -ne $Expected) { throw "$Message : expected [$Expected], got [$Actual]" }
}
function Assert-True($Actual, [string]$Message) {
    if (-not $Actual) { throw $Message }
}
# Invalid values must never reach registry or file writes.
$state = @{ RestartGiB = 10.5 }
foreach ($value in @([double]::NaN, [double]::PositiveInfinity, [double]::NegativeInfinity, 0, 129)) {
    $rejected = $false
    try { Set-RestartLimit $value } catch { $rejected = $_.Exception.Message -eq 'Invalid restart threshold.' }
    Assert-True $rejected "Invalid restart threshold accepted: $value"
}
Assert-Equal $state.RestartGiB 10.5 'Invalid threshold changed state'
# Incremental log parser: baseline, partial line, older stop, valid stop, new match.
$log = [IO.Path]::GetTempFileName()
try {
    $tail = @{}
    Assert-Equal (Get-MatchLogState $log $tail) 'Waiting for match' 'Initial log baseline'
    [IO.File]::AppendAllText($log, '[2026.12.30-01.00.00:000][  1][abc]UTslGameInstance::JoinToDedicatedServer() [GameModeAliase=TRAINING]')
    Assert-Equal (Get-MatchLogState $log $tail) 'Waiting for match' 'Partial event accepted prematurely'
    [IO.File]::AppendAllText($log, "`n")
    Assert-Equal (Get-MatchLogState $log $tail) 'In game' 'Join signal'
    Assert-Equal $tail.ModeAlias 'TRAINING' 'Training mode'
    [IO.File]::AppendAllText($log, "[2026.12.30-00.59.00:000][  1][abc]Command not recognized: Stat DumpHitches -stop`n")
    Assert-Equal (Get-MatchLogState $log $tail) 'In game' 'Stale stop signal'
    [IO.File]::AppendAllText($log, "[2026.12.30-01.01.00:000][  1][abc]Command not recognized: Stat DumpHitches -stop`n")
    Assert-Equal (Get-MatchLogState $log $tail -ForceRead) 'Exit logged' 'Exit signal'
    [IO.File]::AppendAllText($log, "[2026.12.30-01.02.00:000][  1][abc]UTslGameInstance::JoinToDedicatedServer()`n")
    Assert-Equal (Get-MatchLogState $log $tail -ForceRead) 'In game' 'New join must cancel old exit'
} finally { Remove-Item -LiteralPath $log -Force }
# Mock the GPU query in the background runspace, never access real hardware.
function Get-DisplayAdapters {}
function Get-AdapterMemory {
    param([int]$GameId)
    Start-Sleep -Milliseconds 150
    [pscustomobject]@{ Name = 'mock'; DedicatedUsage = [long]$GameId; SharedUsage = 0L }
}
$adapterClass = 'mock'
$AdapterName = ''
$AdapterInstance = ''
$clock = [Diagnostics.Stopwatch]::StartNew()
$state = @{ GpuPending = $false; GpuWork = $null; GpuRunspace = $null }
try {
    $sample = Get-AsyncAdapterMemory -GameId 1 -Key 'old-round' -GameIdentity 'game'
    Assert-True $state.GpuPending 'GPU query must be pending on dispatch'
    Assert-True ($null -eq $sample) 'GPU dispatch returned a premature sample'
    $deadline = $clock.ElapsedMilliseconds + 10000
    do {
        $sample = Get-AsyncAdapterMemory -GameId 2 -Key 'new-round' -GameIdentity 'game'
        if ($state.GpuPending) { Start-Sleep -Milliseconds 20 }
    } while ($state.GpuPending -and $clock.ElapsedMilliseconds -lt $deadline)
    Assert-True (-not $state.GpuPending) 'GPU query did not complete'
    Assert-Equal $sample.DedicatedUsage 2 'Stale GPU result was not discarded'
} finally { Close-GpuWorker }
# Verify both launch modes use the same exit and restart rules.
function Set-Status { param($Message) }
function Write-Diagnostic { param($Block,$Kind,$Data,$Level) }
function Add-LiveVramSample {}
function Save-RoundSummary { param($Round) $Round.SummarySaved = $true }
function Read-RoundMemory { throw 'Exit must not query VRAM' }
function Get-Game { throw 'Game close path reached unexpectedly' }
$match = [datetime]::UtcNow
$game = [pscustomobject]@{ Id = 1 }
$state = @{
    Round = @{ Match = $match; Number = 1; Completed = $false; SampleUsed = 11GB }
    ArmedAt = $null; RestartGiB = 10.5; GpuPending = $true
}
foreach ($Observe in $true, $false) {
    $state.GpuPending = $true
    Invoke-RoundExit -Game $game -Started $match -Phase 'Exit logged' -Match $match -NowMs 1
    Assert-Equal $state.ArmedAt 1 'Either launch mode should arm from the in-game sample'
    Assert-True (-not $state.GpuPending) 'Exit should discard the pending sample'
    Invoke-RoundExit -Game $game -Started $match -Phase 'In game' -Match $match.AddMinutes(1) -NowMs 2
    Assert-True ($null -eq $state.ArmedAt) 'A new match cancels the pending restart'
}
$state.Round.SampleUsed = $null
Invoke-RoundExit -Game $game -Started $match -Phase 'Exit logged' -Match $match -NowMs 3
Assert-True $state.Round.Completed 'Missing sample should finish evaluation'
Assert-True ($null -eq $state.ArmedAt) 'Missing sample must not arm a restart'
$state = @{ MatchCount = 0; Round = $null; LogTail = @{}; GpuPending = $false }
$sampleCalls = 0
function Read-RoundMemory {
    $script:sampleCalls++
    [pscustomobject]@{ DedicatedUsage = 9GB }
}
Invoke-InGame $game $match 0
Invoke-InGame $game $match 59999
Assert-Equal $sampleCalls 0 'The first sample must wait 60 seconds'
Invoke-InGame $game $match 60000
Invoke-InGame $game $match 120000
Assert-Equal $sampleCalls 1 'Only one sample per round'
Assert-Equal $state.Round.SampleUsed 9GB 'Keep the round sample'
function Read-RoundMemory { $script:sampleCalls++ }
Invoke-InGame $game $match.AddMinutes(5) 300000
Invoke-InGame $game $match.AddMinutes(5) 360000
Invoke-InGame $game $match.AddMinutes(5) 420000
Assert-Equal $sampleCalls 2 'An unavailable read must not be retried'
Assert-True ($null -eq $state.Round.SampleUsed) 'A failed read must stay missing'
Write-Host 'VRAMWatch validation passed.'
