[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$NodePath = (Get-Command node -ErrorAction Stop).Source
$PowerShellPath = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
$RunScript = Join-Path $PSScriptRoot "run-agent.ps1"
$Root = Join-Path $env:RUNNER_TEMP ("sod-supervisor-" + [guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Force -Path $Root
$script:Children = New-Object System.Collections.Generic.List[System.Diagnostics.Process]

function Assert([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

function Quote-PowerShell([string]$Value) { return "'" + $Value.Replace("'", "''") + "'" }

function New-Case([string]$Name) {
  $directory = Join-Path $Root $Name
  $null = New-Item -ItemType Directory -Force -Path $directory
  $scenario = switch ($Name) {
    { $_ -in @("bounded-retry", "restart-recovery", "owner-stop") } { "crash-once"; break }
    "duplicate" { "sleep"; break }
    "bounded-exhaustion" { "crash-always"; break }
    default { throw "Unknown fixed supervisor test fixture: $Name" }
  }
  $agent = Join-Path $PSScriptRoot ("supervisor-test-fixtures\" + $scenario + ".mjs")
  if (-not (Test-Path -LiteralPath $agent -PathType Leaf)) { throw "Fixed test fixture is missing: $scenario" }
  return [pscustomobject]@{ Directory = $directory; Agent = $agent; Scenario = $scenario; State = (Join-Path $directory "supervisor\recovery-state.json"); Health = (Join-Path $directory "supervisor\health-status.json"); Stop = (Join-Path $directory "STOP"); Output = (Join-Path $directory "supervisor.stdout.log") }
}

function Start-Case($Case, [int]$RetryDelayMs = 25) {
  $command = "& $(Quote-PowerShell $RunScript) -TestMode -TestNodePath $(Quote-PowerShell $NodePath) -TestScenario $(Quote-PowerShell $Case.Scenario) -TestDataDirectory $(Quote-PowerShell $Case.Directory) -TestDelayMilliseconds $RetryDelayMs"
  $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
  $outputPath = $Case.Output + "." + [guid]::NewGuid().ToString("N")
  $process = Start-Process -FilePath $PowerShellPath -ArgumentList @("-NoProfile", "-NonInteractive", "-EncodedCommand", $encoded) -PassThru -RedirectStandardOutput $outputPath -RedirectStandardError ($outputPath + ".err")
  $process | Add-Member -NotePropertyName OutputPath -NotePropertyValue $outputPath
  $script:Children.Add($process)
  return $process
}

function Wait-State($Case, [scriptblock]$Predicate, [int]$Seconds = 20) {
  $deadline = [DateTimeOffset]::UtcNow.AddSeconds($Seconds)
  while ([DateTimeOffset]::UtcNow -lt $deadline) {
    if (Test-Path -LiteralPath $Case.State -PathType Leaf) {
      try {
        $state = Get-Content -Raw -LiteralPath $Case.State | ConvertFrom-Json
        if (& $Predicate $state) { return $state }
      } catch { }
    }
    Start-Sleep -Milliseconds 100
  }
  throw "Timed out waiting for supervisor state in $($Case.Directory)."
}

function Wait-Health($Case, [scriptblock]$Predicate, [int]$Seconds = 20) {
  $deadline = [DateTimeOffset]::UtcNow.AddSeconds($Seconds)
  while ([DateTimeOffset]::UtcNow -lt $deadline) {
    if (Test-Path -LiteralPath $Case.Health -PathType Leaf) {
      try {
        $health = Get-Content -Raw -LiteralPath $Case.Health | ConvertFrom-Json
        if (& $Predicate $health) { return $health }
      } catch { }
    }
    Start-Sleep -Milliseconds 100
  }
  throw "Timed out waiting for health state in $($Case.Directory)."
}

function Wait-Process([System.Diagnostics.Process]$Process, [int]$Seconds = 30, [string]$Scenario = "unnamed", $Case = $null) {
  if (-not $Process.WaitForExit($Seconds * 1000)) {
    Write-Host "Supervisor scenario '$Scenario' exceeded its $Seconds second deadline."
    if ($Case) {
      foreach ($path in @($Process.OutputPath, "$($Process.OutputPath).err", $Case.State, $Case.Health)) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
          Write-Host "--- $path ---"
          Get-Content -LiteralPath $path -Tail 30 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
        }
      }
    }
    Stop-ProcessTree $Process
    throw "Supervisor scenario '$Scenario' did not exit within $Seconds seconds."
  }
  return $Process.ExitCode
}

function Stop-ProcessTree([System.Diagnostics.Process]$Process) {
  if ($Process.HasExited) { return }
  & "$env:SystemRoot\System32\taskkill.exe" /PID $Process.Id /T /F | Out-Null
  $null = $Process.WaitForExit(10000)
}

try {
  $env:SOD_TEST_COUNTER = Join-Path $Root "retry-count"
  $retry = New-Case "bounded-retry"
  Write-Host "Running supervisor scenario: bounded-retry"
  $process = Start-Case $retry 25
  Assert ((Wait-Process $process 30 "bounded-retry" $retry) -eq 0) "A crash followed by recovery should end cleanly."
  Assert ((Get-Content -Raw -LiteralPath $env:SOD_TEST_COUNTER) -eq "2") "The supervisor did not retry exactly once after a crash."
  $state = Get-Content -Raw -LiteralPath $retry.State | ConvertFrom-Json
  Assert ($state.failures -eq 0) "A clean application exit did not reset the retry count."

  $env:SOD_TEST_COUNTER = Join-Path $Root "restart-count"
  $restart = New-Case "restart-recovery"
  Write-Host "Running supervisor scenario: restart-recovery"
  $process = Start-Case $restart 5000
  $null = Wait-State $restart { param($s) $null -ne $s.nextAttemptAtUtc } 20
  Stop-ProcessTree $process
  $process = Start-Case $restart 25
  Assert ((Wait-Process $process 30 "restart-recovery" $restart) -eq 0) "Recovery after supervisor process interruption did not complete."
  Assert ((Get-Content -Raw -LiteralPath $env:SOD_TEST_COUNTER) -eq "2") "Persistent retry state did not resume the pending retry after a supervisor restart."

  $env:SOD_TEST_COUNTER = Join-Path $Root "owner-stop-count"
  $owner = New-Case "owner-stop"
  Write-Host "Running supervisor scenario: owner-stop"
  $process = Start-Case $owner 5000
  $null = Wait-State $owner { param($s) $null -ne $s.nextAttemptAtUtc } 20
  [System.IO.File]::WriteAllText($owner.Stop, "owner stop`n", [System.Text.UTF8Encoding]::new($false))
  Assert ((Wait-Process $process 20 "owner-stop" $owner) -eq 0) "Owner stop did not cancel the pending restart."
  Assert ((Get-Content -Raw -LiteralPath $env:SOD_TEST_COUNTER) -eq "1") "Owner stop did not prevent the next process start."

  $env:SOD_TEST_COUNTER = Join-Path $Root "duplicate-count"
  $duplicate = New-Case "duplicate"
  Write-Host "Running supervisor scenario: duplicate-launch"
  $first = Start-Case $duplicate 25
  $null = Wait-Health $duplicate { param($h) $h.processAlive -eq $true } 20
  $second = Start-Case $duplicate 25
  Assert ((Wait-Process $second 10 "duplicate-launch-secondary" $duplicate) -eq 0) "Duplicate supervisor launch did not return safely."
  $duplicateOutput = Get-Content -Raw -LiteralPath $second.OutputPath
  Assert ($duplicateOutput -match "Another supervisor instance is active|duplicate launch was refused") "Duplicate launch was not explicitly refused."
  [System.IO.File]::WriteAllText($duplicate.Stop, "owner stop`n", [System.Text.UTF8Encoding]::new($false))
  Assert ((Wait-Process $first 20 "duplicate-launch-primary-owner-stop" $duplicate) -eq 0) "Owner stop did not stop the monitored process."

  $env:SOD_TEST_COUNTER = Join-Path $Root "exhausted-count"
  $exhausted = New-Case "bounded-exhaustion"
  Write-Host "Running supervisor scenario: bounded-exhaustion"
  $process = Start-Case $exhausted 1
  Assert ((Wait-Process $process 60 "bounded-exhaustion" $exhausted) -eq 1) "The crash loop did not stop for owner intervention after the retry limit."
  Assert ((Get-Content -Raw -LiteralPath $env:SOD_TEST_COUNTER) -eq "6") "The supervisor did not enforce five bounded retries."
  $state = Get-Content -Raw -LiteralPath $exhausted.State | ConvertFrom-Json
  Assert ($state.failures -eq 5 -and $null -eq $state.nextAttemptAtUtc) "Retry exhaustion was not persisted fail-closed."
  Write-Host "Windows supervisor acceptance passed: crash retry, persisted restart recovery, owner stop, duplicate launch and bounded crash-loop exhaustion."
} finally {
  foreach ($child in $script:Children) {
    try { Stop-ProcessTree $child } catch { }
  }
  Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}
