[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,40}$')]
  [string]$VmName,

  [Parameter(Mandatory = $true)]
  [ValidateNotNullOrEmpty()]
  [string]$GuestBaseVhdx,

  [Parameter(Mandatory = $true)]
  [ValidatePattern('^[A-Fa-f0-9]{64}$')]
  [string]$ExpectedGuestBaseSha256,

  [Parameter(Mandatory = $true)]
  [ValidateNotNullOrEmpty()]
  [string]$CandidateIso
)

# This script prepares a stopped, disconnected VM only. It never starts the VM
# and never launches candidate code. Candidate execution remains fail-closed
# until a trusted guest bootstrap, host deadline controller, signed attestation
# and independent Windows acceptance are implemented.
$ErrorActionPreference = "Stop"
$dataDir = Join-Path $env:USERPROFILE ".automaton"
$isolationRoot = Join-Path $dataDir "isolation"
$runRoot = Join-Path $isolationRoot $VmName
$imageRoot = Join-Path $isolationRoot "images"
$vmRoot = Join-Path $runRoot "vm"
$inputIsoPath = Join-Path $runRoot "candidate-input.iso"
$baseImagePath = Join-Path $imageRoot "guest-base.vhdx"
$workDiskPath = Join-Path $runRoot "guest-work.vhdx"
$outputDiskPath = Join-Path $runRoot "candidate-output.vhdx"
$reportPath = Join-Path $runRoot "preparation.json"
$createdIsolationRoot = $false
$createdRunRoot = $false
$vmCreated = $false
$vm = $null

# Fixed policy bounds. These are deliberately not caller-adjustable.
$memoryBytes = 4GB
$processorCount = 2
$maximumCpuPercent = 35
$maximumCandidateIsoBytes = 1GB
$maximumGuestDiskBytes = 16GB
$maximumOutputDiskBytes = 1GB
$hostReserveBytes = 2GB

function Test-ContainedPath([string]$Root, [string]$Candidate) {
  if ([string]::IsNullOrWhiteSpace($Root) -or [string]::IsNullOrWhiteSpace($Candidate)) { return $false }
  try {
    $fullRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $fullCandidate = [System.IO.Path]::GetFullPath($Candidate)
    $prefix = $fullRoot + [System.IO.Path]::DirectorySeparatorChar
    if (-not $fullCandidate.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    $cursor = $fullCandidate
    while ($cursor) {
      if (Test-Path -LiteralPath $cursor) {
        $item = Get-Item -Force -LiteralPath $cursor
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
      }
      if ([string]::Equals($cursor.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar), $fullRoot, [StringComparison]::OrdinalIgnoreCase)) { break }
      if (-not $cursor.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $false }
      $cursor = [System.IO.Path]::GetDirectoryName($cursor)
    }
    return $true
  } catch { return $false }
}

function Assert-Administrator {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = [Security.Principal.WindowsPrincipal]::new($identity)
  if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run candidate VM preparation from an elevated PowerShell session."
  }
}

try {
  Assert-Administrator
  Import-Module Hyper-V -ErrorAction Stop

  $candidateSource = (Resolve-Path -LiteralPath $CandidateIso -ErrorAction Stop).Path
  $baseSource = (Resolve-Path -LiteralPath $GuestBaseVhdx -ErrorAction Stop).Path
  if (-not (Test-Path -LiteralPath $candidateSource -PathType Leaf) -or
      -not (Test-Path -LiteralPath $baseSource -PathType Leaf)) {
    throw "Candidate ISO and guest base image must both be existing files."
  }
  if (-not (Test-ContainedPath ([System.IO.Path]::GetPathRoot($candidateSource)) $candidateSource) -or
      -not (Test-ContainedPath ([System.IO.Path]::GetPathRoot($baseSource)) $baseSource)) {
    throw "Input media path is unsafe or traverses a reparse point."
  }
  $candidateItem = Get-Item -Force -LiteralPath $candidateSource
  $baseItem = Get-Item -Force -LiteralPath $baseSource
  if ($candidateItem.Length -le 0 -or $candidateItem.Length -gt $maximumCandidateIsoBytes) {
    throw "Candidate ISO must be between 1 byte and 1 GiB."
  }
  $actualGuestBaseHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $baseSource -ErrorAction Stop).Hash.ToLowerInvariant()
  if ($actualGuestBaseHash -ne $ExpectedGuestBaseSha256.ToLowerInvariant()) {
    throw "Guest base image hash does not match the owner-pinned SHA-256."
  }
  $baseVhd = Get-VHD -Path $baseSource -ErrorAction Stop
  if ($baseVhd.VhdFormat -ne "VHDX" -or -not [string]::IsNullOrWhiteSpace([string]$baseVhd.ParentPath) -or
      [int64]$baseVhd.Size -le 0 -or [int64]$baseVhd.Size -gt $maximumGuestDiskBytes) {
    throw "Guest base must be a parentless VHDX with a virtual capacity no greater than 16 GiB."
  }
  $profileRoot = [System.IO.Path]::GetPathRoot($dataDir)
  if (-not (Test-ContainedPath $profileRoot $dataDir)) { throw "Owner profile path is a reparse point or unsafe path." }
  if ((Test-Path -LiteralPath $isolationRoot) -and -not (Test-ContainedPath $dataDir $isolationRoot)) {
    throw "Isolation root is a reparse point or unsafe path."
  }
  if ((Test-Path -LiteralPath $imageRoot) -and -not (Test-ContainedPath $isolationRoot $imageRoot)) {
    throw "Guest image directory is a reparse point or unsafe path."
  }
  if (Test-Path -LiteralPath $runRoot) { throw "Refusing to overwrite an existing isolation run directory." }
  if (Test-Path -LiteralPath $baseImagePath) { throw "Refusing to overwrite the pinned guest base image." }
  $existingVm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
  if ($existingVm) { throw "A Hyper-V VM with this name already exists." }

  $isolationDriveRoot = [System.IO.Path]::GetPathRoot($isolationRoot)
  if ($isolationDriveRoot -notmatch '^[A-Za-z]:\\$') { throw "Isolation data must be on a local drive with measurable free space." }
  $driveId = $isolationDriveRoot.Substring(0, 2)
  $drive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$driveId'" -ErrorAction Stop
  $hostFreeBytes = [int64]$drive.FreeSpace
  $plannedMaximumBytes = [int64]$baseVhd.Size + $maximumGuestDiskBytes + $maximumOutputDiskBytes + $hostReserveBytes
  if ($hostFreeBytes -lt $plannedMaximumBytes) {
    throw "Insufficient system-drive space for the bounded VM and the required 2 GiB reserve."
  }

  if (-not (Test-Path -LiteralPath $isolationRoot)) {
    $null = New-Item -ItemType Directory -Force -Path $isolationRoot
    $createdIsolationRoot = $true
  }
  # Replace the root DACL before creating any VM artifacts. New subdirectories
  # inherit only these owner, SYSTEM and local Administrators entries.
  $owner = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $acl = [System.Security.AccessControl.DirectorySecurity]::new()
  $acl.SetAccessRuleProtection($true, $false)
  $inheritance = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
  foreach ($account in @("SYSTEM", "BUILTIN\Administrators", $owner)) {
    $identity = [System.Security.Principal.NTAccount]::new($account)
    $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
      $identity,
      [System.Security.AccessControl.FileSystemRights]::FullControl,
      $inheritance,
      [System.Security.AccessControl.PropagationFlags]::None,
      [System.Security.AccessControl.AccessControlType]::Allow
    )
    $null = $acl.AddAccessRule($rule)
  }
  Set-Acl -LiteralPath $isolationRoot -AclObject $acl -ErrorAction Stop

  $null = New-Item -ItemType Directory -Force -Path $imageRoot
  $null = New-Item -ItemType Directory -Force -Path $runRoot
  $createdRunRoot = $true
  $null = New-Item -ItemType Directory -Force -Path $vmRoot

  [System.IO.File]::Copy($baseSource, $baseImagePath, $false)
  $copiedGuestBaseHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $baseImagePath -ErrorAction Stop).Hash.ToLowerInvariant()
  if ($copiedGuestBaseHash -ne $actualGuestBaseHash) { throw "Guest base image changed while it was copied." }
  [System.IO.File]::Copy($candidateSource, $inputIsoPath, $false)
  (Get-Item -Force -LiteralPath $inputIsoPath).Attributes = [System.IO.FileAttributes]::ReadOnly
  $candidateHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $inputIsoPath -ErrorAction Stop).Hash.ToLowerInvariant()
  if ($candidateHash -ne (Get-FileHash -Algorithm SHA256 -LiteralPath $candidateSource -ErrorAction Stop).Hash.ToLowerInvariant()) {
    throw "Candidate ISO changed while it was copied."
  }

  $null = New-VHD -Path $workDiskPath -ParentPath $baseImagePath -Differencing -ErrorAction Stop
  $null = New-VHD -Path $outputDiskPath -SizeBytes $maximumOutputDiskBytes -Fixed -ErrorAction Stop
  $vm = New-VM -Name $VmName -Generation 2 -MemoryStartupBytes $memoryBytes -Path $vmRoot -NoVHD -ErrorAction Stop
  $vmCreated = $true
  Set-VMMemory -VM $vm -DynamicMemoryEnabled $false -StartupBytes $memoryBytes -ErrorAction Stop
  Set-VMProcessor -VM $vm -Count $processorCount -Maximum $maximumCpuPercent -ErrorAction Stop
  Set-VM -VM $vm -AutomaticCheckpointsEnabled $false -ErrorAction Stop

  foreach ($adapter in @(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)) {
    Remove-VMNetworkAdapter -VMNetworkAdapter $adapter -Confirm:$false -ErrorAction Stop
  }
  if (@(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop).Count -ne 0) {
    throw "Hyper-V did not remove every virtual network adapter."
  }

  foreach ($service in @(Get-VMIntegrationService -VM $vm -ErrorAction Stop)) {
    if ($service.Enabled) { Disable-VMIntegrationService -VMName $VmName -Name $service.Name -ErrorAction Stop }
  }
  $dvdDrives = @(Get-VMDvdDrive -VM $vm -ErrorAction Stop)
  if ($dvdDrives.Count -gt 1) { throw "Expected at most one default DVD drive; refusing to alter an unexpected VM topology." }
  if ($dvdDrives.Count -eq 0) {
    $null = Add-VMDvdDrive -VMName $VmName -ErrorAction Stop
    $dvdDrives = @(Get-VMDvdDrive -VM $vm -ErrorAction Stop)
  }
  if ($dvdDrives.Count -ne 1) { throw "Could not establish exactly one candidate DVD drive." }
  Set-VMDvdDrive -VMDvdDrive $dvdDrives[0] -Path $inputIsoPath -ErrorAction Stop
  Add-VMHardDiskDrive -VM $vm -Path $workDiskPath -ErrorAction Stop
  Add-VMHardDiskDrive -VM $vm -Path $outputDiskPath -ErrorAction Stop

  $vm = Get-VM -Name $VmName -ErrorAction Stop
  if ([string]$vm.State -ne "Off" -or @(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop).Count -ne 0) {
    throw "Prepared VM is not stopped and disconnected."
  }
  $report = [ordered]@{
    format = 1
    preparedAt = [DateTimeOffset]::UtcNow.ToString("o")
    vmName = $VmName
    vmState = [string]$vm.State
    generation = 2
    networkAdapterCount = 0
    candidateIsoSha256 = $candidateHash
    candidateIsoBytes = [int64](Get-Item -LiteralPath $inputIsoPath).Length
    guestBaseImageSha256 = $actualGuestBaseHash
    guestBaseCapacityBytes = [int64]$baseVhd.Size
    guestWorkDisk = "guest-work.vhdx"
    guestWorkDiskType = "Differencing"
    outputDisk = "candidate-output.vhdx"
    outputDiskMaximumBytes = $maximumOutputDiskBytes
    startupMemoryBytes = $memoryBytes
    dynamicMemoryEnabled = $false
    processorCount = $processorCount
    maximumCpuPercent = $maximumCpuPercent
    hostFreeBytesAtPreparation = $hostFreeBytes
    protectedRoot = $isolationRoot
    status = "prepared_not_executable"
    candidateExecutionEnabled = $false
    activationEnabled = $false
    blockers = @("trusted_guest_job_object_bootstrap_not_installed", "guest_disk_quota_not_verified", "host_deadline_controller_not_installed", "signed_independent_attestation_missing", "independent_windows_acceptance_required")
  }
  [System.IO.File]::WriteAllText($reportPath, ($report | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
  Write-Host "Prepared stopped, disconnected Hyper-V candidate VM '$VmName'. Candidate execution and update activation remain disabled."
} catch {
  if ($vmCreated -and $vm) {
    Remove-VM -VM $vm -Force -ErrorAction SilentlyContinue
  }
  if ($createdRunRoot -and (Test-Path -LiteralPath $runRoot)) {
    Remove-Item -LiteralPath $runRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
  if ($createdIsolationRoot -and (Test-Path -LiteralPath $isolationRoot)) {
    Remove-Item -LiteralPath $isolationRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
  throw
}
