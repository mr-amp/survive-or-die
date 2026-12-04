[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$DataDir = Join-Path $env:USERPROFILE ".automaton"
$LogDir = Join-Path $DataDir "logs"
$ReportPath = Join-Path $LogDir "self-mod-isolation-readiness.json"

$registry = Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
$os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
$computer = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
$processors = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)
$edition = [string]$registry.EditionID
$product = [string]$registry.ProductName
$architecture = [string]$os.OSArchitecture
$memoryBytes = [int64]$computer.TotalPhysicalMemory
$processorCount = ($processors | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
$virtualizationEnabled = $processors.Count -gt 0 -and @($processors | Where-Object { $_.VirtualizationFirmwareEnabled -ne $true }).Count -eq 0
$hyperVFeatureState = "unknown"
$hyperVModuleAvailable = $false
$isElevated = $false
$availableDiskBytes = 0

try {
  $feature = Get-WindowsOptionalFeature -Online -FeatureName "Microsoft-Hyper-V-All" -ErrorAction Stop
  $hyperVFeatureState = [string]$feature.State
} catch {
  $hyperVFeatureState = "unknown"
}

try { $hyperVModuleAvailable = @(Get-Module -ListAvailable -Name Hyper-V).Count -gt 0 } catch { $hyperVModuleAvailable = $false }
try {
  $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
  $isElevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { $isElevated = $false }

try {
  $systemDrive = [System.IO.Path]::GetPathRoot($env:SystemRoot)
  $systemDriveId = $systemDrive.Substring(0, 2)
  $drive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$systemDriveId'" -ErrorAction Stop
  if ($drive) { $availableDiskBytes = [int64]$drive.FreeSpace }
} catch {
  $availableDiskBytes = 0
}

$supportedEditions = @("Professional", "ProfessionalEducation", "ProfessionalWorkstation", "Education", "Enterprise")
$requirements = @(
  @{ name = "supported_edition"; passed = ($supportedEditions -contains $edition); observed = $edition },
  @{ name = "supported_architecture"; passed = ($architecture -match "64-bit|ARM64|x64|AMD64"); observed = $architecture },
  @{ name = "firmware_virtualization"; passed = $virtualizationEnabled; observed = [bool]$virtualizationEnabled },
  @{ name = "hyperv_optional_feature"; passed = ($hyperVFeatureState -eq "Enabled"); observed = $hyperVFeatureState },
  @{ name = "hyperv_powershell_module"; passed = $hyperVModuleAvailable; observed = [bool]$hyperVModuleAvailable },
  @{ name = "administrator_for_hyperv_provisioning"; passed = $isElevated; observed = [bool]$isElevated },
  @{ name = "host_memory_minimum_4gb"; passed = ($memoryBytes -ge 4GB); observed = [math]::Round($memoryBytes / 1GB, 1) },
  @{ name = "host_memory_recommended_8gb"; passed = ($memoryBytes -ge 8GB); observed = [math]::Round($memoryBytes / 1GB, 1) },
  @{ name = "processor_minimum_2"; passed = ([int]$processorCount -ge 2); observed = [int]$processorCount },
  @{ name = "free_disk_minimum_1gb"; passed = ($availableDiskBytes -ge 1GB); observed = [math]::Round($availableDiskBytes / 1GB, 1) }
)
$hostBlockers = @($requirements | Where-Object { -not $_.passed } | ForEach-Object { $_.name })
$blockers = @($hostBlockers + @("trusted_guest_template_not_prepared", "guest_os_licensing_not_verified", "hyperv_job_object_bootstrap_not_installed", "isolation_not_independently_validated"))
$report = [ordered]@{
  format = 1
  detectedAt = (Get-Date).ToUniversalTime().ToString("o")
  operatingSystem = $product
  edition = $edition
  build = [string]$registry.CurrentBuild
  architecture = $architecture
  hostMemoryBytes = $memoryBytes
  logicalProcessorCount = [int]$processorCount
  firmwareVirtualizationEnabled = [bool]$virtualizationEnabled
  hypervisorPresent = [bool]$computer.HypervisorPresent
  hyperVFeatureState = $hyperVFeatureState
  hyperVModuleAvailable = [bool]$hyperVModuleAvailable
  currentSessionElevated = [bool]$isElevated
  freeSystemDriveBytes = $availableDiskBytes
  requirements = $requirements
  hostBlockers = $hostBlockers
  blockers = $blockers
  hostPrerequisitesDetected = ($hostBlockers.Count -eq 0)
  readyForOwnerReview = $false
  candidateExecutionEnabled = $false
  limits = [ordered]@{
    boundary = "dedicated Hyper-V virtual machine; guest OS image and Hyper-V edition support must be owner-verified"
    filesystem = "candidate input as read-only virtual media; result disk has a fixed maximum size; no mapped host profile"
    network = "no virtual network adapter attached"
    process = "trusted guest bootstrap assigns candidate process tree to a Windows Job Object with active-process limit and kill-on-close"
    cpu = "Hyper-V virtual processor count and maximum percentage"
    memory = "static guest startup RAM; no dynamic increase"
    disk = "fixed-capacity disposable result VHDX and resettable differencing disk"
    executionTimeout = "host watchdog forcibly turns off the disposable VM at deadline"
    credentials = "no owner token, dashboard token, DPAPI secret, host credentials or host profile mounted in guest"
    liveState = "candidate receives no writable live checkout/state; immutable baseline plus disposable per-run disk"
    securityControls = "trusted guest bootstrap and policy kept outside candidate-writable media"
    independentValidation = "not performed; every boundary must be demonstrated on the target laptop before execution is enabled"
  }
  note = "Readiness detection only. This script did not enable Windows features, create a VM, attach media or execute candidate code. Unlike Windows Sandbox, the proposed Hyper-V design has explicit CPU, memory, bounded virtual-disk and host timeout controls; the guest bootstrap and all limits still require implementation and physical adversarial acceptance. Candidate execution and activation remain disabled."
}

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
[System.IO.File]::WriteAllText($ReportPath, ($report | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
Write-Host "Readiness report saved under .automaton\logs\self-mod-isolation-readiness.json"
Write-Host "Hyper-V host prerequisites detected: $($report.hostPrerequisitesDetected); candidate execution remains disabled."
