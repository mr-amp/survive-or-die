# Windows candidate execution isolation design

## Current state

Candidate execution and update activation are disabled. `scripts/windows/inspect-self-mod-isolation.ps1` is a read-only prerequisite detector. It does not enable Windows features, create a VM, mount files or execute candidate code. A positive host report is not an isolation attestation.

Windows Sandbox is not sufficient for this project's resource contract: its documented configuration can disable networking, map folders read-only and set memory, but it does not expose a CPU quota or execution deadline. The proposed boundary is a disposable Hyper-V utility VM, with no network adapter and no writable host folder. See Microsoft's [Windows Sandbox configuration](https://learn.microsoft.com/en-us/windows/security/application-security/application-isolation/windows-sandbox/windows-sandbox-configure-using-wsb-file) and [Hyper-V installation requirements](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/get-started/install-hyper-v).

Hyper-V is not available on Windows Home. Windows 11 Pro, Enterprise and Education editions have Hyper-V support; firmware virtualization, SLAT-capable CPU, sufficient RAM and administrative setup are required. The guest Windows image and its licensing are not assumed to be available or free. Do not enable a feature, change firmware, download a guest image or alter the laptop without the owner's review.

## Owner-requested VM stop

`scripts/windows/stop-candidate-vm.ps1 -VmName <name>` is an explicit, stop-only operator control for a prepared VM. It requests a forced power-off, confirms the VM reaches `Off` within a bounded grace period, and removes only that VM's persisted deadline state after shutdown is confirmed. It does not start the VM or invoke the guest helper. If shutdown cannot be confirmed, the command fails and leaves the deadline record intact. The hosted harness mocks Hyper-V commands; actual owner interaction and Hyper-V behavior remain unverified.

## Host monitor concurrency

The stop-only deadline monitor takes a machine-wide named mutex keyed by the bounded VM name. A duplicate process fails closed before it queries or changes Hyper-V state. If the monitor process dies, Windows releases the mutex; a replacement can acquire it and must validate and resume the existing persisted deadline. This prevents concurrent monitor instances from racing, but does not install a restart service, bind the state to a trusted VM launch, authenticate the state file, or guarantee recovery after host shutdown.

Hosted run `48574690332` passed the separate-process mutex and deadline-resumption tests on Windows Server 2025. The test substitutes VM queries and stop commands; it did not start a Hyper-V VM and provides no evidence of actual host privilege isolation, task-scheduler restart, or reboot recovery.

## Required boundary before any runner can be enabled

The host-side trusted controller and policy must remain outside all candidate-writable media. Each run must use a fresh, disposable VM and fresh working disk. The guest starts from a known, owner-verified base image; a candidate cannot alter that image or the host controller.

| Resource or authority | Required enforcement |
|---|---|
| Candidate input | A content-addressed ISO mounted as the VM's sole DVD. ISO media is read-only to the guest. Confine the ISO file under the protected root, bound its size, and record its SHA-256 before any future runner may start the VM. Verify the archive and each file hash again inside the guest. |
| Filesystem | No host profile, checkout, database, logs, dashboard token, DPAPI file or arbitrary shared folder. Candidate writes only to a dedicated virtual result disk with a fixed maximum capacity. Destroy the per-run working disk after extracting bounded, hash-checked output. |
| Network | Create no VM network adapter and attach no virtual switch. Verify the adapter list is empty before boot and before launching the candidate. |
| Process creation | A trusted guest bootstrap starts the candidate as a standard, non-administrator account. It creates the process suspended, assigns it to a Windows Job Object with an active-process limit, kill-on-close and no breakaway, then resumes it. No shell is exposed to the host. |
| CPU | Set a fixed vCPU count and Hyper-V processor maximum before VM start. Verify the live VM settings match the signed run policy. |
| Memory | Use static startup memory, disable dynamic memory, and reject a VM whose configured or live memory differs from policy. |
| Disk | Attach exactly two VHDX files: a disposable `guest-work.vhdx` differencing child of a confined, parentless `guest-base.vhdx`, and a bounded standalone writable `candidate-output.vhdx`. Keep the ISO as the only DVD. Check all parent chains and host free space before creating either; refuse to run if configured disk capacity could exceed the remaining-space reserve. |
| Time | The host controller owns a monotonic deadline. On timeout it forcibly turns off the VM, waits for it to stop, and records the result as timed out. A guest timer alone is insufficient. |
| Credentials | Do not mount host credential stores or pass secrets to the guest. The guest gets no dashboard token, owner approval key, wallet material, cloud credential or DPAPI data. |
| Live state and controls | Do not mount the live app, SQLite database, backups, approval store, policy files or financial controls. The guest's bootstrap and policy are protected from candidate writes. |
| Recovery | Keep the prior known-good version and verified backup outside the guest. Treat an interrupted or ambiguous run as failed and discard its VM and writable disks. |

Windows Job Objects expose process-count, memory, CPU-time and kill-on-close limits. Hyper-V exposes virtual processor maximum, fixed memory and bounded virtual-disk controls. The trusted controller must apply and independently re-read these settings; merely writing a configuration file does not establish that they were enforced. Microsoft references: [Job Objects](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects), [Hyper-V processor limits](https://learn.microsoft.com/en-us/powershell/module/hyper-v/set-vmprocessor), and [Hyper-V memory limits](https://learn.microsoft.com/en-us/powershell/module/hyper-v/set-vm).

## Approval and update sequence

1. Prepare a candidate in the existing non-executing workspace. Bind its exact package SHA-256, manifest SHA-256, candidate ID and current baseline version.
2. Verify manifest contents, protected paths, package contents, compatibility and source baseline. Any byte or baseline change invalidates prior validation and approval.
3. Run only inside the disposable VM after all isolation checks pass. Record the signed policy digest, VM configuration, output hashes, exit status, resource limits and deadline result.
4. Require the authenticated owner to approve the exact candidate digest and baseline. Approval expires within 24 hours, is revoked on any digest/baseline change, and authorizes only this candidate.
5. Create and verify a pre-update encrypted backup of the current application state. Never prune the only verified recovery copy.
6. A trusted updater outside the candidate stages a versioned release, records an exclusive update lock and switches the active version only after revalidating the exact approval and backup.
7. Start the new version under the supervisor. Require bounded local health checks for the runtime, authenticated dashboard, SQLite integrity and configured Ollama endpoint. On timeout, crash or failed health check, restore the previous version and verify the restored state before reporting recovery.
8. Preserve an append-only update history. Do not let candidate code write to the updater, approval record, recovery image, or history.

The repository implements exact-candidate owner approval and a standalone Windows pre-update backup action that makes and cryptographically verifies a DPAPI-encrypted SQLite snapshot. The backup receipt is bound to the candidate and baseline and is kept outside scheduled retention. The helper is not yet called by an activation transaction. The VM runner, guest Job Object bootstrap, trusted attestation, approval activation executor, version switcher and automatic rollback are not shipped. `UPDATE_ACTIVATION_EXECUTOR_INSTALLED` is a constant `false`, and readiness always returns `activationAllowed: false`. These items must not be changed to `true` until the implementation and target-device adversarial acceptance both pass.

## Required physical acceptance

On the HP ProBook, verify Windows edition and license, firmware virtualization, Hyper-V feature and management module, free storage, RAM impact while Ollama is loaded, guest image provenance, VM resource settings, no network path, host-file non-access, process escape attempts, process/memory/time/disk limits, watchdog termination, crash/reboot recovery, exact approval expiry/revocation, backup restoration and automatic rollback. Candidate execution stays disabled until every check is independently reviewed and passes. A hosted Windows CI result cannot prove these laptop controls.

## Current read-only VM inspection

After a separately reviewed owner has prepared a stopped Hyper-V VM, run from an elevated PowerShell session:

```powershell
.\scripts\windows\inspect-candidate-vm.ps1 -VmName 'SOD-Candidate-<name>'
```

The inspector only reads VM settings, attached VHDX metadata and the mounted input ISO. It records whether the VM is stopped, generation 2, has no network adapters or checkpoints, uses static bounded memory, has a capped processor setting, keeps its configuration and attached media under `%USERPROFILE%\.automaton\isolation`, has exactly one bounded `candidate-input.iso` mounted read-only as DVD media, uses a `guest-work.vhdx` differencing child of a confined parentless `guest-base.vhdx`, and has a bounded standalone writable `candidate-output.vhdx`. The ISO digest is recorded for future trusted-runner binding. It writes a separate candidate-VM report that the authenticated dashboard reads alongside the general host-readiness report. An absent VM, inaccessible Hyper-V module, reparse-point path, unexpected media or disk, or failed measurement is reported as blocked.

This tool does not create or start a VM, set quotas, install a guest service, launch candidate code, verify the contents of a guest disk, enforce a wall-clock deadline, or produce an independent security attestation. The pure policy assessor and tests exercise fail-closed checks; they do not simulate an OS boundary. The report therefore always says candidate execution and update activation are disabled. Do not interpret passing host-configuration checks as candidate isolation acceptance.

## Stopped VM preparation

`scripts/windows/prepare-candidate-vm.ps1` now prepares a stopped Generation 2 VM from an owner-pinned, parentless guest VHDX and a candidate ISO. It copies and hashes both inputs under `%USERPROFILE%\.automaton\isolation`, applies restrictive host ACLs, checks capacity on the volume that will hold the artifacts, disables dynamic memory/checkpoints and guest integration services, removes and rechecks every virtual network adapter, mounts the candidate ISO as the sole DVD, attaches a differencing work disk and a fixed 1 GiB output disk, and records the resource settings. Its limits are fixed in the script and it rejects an existing VM or run directory rather than replacing it.

This is preparation only. The VM is never started, candidate code is never launched, and the report keeps both execution and activation disabled. A standalone guest-side helper now exists at `scripts/windows/isolation/JobObjectRunner.cs`: it starts a child suspended, applies process, memory, CPU and kill-on-close Job Object limits before resuming it, sanitizes the child environment and applies a guest-side timeout. It is not installed in or launched by the prepared VM, and does not prove host-controlled termination, network/filesystem/user-token/disk boundaries or a signed independent attestation. A hosted Windows smoke test covers environment scrubbing, exit status, configured limits and timeout termination; it does not independently prove child-process refusal or Hyper-V isolation. The helper still needs integration and adversarial target-device acceptance before a runner can be considered. The mock VM-preparation acceptance passed in hosted Windows run `47464047286`; it verifies provisioning decisions and fail-closed reporting but does not exercise Hyper-V itself or prove the VM boundary.

A stop-only host monitor is available at `scripts/windows/watch-candidate-vm-deadline.ps1`. It requires a VM that is already running, starts its host monotonic timer when the monitor begins, issues `Stop-VM -TurnOff` at the bounded deadline, verifies the VM reaches `Off`, and writes a report that keeps candidate execution and update activation disabled. Its Windows CI test mocks Hyper-V; it does not start a VM. The monitor is not bound to a trusted launch transaction and cannot survive its own termination or host shutdown, so this is not yet a host-authoritative execution deadline or proof of candidate isolation.

The monitor now persists its start tick and boot identity in the protected isolation root. A restarted process in the same Windows boot resumes the original deadline; mismatched or corrupt state forces the running VM off. CI simulates a failed stop followed by a monitor restart and tests corrupt-state shutdown. No automatic process restart is installed, and the monitor still does not survive host shutdown or bind its deadline to a trusted launch transaction.


## Authenticated watchdog state (Mission 35)

The stop-only monitor now keeps its random HMAC key in a DPAPI-protected file scoped to the current Windows owner account and protects the key and state file with explicit owner/SYSTEM ACLs. The HMAC covers the VM name, boot identity, monotonic start tick, original timestamp and timeout. On restart, the monitor authenticates the existing state before resuming; malformed, modified, legacy, cross-VM, cross-timeout or cross-boot records cause a fail-closed power-off request. The Windows hosted harness mocks Hyper-V and checks state authentication, key ACL protection, state mutation rejection, same-boot restart continuation, duplicate-monitor rejection and bounded stop behavior.

This is local at-rest integrity only. DPAPI/HMAC does not provide hardware-backed signing, resist a local administrator, detect deletion or rollback of a prior valid record, bind a deadline to a trusted VM launch, or recover supervision after host shutdown/reboot. With no state file, this monitor can establish a new deadline when invoked against an already-running VM. Missed-heartbeat handling and automatic watchdog installation are still absent. CI does not start a VM or execute candidate code. Candidate execution and update activation remain disabled.

Hosted run `48587648244` passed exact source commit `c3a9b5f9ccb7c5613cf096bca2df36ca334f9e6d`, including mocked same-boot restart continuation, authenticated deadline tamper rejection and the existing stop-only watchdog cases. This is hosted PowerShell verification only; the Hyper-V commands are mocked and the run provides no physical-host, reboot, trusted-launch, or isolation acceptance.


### Mission 36–37 candidate (unverified)

Format 3 includes the normalized original timestamp in the authenticated payload. Verification refuses missing keys rather than generating replacements. The watchdog supports opt-in strict recovery, uses a case-normalized mutex and a single monotonic deadline origin. Mission 37 requests a forced stop for unsafe or missing state storage, failed initial state creation and unexpected initial VM states other than Off. Mocked tests cover missing storage, a directory in place of the state file and a paused VM. These changes do not establish a trusted launch transaction or autonomous supervision; candidate execution and activation remain disabled. Hosted verification and physical acceptance are pending.

### Mission 38 candidate — bounded recovery supervisor

`recover-candidate-vm-deadline.ps1` provides explicit owner-invoked, stop-only recovery with a separate case-normalized supervisor mutex, strict existing-deadline enforcement, bounded retries and an Off-state confirmation. Exhaustion throws rather than claiming success. The mocked recovery harness is invoked by the existing deadline acceptance harness. This is not a background service, heartbeat detector, trusted launch transaction or independent enforcement mechanism; a hung watchdog call is not bounded by the retry count. No VM is started and candidate execution and activation remain disabled. Hosted verification pending.
