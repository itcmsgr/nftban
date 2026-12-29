// =============================================================================
// NFTBan v1.100 PR-24 — Restore Policy Decision Dispatcher
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftban-installer-restore-decide"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-20"
// meta:description="--mode=restore dispatcher: gather inputs, call Decide, report (v1.242: changes nothing)"
// meta:inventory.files="cmd/nftban-installer/restore_decide.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
//
// This dispatcher is the ONLY entry into the PR-24 restoration policy
// decision engine. Reached only when cfg.mode == "restore" (flags.go
// rejects any incompatible flag combination at parse time).
//
// Responsibilities:
//
//   1. Classify current authority (via uninstall.Classify).
//   2. Probe prior-authority record (via uninstall.Probe).
//   3. Reduce probe result + freshness window into a restore.PriorState.
//   4. Detect panel context (via detect.DetectPanel).
//   5. Assemble restore.DecisionInput.
//   6. Call restore.Decide — pure, no side effects.
//   7. Log structured decision-path record.
//   8. Say what was found and return the exit code (v1.242: report only).
//
// Hard discipline: NO kernel / service / filesystem mutation, NO install_state
// write and NO history entry.
//
// =============================================================================
package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/restore"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/uninstall"
)

// runRestoreDecide runs the PR-24 decision engine and reports its answer. v1.242 (owner
// 2026-12-29): report only, in every outcome and on every error. No install_state, authority, mode,
// version, history, service or firewall is changed, so `nftban enable` keeps working afterwards.
// Exit: 5 refused (also when an earlier firewall was found, because it is not started),
// 6 not clear which firewall it was, 4 the record or the classification is unusable.
func runRestoreDecide(_ context.Context, exec executor.Executor, _ *state.StateFile, cfg *config, log *logging.Logger) int {
	log.Info("restore decide starting (mode=restore)")

	// 1. Classify authority.
	auth := uninstall.Classify(exec, log)
	log.Info("restore decide: authority=%s ambiguity=%s external=%s",
		auth.State, auth.Ambiguity, auth.External)

	// 2. Probe prior-record.
	probe := uninstall.Probe(exec, log)
	log.Info("restore decide: prior-record state=%s incomplete_reason=%s",
		probe.State, probe.IncompleteReason)

	// 3. Preflight errors (seed §9): classifier invariant violations
	// and record malformation short-circuit to ExitFatal WITHOUT
	// emitting a lattice output. This keeps the three-output space
	// closed.
	if probe.State == uninstall.PriorRecordMalformed {
		log.Error("restore decide: preflight FATAL — prior-record file malformed; lattice does not apply")
		fmt.Fprintln(os.Stderr, "error: prior-authority record is malformed; manual inspection required")
		fmt.Fprintln(os.Stderr, "       see: "+uninstall.PriorAuthorityPath)
		return state.ExitFatal
	}
	if auth.State == uninstall.AuthorityAmbiguous && auth.Ambiguity != uninstall.AmbiguityConflictExternal && auth.Ambiguity != uninstall.AmbiguityOrphanNFTBan {
		log.Error("restore decide: preflight FATAL — classifier returned Ambiguous without a supported sub-kind (got %q)",
			auth.Ambiguity)
		fmt.Fprintln(os.Stderr, "error: classifier invariant violated — Ambiguous state without supported sub-kind")
		return state.ExitFatal
	}

	// 4. Reduce probe + freshness window into restore.PriorState.
	priorState := reducePriorState(probe)
	log.Info("restore decide: prior-state (reduced) = %s", priorState)

	// 5. Panel detection.
	panel := detect.DetectPanel(exec, log)
	panelPresent := detect.HasPanel(panel)
	log.Info("restore decide: panel=%s present=%v", panel, panelPresent)

	// 6. Build the decision input. Note: --restore-prior-authority in
	// the CLI surface maps to Flags.Restore in the engine.
	input := restore.DecisionInput{
		Authority: auth.State,
		Ambiguity: auth.Ambiguity,
		Prior:     priorState,
		Flags: restore.Flags{
			Restore:            cfg.restorePriorAuthority,
			PanelAutoTakeover:  cfg.panelAutoTakeover,
			AcceptOrphanNFTBan: cfg.acceptOrphanNFTBan,
		},
		PanelPresent: panelPresent,
		Panel:        panel,
		// Amendment 3 §62 entry condition: the engine consumes the
		// classifier's external-authority string so the
		// G1/AmbiguityConflictExternal/orphan-intent-candidate-csf
		// sub-row can gate on `external == "csf"` (single, exact).
		// Carrying it on every restore-mode invocation is cheap; the
		// engine ignores it on every lattice path other than the
		// Amendment 3 quintuple.
		ExternalIndicator: auth.External,
	}

	// 6b. Gather orphan-restore evidence ONLY when an orphan-intent
	// candidate quintuple is otherwise present. Two entry conditions
	// trigger evidence-gathering:
	//
	//   (i) Amendment 2 §54.3 — AuthorityNFTBan + NoRecord + DirectAdmin
	//       + --panel-auto-takeover + --accept-orphan-nftban
	//   (ii) Amendment 3 §62 — AuthorityAmbiguous + AmbiguityConflictExternal
	//       + external=="csf" + NoRecord + DirectAdmin
	//       + --panel-auto-takeover + --accept-orphan-nftban
	//
	// Both candidates share the same flag pair, the same panel, the
	// same prior state, the same evidence-row set (§54 = §54/§64 except
	// E.2 reframed and E.12 omitted — handled by the dispatcher inside
	// gatherOrphanEvidence). The dispatcher avoids unnecessary live
	// reads on every restore-mode invocation by only running the
	// predicate where it matters, preserving the §51.3 Option B
	// boundary (no iptables introspection).
	amd2Candidate := auth.State == uninstall.AuthorityNFTBan &&
		priorState == restore.PriorStateNoRecord &&
		panel == detect.PanelDirectAdmin &&
		cfg.panelAutoTakeover &&
		cfg.acceptOrphanNFTBan
	amd3Candidate := auth.State == uninstall.AuthorityAmbiguous &&
		auth.Ambiguity == uninstall.AmbiguityConflictExternal &&
		auth.External == "csf" &&
		priorState == restore.PriorStateNoRecord &&
		panel == detect.PanelDirectAdmin &&
		cfg.panelAutoTakeover &&
		cfg.acceptOrphanNFTBan
	switch {
	case amd2Candidate:
		ev := gatherOrphanEvidence(exec, log, panel, auth, probe, cfg)
		input.OrphanEvidence = &ev
		log.Info("restore decide: orphan-evidence gathered (amendment-2 path) all_true=%v failed_row=%q",
			ev.AllTrue(), ev.FailedRowID())
	case amd3Candidate:
		ev := gatherOrphanEvidenceAmendment3(exec, log, panel, auth, probe, cfg)
		input.OrphanEvidence = &ev
		log.Info("restore decide: orphan-evidence gathered (amendment-3 path) all_true=%v failed_row=%q",
			ev.AllTrueAmendment3(), ev.FailedRowIDAmendment3())
	}

	// 7. Evaluate — pure, deterministic, no side effects.
	result := restore.Decide(input)

	// 8. Structured decision-path log record (seed §2 logging obligation).
	log.Info("restore decide: result output=%s rule=%s reason=%q",
		result.Output, result.Rule, result.Reason)
	log.Info("restore decide: inputs authority=%s ambiguity=%s prior=%s restore=%v panel_auto=%v panel_present=%v",
		input.Authority, input.Ambiguity, input.Prior,
		input.Flags.Restore, input.Flags.PanelAutoTakeover, input.PanelPresent)

	// 9. Report. v1.242 (owner 2026-12-29): in every outcome NFTBan only says what it found. It
	// writes no install_state and starts, stops or changes no firewall.
	log.Result("[NFTBan] --mode=restore only reports. Nothing was changed, and no firewall was started or stopped.")
	switch result.Output {
	case restore.OutputRefuse:
		log.Result("[NFTBan] A restore of the earlier firewall is not possible: %s", result.Reason)
		return state.StateRestoreRefused.ExitCode()

	case restore.OutputRequireExplicitIntent:
		log.Result("[NFTBan] It is not clear which firewall was here before: %s", result.Reason)
		return state.StateRestoreIntentRequired.ExitCode()

	case restore.OutputProceed:
		// The checks found an earlier firewall. NFTBan does not start it: not done is not success,
		// so the exit code is that of a refusal.
		log.Result("[NFTBan] An earlier firewall was found: %s", result.Reason)
		log.Result("[NFTBan] NFTBan does not start it. Only the administrator can do that.")
		return state.StateRestoreRefused.ExitCode()
	}

	// Unreachable: restore.Decide returns one of the three closed-enum
	// values. A fourth value here means a contract regression caught
	// by the G4-RESTORE-DECISION-CORRECTNESS CI gate.
	panic("restore dispatcher: unknown Output value — contract regression")
}

// reducePriorState maps uninstall.ProbeResult onto the normalized
// restore.PriorState consumed by the engine, including the 365-day
// freshness-window check for Stale classification.
//
// The staleness window is fixed at restore.StalenessWindowDays per
// seed §3.B; configurability is a seed §15 follow-up item and is
// intentionally not implemented here.
func reducePriorState(probe *uninstall.ProbeResult) restore.PriorState {
	switch probe.State {
	case uninstall.PriorNoRecord:
		return restore.PriorStateNoRecord

	case uninstall.PriorRecordIncomplete:
		return restore.PriorStateIncomplete

	case uninstall.PriorRecordUsableActive:
		if isStale(probe.Record) {
			return restore.PriorStateStale
		}
		return restore.PriorStateCompleteActive

	case uninstall.PriorRecordUsableInactive:
		if isStale(probe.Record) {
			return restore.PriorStateStale
		}
		return restore.PriorStateCompleteInactive
	}

	// PriorRecordMalformed is handled as a preflight error before this
	// function is called. Any other value indicates an upstream schema
	// addition without dispatcher update — treat as Incomplete (the
	// conservative truthful classification).
	return restore.PriorStateIncomplete
}

// isStale returns true if the record's RecordedAt is older than the
// freshness window. A nil RecordedAt is treated as stale rather than
// fresh — uninstall.Probe already reclassifies records lacking the
// field as Incomplete, so reaching here with nil indicates an
// upstream invariant break and we fail closed.
func isStale(rec *uninstall.PriorRecord) bool {
	if rec == nil || rec.RecordedAt == nil {
		return true
	}
	age := time.Since(*rec.RecordedAt)
	return age > time.Duration(restore.StalenessWindowDays)*24*time.Hour
}

// v1.242 (owner 2026-12-29): the code that carries out a restore is kept for later evaluation,
// not reachable in v1.242.
//
// runRestoreExecutionFromProceed orchestrates the PR-25 §23 path on
// a PROCEED decision. Extracted from runRestoreDecide so unit tests
// can exercise the planner + executor + persist flow with controlled
// inputs (without faking the upstream classify/probe/detect
// executor calls).
//
// The function:
//
//   1. Resolves TargetAuthority via restore.PlanFromDecision.
//      Planner refusal → StateRestoreFailedExecution; no Execute.
//   2. Constructs ExecuteDeps via the package-level newRestoreDeps
//      factory (production path = stubs in commit 4; tests swap).
//   3. Calls restore.Execute and persists whatever terminal state
//      it returns.
//   4. Returns the persisted state's exit code.
//
// INV-PR25-AUTHORITY-IMMUTABILITY (§17.3): the planner result is the
// authoritative TargetAuthority. Execute does not re-derive it; the
// dispatcher does not consult anything besides what the planner
// returned + what the deps observe at verification time.
func runRestoreExecutionFromProceed(
	ctx context.Context,
	exec executor.Executor,
	sf *state.StateFile,
	log *logging.Logger,
	result restore.DecisionResult,
	input restore.DecisionInput,
	priorRec *uninstall.PriorRecord,
	panel detect.PanelType,
) int {
	// Step A — Plan: resolve TargetAuthority once.
	target, planErr := restore.PlanFromDecision(result, input, priorRec, panel)
	if planErr != nil {
		log.Error("restore execute: planner refused PROCEED: %v", planErr)
		_ = sf.Transition(state.StateRestoreFailedExecution, state.PhaseDetect, planErr.Error())
		log.Result("[NFTBan] restore execution: FAILED at planner — %s", planErr.Error())
		return sf.State.ExitCode()
	}
	log.Info("restore execute: target resolved kind=%s firewallType=%s panel=%s",
		target.Kind(), target.FirewallType(), target.Panel())

	// Step B — Construct deps. 4B-3-pre extended the factory to
	// carry priorRec + panel forward to the mutation dep. Both
	// values come from the PR-24 path the planner already used —
	// the dispatcher does NOT re-probe or re-detect them, per
	// INV-PR25-AUTHORITY-IMMUTABILITY (§17.3) + §33 E.7.
	//
	// PR-26-code-A: also resolve firewallType from the target so the
	// inline-verify dep's safety predicate is target-specific (§51.3
	// Option B + §51.4 firewallType plumbing). For Kind=RecordedPrior
	// the value is on the TargetAuthority directly; for Kind=PanelNative
	// the value comes from the static §20 panel mapping
	// (restore.ResolvePanelFirewall). No precomputed targetUnit drift
	// — we pass the raw firewallType identity.
	resolvedFirewallType, ftErr := resolveFirewallTypeForDeps(target)
	if ftErr != nil {
		log.Error("restore execute: firewallType resolution failed: %v", ftErr)
		_ = sf.Transition(state.StateRestoreFailedExecution, state.PhaseDetect, ftErr.Error())
		log.Result("[NFTBan] restore execution: FAILED at firewallType resolution — %s", ftErr.Error())
		return sf.State.ExitCode()
	}
	deps := newRestoreDeps(exec, log, priorRec, panel, resolvedFirewallType)

	// v1.242: the restore deletes the ip/ip6 nftban tables (restore_deps_csf.go A.7). Take the write
	// lock before its first change, the safety net; busy = exit 75, nothing changed.
	release, ok := beginRelease("restore of the previous firewall", log)
	if !ok {
		return exitNftWritersBusy
	}
	defer release()

	// Step C — Execute the §23 six-step sequence.
	execRes := restore.Execute(ctx, target, deps)
	log.Info("restore execute: terminal=%s stage=%s err=%v",
		execRes.Terminal, execRes.Stage, execRes.Err)

	reason := result.Reason
	if execRes.Err != nil {
		reason = execRes.Err.Error()
	}

	// Step D — PR-26-code-D evidence record. Recording-only; no
	// re-derivation of TargetAuthority, no PR-24 re-decision, no
	// validator/module-health probe, no update-history write
	// (§19.2 layer 4 / main.go:132 mode-gate retained).
	//
	// The §48.6 lock requires that, if evidence-write fails AFTER a
	// successful StateRestoreExecuted, we MUST NOT claim "executed"
	// without recording the evidence. The state model already
	// supports StateRestoreDegraded (state/machine.go:152) so we
	// downgrade the terminal in that case.
	finalTerminal := execRes.Terminal
	finalReason := reason
	rec := buildRestoreEvidenceRecord(exec, log, target, execRes)
	evidenceErr := writeRestoreEvidenceRecord(ctx, exec, rec, log)
	if evidenceErr != nil {
		log.Warn("restore evidence: write failed: %v", evidenceErr)
		if execRes.Terminal == state.StateRestoreExecuted {
			finalTerminal = state.StateRestoreDegraded
			finalReason = "restore executed but evidence-write failed: " + evidenceErr.Error()
			log.Warn("restore evidence: downgrading StateRestoreExecuted -> StateRestoreDegraded — successful restore cannot claim executed without recorded evidence")
		}
	}

	_ = sf.Transition(finalTerminal, state.PhaseDetect, finalReason)

	// Step E — Operator-facing output reflects the (possibly
	// downgraded) terminal.
	switch finalTerminal {
	case state.StateRestoreExecuted:
		log.Result("[NFTBan] restore execution: COMPLETED — authorized restore is in effect")
	case state.StateRestoreDegraded:
		log.Result("[NFTBan] restore execution: COMPLETED with warnings — %s", finalReason)
	case state.StateRestoreFailedExecution:
		log.Result("[NFTBan] restore execution: FAILED at %s — %s", execRes.Stage, finalReason)
	case state.StateRestoreFailedVerification:
		log.Result("[NFTBan] restore execution: FAILED VERIFICATION at %s — safety net retained — %s",
			execRes.Stage, finalReason)
	}

	return sf.State.ExitCode()
}

