import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { localOperationsPayload } from "../dashboard/local-operations.js";

const directories: string[] = [];
function fixture() {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "sod-local-operations-"));
  directories.push(directory);
  return directory;
}

afterEach(() => {
  for (const directory of directories.splice(0)) fs.rmSync(directory, { recursive: true, force: true });
});

describe("local dashboard operations status", () => {
  it("returns bounded supervisor and verified backup status without secrets or full paths", () => {
    const directory = fixture();
    fs.mkdirSync(path.join(directory, "supervisor"));
    fs.writeFileSync(path.join(directory, "supervisor", "recovery-state.json"), JSON.stringify({
      format: 1, failures: 2, nextAttemptAtUtc: "2026-12-01T12:00:00.000Z", lastExitCode: 1,
    }));
    fs.writeFileSync(path.join(directory, "backup-schedule.json"), JSON.stringify({
      format: 1, frequency: "daily", at: "03:00", retentionCount: 7, backupDirectory: "C:\\private\\backups",
    }));
    fs.writeFileSync(path.join(directory, "backup-health.json"), JSON.stringify({
      format: 1, lastStatus: "verified", verified: true, archiveName: "archive.sodbackup",
      archiveSha256: "a".repeat(64), lastCompletedAtUtc: "2026-12-01T03:00:00.000Z",
    }));
    fs.writeFileSync(path.join(directory, "backup-passphrase.dpapi"), "must not be returned");

    const payload = localOperationsPayload(directory);
    expect(payload.supervisor.failures).toBe(2);
    expect(payload.backup).toMatchObject({ configured: true, frequency: "daily", retentionCount: 7, verified: true });
    expect(JSON.stringify(payload)).not.toContain("private");
    expect(JSON.stringify(payload)).not.toContain("passphrase");
  });

  it("fails closed for malformed state and unverified backup metadata", () => {
    const directory = fixture();
    fs.mkdirSync(path.join(directory, "supervisor"));
    fs.writeFileSync(path.join(directory, "supervisor", "recovery-state.json"), "not json");
    fs.writeFileSync(path.join(directory, "backup-schedule.json"), JSON.stringify({ format: 1, frequency: "daily", at: "99:99", retentionCount: 1 }));
    fs.writeFileSync(path.join(directory, "backup-health.json"), JSON.stringify({ format: 1, lastStatus: "verified", verified: false, archiveName: "not-verified.sodbackup" }));

    const payload = localOperationsPayload(directory);
    expect(payload.supervisor.status).toBe("unknown");
    expect(payload.supervisor.failures).toBeNull();
    expect(payload.backup.configured).toBe(false);
    expect(payload.backup.verified).toBe(false);
    expect(payload.backup.archiveName).toBeNull();
    expect(payload.update.activationAllowed).toBe(false);
    expect(payload.update.candidateExecutionEnabled).toBe(false);
  });

  it("shows bounded runtime health and update blockers while forcing activation off", () => {
    const directory = fixture();
    fs.mkdirSync(path.join(directory, "supervisor"));
    fs.writeFileSync(path.join(directory, "supervisor", "health-status.json"), JSON.stringify({
      format: 1, state: "healthy", processAlive: true, dashboardResponsive: true, ollamaAvailable: false,
      lowDisk: false, criticalDisk: false, availableDiskBytes: "123456", updatedAtUtc: "2026-12-04T12:00:00.000Z",
      processId: 123, candidateExecutionEnabled: true,
    }));
    fs.writeFileSync(path.join(directory, "update-state.json"), JSON.stringify({
      format: 1, status: "prepared", candidateId: "candidate-1", candidateSha256: "a".repeat(64),
      activationAllowed: true, candidateExecutionEnabled: true, backupVerified: true,
      blockers: ["trusted_activation_executor_not_installed", "unsafe blocker text !"],
    }));

    const payload = localOperationsPayload(directory, new Date("2026-12-04T12:00:30.000Z"));
    expect(payload.runtimeHealth).toMatchObject({ state: "healthy", processAlive: true, dashboardResponsive: true, ollamaAvailable: false });
    expect(payload.update).toMatchObject({ status: "disabled", activationAllowed: false, candidateExecutionEnabled: false, backupVerified: false });
    expect(payload.update.blockers).toEqual(["trusted_activation_executor_not_installed"]);
  });

  it("surfaces fresh monitor failure and failed-termination states to the owner", () => {
    const directory = fixture();
    fs.mkdirSync(path.join(directory, "supervisor"));
    const file = path.join(directory, "supervisor", "health-status.json");
    for (const scenario of [
      { state: "health_monitor_failure", processAlive: false },
      { state: "process_termination_failed", processAlive: true },
    ]) {
      fs.writeFileSync(file, JSON.stringify({
        format: 1, ...scenario, monitorError: "disk health sensor unavailable",
        updatedAtUtc: "2026-12-04T12:00:00.000Z",
      }));
      const payload = localOperationsPayload(directory, new Date("2026-12-04T12:00:30.000Z"));
      expect(payload.runtimeHealth).toMatchObject({
        state: scenario.state, processAlive: scenario.processAlive,
        monitorError: "disk health sensor unavailable", stale: false,
      });
    }
  });

  it("marks a pre-update backup verified only for its exact candidate and baseline", () => {
    const directory = fixture();
    fs.mkdirSync(path.join(directory, "supervisor"));
    const candidateId = "01KBF5A7W1E3H5J7M9N2P4Q6RS";
    const archiveName = `pre-update-${candidateId}.sodbackup`;
    fs.writeFileSync(path.join(directory, "update-state.json"), JSON.stringify({
      format: 1, candidateId, baselineVersion: "base-1", blockers: [],
    }));
    fs.writeFileSync(path.join(directory, "update-prebackup-status.json"), JSON.stringify({
      format: 1, candidateId, baselineVersion: "base-1", archiveName, archiveSha256: "a".repeat(64),
      createdAtUtc: "2026-12-04T12:00:00.000Z", verified: true,
    }));
    const now = new Date("2026-12-04T12:00:30.000Z");
    const matched = localOperationsPayload(directory, now);
    expect(matched.update).toMatchObject({
      backupVerified: true,
      preUpdateBackup: { candidateId, baselineVersion: "base-1", archiveName, archiveSha256: "a".repeat(64) },
    });

    fs.writeFileSync(path.join(directory, "update-state.json"), JSON.stringify({
      format: 1, candidateId, baselineVersion: "base-2", blockers: [],
    }));
    const staleBaseline = localOperationsPayload(directory, now);
    expect(staleBaseline.update.backupVerified).toBe(false);
    expect(staleBaseline.update.preUpdateBackup?.candidateId).toBe(candidateId);
  });

  it("fails closed when the supervisor health record is stale or future-dated", () => {
    const directory = fixture();
    fs.mkdirSync(path.join(directory, "supervisor"));
    const file = path.join(directory, "supervisor", "health-status.json");
    fs.writeFileSync(file, JSON.stringify({
      format: 1, state: "healthy", processAlive: true, dashboardResponsive: true, ollamaAvailable: true,
      availableDiskBytes: "123456", updatedAtUtc: "2026-12-04T11:58:00.000Z",
    }));
    const stale = localOperationsPayload(directory, new Date("2026-12-04T12:00:00.000Z"));
    expect(stale.runtimeHealth).toMatchObject({ state: "stale", stale: true, processAlive: false, dashboardResponsive: false });
    expect(stale.runtimeHealth.availableDiskBytes).toBeNull();

    fs.writeFileSync(file, JSON.stringify({ format: 1, state: "healthy", processAlive: true, updatedAtUtc: "2026-12-04T12:01:00.000Z" }));
    const future = localOperationsPayload(directory, new Date("2026-12-04T12:00:00.000Z"));
    expect(future.runtimeHealth.state).toBe("stale");
  });
});
