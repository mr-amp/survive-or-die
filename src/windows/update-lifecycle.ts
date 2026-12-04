import { createHash } from "node:crypto";
import type Database from "better-sqlite3";
import { getOwnerApprovalRequest, requestOwnerApproval, type OwnerApprovalRequest } from "../approvals/store.js";

export interface UpdateCandidateManifest {
  candidateId: string;
  packageSha256: string;
  observedPackageSha256: string;
  manifestSha256: string;
  observedManifestSha256: string;
  baselineVersion: string;
  compatibility: "passed" | "failed" | "not_run";
  validation: "passed" | "failed" | "not_run";
  preparedAt: string;
}

export interface ExactUpdateApproval {
  candidateId: string;
  packageSha256: string;
  manifestSha256: string;
  baselineVersion: string;
  bindingSha256: string;
  approvedAt: string;
  expiresAt: string;
  revokedAt?: string | null;
}

export interface VerifiedPreUpdateBackup {
  candidateId: string;
  baselineVersion: string;
  archiveSha256: string;
  verified: boolean;
  createdAt: string;
}

export interface IsolationAcceptance {
  hypervisorBoundary: boolean;
  candidateFilesystemRestricted: boolean;
  networkDenied: boolean;
  processCreationRestricted: boolean;
  cpuLimited: boolean;
  memoryLimited: boolean;
  diskLimited: boolean;
  executionTimeLimited: boolean;
  ownerCredentialsProtected: boolean;
  liveStateProtected: boolean;
  securityControlsProtected: boolean;
  independentlyValidated: boolean;
}

const SHA256 = /^[a-f0-9]{64}$/;
const CANDIDATE_ID = /^[0-9A-HJKMNP-TV-Z]{26}$/i;
const UTC_TIMESTAMP = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;
// No activation executor is shipped. A readiness decision can never execute candidate code.
export const UPDATE_ACTIVATION_EXECUTOR_INSTALLED = false;

const UPDATE_APPROVAL_REQUESTER = "windows-update-lifecycle";
const UPDATE_APPROVAL_ACTION = "activate_update";

function sha256(value: string): string {
  return createHash("sha256").update(value).digest("hex");
}

function parseUtcTimestamp(value: unknown): number {
  if (typeof value !== "string" || !UTC_TIMESTAMP.test(value)) return Number.NaN;
  const milliseconds = Date.parse(value);
  return Number.isFinite(milliseconds) && new Date(milliseconds).toISOString() === value ? milliseconds : Number.NaN;
}

export function updateApprovalBinding(candidate: Pick<UpdateCandidateManifest,
  "candidateId" | "packageSha256" | "manifestSha256" | "baselineVersion">): string {
  if (!CANDIDATE_ID.test(candidate.candidateId) || !SHA256.test(candidate.packageSha256) ||
      !SHA256.test(candidate.manifestSha256) || !candidate.baselineVersion || candidate.baselineVersion.length > 120) {
    throw new Error("Update candidate identity or digest is invalid.");
  }
  return sha256(JSON.stringify({
    action: "activate_update",
    candidateId: candidate.candidateId,
    packageSha256: candidate.packageSha256,
    manifestSha256: candidate.manifestSha256,
    baselineVersion: candidate.baselineVersion,
  }));
}

/**
 * Persist an owner-review request for one exact update candidate. This is an
 * audit/approval record only: no update executor consumes it and the request
 * does not grant the runtime permission to execute candidate code.
 */
export function requestExactUpdateApproval(
  db: Database.Database,
  candidate: UpdateCandidateManifest,
  currentVersion: string,
  now = new Date(),
): OwnerApprovalRequest {
  const nowMs = now.getTime();
  const preparedAt = parseUtcTimestamp(candidate.preparedAt);
  if (!Number.isFinite(nowMs) || !Number.isFinite(preparedAt) || preparedAt > nowMs ||
      candidate.packageSha256 !== candidate.observedPackageSha256 ||
      candidate.manifestSha256 !== candidate.observedManifestSha256 ||
      candidate.compatibility !== "passed" || candidate.validation !== "passed" ||
      candidate.baselineVersion !== currentVersion || candidate.baselineVersion.length > 120 || !candidate.baselineVersion) {
    throw new Error("Update candidate must be intact, validated, compatible and based on the current recorded baseline before owner review.");
  }
  // Also validates the canonical candidate ID and both digest formats.
  updateApprovalBinding(candidate);
  return requestOwnerApproval(db, {
    requesterId: UPDATE_APPROVAL_REQUESTER,
    requesterKind: "agent",
    scope: "software_change",
    actionName: UPDATE_APPROVAL_ACTION,
    actionParameters: {
      candidateId: candidate.candidateId,
      packageSha256: candidate.packageSha256,
      manifestSha256: candidate.manifestSha256,
      baselineVersion: candidate.baselineVersion,
    },
    description: "Review this exact update candidate. Approval is recorded for audit and does not enable execution or activation.",
    riskLevel: "dangerous",
    expiresInMs: 24 * 60 * 60_000,
  }, now);
}

/** Convert the generic durable owner-review record into update evidence only
 * after checking its action, scope, exact candidate parameters and decision. */
export function exactUpdateApprovalFromOwnerRecord(
  db: Database.Database,
  candidate: UpdateCandidateManifest,
  requestId: string,
): ExactUpdateApproval | null {
  const record = getOwnerApprovalRequest(db, requestId);
  if (!record || record.requesterId !== UPDATE_APPROVAL_REQUESTER || record.requesterKind !== "agent" ||
      record.scope !== "software_change" || record.actionName !== UPDATE_APPROVAL_ACTION ||
      record.estimatedCostCents !== null || record.riskLevel !== "dangerous" ||
      (record.status !== "approved" && record.status !== "revoked") || !record.reviewedBy ||
      record.reviewedBy === record.requesterId || !record.reviewedAt) return null;
  const parameters = record.actionParameters;
  const keys = Object.keys(parameters).sort();
  if (keys.join(",") !== "baselineVersion,candidateId,manifestSha256,packageSha256" ||
      parameters.candidateId !== candidate.candidateId || parameters.packageSha256 !== candidate.packageSha256 ||
      parameters.manifestSha256 !== candidate.manifestSha256 || parameters.baselineVersion !== candidate.baselineVersion) return null;
  let bindingSha256: string;
  try { bindingSha256 = updateApprovalBinding(candidate); } catch { return null; }
  return {
    candidateId: candidate.candidateId,
    packageSha256: candidate.packageSha256,
    manifestSha256: candidate.manifestSha256,
    baselineVersion: candidate.baselineVersion,
    bindingSha256,
    approvedAt: record.reviewedAt,
    expiresAt: record.expiresAt,
    revokedAt: record.status === "revoked" ? record.reviewedAt : null,
  };
}

export function evaluateUpdateReadiness(input: {
  candidate: UpdateCandidateManifest;
  approval: ExactUpdateApproval | null;
  backup: VerifiedPreUpdateBackup | null;
  currentVersion: string;
  isolation: IsolationAcceptance;
  now?: Date;
}): { status: "blocked"; activationAllowed: false; candidateExecutionEnabled: false; blockers: string[] } {
  const { candidate, approval, backup, currentVersion, isolation } = input;
  const now = input.now ?? new Date();
  const blockers: string[] = [];
  const nowMs = now instanceof Date ? now.getTime() : Number.NaN;
  if (!Number.isFinite(nowMs)) blockers.push("evaluation_clock_invalid");
  if (!CANDIDATE_ID.test(candidate.candidateId) || !SHA256.test(candidate.packageSha256) ||
      candidate.packageSha256 !== candidate.observedPackageSha256 || !SHA256.test(candidate.manifestSha256) ||
      candidate.manifestSha256 !== candidate.observedManifestSha256) {
    blockers.push("candidate_integrity_mismatch");
  }
  if (candidate.baselineVersion !== currentVersion) blockers.push("baseline_changed");
  if (candidate.compatibility !== "passed") blockers.push("compatibility_not_passed");
  if (candidate.validation !== "passed") blockers.push("candidate_validation_not_passed");
  const preparedAt = parseUtcTimestamp(candidate.preparedAt);
  if (!Number.isFinite(preparedAt) || !Number.isFinite(nowMs) || preparedAt > nowMs) blockers.push("candidate_timestamp_invalid");
  if (!approval) blockers.push("owner_approval_missing");
  else {
    let expectedBinding: string | null = null;
    try { expectedBinding = updateApprovalBinding(candidate); } catch { /* malformed candidates fail closed below */ }
    const expires = parseUtcTimestamp(approval.expiresAt);
    const approved = parseUtcTimestamp(approval.approvedAt);
    if (approval.candidateId !== candidate.candidateId || approval.packageSha256 !== candidate.packageSha256 ||
        approval.manifestSha256 !== candidate.manifestSha256 || approval.baselineVersion !== currentVersion ||
        approval.bindingSha256 !== expectedBinding) blockers.push("owner_approval_binding_mismatch");
    if (approval.revokedAt) blockers.push("owner_approval_revoked");
    if (!Number.isFinite(expires) || !Number.isFinite(nowMs) || expires <= nowMs || !Number.isFinite(approved) || approved > nowMs ||
        expires <= approved || expires - approved > 24 * 60 * 60_000 || approved < preparedAt) {
      blockers.push("owner_approval_expired_or_invalid");
    }
  }
  const backupCreatedAt = backup ? parseUtcTimestamp(backup.createdAt) : Number.NaN;
  const approvalTime = approval ? parseUtcTimestamp(approval.approvedAt) : Number.NaN;
  if (!backup || !backup.verified || backup.candidateId !== candidate.candidateId ||
      !SHA256.test(backup.archiveSha256) || backup.baselineVersion !== currentVersion ||
      !Number.isFinite(backupCreatedAt) || !Number.isFinite(nowMs) || backupCreatedAt > nowMs ||
      (Number.isFinite(approvalTime) && backupCreatedAt < approvalTime)) blockers.push("verified_pre_update_backup_missing");
  const isolationChecks: Array<keyof IsolationAcceptance> = [
    "hypervisorBoundary", "candidateFilesystemRestricted", "networkDenied", "processCreationRestricted",
    "cpuLimited", "memoryLimited", "diskLimited", "executionTimeLimited", "ownerCredentialsProtected",
    "liveStateProtected", "securityControlsProtected", "independentlyValidated",
  ];
  for (const check of isolationChecks) if (isolation[check] !== true) blockers.push(`isolation_${check}_unverified`);
  if (!UPDATE_ACTIVATION_EXECUTOR_INSTALLED) blockers.push("trusted_activation_executor_not_installed");
  return {
    status: "blocked",
    activationAllowed: false,
    candidateExecutionEnabled: false,
    blockers: [...new Set(blockers)],
  };
}
