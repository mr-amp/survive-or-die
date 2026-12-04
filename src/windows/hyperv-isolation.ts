import path from "node:path";

export interface HyperVIsolationObservation {
  vmName: string;
  vmState: string;
  generation: number;
  networkAdapterCount: number;
  dvdDriveCount: number;
  candidateInputIsoCount: number;
  candidateInputIsoConfined: boolean;
  candidateInputIsoBytes: number;
  candidateInputIsoSha256: string;
  guestServiceInterfaceEnabled: boolean;
  keyValuePairExchangeEnabled: boolean;
  attachedDiskCount: number;
  guestWorkingDiskCount: number;
  candidateOutputDiskCount: number;
  candidateOutputReadOnly: boolean;
  guestWorkingParentConfined: boolean;
  guestWorkingDiskType: string;
  guestBaseImageBytes: number;
  candidateOutputHasParent: boolean;
  dynamicMemoryEnabled: boolean;
  startupMemoryBytes: number;
  maximumMemoryBytes: number;
  processorCount: number;
  maximumCpuPercent: number;
  checkpointCount: number;
  hostFreeBytes: number;
  totalVirtualDiskMaximumBytes: number;
  protectedRoot: string;
  vmConfigurationPath: string;
  baseImagePath: string;
  candidateMediaPath: string;
  outputDiskPath: string;
  guestImageExpectedSha256: string;
  guestImageObservedSha256: string;
  guestBootstrapExpectedSha256: string;
  guestBootstrapObservedSha256: string;
  candidateInputReadOnly: boolean;
  candidateInputSha256: string;
  candidateOutputMaximumBytes: number;
  guestDiskQuotaBytes: number;
  guestJobObjectEnforced: boolean;
  guestActiveProcessLimit: number;
  guestProcessMemoryLimitBytes: number;
  guestJobMemoryLimitBytes: number;
  guestCpuRateControl: boolean;
  guestKillOnJobClose: boolean;
  guestBreakawayDisabled: boolean;
  hostDeadlineEnforced: boolean;
  hostDeadlineSeconds: number;
  noOwnerCredentialsMounted: boolean;
  noLiveStateMounted: boolean;
  /** Untrusted report metadata only; a hash does not prove reviewer identity or signature validity. */
  independentValidationSha256: string | null;
}

export interface HyperVIsolationAssessment {
  format: 1;
  status: "blocked";
  hostConfigurationChecks: Array<{ check: string; passed: boolean }>;
  blockers: string[];
  candidateExecutionEnabled: false;
  activationEnabled: false;
}

const HASH = /^[a-f0-9]{64}$/;
const MIN_HOST_RESERVE_BYTES = 2 * 1024 ** 3;
const MAX_RUN_SECONDS = 30 * 60;
const MAX_OUTPUT_BYTES = 1024 ** 3;
const MAX_GUEST_DISK_BYTES = 16 * 1024 ** 3;
const MAX_GUEST_MEMORY_BYTES = 8 * 1024 ** 3;

function isWithin(root: string, candidate: string): boolean {
  const absoluteRoot = path.resolve(root);
  const absoluteCandidate = path.resolve(candidate);
  const relative = path.relative(absoluteRoot, absoluteCandidate);
  return relative !== "" && relative !== ".." && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative);
}

/**
 * Checks measured host/guest policy facts, but deliberately never attests that
 * the isolation boundary is independently validated or enables execution.
 * Hyper-V and guest observations must come from a trusted Windows controller;
 * this pure function is also used by tests and diagnostics.
 */
export function assessHyperVIsolation(observation: HyperVIsolationObservation): HyperVIsolationAssessment {
  const checks: Array<{ check: string; passed: boolean }> = [];
  const add = (check: string, passed: boolean) => checks.push({ check, passed: passed === true });
  const blockers: string[] = [];

  add("vm_stopped_during_inspection", observation.vmState === "Off");
  add("generation_2", observation.generation === 2);
  add("no_virtual_network_adapters", observation.networkAdapterCount === 0);
  add("single_read_only_candidate_iso_attached", observation.dvdDriveCount === 1 && observation.candidateInputIsoCount === 1 &&
    observation.candidateInputIsoConfined === true && Number.isSafeInteger(observation.candidateInputIsoBytes) &&
    observation.candidateInputIsoBytes > 0 && observation.candidateInputIsoBytes <= 1024 ** 3 &&
    HASH.test(observation.candidateInputIsoSha256));
  add("guest_service_interface_disabled", observation.guestServiceInterfaceEnabled === false);
  add("key_value_pair_exchange_disabled", observation.keyValuePairExchangeEnabled === false);
  add("exact_guest_work_and_output_disk_set", observation.attachedDiskCount === 2 && observation.guestWorkingDiskCount === 1 && observation.candidateOutputDiskCount === 1);
  add("guest_work_parent_confined_and_output_unparented", observation.guestWorkingParentConfined === true &&
    observation.guestWorkingDiskType === "Differencing" && Number.isSafeInteger(observation.guestBaseImageBytes) &&
    observation.guestBaseImageBytes > 0 && observation.guestBaseImageBytes <= MAX_GUEST_DISK_BYTES && observation.candidateOutputHasParent === false);
  add("candidate_output_disk_writable", observation.candidateOutputReadOnly === false);
  add("dynamic_memory_disabled", observation.dynamicMemoryEnabled === false);
  add("static_memory_within_limit", Number.isSafeInteger(observation.startupMemoryBytes) &&
    observation.startupMemoryBytes >= 1024 ** 3 && observation.startupMemoryBytes <= MAX_GUEST_MEMORY_BYTES &&
    observation.maximumMemoryBytes === observation.startupMemoryBytes);
  add("cpu_count_and_hyperv_cap_within_limit", Number.isInteger(observation.processorCount) &&
    observation.processorCount >= 1 && observation.processorCount <= 4 &&
    Number.isFinite(observation.maximumCpuPercent) && observation.maximumCpuPercent > 0 && observation.maximumCpuPercent <= 50);
  add("no_saved_checkpoints", observation.checkpointCount === 0);
  add("host_disk_reserve", Number.isSafeInteger(observation.hostFreeBytes) && observation.hostFreeBytes >= MIN_HOST_RESERVE_BYTES);
  add("virtual_disk_capacity_fits_host_reserve", Number.isSafeInteger(observation.totalVirtualDiskMaximumBytes) &&
    observation.totalVirtualDiskMaximumBytes > 0 && observation.totalVirtualDiskMaximumBytes <= MAX_GUEST_DISK_BYTES &&
    Number.isSafeInteger(observation.hostFreeBytes) && observation.hostFreeBytes - observation.totalVirtualDiskMaximumBytes >= MIN_HOST_RESERVE_BYTES);
  add("candidate_image_hashes_match", HASH.test(observation.guestImageExpectedSha256) &&
    observation.guestImageExpectedSha256 === observation.guestImageObservedSha256 &&
    HASH.test(observation.guestBootstrapExpectedSha256) &&
    observation.guestBootstrapExpectedSha256 === observation.guestBootstrapObservedSha256);
  add("candidate_input_read_only_and_hashed", observation.candidateInputReadOnly === true && HASH.test(observation.candidateInputSha256));
  add("bounded_result_disk_and_guest_quota", Number.isSafeInteger(observation.candidateOutputMaximumBytes) &&
    observation.candidateOutputMaximumBytes > 0 && observation.candidateOutputMaximumBytes <= MAX_OUTPUT_BYTES &&
    Number.isSafeInteger(observation.guestDiskQuotaBytes) && observation.guestDiskQuotaBytes > 0 &&
    observation.guestDiskQuotaBytes <= MAX_GUEST_DISK_BYTES);
  add("guest_job_object_process_memory_cpu_and_termination_limits", observation.guestJobObjectEnforced === true &&
    Number.isInteger(observation.guestActiveProcessLimit) && observation.guestActiveProcessLimit > 0 && observation.guestActiveProcessLimit <= 32 &&
    Number.isSafeInteger(observation.guestProcessMemoryLimitBytes) && observation.guestProcessMemoryLimitBytes > 0 &&
    Number.isSafeInteger(observation.guestJobMemoryLimitBytes) && observation.guestJobMemoryLimitBytes >= observation.guestProcessMemoryLimitBytes &&
    observation.guestJobMemoryLimitBytes <= observation.startupMemoryBytes && observation.guestCpuRateControl === true &&
    observation.guestKillOnJobClose === true && observation.guestBreakawayDisabled === true);
  add("host_enforced_wall_clock_deadline", observation.hostDeadlineEnforced === true &&
    Number.isInteger(observation.hostDeadlineSeconds) && observation.hostDeadlineSeconds > 0 &&
    observation.hostDeadlineSeconds <= MAX_RUN_SECONDS);
  add("owner_credentials_and_live_state_absent", observation.noOwnerCredentialsMounted === true && observation.noLiveStateMounted === true);
  add("all_vm_artifacts_confined_to_protected_root", Boolean(observation.protectedRoot) &&
    [observation.vmConfigurationPath, observation.baseImagePath, observation.candidateMediaPath, observation.outputDiskPath]
      .every((file) => typeof file === "string" && isWithin(observation.protectedRoot, file)));
  // A digest alone is not a signed, independently verified attestation. Keep
  // this check failed until a trusted verifier with a pinned reviewer key is
  // implemented and exercised; report-provided text must never satisfy it.
  add("independent_validation_cryptographically_verified", false);

  for (const check of checks) if (!check.passed) blockers.push(check.check);
  blockers.push("trusted_candidate_runner_not_installed");
  blockers.push("independent_isolation_attestation_not_cryptographically_verified");

  return {
    format: 1,
    status: "blocked",
    hostConfigurationChecks: checks,
    blockers: [...new Set(blockers)],
    candidateExecutionEnabled: false,
    activationEnabled: false,
  };
}

export function isWithinProtectedIsolationRoot(root: string, candidate: string): boolean {
  return isWithin(root, candidate);
}
