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
$logRoot = Join-Path $env:USERPROFILE ".automaton\logs"
$monitorStartedAtUtc = [DateTimeOffset]::UtcNow
$timer = [System.Diagnostics.Stopwatch]::StartNew()
$deadlineTriggered = $false
$action = "vm_stopped_before_deadline"

function Assert-NoReparsePath([string]$Path) {
  $cursor = [System.IO.Path]::GetFullPath($Path)
  while ($cursor) {
    if (Test-Path -LiteralPath $cursor) {
      $item = Get-Item -Force -LiteralPath $cursor
      if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing a reparse-point path in watchdog output: $cursor"
      }
    }
    $parent = [System.IO.Path]::GetDirectoryName($cursor)
    if ([string]::IsNullOrWhiteSpace($parent) -or [string]::Equals($parent, $cursor, [StringComparison]::OrdinalIgnoreCase)) { break }
    $cursor = $parent
  }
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
    monitoredSeconds = [Math]::Round($timer.Elapsed.TotalSeconds, 3)
    timeoutSeconds = $TimeoutSeconds
    result = $Result
    hostDeadlineTriggered = $deadlineTriggered
    stopAction = $action
    finalVmState = $FinalState
    candidateExecutionEnabled = $false
    updateActivationEnabled = $false
    error = $ErrorText
    note = "Stop-only monitor for an already-running VM. It does not start a VM, verify guest isolation, attest candidate execution, or survive its own termination or host shutdown."
  }
  $temporaryPath = "$reportPath.tmp-$([guid]::NewGuid().ToString('N'))"
  $json = $report | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText($temporaryPath, $json, [System.Text.UTF8Encoding]::new($false))
  [System.IO.File]::Move($temporaryPath, $reportPath)
  return $reportPath
}

try {
  Import-Module Hyper-V -ErrorAction Stop
  $vm = Get-VM -Name $VmName -ErrorAction Stop
  if ([string]$vm.State -ne "Running") {
    throw "Watchdog only monitors an already-running VM; observed state '$($vm.State)'."
  }

  while ($true) {
    $vm = Get-VM -Name $VmName -ErrorAction Stop
    $state = [string]$vm.State
    if ($state -eq "Off") {
      $action = "vm_stopped_before_deadline"
      break
    }
    if ($state -ne "Running") {
      throw "Unexpected VM state while monitoring: '$state'."
    }

    if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
      $deadlineTriggered = $true
      $action = "forced_power_off_at_deadline"
      Stop-VM -VM $vm -TurnOff -Confirm:$false -ErrorAction Stop
      $stopTimer = [System.Diagnostics.Stopwatch]::StartNew()
      do {
        $vm = Get-VM -Name $VmName -ErrorAction Stop
        $state = [string]$vm.State
        if ($state -eq "Off") { break }
        Start-Sleep -Milliseconds 250
      } while ($stopTimer.Elapsed.TotalSeconds -lt $StopGraceSeconds)
      if ($state -ne "Off") {
        throw "VM did not reach Off state within the bounded stop grace period."
      }
      break
    }

    Start-Sleep -Milliseconds ([Math]::Min(1000 * $PollSeconds, 1000 * ($TimeoutSeconds - [int]$timer.Elapsed.TotalSeconds)))
  }

  $reportPath = Save-WatchdogReport "completed" ([string]$vm.State)
  Write-Host "Host timeout monitor completed with action '$action'. Report: $reportPath"
  Write-Host "Candidate execution and update activation remain disabled."
} catch {
  $detail = $_.Exception.Message
  $finalState = if ($vm) { [string]$vm.State } else { "unavailable" }
  try { $reportPath = Save-WatchdogReport "failed" $finalState $detail; Write-Host "Watchdog failure report: $reportPath" } catch {}
  throw
}
