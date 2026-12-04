import fs from "node:fs";
import path from "node:path";

const MAX_STATUS_BYTES = 16 * 1024;

function readPrivateJson(filePath: string): Record<string, unknown> | null {
  try {
    const stat = fs.lstatSync(filePath);
    if (!stat.isFile() || stat.isSymbolicLink() || stat.size > MAX_STATUS_BYTES) return null;
    const value: unknown = JSON.parse(fs.readFileSync(filePath, "utf8"));
    return value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : null;
  } catch {
    return null;
  }
}

function safeText(value: unknown, maximum = 200): string | null {
  return typeof value === "string" && value.length <= maximum ? value : null;
}

export function localOperationsPayload(dataDirectory: string, now = new Date()) {
  const supervisorDirectory = path.join(dataDirectory, "supervisor");
  const recovery = readPrivateJson(path.join(supervisorDirectory, "recovery-state.json"));
  const runtimeHealth = readPrivateJson(path.join(supervisorDirectory, "health-status.json"));
  const updateState = readPrivateJson(path.join(dataDirectory, "update-state.json"));
  const preUpdateBackupState = readPrivateJson(path.join(dataDirectory, "update-prebackup-status.json"));
  const backupSchedule = readPrivateJson(path.join(dataDirectory, "backup-schedule.json"));
  const backupHealth = readPrivateJson(path.join(dataDirectory, "backup-health.json"));
  let ownerStop = false;
  try {
    const stop = fs.lstatSync(path.join(dataDirectory, "STOP"));
    ownerStop = stop.isFile() && !stop.isSymbolicLink();
  } catch { /* no persistent stop marker */ }

  const failures = recovery?.format === 1 && typeof recovery.failures === "number" && Number.isInteger(recovery.failures) && recovery.failures >= 0 && recovery.failures <= 5
    ? Number(recovery.failures)
    : null;
  const frequency = backupSchedule?.format === 1 && ["daily", "weekly"].includes(String(backupSchedule.frequency))
    ? String(backupSchedule.frequency)
    : null;
  const scheduledTime = frequency && typeof backupSchedule?.at === "string" && /^([01]\d|2[0-3]):[0-5]\d$/.test(backupSchedule.at)
    ? backupSchedule.at
    : null;
  const retentionCount = frequency && typeof backupSchedule?.retentionCount === "number" && Number.isInteger(backupSchedule.retentionCount) && backupSchedule.retentionCount >= 2 && backupSchedule.retentionCount <= 90
    ? Number(backupSchedule.retentionCount)
    : null;
  const archiveNameValue = safeText(backupHealth?.archiveName, 180);
  const archiveName = archiveNameValue && path.basename(archiveNameValue) === archiveNameValue && archiveNameValue.endsWith(".sodbackup")
    ? archiveNameValue
    : null;
  const healthVerified = backupHealth?.format === 1 && backupHealth.verified === true && backupHealth.lastStatus === "verified" &&
    archiveName !== null && typeof backupHealth.archiveSha256 === "string" && /^[a-f0-9]{64}$/.test(backupHealth.archiveSha256);
  const healthUpdatedAt = Date.parse(String(runtimeHealth?.updatedAtUtc ?? ""));
  const healthFresh = runtimeHealth?.format === 1 && Number.isFinite(healthUpdatedAt) && healthUpdatedAt <= now.getTime() && now.getTime() - healthUpdatedAt <= 90_000;
  const healthState = healthFresh && ["healthy", "critical_disk_space", "owner_stop", "unresponsive_process", "health_monitor_failure", "process_termination_failed", "exited"].includes(String(runtimeHealth?.state))
    ? String(runtimeHealth.state)
    : runtimeHealth?.format === 1 ? "stale" : "unknown";
  const updateBlockers = Array.isArray(updateState?.blockers)
    ? updateState.blockers.filter((item): item is string => typeof item === "string" && /^[a-z0-9_]{1,80}$/.test(item)).slice(0, 20)
    : ["update_state_unavailable"];
  const preUpdateArchiveNameValue = safeText(preUpdateBackupState?.archiveName, 180);
  const preUpdateArchiveName = preUpdateArchiveNameValue && path.basename(preUpdateArchiveNameValue) === preUpdateArchiveNameValue && preUpdateArchiveNameValue.endsWith(".sodbackup")
    ? preUpdateArchiveNameValue
    : null;
  const preUpdateTimestamp = typeof preUpdateBackupState?.createdAtUtc === "string" ? Date.parse(preUpdateBackupState.createdAtUtc) : Number.NaN;
  const preUpdateBackupVerified = preUpdateBackupState?.format === 1 && preUpdateBackupState.verified === true &&
    preUpdateArchiveName !== null && typeof preUpdateBackupState.candidateId === "string" &&
    /^[0-9A-HJKMNP-TV-Z]{26}$/i.test(preUpdateBackupState.candidateId) &&
    typeof preUpdateBackupState.baselineVersion === "string" && preUpdateBackupState.baselineVersion.length > 0 && preUpdateBackupState.baselineVersion.length <= 120 &&
    typeof preUpdateBackupState.archiveSha256 === "string" && /^[a-f0-9]{64}$/.test(preUpdateBackupState.archiveSha256) &&
    Number.isFinite(preUpdateTimestamp) && preUpdateTimestamp <= now.getTime() && preUpdateTimestamp >= 0;

  return {
    supervisor: {
      status: ownerStop ? "owner_stopped" : failures === null ? "unknown" : "state_available",
      ownerStop,
      failures,
      nextAttemptAtUtc: safeText(recovery?.nextAttemptAtUtc, 40),
      lastExitCode: typeof recovery?.lastExitCode === "number" && Number.isInteger(recovery.lastExitCode) ? recovery.lastExitCode : null,
    },
    runtimeHealth: {
      state: healthState,
      stale: runtimeHealth?.format === 1 && !healthFresh,
      processAlive: healthFresh && runtimeHealth?.processAlive === true,
      dashboardResponsive: healthFresh && runtimeHealth?.dashboardResponsive === true,
      ollamaAvailable: healthFresh && runtimeHealth?.ollamaAvailable === true,
      lowDisk: healthFresh && runtimeHealth?.lowDisk === true,
      criticalDisk: healthFresh && runtimeHealth?.criticalDisk === true,
      availableDiskBytes: healthFresh && typeof runtimeHealth?.availableDiskBytes === "string" && /^\d{1,20}$/.test(runtimeHealth.availableDiskBytes)
        ? runtimeHealth.availableDiskBytes
        : null,
      availableMemoryBytes: healthFresh && typeof runtimeHealth?.availableMemoryBytes === "number" && Number.isSafeInteger(runtimeHealth.availableMemoryBytes) && runtimeHealth.availableMemoryBytes >= 0
        ? runtimeHealth.availableMemoryBytes
        : null,
      memoryPressure: healthFresh && runtimeHealth?.memoryPressure === true,
      monitorError: healthFresh ? safeText(runtimeHealth?.monitorError, 500) : null,
      updatedAtUtc: safeText(runtimeHealth?.updatedAtUtc, 40),
    },
    update: {
      status: "disabled",
      candidateId: safeText(updateState?.candidateId, 40),
      candidateSha256: typeof updateState?.candidateSha256 === "string" && /^[a-f0-9]{64}$/.test(updateState.candidateSha256)
        ? updateState.candidateSha256
        : null,
      activationAllowed: false,
      candidateExecutionEnabled: false,
      approvalExpiresAt: safeText(updateState?.approvalExpiresAt, 40),
      backupVerified: preUpdateBackupVerified && preUpdateBackupState?.candidateId === updateState?.candidateId &&
        preUpdateBackupState?.baselineVersion === updateState?.baselineVersion,
      preUpdateBackup: preUpdateBackupVerified ? {
        candidateId: preUpdateBackupState.candidateId,
        baselineVersion: preUpdateBackupState.baselineVersion,
        archiveName: preUpdateArchiveName,
        archiveSha256: preUpdateBackupState.archiveSha256,
        createdAtUtc: preUpdateBackupState.createdAtUtc,
      } : null,
      blockers: updateBlockers,
    },
    backup: {
      configured: Boolean(frequency && scheduledTime && retentionCount),
      frequency,
      scheduledTime,
      retentionCount,
      lastStatus: backupHealth?.lastStatus === "verified" || backupHealth?.lastStatus === "failed" ? backupHealth.lastStatus : "unknown",
      lastCompletedAtUtc: safeText(backupHealth?.lastCompletedAtUtc, 40),
      archiveName: healthVerified ? archiveName : null,
      verified: healthVerified,
      error: backupHealth?.lastStatus === "failed" ? safeText(backupHealth.error, 500) : null,
    },
  };
}
