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
# Explicitly stub all side effects; observation mode may never close or start a game.
function Set-Status { param($Message) }
function Write-Diagnostic { param($Block,$Kind,$Data,$Level) }
function Add-LiveVramSample {}
function Save-RoundSummary { param($Round) $Round.SummarySaved = $true }
function Read-RoundMemory { throw 'Exit must not query VRAM' }
function Get-Game { throw 'Game close path reached unexpectedly' }
$Observe = $true
$match = [datetime]::UtcNow
$game = [pscustomobject]@{ Id = 1 }
$state = @{
    Round = @{ Match = $match; Number = 1; Completed = $false; FirstInGame = 9GB; Peak = 11GB }
    ArmedAt = $null; RestartGiB = 10.5; GpuPending = $true
}
Invoke-RoundExit -Game $game -Started $match -Phase 'Exit logged' -Match $match -NowMs 0
Assert-True $state.Round.Completed 'Observation did not finish exit evaluation'
Assert-True ($null -eq $state.ArmedAt) 'Observation must never arm a restart'
Assert-True (-not $state.GpuPending) 'Exit should discard the pending sample'
$Observe = $false
$state.Round.Completed = $false
Invoke-RoundExit -Game $game -Started $match -Phase 'Exit logged' -Match $match -NowMs 1
Assert-Equal $state.ArmedAt 1 'In-game peak should arm the restart at exit'
Invoke-RoundExit -Game $game -Started $match -Phase 'In game' -Match $match.AddMinutes(1) -NowMs 2
Assert-True ($null -eq $state.ArmedAt) 'A new match cancels the pending restart'
$state.Round.FirstInGame = $null
Invoke-RoundExit -Game $game -Started $match -Phase 'Exit logged' -Match $match -NowMs 3
Assert-True $state.Round.Completed 'Missing sample should finish evaluation'
Assert-True ($null -eq $state.ArmedAt) 'Missing sample must not arm a restart'
Write-Host 'VRAMWatch validation passed.'
