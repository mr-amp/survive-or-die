[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^SOD-[A-Za-z0-9][A-Za-z0-9._-]{0,59}$')]
  [string]$VmName,
  [ValidateRange(1,1800)][int]$TimeoutSeconds = 60,
  [ValidateRange(1,5)][int]$MaxAttempts = 3,
  [ValidateRange(1,10)][int]$RetrySeconds = 1,
  [ValidateRange(1,60)][int]$StopGraceSeconds = 10,
  [switch]$IsolatedProcess
)
$ErrorActionPreference = "Stop"
$watchdog = Join-Path $PSScriptRoot "watch-candidate-vm-deadline.ps1"
Import-Module Hyper-V -ErrorAction Stop
$mutex = [Threading.Mutex]::new($false, "Global\SOD.CandidateVmRecovery.$($VmName.ToUpperInvariant())")
$owned = $false
try {
  try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
  if (-not $owned) { throw "Recovery supervisor already active." }
  for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
    $vm = Get-VM -Name $VmName -ErrorAction Stop
    if ([string]$vm.State -eq "Off") { return }
    try {
      if ($IsolatedProcess) {
        $engine = (Get-Process -Id $PID -ErrorAction Stop).Path
        $arguments = @("-NoProfile", "-NonInteractive", "-File", ('"' + $watchdog + '"'), "-VmName", $VmName, "-TimeoutSeconds", $TimeoutSeconds, "-StopGraceSeconds", $StopGraceSeconds, "-RequireExistingDeadline")
        $child = Start-Process -FilePath $engine -ArgumentList $arguments -PassThru
        try {
          if (-not $child.WaitForExit(1000 * ($TimeoutSeconds + $StopGraceSeconds + 15))) {
            $child.Kill()
            if (-not $child.WaitForExit(5000)) { throw "Watchdog child termination unconfirmed." }
            throw "Watchdog child exceeded recovery time budget."
          }
          if ($child.ExitCode -ne 0) { throw "Watchdog child returned failure." }
        } finally { $child.Dispose() }
      } else {
        & $watchdog -VmName $VmName -TimeoutSeconds $TimeoutSeconds -StopGraceSeconds $StopGraceSeconds -RequireExistingDeadline
      }
    } catch {
      Write-Warning "Watchdog recovery attempt $attempt failed."
    }
    $vm = Get-VM -Name $VmName -ErrorAction Stop
    if ([string]$vm.State -eq "Off") { return }
    if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds $RetrySeconds }
  }
  # Do not bypass the watchdog mutex: another monitor may own the VM.
  # Escalate explicitly rather than silently reporting successful recovery.
  throw "Recovery exhausted; VM is not confirmed Off. Owner intervention required."
} finally {
  if ($owned) { $mutex.ReleaseMutex() }
  $mutex.Dispose()
}
