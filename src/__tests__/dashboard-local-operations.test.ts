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
  });
});
