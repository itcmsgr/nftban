// =============================================================================
// NFTBan v1.75 - nftban-installer - RPM/DEB install finalizer
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftban-installer"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Go-based RPM/DEB install finalizer replacing shell postinst"
// meta:inventory.files="/usr/lib/nftban/bin/nftban-installer"
// meta:inventory.binaries="nftban-installer"
// meta:inventory.env_vars="NFTBAN_TAKEOVER, NFTBAN_INSTALLER_LOG, NFTBAN_PLAN_GENERATION_FILE, NFTBAN_PLAN_RECORD_DIR"
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package main

import (
	"regexp"
	"context"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/authority"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/fhs"
	"github.com/itcmsgr/nftban/internal/installer/history"
	"github.com/itcmsgr/nftban/internal/installer/lock"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
	"github.com/itcmsgr/nftban/internal/installer/validate"
	"github.com/itcmsgr/nftban/pkg/version"

	// PR26.3: panel adapter registration via blank import. The package
	// init() calls panelfw.Register so the adapter is in the registry
	// before phaseValidate runs. Future panel adapters land alongside
	// this import.
	_ "github.com/itcmsgr/nftban/internal/installer/panelfw/adapters/directadmin"
	// PR26.7: Plesk adapter — same registration shape as DirectAdmin.
	_ "github.com/itcmsgr/nftban/internal/installer/panelfw/adapters/plesk"
	// PR26.8: cPanel/WHM adapter — same registration shape.
	_ "github.com/itcmsgr/nftban/internal/installer/panelfw/adapters/cpanel"
)

// globalTimeout is the maximum wall-clock time for the entire installer run.
const globalTimeout = 300 * time.Second

// formatGlobalBudgetLine renders the budget evidence line. Its SHAPE is a cross-component
// contract: cmd_support.sh (_support_installer_budget) greps installer.log for
//     global (budget|timeout)=[0-9]+[a-z]*
// and reports UNKNOWN when it finds nothing. Changing this wording without updating that
// collector silently re-blinds the support bundle, which is how the srv3 incident became
// undiagnosable in the first place. Pinned by TestGlobalBudgetIsLoggedInCollectorForm.
func formatGlobalBudgetLine(budget time.Duration, deadline time.Time) string {
	return fmt.Sprintf("installer global budget=%ds deadline=%s",
		int(budget.Seconds()), deadline.UTC().Format(time.RFC3339))
}

// matchesCollectorBudgetRegex mirrors the collector's pattern exactly.
func matchesCollectorBudgetRegex(line string) bool {
	return regexp.MustCompile(`global (budget|timeout)=[0-9]+[a-z]*`).MatchString(line)
}

// deadlineOutcome is the decision taken when the installer's context has expired at a
// phase boundary. Extracted as a pure function so every timeout/cancellation class can be
// exercised directly: the production incident showed this decision has more cases than it
// appears, and getting it wrong changes --repair behaviour, not just a log line.
type deadlineOutcome struct {
	Fail       bool   // fail the run now
	GrantCredit bool  // continue under a fresh bounded budget (single-shot)
	Message    string // operator-facing attribution
	Reason     string // persisted FAILURE_REASON
}

// decideOnExpiry answers: the budget is gone — is this a real failure?
//
//	lastRan   the phase that actually EXECUTED ("none" if none did)
//	next      the phase about to be entered — it has NOT started and must never be blamed
//	pd        run state, carrying any policy-exempt operation record
//	credited  whether a credit was already granted this run (single-shot)
//
// The credit exists because switchop.Rebuild runs on context.Background() by policy, so it
// can consume the entire budget while succeeding. Failing a run for that is a false
// verdict. The credit is granted ONLY for an operation that has already RETURNED
// SUCCESSFULLY — never one still running, which would be unbounded by construction — and
// at most once per run.
func decideOnExpiry(lastRan, next string, pd *phaseData, credited bool) deadlineOutcome {
	if !credited && exemptOpSucceeded(pd) {
		return deadlineOutcome{
			GrantCredit: true,
			Message: fmt.Sprintf("installer budget exceeded during %s, which is exempt by "+
				"policy and completed successfully (duration=%s); granting a single fresh "+
				"budget of %ds for the remaining phases",
				pd.exemptOpName, pd.exemptOpDuration.Round(time.Second),
				int(postExemptBudget.Seconds())),
		}
	}
	return deadlineOutcome{
		Fail: true,
		Message: fmt.Sprintf("installer deadline expired after phase %s; phase %s was not entered",
			lastRan, next),
		Reason: "deadline_expired_after_" + lastRan,
	}
}

// postExemptBudget bounds the phases that follow a policy-exempt operation which
// overran the global budget. It is deliberately NOT "no deadline": Configure and
// Validate contain only short bounded operations, so a fresh bounded tail keeps the
// installer terminating while no longer failing a run whose work all succeeded.
const postExemptBudget = 120 * time.Second

// exemptOpSucceeded reports whether a policy-exempt (deadline-immune) operation ran to
// SUCCESSFUL completion during this run. Credit is granted only for a completed
// operation — never for one still running, which would be unbounded by construction.
func exemptOpSucceeded(pd *phaseData) bool {
	return pd != nil && pd.exemptOpName != "" && pd.exemptOpSucceeded
}

func main() {
	// v1.241: child processes print dates and messages in one fixed locale; their output is parsed.
	_ = os.Unsetenv("LANGUAGE")
	_ = os.Setenv("LC_ALL", "C.UTF-8")
	cfg := parseFlags()

	// v1.228.0 Item 2 — READ-ONLY post-install verification, terminal.
	//
	// Placed here deliberately: before logging.New() (which opens the installer
	// log, making a nominally read-only mode a writer) and before lock.Acquire()
	// (a verifier that took the mutation lock could not report STALE_STATE
	// during lock contention — the case it exists for).
	if cfg.verifyInstallState {
		os.Exit(runInstallStateVerification(cfg))
	}
	// v1.241 C2: read-only classification for enable and health; same placement rule as above.
	if cfg.detectExternal {
		os.Exit(runDetectExternal(&executor.RealExecutor{}, os.Stdout))
	}

	if cfg.showVersion {
		fmt.Println(version.Line("nftban-installer"))
		os.Exit(0)
	}

	log := logging.New(cfg.logPath, cfg.verbose)
	defer log.Close()

	// Write run header to log file for post-mortem analysis
	hostname, osInfo := systemIdentity()
	log.RunHeader(version.Version, cfg.mode, hostname, osInfo)

	// v1.240 (OBS-UPDATE-PATH-CONVERGENCE-UNVERIFIED-SRV1-NFTBAN-UPDATE): drop runtime-path
	// overrides exported by the nftban process that started the package manager.
	logIgnoredInherited(log, "runtime path(s)", scrubInheritedRuntimePaths())
	logIgnoredInherited(log, "shell function(s)", scrubInheritedExportedFunctions())

	// v1.174 D-INSTALL-FAILED-UNITS-STALE-LATCHED-STATE: record the install-
	// window start ONCE, before any phase runs, so post-install validation can
	// distinguish a unit that failed during this run (in-window → DEGRADED)
	// from a stale latch carried over from before it (pre-existing → eligible
	// for WARN_PRE_EXISTING_RECOVERED when live health is clean). This is the
	// window START — distinct from state INSTALL_TIMESTAMP, which is the end/
	// write time.
	validate.SetInstallWindowStart(time.Now())

	log.Info("nftban-installer %s starting (mode=%s, repair=%v)", version.Version, cfg.mode, cfg.repair)
	log.Debug("flags: rpm=%v takeover=%v force=%v dry-run=%v verbose=%v", cfg.rpm, cfg.takeover, cfg.force, cfg.dryRun, cfg.verbose)
	log.Debug("state-dir=%s log=%s", cfg.stateDir, cfg.logPath)

	// V125 R-2: Acquire exclusive non-blocking flock BEFORE any state
	// mutation. Prevents concurrent installer/update/takeover runs from
	// racing install_state writes (the operator-running-nftban-installer
	// + cron-scheduled-repair collision class). Lock file lives alongside
	// install_state so it shares the same state-dir lifecycle.
	//
	// Skipped during --dry-run per PR-22B contract: dry-run modes MUST
	// NOT mutate the filesystem. Creating the lock file (even to record
	// our PID) would violate the contract enforced by the Update and
	// Uninstall Canonization Gates (G3-U3 / G3-KS-SNAPSHOT). Dry-run is
	// inherently safe to run in parallel because no writes happen, so
	// the race the lock prevents cannot occur during dry-run.
	//
	// Lock is released explicitly before os.Exit at the end of main
	// (Go skips defers on os.Exit, so an explicit Release call is
	// required to avoid leaving the lock file's flock held until the
	// kernel reclaims it on process exit — defensive cleanup).
	var installerLock *lock.Lock
	if !cfg.dryRun {
		lockPath := state.LockFilePath(cfg.stateDir)
		var lockErr error
		installerLock, lockErr = lock.Acquire(lockPath)
		if lockErr != nil {
			log.Error("%v", lockErr)
			fmt.Fprintf(os.Stderr, "ERROR: %v\n", lockErr)
			os.Exit(75) // EX_TEMPFAIL — operator should retry after the holder exits
		}
		log.Debug("acquired installer lock: %s (pid %d)", lockPath, os.Getpid())
	} else {
		log.Debug("V125 R-2: installer lock skipped (--dry-run; PR-22B no-filesystem-mutation contract)")
	}

	// Global timeout context
	ctx, cancel := context.WithTimeout(context.Background(), globalTimeout)
	defer cancel()

	// Log the budget as structured evidence. Until this existed, a run could FAIL purely
	// by exhausting the budget while every operation inside it succeeded, and nothing on
	// the host recorded what the budget WAS — so `nftban support` could only report
	// UNKNOWN and an operator could not tell a false verdict from a real failure.
	// The text matches the collector's regex in cmd_support.sh (_support_installer_budget):
	//     global (budget|timeout)=[0-9]+[a-z]*
	// Changing this wording without updating that collector re-blinds the support bundle.
	installerDeadline, _ := ctx.Deadline()
	log.Info("%s", formatGlobalBudgetLine(globalTimeout, installerDeadline))

	// Handle signals
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		sig := <-sigCh
		log.Warn("received signal %s, shutting down", sig)
		cancel()
	}()

	exec := &executor.RealExecutor{}
	sf := state.NewStateFile(cfg.stateDir)
	// PR-22B: wire the dry-run flag into the state-file layer so that
	// Transition() is in-memory-only for every dry-run path, regardless
	// of which orchestrator invoked it. This closes the audit finding
	// that shared phase functions (phaseDetect in particular) persisted
	// install_state during update dry-run.
	sf.DryRun = cfg.dryRun

	// Read previous version before overwriting (for history tracking)
	previousVersion := ""
	if err := sf.Read(); err != nil && !os.IsNotExist(err) {
		log.Warn("could not read state file: %v", err)
	} else if err == nil {
		previousVersion = sf.Version
		cfg.recordedVersion = sf.Version
		log.Debug("previous state: %s (phase=%s, mode=%s, version=%s)", sf.State, sf.PhaseReached, sf.Mode, sf.Version)
	}

	// Set metadata
	sf.Mode = cfg.mode
	sf.Version = version.Version

	// Propagate --takeover flag to env so authority.Classify picks it up
	// v1.240: never downgrade an explicit NFTBAN_TAKEOVER=apply (plan confirmation) to "1".
	if cfg.takeover && os.Getenv("NFTBAN_TAKEOVER") == "" {
		os.Setenv("NFTBAN_TAKEOVER", "1")
	}

	// v1.98.x PR-14-pre: propagate source-install mode to phase data so
	// Prepare/Configure can branch into the source-install path when gated.
	// Package installs (cfg.source == false) leave these as zero-value and
	// never reach the gated code in phasePrepare/phaseConfigure.
	globalPhaseData.source = cfg.source
	globalPhaseData.sourceDir = cfg.sourceDir
	// PR-22B: propagate panel-auto-takeover to phase data so phaseDetect's
	// authority classifier honours the operator's explicit opt-in. Default
	// false — panel presence alone no longer implicitly approves takeover.
	globalPhaseData.panelAutoApprove = cfg.panelAutoTakeover
	// PR26.2: propagate --no-panel so the panel-survival assertion's
	// policy can opt out when the operator explicitly disables it.
	globalPhaseData.noPanel = cfg.noPanel
	// v1.120 (D-UPDATE-OPERATOR-SELF-BAN-GAP-001): propagate the operator-
	// session whitelist TTL. Default safety.DefaultSessionWhitelistTTL (30m)
	// already applied in parseFlags when --session-whitelist-ttl is unset.
	globalPhaseData.sessionWhitelistTTL = cfg.sessionWhitelistTTL
	// v1.223.0 verdict-truth: propagate the DATA test-injection carrier (nil in
	// production → default behavior byte-identical). Consumed by phaseValidate.
	globalPhaseData.inject = cfg.inject

	// v1.241: a source install is checked before anything is written (install_state and
	// update-history.json included), so a refusal leaves a working install working.
	if cfg.source && !cfg.dryRun && !cfg.repair && (cfg.mode == "install" || cfg.mode == "upgrade") {
		if err := sourcePreflight(exec, cfg.sourceDir, log); err != nil {
			log.Error("source install refused, no NFTBan file or service was changed: %v", err)
			if relErr := installerLock.Release(); relErr != nil {
				log.Warn("installer-lock release: %v", relErr)
			}
			os.Exit(state.ExitRefused)
		}
	}

	exitCode := run(ctx, exec, sf, cfg, log)

	// Write JSON update history (compatible with nftban update history --json).
	//
	// PR-22B boundary repair: history writes are gated on an explicit
	// allowlist of apply-terminal states AND the absence of --dry-run.
	//
	// PR-23 extension (Option A locked 2026-04-20): uninstall mode is
	// ALSO excluded. update-history.json has an install-centric status
	// vocabulary (success / install_fail / verify_fail) that cannot
	// truthfully represent uninstall success without misrepresenting
	// it as an install-success. A dedicated uninstall-history schema
	// is an explicit pre-PR-24 (or parallel) follow-up item; until
	// that lands, uninstall events are forensically visible only in
	// the installer log, and update-history.json stays clean of them.
	//
	// PR-24 extension: --mode=restore is ALSO excluded. The three
	// restore states (RESTORE_DECIDED / RESTORE_REFUSED /
	// RESTORE_INTENT_REQUIRED) all return IsApplyTerminal=false per
	// contract seed §7, so the existing allowlist gate already blocks
	// history writes for this mode. The explicit mode check here is
	// belt-and-braces defense in case a future edit inadvertently
	// marks a restore state apply-terminal.
	//
	// v1.234.0 R1: --reconcile-lifecycle is ALSO excluded — see historyWriteAllowed.
	if historyWriteAllowed(cfg, sf.State) {
		writeHistory(sf, cfg, previousVersion, hostname, log)
	}

	// Write run footer with final state for post-mortem
	log.RunFooter(string(sf.State), exitCode)

	// V125 R-2: Release the installer flock BEFORE os.Exit (Go skips
	// deferred calls on os.Exit, so explicit release is required to
	// guarantee the kernel sees the unlock before the process is gone).
	// Best-effort: any release error is logged but does NOT change the
	// installer exit code, since the lock will be released anyway when
	// the kernel reclaims the OFD on process exit.
	if relErr := installerLock.Release(); relErr != nil {
		log.Warn("installer-lock release: %v", relErr)
	}

	os.Exit(exitCode)
}

// systemIdentity returns hostname and OS identification for log headers.
func systemIdentity() (hostname, osInfo string) {
	hostname, _ = os.Hostname()
	if hostname == "" {
		hostname = "unknown"
	}

	// Read /etc/os-release for OS identification
	data, err := os.ReadFile("/etc/os-release")
	if err != nil {
		return hostname, "unknown"
	}
	for _, line := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(line, "PRETTY_NAME=") {
			osInfo = strings.Trim(strings.TrimPrefix(line, "PRETTY_NAME="), "\"")
			return hostname, osInfo
		}
	}
	return hostname, "unknown"
}

// run is the top-level orchestrator. Returns a process exit code.
func run(ctx context.Context, exec executor.Executor, sf *state.StateFile, cfg *config, log *logging.Logger) int {
	// v1.198.1 PR-B (D-V198-STICKY-DEGRADED-NO-RECOMMIT-PATH): restart-free
	// recompute of a stale DEGRADED install_state. Dispatched before every
	// install/upgrade/repair path because it neither installs nor restarts the
	// daemon — it only re-runs the LIVE post-install assertions and re-writes
	// install_state. Never marks COMMITTED unless every live assertion passes.
	if cfg.revalidate {
		return runRevalidate(ctx, exec, sf, cfg, log)
	}
	// v1.233.x Lane B. Dispatched beside revalidate because it shares the same
	// property: it neither installs nor restarts anything. It differs in what it
	// PROVES — see runReconcileLifecycle.
	if cfg.reconcileLifecycle {
		return runReconcileLifecycle(ctx, exec, cfg, log)
	}
	if cfg.repair {
		return runRepair(ctx, exec, sf, cfg, log)
	}
	// v1.100 PR-22 / PR-23 uninstall dispatch.
	//
	// flags.go validation (PR-23) guarantees exactly ONE of dryRun
	// or confirmMutation is true for --mode=uninstall, so this two-
	// branch routing is exhaustive:
	//
	//   --mode=uninstall --dry-run          → observational plan
	//   --mode=uninstall --confirm-mutation → authority release (PR-23)
	if cfg.mode == "uninstall" {
		if cfg.confirmMutation {
			return runUninstallApply(ctx, exec, sf, cfg, log)
		}
		return runUninstallDryRun(ctx, exec, sf, cfg, log)
	}
	// v1.100 PR-24 restore-policy-engine dispatch. Pure decision only;
	// performs NO kernel / service / filesystem mutation. flags.go
	// validates that --mode=restore is not combined with mutation flags.
	if cfg.mode == "restore" {
		return runRestoreDecide(ctx, exec, sf, cfg, log)
	}
	// v1.99 PR-16 (G3-U1/U2/U3/U4): update-mode dry-run short-circuits to
	// preflight + version-detect + plan render. No mutation — all apply
	// logic is deferred to PR-18 and reuses the rebuild pipeline per
	// INV-U-001. Install-mode dry-run falls through to the existing path
	// (behaviour preserved).
	if cfg.mode == "upgrade" && cfg.dryRun {
		return runUpdateDryRun(ctx, exec, sf, cfg, log)
	}
	// V125 R-4: --force safety gate on a COMMITTED state. The dispatch
	// paths below (runUpdateApply, runInstall) re-run all phases without
	// consulting install_state. On a healthy COMMITTED host, an accidental
	// `nftban-installer --mode=install --takeover --force` would re-trigger
	// Switch — re-flushing iptables, re-masking CSF if the operator
	// unmasked manually, re-rendering config — without operator intent
	// for that destruction.
	//
	// Gate placement is intentional:
	//   - AFTER repair (repair has its own COMMITTED no-op at line 344).
	//   - AFTER uninstall (operator IS intending to remove a COMMITTED install).
	//   - AFTER restore (decision-only, no mutation; flags.go also rejects
	//     --force with --mode=restore at line 237).
	//   - AFTER upgrade --dry-run (no mutation by design).
	//   - BEFORE runUpdateApply / runInstall, which ARE the mutating paths.
	//
	// Package-manager postinst paths (--rpm / --deb) do NOT pass --force
	// (verified: packaging/deb/postinst and packaging/build_nftban.sh RPM
	// spec invoke nftban-installer without --force), so legitimate package
	// upgrades on COMMITTED hosts are unaffected by this gate.
	//
	// --force alone still works for non-completed states (the typical
	// recovery path from StateFailedRebuild / StateFailedRender / etc.):
	// the helper shouldRefuseForceRecommit only refuses when ALL THREE
	// conditions hold (force=true AND state IN {COMMITTED, DEGRADED} AND
	// allowRecommit=false). V126 Lane A extends the gate-fire state set to
	// also include DEGRADED — chronic-DEGRADED hosts (e.g., lab2 with
	// D-DEG-1) are "completed-with-warnings" installs and need the same
	// destructive-re-run protection as COMMITTED hosts. Genuine failed
	// installs (StateFailedSwitch/Rebuild/Render/etc.) remain unguarded by
	// R-4 by design — --force is the legitimate recovery path there.
	if shouldRefuseForceRecommit(sf.State, cfg.force, cfg.allowRecommit) {
		fmt.Fprintf(os.Stderr, "error: --force on a %s install requires --allow-recommit confirmation.\n", sf.State)
		fmt.Fprintln(os.Stderr, "       this gate exists to prevent accidental destructive re-runs of a completed install.")
		fmt.Fprintln(os.Stderr, "       DEGRADED state means the install completed with non-fatal assertion failures —")
		fmt.Fprintln(os.Stderr, "       it is NOT a failed-install recovery scenario (use --repair for that).")
		fmt.Fprintf(os.Stderr, "       if you really want to re-run all phases on this %s host, add --allow-recommit.\n", sf.State)
		fmt.Fprintln(os.Stderr, "       if you intended to resume a failed install, use --repair instead of --force.")
		log.Error("V126 R-4: --force refused on %s state without --allow-recommit (use --repair to resume failed installs, or add --allow-recommit to confirm destructive re-run)", sf.State)
		return state.ExitRefused
	}

	// v1.99 PR-18 (G3-U5..U10): update apply orchestration. Thin sequencer
	// over rebuild + validator (see apply_contract.md). INV-U-001/002/003
	// enforced; no custom apply/recovery/authority logic introduced.
	//
	// Narrow gate: only operator-initiated `nftban update` routes here.
	// Package-manager post-upgrade hooks always pass --rpm or --deb
	// (see packaging/deb/postinst + packaging/build_nftban.sh RPM spec)
	// and continue through runInstall as today. PR-21 will unify the
	// paths once the shell rebuild is migrated.
	if cfg.mode == "upgrade" && !cfg.rpm && !cfg.deb {
		return runUpdateApply(ctx, exec, sf, cfg, log)
	}
	return runInstall(ctx, exec, sf, cfg, log)
}

// shouldRefuseForceRecommit is the V125 R-4 gate predicate, extended in V126
// Lane A. Returns true if the installer should refuse this run with
// ExitRefused because the operator passed --force on a completed-install
// state ({COMMITTED, DEGRADED}) without the --allow-recommit companion.
//
// Pure function over the three inputs; no I/O, no side effects. Extracted so
// the gate is testable without constructing a full run() context (executor,
// state file, logger, etc.).
//
// Refusal rule (all three must be true):
//  1. --force was passed
//  2. install_state is one of {COMMITTED, DEGRADED} (the "completed install"
//     states — install reached Validate phase; COMMITTED = clean,
//     DEGRADED = completed-with-non-fatal-assertion-failures)
//  3. --allow-recommit was NOT passed
//
// All other combinations return false (no refusal):
//   - --force alone on StateFailedSwitch / StateFailedRebuild / StateFailedRender /
//     StateFailedNoFirewall / StateFailedTakeover: allowed (legitimate recovery
//     path — the install never reached completion and re-running phases is the
//     supported way to recover)
//   - No --force on COMMITTED or DEGRADED: allowed (e.g., package-manager
//     postinst with --rpm/--deb passes no --force; routine package upgrades
//     unaffected)
//   - --force + --allow-recommit on COMMITTED or DEGRADED: allowed (explicit
//     operator intent)
//
// V126 Lane A change: extended the gate-fire set from {COMMITTED} to
// {COMMITTED, DEGRADED}. Rationale: a DEGRADED install completed all phases
// (Detect → Plan → Prepare → Switch → Configure → Validate) but ended with
// non-fatal assertion failures (e.g., chronic D-DEG-1 cascade on lab2). It
// is semantically closer to COMMITTED than to StateFailedRebuild. Operators
// running --force on a DEGRADED host without --allow-recommit are not on a
// legitimate failure-recovery path — they need the same explicit-authorization
// safety as COMMITTED hosts get. Failure-recovery flows (StateFailed*) are
// explicitly preserved unguarded; --force is the supported way to retry them.
//
// Scope: AUDIT_190_LIFECYCLE/V126_R4_DEGRADED_GATE_EXTENSION_SCOPE.md
// Reproduction: AUDIT_190_LIFECYCLE/V125_VALIDATE_LAB2_CLOSURE.md (lab2 chronic
// DEGRADED hit the gap during V125 validation; R-4 active test was
// inapplicable on DEGRADED state)
func shouldRefuseForceRecommit(currentState state.InstallState, force, allowRecommit bool) bool {
	return force &&
		(currentState == state.StateCommitted || currentState == state.StateDegraded) &&
		!allowRecommit
}

// runInstall runs all phases in order for a fresh install or upgrade.
func runInstall(ctx context.Context, exec executor.Executor, sf *state.StateFile, cfg *config, log *logging.Logger) int {
	// v1.98 Phase 2: Feature flag controls lifecycle bridge activation
	var lb *lifecycleBridge
	if cfg.lifecycle {
		log.Info("lifecycle_mode=canonized (NFTBAN_LIFECYCLE=on)")
		lb = newLifecycleBridge(cfg.mode, cfg.dryRun, log)
	} else {
		log.Info("lifecycle_mode=legacy (NFTBAN_LIFECYCLE=0)")
	}

	phases := []struct {
		phase state.Phase
		name  string
		fn    func(context.Context, executor.Executor, *state.StateFile, *logging.Logger) error
	}{
		{state.PhaseDetect, "Detect", phaseDetect},
		{state.PhasePrepare, "Prepare", phasePrepare},
		{state.PhaseSwitch, "Switch", phaseSwitch},
		{state.PhaseConfigure, "Configure", phaseConfigure},
		{state.PhaseValidate, "Validate", phaseValidate},
	}

	// lastRan is the phase that actually EXECUTED. The deadline check below runs when
	// ENTERING a phase, so the phase in hand has not started and must never be blamed.
	lastRan := "none"
	// budgetCredited is single-shot. A credit may be granted at most ONCE per run, and
	// only for an operation that has ALREADY RETURNED SUCCESSFULLY. Evaluating a credit
	// while an operation is still running would be unbounded by construction.
	budgetCredited := false

	for _, p := range phases {
		if ctx.Err() != nil {
			// An operation the installer deliberately exempts from the global budget
			// (switchop.Rebuild runs on context.Background() by policy, since 219bd781)
			// can consume the whole budget while succeeding. Failing the run for that is
			// a FALSE VERDICT: measured on a production host, a 318s rebuild returned
			// exit=0 against a 300s budget and the run was recorded FAILED_REBUILD with a
			// healthy firewall. Worse, ResumePhase(FAILED_REBUILD) = PhaseSwitch, so
			// --repair then re-runs the entire Switch phase, including another full
			// rebuild, to recover from a run in which nothing failed.
			d := decideOnExpiry(lastRan, p.name, &globalPhaseData, budgetCredited)
			if d.GrantCredit {
				budgetCredited = true
				log.Info("%s", d.Message)
				// A FRESH BOUNDED budget, never "no deadline". runInstall receives ctx but
				// not its cancel; derive one locally. The original deadline is already past.
				var freshCancel context.CancelFunc
				ctx, freshCancel = context.WithTimeout(context.Background(), postExemptBudget)
				defer freshCancel()
			} else {
				log.Error("%s", d.Message)
				// Transition returns a NON-NIL error for any failed state BY DESIGN — that
				// sentinel is what stops the phase runner — so non-nil here is expected and
				// is not itself a defect. It can ALSO carry a genuine WriteAtomic failure,
				// and that case is otherwise invisible: report() renders the IN-MEMORY
				// state, so a failed write would show the right verdict on screen and leave
				// the wrong one on disk — precisely the state-truth problem this change
				// exists to fix. Log it so the log carries what the state file may not.
				if err := sf.Transition(state.StateFailedRebuild, p.phase, d.Reason); err != nil {
					log.Debug("terminal transition returned: %v", err)
				}
				if lb != nil {
					lb.observeResult(sf)
				}
				return report(sf, log)
			}
		}
		lastRan = p.name

		log.Phase(p.name)
		if err := p.fn(ctx, exec, sf, log); err != nil {
			// V126.2 UX hotfix: for FAILED_AUTHORITY_ABORT only, suppress the cryptic
			// "[NFTBan ERROR] phase X failed: ..." stdout line because report() emits
			// the operator-friendly block. The internal log file still gets the error
			// via ErrorLogOnly so audit trail and diagnostic bundles are unchanged.
			// Non-ABORT failures preserve existing behavior (ERROR to stdout+log).
			// Scope: AUDIT_190_LIFECYCLE/V126_2_INSTALL_ABORT_UX_HOTFIX_SCOPE.md (REV 4).
			if sf.State == state.StateFailedAbort {
				log.ErrorLogOnly("phase %s failed: %v", p.name, err)
			} else {
				log.Error("phase %s failed: %v", p.name, err)
			}
			log.PhaseEnd(p.name)

			// V126.2: for FAILED_AUTHORITY_ABORT, skip the lifecycle bridge JSON
			// event emission to stderr (operator-noise). install_state and the
			// internal log file still capture the same outcome data, and the
			// friendly block in report() communicates the action path to the
			// operator. Lifecycle observers for non-ABORT failures are unchanged
			// so downstream consumers (CI dashboards, monitoring) continue to
			// receive their structured events.
			if lb != nil && sf.State != state.StateFailedAbort {
				if p.phase == state.PhaseDetect {
					lb.observeDetect(&globalPhaseData, sf)
					lb.observePlan(&globalPhaseData)
				}
				lb.observeResult(sf)
			}
			return report(sf, log)
		}

		// Lifecycle observations at phase boundaries (only when flag is on)
		if lb != nil {
			switch p.phase {
			case state.PhaseDetect:
				lb.observeDetect(&globalPhaseData, sf)
				lb.observePlan(&globalPhaseData)
			}
		}
	}

	// Record final lifecycle result (only when flag is on)
	if lb != nil {
		lb.observeResult(sf)
	}

	log.PhaseEnd("Validate")
	return report(sf, log)
}

// runRepair reads the state file and resumes from the last failed phase.
//
// v1.223.0 verdict-truth: takes *config so a DIRECT test call propagates the DATA
// test-injection carrier into globalPhaseData (production cfg.inject is nil, so
// this is a no-op assignment on every real run — behavior unchanged).
func runRepair(ctx context.Context, exec executor.Executor, sf *state.StateFile, cfg *config, log *logging.Logger) int {
	globalPhaseData.inject = cfg.inject
	log.Info("repair mode: current state is %s", sf.State)
	log.Debug("previous failure: %s (phase=%s)", sf.FailureReason, sf.PhaseReached)

	// Repair skips Prepare for most states, so this runs here for every state. It logs a
	// failure and changes neither the state nor the exit code.
	fhs.EnsureAuditorReports(exec, log)

	// v1.241: a record of another version means that the installer step of the installed version
	// did not run or did not finish. Nothing in that record is about this version, so there is no
	// phase to resume and no verdict to carry forward: the whole transaction runs.
	otherVersion := cfg.recordedVersion != "" && cfg.recordedVersion != version.Version

	// The rules are required unless the administrator switched NFTBan off ('nftban disable') or
	// this boot has the emergency bypass. Read before Detect, which can change it for this run.
	pd := &globalPhaseData
	resolveLifecycleMode(exec, pd, log)
	rulesRequired := !pd.nftbanDisabled && !pd.bypassActive

	startPhase := sf.State.ResumePhase()
	if sf.State == state.StateCommitted && !otherVersion {
		// The record is about the last transaction, not about the kernel now.
		if !rulesRequired {
			return reportOffByChoice(exec, pd, log)
		}
		if !pd.switchInvalid && readRules(exec) == rulesPresent {
			log.Info("system already COMMITTED, nothing to repair")
			return report(sf, log)
		}
		log.Warn("the install record is COMMITTED, but the NFTBan rules are not confirmed in the kernel")
		startPhase = state.PhaseValidate
	}
	if otherVersion {
		log.Info("the install record is of version %s, the installed version is %s: running the whole installer step", cfg.recordedVersion, version.Version)
		startPhase = state.PhaseDetect
		sf.Mode = "upgrade"
	}
	log.Info("resuming from phase %s", startPhase)
	log.StateChange(string(sf.State), "repair", fmt.Sprintf("resume_from=%s", startPhase))

	phases := []struct {
		phase state.Phase
		name  string
		fn    func(context.Context, executor.Executor, *state.StateFile, *logging.Logger) error
	}{
		{state.PhaseDetect, "Detect", phaseDetect},
		{state.PhasePrepare, "Prepare", phasePrepare},
		{state.PhaseSwitch, "Switch", phaseSwitch},
		{state.PhaseConfigure, "Configure", phaseConfigure},
		{state.PhaseValidate, "Validate", phaseValidate},
	}

	// Always run Detect first — later phases depend on distro/panel/conflict
	// detection results (e.g. Switch needs pd.distro for xt-compat cleanup).
	// Without this, repair from SWITCH/CONFIGURE/VALIDATE would crash on nil
	// distro because Detect was skipped.
	if startPhase != state.PhaseDetect {
		log.Phase("Detect")
		err := phaseDetect(ctx, exec, sf, log)
		if err != nil {
			log.Warn("detect during repair: %v (continuing)", err)
		}
		if (startPhase == state.PhaseConfigure || startPhase == state.PhaseValidate) &&
			!pd.enforcementSkipped() && readRules(exec) == rulesAbsent {
			// Configure and Validate load no rules. Prepare and Switch do, with the SSH protection
			// of a normal install.
			switch {
			case err != nil && sf.State == state.StateFailedAbort:
				return report(sf, log) // takeover refused, or its plan waits for the confirmation
			case err != nil: // nothing is loaded after a failed Detect; Validate gives the result
			case len(pd.conflicts) > 0 && pd.decision != authority.Takeover:
				// An earlier grant is not consent to load a drop policy next to a firewall that is
				// active now (Classify answers AMBIGUOUS there, not ABORT).
				pd.rulesHeld = "Another firewall is active (" + sf.Conflicts + "). --repair does not take over from it."
				pd.rulesHeldNext = "To approve the takeover: sudo NFTBAN_TAKEOVER=1 /usr/lib/nftban/bin/nftban-installer --repair"
			case !exec.ServiceActive("nftables"):
				// This is what 'nftban nftables stop' leaves. Who stopped it is not recorded.
				pd.rulesHeld = "nftables.service is not active. --repair does not start it."
				pd.rulesHeldNext = "To start the firewall: nftban nftables start"
			default:
				log.Info("the NFTBan rules are not in the kernel: resuming from phase %s to load them", state.PhasePrepare)
				startPhase = state.PhasePrepare
			}
			if pd.rulesHeld != "" {
				log.Warn("the NFTBan rules are not in the kernel. %s", pd.rulesHeld)
			}
		}
	}

	started := false
	lastName := ""
	lastRepairRan := "none"

	for _, p := range phases {
		if p.phase == startPhase {
			started = true
		}
		if !started {
			continue
		}

		if ctx.Err() != nil {
			// The install path writes a terminal state here; repair wrote NOTHING, leaving
			// whatever state was already on disk. That asymmetry means a repair killed by
			// the deadline is indistinguishable from a repair that never started. Name the
			// phase that RAN, as above, and record the outcome.
			log.Error("installer deadline expired during repair after phase %s; phase %s was not entered",
				lastRepairRan, p.name)
// Transition returns a NON-NIL error for any failed state BY DESIGN — that
			// sentinel is what stops the phase runner — so non-nil here is expected and
			// is not itself a defect. It can ALSO carry a genuine WriteAtomic failure,
			// and that case is otherwise invisible: report() renders the IN-MEMORY
			// state, so a failed write would show the right verdict on screen and leave
			// the wrong one on disk — precisely the state-truth problem this change
			// exists to fix. Log it so the log carries what the state file may not.
			if err := sf.Transition(state.StateFailedRebuild, p.phase, "repair_deadline_expired_after_"+lastRepairRan); err != nil {
				log.Debug("terminal transition returned: %v", err)
			}
			return report(sf, log)
		}
		lastRepairRan = p.name

		log.Phase(p.name)
		if err := p.fn(ctx, exec, sf, log); err != nil {
			// V126.2 UX hotfix: same FAILED_AUTHORITY_ABORT stdout suppression as
			// the normal-mode handler above. Repair mode CAN also produce
			// StateFailedAbort if conflicts reappear before takeover is approved
			// (the second --repair run on an unchanged-state host). Internal log
			// file unchanged via ErrorLogOnly.
			// Scope: AUDIT_190_LIFECYCLE/V126_2_INSTALL_ABORT_UX_HOTFIX_SCOPE.md (REV 4).
			if sf.State == state.StateFailedAbort {
				log.ErrorLogOnly("repair phase %s failed: %v", p.name, err)
			} else {
				log.Error("repair phase %s failed: %v", p.name, err)
			}
			log.PhaseEnd(p.name)
			return report(sf, log)
		}
		lastName = p.name
	}

	if lastName != "" {
		log.PhaseEnd(lastName)
	}
	// Last check, whatever ran above: no success without the rules in the kernel.
	if !rulesRequired && (sf.State == state.StateCommitted || sf.State == state.StateDegraded) {
		if sf.State == state.StateDegraded {
			log.Result("[NFTBan] Issues: %s", sf.FailureReason)
		}
		return reportOffByChoice(exec, pd, log)
	}
	if rulesRequired {
		if pd.rules = readRules(exec); pd.rules != rulesPresent && sf.State == state.StateCommitted {
			if err := sf.Transition(state.StateDegraded, state.PhaseValidate, "the NFTBan rules are not confirmed in the kernel"); err != nil {
				log.Debug("terminal transition returned: %v", err)
			}
		}
	}
	return report(sf, log)
}

// reportOffByChoice ends a --repair on a host where NFTBan is switched off. It changes nothing and
// is not a success: the host asked for a repair and has no protection from NFTBan.
func reportOffByChoice(exec executor.Executor, pd *phaseData, log *logging.Logger) int {
	what, next := "NFTBan is off by choice (NFTBAN_ENABLED=false).", "nftban enable"
	if pd.bypassActive {
		what, next = "NFTBan is off for this boot (kernel parameter nftban=disabled).", "reboot without that parameter"
	}
	log.Result("[NFTBan] %s --repair does not turn it on.", what)
	if readRules(exec) == rulesPresent {
		log.Result("[NFTBan] Rules loaded earlier are still in the kernel until the next reboot.")
	} else {
		log.Result("[NFTBan] NFTBan does not protect this host now.")
	}
	log.Result("[NFTBan] To turn it on: %s", next)
	return state.ExitRefused
}

// Phase implementations are in phases.go, wiring detect/render/switchop/services/validate.

// committedSummaryLine builds the operator-facing COMMITTED summary line.
//
// v1.160 PR-A (warning truth-accounting): COMMITTED means every phase committed
// and the validate assertions passed — it does NOT mean zero non-fatal warnings
// occurred. When warnings were tallied, the line says so (with the count and the
// log path to inspect) instead of the previous unconditional "no warnings".
// Pure function (no Logger dependency) so the wording is unit-testable.
func committedSummaryLine(warnCount int, logPath string) string {
	if warnCount == 0 {
		return "[NFTBan] Install/upgrade completed (state: COMMITTED, no warnings)."
	}
	noun := "warning"
	if warnCount != 1 {
		noun = "warnings"
	}
	return fmt.Sprintf(
		"[NFTBan] Install/upgrade completed (state: COMMITTED, with %d %s — non-fatal; see %s).",
		warnCount, noun, logPath,
	)
}

// reportDormant prints what the install did with competing firewalls that were installed but
// not active (v1.240, BUG-INSTALL-ABORTS-ON-INSTALLED-BUT-INACTIVE-UFW).
func reportDormant(log *logging.Logger) {
	for _, l := range globalPhaseData.dormantResult.Lines() {
		log.Result("[NFTBan] %s", l)
	}
	// v1.240 (BUG-INSTALL-TAKEOVER-ACTIVE-FIREWALL-NO-BACKUP): the backup written before takeover.
	if d := switchop.TakeoverBackupDir; d != "" {
		log.Result("[NFTBan] Backup of the firewall state before takeover: %s (restore commands in %s/RESTORE)", d, d)
	}
}

// report prints the final status and returns the process exit code.
func report(sf *state.StateFile, log *logging.Logger) int {
	log.Info("")

	switch sf.State {
	case state.StateCommitted:
		// v1.160 PR-A (warning truth-accounting): the v1.153 "no warnings"
		// wording was aspirational — COMMITTED is decided by validate
		// assertions, never by whether non-fatal warnings occurred, so the
		// summary used to claim "no warnings" even when WARN lines printed
		// (dns1 emitted two and still said "no warnings"). committedSummaryLine
		// now branches on log.WarnCount() so the clause matches reality, while
		// the COMMITTED/DEGRADED state selection itself is unchanged.
		log.Result("%s", committedSummaryLine(log.WarnCount(), log.LogPath()))
		log.Result("[NFTBan] State: COMMITTED")
		reportSessionWhitelistHint(sf, log)
		// v1.235 row 486: a disabled or bypassed run is COMMITTED on its disabled
		// invariants, never on runtime health; say so explicitly.
		if r := globalPhaseData.skipReason(); r != "" {
			log.Result("[NFTBan] %s", r)
		}
		reportDormant(log)
	case state.StateAppliedUnverified:
		emitAppliedUnverifiedBlock(sf, log)

	case state.StateDegraded:
		// v1.153 UX-T4 (message wording only): DEGRADED is the
		// committed-with-non-fatal-warnings outcome — say "with warnings"
		// explicitly so the operator-facing line is selected by the warning
		// outcome, not the bare success wording. (Flow unchanged: the state
		// machine still decides COMMITTED vs DEGRADED.)
		// Missing rules are not a warning: name that first, and below the command that helps.
		switch globalPhaseData.rules {
		case rulesAbsent:
			log.Result("[NFTBan] NOT COMPLETE: the NFTBan firewall rules are not loaded. NFTBan does not protect this host now.")
		case rulesUnknown:
			log.Result("[NFTBan] NOT COMPLETE: the kernel ruleset could not be read. It is unknown if NFTBan protects this host.")
		default:
			log.Result("[NFTBan] Install/upgrade completed with warnings (non-fatal).")
		}
		log.Result("[NFTBan] State: DEGRADED")
		reportSessionWhitelistHint(sf, log)
		reportDormant(log)
		if sf.FailureReason != "" {
			log.Result("[NFTBan] Issues: %s", sf.FailureReason)
		}
		log.Result("")
		log.Result("[NFTBan] Run:")
		log.Result("[NFTBan]   nftban support")
		log.Result("[NFTBan] to generate a diagnostic bundle and optionally submit it for review.")
		log.Result("")
		// v1.222.1 Lane 4 (BUG-INSTALLER-FAILED-UNIT-REMEDIATION-HARDCODED-BOTSCAN):
		// render per-unit remediation from the STRUCTURED failed-unit state
		// (SERVICES_FAILED + attribution) — the exact failed unit(s), never a
		// hardcoded nftban-botscan.service. A stale oneshot latch survives an
		// upgrade and --repair does NOT clear it, so surface reset-failed first.
		// v1.223.0 (BUG-DEGRADED-REPORT-FALSE-FAILED-UNIT-CLAIM): only when a unit
		// ACTUALLY failed. A resource-policy/verdict DEGRADED
		// (health_resource_policy_active) has an empty SERVICES_FAILED and must NOT
		// print "A failed NFTBan unit was detected" — that misdirects remediation.
		if len(splitUnits(sf.ServicesFailed)) > 0 {
			renderFailedUnitRemediation(sf, log)
		}
		// v1.131.4 (D-DEGRADED-REMEDIATION-CMD-BROKEN): use the full path —
		// `nftban-installer` is not on the operator's PATH (it lives under
		// /usr/lib/nftban/bin), so the bare form printed `command not found`.
		// Matches the full-path form already used by the FAILED-case siblings.
		// This run did not load the rules, so the same command again is not the next step.
		switch {
		case globalPhaseData.rules == rulesUnknown:
			log.Result("[NFTBan] Find the cause: nft list tables")
		case globalPhaseData.rules == rulesAbsent && globalPhaseData.rulesHeld != "":
			log.Result("[NFTBan] %s", globalPhaseData.rulesHeld)
			log.Result("[NFTBan] %s", globalPhaseData.rulesHeldNext)
		case globalPhaseData.rules == rulesAbsent:
			log.Result("[NFTBan] Load the rules: nftban firewall rebuild")
		default:
			log.Result("[NFTBan] To fix: /usr/lib/nftban/bin/nftban-installer --repair")
		}
		if globalPhaseData.rules != rulesPresent {
			log.Result("[NFTBan] Then check: nftban status")
		}
	case state.StateFailedAbort:
		// V126.2 UX hotfix: FAILED_AUTHORITY_ABORT gets a dedicated operator-friendly
		// block. Replaces the generic FAILED block (default case) which offered
		// `--repair` and `nftban firewall rebuild` as retry hints — both wrong for the
		// ABORT case (those apply to FAILED_RENDER / FAILED_REBUILD recovery).
		//
		// Also replaces the duplicate ABORTED block previously emitted by RPM/DEB
		// postinst scripts; the Go installer is now the single source of truth for
		// this message (postinst scripts shall not duplicate it).
		//
		// Critical correctness fixes from dns1 evidence + Gemini/ChatGPT review:
		//   - the recovery path is `nftban-installer --repair`, which handles the
		//     FAILED_AUTHORITY_ABORT state-machine resume. v1.242: the DEB postinst now fails with
		//     this state, so dpkg keeps the package unconfigured and `dpkg --configure -a` finishes
		//     it AFTER the repair. Before the repair it only ends here again.
		//   - PRIOR two-line `export NFTBAN_TAKEOVER=1 / sudo command` form was silently
		//     stripped by `sudoers env_reset` defaults. The inline `sudo VAR=value command`
		//     form survives env_reset.
		//
		// Scope: AUDIT_190_LIFECYCLE/V126_2_INSTALL_ABORT_UX_HOTFIX_SCOPE.md (REV 4)
		log.Result("")
		log.Result("════════════════════════════════════════════════════════════════════════════════")
		log.Result("[!] NFTBan Installation Paused: Existing Firewalls Detected")
		log.Result("════════════════════════════════════════════════════════════════════════════════")
		log.Result("")
		// v1.240 (FEAT-TAKEOVER-EXPLICIT-CHOICE-AND-ACCESS-PREVIEW): what the takeover request did
		// (backup, access-change preview, plan id, or why it stopped).
		if rep := globalPhaseData.takeoverReport; len(rep) > 0 {
			for _, l := range rep {
				log.Result("%s", l)
			}
			log.Result("")
		}
		log.Result("NFTBan found other firewall management software on this server:")
		log.Result("")
		if sf.Conflicts != "" {
			for _, c := range strings.Split(sf.Conflicts, ",") {
				c = strings.TrimSpace(c)
				if c != "" {
					log.Result("  • %s", c)
				}
			}
		} else {
			log.Result("  (detected conflicts could not be enumerated — check /var/log/nftban/installer.log)")
		}
		log.Result("")
		log.Result("For safety, NFTBan did not activate automatically.")
		log.Result("")
		log.Result("Running multiple firewall managers at the same time can cause rules to")
		log.Result("conflict or overwrite each other. In some cases, this can lock you out of")
		log.Result("the server.")
		log.Result("")
		log.Result("NFTBan is installed, but its firewall is NOT active yet.")
		log.Result("")
		log.Result("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
		log.Result("OPTION 1: Let NFTBan Take Control")
		log.Result("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
		log.Result("")
		log.Result("Use this option only if you want NFTBan to become the main firewall manager")
		log.Result("for this server.")
		log.Result("")
		log.Result("Run ONE of these single-line commands as root:")
		log.Result("")
		log.Result("   If you normally use sudo (most operators):")
		log.Result("       sudo NFTBAN_TAKEOVER=1 /usr/lib/nftban/bin/nftban-installer --repair")
		log.Result("")
		log.Result("   If you are already logged in as root (a # prompt):")
		log.Result("       NFTBAN_TAKEOVER=1 /usr/lib/nftban/bin/nftban-installer --repair")
		log.Result("")
		log.Result("This tells NFTBan:")
		log.Result("    \"I approve firewall takeover. Continue from where the install stopped.\"")
		log.Result("")
		log.Result("On a host where UFW is the only other firewall, this first step changes")
		log.Result("nothing: NFTBan writes a backup, prints which ports change access (UFW today")
		log.Result("vs the NFTBan policy, per port and IPv4/IPv6) and a plan id. UFW stays active.")
		log.Result("To apply the NFTBan policy, confirm that plan explicitly:")
		log.Result("       sudo NFTBAN_TAKEOVER=apply NFTBAN_TAKEOVER_CONFIRM=<plan id> /usr/lib/nftban/bin/nftban-installer --repair")
		log.Result("The plan id changes when the UFW rules or the NFTBan policy change.")
		log.Result("")
		log.Result("On a host with an active container runtime (Docker, containerd, Podman) the")
		log.Result("takeover stops after the backup: " + ContainerForwardWarning)
		log.Result("")
		log.Result("Otherwise NFTBan will then disable or clean up the conflicting firewall setup")
		log.Result("(after a verified backup) and activate its own nftables firewall.")
		// v1.241 (row 501): what the takeover changes and how SSH stays reachable, from
		// switchop.DisableConflicts (stop + disable + mask) and phaseSwitch steps 1 and 9
		// (InjectEmergencySSH before any service is stopped; HandOffEmergencySSH removes the
		// table only after switchop.SSHHandoffProven, otherwise it is kept).
		log.Result("Each conflicting service (for UFW: ufw.service) is stopped, disabled and masked.")
		sshPort := "the detected SSH port"
		if sf.SSHPort > 0 {
			sshPort = fmt.Sprintf("the detected SSH port (%d)", sf.SSHPort)
		}
		log.Result("SSH stays reachable: before any service is stopped, NFTBan loads a temporary")
		log.Result("nftables table (inet nftban_install_emergency) that accepts %s.", sshPort)
		log.Result("It is removed only after the kernel shows that port allowed by NFTBan's own")
		log.Result("rules; if that cannot be shown, the table is kept.")
		log.Result("")
		log.Result("The same command works on Debian/Ubuntu AND on RHEL/CentOS/AlmaLinux/Rocky —")
		log.Result("the installer binary is the same on every supported distribution.")
		log.Result("")
		log.Result("IMPORTANT — do not press Ctrl+C while it is running.")
		log.Result("    The takeover happens in phases (Detect → Prepare → Switch → Configure →")
		log.Result("    Validate). Interrupting it can leave the install in an intermediate state")
		log.Result("    requiring another --repair run.")
		log.Result("")
		log.Result("IMPORTANT — a package install or upgrade is reported as FAILED while NFTBan is")
		log.Result("    not active. First finish the takeover with the --repair command above.")
		log.Result("    Then, on Debian/Ubuntu, finish the package:")
		log.Result("        dpkg --configure -a")
		log.Result("    On RHEL/CentOS/AlmaLinux/Rocky there is nothing more to run.")
		log.Result("")
		log.Result("If this server is managed by a control panel such as DirectAdmin, cPanel,")
		log.Result("Plesk, or Webmin, make sure you understand which firewall currently protects")
		log.Result("the server before continuing.")
		log.Result("")
		log.Result("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
		log.Result("OPTION 2: Stop Here")
		log.Result("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
		log.Result("")
		log.Result("If you are not sure, stop here.")
		log.Result("")
		log.Result("No firewall takeover has been performed.")
		log.Result("Your existing firewall setup remains in control.")
		log.Result("NFTBan will remain installed but inactive until you approve takeover.")
		log.Result("On Debian/Ubuntu, each apt install, upgrade or remove then tries this package step")
		log.Result("again and ends with an error for nftban-core; the other packages are still")
		log.Result("processed. To end that without a takeover: apt-get remove nftban-core")
		log.Result("")
		log.Result("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
		log.Result("After Running Option 1: Verify Status")
		log.Result("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
		log.Result("")
		log.Result("NFTBan health (works on any Linux):")
		log.Result("    nftban version")
		log.Result("    systemctl is-active nftband")
		log.Result("    cat /var/lib/nftban/state/install_state")
		log.Result("")
		log.Result("Kernel-firewall actually applied (trust-but-verify):")
		log.Result("    nft list tables")
		log.Result("    nft list ruleset | grep -i nftban")
		log.Result("")
		log.Result("Optional package-state sanity (if you want extra reassurance):")
		log.Result("    Debian/Ubuntu:")
		log.Result("        dpkg -s nftban-core | grep -E \"Status|Version\"")
		log.Result("        apt-get check")
		log.Result("    RHEL/CentOS/AlmaLinux/Rocky:")
		log.Result("        rpm -q nftban-core")
		log.Result("        dnf check 2>&1 | head -5")
		log.Result("")
		log.Result("A healthy install should show:")
		log.Result("    nftband is active")
		log.Result("    INSTALL_STATE=COMMITTED")
		log.Result("    nft tables include: ip nftban, ip6 nftban")
		log.Result("    nft ruleset includes \"nftban\" rules")
		log.Result("")
		log.Result("════════════════════════════════════════════════════════════════════════════════")
	case state.StateRebuildRefusedBusy:
		// ⛔ v1.230.0 Gate 6R F2 — MEASURED ON lab3: this state used to print
		// "To retry: nftban-installer --repair". Executed live, the rebuild ran and
		// committed (generation 6 -> 7), but --repair resumes at SWITCH and skips the
		// boot-projection render, so projection_generated FAILED, the verdict was
		// NOT_CONVERGED and the host landed on DEGRADED, exit 1.
		//     AN INSTRUCTION THAT CANNOT REACH THE STATE IT PROMISES IS NOT A RECOVERY PATH.
		log.Result("[NFTBan] Install/upgrade did NOT complete.")
		log.Result("[NFTBan] State: %s", sf.State)
		log.Result("[NFTBan] The firewall rebuild was REFUSED because another convergence")
		log.Result("[NFTBan] operation held the lock. It never started, so EXISTING ENFORCEMENT")
		log.Result("[NFTBan] WAS LEFT UNCHANGED — the firewall you had is the firewall you have.")
		log.Result("[NFTBan] Convergence for this update was NOT performed and is still owed.")
		if sf.FailureReason != "" {
			log.Result("[NFTBan] Reason: %s", sf.FailureReason)
		}
		emitRecovery(sf.State, log)
	case state.StateFailedConfigInvalid:
		// v1.235 K2/K2-c (owner 2026-10-08): a CONFIGURATION failure, kept apart from the
		// protection state: nothing switch-dependent was changed by this run.
		log.Result("[NFTBan] Install/upgrade FAILED: the master switch NFTBAN_ENABLED is not usable.")
		log.Result("[NFTBan] State: %s", sf.State)
		if sf.FailureReason != "" {
			log.Result("[NFTBan] Reason: %s", sf.FailureReason)
		}
		log.Result("[NFTBan] Nothing switch-dependent was changed: the firewall that was running before is")
		log.Result("[NFTBan] still running (check: nftban status); no rules were loaded or removed, no units")
		log.Result("[NFTBan] changed, the boot projection was not published.")
		emitRecovery(sf.State, log)
	default:
		log.Result("[NFTBan] Install/upgrade FAILED.")
		log.Result("[NFTBan] State: %s", sf.State)
		if sf.FailureReason != "" {
			log.Result("[NFTBan] Reason: %s", sf.FailureReason)
		}
		emitRecovery(sf.State, log)
	}

	log.Info("state file: %s", sf.Path())
	log.Info("log file: %s", log.LogPath())
	log.Info("history: %s", history.DefaultHistoryPath)

	return sf.State.ExitCode()
}

// emitAppliedUnverifiedBlock is the SINGLE operator-facing authority for the
// APPLIED_UNVERIFIED terminal (v1.232.2).
//
// ⛔ IT EXISTS BECAUSE report() DOES NOT RUN ON THE PATH THAT PRODUCES THIS STATE.
// run() returns runUpdateApply's exit code directly; report() is only reached via
// runInstall / runRepair / runRevalidate. Measured on lab2: a real
// `nftban-installer --mode=upgrade` wrote APPLIED_UNVERIFIED and printed only the
// trailer — the whole operator block, RECOVERY_CLASS included, was dead code on the
// one path that can reach it. Factored into one function so the two call sites
// cannot drift into two different descriptions of one state.
func emitAppliedUnverifiedBlock(sf *state.StateFile, log *logging.Logger) {
	// ⛔ NEVER "completed". NEVER "COMMITTED". The mutation landed and the validator
	// passed, and that is ALL this run is entitled to say: convergence was never
	// evaluated on this path, so nothing here has observed that the kernel state this
	// transaction intended is the kernel state in force.
	log.Result("[NFTBan] Update APPLIED — convergence not certified by this transaction.")
	log.Result("[NFTBan] State: APPLIED_UNVERIFIED")
	log.Result("[NFTBan] CONVERGENCE_VERIFIED=%s", sf.ConvergenceVerified)
	log.Result("")
	log.Result("[NFTBan] What this means:")
	log.Result("[NFTBan]   The new files are installed and the validator passed.")
	log.Result("[NFTBan]   This run did NOT verify that the running firewall matches them.")
	log.Result("[NFTBan]   Enforcement may be correct — it has simply not been PROVEN by this run.")
	log.Result("")
	emitRecovery(sf.State, log)
	log.Result("")
	log.Result("[NFTBan] To inspect current enforcement: nftban status && nftban health")
}

// emitRecovery prints the recovery instruction for a state, declaring its
// RECOVERY_CLASS.
//
// ⛔ THE CLASS IS DERIVED, NOT WRITTEN HERE. state.InstallState.RecoveryClass() reads
// ResumePhase — the same function --repair itself uses — so this surface cannot promise
// a mechanism whose route to COMMITTED is not established. That is the whole point:
// the lab3 defect was prose that drifted away from what recovery actually does.
//
// ⛔ WORDED BY OPERATION, NOT BY PACKAGE MANAGER. report() does not receive the config
// and cannot RELIABLY determine whether this host came from dpkg or rpm, so no concrete
// package command is printed. A specific command may only ever be an ADDITIONAL HINT
// where the originating package manager is actually known — never the contract.
func emitRecovery(s state.InstallState, log *logging.Logger) {
	class := s.RecoveryClass()
	log.Result("[NFTBan] RECOVERY_CLASS=%s", class)
	switch class {
	case state.RecoveryRepair:
		log.Result("[NFTBan] To retry: /usr/lib/nftban/bin/nftban-installer --repair")
	default:
		log.Result("[NFTBan] To retry: re-run the normal NFTBan update/install transaction")
		log.Result("[NFTBan]   (a FULL transaction — preflight, render, rebuild, validate, converge).")
		// ⛔ THE REASON IS DERIVED, LIKE THE CLASS. This branch used to hardcode
		// "resumes at the switch phase and skips the boot-projection render" — true of
		// REBUILD_REFUSED_BUSY, FALSE of APPLIED_UNVERIFIED, which resumes at VALIDATE
		// and is refused for an entirely different reason. One surface printing a
		// reason the authority did not give it is exactly the drift RECOVERY_CLASS
		// exists to prevent.
		log.Result("[NFTBan] Do NOT use --repair for this state:")
		log.Result("[NFTBan]   %s.", s.RepairRefusalReason())
	}
}

// historyWriteAllowed is the SINGLE gate for update-history.json writes.
//
// ⛔ v1.234.0 R1 — --reconcile-lifecycle NEVER writes update-history.json, whatever
// its outcome. MEASURED package-native on DEB + RPM (v1.234 C1): the reconcile path
// is dispatched without main()'s StateFile, so main() recorded the state it had read
// BEFORE the reconcile — a successful REBUILD_REFUSED_BUSY -> COMMITTED reconcile was
// written as install_fail, a refused reconcile on a COMMITTED host as success, every
// entry as type "rpm" (no --deb/--rpm), and a --state-dir fixture COPY wrote into the
// REAL host history. The history is capped, so those entries evicted genuine updates.
//
// update-history.json is UPDATE-TRANSACTION history. A reconcile performs no package
// transaction, no rebuild, no reinstall and no restart; its durable audit authority is
// the lifecycle-reconcile forensic record. It is excluded FIRST, before any state is
// consulted, so no reconcile outcome can reach writeHistory.
func historyWriteAllowed(cfg *config, s state.InstallState) bool {
	if cfg.reconcileLifecycle {
		return false
	}
	return !cfg.dryRun && cfg.mode != "uninstall" && cfg.mode != "restore" && state.IsApplyTerminal(s)
}

// writeHistory writes a JSON entry to /var/lib/nftban/update-history.json
// compatible with `nftban update history --json`.
//
// PR-19 G3-U12 (history integrity): only StateCommitted is reported as
// success. Any other state — including non-terminal intermediate states
// from a timeout / signal mid-apply — maps to install_fail or
// verify_fail, never success. No coercion.
//
// PR-19 G3-U13 (source/package coherence): installType now has a
// "source" case. Source installs are no longer silently mislabeled as
// "rpm". Detection order: explicit --deb flag → "deb", explicit --source
// flag → "source", otherwise "rpm" (matches the RPM post-install hook
// default).
func writeHistory(sf *state.StateFile, cfg *config, previousVersion, hostname string, log *logging.Logger) {
	// Map state to history status — no success coercion for non-terminal
	// or non-committed states.
	status := historyStatusForState(sf.State)

	// Determine install type — source installs must not be silently
	// mislabeled as rpm/deb (G3-U13).
	installType := historyInstallType(cfg)

	// Duration from the recorded rebuild measurement.
	// ⛔ v1.230.0 Gate 6R: CONSULT THE REJECTION FIRST. A record whose FAILURE_REASON
	// asserts a non-zero exit beside REBUILD_EXIT_CODE=0 has been shown to disagree with
	// itself, and its duration is not a measurement either. Copying it into history would
	// propagate the fabricated value into a second artifact.
	durationSecs := int64(0)
	if sf.RebuildEvidenceUsable() {
		durationSecs = sf.RebuildDurationMs / 1000
	} else {
		log.Warn("rebuild evidence rejected, not copied into update history: %s", sf.RebuildEvidenceRejection())
	}
	if durationSecs == 0 {
		// Fallback: use wall clock from run start (captured in logger).
		durationSecs = 1
	}

	if previousVersion == "" {
		previousVersion = "none"
	}

	entry := history.NewEntry(previousVersion, sf.Version, status, installType, durationSecs, hostname)
	if err := history.WriteEntry("", entry); err != nil {
		log.Warn("failed to write update history: %v", err)
	} else {
		log.Debug("wrote history entry: %s -> %s status=%s type=%s", previousVersion, sf.Version, status, installType)
	}
}

// historyStatusForState maps an InstallState to the history status string
// without coercing non-committed states into success. Extracted from
// writeHistory so the mapping is unit-testable in isolation.
//
//	StateCommitted        → "success"
//	StateDegraded         → "verify_fail"
//	everything else       → "install_fail"  (including non-terminal
//	                                          intermediate states, which
//	                                          indicate the run was
//	                                          interrupted and never
//	                                          reached a terminal state)
func historyStatusForState(s state.InstallState) string {
	switch s {
	case state.StateCommitted:
		return history.StatusSuccess
	case state.StateDegraded:
		return history.StatusVerifyFail
	// v1.232.2: EXPLICIT arm. Without it APPLIED_UNVERIFIED fell through to the
	// default and was recorded as install_fail — asserting a failure for a
	// transaction whose mutation demonstrably succeeded.
	case state.StateAppliedUnverified:
		return history.StatusAppliedUnverified
	// v1.232.2: the failure states this mapper is meant to classify, named
	// explicitly so the default no longer has to guess for them.
	case state.StateFailedRebuild, state.StateFailedRender, state.StateFailedSSH,
		state.StateFailedAbort, state.StateFailedNoFirewall, state.StateFailedTakeover,
		state.StateRebuildRefusedBusy, state.StateRebuildNotExecuted,
		state.StateFailedPreflightDiskSpace, state.StateFailedConfigInvalid,
		// v1.232.2: the INTERMEDIATE states, named explicitly rather than being
		// swept up by a default. An interrupted apply (timeout / signal) leaves the
		// record on one of these, and "the installer stopped mid-flight" IS an
		// install failure — this is a KNOWN classification, not a guess, which is
		// exactly why it belongs in an arm and not in the fallback.
		state.StateFilesInstalled, state.StateDetectComplete, state.StatePrepareComplete,
		state.StateSwitchComplete, state.StateServicesComplete:
		return history.StatusInstallFail
	default:
		// ⛔ NOT install_fail. A state this mapper does not recognise is an
		// UNKNOWN, not a failure; defaulting to a verdict is how an unhandled
		// new state silently becomes a false factual claim in the history record.
		return history.StatusUnknownState
	}
}

// historyInstallType returns the install origin label for the history
// record. Priority: explicit --source > explicit --deb > explicit --rpm
// > default "rpm" (historical default for the RPM post-install hook).
//
// PR-19 G3-U13 fix: source installs were previously mislabeled as "rpm"
// because the switch only considered --deb and fell through to the
// hard-coded default.
func historyInstallType(cfg *config) string {
	switch {
	case cfg.source:
		return "source"
	case cfg.deb:
		return "deb"
	case cfg.rpm:
		return "rpm"
	default:
		// No package-manager flag passed — caller is either the RPM
		// post-install hook without the --rpm flag (legacy) or an
		// operator-initiated apply. Default to "rpm" preserves the
		// historical legacy behaviour; the history consumer can treat
		// this as "origin unknown" if stricter attribution is needed.
		return "rpm"
	}
}

// inheritedRuntimePathVars are path overrides lib/module_authority.sh exports to its own
// children. Their defaults moved in v1.239 (/run/nftban -> the root-only /run/nftban-writers).
// `nftban update` run by an OLDER CLI exports the old values, and they reach this installer
// through dnf/apt and the package scriptlet. The rebuild run from here then wrote the
// convergence generation (and plan records) under /run/nftban, and the convergence leg,
// which reads switchop.ConvergenceGenerationPath, reported UNKNOWN -> UNVERIFIED
// (reproduced 2026-12-05 on f2-u2204: v1.238.4 `nftban update` -> v1.239.2).
var inheritedRuntimePathVars = []string{"NFTBAN_PLAN_GENERATION_FILE", "NFTBAN_PLAN_RECORD_DIR"}

// scrubInheritedRuntimePaths unsets inheritedRuntimePathVars for this process and every
// command it runs, so the package's own defaults apply. Returns the names it removed.
func scrubInheritedRuntimePaths() []string {
	var removed []string
	for _, k := range inheritedRuntimePathVars {
		if _, ok := os.LookupEnv(k); ok {
			_ = os.Unsetenv(k)
			removed = append(removed, k)
		}
	}
	return removed
}

// exportedFunctionEnvPrefix/Suffix name an exported bash function in the environment
// (`export -f f` -> BASH_FUNC_f%%=() { ... }).
const (
	exportedFunctionEnvPrefix = "BASH_FUNC_"
	exportedFunctionEnvSuffix = "%%"
)

// scrubInheritedExportedFunctions unsets every exported bash function this process
// inherited, for this process and every command it runs. v1.238.x lib/module_authority.sh
// exports nftban_module_effective_enabled, nftban_plan_txn_begin, nftban_plan_txn_commit, ...
// whose own defaults are the pre-v1.239 /run/nftban paths. v1.239 cmd_firewall.sh loads its
// own module_authority.sh only when nftban_module_effective_enabled is not defined, so the
// inherited copies ran in the rebuild and wrote the generation to /run/nftban: UNVERIFIED
// even with the path variables unset (f2-u2204, 2026-12-06: v1.238.4 `nftban update` ->
// v1.239.3 candidate). No child of this installer needs a function from the caller.
// Returns the environment names it removed, sorted as os.Environ lists them.
func scrubInheritedExportedFunctions() []string {
	var removed []string
	for _, kv := range os.Environ() {
		k, _, _ := strings.Cut(kv, "=")
		if strings.HasPrefix(k, exportedFunctionEnvPrefix) && strings.HasSuffix(k, exportedFunctionEnvSuffix) {
			_ = os.Unsetenv(k)
			removed = append(removed, k)
		}
	}
	return removed
}

// logIgnoredInherited prints one line with the count; the names go to the log file only
// (v1.242 UPDATE-05: an update from v1.240 printed about 80 lines, one per function).
func logIgnoredInherited(log *logging.Logger, kind string, names []string) {
	if len(names) == 0 {
		return
	}
	log.Info("ignored %d %s inherited from the calling nftban process; this package uses its own (names: installer log)", len(names), kind)
	for _, k := range names {
		log.Debug("ignored inherited %s: %s", kind, k)
	}
}
