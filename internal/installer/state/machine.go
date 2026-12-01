// =============================================================================
// NFTBan v1.73 - Installer State Machine
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-state-machine"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Install state enum, phase enum, exit codes, resume logic"
// meta:inventory.files="internal/installer/state/machine.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package state

// ═════════════════════════════════════════════════════════════════════════════════
// OWNER RULING (v1.230.0) — DEFERRED_RUNTIME MAY REACH COMMITTED, BUT NEVER PROVES IT
// ═════════════════════════════════════════════════════════════════════════════════
// ⛔ `DEFERRED_RUNTIME == success` IS INCORRECT AND MUST NOT BE SIMPLIFIED INTO THAT.
// `DEFERRED_RUNTIME` is a PERMITTED INTERMEDIATE DISPOSITION, never a proof of
// successful runtime application. It is one input to the COMMITTED decision; it is
// never the decision.
//
// THE MODEL THIS PACKAGE PARTICIPATES IN — all four lines are load-bearing:
//
//	COMPLETE                         -> eligible for COMMITTED
//	DEFERRED_RUNTIME                 -> eligible for COMMITTED **ONLY** when the
//	                                    deferral is explicitly EXPECTED **AND** the
//	                                    post-start convergence contract proves the
//	                                    runtime converged
//	REFUSED / NOT_EXECUTED / FAILED
//	  / unknown                      -> NEVER COMMITTED
//
// ⛔ THE TWO OPPOSITE MISTAKES, AND WHY NEITHER EDIT IS SAFE:
//
//  1. Collapsing DEFERRED_RUNTIME into a hard failure re-introduces v1.229.12
//     P12-A01 — escalating an EXPECTED pre-daemon deferral into a fatal outcome —
//     on every single upgrade. The upgrade flow has a legitimate pre-daemon phase
//     where module application is intentionally deferred
//     (switchop.Rebuild ContinueDeferred; validate.assertPostUpdateConvergence's
//     DEFERRED arm). DO NOT make the deferral an unconditional failure.
//
//  2. Collapsing DEFERRED_RUNTIME into success is the failure this ruling exists to
//     forbid. A deferral asserts that the module projection did NOT happen yet.
//
// ⛔ WHY ALLOWING (1) IS SAFE — THE EVIDENCE IS NOT THE REBUILD'S OWN OUTPUT.
// The effective convergence generation is INDEPENDENT of anything the rebuild
// reports about itself. /run/nftban-writers/convergence-generation advances only via
// nftban_plan_txn_commit (cli/lib/nftban/lib/module_authority.sh, documented there
// as "THE ONLY PLACE THE GENERATION EVER ADVANCES"), and cli/lib/nftban/cli/
// cmd_firewall.sh structurally refuses to reach that commit from any disposition
// other than COMPLETE. So the final success evidence is a fact the rebuild CANNOT
// FABRICATE, read before/after by switchop.VerifyPostUpdateConvergence.
//
//	A COMPONENT'S OWN SUCCESS CLAIM IS NOT VERIFICATION OF THAT CLAIM.
//
// WHERE EACH LINE IS ENFORCED (verify before editing — these are the real consumers):
//   - disposition -> policy:  switchop.(*RebuildResult).Continuation
//     (internal/installer/switchop/rebuildresult.go) — unknown dispositions Abort.
//   - deferral -> verdict:    switchop.VerifyPostUpdateConvergence
//     (internal/installer/switchop/convergence.go) — ApplyDeferred can only ever
//     produce ConvergenceDeferred, NEVER ConvergenceVerified.
//   - verdict -> COMMITTED:   validate.assertPostUpdateConvergence
//     (internal/installer/validate/assertions.go) via validate.AllPassed, which is
//     the sole gate on the StateCommitted transitions in cmd/nftban-installer/
//     phases.go (phaseValidate).
//   - REFUSED / NOT_EXECUTED: stateForRebuildError (cmd/nftban-installer/phases.go)
//     terminates at StateRebuildRefusedBusy / StateRebuildNotExecuted, both of which
//     end the run before phaseValidate and therefore can never reach StateCommitted.
//
// Pinned by TestRuling_DeferredRuntimeNeverProvesSuccess (machine_test.go), the
// Ruling-1 arms in internal/installer/switchop/convergence_v1230_test.go, and the
// end-to-end TestRuling_DeferredRuntimeReachesCommittedButRecordsDeferred
// (cmd/nftban-installer/convergence_contract_v1230_test.go).
// ═════════════════════════════════════════════════════════════════════════════════

// InstallState represents the current state of the installation process.
type InstallState string

const (
	StateFilesInstalled   InstallState = "FILES_INSTALLED"
	StateDetectComplete   InstallState = "DETECT_COMPLETE"
	StatePrepareComplete  InstallState = "PREPARE_COMPLETE"
	StateSwitchComplete   InstallState = "SWITCH_COMPLETE"
	StateServicesComplete InstallState = "SERVICES_COMPLETE"
	// StateCommitted is the ONLY install-class state that means "this transaction
	// succeeded". ⛔ See the OWNER RULING at the top of this file before making any
	// rebuild disposition — DEFERRED_RUNTIME above all — sufficient for it.
	StateCommitted InstallState = "COMMITTED"

	// StateAppliedUnverified — v1.232.2 TRANSACTION-TRUTH. The requested mutation
	// completed, the rebuild returned successfully and the validator passed, and
	// the resulting kernel state is operationally healthy — BUT this transaction
	// did NOT establish the post-update convergence proof, so it is NOT COMMITTED.
	//
	//	COMMITTED          = mutation completed + THIS transaction's convergence certified
	//	APPLIED_UNVERIFIED = mutation completed + resulting state validated
	//	                     + convergence NOT certified by this transaction
	//
	// ⛔ WHY IT EXISTS. runUpdateApply is a thin sequencer that by design owns
	// neither rendering nor authority ("config rendering: all owned by
	// firewall_rebuild; PR-18 owns NONE of them"), so it can never establish the
	// projection_generated leg — that render lives in phasePrepare. It previously
	// reached StateCommitted anyway, on the weaker predicate
	// "preflight + rebuild + validator passed", leaving CONVERGENCE_VERIFIED EMPTY.
	// Measured on production srv3 2026-09-21: INSTALL_STATE=COMMITTED with an empty
	// verdict and only 3 phases run. That is an authoritative success state asserted
	// without the evidence it represents.
	//
	// ⛔ A HEALTH CHECK IS NOT A SUBSTITUTE. The validator reports KERNEL HEALTH,
	// which can be true from a PREVIOUS transaction. projection_generated asks
	// whether the projection was rendered IN THIS RUN — a question no post-hoc
	// health check can answer.
	StateAppliedUnverified InstallState = "APPLIED_UNVERIFIED"
	StateDegraded          InstallState = "DEGRADED"
	StateFailedSSH         InstallState = "FAILED_SSH_UNKNOWN"
	StateFailedAbort       InstallState = "FAILED_AUTHORITY_ABORT"
	StateFailedRender      InstallState = "FAILED_RENDER"
	StateFailedRebuild     InstallState = "FAILED_REBUILD"
	StateFailedNoFirewall  InstallState = "FAILED_NO_FIREWALL"
	StateFailedTakeover    InstallState = "FAILED_TAKEOVER"

	// ═════════════════════════════════════════════════════════════════════
	// v1.230.0 Gate 6R — DEFERRED REBUILD TERMINALS (NOT failures)
	// ═════════════════════════════════════════════════════════════════════
	// ⛔ NEITHER OF THESE MAY EVER BE COLLAPSED INTO StateFailedRebuild.
	// FAILED_REBUILD asserts that a rebuild EXECUTED and failed. Both states
	// below assert the opposite: no rebuild executed, so the firewall was not
	// modified and existing enforcement is unchanged. On dns1 the first of
	// these was reported as FAILED_REBUILD on a host whose enforcement had
	// never been touched.
	//
	// ⛔ AND NEITHER IS COMMITTED. Enforcement still being in force is NOT a
	// completed transaction — the convergence is owed and a retry is required.
	//     PROTECTED != TRANSACTION COMPLETE.
	//
	// Both are terminal, both are NOT failures (refusal is a correct outcome,
	// the same discipline as StateRestoreRefused), and both resume at
	// PhaseSwitch so --repair re-runs the rebuild that never ran.

	// StateRebuildRefusedBusy — every rebuild attempt inside the installer's
	// deadline was REFUSED because another nft operation held the convergence
	// lock. Established from the shell's REFUSED result contract, never from
	// stderr text and never from an exit code.
	StateRebuildRefusedBusy InstallState = "REBUILD_REFUSED_BUSY"

	// StateRebuildNotExecuted — no result contract AND no execution witness.
	// The root-cause guard for a missing record: "no record" means one of two
	// opposite things, and this state is the one where execution was NOT
	// established. When the witness DOES prove execution, a missing record
	// stays FAILED_REBUILD and stays fatal.
	StateRebuildNotExecuted InstallState = "REBUILD_NOT_EXECUTED"

	// StateFailedPreflightDiskSpace (V125 R-5) is the terminal failure
	// produced when the disk-space preflight at the end of phaseDetect
	// determines that the state-dir's filesystem has insufficient free
	// space to proceed safely (default threshold 500 MB; operator-tunable
	// via NFTBAN_MIN_DISK_FREE_MB). Refusing here is strictly safer than
	// proceeding into phasePrepare's dnf/apt installs + file writes,
	// which would ENOSPC mid-install and leave the host in an
	// inconsistent state.
	//
	// IsApplyTerminal=true (an apply was attempted and a definitive
	// outcome was reached). IsFailed=true (apply did not succeed).
	// ExitCode falls through to ExitFailed via the default branch,
	// matching the pattern of the other StateFailed* values.
	// ResumePhase falls through to PhaseDetect via the default branch —
	// after the operator frees disk space, --repair re-runs from
	// detection (which includes the preflight, so a still-low-disk
	// host correctly re-refuses).
	StateFailedPreflightDiskSpace InstallState = "FAILED_PREFLIGHT_DISK_SPACE"

	// StateFailedConfigInvalid (v1.235 K2/K2-c, owner 2026-10-08) is the terminal failure of a
	// run whose master switch NFTBAN_ENABLED is INVALID or UNKNOWN (services.conf present but
	// unreadable). It is a CONFIGURATION failure, not a statement about protection: nothing
	// switch-dependent was changed, so the firewall that was running before is still running
	// (the protection verdict comes from the kernel, never from this state). The package
	// pre-install check normally stops such a transaction before any change; this state covers
	// a switch that became unusable after that check. ExitCode = ExitFailed (2), as for every
	// other failure; the package scripts read THIS state and fail the package transaction.
	// ResumePhase falls through to PhaseDetect: after the value is fixed, --repair re-runs it all.
	StateFailedConfigInvalid InstallState = "FAILED_CONFIG_INVALID"

	// StateUninstallPlanning is the terminal state for v1.100 PR-22's
	// detect + dry-run plan orchestrator. The planner reaches this
	// state after classifying current authority, probing the optional
	// prior-authority record, and rendering the release plan — without
	// invoking any mutation phase. Later v1.100 PRs (PR-23/25) add the
	// mutation-carrying uninstall states; PR-22 deliberately ships only
	// the planning state so the scope-boundary block in plan output
	// remains literally true: no phase beyond Planning exists yet.
	StateUninstallPlanning InstallState = "UNINSTALL_PLANNING"

	// StateUninstallReleased is the terminal success state for v1.100
	// PR-23's uninstall mutation (authority release core). Reached
	// after:
	//   - kernel nftban tables flushed + deleted
	//   - nftband.service stopped, disabled, masked
	//   - end-state validation passed (no nftban authority remaining)
	//   - emergency SSH table cleanly removed
	//
	// IsApplyTerminal() returns true for this state so downstream
	// lifecycle consumers see it as a completed apply outcome.
	// ExitCode() maps to ExitCommitted (0) — the operator asked for
	// uninstall and got it. However, the uninstall-history
	// representation is intentionally SKIPPED for this state in PR-23
	// (Option A locked 2026-04-20): update-history.json cannot
	// truthfully represent uninstall success under its install-centric
	// schema, and the separate-schema work is explicitly deferred to a
	// later PR. writeHistory is gated on cfg.mode != "uninstall" in
	// main.go, so this state does NOT produce a history entry.
	StateUninstallReleased InstallState = "UNINSTALL_RELEASED"

	// StateUninstallFailedRelease is the terminal failure state for
	// PR-23 when mutation started but did not complete cleanly. The
	// emergency SSH table may still be present (over-permissive SSH
	// is the deliberate fallback — losing SSH on a failure is a worse
	// outcome than a temporary permissive rule). Operator must
	// investigate kernel + service state and either retry or manually
	// resolve. IsApplyTerminal() returns true; ExitCode() maps to
	// ExitFailed (2).
	StateUninstallFailedRelease InstallState = "UNINSTALL_FAILED_RELEASE"

	// PR-24 authority restoration policy-engine states.
	//
	// These are produced ONLY by the pure decision engine in
	// internal/installer/restore. The engine performs no kernel,
	// service, or filesystem mutation; these states therefore represent
	// a policy outcome, not an apply outcome.
	//
	// StateRestoreRefused is the terminal state produced when the
	// lattice returns REFUSE. It is terminal, NOT failed (refusal is
	// not failure — it is a correct policy outcome), and deliberately
	// excluded from IsApplyTerminal so it does not flow through
	// update-history.json under the install-centric schema. ExitCode()
	// returns ExitRefused (5).
	StateRestoreRefused InstallState = "RESTORE_REFUSED"

	// StateRestoreIntentRequired is the terminal state produced when
	// the lattice returns REQUIRE_EXPLICIT_INTENT. Same discipline as
	// StateRestoreRefused: terminal, not failed, not apply-terminal,
	// not recorded in history. ExitCode() returns ExitIntentRequired
	// (6), distinct from refusal so operators and automation can tell
	// "engine said no" from "engine needs you to clarify".
	StateRestoreIntentRequired InstallState = "RESTORE_INTENT_REQUIRED"

	// StateRestoreDecided is the NON-TERMINAL policy-handoff marker
	// produced when the lattice returns PROCEED. Locked semantics per
	// contract seed §7 (merged as PR #493):
	//
	//   1. Policy-only: records that the decision engine said PROCEED.
	//   2. Non-terminal for apply semantics: IsApplyTerminal() and
	//      IsTerminal() both return false.
	//   3. Excluded from update-history.json: Option A discipline
	//      continues; main.go already gates history on cfg.mode !=
	//      "uninstall" AND state.IsApplyTerminal(). This state will
	//      eventually gain its own mode-guard if --mode=restore ever
	//      writes history; for now, IsApplyTerminal=false closes the
	//      write path defensively.
	//   4. Not evidence that restoration happened: no kernel, service,
	//      or filesystem change is implied. PR-25+ execution would
	//      change state further; in PR-24, PROCEED is a handoff
	//      outcome only.
	//
	// ExitCode() returns ExitCommitted (0) — the operator got the
	// decision they asked for, and the process exit code reflects
	// decision success, not execution success.
	StateRestoreDecided InstallState = "RESTORE_DECIDED"

	// =====================================================================
	// PR-25 (v1.100) restore EXECUTION terminals — contract §22
	// =====================================================================
	// These four states describe the outcome of a PR-25 restore execution
	// run AFTER PR-24 returned PROCEED. They are intentionally NEW
	// constants distinct from StateRestoreDecided (contract §19.2 layer
	// 1) so consumers cannot accidentally use sf.State == RestoreDecided
	// to infer that execution occurred.
	//
	// IsRestoreExecuted (defined below) returns true for the two
	// success-class terminals and false for the two failure-class
	// terminals AND for StateRestoreDecided (contract §19.2 layer 2).

	// StateRestoreExecuted is the full-success terminal: mutation
	// completed, inline verification (§21.1) passed, safety net was
	// removed. Operator's authorized restore is in effect.
	StateRestoreExecuted InstallState = "RESTORE_EXECUTED"

	// StateRestoreFailedExecution is the mid-flight failure terminal:
	// mutation failed before completion. Safety net is still present;
	// system is rolled to the known-safe state. Explicit operator
	// inspection required before any further mutation.
	StateRestoreFailedExecution InstallState = "RESTORE_FAILED_EXECUTION"

	// StateRestoreDegraded is the soft-fail-after-mutation terminal:
	// mutation completed, inline verification flagged a soft-fail
	// condition, safety net was removed under explicit policy. The
	// authorized restore is in effect but warrants operator follow-up.
	StateRestoreDegraded InstallState = "RESTORE_DEGRADED"

	// StateRestoreFailedVerification is the hard-fail-after-mutation
	// terminal: mutation completed but inline verification (§21.1)
	// hard-failed. Safety net is RETAINED (contract §21.3). Explicit
	// operator action required.
	StateRestoreFailedVerification InstallState = "RESTORE_FAILED_VERIFICATION"
)

// Phase represents a named installer phase.
type Phase string

const (
	PhaseDetect    Phase = "DETECT"
	PhasePrepare   Phase = "PREPARE"
	PhaseSwitch    Phase = "SWITCH"
	PhaseConfigure Phase = "CONFIGURE"
	PhaseValidate  Phase = "VALIDATE"
	PhaseReport    Phase = "REPORT"
)

// ExitCode is the process exit code contract for nftban-installer.
//
// Contract (frozen):
//
//	0 = COMMITTED        — all phases passed, firewall running and verified
//	1 = DEGRADED         — firewall running but some validation checks failed
//	2 = FAILED           — a critical phase failed, firewall may not be running
//	3 = ABORTED          — conflicting firewalls detected, no --takeover flag
//	4 = FATAL            — unrecoverable error (binary not found, permission denied)
//	5 = REFUSED          — PR-24 restore policy engine: policy forbids restoration
//	6 = INTENT_REQUIRED  — PR-24 restore policy engine: operator must clarify intent
//
// PR-25 (v1.100) — restore EXECUTION exit codes (contract §19.4 + §22):
//
//	7 = RESTORE_EXECUTED              — full success after PR-24 PROCEED
//	8 = RESTORE_FAILED_EXECUTION      — mid-flight failure; safety net retained
//	9 = RESTORE_DEGRADED              — completed with soft-fail warning
//	10 = RESTORE_FAILED_VERIFICATION  — hard-fail after mutation; safety net retained
//
// All four are distinct from ExitCommitted=0 / ExitFatal=4 / ExitRefused=5 /
// ExitIntentRequired=6 per contract §19.4. They are also distinct from
// existing 1/2/3 codes to avoid mixing install-class and restore-class
// outcome semantics.
const (
	ExitCommitted      = 0
	ExitDegraded       = 1
	ExitFailed         = 2
	ExitAborted        = 3
	ExitFatal          = 4
	ExitRefused        = 5
	ExitIntentRequired = 6

	// PR-25 restore execution exit codes (contract §22).
	ExitRestoreExecuted           = 7
	ExitRestoreFailedExecution    = 8
	ExitRestoreDegraded           = 9
	ExitRestoreFailedVerification = 10

	// ExitAppliedUnverified — v1.232.2. Distinct on purpose: the mutation was
	// applied and validated, but convergence was NOT certified by this transaction.
	// It is NOT full success and NOT a failure, and collapsing it into either
	// recreates at the process boundary exactly the truth loss this state removes.
	//
	// ⛔ 14, NOT 11. The installer Exit* domain allocates 0-10, and `nftban update`
	// carries its OWN operator-facing vocabulary through the same process exit —
	// 10 NOT_APPLICABLE_SOURCE_INSTALL, 11 NOT_APPLICABLE_UNKNOWN_INSTALL_METHOD,
	// 12 PRECONDITION_MISMATCH_PACKAGER_FAMILY, 13 PRECONDITION_MISMATCH_REQUIRES_OPERATOR
	// (cmd_update_detection.sh). 14 is the lowest value free in BOTH domains.
	// The overlap between those two numbering schemes is tracked separately.
	ExitAppliedUnverified = 14
)

// Convergence verdict values as PERSISTED in CONVERGENCE_VERIFIED.
//
// ⛔ Mirrored from switchop.ConvergenceVerdict deliberately: neither package
// imports the other, and the state machine must be able to enforce the
// transaction-truth invariant without taking that dependency. A drift guard in
// the state tests pins these against the switchop constants, so the mirror can
// never silently diverge from the producer.
const (
	// ConvergenceVerifiedValue — the ONLY verdict that may accompany COMMITTED.
	ConvergenceVerifiedValue = "VERIFIED"
	// ConvergenceNotEvaluatedValue — this transaction path does not evaluate
	// convergence at all. ⛔ NOT "the test ran and failed" (that is NOT_CONVERGED)
	// and NOT "a leg could not be observed" (that is UNVERIFIED). It is also the
	// replacement for the EMPTY string, which is how this defect became
	// representable: empty reads as "someone forgot", so it cannot carry intent.
	ConvergenceNotEvaluatedValue = "NOT_EVALUATED"
)

// IsApplyTerminal reports whether a state represents the terminal
// outcome of a real apply operation (install or upgrade). Only these
// states should produce an entry in update-history.json — preview /
// planning / dry-run states must not.
//
// Explicit allowlist, not a default catch-all. PR-22B introduced this
// after the previous audit found that any non-Committed/Degraded state
// was silently mapped to "install_fail" in history — including
// dry-run-terminal states that never attempted mutation.
//
// Consumers that need to distinguish "apply succeeded / apply failed /
// apply was never attempted" must base the decision on IsApplyTerminal
// and NOT on the string value of the state.
func (s InstallState) IsApplyTerminal() bool {
	switch s {
	case StateCommitted,
		StateDegraded,
		StateFailedSSH,
		StateFailedAbort,
		StateFailedRender,
		StateFailedRebuild,
		StateFailedNoFirewall,
		StateFailedTakeover,
		// V125 R-5: disk-space preflight refusal is an apply-terminal
		// outcome — the installer attempted an apply and reached a
		// definitive refusal. update-history.json should record it so
		// fleet operators can see "this host refused-install due to
		// disk space" alongside other failure terminals.
		StateFailedPreflightDiskSpace,
		// v1.235 K2: a definitive configuration refusal, recorded like the disk-space one.
		StateFailedConfigInvalid,
		// v1.230.0 Gate 6R: an apply was attempted and reached a definitive
		// outcome — "the rebuild never ran, retry owed". Fleet operators need
		// that in history, and it must be visibly DISTINCT from install_fail's
		// meaning of "a rebuild executed and failed".
		StateRebuildRefusedBusy,
		StateRebuildNotExecuted,
		// v1.232.2: an apply WAS attempted and reached a definitive outcome — the
		// mutation landed. Fleet operators must see it in history, and it must be
		// visibly DISTINCT from "success": the transaction never proved convergence.
		StateAppliedUnverified,
		// PR-23: uninstall terminal states represent completed apply
		// outcomes too. IsApplyTerminal participates in the
		// history-write gate, but the uninstall-history Option A lock
		// means main.go's writeHistory call additionally excludes
		// cfg.mode=="uninstall" — so these states here are marked
		// apply-terminal for lifecycle-bridge consumers without
		// triggering install-centric history representation.
		StateUninstallReleased,
		StateUninstallFailedRelease:
		return true
	}
	// PR-24 restore policy-engine states are DELIBERATELY excluded.
	// StateRestoreRefused and StateRestoreIntentRequired are terminal
	// policy outcomes with no mutation; StateRestoreDecided is a
	// non-terminal handoff marker. None of them represent an apply
	// outcome and none should enter update-history.json.
	return false
}

// IsApplyTerminal is a package-level alias for the (InstallState)
// IsApplyTerminal method, kept so consumers that hold the state as a
// plain value can call it symmetrically with the other helpers in this
// file.
func IsApplyTerminal(s InstallState) bool { return s.IsApplyTerminal() }

// IsRestoreExecuted reports whether the state represents a PR-25 restore
// execution terminal where actual mutation occurred AND was retained
// (i.e. the operator's authorized restore is now in effect).
//
// Per contract §19.2 layer 2: this helper returns true ONLY for
// StateRestoreExecuted and StateRestoreDegraded. It returns false for
// the two failure-class terminals (StateRestoreFailedExecution and
// StateRestoreFailedVerification) AND for StateRestoreDecided.
//
// Consumers MUST NOT use sf.State == StateRestoreDecided to infer that
// restoration execution has occurred (contract §19.3). Use
// IsRestoreExecuted instead.
func (s InstallState) IsRestoreExecuted() bool {
	switch s {
	case StateRestoreExecuted, StateRestoreDegraded:
		return true
	}
	return false
}

// IsRestoreExecuted is a package-level alias for the (InstallState) method.
func IsRestoreExecuted(s InstallState) bool { return s.IsRestoreExecuted() }

// IsDeferredRebuild reports whether the state is a v1.230.0 Gate 6R deferred-rebuild
// terminal: the rebuild did NOT execute, the firewall was NOT modified, and the
// convergence is still owed.
//
// ⛔ IT IS NOT A FAILURE PREDICATE. IsFailed() stays false for both states. This exists
// so control flow that must STOP (the phase runner) and diagnostics that must SPEAK (the
// state file's reason) can act on them without pretending a rebuild failed.
func (s InstallState) IsDeferredRebuild() bool {
	switch s {
	case StateRebuildRefusedBusy, StateRebuildNotExecuted:
		return true
	}
	return false
}

// IsDeferredRebuild is a package-level alias for the (InstallState) method.
func IsDeferredRebuild(s InstallState) bool { return s.IsDeferredRebuild() }

// IsFailed returns true if the state represents a failure.
//
// PR-24: restore policy-engine terminal states (StateRestoreRefused,
// StateRestoreIntentRequired) are NOT failures — refusal and
// intent-required are correct policy outcomes, not error conditions.
func (s InstallState) IsFailed() bool {
	switch s {
	case StateFailedSSH, StateFailedAbort, StateFailedRender,
		StateFailedRebuild, StateFailedNoFirewall, StateFailedTakeover,
		// V125 R-5: disk-space preflight refusal IS a failure for the
		// purpose of IsFailed-driven control flow (e.g., ExitCode
		// default-branch mapping to ExitFailed=2, IsTerminal coverage).
		StateFailedPreflightDiskSpace,
		// v1.235 K2: master switch INVALID / UNKNOWN.
		StateFailedConfigInvalid,
		// PR-23 uninstall failure terminal.
		StateUninstallFailedRelease,
		// PR-25 restore execution failure terminals (contract §22).
		// StateRestoreDegraded is NOT a failure — it mirrors StateDegraded
		// semantics: the authorized restore is in effect, just with a
		// soft-fail warning.
		StateRestoreFailedExecution,
		StateRestoreFailedVerification:
		return true
	}
	return false
}

// IsTerminal returns true if the state is a final state (no further transitions).
//
// PR-24: StateRestoreRefused and StateRestoreIntentRequired are
// terminal; StateRestoreDecided is NOT (it is a policy-handoff marker,
// per contract seed §7).
func (s InstallState) IsTerminal() bool {
	if s == StateCommitted || s == StateDegraded || s.IsFailed() {
		return true
	}
	if s == StateRestoreRefused || s == StateRestoreIntentRequired {
		return true
	}
	// v1.230.0 Gate 6R: terminal for THIS run. The convergence is still owed, but
	// this run has stopped and will not transition further without a new invocation.
	if s == StateRebuildRefusedBusy || s == StateRebuildNotExecuted {
		return true
	}
	// v1.232.2: APPLIED_UNVERIFIED is terminal for THIS run in the same sense —
	// the transaction has stopped and will not advance without a new invocation.
	// The convergence proof is still owed; a terminal state is not a satisfied one.
	if s == StateAppliedUnverified {
		return true
	}
	// PR-25: all four restore execution outcomes are terminal. The two
	// failure-class terminals are already covered via IsFailed() above;
	// add the two success-class terminals here.
	if s == StateRestoreExecuted || s == StateRestoreDegraded {
		return true
	}
	return false
}

// ExitCode returns the process exit code for this state.
func (s InstallState) ExitCode() int {
	switch s {
	case StateCommitted:
		return ExitCommitted
	// PR-23: uninstall success maps to ExitCommitted too. The operator
	// asked for uninstall and got it; the process exit code reflects
	// operation success, not install-specific success. Install-history
	// semantics are kept distinct via the writeHistory mode guard.
	case StateUninstallReleased:
		return ExitCommitted
	// PR-24: StateRestoreDecided is the PROCEED handoff. Decision
	// succeeded; exit 0.
	case StateRestoreDecided:
		return ExitCommitted
	// PR-24: distinct exit codes per seed §8 — operators and automation
	// must distinguish "engine said no" from "engine said clarify" from
	// "engine failed".
	case StateRestoreRefused:
		return ExitRefused
	case StateRestoreIntentRequired:
		return ExitIntentRequired
	// PR-25 restore execution terminals (contract §22). Each maps to a
	// distinct exit code per §19.4 — DO NOT collapse these into existing
	// codes (0/1/2/3/4/5/6) without contract review.
	case StateRestoreExecuted:
		return ExitRestoreExecuted
	case StateRestoreFailedExecution:
		return ExitRestoreFailedExecution
	case StateRestoreDegraded:
		return ExitRestoreDegraded
	case StateRestoreFailedVerification:
		return ExitRestoreFailedVerification
	case StateDegraded:
		return ExitDegraded
	case StateAppliedUnverified:
		return ExitAppliedUnverified
	case StateFailedAbort:
		return ExitAborted
	// v1.230.0 Gate 6R: DEFERRED IS NOT SUCCESS. The install did not complete, so the
	// process exit must be non-zero and must never read as COMMITTED.
	//
	// ⛔ THE EXISTING ExitFailed=2 IS REUSED DELIBERATELY. A new code would have to be
	// proven safe across install.sh, the RPM/DEB postinst wrappers and the lifecycle
	// bridge, and nothing in this lane has done that work. The truthful distinction
	// lives where it is actually consumed: install_state, report() and history carry
	// REBUILD_REFUSED_BUSY / REBUILD_NOT_EXECUTED, never FAILED_REBUILD.
	//     rc IS PROCESS EVIDENCE; THE STATE IS THE AUTHORITY.
	case StateRebuildRefusedBusy, StateRebuildNotExecuted:
		return ExitFailed
	default:
		if s.IsFailed() {
			return ExitFailed
		}
		// Non-terminal states should not produce exit codes, but if asked, treat as failed.
		return ExitFailed
	}
}

// ResumePhase returns the phase to resume from when running in --repair mode.
func (s InstallState) ResumePhase() Phase {
	switch s {
	case StateCommitted:
		return PhaseReport
	case StateDegraded, StateAppliedUnverified, StateServicesComplete:
		return PhaseValidate
	case StateSwitchComplete:
		return PhaseConfigure
	case StateFailedRebuild, StateFailedNoFirewall, StateFailedTakeover,
		// v1.230.0 Gate 6R: the rebuild never ran — resume where it would have.
		StateRebuildRefusedBusy, StateRebuildNotExecuted,
		StatePrepareComplete:
		return PhaseSwitch
	case StateFailedRender, StateDetectComplete:
		return PhasePrepare
	default:
		// FILES_INSTALLED, FAILED_SSH_UNKNOWN, FAILED_AUTHORITY_ABORT, or unknown
		return PhaseDetect
	}
}
