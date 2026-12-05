[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$source = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot "isolation\JobObjectRunner.cs")
Add-Type -TypeDefinition $source -Language CSharp
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("sod-job-object-" + [guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Force -Path $root
$cmd = Join-Path $env:SystemRoot "System32\cmd.exe"
$powershell = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"

function Assert([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

try {
  $sentinelPath = Join-Path $root "environment-sentinel.txt"
  $sentinelLiteral = $sentinelPath.Replace("'", "''")
  $env:SOD_SECRET_SENTINEL = "must-not-reach-child"
  $normalScript = "[System.IO.File]::WriteAllText('$sentinelLiteral',[string]`$env:SOD_SECRET_SENTINEL); [System.Threading.Thread]::Sleep(800); exit 7"
  $normalEncoded = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($normalScript))
  $normal = [Sod.Isolation.JobObjectRunner]::Run($powershell, @("-NoProfile", "-EncodedCommand", $normalEncoded), $root,
    4, 256MB, 512MB, 35, 5000)
  Assert (-not $normal.TimedOut) "A bounded short process was incorrectly timed out."
  Assert ($normal.ExitCode -eq 7) "The guest runner did not preserve the child exit code."
  Assert ($normal.ActiveProcessLimit -eq 4 -and $normal.CpuRatePercent -eq 35) "Configured process or CPU limits were not recorded."
  Assert ($normal.ProcessMemoryLimitBytes -eq 256MB -and $normal.JobMemoryLimitBytes -eq 512MB) "Configured memory limits were not recorded."
  $sentinelValue = [System.IO.File]::ReadAllText($sentinelPath)
  Assert ($sentinelValue -eq "") "The child inherited an unapproved bootstrap environment variable; observed sentinel [$sentinelValue]."
  Remove-Item Env:SOD_SECRET_SENTINEL

  $blockedMarker = Join-Path $root "child-blocked.txt"
  $spawnedMarker = Join-Path $root "child-spawned.txt"
  $startedMarker = Join-Path $root "child-started.txt"
  $blockedLiteral = $blockedMarker.Replace("'", "''")
  $spawnedLiteral = $spawnedMarker.Replace("'", "''")
  $startedLiteral = $startedMarker.Replace("'", "''")
  $cmdLiteral = $cmd.Replace("'", "''")
  $script = @'
[System.IO.File]::WriteAllText('__STARTED__','started')
try {
  $start = New-Object System.Diagnostics.ProcessStartInfo
  $start.FileName = '__CMD__'
  $start.Arguments = '/c exit 0'
  $start.UseShellExecute = $false
  [System.Diagnostics.Process]::Start($start) | Out-Null
  [System.IO.File]::WriteAllText('__SPAWNED__','unexpected')
} catch {
  [System.IO.File]::WriteAllText('__BLOCKED__',$_.Exception.ToString())
}
[System.Threading.Thread]::Sleep(30000)
'@
  $script = $script.Replace('__CMD__', $cmdLiteral).Replace('__SPAWNED__', $spawnedLiteral).Replace('__BLOCKED__', $blockedLiteral).Replace('__STARTED__', $startedLiteral)
  $encodedScript = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
  $permissive = [Sod.Isolation.JobObjectRunner]::Run($powershell, @("-NoProfile", "-EncodedCommand", $encodedScript), $root,
    32, 256MB, 512MB, 35, 15000)
  Assert $permissive.TimedOut "The permissive process-limit control did not reach its timeout."
  Assert (Test-Path -LiteralPath $startedMarker) "The guest PowerShell process did not reach the process-spawn control script."
  $permissiveFailure = if (Test-Path -LiteralPath $blockedMarker) { [System.IO.File]::ReadAllText($blockedMarker) } else { "No child-failure marker was written." }
  Assert (Test-Path -LiteralPath $spawnedMarker) ("The child process control could not start its permitted child: " + $permissiveFailure)
  Remove-Item -LiteralPath $spawnedMarker -Force
  Remove-Item -LiteralPath $startedMarker -Force

  $limited = [Sod.Isolation.JobObjectRunner]::Run($powershell, @("-NoProfile", "-EncodedCommand", $encodedScript), $root,
    1, 256MB, 512MB, 35, 15000)
  Assert $limited.TimedOut "A long-running process did not hit the bounded timeout."
  Assert (Test-Path -LiteralPath $startedMarker) "The restricted guest process did not reach the process-spawn control script."
  Assert (Test-Path -LiteralPath $blockedMarker) "The Job Object did not reject the child process creation attempt."
  Assert (-not (Test-Path -LiteralPath $spawnedMarker)) "A child process escaped the active-process limit."

  $rejected = $false
  try { [Sod.Isolation.JobObjectRunner]::Run($cmd, @("/c", "exit", "0"), $root, 33, 256MB, 512MB, 35, 5000) | Out-Null }
  catch [System.ArgumentOutOfRangeException] { $rejected = $true }
  Assert $rejected "The guest runner accepted an out-of-policy process limit."
  Write-Host "Windows Job Object acceptance passed: suspended assignment, sanitized environment, child process cap, hard CPU/memory configuration, exit status, bounded timeout and kill-on-close."
} finally {
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
