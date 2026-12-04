[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidateSet("configure", "run", "remove", "preupdate")]
  [string]$Action,
  [ValidateSet("daily", "weekly")]
  [string]$Frequency = "daily",
  [ValidatePattern('^([01]\d|2[0-3]):[0-5]\d$')]
  [string]$At = "03:00",
  [ValidateRange(2, 90)]
  [int]$RetentionCount = 7,
  [string]$BackupDirectory = (Join-Path $env:USERPROFILE "SurviveOrDieBackups"),
  [string]$CandidateId,
  [string]$BaselineVersion
)

$ErrorActionPreference = "Stop"
$TaskName = "SurviveOrDieEncryptedBackup"
$DataDir = Join-Path $env:USERPROFILE ".automaton"
$SchedulePath = Join-Path $DataDir "backup-schedule.json"
$PassphrasePath = Join-Path $DataDir "backup-passphrase.dpapi"
$HealthPath = Join-Path $DataDir "backup-health.json"
$BackupScript = Join-Path $PSScriptRoot "backup-restore.ps1"
$PowerShellPath = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"

function Write-BackupLog([string]$Message) {
  $line = "[$(Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')] $Message"
  Write-Host $line
  Add-Content -LiteralPath (Join-Path $DataDir "backup-schedule.log") -Value $line -Encoding UTF8
}

function Write-Health($Health) {
  $temporary = "$HealthPath.tmp-$([guid]::NewGuid().ToString('N'))"
  [System.IO.File]::WriteAllText($temporary, ($Health | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
  if (Test-Path -LiteralPath $HealthPath -PathType Leaf) {
    $backup = "$HealthPath.previous-$([guid]::NewGuid().ToString('N'))"
    [System.IO.File]::Replace($temporary, $HealthPath, $backup, $true)
    Remove-Item -LiteralPath $backup -Force
  } else { [System.IO.File]::Move($temporary, $HealthPath) }
}

function ConvertTo-PlainText([System.Security.SecureString]$Value) {
  $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Value)
  try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
  finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function Invoke-BackupAction([string]$Kind, [string]$ArchivePath) {
  & $PowerShellPath -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $BackupScript -Action $Kind -BackupPath $ArchivePath -PassphraseFile $PassphrasePath -NonInteractive
  if ($LASTEXITCODE -ne 0) { throw "Encrypted backup $Kind failed with exit code $LASTEXITCODE." }
}

function Test-Archive([string]$ArchivePath) {
  Invoke-BackupAction "verify" $ArchivePath
  return $LASTEXITCODE -eq 0
}

function Save-Schedule([string]$Kind, [string]$TimeText, [int]$Keep, [string]$Directory) {
  $time = [DateTime]::ParseExact($TimeText, "HH:mm", [Globalization.CultureInfo]::InvariantCulture)
  $fullDirectory = [System.IO.Path]::GetFullPath($Directory)
  $schedule = [ordered]@{
    format = 1
    frequency = $Kind
    at = $time.ToString("HH:mm")
    retentionCount = $Keep
    backupDirectory = $fullDirectory
    updatedAtUtc = [DateTimeOffset]::UtcNow.ToString("o")
  }
  $null = New-Item -ItemType Directory -Force -Path $DataDir, $fullDirectory
  $temporary = "$SchedulePath.tmp-$([guid]::NewGuid().ToString('N'))"
  [System.IO.File]::WriteAllText($temporary, ($schedule | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
  if (Test-Path -LiteralPath $SchedulePath -PathType Leaf) {
    $backup = "$SchedulePath.previous-$([guid]::NewGuid().ToString('N'))"
    [System.IO.File]::Replace($temporary, $SchedulePath, $backup, $true)
    Remove-Item -LiteralPath $backup -Force
  } else { [System.IO.File]::Move($temporary, $SchedulePath) }
  return $schedule
}

function Register-BackupTask($Schedule) {
  $time = [DateTime]::ParseExact([string]$Schedule.at, "HH:mm", [Globalization.CultureInfo]::InvariantCulture)
  if ($Schedule.frequency -eq "weekly") {
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At $time
  } else {
    $trigger = New-ScheduledTaskTrigger -Daily -At $time
  }
  $user = (whoami).Trim()
  $action = New-ScheduledTaskAction -Execute $PowerShellPath -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot "backup-schedule.ps1") + '" -Action run')
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 4) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Creates and verifies encrypted local SURVIVE OR DIE backups; no network or payment actions." -Force | Out-Null
}

if ($Action -eq "remove") {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $SchedulePath -Force -ErrorAction SilentlyContinue
  Write-Host "Scheduled backups are disabled. The DPAPI passphrase and existing backup archives were preserved for recovery."
  exit 0
}

if ($Action -eq "configure") {
  if (-not (Test-Path -LiteralPath $PassphrasePath -PathType Leaf)) {
    $secure = Read-Host "Create the encrypted-backup passphrase (at least 12 characters; keep a separate written recovery copy)" -AsSecureString
    $confirm = Read-Host "Confirm the backup passphrase" -AsSecureString
    $plain = ConvertTo-PlainText $secure
    $plainConfirm = ConvertTo-PlainText $confirm
    if ($plain.Length -lt 12 -or $plain -cne $plainConfirm) {
      $secure.Dispose(); $confirm.Dispose(); $plain = $null; $plainConfirm = $null
      throw "Passphrases must match and contain at least 12 characters. No schedule was configured."
    }
    $protected = ConvertFrom-SecureString $secure
    [System.IO.File]::WriteAllText($PassphrasePath, $protected, [System.Text.UTF8Encoding]::new($false))
    $secure.Dispose(); $confirm.Dispose(); $plain = $null; $plainConfirm = $null; $protected = $null
  } else {
    Write-Host "Existing DPAPI backup passphrase retained; old archives remain recoverable under this Windows account."
  }
  $saved = Save-Schedule $Frequency $At $RetentionCount $BackupDirectory
  Register-BackupTask $saved
  Write-Host "Encrypted $Frequency backups scheduled for $($saved.at); retain $($saved.retentionCount) verified archives in '$($saved.backupDirectory)'."
  Write-Host "The DPAPI passphrase can be decrypted only by this Windows user on this Windows profile. Keep the separate passphrase recovery copy safe."
  exit 0
}

if ($Action -eq "preupdate") {
  if ($CandidateId -notmatch '^[0-9A-HJKMNP-TV-Z]{26}$') { throw "Pre-update backup requires a canonical candidate ULID." }
  if ([string]::IsNullOrWhiteSpace($BaselineVersion) -or $BaselineVersion.Length -gt 120 -or $BaselineVersion -match '[\x00-\x1f]') {
    throw "Pre-update backup requires a bounded, non-empty baseline version without control characters."
  }
}

if (-not (Test-Path -LiteralPath $SchedulePath -PathType Leaf) -or -not (Test-Path -LiteralPath $PassphrasePath -PathType Leaf)) {
  throw "Backup schedule or DPAPI passphrase is missing. Run scripts/windows/backup-schedule.ps1 -Action configure first."
}
$schedule = Get-Content -Raw -LiteralPath $SchedulePath | ConvertFrom-Json
if ($schedule.format -ne 1 -or $schedule.frequency -notin @("daily", "weekly") -or $schedule.retentionCount -lt 2 -or $schedule.retentionCount -gt 90) {
  throw "Backup schedule is invalid; no archive was created or deleted."
}
$directory = [System.IO.Path]::GetFullPath([string]$schedule.backupDirectory)
if ($directory.StartsWith("\\")) { throw "Scheduled backups must use a local filesystem path, not a network share." }
$databasePath = Join-Path $DataDir "state.db"
if (Test-Path -LiteralPath (Join-Path $DataDir "automaton.json") -PathType Leaf) {
  $config = Get-Content -Raw -LiteralPath (Join-Path $DataDir "automaton.json") | ConvertFrom-Json
  if ($config.dbPath) {
    $databasePath = [string]$config.dbPath
    if ($databasePath.StartsWith("~/") -or $databasePath.StartsWith("~\")) { $databasePath = Join-Path $env:USERPROFILE $databasePath.Substring(2).Replace("/", "\") }
    else { $databasePath = [System.IO.Path]::GetFullPath($databasePath.Replace("%USERPROFILE%", $env:USERPROFILE)) }
  }
}
if (-not (Test-Path -LiteralPath $databasePath -PathType Leaf)) { throw "SQLite database not found: $databasePath. Nothing was pruned." }
$driveRoot = [System.IO.Path]::GetPathRoot($directory)
$drive = New-Object -TypeName System.IO.DriveInfo -ArgumentList $driveRoot
if ($drive.DriveType -eq [System.IO.DriveType]::Network) { throw "Scheduled backups must use a local filesystem path, not a mapped network drive." }
$minimumFree = [int64](512MB + 2 * (Get-Item -LiteralPath $databasePath).Length)
if ($drive.AvailableFreeSpace -lt $minimumFree) { throw "Insufficient free space for a safe backup snapshot and staging copy. Required about $minimumFree bytes." }
$null = New-Item -ItemType Directory -Force -Path $directory, $DataDir

if ($Action -eq "preupdate") {
  $preUpdateDirectory = Join-Path $directory "pre-update"
  if (Test-Path -LiteralPath $preUpdateDirectory) {
    $existingDirectory = Get-Item -Force -LiteralPath $preUpdateDirectory
    if (-not $existingDirectory.PSIsContainer -or ($existingDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
      throw "Pre-update backup directory is not a regular local directory; no backup was written."
    }
  } else { $null = New-Item -ItemType Directory -Path $preUpdateDirectory }
  $archivePath = Join-Path $preUpdateDirectory ("pre-update-" + $CandidateId + ".sodbackup")
  $receiptPath = Join-Path $preUpdateDirectory ($CandidateId + ".json")
  $latestPath = Join-Path $DataDir "update-prebackup-status.json"
  foreach ($existingPath in @($archivePath, $receiptPath)) {
    if (Test-Path -LiteralPath $existingPath) { throw "A pre-update backup record already exists for this candidate. Existing recovery data was preserved; inspect it before retrying." }
  }
  $unfinished = @(Get-ChildItem -LiteralPath $preUpdateDirectory -Filter ("pre-update-" + $CandidateId + ".sodbackup.pending-*") -File -Force)
  if ($unfinished.Count -gt 0) { throw "An interrupted pre-update backup exists for this candidate. Preserve and inspect it before any retry." }
  if (Test-Path -LiteralPath $latestPath) {
    $latestItem = Get-Item -Force -LiteralPath $latestPath
    if (-not $latestItem.PSIsContainer -and ($latestItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
      throw "Pre-update health record is a reparse point; no backup was written."
    }
    if ($latestItem.PSIsContainer) { throw "Pre-update health record path is not a regular file; no backup was written." }
  }
  $pendingPath = $archivePath + ".pending-" + [guid]::NewGuid().ToString("N")
  try {
    Invoke-BackupAction "backup" $pendingPath
    if (-not (Test-Archive $pendingPath)) { throw "Pre-update encrypted archive did not pass verification." }
    $archiveHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $pendingPath).Hash.ToLowerInvariant()
    Move-Item -LiteralPath $pendingPath -Destination $archivePath
    $receipt = [ordered]@{
      format = 1; candidateId = $CandidateId; baselineVersion = $BaselineVersion
      archiveName = [System.IO.Path]::GetFileName($archivePath); archiveSha256 = $archiveHash
      createdAtUtc = [DateTimeOffset]::UtcNow.ToString("o"); verified = $true
    }
    foreach ($recordPath in @($receiptPath, $latestPath)) {
      $temporaryRecord = $recordPath + ".tmp-" + [guid]::NewGuid().ToString("N")
      [System.IO.File]::WriteAllText($temporaryRecord, ($receipt | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
      if (Test-Path -LiteralPath $recordPath) {
        $backupRecord = $recordPath + ".previous-" + [guid]::NewGuid().ToString("N")
        [System.IO.File]::Replace($temporaryRecord, $recordPath, $backupRecord, $true)
        Remove-Item -LiteralPath $backupRecord -Force
      } else { [System.IO.File]::Move($temporaryRecord, $recordPath) }
    }
    Write-Host ($receipt | ConvertTo-Json -Compress)
    exit 0
  } catch {
    Write-Host "Pre-update backup failed closed; any partial or verified archive was preserved for inspection. $($_.Exception.Message)"
    throw
  }
}

$archivePath = Join-Path $directory ("survive-or-die-" + (Get-Date -Format "yyyyMMdd-HHmmss") + "-" + [guid]::NewGuid().ToString("N") + ".sodbackup")
$health = [ordered]@{ format = 1; lastStartedAtUtc = [DateTimeOffset]::UtcNow.ToString("o"); lastCompletedAtUtc = $null; lastStatus = "running"; archiveName = $null; archiveSha256 = $null; verified = $false; error = $null }
Write-Health $health
try {
  Invoke-BackupAction "backup" $archivePath
  if (-not (Test-Archive $archivePath)) { throw "New encrypted archive did not pass verification." }
  $newHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $archivePath).Hash.ToLowerInvariant()
  $verifiedCount = 1
  $archives = @(Get-ChildItem -LiteralPath $directory -Filter "*.sodbackup" -File | Sort-Object LastWriteTimeUtc -Descending)
  foreach ($candidate in $archives) {
    if ($candidate.FullName -eq $archivePath) { continue }
    if ($candidate.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
    try {
      if (Test-Archive $candidate.FullName) {
        if ($verifiedCount -ge [int]$schedule.retentionCount) {
          Remove-Item -LiteralPath $candidate.FullName -Force
          Write-BackupLog "Removed an older verified archive after retaining $verifiedCount verified copies."
        } else { $verifiedCount++ }
      }
    } catch { Write-BackupLog "Kept an older archive because its verification failed; recovery files are never pruned on an unverified result." }
  }
  $health.lastCompletedAtUtc = [DateTimeOffset]::UtcNow.ToString("o")
  $health.lastStatus = "verified"
  $health.archiveName = [System.IO.Path]::GetFileName($archivePath)
  $health.archiveSha256 = $newHash
  $health.verified = $true
  Write-Health $health
  Write-BackupLog "Encrypted backup created and verified: $($health.archiveName)."
} catch {
  $health.lastCompletedAtUtc = [DateTimeOffset]::UtcNow.ToString("o")
  $health.lastStatus = "failed"
  $health.error = $_.Exception.Message.Substring(0, [Math]::Min(500, $_.Exception.Message.Length))
  Write-Health $health
  Write-BackupLog "Scheduled backup failed; no existing archive was deleted. $($health.error)"
  throw
}
