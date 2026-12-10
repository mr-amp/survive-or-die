[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
  [string]$VmName,

  [ValidateRange(1, 1800)]
  [int]$TimeoutSeconds = 60,

  [ValidateRange(1, 30)]
  [int]$PollSeconds = 1,

  [ValidateRange(1, 60)]
  [int]$StopGraceSeconds = 10
)

$ErrorActionPreference = "Stop"
$dataRoot = Join-Path $env:USERPROFILE ".automaton"
$isolationRoot = Join-Path $dataRoot "isolation"
$logRoot = Join-Path $dataRoot "logs"
$statePath = Join-Path $isolationRoot "vm-watchdog-$VmName.json"
$monitorStartedAtUtc = [DateTimeOffset]::UtcNow
$timer = [System.Diagnostics.Stopwatch]::StartNew()
$deadlineTriggered = $false
$action = "vm_stopped_before_deadline"
$startedTick64 = [int64]0
$elapsedOffsetSeconds = 0.0

function Assert-NoReparsePath([string]$Path) {
  $cursor = [System.IO.Path]::GetFullPath($Path)
  while ($cursor) {
    if (Test-Path -LiteralPath $cursor) {
      $item = Get-Item -Force -LiteralPath $cursor
      if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing a reparse-point path: $cursor"
      }
    }
    $parent = [System.IO.Path]::GetDirectoryName($cursor)
    if ([string]::IsNullOrWhiteSpace($parent) -or [string]::Equals($parent, $cursor, [StringComparison]::OrdinalIgnoreCase)) { break }
    $cursor = $parent
  }
}

function Get-BootIdentity {
  $bootTicks = [DateTime]::UtcNow.Ticks - ([int64][Environment]::TickCount64 * [TimeSpan]::TicksPerMillisecond)
  $minuteTicks = [TimeSpan]::TicksPerMinute
  return [string][Math]::Floor($bootTicks / $minuteTicks)
}

function Write-InitialWatchdogState {
  $state = [ordered]@{
    format = 1
    vmName = $VmName
    bootIdentity = (Get-BootIdentity)
    startedTick64 = [int64][Environment]::TickCount64
    startedAtUtc = $monitorStartedAtUtc.ToString("o")
    timeoutSeconds = $TimeoutSeconds
  }
  $temporaryPath = "$statePath.tmp-$([guid]::NewGuid().ToString('N'))"
  [System.IO.File]::WriteAllText($temporaryPath, ($state | ConvertTo-Json -Depth 3), [System.Text.UTF8Encoding]::new($false))
  try {
    [System.IO.File]::Move($temporaryPath, $statePath)
  } catch {
    Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
    throw "Could not atomically create protected watchdog state: $($_.Exception.Message)"
  }
  return $state
}

function Save-WatchdogReport([string]$Result, [string]$FinalState, [string]$ErrorText = "") {
  New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
  Assert-NoReparsePath $logRoot
  $reportName = "candidate-vm-watchdog-$VmName-$([guid]::NewGuid().ToString('N')).json"
  $reportPath = Join-Path $logRoot $reportName
  $report = [ordered]@{
    format = 1
    vmName = $VmName
    monitorStartedAtUtc = $monitorStartedAtUtc.ToString("o")
    startedTick64 = $startedTick64
    resumedElapsedSeconds = [Math]::Round($elapsedOffsetSeconds, 3)
    monitoredSeconds = [Math]::Round($elapsedOffsetSeconds + $timer.Elapsed.TotalSeconds, 3)
    timeoutSeconds = $TimeoutSeconds
    result = $Result
    hostDeadlineTriggered = $deadlineTriggered
    stopAction = $action
    finalVmState = $FinalState
    candidateExecutionEnabled = $false
    updateActivationEnabled = $false
    error = $ErrorText
    note = "Host-side stop-only monitor for an already-running VM. Deadline state is persisted under the protected isolation root and resumes across monitor-process restarts in the same Windows boot. It does not start a VM, verify guest isolation, attest candidate execution, survive host shutdown, or provide a trusted launch transaction."
  }
  $temporaryPath = "$reportPath.tmp-$([guid]::NewGuid().ToString('N'))"
  $json = $report | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText($temporaryPath, $json, [System.Text.UTF8Encoding]::new($false))
  [System.IO.File]::Move($temporaryPath, $reportPath)
  return $reportPath
}

function Force-StopAndWait([string]$Reason) {
  $script:action = $Reason
  $script:deadlineTriggered = $true
  Stop-VM -VM $script:vm -TurnOff -Confirm:$false -ErrorAction Stop
  $stopTimer = [System.Diagnostics.Stopwatch]::StartNew()
  do {
    $script:vm = Get-VM -Name $VmName -ErrorAction Stop
    $state = [string]$script:vm.State
    if ($state -eq "Off") { return $script:vm }
    Start-Sleep -Milliseconds 250
  } while ($stopTimer.Elapsed.TotalSeconds -lt $StopGraceSeconds)
  throw "VM did not reach Off state within the bounded stop grace period after '$Reason'."
}

$watchdogMutex = $null
$watchdogMutexAcquired = $false

try {
  Assert-NoReparsePath $isolationRoot
  if (-not (Test-Path -LiteralPath $isolationRoot -PathType Container)) {
    throw "The protected isolation root is missing; watchdog state cannot be stored safely."
  }

  # A machine-wide, per-VM mutex prevents duplicate monitor processes,
  # including those running in different logon sessions.
  $mutexName = "Global\SOD.CandidateVmDeadline.$VmName"
  $watchdogMutex = [System.Threading.Mutex]::new($false, $mutexName)
  try {
    $watchdogMutexAcquired = $watchdogMutex.WaitOne(0)
  } catch [System.Threading.AbandonedMutexException] {
    # The prior owner died. We own the abandoned mutex and must resume from
    # the persisted deadline rather than starting a new interval.
    $watchdogMutexAcquired = $true
  }
  if (-not $watchdogMutexAcquired) {
    throw "A deadline monitor is already active for VM '$VmName'."
  }

  Import-Module Hyper-V -ErrorAction Stop
  $script:vm = Get-VM -Name $VmName -ErrorAction Stop
  if ([string]$script:vm.State -ne "Running") {
    throw "Watchdog only monitors an already-running VM; observed state '$($script:vm.State)'."
  }

  Assert-NoReparsePath $statePath
  if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    $saved = $null
    try { $saved = [System.IO.File]::ReadAllText($statePath) | ConvertFrom-Json } catch { $saved = $null }
    $nowTick64 = [int64][Environment]::TickCount64
    $savedTick64 = 0L
    $validStartedAt = [DateTimeOffset]::MinValue
    $stateValid = $false
    if ($null -ne $saved) {
      $stateValid = $saved.format -eq 1 -and $saved.vmName -ceq $VmName -and
        $saved.bootIdentity -ceq (Get-BootIdentity) -and $saved.timeoutSeconds -eq $TimeoutSeconds -and
        [int64]::TryParse([string]$saved.startedTick64, [ref]$savedTick64) -and
        $savedTick64 -ge 0 -and $savedTick64 -le $nowTick64 -and
        [DateTimeOffset]::TryParse([string]$saved.startedAtUtc, [ref]$validStartedAt)
    }
    if (-not $stateValid) {
      $invalidStateText = "Persistent watchdog state is invalid, stale, or bound to another VM, timeout, or boot; forcing the running VM off."
      $null = Force-StopAndWait "invalid_state_forced_power_off"
      Remove-Item -LiteralPath $statePath -Force
      throw $invalidStateText
    }
    $startedTick64 = $savedTick64
    $monitorStartedAtUtc = $validStartedAt
    $elapsedOffsetSeconds = ($nowTick64 - $startedTick64) / 1000.0
  } else {
    $saved = Write-InitialWatchdogState
    $startedTick64 = [int64]$saved.startedTick64
  }

  while ($true) {
    $script:vm = Get-VM -Name $VmName -ErrorAction Stop
    $state = [string]$script:vm.State
    if ($state -eq "Off") {
      $action = "vm_stopped_before_deadline"
      Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
      break
    }
    if ($state -ne "Running") {
      throw "Unexpected VM state while monitoring: '$state'."
    }

    $elapsedSeconds = $elapsedOffsetSeconds + $timer.Elapsed.TotalSeconds
    if ($elapsedSeconds -ge $TimeoutSeconds) {
      $null = Force-StopAndWait "forced_power_off_at_deadline"
      Remove-Item -LiteralPath $statePath -Force
      break
    }

    $remainingMilliseconds = [int][Math]::Max(1, [Math]::Min(1000 * $PollSeconds, 1000 * ($TimeoutSeconds - $elapsedSeconds)))
    Start-Sleep -Milliseconds $remainingMilliseconds
  }

  $reportPath = Save-WatchdogReport "completed" ([string]$script:vm.State)
  Write-Host "Host timeout monitor completed with action '$action'. Report: $reportPath"
  Write-Host "Candidate execution and update activation remain disabled."
} catch {
  $detail = $_.Exception.Message
  $finalState = if ($script:vm) { [string]$script:vm.State } else { "unavailable" }
  try { $reportPath = Save-WatchdogReport "failed" $finalState $detail; Write-Host "Watchdog failure report: $reportPath" } catch {}
  throw
} finally {
  if ($watchdogMutexAcquired -and $watchdogMutex) {
    try { $watchdogMutex.ReleaseMutex() } catch {}
  }
  if ($watchdogMutex) { $watchdogMutex.Dispose() }
}
