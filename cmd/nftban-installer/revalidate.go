// =============================================================================
// NFTBan v1.198.1 - nftban-installer - --revalidate (restart-free recommit)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftban-installer-revalidate"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-06-22"
// meta:description="v1.198.1 PR-B (D-V198-STICKY-DEGRADED-NO-RECOMMIT-PATH): restart-free recompute of a stale DEGRADED install_state from the live post-install assertion suite only — no install, no daemon restart. DEGRADED→COMMITTED only when every live assertion passes; never masks a real failure."
// meta:inventory.files="cmd/nftban-installer/revalidate.go"
// meta:inventory.binaries="nftban-installer"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package main

import (
	"context"
	"strings"

	"github.com/itcmsgr/nftban/internal/healthresource"
	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/fhs"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/panelfw"
	"github.com/itcmsgr/nftban/internal/installer/services"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
	"github.com/itcmsgr/nftban/internal/installer/validate"
	"github.com/itcmsgr/nftban/pkg/version"
)

// runRevalidate implements `nftban-installer --revalidate` — the v1.198.1 PR-B
// official, non-manual, restart-free recompute of a stale DEGRADED install_state
// (D-V198-STICKY-DEGRADED-NO-RECOMMIT-PATH).
//
// It does NOT install packages, render the firewall, or restart the daemon. It
// re-runs ONLY the live post-install assertion suite (validate.RunAssertionsWithOpts,
// the same suite the VALIDATE phase uses — which performs the v1.174/v1.185.1
// stale-latched-oneshot recovery, now incl. the nftban-alert@ template via PR-B's
// staleClearableOneshotStems entry) and rewrites install_state via the official
// StateFile.Transition writer.
//
// Safety contract (MUST NOT mask a real failure):
//   - Acts only on a DEGRADED state. COMMITTED → no-op. Any other / FAILED_* state
//     → refuse (use --repair or re-run the upgrade).
//   - Refuses when the recorded install version != the running binary version.
//   - Transitions to COMMITTED ONLY when validate.AllPassed over the LIVE suite is
//     true; otherwise re-writes DEGRADED with the current live failure reason. A
//     genuinely-still-failed unit, a non-zero validator, a missing table, an
//     inactive daemon, etc. all keep it DEGRADED (the assertions fail closed).
func runRevalidate(ctx context.Context, exec executor.Executor, sf *state.StateFile, cfg *config, log *logging.Logger) int {
	// Read the on-disk record authoritatively: main() already overwrote
	// sf.Version with the running binary version, so re-read for the recorded
	// version/ssh-port/mode/state.
	cur := state.NewStateFile(cfg.stateDir)
	if err := cur.Read(); err != nil {
		log.Error("revalidate: cannot read install_state at %s: %v", cur.Path(), err)
		log.Info("revalidate recomputes an EXISTING install_state; none is present — nothing to do")
		return state.ExitRefused
	}

	if err := ctx.Err(); err != nil {
		log.Error("revalidate: context cancelled before start: %v", err)
		return state.ExitFatal
	}

	switch cur.State {
	case state.StateCommitted:
		// The record of another version says nothing about the installed one (an update whose
		// installer step did not finish leaves it behind).
		if cur.Version != "" && cur.Version != version.Version {
			log.Error("revalidate: the COMMITTED record is of version %q, the installed version is %q: this install did not finish", cur.Version, version.Version)
			log.Info("revalidate: run: /usr/lib/nftban/bin/nftban-installer --repair")
			return state.ExitRefused
		}
		// The record says nothing about the kernel now.
		var pd phaseData
		resolveLifecycleMode(exec, &pd, log)
		if pd.nftbanDisabled || pd.bypassActive {
			log.Warn("revalidate: %s", pd.skipReason())
			return state.ExitRefused
		}
		if !pd.switchInvalid && readRules(exec) == rulesPresent {
			log.Info("revalidate: install_state already COMMITTED — nothing to recommit")
			return state.ExitCommitted
		}
		log.Warn("revalidate: install_state is COMMITTED, but the NFTBan rules are not confirmed in the kernel")
	case state.StateDegraded:
		// the one recoverable terminal — proceed
	default:
		log.Error("revalidate: install_state=%s is not DEGRADED — recommit only recomputes a DEGRADED record", cur.State)
		// ⛔ THE RECOMMENDATION IS DERIVED, NEVER HARDCODED. This line used to read
		// "for a failed install use 'nftban update repair' or re-run the upgrade" for
		// EVERY non-DEGRADED state. For REBUILD_REFUSED_BUSY that is a proven dead end:
		// recovery.go records the lab3 measurement that --repair resumes at SWITCH,
		// skips the boot-projection render, and lands on DEGRADED. A host in that state
		// was therefore sent, by the product, to the one path that cannot work.
		//
		//	AN INSTRUCTION THAT CANNOT REACH THE STATE IT PROMISES IS NOT A RECOVERY PATH.
		switch {
		case cur.State.ReconcileEligible():
			log.Info("revalidate: %s asserts no rebuild executed and the firewall was not modified", cur.State)
			log.Info("revalidate: use 'nftban-installer --reconcile-lifecycle --dry-run' to prove whether live " +
				"reality already satisfies this transaction, then without --dry-run to record it")
		case cur.State.RepairReachesCommitted():
			log.Info("revalidate: use 'nftban update repair'; revalidate will not touch %s", cur.State)
		default:
			log.Info("revalidate: --repair has no route to COMMITTED from %s (%s)", cur.State, cur.State.RepairRefusalReason())
			log.Info("revalidate: re-run the normal NFTBan update/install transaction; revalidate will not touch %s", cur.State)
		}
		return state.ExitRefused
	}

	// Version guard: the DEGRADED record must belong to the currently installed
	// version. A mismatch means the marker is from a different install; stamping
	// COMMITTED onto it would be dishonest.
	if cur.Version != "" && cur.Version != version.Version {
		log.Error("revalidate: install_state version %q != running nftban-installer version %q — refusing to recommit a mismatched record", cur.Version, version.Version)
		log.Info("revalidate: re-run the upgrade to %s, then recommit if needed", version.Version)
		return state.ExitRefused
	}

	// v1.242: the ports SSH uses now. The record names the port of the last installation; after a move
	// of SSH it would ask for a port that nobody uses. It stays the answer when no port is found. Ports on
	// loopback only (a session with forwarding) are left out.
	sshPorts := detect.OutsideSSHPorts(exec)
	sshPort := cur.SSHPort
	if len(sshPorts) > 0 {
		sshPort = sshPorts[0]
	} else if sshPort <= 0 {
		sshPort = 22
		log.Warn("revalidate: install_state carries no SSH_PORT; assuming %d for the SSH-in-set assertion", sshPort)
	}

	log.Info("revalidate: recomputing install_state from LIVE post-install assertions (version=%s ssh_port=%d ssh_ports_now=%v) — no install, no daemon restart", version.Version, sshPort, sshPorts)

	policy := panelfw.DefaultPolicy()
	policy.OperatorDisabled = cfg.noPanel
	opts := validate.AssertionOpts{SSHPorts: sshPorts}.WithPanelPolicy(policy)
	// v1.223.0 verdict-truth: systemd-payload assertion inputs from real host
	// (nil) or the DATA test-injection carrier (nil-safe).
	opts.SystemdPayloadInputs = cfg.inject.payload()
	opts.LogRetentionValidator = cfg.inject.logValidator()
	// v1.223.0 verdict-truth (BUG-REVALIDATE-MASKS-HEALTH-DEGRADE): revalidate never
	// runs phaseConfigure, so without this it left opts.HealthResource nil → the
	// health_resource_policy_active assertion SKIPped and a genuinely OOM-unprotected
	// medium/large host was silently recommitted to COMMITTED. Resolve the LIVE
	// verdict read-only (no zero verdict) so a real FALLBACK_UNDERSIZED keeps the
	// host DEGRADED and an ACTIVE_MATCH truthfully recommits. The optional injected
	// profile forces a deterministic tier for execution-path tests (nil → /proc).
	resolvedHealth := services.ResolveHealthResourceVerdict(exec, sf, log, healthresource.Verdict{}, version.Version, cfg.inject.profile())
	opts.HealthResource = &resolvedHealth
	// v1.228.5: carry the PERSISTED durable-whitelist convergence verdict into the
	// assertion set. Unlike the health verdict there is no read-only live re-probe:
	// the convergence authority is services.SyncWhitelist, which runs `nftban sync`
	// (internal/installer/services/whitelist.go:52) and MUTATES the running set —
	// revalidate is explicitly "no install, no daemon restart". So a recorded FAILED
	// keeps the record DEGRADED (revalidate must not launder it into COMMITTED); the
	// assertion logs the remediation, which requires an installer run to re-record.
	// A pre-v1.228.5 record has no such line → "" → reported UNKNOWN, never FAILED.
	opts.WhitelistConvergence = cur.WhitelistConvergence
	// v1.230.0 Gate 6R: same discipline as the whitelist verdict above — carry the
	// PERSISTED convergence verdict, never re-derive it. The BEFORE reading of the
	// effective generation belongs to the run that did the rebuild; revalidate has no
	// rebuild and could only see an AFTER value, which proves nothing. A recorded
	// NOT_CONVERGED therefore keeps the record DEGRADED (revalidate must not launder it
	// into COMMITTED); "" is reported UNKNOWN, never VERIFIED.
	opts.ConvergenceVerified = cur.ConvergenceVerified
	// v1.235 row 486: a disabled or bypassed host is re-validated on its DISABLED
	// invariants, never on runtime health (which it deliberately does not have).
	var rvPD phaseData
	resolveLifecycleMode(exec, &rvPD, log)
	var results []validate.AssertionResult
	if rvPD.enforcementSkipped() {
		mode := validate.ModeStoredDisabled
		if rvPD.bypassActive {
			mode = validate.ModeEmergencyBypass
		}
		log.Info("revalidate: %s — checking the disabled invariants", rvPD.skipReason())
		if rvPD.switchInvalid {
			// K2: never an empty (vacuously passing) result for an INVALID choice.
			results = []validate.AssertionResult{{Name: "NFTBAN_ENABLED has a valid value", Passed: false, Detail: rvPD.switchInvalidWhat}}
		} else {
			results = validate.RunDisabledAssertions(exec, log, mode, switchop.BootProjectionPath, opts)
		}
	} else {
		results = validate.RunAssertionsWithOpts(exec, sshPort, log, opts)
		if readRules(exec) != rulesPresent {
			results = append(results, validate.AssertionResult{Name: "nftban_rules_in_kernel", Detail: "a table or an input chain is missing, or the kernel could not be read"})
		}
	}

	// Preserve recorded identity the Transition writer re-emits. main() blanked
	// sf.Mode to the (empty) --mode for a revalidate run; restore it so the
	// rewritten record stays faithful. sf already carries the file's
	// Authority/Panel/SchemaVersion/SSHPort from main()'s earlier Read().
	if sf.Mode == "" {
		sf.Mode = cur.Mode
	}
	if sf.SSHPort == 0 {
		sf.SSHPort = cur.SSHPort
	}

	if validate.AllPassed(results) {
		// ⛔ v1.232.2 (BUG-UPDATE-APPLY-CAN-COMMIT-WITHOUT-CONVERGENCE-VERDICT).
		// FOUND BY THE INVARIANT, NOT BY INSPECTION: this path was a SECOND caller
		// able to reach COMMITTED without a convergence proof. It runs no rebuild and
		// no render — by its own contract, "no install, no daemon restart" — so it can
		// only ever CARRY FORWARD the verdict the original install recorded. When
		// there is none to carry, passing assertions are not a substitute:
		//
		//	A HEALTHY DAEMON IS NOT EVIDENCE THAT A TRANSACTION CONVERGED.
		//
		// This is the same reasoning the file already applies, two blocks up, to the
		// whitelist and convergence verdicts it refuses to RE-DERIVE. The rule was
		// stated there and then not applied to the terminal itself.
		_ = exec.Remove(fhs.InstallFailedMarker)

		// ⛔ ASK THE AUTHORITY, DO NOT RESTATE IT. This gate previously read
		// `!= state.ConvergenceVerifiedValue`, which refuses DEFERRED and UNVERIFIED —
		// both of which Transition PERMITS. A deferring host could then never clear a
		// DEGRADED record here while committing fine through the install chain.
		if !state.ConvergenceVerdictPermitsCommit(sf.ConvergenceVerified) {
			log.Info("revalidate: all live post-install assertions passed")
			log.Warn("revalidate: the record carries CONVERGENCE_VERIFIED=%q, which is not a verdict any",
				sf.ConvergenceVerified)
			log.Warn("  run established — there is no convergence proof to carry forward, and revalidate")
			log.Warn("  renders nothing and cannot establish one.")
			log.Warn("  Recording APPLIED_UNVERIFIED: the install is as healthy as this run can observe,")
			log.Warn("  and this run certified no convergence. Re-run the full install/update transaction")
			log.Warn("  to obtain a verdict.")
			if err := sf.Transition(state.StateAppliedUnverified, state.PhaseValidate,
				"revalidate: live assertions pass but no convergence verdict exists to carry forward"); err != nil {
				log.Error("revalidate: failed to persist APPLIED_UNVERIFIED state: %v", err)
				return state.ExitFatal
			}
			return state.ExitAppliedUnverified
		}

		log.Info("revalidate: all live post-install assertions passed and the record carries a "+
			"commit-eligible convergence verdict (%s) — recommitting install_state COMMITTED",
			sf.ConvergenceVerified)
		if err := sf.Transition(state.StateCommitted, state.PhaseValidate, ""); err != nil {
			log.Error("revalidate: failed to persist COMMITTED state: %v", err)
			return state.ExitFatal
		}
		return state.ExitCommitted
	}

	failed := validate.FailedNames(results)
	reason := "revalidate: live post-install assertions still failing: " + strings.Join(failed, ", ")
	log.Warn("revalidate: %d assertion(s) still failing (%s) — leaving install_state DEGRADED (no masking)", len(failed), strings.Join(failed, ", "))
	if err := sf.Transition(state.StateDegraded, state.PhaseValidate, reason); err != nil {
		log.Error("revalidate: failed to persist DEGRADED state: %v", err)
		return state.ExitFatal
	}
	return state.ExitDegraded
}
