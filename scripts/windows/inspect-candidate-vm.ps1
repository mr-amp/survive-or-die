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
$dynamicMemory = $true
$startupMemory = 0L
$maximumMemory = 0L
$processorCount = 0
$maximumCpuPercent = 0
$checkpointCount = -1
$vmConfigurationPath = ""
$vmConfigurationContained = $false
$diskReports = @()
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
  $memory = Get-VMMemory -VM $vm -ErrorAction Stop
  $dynamicMemory = [bool]$memory.DynamicMemoryEnabled
  $startupMemory = [int64]$memory.Startup
  $maximumMemory = if ($dynamicMemory) { [int64]$memory.Maximum } else { $startupMemory }
  $processor = Get-VMProcessor -VM $vm -ErrorAction Stop
  $processorCount = [int]$processor.Count
  $maximumCpuPercent = [int]$processor.Maximum
  $checkpointCount = @(Get-VMSnapshot -VM $vm -ErrorAction Stop).Count
  $disks = @(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop)
  $diskReports = @($disks | ForEach-Object {
    $vhd = Get-VHD -Path $_.Path -ErrorAction Stop
    [pscustomobject]@{
      path = [System.IO.Path]::GetFullPath([string]$_.Path)
      readOnly = [bool]$_.ReadOnly
      maximumBytes = [int64]$vhd.Size
      contained = Test-ContainedPath $isolationRoot ([string]$_.Path)
    }
  })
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
Add-Check "dynamic_memory_disabled" ($dynamicMemory -eq $false)
Add-Check "static_memory_configured" ($startupMemory -ge 1GB -and $startupMemory -le 8GB -and $maximumMemory -eq $startupMemory)
Add-Check "hyperv_cpu_cap_configured" ($processorCount -ge 1 -and $processorCount -le 4 -and $maximumCpuPercent -gt 0 -and $maximumCpuPercent -le 50)
Add-Check "no_saved_checkpoints" ($checkpointCount -eq 0)
Add-Check "host_disk_reserve" ($hostFreeBytes -ge 2GB)
Add-Check "virtual_disk_capacity_fits_host_reserve" ($totalVirtualDiskMaximumBytes -gt 0 -and $totalVirtualDiskMaximumBytes -le 16GB -and ($hostFreeBytes - $totalVirtualDiskMaximumBytes) -ge 2GB)
Add-Check "vm_configuration_confined_to_protected_root" $vmConfigurationContained
Add-Check "virtual_disks_confined_and_bounded" ($diskReports.Count -ge 2 -and @($diskReports | Where-Object { -not $_.contained -or $_.maximumBytes -le 0 -or $_.maximumBytes -gt 16GB }).Count -eq 0)
Add-Check "candidate_input_attached_read_only" (@($diskReports | Where-Object { [System.IO.Path]::GetFileName($_.path) -eq "candidate-input.vhdx" -and $_.readOnly }).Count -eq 1)
Add-Check "bounded_candidate_output_disk" (@($diskReports | Where-Object { [System.IO.Path]::GetFileName($_.path) -eq "candidate-output.vhdx" -and $_.maximumBytes -le 1GB }).Count -eq 1)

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
