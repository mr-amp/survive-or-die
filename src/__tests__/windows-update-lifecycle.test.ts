import { describe, expect, it } from "vitest";
import {
  evaluateUpdateReadiness,
  updateApprovalBinding,
  UPDATE_ACTIVATION_EXECUTOR_INSTALLED,
  type ExactUpdateApproval,
  type IsolationAcceptance,
  type UpdateCandidateManifest,
  type VerifiedPreUpdateBackup,
} from "../windows/update-lifecycle.js";

const now = new Date("2026-12-04T12:00:00.000Z");
const isolation: IsolationAcceptance = {
  hypervisorBoundary: true, candidateFilesystemRestricted: true, networkDenied: true,
  processCreationRestricted: true, cpuLimited: true, memoryLimited: true, diskLimited: true,
  executionTimeLimited: true, ownerCredentialsProtected: true, liveStateProtected: true,
  securityControlsProtected: true, independentlyValidated: true,
};
const candidate: UpdateCandidateManifest = {
  candidateId: "01KBF5A7W1E3H5J7M9N2P4Q6RS",
  packageSha256: "a".repeat(64), observedPackageSha256: "a".repeat(64), manifestSha256: "b".repeat(64), observedManifestSha256: "b".repeat(64),
  baselineVersion: "base-1", compatibility: "passed", validation: "passed", preparedAt: "2026-12-04T11:00:00.000Z",
};
const approval = (): ExactUpdateApproval => ({
  candidateId: candidate.candidateId, packageSha256: candidate.packageSha256,
  manifestSha256: candidate.manifestSha256, baselineVersion: "base-1",
  bindingSha256: updateApprovalBinding(candidate), approvedAt: "2026-12-04T11:30:00.000Z",
  expiresAt: "2026-12-04T13:00:00.000Z",
});
const backup: VerifiedPreUpdateBackup = {
  baselineVersion: "base-1", archiveSha256: "c".repeat(64), verified: true, createdAt: "2026-12-04T11:50:00.000Z",
};
function evaluate(overrides: Partial<Parameters<typeof evaluateUpdateReadiness>[0]> = {}) {
  return evaluateUpdateReadiness({ candidate, approval: approval(), backup, currentVersion: "base-1", isolation, now, ...overrides });
}

describe("exact owner-approved update readiness", () => {
  it("binds approval to the candidate package, manifest and baseline", () => {
    expect(updateApprovalBinding(candidate)).not.toBe(updateApprovalBinding({ ...candidate, packageSha256: "d".repeat(64) }));
    const changed = { ...candidate, packageSha256: "d".repeat(64), observedPackageSha256: "d".repeat(64) };
    const result = evaluate({ candidate: changed });
    expect(result.blockers).toContain("owner_approval_binding_mismatch");
    expect(result.blockers).toContain("trusted_activation_executor_not_installed");
    expect(result.activationAllowed).toBe(false);
    expect(evaluate({ candidate: { ...candidate, observedManifestSha256: "d".repeat(64) } }).blockers)
      .toContain("candidate_integrity_mismatch");
  });

  it("invalidates an expired, revoked or baseline-stale approval", () => {
    expect(evaluate({ approval: { ...approval(), expiresAt: "2026-12-04T11:59:00.000Z" } }).blockers)
      .toContain("owner_approval_expired_or_invalid");
    expect(evaluate({ approval: { ...approval(), revokedAt: "2026-12-04T11:55:00.000Z" } }).blockers)
      .toContain("owner_approval_revoked");
    expect(evaluate({ currentVersion: "base-2" }).blockers).toContain("baseline_changed");
  });

  it("fails closed when the trusted evaluation clock is invalid", () => {
    const result = evaluate({ now: new Date(Number.NaN) });
    expect(result.blockers).toContain("evaluation_clock_invalid");
    expect(result.blockers).toContain("candidate_timestamp_invalid");
    expect(result.blockers).toContain("owner_approval_expired_or_invalid");
    expect(result.activationAllowed).toBe(false);
  });

  it("rejects noncanonical or calendar-invalid approval and backup timestamps", () => {
    const result = evaluate({
      approval: { ...approval(), approvedAt: "2026-12-04", expiresAt: "2026-02-31T12:00:00.000Z" },
      backup: { ...backup, createdAt: "2026" },
    });
    expect(result.blockers).toContain("owner_approval_expired_or_invalid");
    expect(result.blockers).toContain("verified_pre_update_backup_missing");
    expect(result.activationAllowed).toBe(false);
  });

  it("requires a verified pre-update backup and every isolation guarantee", () => {
    const result = evaluate({ backup: { ...backup, verified: false }, isolation: { ...isolation, cpuLimited: false, networkDenied: false } });
    expect(result.blockers).toContain("verified_pre_update_backup_missing");
    expect(result.blockers).toContain("isolation_cpuLimited_unverified");
    expect(result.blockers).toContain("isolation_networkDenied_unverified");
  });

  it("never enables activation or candidate execution in this build", () => {
    const result = evaluate();
    expect(UPDATE_ACTIVATION_EXECUTOR_INSTALLED).toBe(false);
    expect(result).toMatchObject({ status: "blocked", activationAllowed: false, candidateExecutionEnabled: false });
    expect(result.blockers).toContain("trusted_activation_executor_not_installed");
  });
});
