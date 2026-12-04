[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("sod-candidate-vm-inspector-" + [guid]::NewGuid().ToString("N"))
$originalProfile = $env:USERPROFILE
$originalSystemDrive = $env:SystemDrive
$env:USERPROFILE = $root
$global:SOD_INSPECTOR_SCENARIO = "baseline"
$isolationRoot = Join-Path $root ".automaton\isolation"
$vmRoot = Join-Path $isolationRoot "fixture"
$null = New-Item -ItemType Directory -Force -Path $vmRoot
$baseDisk = Join-Path $vmRoot "guest-base.vhdx"
$workDisk = Join-Path $vmRoot "guest-work.vhdx"
$inputIso = Join-Path $vmRoot "candidate-input.iso"
$outputDisk = Join-Path $vmRoot "candidate-output.vhdx"
$extraDisk = Join-Path $vmRoot "candidate-extra.vhdx"
[System.IO.File]::WriteAllBytes($baseDisk, [byte[]]@(0))
[System.IO.File]::WriteAllBytes($workDisk, [byte[]]@(1))
[System.IO.File]::WriteAllBytes($inputIso, [byte[]]@(4, 5, 6))
[System.IO.File]::WriteAllBytes($outputDisk, [byte[]]@(2))
[System.IO.File]::WriteAllBytes($extraDisk, [byte[]]@(3))
$env:SystemDrive = "C:"

function Assert([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

# Mock only the Hyper-V observation commands. The actual inspector, path checks,
# report generation and fail-closed policy execute in this PowerShell process.
function Import-Module {
  [CmdletBinding()]
  param([string]$Name)
}
function Get-VM {
  [CmdletBinding()]
  param([string]$Name)
  [pscustomobject]@{ Name = $Name; State = "Off"; Generation = 2; ConfigurationLocation = $vmRoot }
}
function Get-VMNetworkAdapter {
  [CmdletBinding()]
  param($VM)
  return @()
}
function Get-VMDvdDrive {
  [CmdletBinding()]
  param($VM)
  $drives = @([pscustomobject]@{ Name = "DVD"; Path = $inputIso })
  if ($global:SOD_INSPECTOR_SCENARIO -eq "extra-dvd") { $drives += [pscustomobject]@{ Name = "DVD 2"; Path = $inputIso } }
  if ($global:SOD_INSPECTOR_SCENARIO -eq "unconfined-iso") { $drives[0].Path = Join-Path $root "outside.iso" }
  return $drives
}
function Get-VMIntegrationService {
  [CmdletBinding()]
  param($VM)
  $guestEnabled = $global:SOD_INSPECTOR_SCENARIO -eq "guest-service"
  $exchangeEnabled = $global:SOD_INSPECTOR_SCENARIO -eq "key-value-exchange"
  @(
    [pscustomobject]@{ Name = "Guest Service Interface"; Enabled = $guestEnabled },
    [pscustomobject]@{ Name = "Key-Value Pair Exchange"; Enabled = $exchangeEnabled }
  )
}
function Get-VMMemory {
  [CmdletBinding()]
  param($VM)
  [pscustomobject]@{ DynamicMemoryEnabled = $false; Startup = 4GB; Maximum = 4GB }
}
function Get-VMProcessor {
  [CmdletBinding()]
  param($VM)
  [pscustomobject]@{ Count = 2; Maximum = 35 }
}
function Get-VMSnapshot {
  [CmdletBinding()]
  param($VM)
  return @()
}
function Get-VMHardDiskDrive {
  [CmdletBinding()]
  param($VM)
  $outputReadOnly = $global:SOD_INSPECTOR_SCENARIO -eq "readonly-output"
  $workReadOnly = $global:SOD_INSPECTOR_SCENARIO -eq "readonly-work"
  $disks = @(
    [pscustomobject]@{ Path = $workDisk; ReadOnly = $workReadOnly },
    [pscustomobject]@{ Path = $outputDisk; ReadOnly = $outputReadOnly }
  )
  if ($global:SOD_INSPECTOR_SCENARIO -eq "extra-disk") { $disks += [pscustomobject]@{ Path = $extraDisk; ReadOnly = $false } }
  return $disks
}
function Get-VHD {
  [CmdletBinding()]
  param([string]$Path)
  $parent = if ($Path -eq $workDisk) { $baseDisk } else { "" }
  if ($Path -eq $workDisk -and $global:SOD_INSPECTOR_SCENARIO -eq "unconfined-parent") { $parent = Join-Path $root "untrusted-parent.vhdx" }
  $size = if ($Path -eq $workDisk) { 2GB } else { 512MB }
  $type = if ($Path -eq $workDisk) { "Differencing" } else { "Dynamic" }
  [pscustomobject]@{ Size = $size; VhdFormat = "VHDX"; VhdType = $type; ParentPath = $parent }
}
function Get-CimInstance {
  [CmdletBinding()]
  param([string]$ClassName, [string]$Filter)
  [pscustomobject]@{ FreeSpace = 20GB }
}

$inspector = Join-Path $PSScriptRoot "inspect-candidate-vm.ps1"
$reportPath = Join-Path $root ".automaton\logs\candidate-vm-isolation-readiness.json"
try {
  $cases = @(
    @{ Name = "baseline"; ExpectedFailure = @() },
    @{ Name = "extra-dvd"; ExpectedFailure = @("single_confined_candidate_input_iso") },
    @{ Name = "unconfined-iso"; ExpectedFailure = @("single_confined_candidate_input_iso") },
    @{ Name = "guest-service"; ExpectedFailure = @("guest_service_interface_disabled") },
    @{ Name = "key-value-exchange"; ExpectedFailure = @("key_value_pair_exchange_disabled") },
    @{ Name = "extra-disk"; ExpectedFailure = @("exact_guest_work_and_output_disk_set", "virtual_disks_confined_and_bounded_vhdx") },
    @{ Name = "readonly-work"; ExpectedFailure = @("guest_work_disk_writable") },
    @{ Name = "readonly-output"; ExpectedFailure = @("candidate_output_disk_writable") },
    @{ Name = "unconfined-parent"; ExpectedFailure = @("guest_work_parent_confined_and_output_unparented", "guest_work_disk_uses_confined_base") }
  )
  foreach ($case in $cases) {
    $global:SOD_INSPECTOR_SCENARIO = $case.Name
    & $inspector -VmName "SOD-Candidate-fixture" | Out-Null
    $report = Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json
    Assert (-not $report.candidateExecutionEnabled -and -not $report.activationEnabled) "Inspector enabled execution for scenario $($case.Name)."
    Assert ($report.status -eq "blocked") "Inspector did not keep scenario $($case.Name) blocked pending trusted guest controls."
    $failed = @($report.checks | Where-Object { -not $_.passed } | ForEach-Object { $_.check })
    foreach ($check in $case.ExpectedFailure) {
      Assert ($failed -contains $check) "Scenario $($case.Name) failed to detect $check."
    }
    if ($case.Name -eq "baseline") {
      Assert (@($report.checks | Where-Object { -not $_.passed }).Count -eq 0) "Baseline measured VM configuration unexpectedly failed a host observation check."
      Assert ($report.blockers -contains "trusted_guest_job_object_bootstrap_not_installed") "Baseline lost the required guest runner blocker."
    }
  }
  Write-Host "Hyper-V inspector acceptance passed: read-only ISO, guest services, extra disk, read-only output and confined differencing-parent cases; execution remained disabled."
} finally {
  $env:USERPROFILE = $originalProfile
  $env:SystemDrive = $originalSystemDrive
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Variable SOD_INSPECTOR_SCENARIO -Scope Global -ErrorAction SilentlyContinue
}
