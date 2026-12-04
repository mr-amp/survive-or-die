$ErrorActionPreference = "Stop"

$originalProfile = $env:USERPROFILE
$originalTemp = $env:TEMP
$profile = Join-Path $env:RUNNER_TEMP ("sod-backup-acceptance-" + [guid]::NewGuid().ToString("N"))
$dataDirectory = Join-Path $profile ".automaton"
$databasePath = Join-Path $dataDirectory "state.db"
$configurationPath = Join-Path $dataDirectory "automaton.json"
$passphrasePath = Join-Path $dataDirectory "backup-passphrase.dpapi"
$archiveDirectory = Join-Path $profile "Backups"
$scheduledDirectory = Join-Path $profile "ScheduledBackups"
$backupScript = Join-Path $PSScriptRoot "backup-restore.ps1"
$scheduleScript = Join-Path $PSScriptRoot "backup-schedule.ps1"
$repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$windowsPowerShell = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"

function Invoke-BackupScript([string[]]$Arguments) {
  & $windowsPowerShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $backupScript @Arguments
  if ($LASTEXITCODE -ne 0) { throw "backup-restore.ps1 failed with exit code $LASTEXITCODE." }
}

function Invoke-SqliteScript([string]$Source, [string[]]$Arguments) {
  $modulePath = Join-Path $env:TEMP ("sod-test-sqlite-" + [guid]::NewGuid().ToString("N") + ".mjs")
  try {
    [System.IO.File]::WriteAllText($modulePath, $Source, [System.Text.UTF8Encoding]::new($false))
    $packagePath = [System.IO.Path]::GetFullPath((Join-Path $repositoryRoot "package.json"))
    & node $modulePath $packagePath @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Disposable SQLite assertion failed with exit code $LASTEXITCODE." }
  } finally { Remove-Item -LiteralPath $modulePath -Force -ErrorAction SilentlyContinue }
}

try {
  New-Item -ItemType Directory -Force -Path $dataDirectory, $archiveDirectory, $scheduledDirectory | Out-Null
  $env:USERPROFILE = $profile
  $env:TEMP = Join-Path $profile "Temp"
  New-Item -ItemType Directory -Force -Path $env:TEMP | Out-Null
  $config = [ordered]@{ dbPath = "%USERPROFILE%\.automaton\state.db"; localOnly = $true; localProfile = "16gb" }
  [System.IO.File]::WriteAllText($configurationPath, ($config | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
  $securePassphrase = ConvertTo-SecureString "mission19-disposable-backup-passphrase" -AsPlainText -Force
  try {
    $protectedPassphrase = ConvertFrom-SecureString $securePassphrase
    [System.IO.File]::WriteAllText($passphrasePath, $protectedPassphrase, [System.Text.UTF8Encoding]::new($false))
  } finally {
    $securePassphrase.Dispose()
    $protectedPassphrase = $null
  }

  Push-Location $repositoryRoot
  try {
    $setup = 'import { createRequire } from "node:module"; const require = createRequire(process.argv[2]); const Database = require("better-sqlite3"); const db=new Database(process.argv[3]); db.exec("CREATE TABLE mission19_acceptance (id INTEGER PRIMARY KEY, value TEXT NOT NULL)"); db.prepare("INSERT INTO mission19_acceptance(value) VALUES (?)").run("before-backup"); db.close();'
    Invoke-SqliteScript $setup @($databasePath)

    $archive = Join-Path $archiveDirectory "round-trip.sodbackup"
    Invoke-BackupScript @("-Action", "backup", "-BackupPath", $archive, "-PassphraseFile", $passphrasePath, "-NonInteractive")
    Invoke-BackupScript @("-Action", "verify", "-BackupPath", $archive, "-PassphraseFile", $passphrasePath, "-NonInteractive")

    $tampered = Join-Path $archiveDirectory "tampered.sodbackup"
    [System.IO.File]::Copy($archive, $tampered)
    $bytes = [System.IO.File]::ReadAllBytes($tampered)
    if ($bytes.Length -lt 64) { throw "Encrypted archive was unexpectedly short." }
    $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 1
    [System.IO.File]::WriteAllBytes($tampered, $bytes)
    & $windowsPowerShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $backupScript -Action verify -BackupPath $tampered -PassphraseFile $passphrasePath -NonInteractive
    if ($LASTEXITCODE -eq 0) { throw "A tampered encrypted archive unexpectedly passed verification." }

    $mutate = 'import { createRequire } from "node:module"; const require = createRequire(process.argv[2]); const Database = require("better-sqlite3"); const db=new Database(process.argv[3]); db.prepare("UPDATE mission19_acceptance SET value=? WHERE id=1").run("after-backup"); db.close();'
    Invoke-SqliteScript $mutate @($databasePath)
    Invoke-BackupScript @("-Action", "restore", "-BackupPath", $archive, "-PassphraseFile", $passphrasePath, "-NonInteractive")

    $assertRestored = 'import { createRequire } from "node:module"; const require = createRequire(process.argv[2]); const Database = require("better-sqlite3"); const db=new Database(process.argv[3],{readonly:true,fileMustExist:true}); try { const r=db.prepare("SELECT value FROM mission19_acceptance WHERE id=1").get(); if(r?.value!=="before-backup") throw new Error("restore did not recover the saved row"); const integrity=db.pragma("integrity_check",{simple:true}); if(integrity!=="ok") throw new Error("integrity_check: " + integrity); } finally { db.close(); }'
    Invoke-SqliteScript $assertRestored @($databasePath)

    $databaseRollback = "$databasePath.pre-restore-acceptance"
    $configurationRollback = "$configurationPath.pre-restore-acceptance"
    Copy-Item -LiteralPath $databasePath -Destination $databaseRollback
    Copy-Item -LiteralPath $configurationPath -Destination $configurationRollback
    Invoke-SqliteScript $mutate @($databasePath)
    $restoreJournal = [ordered]@{
      format = 1
      databasePath = [System.IO.Path]::GetFullPath($databasePath)
      databaseExisted = $true
      databaseRollbackPath = $databaseRollback
      databaseRollbackSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $databaseRollback).Hash.ToLowerInvariant()
      configurationPath = $configurationPath
      configurationExisted = $true
      configurationRollbackPath = $configurationRollback
      configurationRollbackSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $configurationRollback).Hash.ToLowerInvariant()
    }
    $journalPath = Join-Path $dataDirectory "restore-in-progress.json"
    [System.IO.File]::WriteAllText($journalPath, ($restoreJournal | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
    Invoke-BackupScript @("-Action", "verify", "-BackupPath", $archive, "-PassphraseFile", $passphrasePath, "-NonInteractive")
    if (Test-Path -LiteralPath $journalPath) { throw "Interrupted-restore journal was not cleared after recovery." }
    Invoke-SqliteScript $assertRestored @($databasePath)
  } finally { Pop-Location }

  $scheduledConfig = [ordered]@{
    format = 1; frequency = "daily"; at = "03:00"; retentionCount = 2
    backupDirectory = $scheduledDirectory; updatedAtUtc = [DateTimeOffset]::UtcNow.ToString("o")
  }
  [System.IO.File]::WriteAllText((Join-Path $dataDirectory "backup-schedule.json"), ($scheduledConfig | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
  for ($run = 1; $run -le 3; $run++) {
    & $windowsPowerShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $scheduleScript -Action run
    if ($LASTEXITCODE -ne 0) { throw "Scheduled backup run $run failed with exit code $LASTEXITCODE." }
    Start-Sleep -Milliseconds 1100
  }
  $healthPath = Join-Path $dataDirectory "backup-health.json"
  $health = Get-Content -Raw -LiteralPath $healthPath | ConvertFrom-Json
  $scheduledArchives = @(Get-ChildItem -LiteralPath $scheduledDirectory -Filter "*.sodbackup" -File)
  if ($health.lastStatus -ne "verified" -or $health.verified -ne $true -or $scheduledArchives.Count -ne 2) {
    throw "Scheduled backup verification or two-copy retention failed. Status=$($health.lastStatus), archives=$($scheduledArchives.Count)."
  }

  $candidateId = "01KBF5A7W1E3H5J7M9N2P4Q6RS"
  & $windowsPowerShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $scheduleScript -Action preupdate -CandidateId $candidateId -BaselineVersion "acceptance-baseline-1"
  if ($LASTEXITCODE -ne 0) { throw "Pre-update backup failed with exit code $LASTEXITCODE." }
  $preUpdateDirectory = Join-Path $scheduledDirectory "pre-update"
  $preUpdateArchive = Join-Path $preUpdateDirectory ("pre-update-" + $candidateId + ".sodbackup")
  $receiptPath = Join-Path $preUpdateDirectory ($candidateId + ".json")
  $receipt = Get-Content -Raw -LiteralPath $receiptPath | ConvertFrom-Json
  if ($receipt.format -ne 1 -or $receipt.candidateId -ne $candidateId -or $receipt.baselineVersion -ne "acceptance-baseline-1" -or
      $receipt.verified -ne $true -or $receipt.archiveSha256 -ne (Get-FileHash -Algorithm SHA256 -LiteralPath $preUpdateArchive).Hash.ToLowerInvariant()) {
    throw "Candidate-bound pre-update backup receipt is invalid or failed integrity verification."
  }
  Invoke-BackupScript @("-Action", "verify", "-BackupPath", $preUpdateArchive, "-PassphraseFile", $passphrasePath, "-NonInteractive")
  & $windowsPowerShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $scheduleScript -Action preupdate -CandidateId $candidateId -BaselineVersion "acceptance-baseline-1"
  if ($LASTEXITCODE -eq 0) { throw "Duplicate pre-update backup unexpectedly overwrote a candidate-bound recovery archive." }
  # The nonzero process code above is the expected duplicate refusal. Clear it
  # so pwsh -File reports this acceptance script's own successful completion.
  $global:LASTEXITCODE = 0
  if ((Get-FileHash -Algorithm SHA256 -LiteralPath $preUpdateArchive).Hash.ToLowerInvariant() -ne $receipt.archiveSha256) {
    throw "Duplicate pre-update request changed the existing recovery archive."
  }
  if (@(Get-ChildItem -LiteralPath $scheduledDirectory -Filter "*.sodbackup" -File).Count -ne 2) {
    throw "Scheduled retention unexpectedly traversed or pruned candidate-bound pre-update archives."
  }
  Write-Host "Disposable Windows acceptance passed: encrypted backup, authenticated verification, tamper rejection, safe SQLite restore, interrupted-restore recovery, verified scheduled retention and candidate-bound pre-update backup."
} finally {
  $env:USERPROFILE = $originalProfile
  $env:TEMP = $originalTemp
  Remove-Item -LiteralPath $profile -Recurse -Force -ErrorAction SilentlyContinue
}
