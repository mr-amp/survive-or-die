[CmdletBinding(SupportsShouldProcess = $true)]
param()

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$DataDir = Join-Path $env:USERPROFILE ".automaton"
$SupervisorDir = Join-Path $DataDir "supervisor"
$StopPath = Join-Path $DataDir "STOP"
$StatePath = Join-Path $SupervisorDir "recovery-state.json"
$RunScript = Join-Path $PSScriptRoot "run-agent.ps1"

if (-not (Test-Path -LiteralPath (Join-Path $ProjectRoot "dist/index.js") -PathType Leaf)) {
  throw "Built application is missing. Run scripts/windows/install.ps1 first."
}
if (-not $PSCmdlet.ShouldProcess("local agent", "Clear owner stop and recovery lockout, then start under the bounded supervisor")) { return }

$null = New-Item -ItemType Directory -Force -Path $SupervisorDir
if (Test-Path -LiteralPath $StopPath) {
  $stopItem = Get-Item -Force -LiteralPath $StopPath
  if ($stopItem.PSIsContainer -or ($stopItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
    throw "Owner stop path is not a regular file. No state was changed; inspect $StopPath manually."
  }
}
Remove-Item -LiteralPath $StopPath -Force -ErrorAction SilentlyContinue
$reset = [ordered]@{ format = 1; failures = 0; nextAttemptAtUtc = $null; lastRunStartedAtUtc = $null; lastExitCode = $null }
$temporary = "$StatePath.tmp-$([guid]::NewGuid().ToString('N'))"
[System.IO.File]::WriteAllText($temporary, ($reset | ConvertTo-Json -Compress), [System.Text.UTF8Encoding]::new($false))
if (Test-Path -LiteralPath $StatePath -PathType Leaf) {
  $previous = "$StatePath.previous-$([guid]::NewGuid().ToString('N'))"
  [System.IO.File]::Replace($temporary, $StatePath, $previous, $true)
  Remove-Item -LiteralPath $previous -Force
} else {
  [System.IO.File]::Move($temporary, $StatePath)
}
$task = Get-ScheduledTask -TaskName "SurviveOrDieAgent" -ErrorAction SilentlyContinue
if ($task) { Enable-ScheduledTask -InputObject $task | Out-Null }
& (Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe") -NoProfile -ExecutionPolicy Bypass -File $RunScript
exit $LASTEXITCODE
