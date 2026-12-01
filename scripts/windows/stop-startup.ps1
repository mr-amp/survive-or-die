[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$TaskName = "SurviveOrDieAgent"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path.TrimEnd([System.IO.Path]::DirectorySeparatorChar)
$DataDir = Join-Path $env:USERPROFILE ".automaton"
$StopPath = Join-Path $DataDir "STOP"
$null = New-Item -ItemType Directory -Force -Path $DataDir
[System.IO.File]::WriteAllText($StopPath, "Owner requested stop at $([DateTimeOffset]::UtcNow.ToString('o'))`n", [System.Text.UTF8Encoding]::new($false))

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task) {
  Disable-ScheduledTask -InputObject $task | Out-Null
  if ($task.State -eq "Running") { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
}

# Stop only this checkout's agent executable; never terminate arbitrary node.exe processes.
$agentProcesses = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue | Where-Object {
  $_.CommandLine -and
  $_.CommandLine.IndexOf($ProjectRoot, [StringComparison]::OrdinalIgnoreCase) -ge 0 -and
  $_.CommandLine -match '(?i)(^|[\\/])dist[\\/]index\.js(?:\s|"|$)'
})
foreach ($process in $agentProcesses) {
  Stop-Process -Id ([int]$process.ProcessId) -Force -ErrorAction SilentlyContinue
}

if (-not $task) { Write-Host "No scheduled startup task was installed." }
Write-Host "Persistent owner stop is active; scheduled starts are disabled and matching agent processes were stopped."
Write-Host "To resume deliberately, run scripts\windows\start-agent.ps1."
