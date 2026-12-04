import path from "node:path";
import { describe, expect, it } from "vitest";
import { assessHyperVIsolation, isWithinProtectedIsolationRoot, type HyperVIsolationObservation } from "../windows/hyperv-isolation.js";

const root = path.resolve("/tmp/sod-isolation");
const observation: HyperVIsolationObservation = {
  vmName: "sod-candidate-fixture",
  vmState: "Off",
  generation: 2,
  networkAdapterCount: 0,
  dvdDriveCount: 1,
  candidateInputIsoCount: 1,
  candidateInputIsoConfined: true,
  candidateInputIsoBytes: 1024,
  candidateInputIsoSha256: "c".repeat(64),
  guestServiceInterfaceEnabled: false,
  keyValuePairExchangeEnabled: false,
  attachedDiskCount: 2,
  guestWorkingDiskCount: 1,
  candidateOutputDiskCount: 1,
  candidateOutputReadOnly: false,
  guestWorkingParentConfined: true,
  guestWorkingDiskType: "Differencing",
  guestBaseImageBytes: 2 * 1024 ** 3,
  candidateOutputHasParent: false,
  dynamicMemoryEnabled: false,
  startupMemoryBytes: 4 * 1024 ** 3,
  maximumMemoryBytes: 4 * 1024 ** 3,
  processorCount: 2,
  maximumCpuPercent: 35,
  checkpointCount: 0,
  hostFreeBytes: 10 * 1024 ** 3,
  totalVirtualDiskMaximumBytes: 6 * 1024 ** 3,
  protectedRoot: root,
  vmConfigurationPath: path.join(root, "runs", "fixture", "vm"),
  baseImagePath: path.join(root, "images", "guest.vhdx"),
  candidateMediaPath: path.join(root, "runs", "fixture", "candidate-input.iso"),
  outputDiskPath: path.join(root, "runs", "fixture", "output.vhdx"),
  guestImageExpectedSha256: "a".repeat(64),
  guestImageObservedSha256: "a".repeat(64),
  guestBootstrapExpectedSha256: "b".repeat(64),
  guestBootstrapObservedSha256: "b".repeat(64),
  candidateInputReadOnly: true,
  candidateInputSha256: "c".repeat(64),
  candidateOutputMaximumBytes: 256 * 1024 ** 2,
  guestDiskQuotaBytes: 8 * 1024 ** 3,
  guestJobObjectEnforced: true,
  guestActiveProcessLimit: 16,
  guestProcessMemoryLimitBytes: 512 * 1024 ** 2,
  guestJobMemoryLimitBytes: 3 * 1024 ** 3,
  guestCpuRateControl: true,
  guestKillOnJobClose: true,
  guestBreakawayDisabled: true,
  hostDeadlineEnforced: true,
  hostDeadlineSeconds: 900,
  noOwnerCredentialsMounted: true,
  noLiveStateMounted: true,
  independentValidationSha256: "d".repeat(64),
};

describe("Hyper-V candidate isolation assessment", () => {
  it("checks the measured resource, media, network and guest job limits", () => {
    const assessment = assessHyperVIsolation(observation);
    expect(assessment.status).toBe("blocked");
    expect(assessment.hostConfigurationChecks.filter((check) => check.check !== "independent_validation_cryptographically_verified")
      .every((check) => check.passed)).toBe(true);
    expect(assessment.hostConfigurationChecks.find((check) => check.check === "independent_validation_cryptographically_verified")?.passed).toBe(false);
    expect(assessment.blockers).toContain("trusted_candidate_runner_not_installed");
    expect(assessment.blockers).toContain("independent_isolation_attestation_not_cryptographically_verified");
    expect(assessment.candidateExecutionEnabled).toBe(false);
    expect(assessment.activationEnabled).toBe(false);
  });

  it("does not treat a report-supplied digest as cryptographic independent validation", () => {
    for (const digest of ["d".repeat(64), null]) {
      const assessment = assessHyperVIsolation({ ...observation, independentValidationSha256: digest });
      expect(assessment.hostConfigurationChecks.find((check) => check.check === "independent_validation_cryptographically_verified")?.passed).toBe(false);
      expect(assessment.blockers).toContain("independent_validation_cryptographically_verified");
      expect(assessment.candidateExecutionEnabled).toBe(false);
      expect(assessment.activationEnabled).toBe(false);
    }
  });

  it("blocks any missing or over-limit enforcement control", () => {
    const result = assessHyperVIsolation({
      ...observation,
      networkAdapterCount: 1,
      dynamicMemoryEnabled: true,
      maximumCpuPercent: 75,
      guestJobObjectEnforced: false,
      guestKillOnJobClose: false,
      guestBreakawayDisabled: false,
      hostDeadlineEnforced: false,
      candidateInputReadOnly: false,
      guestDiskQuotaBytes: 32 * 1024 ** 3,
      hostFreeBytes: 1024 ** 3,
    });
    expect(result.hostConfigurationChecks.filter((check) => !check.passed).map((check) => check.check)).toEqual(expect.arrayContaining([
      "no_virtual_network_adapters",
      "dynamic_memory_disabled",
      "cpu_count_and_hyperv_cap_within_limit",
      "candidate_input_read_only_and_hashed",
      "bounded_result_disk_and_guest_quota",
      "virtual_disk_capacity_fits_host_reserve",
      "guest_job_object_process_memory_cpu_and_termination_limits",
      "host_enforced_wall_clock_deadline",
      "host_disk_reserve",
    ]));
    expect(result.candidateExecutionEnabled).toBe(false);
  });

  it("blocks host guest channels, extra media/disks and unsafe guest disk parentage", () => {
    const result = assessHyperVIsolation({
      ...observation,
      dvdDriveCount: 2,
      guestServiceInterfaceEnabled: true,
      keyValuePairExchangeEnabled: true,
      attachedDiskCount: 3,
      candidateInputIsoCount: 2,
      candidateInputIsoConfined: false,
      guestWorkingParentConfined: false,
      candidateOutputReadOnly: true,
    });
    const failed = result.hostConfigurationChecks.filter((check) => !check.passed).map((check) => check.check);
    expect(failed).toEqual(expect.arrayContaining([
      "single_read_only_candidate_iso_attached",
      "guest_service_interface_disabled",
      "key_value_pair_exchange_disabled",
      "exact_guest_work_and_output_disk_set",
      "guest_work_parent_confined_and_output_unparented",
      "candidate_output_disk_writable",
    ]));
    expect(result.candidateExecutionEnabled).toBe(false);
    expect(result.activationEnabled).toBe(false);
  });

  it("requires a bounded differencing workspace and parentless base image", () => {
    const result = assessHyperVIsolation({
      ...observation,
      guestWorkingDiskType: "Dynamic",
      guestBaseImageBytes: 17 * 1024 ** 3,
    });
    expect(result.hostConfigurationChecks.find((check) => check.check === "guest_work_parent_confined_and_output_unparented")?.passed).toBe(false);
    expect(result.candidateExecutionEnabled).toBe(false);
  });

  it("rejects modified guest images, mounted live state and path traversal", () => {
    const result = assessHyperVIsolation({
      ...observation,
      guestBootstrapObservedSha256: "e".repeat(64),
      noLiveStateMounted: false,
      outputDiskPath: path.resolve(root, "..", "live", "state.db"),
    });
    expect(result.hostConfigurationChecks.find((check) => check.check === "candidate_image_hashes_match")?.passed).toBe(false);
    expect(result.hostConfigurationChecks.find((check) => check.check === "owner_credentials_and_live_state_absent")?.passed).toBe(false);
    expect(result.hostConfigurationChecks.find((check) => check.check === "all_vm_artifacts_confined_to_protected_root")?.passed).toBe(false);
    expect(isWithinProtectedIsolationRoot(root, path.join(root, "runs", "fixture", "output.vhdx"))).toBe(true);
    expect(isWithinProtectedIsolationRoot(root, path.resolve(root, "..", "live", "state.db"))).toBe(false);
  });
});
