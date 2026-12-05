[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$prepareScript = Join-Path $PSScriptRoot "prepare-candidate-vm.ps1"
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("sod-candidate-vm-prepare-" + [guid]::NewGuid().ToString("N"))
$env:USERPROFILE = $root
$fixtureRoot = Join-Path $root "fixtures"
$null = New-Item -ItemType Directory -Force -Path $fixtureRoot
$basePath = Join-Path $fixtureRoot "guest-base.vhdx"
$isoPath = Join-Path $fixtureRoot "candidate.iso"
[System.IO.File]::WriteAllBytes($basePath, [byte[]]@(1, 2, 3, 4))
[System.IO.File]::WriteAllBytes($isoPath, [byte[]]@(5, 6, 7, 8))
$baseHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $basePath).Hash.ToLowerInvariant()

function Assert([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

# Hyper-V is mocked; all actual path validation, hashing, copying, ACL command
# construction, fail-closed reporting and orchestration run in this process.
$global:SOD_PREPARE_VM_CREATED = $false
$global:SOD_PREPARE_EXISTING_VM = $false
$global:SOD_PREPARE_ADAPTERS = @([pscustomobject]@{ Name = "Default Adapter" })
$global:SOD_PREPARE_DVDS = @([pscustomobject]@{ Name = "DVD"; Path = $null })
$global:SOD_PREPARE_REMOVED_ADAPTERS = 0
$global:SOD_PREPARE_DISABLED_SERVICES = @()
$global:SOD_PREPARE_DISKS = @()
$global:SOD_PREPARE_VM_SETTINGS = @{}
$global:SOD_PREPARE_START_CALLS = 0

function Import-Module {
  [CmdletBinding()]
  param([string]$Name)
  if ($Name -ne "Hyper-V") { throw "Unexpected module import: $Name" }
}
function Set-Acl {
  [CmdletBinding()]
  param([string]$LiteralPath, [System.Security.AccessControl.DirectorySecurity]$AclObject)
  $global:SOD_PREPARE_ACL_PATH = $LiteralPath
  $global:SOD_PREPARE_ACL = $AclObject
}
function Get-VM {
  [CmdletBinding()]
  param([string]$Name)
  if ($global:SOD_PREPARE_EXISTING_VM -or $global:SOD_PREPARE_VM_CREATED) {
    return [pscustomobject]@{ Name = $Name; State = "Off"; Generation = 2 }
  }
  return $null
}
function Get-VHD {
  [CmdletBinding()]
  param([string]$Path)
  if ([System.IO.Path]::GetFileName($Path) -ne "guest-base.vhdx") { throw "Unexpected VHD read: $Path" }
  [pscustomobject]@{ VhdFormat = "VHDX"; VhdType = "Dynamic"; ParentPath = ""; Size = 8GB }
}
function Get-CimInstance {
  [CmdletBinding()]
  param([string]$ClassName, [string]$Filter)
  [pscustomobject]@{ FreeSpace = 40GB }
}
function New-VHD {
  [CmdletBinding()]
  param([string]$Path, [string]$ParentPath, [long]$SizeBytes, [switch]$Differencing, [switch]$Fixed)
  $global:SOD_PREPARE_DISKS += [pscustomobject]@{ Path = $Path; ParentPath = $ParentPath; SizeBytes = $SizeBytes; Differencing = $Differencing.IsPresent; Fixed = $Fixed.IsPresent }
  [pscustomobject]@{ Path = $Path }
}
function New-VM {
  [CmdletBinding()]
  param([string]$Name, [int]$Generation, [long]$MemoryStartupBytes, [string]$Path, [switch]$NoVHD)
  $global:SOD_PREPARE_VM_CREATED = $true
  $global:SOD_PREPARE_VM_SETTINGS = @{ Name = $Name; Generation = $Generation; MemoryStartupBytes = $MemoryStartupBytes; Path = $Path; NoVHD = $NoVHD.IsPresent }
  [pscustomobject]@{ Name = $Name; State = "Off" }
}
function Set-VMMemory {
  [CmdletBinding()]
  param($VM, [bool]$DynamicMemoryEnabled, [long]$StartupBytes)
  $global:SOD_PREPARE_VM_SETTINGS.DynamicMemoryEnabled = $DynamicMemoryEnabled
  $global:SOD_PREPARE_VM_SETTINGS.StartupBytes = $StartupBytes
}
function Set-VMProcessor {
  [CmdletBinding()]
  param($VM, [int]$Count, [int]$Maximum)
  $global:SOD_PREPARE_VM_SETTINGS.ProcessorCount = $Count
  $global:SOD_PREPARE_VM_SETTINGS.MaximumCpuPercent = $Maximum
}
function Set-VM {
  [CmdletBinding()]
  param($VM, [bool]$AutomaticCheckpointsEnabled)
  $global:SOD_PREPARE_VM_SETTINGS.AutomaticCheckpointsEnabled = $AutomaticCheckpointsEnabled
}
function Get-VMNetworkAdapter {
  [CmdletBinding()]
  param($VM)
  return @($global:SOD_PREPARE_ADAPTERS)
}
function Remove-VMNetworkAdapter {
  [CmdletBinding()]
  param($VMNetworkAdapter, [switch]$Confirm)
  $global:SOD_PREPARE_REMOVED_ADAPTERS++
  $global:SOD_PREPARE_ADAPTERS = @()
}
function Get-VMIntegrationService {
  [CmdletBinding()]
  param($VM)
  @([pscustomobject]@{ Name = "Guest Service Interface"; Enabled = $true },
    [pscustomobject]@{ Name = "Key-Value Pair Exchange"; Enabled = $true })
}
function Disable-VMIntegrationService {
  [CmdletBinding()]
  param([string]$VMName, [string]$Name)
  $global:SOD_PREPARE_DISABLED_SERVICES += $Name
}
function Get-VMDvdDrive {
  [CmdletBinding()]
  param($VM)
  return @($global:SOD_PREPARE_DVDS)
}
function Add-VMDvdDrive {
  [CmdletBinding()]
  param([string]$VMName)
  $global:SOD_PREPARE_DVDS = @([pscustomobject]@{ Name = "DVD"; Path = $null })
}
function Set-VMDvdDrive {
  [CmdletBinding()]
  param($VMDvdDrive, [string]$Path)
  $global:SOD_PREPARE_DVDS[0].Path = $Path
}
function Add-VMHardDiskDrive {
  [CmdletBinding()]
  param($VM, [string]$Path)
  $global:SOD_PREPARE_DISKS += [pscustomobject]@{ AttachedPath = $Path }
}
function Start-VM {
  [CmdletBinding()]
  param($VM)
  $global:SOD_PREPARE_START_CALLS++
  throw "Candidate VM must never be started by preparation."
}
function Remove-VM {
  [CmdletBinding()]
  param($VM, [switch]$Force)
  $global:SOD_PREPARE_VM_CREATED = $false
}

try {
  & $prepareScript -VmName "SOD-Candidate-Fixture" -GuestBaseVhdx $basePath -ExpectedGuestBaseSha256 $baseHash -CandidateIso $isoPath
  $runRoot = Join-Path $root ".automaton\isolation\SOD-Candidate-Fixture"
  $report = Get-Content -Raw -LiteralPath (Join-Path $runRoot "preparation.json") | ConvertFrom-Json
  Assert ($report.status -eq "prepared_not_executable") "Preparation did not produce the explicit non-executable status."
  Assert (-not $report.candidateExecutionEnabled -and -not $report.activationEnabled) "Preparation enabled execution or activation."
  Assert ($report.vmState -eq "Off" -and $report.networkAdapterCount -eq 0) "Prepared VM is not stopped and disconnected."
  Assert ($report.outputDiskMaximumBytes -eq 1GB -and $report.startupMemoryBytes -eq 4GB) "Prepared bounds differ from policy."
  Assert ($global:SOD_PREPARE_VM_SETTINGS.ProcessorCount -eq 2 -and $global:SOD_PREPARE_VM_SETTINGS.MaximumCpuPercent -eq 35) "Hyper-V CPU cap was not applied."
  Assert ($global:SOD_PREPARE_VM_SETTINGS.DynamicMemoryEnabled -eq $false) "Dynamic memory was not disabled."
  Assert ($global:SOD_PREPARE_REMOVED_ADAPTERS -eq 1 -and $global:SOD_PREPARE_ADAPTERS.Count -eq 0) "The default network adapter was not removed."
  Assert ($global:SOD_PREPARE_START_CALLS -eq 0) "Preparation attempted to start the candidate VM."
  Assert ($global:SOD_PREPARE_DISABLED_SERVICES.Count -eq 2) "Guest communication integration services were not disabled."
  Assert (@($global:SOD_PREPARE_DISKS | Where-Object { $_.Differencing -and $_.ParentPath -eq (Join-Path $root ".automaton\isolation\images\guest-base.vhdx") }).Count -gt 0) "No differencing work disk was created from the copied base."
  Assert (@($global:SOD_PREPARE_DISKS | Where-Object { $_.Fixed -and $_.SizeBytes -eq 1GB }).Count -gt 0) "The bounded fixed output disk was not created."
  Assert ($global:SOD_PREPARE_ACL.AreAccessRulesProtected) "The isolation root ACL still inherits unrelated permissions."
  Assert ($global:SOD_PREPARE_ACL_PATH -eq (Join-Path $root ".automaton\isolation")) "The restrictive ACL was not applied to the isolation root."
  Assert ($global:SOD_PREPARE_ACL.GetAccessRules($true, $false, [System.Security.Principal.NTAccount]).Count -eq 3) "The isolation root ACL does not contain exactly the owner, SYSTEM and Administrators grants."
  Assert ((Get-Item -Force -LiteralPath (Join-Path $runRoot "candidate-input.iso")).IsReadOnly) "Candidate ISO was not copied as read-only media."
  Assert ($global:SOD_PREPARE_DVDS[0].Path -eq (Join-Path $runRoot "candidate-input.iso")) "Candidate media was not mounted on the single DVD."
  Assert ($report.blockers -contains "trusted_guest_job_object_bootstrap_not_installed") "Missing guest bootstrap was not kept as a blocker."

  $global:SOD_PREPARE_EXISTING_VM = $true
  $rejected = $false
  try { & $prepareScript -VmName "SOD-Candidate-Existing" -GuestBaseVhdx $basePath -ExpectedGuestBaseSha256 $baseHash -CandidateIso $isoPath } catch { $rejected = $true }
  Assert $rejected "Preparation did not reject an existing VM name."
  $global:SOD_PREPARE_EXISTING_VM = $false

  $global:SOD_PREPARE_VM_CREATED = $false
  $rejected = $false
  try { & $prepareScript -VmName "SOD-Candidate-Wrong-Hash" -GuestBaseVhdx $basePath -ExpectedGuestBaseSha256 ("0" * 64) -CandidateIso $isoPath } catch { $rejected = $true }
  Assert $rejected "Preparation did not reject a guest image that missed its pinned digest."
  Assert (-not (Test-Path -LiteralPath (Join-Path $root ".automaton\isolation\SOD-Candidate-Wrong-Hash"))) "Rejected guest image left a prepared run directory."
  Write-Host "Hyper-V preparation acceptance passed: bounded VM, no network, stopped state, pinned guest digest, read-only candidate media, fixed output disk, restricted ACL and fail-closed execution."
} finally {
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Variable SOD_PREPARE_VM_CREATED, SOD_PREPARE_EXISTING_VM, SOD_PREPARE_ADAPTERS, SOD_PREPARE_DVDS, SOD_PREPARE_REMOVED_ADAPTERS, SOD_PREPARE_DISABLED_SERVICES, SOD_PREPARE_DISKS, SOD_PREPARE_VM_SETTINGS, SOD_PREPARE_START_CALLS, SOD_PREPARE_ACL_PATH, SOD_PREPARE_ACL -Scope Global -ErrorAction SilentlyContinue
}
