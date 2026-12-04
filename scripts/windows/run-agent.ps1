[CmdletBinding()]
param(
  [switch]$TestMode,
  [string]$TestNodePath,
  [ValidateSet("crash-once", "crash-always", "sleep")]
  [string]$TestScenario,
  [string]$TestDataDirectory,
  [ValidateRange(1, 10000)]
  [int]$TestDelayMilliseconds = 25
)

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$DataDir = Join-Path $env:USERPROFILE ".automaton"
if ($TestMode) {
  if (-not $TestNodePath -or -not $TestScenario -or -not $TestDataDirectory -or -not $env:RUNNER_TEMP) { throw "TestMode is restricted to the Windows CI harness and requires its fixed fixture, Node path and temporary data directory." }
  $expectedNode = (Get-Command node -ErrorAction Stop).Source
  if ([System.IO.Path]::GetFullPath($TestNodePath) -ne [System.IO.Path]::GetFullPath($expectedNode)) { throw "TestMode may use only the CI-installed Node executable." }
  $runnerTemp = [System.IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
  $DataDir = [System.IO.Path]::GetFullPath($TestDataDirectory)
  if (-not $DataDir.StartsWith($runnerTemp, [StringComparison]::OrdinalIgnoreCase)) { throw "TestMode data must remain inside RUNNER_TEMP." }
  $NodePath = (Resolve-Path -LiteralPath $TestNodePath).Path
  $NodeScript = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot ("supervisor-test-fixtures\" + $TestScenario + ".mjs"))).Path
} else {
  $NodePath = (Get-Command node -ErrorAction Stop).Source
  $NodeScript = Join-Path $ProjectRoot "dist/index.js"
}
$LogDir = Join-Path $DataDir "logs"
$LogFile = Join-Path $LogDir "agent.log"
$SupervisorDir = Join-Path $DataDir "supervisor"
$StatePath = Join-Path $SupervisorDir "recovery-state.json"
$StopPath = Join-Path $DataDir "STOP"
$RecoveryDecision = Join-Path $PSScriptRoot "recovery-decision.mjs"
$LogRotator = Join-Path $PSScriptRoot "rotate-agent-log.mjs"
$DiskCheck = Join-Path $PSScriptRoot "check-disk-space.mjs"
$Monitor = Join-Path $PSScriptRoot "monitor-agent.mjs"
$MaximumFailures = 5
$MonitorPollMilliseconds = if ($TestMode) { 250 } else { 30000 }

function Write-OperationalLog([string]$Message) {
  Write-AgentLine "[$(Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')] $Message"
}

function Write-AgentLine([string]$Message) {
  if ($Message.Length -gt 16000) { $Message = $Message.Substring(0, 16000) + " [line truncated]" }
  if ($script:CurrentLogBytes -ge 10MB) {
    $logPaths = @($LogFile, "$LogFile.1", "$LogFile.2", "$LogFile.3")
    foreach ($path in $logPaths) {
      if (Test-Path -LiteralPath $path) {
        $item = Get-Item -Force -LiteralPath $path
        if ($item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
          throw "Unexpected log file type at '$path'; rotation stopped before changing any log."
        }
      }
    }
    if (Test-Path -LiteralPath $logPaths[3]) { Remove-Item -LiteralPath $logPaths[3] -Force }
    for ($index = 2; $index -ge 1; $index--) {
      if (Test-Path -LiteralPath $logPaths[$index]) { Move-Item -LiteralPath $logPaths[$index] -Destination $logPaths[$index + 1] }
    }
    if (Test-Path -LiteralPath $LogFile) { Move-Item -LiteralPath $LogFile -Destination "$LogFile.1" }
    $script:CurrentLogBytes = 0
  }
  $line = $Message + [Environment]::NewLine
  $bytes = [System.Text.Encoding]::UTF8.GetByteCount($line)
  [System.IO.File]::AppendAllText($LogFile, $line, [System.Text.UTF8Encoding]::new($false))
  $script:CurrentLogBytes += $bytes
  Write-Host $Message
}

function Test-OwnerStop {
  return Test-Path -LiteralPath $StopPath -PathType Leaf
}

function Save-RecoveryState($State) {
  $json = $State | ConvertTo-Json -Depth 4 -Compress
  $temporary = "$StatePath.tmp-$([guid]::NewGuid().ToString('N'))"
  [System.IO.File]::WriteAllText($temporary, $json, [System.Text.UTF8Encoding]::new($false))
  if (Test-Path -LiteralPath $StatePath -PathType Leaf) {
    $backup = "$StatePath.previous-$([guid]::NewGuid().ToString('N'))"
    [System.IO.File]::Replace($temporary, $StatePath, $backup, $true)
    Remove-Item -LiteralPath $backup -Force
  } else {
    [System.IO.File]::Move($temporary, $StatePath)
  }
}

function Read-RecoveryState {
  if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) {
    return [pscustomobject]@{ format = 1; failures = 0; nextAttemptAtUtc = $null; lastRunStartedAtUtc = $null; lastExitCode = $null }
  }
  try {
    $state = Get-Content -Raw -LiteralPath $StatePath | ConvertFrom-Json
    $parsedFailures = 0
    if ($state.format -ne 1 -or -not [int]::TryParse([string]$state.failures, [ref]$parsedFailures) -or $parsedFailures -lt 0 -or $parsedFailures -gt $MaximumFailures) {
      throw "Unsupported or invalid recovery state."
    }
    foreach ($field in @("nextAttemptAtUtc", "lastRunStartedAtUtc")) {
      if ($null -ne $state.$field) { $null = [DateTimeOffset]::Parse([string]$state.$field).ToUniversalTime() }
    }
    return $state
  } catch {
    throw "Recovery state is invalid at '$StatePath'. Automatic startup is blocked to prevent an uncontrolled restart loop. Preserve the file and inspect it before manual recovery. $($_.Exception.Message)"
  }
}

function Wait-ForRestart([DateTimeOffset]$Until) {
  while ([DateTimeOffset]::UtcNow -lt $Until) {
    if (Test-OwnerStop) { return $false }
    Start-Sleep -Milliseconds 250
  }
  return -not (Test-OwnerStop)
}

function Test-AgentAlreadyRunning {
  $needle = [System.IO.Path]::GetFullPath($NodeScript)
  $matches = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='node.exe'" -ErrorAction Stop | Where-Object {
    $_.CommandLine -and $_.CommandLine.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0
  })
  return $matches.Count -gt 0
}

New-Item -ItemType Directory -Force -Path $LogDir, $SupervisorDir | Out-Null
$script:CurrentLogBytes = if (Test-Path -LiteralPath $LogFile -PathType Leaf) { (Get-Item -LiteralPath $LogFile).Length } else { 0 }
if (-not (Test-Path -LiteralPath $NodeScript -PathType Leaf)) { throw "Built application is missing. Run scripts/windows/install.ps1 first." }
if (-not (Test-Path -LiteralPath $Monitor -PathType Leaf)) { throw "Continuous process monitor is missing. Refusing startup." }
if (-not $TestMode -and $NodeScript -ne (Join-Path $ProjectRoot "dist/index.js")) { throw "Agent launch target is outside the trusted checkout." }
if (Test-OwnerStop) {
  Write-OperationalLog "Owner stop control is active; no application process was started. Run scripts/windows/start-agent.ps1 to resume explicitly."
  exit 0
}

# The task scheduler does not add its own restart loop; this named mutex makes this
# script the single supervisor for both a scheduled and manual launch in this session.
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -replace '[^A-Za-z0-9-]', '_'
$mutexSuffix = $sid
if ($TestMode) {
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($DataDir.ToLowerInvariant())
  $sha = New-Object System.Security.Cryptography.SHA256Managed
  try { $hashText = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "").Substring(0, 16) }
  finally { $sha.Dispose() }
  $mutexSuffix += "-test-" + $hashText
}
$mutex = New-Object System.Threading.Mutex($false, "Local\SurviveOrDieAgent-$mutexSuffix")
$mutexHeld = $false
try {
  try { $mutexHeld = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mutexHeld = $true }
  if (-not $mutexHeld) {
    Write-OperationalLog "Another supervisor instance is active; duplicate launch was refused."
    exit 0
  }
  if (Test-AgentAlreadyRunning) {
    Write-OperationalLog "A matching agent process is already running without this supervisor; duplicate launch was refused. Stop it explicitly before retrying."
    exit 1
  }

  $state = Read-RecoveryState
  if ($state.failures -ge $MaximumFailures -and -not $state.nextAttemptAtUtc) {
    Write-OperationalLog "Automatic recovery stopped after $MaximumFailures retries. Review the log and run scripts/windows/start-agent.ps1 only after correcting the cause."
    exit 1
  }

  while ($true) {
    if (Test-OwnerStop) {
      Write-OperationalLog "Owner stop control is active; pending restart was cancelled."
      exit 0
    }
    if ($state.nextAttemptAtUtc) {
      $retryAt = [DateTimeOffset]::Parse([string]$state.nextAttemptAtUtc).ToUniversalTime()
      if ([DateTimeOffset]::UtcNow -lt $retryAt) {
        Write-OperationalLog "Waiting until $($retryAt.ToString('o')) before the bounded recovery retry."
        if (-not (Wait-ForRestart $retryAt)) { Write-OperationalLog "Pending recovery retry cancelled by the owner."; exit 0 }
      }
      $state.nextAttemptAtUtc = $null
      Save-RecoveryState $state
    }

    & $NodePath $LogRotator $LogFile
    if ($LASTEXITCODE -ne 0) { throw "Agent log rotation failed; inspect the log directory before restarting." }
    & $NodePath $DiskCheck $DataDir
    if ($LASTEXITCODE -ne 0) { throw "Agent disk-space preflight failed; free disk space before starting or retrying." }

    $startedAt = [DateTimeOffset]::UtcNow
    $state.lastRunStartedAtUtc = $startedAt.ToString('o')
    Save-RecoveryState $state
    Write-OperationalLog "Starting local agent process."
    $exitCode = 1
    try {
      Push-Location $ProjectRoot
      try {
        & $NodePath $Monitor $NodePath $DataDir $MonitorPollMilliseconds $NodeScript 2>&1 | ForEach-Object { Write-AgentLine ([string]$_) }
        $exitCode = [int]$LASTEXITCODE
      } finally { Pop-Location }
    } catch [System.Management.Automation.PipelineStoppedException] {
      [System.IO.File]::WriteAllText($StopPath, "Owner interrupted the agent at $([DateTimeOffset]::UtcNow.ToString('o'))`n", [System.Text.UTF8Encoding]::new($false))
      Write-OperationalLog "Owner interrupt recorded; automatic recovery is disabled until explicitly resumed."
      exit 0
    }

    $uptimeMs = [math]::Max(0, ([DateTimeOffset]::UtcNow - $startedAt).TotalMilliseconds)
    $state.lastExitCode = $exitCode
    $state.lastRunStartedAtUtc = $startedAt.ToString('o')
    $stoppedText = if (Test-OwnerStop) { "true" } else { "false" }
    $decisionJson = & $NodePath $RecoveryDecision ([string]$exitCode) ([string]$state.failures) ([string][int64]$uptimeMs) $stoppedText
    if ($LASTEXITCODE -ne 0) { throw "Recovery policy evaluation failed; refusing an automatic restart." }
    $decision = $decisionJson | ConvertFrom-Json
    if (Test-OwnerStop) {
      $state.nextAttemptAtUtc = $null
      Save-RecoveryState $state
      Write-OperationalLog "Agent exited with code $exitCode; automatic recovery is not scheduled."
      exit 0
    }
    if ($null -eq $decision) {
      $state.nextAttemptAtUtc = $null
      Save-RecoveryState $state
      if ($exitCode -eq 0) {
        $state.failures = 0
        Save-RecoveryState $state
        Write-OperationalLog "Agent exited cleanly; the bounded recovery counter was reset."
        exit 0
      }
      Write-OperationalLog "Automatic recovery stopped after $MaximumFailures retries. The retry count remains persisted; run scripts/windows/start-agent.ps1 only after correcting the cause."
      exit 1
    }

    $state.failures = [int]$decision.failures
    $delayMs = if ($TestMode) { [double]$TestDelayMilliseconds } else { [double]$decision.delayMs }
    $retryAt = [DateTimeOffset]::UtcNow.AddMilliseconds($delayMs)
    $state.nextAttemptAtUtc = $retryAt.ToString('o')
    Save-RecoveryState $state
    Write-OperationalLog "Agent exited with code $exitCode. Retry $($state.failures) of $MaximumFailures is scheduled after $([math]::Round($delayMs / 1000, 2)) second(s)."
    if ($state.failures -ge $MaximumFailures) {
      Write-OperationalLog "This is the final automatic retry; another failure will stop recovery until owner intervention."
    }
  }
} finally {
  if ($mutexHeld) { $mutex.ReleaseMutex() }
  $mutex.Dispose()
}
