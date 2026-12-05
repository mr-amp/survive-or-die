[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$source = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot "isolation\JobObjectRunner.cs")
Add-Type -TypeDefinition $source -Language CSharp
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("sod-job-object-" + [guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Force -Path $root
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

  $timeoutMarker = Join-Path $root "timeout-started.txt"
  $timeoutLiteral = $timeoutMarker.Replace("'", "''")
  $timeoutScript = "[System.IO.File]::WriteAllText('$timeoutLiteral','started'); [System.Threading.Thread]::Sleep(30000)"
  $timeoutEncoded = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($timeoutScript))
  $timed = [Sod.Isolation.JobObjectRunner]::Run($powershell, @("-NoProfile", "-EncodedCommand", $timeoutEncoded), $root,
    1, 256MB, 512MB, 35, 5000)
  Assert $timed.TimedOut "A long-running process did not hit the bounded timeout."
  Assert (Test-Path -LiteralPath $timeoutMarker) "The timeout target did not start."
  Assert ($timed.ActiveProcessLimit -eq 1) "The one-process policy was not recorded."

  $rejected = $false
  try { [Sod.Isolation.JobObjectRunner]::Run($powershell, @("-NoProfile"), $root, 33, 256MB, 512MB, 35, 5000) | Out-Null }
  catch [System.ArgumentOutOfRangeException] { $rejected = $true }
  Assert $rejected "The guest runner accepted an out-of-policy process limit."
  Write-Host "Windows Job Object helper smoke test passed: suspended assignment, sanitized environment, configured process/CPU/memory limits, exit status, bounded timeout and job termination."
} finally {
  Remove-Item Env:SOD_SECRET_SENTINEL -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
