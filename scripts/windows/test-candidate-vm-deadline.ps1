[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$scriptPath = Join-Path $PSScriptRoot "watch-candidate-vm-deadline.ps1"
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("sod-vm-watchdog-" + [guid]::NewGuid().ToString("N"))
$oldProfile = $env:USERPROFILE
$env:USERPROFILE = $root
$global:SOD_WATCH_STATE = "Running"
$global:SOD_WATCH_STOP_CALLS = 0
$global:SOD_WATCH_START_CALLS = 0
$global:SOD_WATCH_FAIL_STOP = $false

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
  [pscustomobject]@{ Name = $Name; State = $global:SOD_WATCH_STATE }
}
function Stop-VM {
  [CmdletBinding()]
  param([object]$VM, [switch]$TurnOff, [switch]$Confirm)
  if ($global:SOD_WATCH_FAIL_STOP) { throw "Simulated Hyper-V stop failure." }
  if (-not $TurnOff) { throw "Watchdog must request a forced VM power off." }
  $global:SOD_WATCH_STOP_CALLS++
  $global:SOD_WATCH_STATE = "Off"
}
function Start-VM {
  $global:SOD_WATCH_START_CALLS++
  throw "The watchdog must never start a VM."
}

try {
  $null = New-Item -ItemType Directory -Force -Path $root
  $isolationRoot = Join-Path $root ".automaton\\isolation"
  $null = New-Item -ItemType Directory -Force -Path $isolationRoot
  $failedWhileOff = $false
  $global:SOD_WATCH_STATE = "Off"
  try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
  catch { $failedWhileOff = $_.Exception.Message -like "*already-running VM*" }
  Assert $failedWhileOff "The watchdog accepted a VM that was not already running."
  Assert ($global:SOD_WATCH_STOP_CALLS -eq 0) "The watchdog changed a nonrunning VM."

  $global:SOD_WATCH_STATE = "Running"
  & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null
  Assert ($global:SOD_WATCH_STOP_CALLS -eq 1) "The deadline did not request exactly one forced stop."
  Assert ($global:SOD_WATCH_STATE -eq "Off") "The watchdog did not verify the VM reached Off."
  Assert ($global:SOD_WATCH_START_CALLS -eq 0) "The watchdog attempted to start a VM."
  $reports = @(Get-ChildItem -LiteralPath (Join-Path $root ".automaton\logs") -Filter "candidate-vm-watchdog-*.json" -File)
  Assert ($reports.Count -eq 2) "Expected failure and completion watchdog reports."
  $success = Get-Content -Raw -LiteralPath $reports[1].FullName | ConvertFrom-Json
  if ($success.result -ne "completed") { $success = Get-Content -Raw -LiteralPath $reports[0].FullName | ConvertFrom-Json }
  Assert ($success.hostDeadlineTriggered -eq $true) "The report did not record the host deadline action."
  Assert ($success.stopAction -eq "forced_power_off_at_deadline") "The report did not identify the forced stop."
  Assert ($success.candidateExecutionEnabled -eq $false -and $success.updateActivationEnabled -eq $false) "The report enabled candidate execution or activation."

  $global:SOD_WATCH_STATE = "Running"
  $global:SOD_WATCH_FAIL_STOP = $true
  $failedStop = $false
  try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
  catch { $failedStop = $_.Exception.Message -like "*Simulated Hyper-V stop failure*" }
  Assert $failedStop "The watchdog hid a failed VM stop."
  $statePath = Join-Path $isolationRoot "vm-watchdog-SOD-Fixture.json"
  Assert (Test-Path -LiteralPath $statePath) "The watchdog lost its persistent deadline state after a failed stop."
  $savedState = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
  Assert ($savedState.vmName -eq "SOD-Fixture" -and $savedState.timeoutSeconds -eq 1) "Persistent state was not bound to the VM and timeout."
  Assert ($savedState.format -eq 4 -and [string]$savedState.authTag -match '^[a-f0-9]{64}$') "Watchdog state was not authenticated with an HMAC."
  $keyPath = Join-Path $isolationRoot "vm-watchdog-hmac-key.dpapi"
  Assert (Test-Path -LiteralPath $keyPath -PathType Leaf) "The owner DPAPI key was not persisted."
  $keyAcl = Get-Acl -LiteralPath $keyPath
  Assert $keyAcl.AreAccessRulesProtected "The DPAPI key inherited a broader filesystem ACL."
  $global:SOD_WATCH_FAIL_STOP = $false
  & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null
  Assert ($global:SOD_WATCH_STOP_CALLS -eq 2) "A restarted watchdog did not resume and enforce the persisted deadline."
  Assert (-not (Test-Path -LiteralPath $statePath)) "The watchdog did not clear its state after confirming the VM was off."
  Assert ($global:SOD_WATCH_START_CALLS -eq 0) "The watchdog attempted to start a VM."

  $global:SOD_WATCH_STATE = "Running"
  [System.IO.File]::WriteAllText($statePath, "{invalid-json")
  $invalidStateRejected = $false
  try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
  catch { $invalidStateRejected = $_.Exception.Message -like "*invalid, stale, or bound*" }
  Assert $invalidStateRejected "Malformed persisted state was not reported."
  Assert ($global:SOD_WATCH_STATE -eq "Off" -and $global:SOD_WATCH_STOP_CALLS -eq 3) "Malformed persisted state did not force a fail-closed VM stop."
  Assert (-not (Test-Path -LiteralPath $statePath)) "Malformed watchdog state was not removed after the VM stopped."
  Assert ($global:SOD_WATCH_START_CALLS -eq 0) "The watchdog attempted to start a VM."

  $global:SOD_WATCH_STATE = "Running"
  $crossBootState = [ordered]@{
    format = 1
    vmName = "SOD-Fixture"
    bootIdentity = "different-windows-boot"
    startedTick64 = [int64][Environment]::TickCount64
    startedAtUtc = [DateTimeOffset]::UtcNow.ToString("o")
    timeoutSeconds = 1
  }
  [System.IO.File]::WriteAllText($statePath, ($crossBootState | ConvertTo-Json -Depth 3))
  $crossBootRejected = $false
  try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
  catch { $crossBootRejected = $_.Exception.Message -like "*invalid, stale, or bound*" }
  Assert $crossBootRejected "The watchdog accepted a deadline from another Windows boot."
  Assert ($global:SOD_WATCH_STATE -eq "Off" -and $global:SOD_WATCH_STOP_CALLS -eq 4) "Cross-boot recovery did not force the ambiguous VM Off."
  Assert (-not (Test-Path -LiteralPath $statePath)) "Cross-boot recovery retained invalid watchdog state."
  Assert ($global:SOD_WATCH_START_CALLS -eq 0) "The watchdog attempted to start a VM."

  $global:SOD_WATCH_STATE = "Running"
  $global:SOD_WATCH_FAIL_STOP = $true
  $authStateSaved = $false
  try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
  catch { $authStateSaved = $_.Exception.Message -like "*Simulated Hyper-V stop failure*" }
  Assert $authStateSaved "Could not create an authenticated watchdog state for the tamper test."
  $tamperedState = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
  $tamperedState.timeoutSeconds = 2
  [System.IO.File]::WriteAllText($statePath, ($tamperedState | ConvertTo-Json -Depth 3), [System.Text.UTF8Encoding]::new($false))
  $global:SOD_WATCH_FAIL_STOP = $false
  $tamperRejected = $false
  try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
  catch { $tamperRejected = $_.Exception.Message -like "*invalid, stale, or bound*" }
  Assert $tamperRejected "Modified authenticated watchdog state was accepted."
  Assert ($global:SOD_WATCH_STATE -eq "Off" -and $global:SOD_WATCH_STOP_CALLS -eq 5) "Modified authenticated state did not force the ambiguous VM Off."
  Assert (-not (Test-Path -LiteralPath $statePath)) "Modified authenticated state was retained after fail-closed shutdown."
  Assert ($global:SOD_WATCH_START_CALLS -eq 0) "The watchdog attempted to start a VM."

  # A changed timestamp must invalidate the authenticated record, even when
  # the monotonic deadline and timeout are unchanged.
  foreach ($mutation in @("timestamp", "missing_key")) {
    $global:SOD_WATCH_STATE = "Running"
    $global:SOD_WATCH_FAIL_STOP = $true
    $savedForMutation = $false
    try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
    catch { $savedForMutation = $_.Exception.Message -like "*Simulated Hyper-V stop failure*" }
    Assert $savedForMutation "Could not establish state for $mutation."
    if ($mutation -eq "timestamp") {
      $modified = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
      $modified.startedAtUtc = [DateTimeOffset]::UtcNow.AddDays(-1).ToString("o")
      [System.IO.File]::WriteAllText($statePath, ($modified | ConvertTo-Json -Depth 3))
    } else {
      Remove-Item -LiteralPath $keyPath -Force
    }
    $global:SOD_WATCH_FAIL_STOP = $false
    $rejected = $false
    $before = $global:SOD_WATCH_STOP_CALLS
    try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
    catch { $rejected = $_.Exception.Message -like "*invalid, stale, or bound*" }
    Assert $rejected "Watchdog accepted $mutation."
    Assert ($global:SOD_WATCH_STATE -eq "Off" -and $global:SOD_WATCH_STOP_CALLS -eq ($before + 1)) "Watchdog failed to stop after $mutation."
    if ($mutation -eq "missing_key") {
      Assert (-not (Test-Path -LiteralPath $keyPath)) "Verification silently recreated the missing key."
    }
  }

  # Recovery must never grant a fresh deadline when the record is missing.
  $global:SOD_WATCH_STATE = "Running"
  $before = $global:SOD_WATCH_STOP_CALLS
  $missingRejected = $false
  try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 -RequireExistingDeadline | Out-Null }
  catch { $missingRejected = $_.Exception.Message -like "*Required persistent watchdog state is missing*" }
  Assert $missingRejected "Strict recovery accepted a missing deadline."
  Assert ($global:SOD_WATCH_STATE -eq "Off" -and $global:SOD_WATCH_STOP_CALLS -eq ($before + 1)) "Strict recovery did not force the VM off."
  Assert (-not (Test-Path -LiteralPath $statePath)) "Strict recovery created a replacement deadline."

  # Storage failure must not leave an already-running VM unsupervised.
  foreach ($scenario in @("missing_root", "directory_state", "paused_vm")) {
    $global:SOD_WATCH_STATE = "Running"
    $before = $global:SOD_WATCH_STOP_CALLS
    if ($scenario -eq "missing_root") {
      Move-Item -LiteralPath $isolationRoot -Destination "$isolationRoot.saved"
    } elseif ($scenario -eq "directory_state") {
      $null = New-Item -ItemType Directory -Path $statePath
    } else {
      $global:SOD_WATCH_STATE = "Paused"
    }
    try {
      $rejected = $false
      try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
      catch { $rejected = $true }
      Assert $rejected "Watchdog accepted unsafe scenario $scenario."
      Assert ($global:SOD_WATCH_STATE -eq "Off" -and $global:SOD_WATCH_STOP_CALLS -eq ($before + 1)) "Watchdog did not stop VM for $scenario."
    } finally {
      if ($scenario -eq "missing_root") {
        Move-Item -LiteralPath "$isolationRoot.saved" -Destination $isolationRoot
      } elseif ($scenario -eq "directory_state") {
        Remove-Item -LiteralPath $statePath -Force
      }
    }
  }

  # A genuine authenticated record must be rejected when the reported boot changes.
  $global:SOD_WATCH_STATE = "Running"
  $global:SOD_WATCH_FAIL_STOP = $true
  try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null } catch {}
  $global:SOD_WATCH_FAIL_STOP = $false
  function Get-CimInstance {
    [CmdletBinding()] param([string]$ClassName)
    [pscustomobject]@{ LastBootUpTime = [DateTime]::UtcNow.AddYears(-10) }
  }
  try {
    $bootRejected = $false
    try { & $scriptPath -VmName "SOD-Fixture" -TimeoutSeconds 1 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
    catch { $bootRejected = $_.Exception.Message -like "*boot*" }
    Assert ($bootRejected -and $global:SOD_WATCH_STATE -eq "Off") "Authenticated prior-boot record was not rejected."
  } finally { Remove-Item Function:Get-CimInstance -ErrorAction SilentlyContinue }

  # Hold one watchdog in a separate process and prove a second monitor for the
  # same VM fails closed without issuing any Hyper-V stop command.
  $global:SOD_WATCH_STATE = "Running"
  $global:SOD_WATCH_FAIL_STOP = $false
  $monitorJob = Start-Job -ArgumentList $scriptPath, $root -ScriptBlock {
    param($watchPath, $ownerProfile)
    $env:USERPROFILE = $ownerProfile
    $global:SOD_WATCH_STATE = "Running"
    function Import-Module { [CmdletBinding()] param([string]$Name) }
    function Get-VM { [CmdletBinding()] param([string]$Name) [pscustomobject]@{ Name = $Name; State = $global:SOD_WATCH_STATE } }
    function Stop-VM { [CmdletBinding()] param([object]$VM, [switch]$TurnOff, [switch]$Confirm) $global:SOD_WATCH_STATE = "Off" }
    & $watchPath -VmName "SOD-Fixture" -TimeoutSeconds 6 -PollSeconds 1 -StopGraceSeconds 1
  }
  $monitorWait = [System.Diagnostics.Stopwatch]::StartNew()
  while (-not (Test-Path -LiteralPath $statePath) -and $monitorWait.Elapsed.TotalSeconds -lt 10) {
    if ($monitorJob.State -in @("Failed", "Stopped", "Completed")) { break }
    Start-Sleep -Milliseconds 100
  }
  Assert (Test-Path -LiteralPath $statePath) "The first watchdog did not establish its persisted deadline."
  $stopsBeforeDuplicate = $global:SOD_WATCH_STOP_CALLS
  $duplicateRejected = $false
  try { & $scriptPath -VmName "sod-fixture" -TimeoutSeconds 6 -PollSeconds 1 -StopGraceSeconds 1 | Out-Null }
  catch { $duplicateRejected = $_.Exception.Message -like "*already active for VM*" }
  Assert $duplicateRejected "A second watchdog for the same VM was not rejected."
  Assert ($global:SOD_WATCH_STOP_CALLS -eq $stopsBeforeDuplicate) "The duplicate watchdog changed VM state."
  $null = Wait-Job -Job $monitorJob -Timeout 30
  if ($monitorJob.State -ne "Completed") {
    $jobFailure = Receive-Job -Job $monitorJob -Keep 2>&1 | Out-String
    throw "The original watchdog did not finish its bounded deadline (job state: $($monitorJob.State)); job output: $jobFailure"
  }
  Receive-Job -Job $monitorJob -ErrorAction Stop | Out-Null
  Remove-Job -Job $monitorJob -Force
  Assert ($global:SOD_WATCH_START_CALLS -eq 0) "The watchdog attempted to start a VM."
  Write-Host "Single-instance watchdog acceptance passed: a second process for the same VM is rejected without changing VM state."

  Write-Host "Host deadline monitor acceptance passed: refuses nonrunning VMs, resumes persisted deadlines, forces bounded stops on timeout, malformed state, or cross-boot state, records fail-closed reports and never starts a VM."
} finally {
  if ($monitorJob) {
    if ($monitorJob.State -eq "Running") { Stop-Job -Job $monitorJob -ErrorAction SilentlyContinue }
    Remove-Job -Job $monitorJob -Force -ErrorAction SilentlyContinue
  }
  $env:USERPROFILE = $oldProfile
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

# Run the recovery supervisor fixture as part of the existing hosted harness.
& (Join-Path $PSScriptRoot "test-candidate-vm-recovery.ps1")
