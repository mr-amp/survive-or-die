[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
  [string]$VmName,

  [ValidateRange(1, 1800)]
  [int]$TimeoutSeconds = 60,

  [ValidateRange(1, 30)]
  [int]$PollSeconds = 1,

  [ValidateRange(1, 60)]
  [int]$StopGraceSeconds = 10,

  [switch]$RequireExistingDeadline
)

$ErrorActionPreference = "Stop"
$dataRoot = Join-Path $env:USERPROFILE ".automaton"
$isolationRoot = Join-Path $dataRoot "isolation"
$logRoot = Join-Path $dataRoot "logs"
$statePath = Join-Path $isolationRoot "vm-watchdog-$VmName.json"
$keyPath = Join-Path $isolationRoot "vm-watchdog-hmac-key.dpapi"
$monitorStartedAtUtc = [DateTimeOffset]::UtcNow
$timer = [System.Diagnostics.Stopwatch]::StartNew()
$deadlineTriggered = $false
$action = "vm_stopped_before_deadline"
$startedTick64 = [int64]0
$elapsedOffsetSeconds = 0.0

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

function Get-BootIdentity {
  # UtcNow and TickCount64 are sampled separately; rounding to a broad fixed
  # bucket avoids a false boot change at a minute boundary. A reboot still
  # resets TickCount64, which independently invalidates any prior deadline.
  $bootTicks = [DateTime]::UtcNow.Ticks - ([int64][Environment]::TickCount64 * [TimeSpan]::TicksPerMillisecond)
  $identityBucketTicks = [TimeSpan]::FromMinutes(15).Ticks
  return [string][Math]::Floor($bootTicks / $identityBucketTicks)
}

function Set-OwnerOnlyFileAcl([string]$Path) {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $ownerSid = $identity.User
  if ($null -eq $ownerSid) { throw "Cannot identify the watchdog owner for protected state." }
  $systemSid = [Security.Principal.SecurityIdentifier]::new("S-1-5-18")
  $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
  $acl.SetAccessRuleProtection($true, $false)
  foreach ($rule in @($acl.Access)) { $null = $acl.RemoveAccessRuleSpecific($rule) }
  $acl.SetOwner($ownerSid)
  $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
      $ownerSid, [System.Security.AccessControl.FileSystemRights]::FullControl,
      [System.Security.AccessControl.AccessControlType]::Allow))
  $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
      $systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl,
      [System.Security.AccessControl.AccessControlType]::Allow))
  Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
}

function Get-WatchdogHmacKey([switch]$AllowCreate) {
  Assert-NoReparsePath $keyPath
  if (-not (Test-Path -LiteralPath $keyPath -PathType Leaf)) {
    if (-not $AllowCreate) { throw "Existing watchdog key is missing." }
    $random = [byte[]]::new(32)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($random) } finally { $rng.Dispose() }
    $keyText = [Convert]::ToBase64String($random)
    $secure = ConvertTo-SecureString -String $keyText -AsPlainText -Force
    $encrypted = ConvertFrom-SecureString -SecureString $secure
    $temporaryPath = "$keyPath.tmp-$([guid]::NewGuid().ToString('N'))"
    try {
      [System.IO.File]::WriteAllText($temporaryPath, $encrypted, [System.Text.UTF8Encoding]::new($false))
      Set-OwnerOnlyFileAcl $temporaryPath
      [System.IO.File]::Move($temporaryPath, $keyPath)
    } catch {
      Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
      throw "Could not securely create the DPAPI-protected watchdog key: $($_.Exception.Message)"
    } finally {
      $secure.Dispose()
      [Array]::Clear($random, 0, $random.Length)
      $keyText = $null
      $encrypted = $null
    }
  }

  $protectedText = [System.IO.File]::ReadAllText($keyPath)
  $secureKey = ConvertTo-SecureString -String $protectedText -ErrorAction Stop
  $pointer = [IntPtr]::Zero
  try {
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureKey)
    $plainText = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
    return [Convert]::FromBase64String($plainText)
  } catch {
    throw "The DPAPI watchdog key cannot be decrypted for this owner account."
  } finally {
    if ($pointer -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
    $secureKey.Dispose()
    $protectedText = $null
    $plainText = $null
  }
}

function Get-WatchdogStatePayload($State) {
  $startedAtUtc = [DateTimeOffset]::MinValue
  if ($State.startedAtUtc -is [DateTime] -or $State.startedAtUtc -is [DateTimeOffset]) {
    $startedAtUtc = [DateTimeOffset]$State.startedAtUtc
  } elseif (-not [DateTimeOffset]::TryParse([string]$State.startedAtUtc, [ref]$startedAtUtc)) {
    throw "Watchdog state timestamp cannot be normalized."
  }
  return [ordered]@{
    format = [int]$State.format
    vmName = [string]$State.vmName
    bootIdentity = [string]$State.bootIdentity
    startedTick64 = [int64]$State.startedTick64
    startedAtUtc = $startedAtUtc.ToUniversalTime().ToString("o")
    timeoutSeconds = [int]$State.timeoutSeconds
  }
}

function Get-WatchdogStateCanonicalPayload($State) {
  $payload = Get-WatchdogStatePayload $State
  $invariant = [Globalization.CultureInfo]::InvariantCulture
  $fields = [string[]]@(
    ([int]$payload.format).ToString($invariant),
    [string]$payload.vmName,
    [string]$payload.bootIdentity,
    ([int64]$payload.startedTick64).ToString($invariant),
    [string]$payload.startedAtUtc,
    ([int]$payload.timeoutSeconds).ToString($invariant)
  )
  return [string]::Join("`n", $fields)
}

function Get-WatchdogStateMac([string]$CanonicalPayload, [byte[]]$Key) {
  $hmac = [System.Security.Cryptography.HMACSHA256]::new($Key)
  try {
    $digest = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($CanonicalPayload))
    return [BitConverter]::ToString($digest).Replace("-", "").ToLowerInvariant()
  } finally {
    $hmac.Dispose()
  }
}
function Test-WatchdogStateAuthentication($State) {
  $script:watchdogAuthenticationDiagnostic = ""
  try {
    if ($null -eq $State -or [string]$State.authTag -notmatch '^[a-f0-9]{64}$') {
      $script:watchdogAuthenticationDiagnostic = "missing_or_malformed_tag"
      return $false
    }
    $key = Get-WatchdogHmacKey
    try {
      $reconstructedPayload = Get-WatchdogStateCanonicalPayload $State
      if ([string]$State.authPayload -cne $reconstructedPayload) {
        $storedFields = [string]$State.authPayload -split "`n"
        $currentFields = [string]$reconstructedPayload -split "`n"
        $fieldNames = @("format", "vmName", "bootIdentity", "startedTick64", "startedAtUtc", "timeoutSeconds")
        $differences = [System.Collections.Generic.List[string]]::new()
        for ($fieldIndex = 0; $fieldIndex -lt $fieldNames.Length; $fieldIndex++) {
          if ($fieldIndex -ge $storedFields.Length -or $fieldIndex -ge $currentFields.Length -or
              -not [string]::Equals($storedFields[$fieldIndex], $currentFields[$fieldIndex], [StringComparison]::Ordinal)) {
            $differences.Add($fieldNames[$fieldIndex])
          }
        }
        $script:watchdogAuthenticationDiagnostic = "canonical_payload_mismatch:$([string]::Join(',', $differences.ToArray()))"
        return $false
      }
      $expectedTag = Get-WatchdogStateMac ([string]$State.authPayload) $key
      $expected = [System.Text.Encoding]::ASCII.GetBytes($expectedTag)
      $provided = [System.Text.Encoding]::ASCII.GetBytes([string]$State.authTag)
      if ($expected.Length -ne $provided.Length) {
        $script:watchdogAuthenticationDiagnostic = "tag_length_mismatch"
        return $false
      }
      $difference = 0
      for ($i = 0; $i -lt $expected.Length; $i++) {
        $difference = $difference -bor ($expected[$i] -bxor $provided[$i])
      }
      if ($difference -ne 0) {
        $script:watchdogAuthenticationDiagnostic = "tag_mismatch"
        return $false
      }
      return $true
    } finally {
      [Array]::Clear($key, 0, $key.Length)
    }
  } catch {
    $script:watchdogAuthenticationDiagnostic = $_.Exception.Message
    return $false
  }
}
function Write-InitialWatchdogState {
  $state = [ordered]@{
    format = 3
    vmName = $VmName
    bootIdentity = (Get-BootIdentity)
    startedTick64 = [int64][Environment]::TickCount64
    startedAtUtc = $monitorStartedAtUtc.ToString("o")
    timeoutSeconds = $TimeoutSeconds
  }
  $key = Get-WatchdogHmacKey -AllowCreate
  try {
    $state.authPayload = Get-WatchdogStateCanonicalPayload $state
    $state.authTag = Get-WatchdogStateMac ([string]$state.authPayload) $key
  }
  finally { [Array]::Clear($key, 0, $key.Length) }

  $temporaryPath = "$statePath.tmp-$([guid]::NewGuid().ToString('N'))"
  [System.IO.File]::WriteAllText($temporaryPath, ($state | ConvertTo-Json -Depth 3), [System.Text.UTF8Encoding]::new($false))
  try {
    Set-OwnerOnlyFileAcl $temporaryPath
    [System.IO.File]::Move($temporaryPath, $statePath)
  } catch {
    Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
    throw "Could not atomically create protected authenticated watchdog state: $($_.Exception.Message)"
  }
  return $state
}

function Save-WatchdogReport([string]$Result, [string]$FinalState, [string]$ErrorText = "") {
  New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
  Assert-NoReparsePath $logRoot
  $reportName = "candidate-vm-watchdog-$VmName-$([guid]::NewGuid().ToString('N')).json"
  $reportPath = Join-Path $logRoot $reportName
  $report = [ordered]@{
    format = 1
    vmName = $VmName
    monitorStartedAtUtc = $monitorStartedAtUtc.ToString("o")
    startedTick64 = $startedTick64
    resumedElapsedSeconds = [Math]::Round($elapsedOffsetSeconds, 3)
    monitoredSeconds = if ($startedTick64 -gt 0) { [Math]::Round([Math]::Max(0, ([int64][Environment]::TickCount64 - $startedTick64) / 1000.0), 3) } else { [Math]::Round($timer.Elapsed.TotalSeconds, 3) }
    timeoutSeconds = $TimeoutSeconds
    result = $Result
    hostDeadlineTriggered = $deadlineTriggered
    stopAction = $action
    finalVmState = $FinalState
    candidateExecutionEnabled = $false
    updateActivationEnabled = $false
    error = $ErrorText
    note = "Host-side stop-only monitor for an already-running VM. Deadline state is persisted under the protected isolation root and resumes across monitor-process restarts in the same Windows boot. It does not start a VM or verify guest isolation; the DPAPI-protected HMAC authenticates local deadline state under the owner account but does not provide a trusted launch transaction or reboot-proof host supervision."
  }
  $temporaryPath = "$reportPath.tmp-$([guid]::NewGuid().ToString('N'))"
  $json = $report | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText($temporaryPath, $json, [System.Text.UTF8Encoding]::new($false))
  [System.IO.File]::Move($temporaryPath, $reportPath)
  return $reportPath
}

function Force-StopAndWait([string]$Reason) {
  $script:action = $Reason
  $script:deadlineTriggered = $true
  Stop-VM -VM $script:vm -TurnOff -Confirm:$false -ErrorAction Stop
  $stopTimer = [System.Diagnostics.Stopwatch]::StartNew()
  do {
    $script:vm = Get-VM -Name $VmName -ErrorAction Stop
    $state = [string]$script:vm.State
    if ($state -eq "Off") { return $script:vm }
    Start-Sleep -Milliseconds 250
  } while ($stopTimer.Elapsed.TotalSeconds -lt $StopGraceSeconds)
  throw "VM did not reach Off state within the bounded stop grace period after '$Reason'."
}

$watchdogMutex = $null
$watchdogMutexAcquired = $false

try {
  # A machine-wide, per-VM mutex prevents duplicate monitor processes,
  # including those running in different logon sessions.
  $mutexName = "Global\SOD.CandidateVmDeadline.$($VmName.ToUpperInvariant())"
  $watchdogMutex = [System.Threading.Mutex]::new($false, $mutexName)
  try {
    $watchdogMutexAcquired = $watchdogMutex.WaitOne(0)
  } catch [System.Threading.AbandonedMutexException] {
    # The prior owner died. We own the abandoned mutex and must resume from
    # the persisted deadline rather than starting a new interval.
    $watchdogMutexAcquired = $true
  }
  if (-not $watchdogMutexAcquired) {
    throw "A deadline monitor is already active for VM '$VmName'."
  }

  Import-Module Hyper-V -ErrorAction Stop
  $script:vm = Get-VM -Name $VmName -ErrorAction Stop
  if ([string]$script:vm.State -ne "Running") {
    if ([string]$script:vm.State -ne "Off") {
      $null = Force-StopAndWait "unexpected_initial_state_forced_power_off"
      throw "Unexpected initial VM state; forced the VM off."
    }
    throw "Watchdog only monitors an already-running VM; observed state '$($script:vm.State)'."
  }

  try {
    Assert-NoReparsePath $isolationRoot
    if (-not (Test-Path -LiteralPath $isolationRoot -PathType Container)) {
      throw "The protected isolation root is missing; watchdog state cannot be stored safely."
    }
    Assert-NoReparsePath $statePath
    if ((Test-Path -LiteralPath $statePath) -and -not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
      throw "Watchdog state path is not a file."
    }
  } catch {
    $storageError = $_.Exception.Message
    $null = Force-StopAndWait "unsafe_storage_forced_power_off"
    throw $storageError
  }
  if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    $saved = $null
    try {
      $json = [System.IO.File]::ReadAllText($statePath)
      # PowerShell 7.5 automatically converts ISO timestamps to DateTime,
      # losing precision when subsequently cast to a culture-specific string.
      if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey("DateKind")) {
        $saved = ConvertFrom-Json -InputObject $json -DateKind String
      } else {
        $saved = ConvertFrom-Json -InputObject $json
      }
    } catch { $saved = $null }
    $nowTick64 = [int64][Environment]::TickCount64
    $savedTick64 = 0L
    $validStartedAt = [DateTimeOffset]::MinValue
    $invalidReasons = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $saved) {
      $invalidReasons.Add("unreadable")
    } else {
      if (-not (Test-WatchdogStateAuthentication $saved)) { $invalidReasons.Add("authentication:$script:watchdogAuthenticationDiagnostic") }
      if ($saved.format -ne 3) { $invalidReasons.Add("format") }
      if ($saved.vmName -cne $VmName) { $invalidReasons.Add("vm") }
      if ($saved.bootIdentity -cne (Get-BootIdentity)) { $invalidReasons.Add("boot") }
      if ($saved.timeoutSeconds -ne $TimeoutSeconds) { $invalidReasons.Add("timeout") }
      if (-not [int64]::TryParse([string]$saved.startedTick64, [ref]$savedTick64)) {
        $invalidReasons.Add("tick_parse")
      } elseif ($savedTick64 -lt 0 -or $savedTick64 -gt $nowTick64) {
        $invalidReasons.Add("tick_range")
      }
      if ($saved.startedAtUtc -is [DateTime] -or $saved.startedAtUtc -is [DateTimeOffset]) {
        $validStartedAt = [DateTimeOffset]$saved.startedAtUtc
      } elseif (-not [DateTimeOffset]::TryParse([string]$saved.startedAtUtc, [ref]$validStartedAt)) { $invalidReasons.Add("timestamp") }
    }
    $stateValid = $invalidReasons.Count -eq 0
    if (-not $stateValid) {
      $invalidStateText = "Persistent watchdog state is invalid, stale, or bound to another VM, timeout, or boot (checks: $([string]::Join(',', $invalidReasons.ToArray()))); forcing the running VM off."
      $null = Force-StopAndWait "invalid_state_forced_power_off"
      Remove-Item -LiteralPath $statePath -Force
      throw $invalidStateText
    }
    $startedTick64 = $savedTick64
    $monitorStartedAtUtc = $validStartedAt
    $elapsedOffsetSeconds = ($nowTick64 - $startedTick64) / 1000.0
  } else {
    if ($RequireExistingDeadline) {
      $null = Force-StopAndWait "missing_state_forced_power_off"
      throw "Required persistent watchdog state is missing; forced the running VM off."
    }
    try { $saved = Write-InitialWatchdogState } catch {
      $storageError = $_.Exception.Message
      $null = Force-StopAndWait "state_creation_failed_forced_power_off"
      throw $storageError
    }
    $startedTick64 = [int64]$saved.startedTick64
  }

  while ($true) {
    $script:vm = Get-VM -Name $VmName -ErrorAction Stop
    $state = [string]$script:vm.State
    if ($state -eq "Off") {
      $action = "vm_stopped_before_deadline"
      Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
      break
    }
    if ($state -ne "Running") {
      $null = Force-StopAndWait "unexpected_state_forced_power_off"
      Remove-Item -LiteralPath $statePath -Force
      throw "Unexpected VM state while monitoring: '$state'; forced the VM off."
    }

    $elapsedSeconds = ([int64][Environment]::TickCount64 - $startedTick64) / 1000.0
    if ($elapsedSeconds -lt 0) {
      $null = Force-StopAndWait "invalid_monotonic_clock_forced_power_off"
      throw "Monotonic clock moved behind the authenticated deadline start."
    }
    if ($elapsedSeconds -ge $TimeoutSeconds) {
      $null = Force-StopAndWait "forced_power_off_at_deadline"
      Remove-Item -LiteralPath $statePath -Force
      break
    }

    $remainingMilliseconds = [int][Math]::Max(1, [Math]::Min(1000 * $PollSeconds, 1000 * ($TimeoutSeconds - $elapsedSeconds)))
    Start-Sleep -Milliseconds $remainingMilliseconds
  }

  $reportPath = Save-WatchdogReport "completed" ([string]$script:vm.State)
  Write-Host "Host timeout monitor completed with action '$action'. Report: $reportPath"
  Write-Host "Candidate execution and update activation remain disabled."
} catch {
  $detail = $_.Exception.Message
  $finalState = if ($script:vm) { [string]$script:vm.State } else { "unavailable" }
  try { $reportPath = Save-WatchdogReport "failed" $finalState $detail; Write-Host "Watchdog failure report: $reportPath" } catch {}
  throw
} finally {
  if ($watchdogMutexAcquired -and $watchdogMutex) {
    try { $watchdogMutex.ReleaseMutex() } catch {}
  }
  if ($watchdogMutex) { $watchdogMutex.Dispose() }
}
