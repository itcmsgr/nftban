// =============================================================================
// NFTBan v1.75 - nftban-installer - CLI flag parsing
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftban-installer-flags"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="CLI flag definitions and environment variable overrides"
// meta:inventory.files="cmd/nftban-installer/flags.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars="NFTBAN_TAKEOVER, NFTBAN_INSTALLER_LOG, NFTBAN_LIFECYCLE, NFTBAN_SOURCE_DIR"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/safety"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

// config holds parsed CLI flags and environment variable overrides.
type config struct {
	// v1.228.0 Item 2 — read-only post-install verification (terminal mode).
	verifyInstallState bool
	detectExternal     bool
	expectedVersion    string
	notBefore          string

	mode          string // "install" or "upgrade"
	rpm           bool   // called from RPM %post
	deb           bool   // called from DEB postinst
	repair        bool   // resume from last failed phase
	recordedVersion string // INSTALL_VERSION of the record before this run (set by main, not a flag)
	force         bool   // re-run all phases ignoring state (V125 R-4 + V126 Lane A: requires --allow-recommit when state IN {COMMITTED, DEGRADED})
	allowRecommit bool   // V125 R-4 + V126 Lane A: companion to --force; explicit operator confirmation for re-running phases on a completed install state (COMMITTED or DEGRADED)
	revalidate    bool   // v1.198.1 PR-B (D-V198-STICKY-DEGRADED-NO-RECOMMIT-PATH): recompute install_state from LIVE post-install assertions only — no install, no daemon restart. DEGRADED→COMMITTED only if all live assertions pass; never masks a real failure.
	// v1.233.x Lane B: derive a REBUILD_REFUSED_BUSY record from PROVEN LIVE
	// REALITY. ⛔ Not a --force and not a hand-edit: it is strictly harder to
	// satisfy than either, and it mutates the RECORD ONLY.
	reconcileLifecycle bool
	takeover           bool   // approve takeover of conflicting firewalls
	dryRun             bool   // show what would happen without changes
	verbose            bool   // full diagnostic logging
	quiet              bool   // minimal output
	jsonOutput         bool   // machine-readable JSON output
	stateDir           string // override state directory
	logPath            string // override log file path
	showVersion        bool   // print version and exit
	lifecycle          bool   // v1.98: use canonized lifecycle flow (feature flag)
	source             bool   // v1.98.x PR-14-pre: source install (stage payload + users from repo tree)
	sourceDir          string // v1.98.x PR-14-pre: source tree root for --source (resolved in parseFlags)
	// v1.100 PR-22: uninstall scaffold flags. All plan-only in PR-22 —
	// no mutation code consumes these; they only influence the rendered
	// release plan.
	purge                     bool // --purge: stronger uninstall mode (preserves .conf.local by default)
	forceDeleteOperatorConfig bool // --force-delete-operator-config: with --purge, also delete .conf.local
	restorePriorAuthority     bool // --restore-prior-authority: opt into restoring pre-install external firewall (requires recorded prior state)
	// v1.100 PR-22B: panel-auto-takeover gate. Previously implicit: any
	// detected control panel (cPanel/Plesk/DA/etc.) silently auto-approved
	// takeover of conflicting firewalls. The audit flagged this as
	// "silent authority takeover" and scope-locked PR-22B to gate it
	// behind an explicit default-off flag. Operators that relied on the
	// prior behaviour must now pass --panel-auto-takeover.
	panelAutoTakeover bool // --panel-auto-takeover: allow panel presence to auto-approve takeover (default OFF)
	// v1.100 Amendment 2: --accept-orphan-nftban — explicit operator
	// intent for the narrow restore-from-orphan-NFTBan-on-DirectAdmin
	// path (contract.md §52–61). MUST be CLI argv only — no env-var
	// fallback, no config-file key, no implicit default. Activates the
	// G1/AuthorityNFTBan split's orphan-intent candidate row only when
	// combined with --panel-auto-takeover, Panel=DirectAdmin,
	// Authority=AuthorityNFTBan, Prior=NoRecord, and ALL §54.1
	// evidence rows true. Standalone or under any other classifier the
	// flag has zero effect — REFUSE remains.
	acceptOrphanNFTBan bool // --accept-orphan-nftban: explicit-intent CSF restore from orphan NFTBan on DirectAdmin (Amendment 2)
	// v1.100 PR-23: --confirm-mutation replaces the PR-22 auto-elevate
	// shim. --mode=uninstall now requires exactly one of:
	//   --dry-run          (observational plan)
	//   --confirm-mutation (authority release core)
	// Passing neither is refused; passing both is refused. This
	// eliminates the "safe by default" UX drift that the PR-22 scaffold
	// had to temporarily tolerate. The G3-UN-SHIM-LOCK CI gate catches
	// any regression that reintroduces an auto-elevate path while the
	// mutation code is present.
	confirmMutation bool // --confirm-mutation: authorize uninstall authority release (PR-23)
	// v1.100 PR26.2: --no-panel — operator opt-out of panel-survival
	// enforcement (PANEL-SURVIVAL-001). Default off. When set, the
	// panel-survival assertion still runs registered adapters for
	// diagnostic logging but never reports Fatal=true. The flag
	// exists so an operator on a host that legitimately runs without
	// nftban-panel integration (e.g., panel managed externally) can
	// proceed past install without an assertion failure they cannot
	// resolve. PR26.2 ships with an empty adapter registry — the
	// flag is a no-op until PR26.3 lands the first real adapter.
	noPanel bool // --no-panel: opt out of panel-survival enforcement
	// v1.120 (D-UPDATE-OPERATOR-SELF-BAN-GAP-001): --session-whitelist-ttl.
	// Bounds the lifetime of the auto-seeded operator SSH peer IP in
	// /etc/nftban/whitelist.d/00-session.conf. Default 30m via
	// safety.DefaultSessionWhitelistTTL. Set to 0 to disable the
	// auto-seed for the current run (operator can still use
	// `nftban firewall whitelist-session add` explicitly).
	sessionWhitelistTTL time.Duration // --session-whitelist-ttl: TTL for auto-seeded operator session entries
	// v1.223.0 verdict-truth: DATA test-injection carrier. NIL in production and
	// NEVER set by flag parsing — tests construct it directly on a *config to force
	// a deterministic health-resource tier and a fixture systemd-payload input
	// through the validation path (no mutable package global, no var-func seam).
	inject *assertionTestInjection
}

func parseFlags() *config {
	cfg := &config{}

	flag.StringVar(&cfg.mode, "mode", "", "Install mode: install or upgrade (required unless --repair)")
	flag.BoolVar(&cfg.rpm, "rpm", false, "Called from RPM %post")
	flag.BoolVar(&cfg.deb, "deb", false, "Called from DEB postinst")
	flag.BoolVar(&cfg.repair, "repair", false, "Resume from last failed phase")
	// v1.228.0 Item 2: read-only post-install verification. Terminal mode —
	// runs before logging, lock acquisition and every mutation path.
	flag.BoolVar(&cfg.verifyInstallState, "verify-install-state", false, "Read-only: verify the persisted install_state belongs to the CURRENT package transaction. Requires --expected-version and --not-before. Acquires no lock, writes nothing.")
	flag.BoolVar(&cfg.detectExternal, "detect-external", false, "Read-only: print the external-firewall classification (the installer's own) as JSON for `nftban enable` and `nftban health`. Acquires no lock, writes nothing.")
	flag.StringVar(&cfg.expectedVersion, "expected-version", "", "Version the package manager just installed (with --verify-install-state)")
	flag.StringVar(&cfg.notBefore, "not-before", "", "RFC3339Nano UTC timestamp captured immediately before invoking the installer (with --verify-install-state)")
	flag.BoolVar(&cfg.revalidate, "revalidate", false, "Recompute install_state from LIVE post-install assertions only (no install, no daemon restart). Transitions a stale DEGRADED → COMMITTED only when every live assertion passes (version match, validate clean, 0 failed nftban units, ip/ip6 tables, daemon active); otherwise leaves DEGRADED with the current live reason. Does not mask real failures.")
	flag.BoolVar(&cfg.reconcileLifecycle, "reconcile-lifecycle", false, "Derive a REBUILD_REFUSED_BUSY install_state from proven live reality (no rebuild, no reinstall; use with --dry-run to prove only)")
	flag.BoolVar(&cfg.force, "force", false, "Re-run all phases ignoring state")
	// V125 R-4 + V126 Lane A: companion safety flag for --force on a completed
	// install. When install_state is COMMITTED or DEGRADED, --force alone is
	// REFUSED (gate in cmd/nftban-installer/main.go::run); the operator must
	// add --allow-recommit to confirm explicit destructive intent. --force
	// alone still works for genuine failed-install states (StateFailedSwitch,
	// StateFailedRebuild, StateFailedRender, etc.) — re-running phases is the
	// supported recovery path there. V126 added DEGRADED to the gate-fire set
	// because a DEGRADED install completed all phases with non-fatal
	// assertion failures and is semantically "completed-with-warnings", not
	// a failed-install recovery scenario. Default OFF.
	flag.BoolVar(&cfg.allowRecommit, "allow-recommit", false, "Explicitly authorize re-running phases on a completed install state (V125 R-4 + V126 Lane A companion to --force). Required together with --force when install_state is COMMITTED or DEGRADED. DEGRADED state means the install completed with non-fatal assertion failures — it is still a completed install for safety-gate purposes. For genuine failed installs (StateFailedSwitch/Rebuild/Render/etc.) use --force without --allow-recommit (recovery flow) or use --repair to resume from last failed phase.")
	flag.BoolVar(&cfg.takeover, "takeover", false, "Approve takeover of conflicting firewalls (same as NFTBAN_TAKEOVER=1). UFW-only host: backup + access-change preview + plan id, UFW stays active; apply with NFTBAN_TAKEOVER=apply NFTBAN_TAKEOVER_CONFIRM=<plan id>. Active container runtime: stops after the backup")
	flag.BoolVar(&cfg.dryRun, "dry-run", false, "Show what would happen without changes")
	flag.BoolVar(&cfg.verbose, "verbose", false, "Full diagnostic logging")
	flag.BoolVar(&cfg.quiet, "quiet", false, "Minimal output")
	flag.BoolVar(&cfg.jsonOutput, "json", false, "Machine-readable JSON output")
	flag.StringVar(&cfg.stateDir, "state-dir", state.DefaultStateDir, "State directory path")
	flag.StringVar(&cfg.logPath, "log", logging.DefaultLogPath, "Log file path")
	flag.BoolVar(&cfg.showVersion, "version", false, "Print version and exit")
	// v1.98.x PR-14-pre: source-install support (gated behind --source; mutually
	// exclusive with --rpm / --deb). Enables user/group creation, payload staging
	// from a repo/tarball tree, and safety-whitelist seeding during Prepare/Configure.
	flag.BoolVar(&cfg.source, "source", false, "Source install from repo/tarball (stages payload from --source-dir). Mutually exclusive with --rpm and --deb.")
	flag.StringVar(&cfg.sourceDir, "source-dir", "", "Source tree root (repo clone or extracted tarball). Falls back to $NFTBAN_SOURCE_DIR then binary-relative discovery.")
	// v1.100 PR-22 uninstall flags (plan-only; no mutation in PR-22).
	flag.BoolVar(&cfg.purge, "purge", false, "Uninstall in purge mode (stronger deletion; preserves .conf.local unless --force-delete-operator-config is also set). Plan-only in PR-22.")
	flag.BoolVar(&cfg.forceDeleteOperatorConfig, "force-delete-operator-config", false, "With --purge, also delete .conf.local. Explicit destructive-intent flag. Plan-only in PR-22.")
	flag.BoolVar(&cfg.restorePriorAuthority, "restore-prior-authority", false, "Restore pre-install external firewall authority. Requires recorded prior-authority record. Plan-only in PR-22.")
	// v1.100 PR-22B: explicit panel-auto-takeover gate (see config field doc).
	flag.BoolVar(&cfg.panelAutoTakeover, "panel-auto-takeover", false, "Allow control-panel presence to auto-approve takeover of conflicting firewalls. Default OFF. Set explicitly to preserve pre-PR-22B behaviour.")
	// v1.100 Amendment 2: --accept-orphan-nftban — explicit-intent
	// orphan restore. CLI argv only; no env mirror; help text MUST NOT
	// include "force" or "override" (Amendment 2 §55).
	flag.BoolVar(&cfg.acceptOrphanNFTBan, "accept-orphan-nftban", false, "Explicit-intent CSF restore on a DirectAdmin host where NFTBan is the current authority and no prior-authority record exists. Requires --mode=restore AND --panel-auto-takeover AND DirectAdmin AND on-disk evidence that NFTBan previously took over from CSF. Without all preconditions the restore refuses (Amendment 2).")
	// v1.100 PR-23: --confirm-mutation — explicit uninstall mutation entry.
	flag.BoolVar(&cfg.confirmMutation, "confirm-mutation", false, "Authorize uninstall authority release (real kernel + service mutation). Required for --mode=uninstall without --dry-run. Mutually exclusive with --dry-run.")
	// v1.100 PR26.2: PANEL-SURVIVAL-001 opt-out.
	flag.BoolVar(&cfg.noPanel, "no-panel", false, "Opt out of PANEL-SURVIVAL-001 enforcement. Adapters still run for diagnostic logging but a detected-panel integration failure will NOT block StateCommitted on this run. Default OFF.")
	// v1.120 (D-UPDATE-OPERATOR-SELF-BAN-GAP-001): --session-whitelist-ttl.
	// Bounds the lifetime of the auto-seeded operator SSH peer IP in
	// /etc/nftban/whitelist.d/00-session.conf. Default is
	// safety.DefaultSessionWhitelistTTL (30m). Setting to 0 disables the
	// auto-seed for this run — the operator can still use
	// `nftban firewall whitelist-session add` explicitly.
	//
	// REMEDIATION NOTE (V120_PR_637_ORPHAN_AND_DEAD_CODE_AUDIT B-2):
	// the registration was missing in the initial V120 commit; absent
	// this line the field defaulted to zero, causing every auto-seeded
	// entry to be born expired (ExpiresAt = time.Now() + 0) and the
	// loader's shouldSkipDueToExpiresAt to drop it on first reload —
	// silently no-opping the D-UPDATE-OPERATOR-SELF-BAN-GAP-001 fix.
	flag.DurationVar(&cfg.sessionWhitelistTTL, "session-whitelist-ttl", safety.DefaultSessionWhitelistTTL,
		"TTL for auto-seeded operator session whitelist entries in /etc/nftban/whitelist.d/00-session.conf. "+
			"Default 30m (safety.DefaultSessionWhitelistTTL). Set to 0 to disable auto-seed for this run.")

	flag.Parse()

	// v1.228.0 Item 2 — verification mode selects control flow BEFORE the
	// installation-mode and package-family validation below.
	//
	// This is a reachability exemption, NOT a relaxation: verify mode still
	// enforces its own strict allowlist and required arguments (see
	// validateVerifyInvocation), so --verify-install-state combined with
	// --repair / --mode / --deb still fails with INVALID_INVOCATION.
	//
	// The verifier is deliberately independent of --deb/--rpm/--mode: the
	// persisted-state contract is identical across package families, so the
	// family cannot alter the verdict. Satisfying the existing parser with a
	// dummy --mode would blur exactly that independence.
	if cfg.verifyInstallState {
		validateVerifyInvocation(cfg)
		return cfg
	}
	// v1.241 C2: the same reachability exemption for the read-only classification mode.
	if cfg.detectExternal {
		validateDetectInvocation()
		return cfg
	}

	// Environment variable overrides
	if os.Getenv("NFTBAN_TAKEOVER") == "1" {
		cfg.takeover = true
	}
	if envLog := os.Getenv("NFTBAN_INSTALLER_LOG"); envLog != "" {
		cfg.logPath = envLog
	}
	// v1.100 PR-22B: env mirror for panel auto-takeover. Same default-off
	// policy — only "1" enables. Any other value (including unset) leaves
	// whatever the CLI flag supplied, which defaults to false.
	if os.Getenv("NFTBAN_PANEL_AUTO_TAKEOVER") == "1" {
		cfg.panelAutoTakeover = true
	}
	// v1.98 Phase 2: Canonized lifecycle feature flag
	// Default: ON. Set NFTBAN_LIFECYCLE=0 to use legacy path.
	cfg.lifecycle = os.Getenv("NFTBAN_LIFECYCLE") != "0"

	// v1.98.x PR-14-pre: Source-tree root resolution.
	// Priority: --source-dir > NFTBAN_SOURCE_DIR > binary-relative fallback.
	if cfg.source && cfg.sourceDir == "" {
		cfg.sourceDir = os.Getenv("NFTBAN_SOURCE_DIR")
	}
	if cfg.source && cfg.sourceDir == "" {
		// Derive from binary location: .../<srcdir>/bin/nftban-installer => sourceDir = <srcdir>
		if exe, err := os.Executable(); err == nil {
			cfg.sourceDir = filepath.Dir(filepath.Dir(exe))
		}
	}

	// Validate
	//
	// PR-22B audit finding N-1: --repair --dry-run must be refused. The
	// previous validation block was skipped entirely for repair mode,
	// so --dry-run was silently accepted even though phaseSwitch's nft
	// and systemctl calls still mutate. sf.DryRun=true suppresses only
	// state-file writes, not kernel/service mutation. Refuse rather
	// than silently proceed.
	if cfg.repair && cfg.dryRun {
		fmt.Fprintln(os.Stderr, "error: --repair --dry-run is not implemented in this release")
		fmt.Fprintln(os.Stderr, "       repair mode runs the full phase pipeline, which mutates kernel and service state.")
		fmt.Fprintln(os.Stderr, "       an honest repair dry-run is out of scope for v1.100 PR-22B.")
		fmt.Fprintln(os.Stderr, "       run --repair without --dry-run, or use --mode=upgrade --dry-run to preview an upgrade.")
		os.Exit(state.ExitFatal)
	}

	if !cfg.showVersion && !cfg.repair && !cfg.revalidate && !cfg.reconcileLifecycle {
		// v1.100 PR-24: --mode=restore — authority restoration policy
		// decision engine, and as of PR-25 the restore itself. Validation rules here
		// exist to keep the invocation surface tight per seed §2: the
		// engine consumes --restore-prior-authority / --panel-auto-
		// takeover as decision inputs; other execution-oriented flags
		// are rejected because they are meaningless (and risk misleading
		// the operator).
		if cfg.mode == "restore" {
			if cfg.confirmMutation {
				fmt.Fprintln(os.Stderr, "error: --confirm-mutation is not valid with --mode=restore")
				fmt.Fprintln(os.Stderr, "       --mode=restore has its own checks. When they allow it, it starts CSF and switches NFTBan off.")
				os.Exit(state.ExitFatal)
			}
			// Amendment 2 §55 — `--accept-orphan-nftban` is a
			// restore-mode-only flag. Reject early in any other mode.
			// (`cfg.mode == "restore"` here, but ANY mode other than
			// restore that received the flag must refuse before the
			// fall-through return below.)
			if cfg.dryRun {
				fmt.Fprintln(os.Stderr, "error: --dry-run is not valid with --mode=restore")
				fmt.Fprintln(os.Stderr, "       there is no preview: when its checks allow it, --mode=restore starts CSF and switches NFTBan off.")
				os.Exit(state.ExitFatal)
			}
			if cfg.takeover {
				fmt.Fprintln(os.Stderr, "error: --takeover is not valid with --mode=restore")
				os.Exit(state.ExitFatal)
			}
			if cfg.force {
				fmt.Fprintln(os.Stderr, "error: --force is not valid with --mode=restore")
				os.Exit(state.ExitFatal)
			}
			// V125 R-4: --allow-recommit is a companion to --force. It has
			// no meaning on its own and definitely no meaning for restore
			// mode (which doesn't accept --force in the first place).
			if cfg.allowRecommit {
				fmt.Fprintln(os.Stderr, "error: --allow-recommit is not valid with --mode=restore")
				fmt.Fprintln(os.Stderr, "       --allow-recommit is the V125 R-4 companion to --force; restore mode rejects --force.")
				os.Exit(state.ExitFatal)
			}
			if cfg.rpm || cfg.deb || cfg.source {
				fmt.Fprintln(os.Stderr, "error: package-origin flags (--rpm/--deb/--source) are not valid with --mode=restore")
				os.Exit(state.ExitFatal)
			}
			if cfg.purge || cfg.forceDeleteOperatorConfig {
				fmt.Fprintln(os.Stderr, "error: uninstall mode flags (--purge/--force-delete-operator-config) are not valid with --mode=restore")
				os.Exit(state.ExitFatal)
			}
			return cfg
		}
		if cfg.mode == "uninstall" {
			// PR-22B: flag combos that are only meaningful for uninstall
			// are validated here, because the uninstall block early-returns
			// before the general-validation block below.
			if cfg.forceDeleteOperatorConfig && !cfg.purge {
				fmt.Fprintln(os.Stderr, "error: --force-delete-operator-config requires --purge")
				fmt.Fprintln(os.Stderr, "       this flag is the escape hatch for deleting .conf.local during purge mode.")
				fmt.Fprintln(os.Stderr, "       it has no effect on remove mode and cannot be passed alone.")
				os.Exit(state.ExitFatal)
			}
			// v1.100 PR-23: auto-elevate shim REMOVED. The operator must
			// explicitly choose between:
			//
			//   --dry-run          : observational plan (zero mutation)
			//   --confirm-mutation : authority release core (real kernel
			//                        + service mutation)
			//
			// Passing neither is refused. Passing both is refused. This
			// replaces the PR-22 scaffold-era "safe by default" UX with
			// explicit consent, closing the audit-C regression seam. The
			// G3-UN-SHIM-LOCK CI gate verifies no auto-elevate path
			// coexists with uninstall mutation code.
			if !cfg.dryRun && !cfg.confirmMutation {
				fmt.Fprintln(os.Stderr, "error: --mode=uninstall requires exactly one of --dry-run OR --confirm-mutation")
				fmt.Fprintln(os.Stderr, "       --dry-run          : render the release plan, make no changes")
				fmt.Fprintln(os.Stderr, "       --confirm-mutation : release nftban authority (real kernel + service mutation)")
				fmt.Fprintln(os.Stderr, "       explicit consent is required — silent default behaviour was removed in PR-23.")
				os.Exit(state.ExitFatal)
			}
			if cfg.dryRun && cfg.confirmMutation {
				fmt.Fprintln(os.Stderr, "error: --dry-run and --confirm-mutation are mutually exclusive")
				fmt.Fprintln(os.Stderr, "       one asks for a plan; the other authorises mutation. Pick one.")
				os.Exit(state.ExitFatal)
			}
			return cfg
		}
		if cfg.mode != "install" && cfg.mode != "upgrade" {
			fmt.Fprintf(os.Stderr, "error: --mode must be 'install', 'upgrade', 'uninstall', or 'restore' (got %q)\n", cfg.mode)
			fmt.Fprintf(os.Stderr, "usage: nftban-installer --mode=install|upgrade|uninstall|restore [flags]\n")
			fmt.Fprintf(os.Stderr, "       nftban-installer --repair [flags]\n")
			os.Exit(state.ExitFatal)
		}

		// v1.100 PR-22B: install dry-run is REFUSED, not silently
		// proceeding to real install. Until an honest install dry-run
		// orchestrator lands (deferred — out of PR-22B scope), the flag
		// combination has no truthful meaning and must be rejected. This
		// closes the audit finding that --mode=install --dry-run silently
		// executed all five mutating phases.
		//
		// PR-22B does not add install preview capability; it removes
		// false dry-run semantics by refusing unsupported install dry-run
		// invocations.
		if cfg.mode == "install" && cfg.dryRun {
			fmt.Fprintln(os.Stderr, "error: --mode=install --dry-run is not implemented in this release")
			fmt.Fprintln(os.Stderr, "       an honest install dry-run orchestrator is out of scope for v1.100 PR-22B")
			fmt.Fprintln(os.Stderr, "       run without --dry-run to execute install, or use --mode=upgrade --dry-run to preview an upgrade")
			os.Exit(state.ExitFatal)
		}

		// --takeover --dry-run is incoherent: dry-run is observational,
		// takeover is an explicit mutation consent. Reject rather than
		// silently drop either meaning.
		if cfg.takeover && cfg.dryRun {
			fmt.Fprintln(os.Stderr, "error: --takeover cannot be combined with --dry-run")
			fmt.Fprintln(os.Stderr, "       --takeover authorises mutation; --dry-run refuses it. Pick one.")
			os.Exit(state.ExitFatal)
		}
	}

	// --rpm and --deb are mutually exclusive package-origin flags. The
	// dispatcher in main.go routes differently for each; setting both
	// would silently pick one and ignore the other.
	if cfg.rpm && cfg.deb {
		fmt.Fprintln(os.Stderr, "error: --rpm and --deb cannot both be set")
		os.Exit(state.ExitFatal)
	}

	// PR-23: --confirm-mutation has no meaning outside --mode=uninstall.
	// Reject explicitly so operators don't get a silent no-op or a
	// nonsense interaction with install/upgrade takeover semantics.
	if cfg.confirmMutation && cfg.mode != "uninstall" {
		fmt.Fprintln(os.Stderr, "error: --confirm-mutation is only valid with --mode=uninstall")
		os.Exit(state.ExitFatal)
	}

	// Amendment 2 §55: --accept-orphan-nftban is restore-mode only.
	// Reject explicitly so operators don't get a silent no-op in
	// install / upgrade / uninstall.
	if cfg.acceptOrphanNFTBan && cfg.mode != "restore" {
		fmt.Fprintln(os.Stderr, "error: --accept-orphan-nftban is only valid with --mode=restore")
		os.Exit(state.ExitFatal)
	}

	// --source is mutually exclusive with packaging-origin flags.
	if cfg.source && (cfg.rpm || cfg.deb) {
		fmt.Fprintln(os.Stderr, "error: --source cannot be combined with --rpm or --deb")
		os.Exit(state.ExitFatal)
	}

	// --source requires a resolvable source directory.
	if cfg.source && cfg.sourceDir == "" {
		fmt.Fprintln(os.Stderr, "error: --source requires --source-dir, $NFTBAN_SOURCE_DIR, or a discoverable binary location")
		os.Exit(state.ExitFatal)
	}

	// v1.100 PR-22B: --force-delete-operator-config only has meaning with
	// --purge (it is the escape hatch that allows the purge mode to also
	// delete .conf.local, the operator-owned override file). Passing it
	// alone previously caused modeFromFlags to silently drop it, which
	// obscured the operator's intent. Reject explicitly.
	if cfg.forceDeleteOperatorConfig && !cfg.purge {
		fmt.Fprintln(os.Stderr, "error: --force-delete-operator-config requires --purge")
		fmt.Fprintln(os.Stderr, "       this flag is the escape hatch for deleting .conf.local during purge mode.")
		fmt.Fprintln(os.Stderr, "       it has no effect on remove mode and cannot be passed alone.")
		os.Exit(state.ExitFatal)
	}

	return cfg
}
