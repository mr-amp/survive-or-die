[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"
$root = Join-Path ([IO.Path]::GetTempPath()) ("sod-recovery-" + [guid]::NewGuid().ToString("N"))
function Assert([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Import-Module { [CmdletBinding()] param([string]$Name) }
function Get-VM { [CmdletBinding()] param([string]$Name) [pscustomobject]@{Name=$Name;State=$global:SOD_RECOVERY_STATE} }
try {
  $null = New-Item -ItemType Directory -Path $root
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot "recover-candidate-vm-deadline.ps1") -Destination $root
  $fixture = @'
param([string]$VmName,[int]$TimeoutSeconds,[int]$StopGraceSeconds,[switch]$RequireExistingDeadline)
if (-not $RequireExistingDeadline) { throw "Strict recovery was not requested." }
$global:SOD_RECOVERY_CALLS++
if ($global:SOD_RECOVERY_CALLS -ge $global:SOD_RECOVERY_SUCCESS_AT) { $global:SOD_RECOVERY_STATE = "Off"; return }
throw "Simulated monitor failure."
'@
  Set-Content -LiteralPath (Join-Path $root "watch-candidate-vm-deadline.ps1") -Value $fixture
  $script = Join-Path $root "recover-candidate-vm-deadline.ps1"
  $global:SOD_RECOVERY_STATE = "Off"
  $global:SOD_RECOVERY_CALLS = 0
  $global:SOD_RECOVERY_SUCCESS_AT = 2
  & $script -VmName SOD-Fixture -MaxAttempts 3
  Assert ($global:SOD_RECOVERY_CALLS -eq 0) "Off VM invoked watchdog."
  $global:SOD_RECOVERY_STATE = "Running"
  & $script -VmName SOD-Fixture -MaxAttempts 3
  Assert ($global:SOD_RECOVERY_CALLS -eq 2 -and $global:SOD_RECOVERY_STATE -eq "Off") "Recovery did not retry and confirm Off."
  $global:SOD_RECOVERY_STATE = "Running"
  $global:SOD_RECOVERY_CALLS = 0
  $global:SOD_RECOVERY_SUCCESS_AT = 99
  $failed = $false
  try { & $script -VmName SOD-Fixture -MaxAttempts 2 } catch { $failed = $_.Exception.Message -like "*Recovery exhausted*" }
  Assert ($failed -and $global:SOD_RECOVERY_CALLS -eq 2) "Recovery did not fail after bounded attempts."
  Write-Host "Mocked recovery supervisor acceptance passed."
} finally {
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Variable SOD_RECOVERY_STATE,SOD_RECOVERY_CALLS,SOD_RECOVERY_SUCCESS_AT -Scope Global -ErrorAction SilentlyContinue
}
