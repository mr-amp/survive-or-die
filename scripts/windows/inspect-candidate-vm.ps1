[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
  [string]$VmName
)

$ErrorActionPreference = "Stop"
$dataDir = Join-Path $env:USERPROFILE ".automaton"
$isolationRoot = Join-Path $dataDir "isolation"
$reportPath = Join-Path $dataDir "logs\candidate-vm-isolation-readiness.json"
$blockers = [System.Collections.Generic.List[string]]::new()
$checks = [System.Collections.Generic.List[object]]::new()
$vm = $null
$state = "unavailable"
$generation = 0
$adapterCount = -1
$dvdDriveCount = -1
$candidateInputIsoCount = 0
$candidateInputIsoConfined = $false
$candidateInputIsoBytes = 0L
$candidateInputIsoSha256 = ""
$guestServiceInterfaceEnabled = $true
$keyValuePairExchangeEnabled = $true
$attachedDiskCount = -1
$guestWorkingDiskCount = 0
$candidateOutputDiskCount = 0
$candidateOutputReadOnly = $true
$candidateOutputHasParent = $true
$guestWorkingParentConfined = $false
$guestBaseImageChainValid = $false
$guestWorkingDiskType = ""
$guestBaseImageBytes = 0L
$guestWorkingReadOnly = $true
$dynamicMemory = $true
$startupMemory = 0L
$maximumMemory = 0L
$processorCount = 0
$maximumCpuPercent = 0
$checkpointCount = -1
$vmConfigurationPath = ""
$vmConfigurationContained = $false
$diskReports = @()
$candidateIsos = @()
$guestWorkingDisks = @()
$candidateOutputs = @()
$hostFreeBytes = 0L
$totalVirtualDiskMaximumBytes = 0L

function Add-Check([string]$Name, [bool]$Passed) {
  $checks.Add([pscustomobject]@{ check = $Name; passed = $Passed })
  if (-not $Passed) { $blockers.Add($Name) }
}

function Test-ContainedPath([string]$Root, [string]$Candidate) {
  if ([string]::IsNullOrWhiteSpace($Root) -or [string]::IsNullOrWhiteSpace($Candidate)) { return $false }
  try {
    $rootWithoutSeparator = [System.IO.Path]::GetFullPath($Root).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $fullRoot = $rootWithoutSeparator + [System.IO.Path]::DirectorySeparatorChar
    $fullCandidate = [System.IO.Path]::GetFullPath($Candidate)
    if (-not $fullCandidate.StartsWith($fullRoot, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    $cursor = $fullCandidate
    while ($cursor) {
      if (Test-Path -LiteralPath $cursor) {
        $item = Get-Item -Force -LiteralPath $cursor
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
      }
      if ([string]::Equals($cursor.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar), $rootWithoutSeparator, [StringComparison]::OrdinalIgnoreCase)) { break }
      if (-not $cursor.StartsWith($fullRoot, [StringComparison]::OrdinalIgnoreCase)) { return $false }
      $cursor = [System.IO.Path]::GetDirectoryName($cursor)
    }
    return $true
  } catch { return $false }
}

try {
  Import-Module Hyper-V -ErrorAction Stop
  $vm = Get-VM -Name $VmName -ErrorAction Stop
  $state = [string]$vm.State
  $generation = [int]$vm.Generation
  $vmConfigurationPath = [string]$vm.ConfigurationLocation
  $vmConfigurationContained = Test-ContainedPath $isolationRoot $vmConfigurationPath
  $adapters = @(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)
  $adapterCount = $adapters.Count
  $dvdDrives = @(Get-VMDvdDrive -VM $vm -ErrorAction Stop)
  $dvdDriveCount = $dvdDrives.Count
  $candidateIsos = @($dvdDrives | Where-Object { [System.IO.Path]::GetFileName([string]$_.Path) -eq "candidate-input.iso" })
  $candidateInputIsoCount = $candidateIsos.Count
  if ($candidateIsos.Count -eq 1 -and (Test-ContainedPath $isolationRoot ([string]$candidateIsos[0].Path)) -and (Test-Path -LiteralPath $candidateIsos[0].Path -PathType Leaf)) {
    $isoItem = Get-Item -Force -LiteralPath $candidateIsos[0].Path
    if (-not ($isoItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and $isoItem.Length -gt 0 -and $isoItem.Length -le 1GB) {
      $candidateInputIsoConfined = $true
      $candidateInputIsoBytes = [int64]$isoItem.Length
      $candidateInputIsoSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $candidateIsos[0].Path -ErrorAction Stop).Hash.ToLowerInvariant()
    }
  }
  $integrationServices = @(Get-VMIntegrationService -VM $vm -ErrorAction Stop)
  $guestServiceInterface = @($integrationServices | Where-Object { $_.Name -eq "Guest Service Interface" })
  $keyValuePairExchange = @($integrationServices | Where-Object { $_.Name -eq "Key-Value Pair Exchange" })
  $guestServiceInterfaceEnabled = ($guestServiceInterface.Count -ne 1 -or [bool]$guestServiceInterface[0].Enabled)
  $keyValuePairExchangeEnabled = ($keyValuePairExchange.Count -ne 1 -or [bool]$keyValuePairExchange[0].Enabled)
  $memory = Get-VMMemory -VM $vm -ErrorAction Stop
  $dynamicMemory = [bool]$memory.DynamicMemoryEnabled
  $startupMemory = [int64]$memory.Startup
  $maximumMemory = if ($dynamicMemory) { [int64]$memory.Maximum } else { $startupMemory }
  $processor = Get-VMProcessor -VM $vm -ErrorAction Stop
  $processorCount = [int]$processor.Count
  $maximumCpuPercent = [int]$processor.Maximum
  $checkpointCount = @(Get-VMSnapshot -VM $vm -ErrorAction Stop).Count
  $disks = @(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop)
  $attachedDiskCount = $disks.Count
  $diskReports = @($disks | ForEach-Object {
    $vhd = Get-VHD -Path $_.Path -ErrorAction Stop
    [pscustomobject]@{
      path = [System.IO.Path]::GetFullPath([string]$_.Path)
      readOnly = if ($_.PSObject.Properties.Name -contains "ReadOnly") { [bool]$_.ReadOnly } else { $null }
      maximumBytes = [int64]$vhd.Size
      contained = Test-ContainedPath $isolationRoot ([string]$_.Path)
      format = [string]$vhd.VhdFormat
      type = [string]$vhd.VhdType
      parentPath = [string]$vhd.ParentPath
    }
  })
  $guestWorkingDisks = @($diskReports | Where-Object { [System.IO.Path]::GetFileName($_.path) -eq "guest-work.vhdx" })
  $candidateOutputs = @($diskReports | Where-Object { [System.IO.Path]::GetFileName($_.path) -eq "candidate-output.vhdx" })
  $guestWorkingDiskCount = $guestWorkingDisks.Count
  $candidateOutputDiskCount = $candidateOutputs.Count
  if ($candidateOutputs.Count -eq 1 -and $candidateOutputs[0].readOnly -is [bool]) { $candidateOutputReadOnly = [bool]$candidateOutputs[0].readOnly }
  if ($guestWorkingDisks.Count -eq 1 -and $guestWorkingDisks[0].readOnly -is [bool]) { $guestWorkingReadOnly = [bool]$guestWorkingDisks[0].readOnly }
  if ($candidateOutputs.Count -eq 1) { $candidateOutputHasParent = -not [string]::IsNullOrWhiteSpace($candidateOutputs[0].parentPath) }
  if ($guestWorkingDisks.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($guestWorkingDisks[0].parentPath)) {
    $basePath = [System.IO.Path]::GetFullPath($guestWorkingDisks[0].parentPath)
    $base = Get-VHD -Path $basePath -ErrorAction Stop
    $guestWorkingDiskType = [string]$guestWorkingDisks[0].type
    $guestBaseImageBytes = [int64]$base.Size
    $guestWorkingParentConfined = (Test-ContainedPath $isolationRoot $basePath) -and $base.VhdFormat -eq "VHDX" -and [string]::IsNullOrWhiteSpace([string]$base.ParentPath) -and ([System.IO.Path]::GetFileName($basePath) -eq "guest-base.vhdx")
    $guestBaseImageChainValid = $guestWorkingParentConfined
  }
  $totalVirtualDiskMaximumBytes = [int64](($diskReports | Measure-Object -Property maximumBytes -Sum).Sum)
  $drive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'" -ErrorAction Stop
  $hostFreeBytes = [int64]$drive.FreeSpace
} catch {
  $blockers.Add("hyperv_observation_failed")
  $errorText = $_.Exception.Message
}

Add-Check "vm_stopped_during_inspection" ($state -eq "Off")
Add-Check "generation_2" ($generation -eq 2)
Add-Check "no_virtual_network_adapters" ($adapterCount -eq 0)
Add-Check "single_confined_candidate_input_iso" ($dvdDriveCount -eq 1 -and $candidateInputIsoCount -eq 1 -and $candidateInputIsoConfined -and $candidateInputIsoBytes -gt 0 -and $candidateInputIsoBytes -le 1GB -and $candidateInputIsoSha256 -match '^[a-f0-9]{64}$')
Add-Check "guest_service_interface_disabled" ($guestServiceInterfaceEnabled -eq $false)
Add-Check "key_value_pair_exchange_disabled" ($keyValuePairExchangeEnabled -eq $false)
Add-Check "exact_guest_work_and_output_disk_set" ($attachedDiskCount -eq 2 -and $guestWorkingDiskCount -eq 1 -and $candidateOutputDiskCount -eq 1)
Add-Check "guest_work_parent_confined_and_output_unparented" ($guestWorkingParentConfined -and $candidateOutputHasParent -eq $false)
Add-Check "candidate_output_disk_writable" ($candidateOutputDiskCount -eq 1 -and $candidateOutputReadOnly -eq $false)
Add-Check "guest_work_disk_writable" ($guestWorkingDiskCount -eq 1 -and $guestWorkingReadOnly -eq $false)
Add-Check "dynamic_memory_disabled" ($dynamicMemory -eq $false)
Add-Check "static_memory_configured" ($startupMemory -ge 1GB -and $startupMemory -le 8GB -and $maximumMemory -eq $startupMemory)
Add-Check "hyperv_cpu_cap_configured" ($processorCount -ge 1 -and $processorCount -le 4 -and $maximumCpuPercent -gt 0 -and $maximumCpuPercent -le 50)
Add-Check "no_saved_checkpoints" ($checkpointCount -eq 0)
Add-Check "host_disk_reserve" ($hostFreeBytes -ge 2GB)
Add-Check "virtual_disk_capacity_fits_host_reserve" ($totalVirtualDiskMaximumBytes -gt 0 -and $totalVirtualDiskMaximumBytes -le 16GB -and ($hostFreeBytes - $totalVirtualDiskMaximumBytes) -ge 2GB)
Add-Check "vm_configuration_confined_to_protected_root" $vmConfigurationContained
Add-Check "virtual_disks_confined_and_bounded_vhdx" ($diskReports.Count -eq 2 -and @($diskReports | Where-Object { -not $_.contained -or $_.maximumBytes -le 0 -or $_.maximumBytes -gt 16GB -or $_.format -ne "VHDX" }).Count -eq 0)
Add-Check "guest_work_disk_uses_confined_base" ($guestWorkingDiskCount -eq 1 -and $guestWorkingDisks[0].format -eq "VHDX" -and $guestWorkingDiskType -eq "Differencing" -and $guestWorkingParentConfined -and $guestBaseImageChainValid -and $guestBaseImageBytes -gt 0 -and $guestBaseImageBytes -le 16GB)
Add-Check "bounded_candidate_output_disk" ($candidateOutputDiskCount -eq 1 -and $candidateOutputs[0].maximumBytes -le 1GB -and $candidateOutputs[0].format -eq "VHDX")

# Guest and watchdog enforcement need a trusted bootstrap and host runner. This
# read-only inspector does not claim those controls merely because the VM shape
# looks correct, and it can never enable candidate code or update activation.
$blockers.Add("trusted_guest_job_object_bootstrap_not_installed")
$blockers.Add("guest_ntfs_quota_not_independently_verified")
$blockers.Add("host_wall_clock_watchdog_not_installed")
$blockers.Add("owner_credentials_and_live_state_separation_not_independently_verified")
$blockers.Add("candidate_hash_and_guest_bootstrap_hash_not_attested")
$blockers.Add("independent_security_validation_missing")

$report = [ordered]@{
  format = 1
  detectedAt = [DateTimeOffset]::UtcNow.ToString("o")
  operatingSystem = [Environment]::OSVersion.VersionString
  edition = "Hyper-V VM inspection"
  build = [Environment]::OSVersion.Version.Build
  status = "blocked"
  hostPrerequisitesDetected = ($vm -ne $null)
  candidateExecutionEnabled = $false
  activationEnabled = $false
  vmName = $VmName
  vmState = $state
  generation = $generation
  networkAdapterCount = $adapterCount
  dvdDriveCount = $dvdDriveCount
  candidateInputIsoCount = $candidateInputIsoCount
  candidateInputIsoConfined = $candidateInputIsoConfined
  candidateInputIsoBytes = $candidateInputIsoBytes
  candidateInputIsoSha256 = $candidateInputIsoSha256
  guestServiceInterfaceEnabled = $guestServiceInterfaceEnabled
  keyValuePairExchangeEnabled = $keyValuePairExchangeEnabled
  attachedDiskCount = $attachedDiskCount
  guestWorkingDiskCount = $guestWorkingDiskCount
  candidateOutputDiskCount = $candidateOutputDiskCount
  candidateOutputReadOnly = $candidateOutputReadOnly
  guestWorkingReadOnly = $guestWorkingReadOnly
  guestWorkingParentConfined = $guestWorkingParentConfined
  guestBaseImageChainValid = $guestBaseImageChainValid
  guestWorkingDiskType = $guestWorkingDiskType
  guestBaseImageBytes = $guestBaseImageBytes
  candidateOutputHasParent = $candidateOutputHasParent
  dynamicMemoryEnabled = $dynamicMemory
  startupMemoryBytes = [string]$startupMemory
  maximumMemoryBytes = [string]$maximumMemory
  processorCount = $processorCount
  maximumCpuPercent = $maximumCpuPercent
  checkpointCount = $checkpointCount
  vmConfigurationPath = $vmConfigurationPath
  hostFreeBytes = [string]$hostFreeBytes
  totalVirtualDiskMaximumBytes = [string]$totalVirtualDiskMaximumBytes
  diskReports = $diskReports
  checks = @($checks)
  blockers = @($blockers | Select-Object -Unique)
  note = "Read-only host inspection. VM configuration checks do not prove guest process, disk quota, deadline or independent security enforcement. Candidate execution and update activation remain disabled."
}
if ($errorText) { $report.observationError = $errorText.Substring(0, [Math]::Min(500, $errorText.Length)) }

foreach ($parentPath in @($dataDir, (Split-Path -Parent $reportPath))) {
  if (Test-Path -LiteralPath $parentPath) {
    $parentItem = Get-Item -Force -LiteralPath $parentPath
    if ($parentItem.PSIsContainer -and ($parentItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
      throw "Unsafe isolation report parent path; no report was written."
    }
  }
}
$null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $reportPath)
if (Test-Path -LiteralPath $reportPath) {
  $existing = Get-Item -Force -LiteralPath $reportPath
  if ($existing.PSIsContainer -or ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
    throw "Unsafe isolation report path; no report was written."
  }
}
$temporary = "$reportPath.tmp-$([guid]::NewGuid().ToString('N'))"
[System.IO.File]::WriteAllText($temporary, ($report | ConvertTo-Json -Depth 8 -Compress), [System.Text.UTF8Encoding]::new($false))
if (Test-Path -LiteralPath $reportPath -PathType Leaf) {
  $previous = "$reportPath.previous-$([guid]::NewGuid().ToString('N'))"
  [System.IO.File]::Replace($temporary, $reportPath, $previous, $true)
  Remove-Item -LiteralPath $previous -Force
} else {
  [System.IO.File]::Move($temporary, $reportPath)
}
Write-Host "Isolation inspection written to $reportPath. Candidate execution remains disabled."
if ($blockers.Count -gt 0) { Write-Host ("Blockers: " + (@($blockers | Select-Object -Unique) -join ", ")) }
