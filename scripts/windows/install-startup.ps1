$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$RunScript = Join-Path $PSScriptRoot "run-agent.ps1"
if (-not (Test-Path (Join-Path $ProjectRoot "dist/index.js"))) {
  throw "Build the application first with scripts/windows/install.ps1."
}

$TaskName = "SurviveOrDieAgent"
$UserId = (whoami).Trim()
$Action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument ('-NoProfile -ExecutionPolicy Bypass -File "' + $RunScript + '"')
$Trigger = New-ScheduledTaskTrigger -AtLogOn -User $UserId
$Principal = New-ScheduledTaskPrincipal -UserId $UserId -LogonType Interactive -RunLevel Limited
$Settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Principal $Principal -Settings $Settings -Description "Starts the local-only Survive or Die process supervisor at sign-in; the supervisor applies bounded recovery." -Force | Out-Null
$stopPath = Join-Path $env:USERPROFILE ".automaton\STOP"
Write-Host "Startup task '$TaskName' is installed for $UserId."
Write-Host "It starts after sign-in. The process supervisor owns bounded retries (1, 2, 4, 8 and 15 minutes) and honours the persistent owner stop control."
if (Test-Path -LiteralPath $stopPath -PathType Leaf) { Write-Warning "The persistent owner stop is active; run scripts/windows/start-agent.ps1 when you deliberately want to resume." }
Write-Host "Agent data and logs remain under $env:USERPROFILE\.automaton."
