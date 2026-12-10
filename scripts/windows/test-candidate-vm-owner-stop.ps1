[CmdletBinding()]
param()

$scriptPath = Join-Path $PSScriptRoot "stop-candidate-vm.ps1"
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("sod-vm-owner-stop-" + [guid]::NewGuid().ToString("N"))
$oldProfile = $env:USERPROFILE
$global:SOD_OWNER_STOP_STATE = "Running"
$global:SOD_OWNER_STOP_CALLS = 0
$global:SOD_OWNER_STOP_STUCK = $false
$global:SOD_OWNER_START_CALLS = 0

function Assert([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}
function Import-Module {
  [CmdletBinding()]
  param([string]$Name)
  if ($Name -ne "Hyper-V") { throw "Unexpected module import: $Name" }
}
function Get-VM {
  [CmdletBinding()]
  param([string]$Name)
  [pscustomobject]@{ Name = $Name; State = $global:SOD_OWNER_STOP_STATE }
}
function Stop-VM {
  [CmdletBinding()]
  param([object]$VM, [switch]$TurnOff, [switch]$Confirm)
  if (-not $TurnOff) { throw "Owner stop must request a forced VM power off." }
  $global:SOD_OWNER_STOP_CALLS++
  if (-not $global:SOD_OWNER_STOP_STUCK) { $global:SOD_OWNER_STOP_STATE = "Off" }
}
function Start-VM {
  $global:SOD_OWNER_START_CALLS++
  throw "Owner stop must never start a VM."
}

try {
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $root ".automaton\isolation")
  $env:USERPROFILE = $root
  $isolationRoot = Join-Path $root ".automaton\isolation"
  $statePath = Join-Path $isolationRoot "vm-watchdog-SOD-Fixture.json"
  [System.IO.File]::WriteAllText($statePath, '{"vmName":"SOD-Fixture"}')

  $result = & $scriptPath -VmName "SOD-Fixture" -StopGraceSeconds 1
  Assert ($global:SOD_OWNER_STOP_CALLS -eq 1) "Owner stop did not request exactly one forced stop."
  Assert ($global:SOD_OWNER_STOP_STATE -eq "Off") "Owner stop did not reach Off."
  Assert (-not (Test-Path -LiteralPath $statePath)) "Owner stop did not clear the confirmed-off VM deadline state."
  Assert ($result.candidateExecutionEnabled -eq $false -and $result.updateActivationEnabled -eq $false) "Owner stop enabled a guarded action."
  Assert ($global:SOD_OWNER_START_CALLS -eq 0) "Owner stop attempted to start a VM."

  $global:SOD_OWNER_STOP_STATE = "Off"
  $result = & $scriptPath -VmName "SOD-Fixture" -StopGraceSeconds 1
  Assert ($global:SOD_OWNER_STOP_CALLS -eq 1) "An already-off VM received an unnecessary stop request."
  Assert ($result.finalVmState -eq "Off") "An already-off VM was not reported as stopped."

  $global:SOD_OWNER_STOP_STATE = "Running"
  $global:SOD_OWNER_STOP_STUCK = $true
  $boundedFailure = $false
  try { & $scriptPath -VmName "SOD-Fixture" -StopGraceSeconds 1 | Out-Null }
  catch { $boundedFailure = $_.Exception.Message -like "*did not confirm the VM reached Off*" }
  Assert $boundedFailure "Owner stop reported success without confirming the VM reached Off."
  Assert ($global:SOD_OWNER_START_CALLS -eq 0) "Owner stop attempted to start a VM."
  Write-Host "Owner stop acceptance passed: forces an already-running VM Off, confirms the state, clears its deadline, handles already-Off VMs, fails on bounded stop timeout, and never starts a VM."
} finally {
  $env:USERPROFILE = $oldProfile
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
