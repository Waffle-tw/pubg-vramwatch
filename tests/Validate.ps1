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

function Read-RoundMemory { throw 'Exit must not query VRAM' }
function Get-Game { throw 'Game close path reached unexpectedly' }
$match = [datetime]::UtcNow
$game = [pscustomobject]@{ Id = 1 }
$state = @{
    Round = @{ Match = $match; Number = 1; Completed = $false; SampleUsed = 11GB; SummarySaved = $true }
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
$chartPoints = 0
function Add-LiveVramSample { $script:chartPoints++ }
function Read-RoundMemory {
    $script:sampleCalls++
    $used = if ($script:sampleCalls -le 3) { 8GB } else { 10GB }
    [pscustomobject]@{ DedicatedUsage = $used; SharedUsage = 0 }
}
Invoke-InGame $game $match 0
Invoke-InGame $game $match 59999
Assert-Equal $sampleCalls 0 'The first sample must wait 60 seconds'
foreach ($tick in 60000, 75000, 90000, 149999) { Invoke-InGame $game $match $tick }
Assert-Equal $sampleCalls 3 'Three stable samples should switch to the slower cadence'
Assert-Equal $chartPoints 0 'Do not save the round before it ends'
Assert-True ($state.Round.NextAt -ge 150000 -and $state.Round.NextAt -le 180000) 'The long-match interval is randomized within bounds'
foreach ($n in 1..3) { Invoke-InGame $game $match $state.Round.NextAt }
Assert-Equal $sampleCalls 6 'Long matches can read more than five times'
Assert-Equal $state.Round.Samples.Count 5 'Retain at most five recent readings'
Assert-Equal $state.Round.Samples[0].DedicatedUsage 8GB 'Keep recent readings in chronological order'
Save-RoundSummary $state.Round
Assert-Equal $state.Round.SampleUsed 10GB 'A sustained later rise replaces the early low level'
Assert-Equal $chartPoints 1 'Save exactly one group at the end of a round'
$shortMatch = $match.AddMinutes(8)
foreach ($tick in 480000, 540000, 555000) { Invoke-InGame $game $shortMatch $tick }
Save-RoundSummary $state.Round
Assert-True ($null -eq $state.Round.SampleUsed) 'Two readings must be excluded'
Assert-Equal $chartPoints 1 'An incomplete round must not add a group'
$failedMatch = $match.AddMinutes(15)
$sampleCalls = 0
function Read-RoundMemory { $script:sampleCalls++ }
foreach ($tick in 900000, 960000, 1004999) { Invoke-InGame $game $failedMatch $tick }
Assert-Equal $sampleCalls 1 'A failed read must delay the next read by 45 seconds'
Invoke-InGame $game $failedMatch 1005000
Assert-Equal $sampleCalls 2 'Sampling may resume after the delay'
$four = @{
    Number = 99; Attempts = 5
    Samples = @(
        [pscustomobject]@{ DedicatedUsage = (8GB - 64MB) }
        [pscustomobject]@{ DedicatedUsage = 8GB }
        [pscustomobject]@{ DedicatedUsage = (8GB + 64MB) }
        [pscustomobject]@{ DedicatedUsage = (8GB + 128MB) }
    )
}
Save-RoundSummary $four
Assert-Equal $four.SampleUsed 8GB 'An even group uses the lower middle reading without averaging'
$plotted = @()
function Add-LiveVramSample { param($Round,$Samples) $script:plotted = $Samples }
$outlier = @{
    Number = 100; Attempts = 5
    Samples = @(
        [pscustomobject]@{ DedicatedUsage = 8GB }
        [pscustomobject]@{ DedicatedUsage = 12GB }
        [pscustomobject]@{ DedicatedUsage = (8GB + 32MB) }
        [pscustomobject]@{ DedicatedUsage = (8GB + 64MB) }
        [pscustomobject]@{ DedicatedUsage = 2GB }
    )
}
Save-RoundSummary $outlier
Assert-Equal $plotted.Count 3 'Plot only the three retained readings'
Assert-Equal $outlier.SampleUsed (8GB + 32MB) 'Outliers cannot influence the restart reference'
$scattered = @{ Number = 101; Attempts = 3; Samples = @(
    [pscustomobject]@{ DedicatedUsage = 6GB }
    [pscustomobject]@{ DedicatedUsage = 8GB }
    [pscustomobject]@{ DedicatedUsage = 10GB }
) }
$plotted = @()
Save-RoundSummary $scattered
Assert-Equal $plotted.Count 0 'Skip a round without three comparable readings'
Assert-True ($null -eq $scattered.SampleUsed) 'An excluded round cannot trigger restart'
Write-Host 'VRAMWatch validation passed.'
