[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
  [string]$VmName,

  [ValidateRange(1, 60)]
  [int]$StopGraceSeconds = 10
)

# Explicit owner stop for a prepared candidate VM. This never starts a VM or
# executes candidate code. The monitor observes the Off state and exits.
$ErrorActionPreference = "Stop"
$dataRoot = Join-Path $env:USERPROFILE ".automaton"
$isolationRoot = Join-Path $dataRoot "isolation"
$statePath = Join-Path $isolationRoot "vm-watchdog-$VmName.json"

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

if (-not (Test-Path -LiteralPath $isolationRoot -PathType Container)) {
  throw "The protected isolation root is missing."
}
Assert-NoReparsePath $isolationRoot
Assert-NoReparsePath $statePath
Import-Module Hyper-V -ErrorAction Stop
$vm = Get-VM -Name $VmName -ErrorAction Stop
$initialState = [string]$vm.State

if ($initialState -ne "Off") {
  Stop-VM -VM $vm -TurnOff -Confirm:$false -ErrorAction Stop
  $timer = [System.Diagnostics.Stopwatch]::StartNew()
  do {
    $vm = Get-VM -Name $VmName -ErrorAction Stop
    $finalState = [string]$vm.State
    if ($finalState -eq "Off") { break }
    Start-Sleep -Milliseconds 250
  } while ($timer.Elapsed.TotalSeconds -lt $StopGraceSeconds)
  if ($finalState -ne "Off") {
    throw "Owner stop did not confirm the VM reached Off within the bounded grace period."
  }
} else {
  $finalState = "Off"
}

# Clear only this VM's host deadline after its Off state has been observed.
if (Test-Path -LiteralPath $statePath -PathType Leaf) {
  Remove-Item -LiteralPath $statePath -Force -ErrorAction Stop
}

[pscustomobject]@{
  vmName = $VmName
  result = "owner_stopped"
  initialVmState = $initialState
  finalVmState = $finalState
  candidateExecutionEnabled = $false
  updateActivationEnabled = $false
}
