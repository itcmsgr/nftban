// =============================================================================
// NFTBan v1.76.0 - nftban-installer - Phase Implementations
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftban-installer-phases"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Phase implementations wiring detect/render/switchop/services/validate"
// meta:inventory.files="cmd/nftban-installer/phases.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package main

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/configloader"
	"github.com/itcmsgr/nftban/internal/feeds"
	"github.com/itcmsgr/nftban/internal/healthresource"
	"github.com/itcmsgr/nftban/internal/installer/authority"
	"github.com/itcmsgr/nftban/internal/installer/deps"
	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/extfw"
	"github.com/itcmsgr/nftban/internal/installer/fhs"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/panelfw"
	"github.com/itcmsgr/nftban/internal/installer/payload"
	"github.com/itcmsgr/nftban/internal/installer/preflight"
	"github.com/itcmsgr/nftban/internal/installer/render"
	"github.com/itcmsgr/nftban/internal/installer/safety"
	"github.com/itcmsgr/nftban/internal/installer/services"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
	"github.com/itcmsgr/nftban/internal/installer/users"
	"github.com/itcmsgr/nftban/internal/installer/validate"
	"github.com/itcmsgr/nftban/pkg/version"
)

// phaseData holds state accumulated across phases (detect→prepare→switch etc.)
// Stored on the config struct or passed via state file fields.
type phaseData struct {
	// Policy-exempt operation record. switchop.Rebuild runs on context.Background()
	// by policy (219bd781), so it can outlive the installer's global budget while
	// succeeding. Recording that here lets the phase loop distinguish "the budget was
	// consumed by an exempt operation that SUCCEEDED" from a genuine expiry, instead of
	// failing a run in which nothing failed.
	exemptOpName      string
	exemptOpDuration  time.Duration
	exemptOpSucceeded bool

	sshPort   int   // primary SSH port (back-compat scalar; used by InjectEmergencySSH, AssertSSHInLiveSet, assertions, lifecycle bridge)
	sshPorts  []int // v1.125 R-1: ALL detected sshd listener ports (primary first). len(sshPorts) >= 1 once phaseDetect completes; len > 1 on multi-port hosts (e.g., sshd on :22 + :55000). Passed to RenderNftablesConfMultiPort so the firewall allow-set covers every detected port (closes dns2-class lockout vector).
	panel     detect.PanelType
	conflicts []detect.Conflict
	decision  authority.Decision
	distro    *detect.DistroInfo
	ctLimits  detect.CTLimits
	// bootProjectionReady — v1.229.13 Lane 3D.3. TRUE only when the authoritative
	// boot-projection render SUCCEEDED IN THIS RUN. Never derived from os.Stat /
	// FileExists / mtime / size: a stale artifact from a previous run exists but was
	// not established, and telling those apart is the entire point of this signal.
	bootProjectionReady bool
	// rules: the NFTBan rules in the kernel, read when a run does not end well and at the end of
	// every repair. Read by report(). The zero value means present or not read.
	rules rulesState
	// rulesHeld: the rules are absent and --repair did not load them, with the reason and the next
	// command for the operator.
	rulesHeld, rulesHeldNext string
	// v1.98.x PR-14-pre: source-install fields. Populated from cfg in main()
	// before phases run. When source is true, Prepare and Configure take
	// additional branches for user/group creation, payload staging from
	// sourceDir, and safety-whitelist seeding. Package installs leave these
	// as zero-value and never reach the gated code.
	source    bool
	sourceDir string
	// v1.242: --takeover or --panel-auto-takeover was given. They have no effect on an
	// installation any more; the refusal says so.
	takeoverAsked bool
	// v1.100 PR26.2: PANEL-SURVIVAL-001 opt-out. Propagated from
	// cfg.noPanel in main(). When true, the panel-survival assertion
	// returns Fatal=false even on adapter failure (operator has
	// explicitly accepted the risk).
	noPanel bool
	// v1.120 (D-UPDATE-OPERATOR-SELF-BAN-GAP-001): operator-session
	// whitelist TTL. Propagated from cfg.sessionWhitelistTTL in main().
	// Default 30m (safety.DefaultSessionWhitelistTTL). Used by
	// phaseConfigure's AddSessionWhitelist call to bound the auto-seeded
	// operator SSH peer entry.
	sessionWhitelistTTL time.Duration
	// v1.241 UX-OPERATOR-IP-ONLY-SESSION-WHITELISTED-NO-PERMANENT-HINT: the operator
	// SSH address seeded into 00-session.conf in THIS run ("" when not seeded).
	// Read only by report() for the fresh-install hint; never written anywhere.
	sessionWhitelistedIP string
	// v1.222.1 HEALTH-OOM Lane 2: the structured health-resource reconciliation
	// verdict produced in phaseConfigure and consumed by the phaseValidate
	// health_resource_policy_active assertion (single policy path).
	healthResource healthresource.Verdict
	// v1.228.5: durable whitelist convergence verdict from the SOLE installer
	// convergence authority (services.SyncWhitelist, post-daemon). nil = converged.
	// The pre-daemon rebuild explicitly DEFERS this projection, so if it also fails
	// here the durable whitelist.d layer - including the operator session IP - is
	// unprojected and the install must NOT be reported as fully healthy.
	whitelistSyncErr error
	// v1.223.0 verdict-truth: per-call DATA test-injection carrier (nil in
	// production; never set by flag parsing). Propagated from cfg.inject in main().
	// phaseValidate consults it (nil-safe) to source the systemd-payload assertion
	// inputs and to force a deterministic health-resource tier for the resolver.
	inject *assertionTestInjection

	// v1.235 row 486 (owner U1 / R-DEC / D4): lifecycle mode, resolved once per
	// run (resolveLifecycleMode). While NFTBan is DISABLED (stored choice) or the
	// per-boot EMERGENCY BYPASS is active, the installer still updates files but
	// never loads rules, never starts/enables NFTBan units and never changes
	// nftables.service enablement. The three early-boot guard units are enabled
	// in every mode.
	lifecycleResolved bool
	nftbanDisabled    bool
	bypassActive      bool
	// v1.235 K2 / K2-c: NFTBAN_ENABLED is neither on nor off: INVALID (a declared value that is
	// not a switch word) or UNKNOWN (services.conf present but unreadable). Nothing
	// switch-dependent changes (no rule load, no unit change, no boot projection publish) and
	// the run ends FAILED, never COMMITTED or DEGRADED ("completed with warnings").
	switchInvalid     bool
	switchInvalidWhat string
	// v1.241 C1 (owner GO 2026-12-16, option A): container runtimes Detect attributed as
	// compatible coexistence, and whether this run installed INACTIVE because of them
	// (no NFTBan forward chain loaded: discovery is not authorization; activation is the
	// admin's `nftban enable` under commit-confirm).
	coexistence       []string
	containerPrepared bool

	// v1.240 (BUG-INSTALL-ABORTS-ON-INSTALLED-BUT-INACTIVE-UFW): installed-but-inactive ufw /
	// firewalld (not conflicts: they enforce nothing). Only reported.
	dormant []extfw.Dormant

	// v1.242 (owner 2026-12-29): the other firewalls and Fail2ban on this host, running or set to
	// start at boot. conflictInactive: this run installs INACTIVE because of them (same way as
	// containerPrepared). guide: the text for the administrator, with the result of the backup.
	others           []string
	conflictInactive bool
	guide            []string
	// gaveBack: --mode=restore of an earlier version started another firewall and took NFTBan out
	// of service (gaveFirewallBack). Such a host is not activated by an update.
	gaveBack bool
	// checkFailed: the shell check for other programs could not run (shellLook).
	checkFailed bool
	// rulesWereLoaded: --repair of an installation that had come as far as its rules. Beside
	// another firewall it is refused; the stored choice of the administrator is not changed.
	rulesWereLoaded bool
}

// nftbanLibDir is the installed library tree (the staged copy phaseSwitch runs after).
const nftbanLibDir = "/usr/lib/nftban"

// recordContainerPrepared writes NFTBAN_ENABLED=false through the ONE existing writer of the
// stored choice (_nftban_set_config: conf.d/services.conf.local; `nftban enable` sets it back
// to true). v1.241 C1 option A: no new state. v1.242: also for an installation beside another firewall.
func recordContainerPrepared(exec executor.Executor) error {
	r := exec.Run("bash", "-c", `source "$1/lib/service_control.sh" && _nftban_set_config NFTBAN_ENABLED false`, "_", nftbanLibDir)
	if r.ExitCode != 0 {
		return fmt.Errorf("the inactive install could not be recorded (NFTBAN_ENABLED=false): %s", strings.TrimSpace(r.Stderr))
	}
	return nil
}

// enforcementSkipped reports whether this run must not touch the firewall or
// start/enable NFTBan units (disabled stored choice or emergency bypass).
func (pd *phaseData) enforcementSkipped() bool {
	return pd.bypassActive || pd.nftbanDisabled || pd.switchInvalid
}

// allSSHPorts are the SSH ports of this run: all that were detected, else the primary one.
func (pd *phaseData) allSSHPorts() []int {
	if len(pd.sshPorts) == 0 && pd.sshPort > 0 {
		return []int{pd.sshPort}
	}
	return pd.sshPorts
}

// skipReason is the operator-facing terminal reason for a run that skipped
// enforcement. Empty when enforcement was not skipped.
func (pd *phaseData) skipReason() string {
	switch {
	case pd.bypassActive:
		return "EMERGENCY BYPASS ACTIVE (kernel nftban=disabled): files updated, no rules loaded, no units started; reboot without the parameter"
	case pd.switchInvalid:
		return "NFTBan master switch is " + pd.switchInvalidWhat + ": nothing switch-dependent was changed (no rules loaded or removed, no units changed, boot projection not published)"
	case pd.checkFailed:
		return "the check for other firewalls could not run: NFTBan installed INACTIVE (stored choice NFTBAN_ENABLED=false)"
	case pd.conflictInactive && len(pd.others) == 0:
		return "an earlier restore gave the firewall back to another program: NFTBan stays INACTIVE (stored choice NFTBAN_ENABLED=false)"
	case pd.conflictInactive:
		return "also on this server: " + strings.Join(pd.others, ", ") + ": NFTBan installed INACTIVE (stored choice NFTBAN_ENABLED=false)"
	case pd.containerPrepared:
		return "container runtime detected (" + strings.Join(pd.coexistence, ", ") + "): NFTBan installed INACTIVE (stored choice NFTBAN_ENABLED=false). Review: nftban firewall forward status — then activate: nftban enable (commit-confirm; rolled back unless confirmed)"
	case pd.nftbanDisabled:
		return "NFTBan is disabled (stored choice): files updated; firewall not applied — run 'nftban enable'"
	}
	return ""
}

// resolveLifecycleMode reads the stored master switch and the kernel bypass
// once per run. Called at the start of every phase that can mutate the
// firewall or units, so a repair/resume that skips phaseDetect still gets it.
// An UNREADABLE stored choice is UNKNOWN (K2-c, owner 2026-10-08): it is read neither as
// "enabled" nor as "disabled"; it takes the INVALID path (nothing switch-dependent changes).
func resolveLifecycleMode(exec executor.Executor, pd *phaseData, log *logging.Logger) {
	if pd.lifecycleResolved {
		return
	}
	pd.lifecycleResolved = true
	pd.bypassActive = services.EmergencyBypassActive(exec)
	st, raw, file, _ := services.MasterSwitchState(exec, fhs.EtcDir)
	pd.nftbanDisabled = st == configloader.SwitchOff
	pd.switchInvalid = st == configloader.SwitchInvalid || st == configloader.SwitchUnknown
	if pd.switchInvalid {
		pd.switchInvalidWhat = configloader.SwitchProblem(st, raw, file)
	}
	switch {
	case pd.bypassActive:
		log.Warn("EMERGENCY BYPASS ACTIVE (kernel parameter nftban=disabled): this run updates files only — no rule load, no render-boot, no unit start/enable, nftables.service untouched")
	case pd.switchInvalid:
		log.Error("%s", pd.skipReason())
	case pd.nftbanDisabled:
		log.Info("NFTBan is DISABLED (stored choice NFTBAN_ENABLED=false): this run updates files and keeps the boot projection inert — no rule load, no unit start/enable, nftables.service untouched")
	}
}

// globalPhaseData is set by phaseDetect and consumed by later phases.
// This is intentionally package-level since phases run sequentially in a single process.
var globalPhaseData phaseData

// phaseNames is the canonical set of installer phase identifiers used for the
// greppable [PHASE] boundary markers (v1.156 PR-C). The strings are stable,
// lowercase, and MUST match the phase function set 1:1 (phaseDetect →
// "detect", phasePrepare → "prepare", phaseSwitch → "switch",
// phaseConfigure → "configure", phaseValidate → "validate"). The parity test
// (phase_markers_test.go) fails if a phase function is added/removed without
// updating this set, so a new phase cannot silently ship without markers.
var phaseNames = []string{
	"detect",
	"prepare",
	"switch",
	"configure",
	"validate",
}

// phaseStartMarker / phaseEndMarker are logging-string-only boundary markers
// written to installer.log so post-mortem tooling can grep phase boundaries
// (e.g. `grep '\[PHASE\] switch' installer.log`). They emit NO control-flow
// effect — purely an Info log line. "start" is emitted at the top of each
// phase function; "end" only on the successful terminal return (an error
// transition deliberately leaves no "end" marker, which is itself a signal
// that the phase did not complete).
func phaseStartMarker(log *logging.Logger, name string) {
	log.Info("[PHASE] %s start", name)
}

func phaseEndMarker(log *logging.Logger, name string) {
	log.Info("[PHASE] %s end", name)
}

// persistFailedUnits (v1.222.1 Lane 4) writes the STRUCTURED, canonical,
// injection-safe fatal failed-unit set into install_state (SERVICES_FAILED +
// pre-existing/in-window attribution). Called after EACH assertion pass so the
// FINAL pass wins — a unit recovered by the bounded auto-fix clears
// SERVICES_FAILED (no stale failure persists). This is the single source of
// truth the installer + update remediation renderers consume (no prose parsing,
// no hardcoded unit).
func persistFailedUnits(sf *state.StateFile, units []validate.FailedUnitPostInstall) {
	all, pre, inWindow := validate.NormalizeFailedUnits(units)
	sf.ServicesFailed = strings.Join(all, ",")
	sf.ServicesFailedPreexisting = strings.Join(pre, ",")
	sf.ServicesFailedInWindow = strings.Join(inWindow, ",")
}

// phaseDetect discovers SSH port, panel, conflicts, distro, authority decision.
//
// V125 R-3: honors ctx cancellation at the phase entry and before the final
// authority classification. Detection itself is fast (sub-second on healthy
// hosts) but interior checks let `--timeout` reclaim wall-clock if a single
// detector hangs on a slow kernel/distro probe.
func phaseDetect(ctx context.Context, exec executor.Executor, sf *state.StateFile, log *logging.Logger) error {
	phaseStartMarker(log, "detect")
	pd := &globalPhaseData

	// V125 R-3: context cancellation guard at phase entry. Returns before
	// any executor call if the global timeout already fired or the operator
	// sent SIGINT/SIGTERM during the inter-phase gap. The between-phase
	// check in main.go is the primary timeout enforcer; this is a defensive
	// belt that closes the small window where the previous phase returned
	// just as the timer expired.
	if err := ctx.Err(); err != nil {
		log.Error("phaseDetect: context cancelled before start: %v", err)
		return sf.Transition(state.StateFailedRebuild, state.PhaseDetect, "context cancelled: "+err.Error())
	}

	// v1.235 row 486: stored master switch + per-boot emergency bypass, once per run.
	resolveLifecycleMode(exec, pd, log)

	// v1.235 K2/K2-c (owner 2026-10-08): an INVALID or UNKNOWN master switch is refused HERE,
	// before any installer mutation (the package pre-install check normally stopped the
	// transaction already; this covers a switch that became unusable after it). The later
	// phases keep their own no-change branches as defence in depth.
	// v1.236: refused BEFORE the detections below. It sat at the end of this phase, so on a
	// host where SSH detection fails (no sshd listener, no state file) the run ended
	// FAILED_SSH_UNKNOWN and the real cause, the switch, was not the reported state.
	if pd.switchInvalid {
		reason := pd.skipReason()
		log.Error("preflight: %s", reason)
		return sf.Transition(state.StateFailedConfigInvalid, state.PhaseDetect, reason)
	}

	// 1. Detect SSH port(s). v1.125 R-1: multi-port-aware — captures the
	// full list of sshd listener ports (e.g. dns2-class hosts on :22 + :55000)
	// and the primary port (SSH_CLIENT-aware: prefers the port the operator's
	// session is connected on, else first detected). Phase data carries
	// both: pd.sshPort = primary (back-compat scalar consumed by all single-
	// port callers; install_state SSH_PORT field stays single-int), pd.sshPorts
	// = full list (consumed by phasePrepare → render.RenderNftablesConfMultiPort
	// so the rendered nftables.conf allow-set covers every detected port).
	// v1.145 PR-B2: render the FULL detected union (ss + sshd_config Port +
	// ListenAddress + state + conf.local), primary-first — not just the
	// ss-listener subset DetectSSHPorts returns — so every SSH listener port
	// is seeded into tcp_ports_in + ssh_ports at install time (no missing port
	// → no external DROP → no multi-port lockout).
	sshPorts, sshPort, err := detect.DetectSSHPortsForRender(exec, log)
	if err != nil {
		log.Error("SSH port detection failed: %v", err)
		return sf.Transition(state.StateFailedSSH, state.PhaseDetect, err.Error())
	}
	pd.sshPort = sshPort
	pd.sshPorts = sshPorts
	sf.SSHPort = sshPort // install_state keeps single-int primary (backward compatible)
	log.Detect("ssh", "port", fmt.Sprintf("%d", sshPort))

	// 2. Detect panel
	pd.panel = detect.DetectPanel(exec, log)
	sf.Panel = string(pd.panel)
	if pd.panel != detect.PanelNone {
		log.Detect("panel", "type", string(pd.panel))
	}

	// 3. Detect distro
	distro, err := detect.DetectDistro(exec, log)
	if err != nil {
		log.Warn("distro detection failed: %v — using defaults", err)
		pd.distro = &detect.DistroInfo{NftConfPath: "/etc/nftables.conf"}
	} else {
		pd.distro = distro
		log.Detect("distro", "id", distro.ID)
		log.Detect("distro", "nft_conf", distro.NftConfPath)
	}

	// 4. Detect conflicts. The record names what is there now, not what an earlier run found.
	sf.Conflicts = ""
	pd.conflicts, pd.coexistence = detect.DetectConflictsAndCoexistence(exec, log)
	pd.conflicts = activeConflicts(pd.conflicts)
	if len(pd.coexistence) > 0 {
		log.Detect("coexistence", "container_runtimes", strings.Join(pd.coexistence, ","))
	}
	if len(pd.conflicts) > 0 {
		names := detect.ConflictNames(pd.conflicts)
		sf.Conflicts = strings.Join(names, ",")
		log.Detect("conflicts", "services", sf.Conflicts)
	}

	// 4a. v1.240: competing firewalls installed but not active. They are not a conflict (no
	// abort) and NFTBan does not change them: the summary names them.
	pd.dormant = extfw.DetectDormant(exec)
	for _, d := range pd.dormant {
		log.Detect("dormant_firewall", string(d.Name), d.Unit+" ("+d.Detail+")")
	}

	// 5. Detect CT limits (for nftables rendering)
	pd.ctLimits = detect.ReadCTLimits(exec, log)
	log.Detect("ct_limits", "ssh", fmt.Sprintf("%d", pd.ctLimits.SSH))
	log.Detect("ct_limits", "http", fmt.Sprintf("%d", pd.ctLimits.HTTP))
	log.Detect("ct_limits", "mail", fmt.Sprintf("%d", pd.ctLimits.Mail))

	// V125 R-3: ctx check before authority classification. Classification
	// itself is a pure function over detected state, but reaching this point
	// means all detectors completed. If a detector hung close to the
	// global timeout, we'd rather refuse here than commit a half-detected
	// classification.
	if err := ctx.Err(); err != nil {
		log.Error("phaseDetect: context cancelled before authority classification: %v", err)
		return sf.Transition(state.StateFailedRebuild, state.PhaseDetect, "context cancelled: "+err.Error())
	}

	// 6. Authority classification
	// v1.235: the decision this host's PREVIOUS transaction recorded (sf.Authority, before it
	// is overwritten below) — only an authorized one lets orphan artifacts beside a conflict
	// be repaired; a refused (ABORT) or absent record never does.
	pd.gaveBack = gaveFirewallBack(sf.State)
	priorGrant := false
	switch authority.Decision(sf.Authority) {
	case authority.Fresh, authority.Takeover, authority.Update, authority.Ambiguous:
		priorGrant = !pd.gaveBack
	}
	pd.decision = authority.ClassifyWithPriorGrant(exec, pd.conflicts, pd.panel, priorGrant, log)
	decideBesideOthers(exec, pd, sf, log)
	sf.Authority = string(pd.decision)
	log.Detect("authority", "decision", string(pd.decision))
	log.StateChange(string(sf.State), string(state.StateDetectComplete), "authority="+string(pd.decision))

	// v1.235 row 486: while NFTBan is disabled or bypassed this run takes over nothing
	// (no conflict is touched, no rule is loaded), so another firewall is not a
	// reason to abort a file update.
	if pd.decision == authority.Abort && pd.enforcementSkipped() {
		log.Info("authority=abort ignored for this run: NFTBan is disabled/bypassed, no rule is loaded")
	}
	if pd.decision == authority.Abort && !pd.enforcementSkipped() {
		if pd.rulesWereLoaded {
			pd.guide = conflictGuide(exec, pd.others, true, log)
			return sf.Transition(state.StateFailedAbort, state.PhaseDetect,
				"another firewall is active or starts at boot: "+sf.Conflicts)
		}
		// v1.242 (owner 2026-12-29): a conflict stops the activation, not the installation. The
		// stored choice is written at the start of phaseSwitch, once the files are staged.
		pd.nftbanDisabled = true
		pd.conflictInactive = true
		log.Info("%s", pd.skipReason())
	}

	// v1.241 C1 (owner GO 2026-12-16, option A): a container host where NFTBan does not
	// enforce yet installs INACTIVE. Trigger: Detect reports coexistence AND no NFTBan
	// forward chain is loaded now (fresh, or a previously inert/aborted install). A host
	// where NFTBan already enforces next to the runtime is unchanged; UNKNOWN and a genuine
	// conflict never reach here (Abort above). The stored choice goes through the existing
	// writer (_nftban_set_config, conf.d/services.conf.local), the same key `nftban enable`
	// sets back to true (recordContainerPrepared).
	if len(pd.coexistence) > 0 && pd.decision != authority.Abort && !pd.enforcementSkipped() &&
		exec.Run("nft", "list", "chain", "ip", "nftban", "forward").ExitCode != 0 {
		// The stored choice is written at the start of phaseSwitch, once the files are staged.
		pd.nftbanDisabled = true
		pd.containerPrepared = true
		log.Info("%s", pd.skipReason())
	}

	// 7. CVE-2025-NFTBAN-001 inet-filter guard (v1.161 INST-CVE-PARITY / A-11). An empty/default
	// distro skeleton `inet filter` is removed (it would shadow nftban blocking); a populated,
	// operator-owned table is never auto-deleted (warned only, unless
	// NFTBAN_ALLOW_REMOVE_INET_FILTER=1 is set). Non-fatal and idempotent.
	// v1.242 (owner 2026-12-29): decided AFTER the conflicts. Beside another program, and in a run
	// that loads no NFTBan rules, no table is deleted, also not an empty one.
	if !pd.source {
		shellLook(exec, pd, sf, log)
	}
	if len(pd.others) == 0 && !pd.enforcementSkipped() {
		detect.CheckCVEInetFilter(exec, log)
	}

	// V125 R-5: disk-space preflight at the END of phaseDetect, before any
	// mutation in phasePrepare (dnf/apt install) or phaseSwitch (nft writes,
	// systemctl operations). Refuses with StateFailedPreflightDiskSpace if
	// the state-dir's filesystem has insufficient free space (default 500 MB;
	// operator-tunable via NFTBAN_MIN_DISK_FREE_MB). Closes the ENOSPC-mid-
	// install class identified in V125_INSTALL_ROBUSTNESS_SCOPE.md §3.1 R-5.
	//
	// Path target: the state-dir's filesystem. install_state, the lock file,
	// and update-history.json all land under /var/lib/nftban; that's also
	// where phasePrepare's dnf/apt caches will write. Using sf.Path() ensures
	// the check reflects the actual filesystem the installer will write into,
	// even when --state-dir overrides the default.
	stateDir := filepath.Dir(sf.Path())
	if err := preflight.EnsureMinDiskFree(stateDir, preflight.MinDiskFreeBytes()); err != nil {
		log.Error("preflight: %v", err)
		return sf.Transition(state.StateFailedPreflightDiskSpace, state.PhaseDetect, err.Error())
	}

	log.PhaseEnd("Detect")
	phaseEndMarker(log, "detect")
	return sf.Transition(state.StateDetectComplete, state.PhaseDetect, "")
}

// relabelStagedPayload gives the staged files their SELinux types. A new file gets the type of its
// directory (lib_t), so nftband would run as init_t and could not read install_state. Same paths
// as the RPM scriptlet, which does this for package installs.
func relabelStagedPayload(exec executor.Executor, log *logging.Logger) {
	if exec.Run("selinuxenabled").ExitCode != 0 {
		return
	}
	r := exec.Run("restorecon", "-R", "/usr/sbin/nftban", "/usr/lib/nftban/bin", "/etc/nftban", "/var/lib/nftban",
		"/var/log/nftban", "/run/nftban", "/run/nftban-writers", "/var/cache/nftban")
	log.Info("payload: SELinux labels restored on the staged files (restorecon exit %d)", r.ExitCode)
}

// generateLogRetention does for a source install what the package scriptlets do: generate the
// effective logrotate policy. When that fails, the staged template stays active and the old
// generated state is removed, so readiness reports the fallback and not a changed policy.
func generateLogRetention(exec executor.Executor, log *logging.Logger) {
	if r := exec.RunTimeout(time.Minute, "/usr/lib/nftban/bin/nftban-core", "logretention", "generate", "install"); r.ExitCode != 0 {
		log.Warn("log-retention policy not generated (exit %d); the shipped template is active", r.ExitCode)
		_ = exec.Remove("/var/lib/nftban/generated/logrotate/nftban-effective.state.json")
		return
	}
	log.Info("effective log-retention policy generated")
}

// phasePrepare runs dep install, stale cleanup, FHS setup, template rendering, config persistence.
//
// V125 R-3: honors ctx cancellation before the three heaviest operations:
// deps install (dnf/apt — minutes on cold cache), source payload staging
// (file copies), and nftables.conf render. The fast operations (mkdir,
// chmod, tmpfiles) are interior to fhs/services packages and reach their
// own kernel boundaries quickly; we don't add ctx checks for those.
func phasePrepare(ctx context.Context, exec executor.Executor, sf *state.StateFile, log *logging.Logger) error {
	phaseStartMarker(log, "prepare")
	pd := &globalPhaseData

	// V125 R-3: context cancellation guard at phase entry.
	if err := ctx.Err(); err != nil {
		log.Error("phasePrepare: context cancelled before start: %v", err)
		return sf.Transition(state.StateFailedRender, state.PhasePrepare, "context cancelled: "+err.Error())
	}

	// v1.98.x PR-14-pre (G-14-A): Source-install user/group creation.
	//
	// Runs first because everything downstream (fhs.EnsureDirectories,
	// fhs.SetPermissions, payload staging, chown to nftban:nftban) depends
	// on the nftban user and group existing.
	//
	// Package installs (RPM/DEB) create users/groups in %pre / postinst
	// before this phase runs, so pd.source=false here and this block is
	// skipped entirely.
	if pd.source {
		if err := users.Ensure(exec, pd.distro, log); err != nil {
			log.Error("user/group creation failed: %v", err)
			return sf.Transition(state.StateFailedRender, state.PhasePrepare,
				"user/group creation failed: "+err.Error())
		}
	}

	// V125 R-3: ctx check before deps install — the longest-running
	// operation in the installer (dnf/apt update + multi-package install
	// can take minutes on a cold-cache host). The deps package itself
	// uses exec.RunTimeout with its own per-command timeouts; this check
	// closes the gap between user/group creation and the first dnf invoke.
	if err := ctx.Err(); err != nil {
		log.Error("phasePrepare: context cancelled before deps install: %v", err)
		return sf.Transition(state.StateFailedRender, state.PhasePrepare, "context cancelled: "+err.Error())
	}

	// 0. Install missing dependencies (dpkg/rpm lock is released by now)
	if pd.distro != nil {
		if err := deps.InstallMissing(exec, pd.distro, log); err != nil {
			log.Error("dependency install failed: %v", err)
			return sf.Transition(state.StateFailedRender, state.PhasePrepare,
				"missing critical dependencies: "+err.Error())
		}
	}

	// 1. Clean stale files from prior versions
	services.CleanStaleFiles(exec, log)

	// 2. Ensure FHS directories exist
	fhs.EnsureDirectories(exec, log)

	// V125 R-3: ctx check before payload staging (source-install path).
	// StageAll copies the entire source tree into /usr/lib/nftban — I/O
	// bound on slow disks and can stall on full filesystems. Operators
	// running with --timeout should be able to interrupt here.
	if err := ctx.Err(); err != nil {
		log.Error("phasePrepare: context cancelled before payload staging: %v", err)
		return sf.Transition(state.StateFailedRender, state.PhasePrepare, "context cancelled: "+err.Error())
	}

	// v1.98.x PR-14-pre (G-14-B..G): Source-install payload staging.
	//
	// Must run AFTER fhs.EnsureDirectories (destination parent dirs like
	// /usr/lib/nftban/*, /etc/nftban/* must exist before WriteFileAtomic
	// can land files there). Must run BEFORE fhs.SetPermissions (so
	// enforcement has files to chown/chmod).
	//
	// Idempotent: copyIfChanged skips unchanged files, %config(noreplace)
	// entries preserve operator-edited configs, .conf.local never touched.
	if pd.source {
		if err := payload.StageAll(exec, pd.sourceDir, pd.distro, log); err != nil {
			log.Error("source payload staging failed: %v", err)
			return sf.Transition(state.StateFailedRender, state.PhasePrepare,
				"source payload staging failed: "+err.Error())
		}
		relabelStagedPayload(exec, log)
		shellLook(exec, pd, sf, log)
	}

	// 3. Set FHS permissions
	fhs.SetPermissions(exec, log)

	// 4. Apply systemd-tmpfiles (creates /run/nftban with correct ownership)
	services.ApplyTmpfiles(exec, log)

	// 5. Set binary capabilities
	fhs.SetCapabilities(exec, log)

	if pd.source {
		generateLogRetention(exec, log)
	}

	// 6. Render nftables.conf (substitute SSH port + CT limits). v1.125 R-1:
	// pass the full multi-port list so the rendered tcp_ports_in allow-set
	// covers every detected sshd listener port (closes dns2-class lockout
	// vector). For single-port hosts (the common case) pd.sshPorts is a
	// single-element slice and the render output is byte-identical to the
	// v1.124 single-port code path.
	//
	// v1.235 K2 (owner 2026-10-08): with an INVALID / UNKNOWN master switch nothing
	// switch-dependent changes. A host upgraded from before v1.229.13 may still have its distro
	// include pointing at this LEGACY file, so re-rendering it would change the boot rules: it is
	// left exactly as it is (the next run with a usable switch renders it).
	resolveLifecycleMode(exec, pd, log)
	if pd.switchInvalid {
		log.Error("nftables.conf NOT re-rendered: %s", pd.skipReason())
	} else if err := render.RenderNftablesConfMultiPort(exec, pd.sshPorts, log); err != nil {
		log.Error("nftables.conf render failed: %v", err)
		return sf.Transition(state.StateFailedRender, state.PhasePrepare, err.Error())
	}

	// 6b. Generate the boot projection (P12-FPA port, Lane 3C).
	//
	// Renders and publishes the persistent boot projection WITHOUT loading a
	// ruleset. It delegates entirely to `nftban firewall render-boot`; the
	// render, validation and fail-closed publication semantics live in
	// cli/lib/nftban/lib/boot_projection.sh and are NOT reimplemented here.
	//
	// ⛔ DELIBERATELY NOT GATING STEP 7 ON THIS RESULT — that belongs to Lane 3D.
	// On this tree IntegrateSystemConf still points the distro include at the
	// LEGACY /etc/nftban/nftables.conf, which does not depend on the boot
	// projection existing. Suppressing that integration when render-boot fails
	// would disable a currently-valid path and change shipping semantics before
	// the include authority actually moves. Once 3D repoints the include at the
	// projection, the ordering becomes load-bearing and the gate lands WITH it.
	// v1.229.13 Lane 3D.3 — READINESS IS ESTABLISHED HERE, BY THE AUTHORITATIVE
	// OPERATION, and nowhere else. rc=0 from `firewall render-boot` does NOT mean
	// "nft -c passed"; it means the shell publication transaction returned a result
	// the caller may rely on — which includes the UNKNOWN + byte-identical-existing
	// PRESERVATION case (boot_projection.sh returns 0 there). The tri-state
	// VALIDATE=0/1/2 decision tree stays in the shell and is NOT reimplemented here.
	// v1.235 row 486: bypass = the projection path is bind-mounted inert for THIS
	// boot, so nothing is published (bootProjectionReady=false makes the include
	// integration below refuse pre-mutation and keep the existing include).
	// Disabled (stored choice) = publish the INERT projection (owner U1).
	resolveLifecycleMode(exec, pd, log)
	switch {
	case pd.bypassActive:
		log.Warn("boot projection NOT published: EMERGENCY BYPASS ACTIVE (projection is bind-mounted inert for this boot)")
		pd.bootProjectionReady = false
	case pd.switchInvalid:
		// K2: neither active nor inert is published; the last published projection stays.
		log.Error("boot projection NOT published: %s", pd.skipReason())
		pd.bootProjectionReady = false
	case pd.nftbanDisabled:
		if err := switchop.RenderBootInert(exec, log); err != nil {
			log.Error("inert boot projection publish failed: %v", err)
			pd.bootProjectionReady = false
		} else {
			pd.bootProjectionReady = true
		}
	default:
		if err := switchop.RenderBoot(exec, log); err != nil {
			log.Error("boot projection render failed: %v", err)
			pd.bootProjectionReady = false
		} else {
			pd.bootProjectionReady = true
		}
	}

	// 7. Integrate NFTBan include into system nftables.conf
	if len(pd.others) > 0 && pd.enforcementSkipped() {
		// v1.242 (owner 2026-12-29): inactive beside another firewall. The file belongs to the
		// administrator and the integration also takes out its "flush ruleset" and its empty
		// table; the run of 'nftban enable' after the conflict does it.
		log.Info("system nftables.conf not changed: %s", pd.skipReason())
	} else if pd.distro != nil && pd.distro.NftConfPath != "" {
		// v1.229.13 Lane 3D.4 — THE GATE IS NOW ARMED IN PRODUCTION.
		// The include target became the generated boot projection, so the include now
		// DEPENDS on that projection having been established in this run. Changed
		// atomically with render.IncludeDirective; neither half is valid alone.
		//
		// Consequence, deliberately: when render-boot fails, bootProjectionReady is
		// false and IntegrateSystemConf REFUSES pre-mutation. An existing legacy
		// include is therefore left intact rather than being removed in favour of a
		// projection that was never established — a failed transition must never
		// leave the host with no valid boot include.
		if err := render.IntegrateSystemConf(exec, pd.distro.NftConfPath,
			render.IncludeDependencyBootProjection, pd.bootProjectionReady, log); err != nil {
			log.Warn("system conf integration: %v", err)
			// Non-fatal — system conf might not exist
		}
	}

	// 8. Persist SSH port to conf.local and state file (primary), AND the full
	// detected union to ports.d so durable port intent never collapses to
	// primary-only on a shell reload/rebuild (v1.145 lockout fix).
	render.PersistSSHPort(exec, pd.sshPort, log)
	render.PersistSSHPortsUnion(exec, pd.sshPorts, log)

	log.PhaseEnd("Prepare")
	phaseEndMarker(log, "prepare")
	return sf.Transition(state.StatePrepareComplete, state.PhasePrepare, "")
}

// phaseSwitch disables conflicts, enables nftables, runs rebuild.
//
// SSH Safety Invariant: At every point during this function, at least one of:
//   - The pre-existing firewall is still running and accepting SSH, OR
//   - The inet nftban_install_emergency table exists accepting SSH, OR
//   - The nftban ruleset is loaded with SSH port in tcp_ports_in
//
// V125 R-3 placement constraints (carefully chosen to NOT break the invariant):
//   - Entry-guard ctx check: safe — no kernel mutation has happened yet.
//   - After step 2 (DisableConflicts) ctx check: safe — the emergency
//     table is in place and protects SSH; aborting here leaves the host
//     with emergency SSH only (degraded but reachable). A subsequent
//     repair or install run cleans up.
//   - NO ctx check between step 7 (Rebuild) and step 9 (RemoveEmergencySSH)
//     — those three steps form the atomic chain that hands SSH protection
//     from the emergency table to the nftban ruleset. Cancelling mid-chain
//     could leave the host with neither protector.
func phaseSwitch(ctx context.Context, exec executor.Executor, sf *state.StateFile, log *logging.Logger) error {
	phaseStartMarker(log, "switch")
	pd := &globalPhaseData
	emergencyInjected := false

	// V125 R-3: context cancellation guard at phase entry. Safe — no
	// kernel/service mutation has happened yet.
	if err := ctx.Err(); err != nil {
		log.Error("phaseSwitch: context cancelled before start: %v", err)
		return sf.Transition(state.StateFailedRebuild, state.PhaseSwitch, "context cancelled: "+err.Error())
	}

	// v1.241 C1 option A: record the inactive container-host install in the stored choice.
	if pd.containerPrepared || pd.conflictInactive {
		if err := recordContainerPrepared(exec); err != nil {
			log.Error("%v", err)
			return sf.Transition(state.StateFailedAbort, state.PhaseSwitch, err.Error())
		}
	}
	if pd.conflictInactive {
		pd.guide = conflictGuide(exec, pd.others, len(pd.others) > 0, log)
	}

	// v1.235 row 486 (owner U1 / R-DEC / D4): disabled or bypassed = NO kernel or
	// service mutation in this phase. Nothing is switched, so no emergency SSH table is
	// injected (the SSH-safety invariant is about the hand-over between authorities,
	// and there is no hand-over), no conflict is disabled, nftables.service enablement
	// is untouched and no rebuild runs. An emergency table left by an EARLIER failed
	// run is accept-only and is NOT removed here: removal requires the SSH hand-off
	// proof against a loaded NFTBan ruleset, which this run deliberately does not
	// create; `nftban enable` (or the next enforced install) hands it off.
	// Convergence was not evaluated: "" (never VERIFIED, never FAILED).
	resolveLifecycleMode(exec, pd, log)
	if pd.enforcementSkipped() {
		sf.ConvergenceVerified = ""
		if switchop.EmergencyTablePresent(exec) {
			log.Warn("an emergency SSH table from an earlier run is present and is KEPT (accept-only); it is handed off by the next enforced run")
		}
		log.Info("phaseSwitch skipped: %s", pd.skipReason())
		log.PhaseEnd("Switch")
		phaseEndMarker(log, "switch")
		return sf.Transition(state.StateSwitchComplete, state.PhaseSwitch, "")
	}

	// 1. FRESH / AMBIGUOUS: inject emergency SSH table BEFORE any destructive action.
	// On UPDATE, nftban tables already exist with SSH in sets — no emergency needed.
	//
	// PR-22B audit fix: AMBIGUOUS (orphan table, daemon-down, etc.) is
	// added to this branch. A host in ambiguous state cannot be trusted
	// to already carry a SSH-safe nftban load, so the emergency-SSH
	// injection must run before rebuild. Omitting Ambiguous here would
	// silently continue with whatever stale kernel state the prior run
	// left — the exact regression class the audit flagged.
	if pd.decision == authority.Fresh || pd.decision == authority.Ambiguous {
		if err := switchop.InjectEmergencySSH(exec, pd.sshPort, log); err != nil {
			log.Error("cannot inject emergency SSH table: %v", err)
			return sf.Transition(state.StateFailedNoFirewall, state.PhaseSwitch,
				"emergency SSH inject failed: "+err.Error())
		}
		emergencyInjected = true
	}

	// 2. v1.242 (owner 2026-12-28): no other firewall is stopped, disabled or changed here.

	// V125 R-3: ctx check BEFORE the
	// CleanGhostTables → EnableNftables → Rebuild atomic chain begins.
	// Safe boundary: if emergency injection succeeded earlier, the
	// emergency table is protecting SSH right now. Aborting here leaves
	// the host with emergency SSH only — degraded but operator-reachable,
	// and the next install/repair will remove the emergency table cleanly.
	// Beyond this point, ctx checks are intentionally absent so the
	// Rebuild → AssertSSHInLiveSet → RemoveEmergencySSH chain remains
	// atomic and preserves the SSH safety invariant.
	if err := ctx.Err(); err != nil {
		log.Error("phaseSwitch: context cancelled before ghost-table cleanup: %v", err)
		return sf.Transition(state.StateFailedRebuild, state.PhaseSwitch, "context cancelled: "+err.Error())
	}

	// 3. Clean ghost tables. Emergency table is NOT cleaned here — its lifecycle is managed
	// explicitly below. v1.242 (owner 2026-12-29): beside another program no table is deleted,
	// also not an empty one: it can belong to that program.
	if len(pd.others) == 0 {
		switchop.CleanGhostTables(exec, log)
	}

	// 4. Enable nftables service
	if err := switchop.EnableNftables(exec, pd.distro, log); err != nil {
		// Emergency table LEFT IN PLACE — SSH still safe
		return sf.Transition(state.StateFailedNoFirewall, state.PhaseSwitch, err.Error())
	}

	// 5. Assert SSH port is in live nft sets (NOW nftban tables exist)
	switchop.AssertSSHInLiveSet(exec, pd.allSSHPorts(), log)

	// 6. daemon-reload (pick up any new unit files)
	if err := exec.DaemonReload(); err != nil {
		log.Warn("daemon-reload: %v", err)
	}

	// 7. REBUILD — FATAL on failure (v1.70.0 invariant)
	//
	// ⛔ v1.230.0 Gate 6R: READ THE EFFECTIVE CONVERGENCE GENERATION FIRST.
	// It is the ONE post-update fact not sourced from the rebuild's own report — the
	// counter is written by nftban_plan_txn_commit, which the rebuild reaches only from
	// disposition COMPLETE. Without a BEFORE reading there is no delta, and the AFTER
	// value alone proves nothing.
	//     A COMPONENT'S OWN SUCCESS CLAIM IS NOT VERIFICATION OF THAT CLAIM.
	// ⛔ v1.230.0 Gate 6R F1 — CLEAR THE PRIOR RUN'S CONVERGENCE VERDICT FIRST.
	//
	// LIVE-OBSERVED ON lab3: a REBUILD_REFUSED_BUSY record carried
	// CONVERGENCE_VERIFIED=VERIFIED inherited from an EARLIER successful run. The field
	// is assigned only after a successful rebuild; every path that returns before that
	// re-persisted whatever Read() loaded from disk, because WriteAtomic serialises the
	// struct verbatim. That defeats the field's own contract ("" means NOT EVALUATED,
	// and it is never read as VERIFIED) — which only holds if it is CLEARED on the
	// paths that do not evaluate it.
	//
	//	HISTORICAL STATE MAY INFORM DIAGNOSIS, BUT MUST NEVER SATISFY A
	//	CURRENT-RUN PROOF OBLIGATION.
	//
	// The invariant, ruled:
	//
	//	a new rebuild attempt begins                     -> ""
	//	rebuild succeeded AND convergence check passed   -> VERIFIED
	//	refused / not executed / failed before the check -> ""
	//
	// ⛔ NEVER "FAILED" for a refusal. Refusal means NOT EVALUATED; recording a failed
	// evaluation for something never evaluated is false evidence in the other direction.
	//
	// This assignment must precede every path that can persist a rebuild disposition —
	// the three below (REFUSED_BUSY, NOT_EXECUTED, FAILED_REBUILD) all return after it.
	sf.ConvergenceVerified = ""

	generationBefore := switchop.ReadConvergenceGeneration(exec)
	log.Info("effective convergence generation before rebuild: %d (-1 = not observable)", generationBefore)
	// v1.241 FS-RUN-ROOT upgrade window (DECISION-PENDING, owner): feeds-update.lock moved to
	// /run/nftban-writers, so a feed refresh started by the pre-upgrade version (old lock only)
	// is not excluded by the new lock. Wait for it, bounded; on timeout refuse the switch as
	// REBUILD_REFUSED_BUSY (nothing changed yet: before the daemon quiesce and the rebuild).
	if !services.QuiesceFeedRefresh(ctx, exec, log) {
		return sf.Transition(state.StateRebuildRefusedBusy, state.PhaseSwitch,
			"a feed refresh ("+services.FeedsRefreshUnit+") was still running; the switch was not started")
	}
	// v1.236 upgrade handover: a pre-upgrade daemon cannot take the write boundary.
	_, restoreUnits := services.QuiesceReplacedDaemon(exec, log)
	defer restoreUnits() // on every way out of this phase, also a failed rebuild
	// v1.236 feed authority (design §7): a fresh install records CONSISTENT before the first
	// rebuild renders feed content, so leftover feed files never enable feeds on a new host.
	// An upgrade leaves the state absent: the migration rule applies at the first evaluation.
	// Written through the executor (never the host directly), so tests and dry runs cannot
	// touch the live state.
	if sf.Mode == "install" {
		if p := feeds.StatePath(fhs.DataDir); !exec.FileExists(p) {
			if ferr := exec.MkdirAll(filepath.Dir(p), 0750); ferr != nil {
				log.Warn("feed authority: fresh-install state not recorded: %v", ferr)
			} else if ferr := exec.WriteFileAtomic(p, feeds.StateLine(feeds.StateConsistent, feeds.ReasonFreshInstall, time.Now()), 0640); ferr != nil {
				log.Warn("feed authority: fresh-install state not recorded: %v", ferr)
			} else {
				log.Info("feed authority: fresh install recorded CONSISTENT")
			}
		}
	}
	rebuildStart := time.Now()
	// v1.230.0 Gate 6R: ctx is passed so a REFUSED rebuild can be RETRIED inside the
	// installer's EXISTING deadline. ⛔ It does NOT bound the rebuild's execution —
	// switchop.Rebuild still runs the shell on context.Background() (LANE 6A), because a
	// long rebuild is not a hung one. Only the wait between refusals is bounded.
	rebuildObs, rebuildErr := switchop.Rebuild(ctx, exec, log)
	pd.exemptOpName = "firewall rebuild"
	pd.exemptOpDuration = time.Since(rebuildStart)
	pd.exemptOpSucceeded = rebuildErr == nil
	log.Info("exempt operation %s completed: duration=%s success=%t",
		pd.exemptOpName, pd.exemptOpDuration.Round(time.Second), pd.exemptOpSucceeded)

	// ⛔ v1.230.0 Gate 6R — RECORD WHAT WAS MEASURED, ON EVERY PATH.
	// REBUILD_EXIT_CODE and REBUILD_DURATION_MS had NO writer anywhere in the tree, so
	// every install persisted the struct zero-values in the shape of measurements. On
	// dns1 that produced one file asserting `(exit 1)` in FAILURE_REASON beside
	// REBUILD_EXIT_CODE=0 / REBUILD_DURATION_MS=0, against an installer.log recording
	// exit=1 and elapsed=31.22s. Automation reads the structured field.
	//
	//	A FIELD THAT IS NEVER WRITTEN IS NOT A DEFAULT. IT IS A FABRICATED MEASUREMENT.
	//
	// Assigned BEFORE the Transition below, because Transition is what persists the
	// record — and the failing paths are exactly the ones that were wrong.
	// ⛔ Only when a subprocess ACTUALLY RAN. If it never did, the fields keep their
	// unobserved value rather than gaining a manufactured one.
	if rebuildObs.Observed {
		sf.RebuildExitCode = rebuildObs.ExitCode
		sf.RebuildDurationMs = rebuildObs.Duration.Milliseconds()
		log.Info("recorded rebuild evidence: REBUILD_EXIT_CODE=%d REBUILD_DURATION_MS=%d attempts=%d",
			sf.RebuildExitCode, sf.RebuildDurationMs, rebuildObs.Attempts)
	}
	if err := rebuildErr; err != nil {
		// Emergency table LEFT IN PLACE — SSH still safe.
		//
		// ⛔ v1.230.0 Gate 6R — REFUSED / NOT-EXECUTED ARE NOT FAILED_REBUILD.
		// FAILED_REBUILD asserts that a rebuild EXECUTED and failed. These two assert
		// that no rebuild ran at all, so the firewall was not modified and existing
		// enforcement is unchanged. Mapping them onto FAILED_REBUILD is the production
		// defect this gate closes (dns1, v1.229.13 -> v1.229.14): it slanders a host
		// whose enforcement is intact and sends --repair to redo work that never ran.
		//
		// The classification is taken from a TYPED ERROR produced from the shell's
		// machine-readable contract. ⛔ It is never derived from message text.
		return sf.Transition(stateForRebuildError(err), state.PhaseSwitch, err.Error())
	}

	// 7b. ⛔ v1.230.0 Gate 6R — POST-UPDATE CONVERGENCE CONTRACT.
	//
	//	PACKAGE UPDATED != PROJECTION GENERATED != PROJECTION VALIDATED
	//	                != KERNEL RULESET APPLIED != RUNTIME CONVERGED
	//
	// The rebuild has reported success. That is a CLAIM. This verifies it against
	// evidence the rebuild did not produce: the projection's own nft -c validity, an
	// observed advance of the effective convergence generation, and the presence of the
	// required kernel tables. The verdict is persisted and gates COMMITTED through the
	// post_update_convergence_verified assertion in phaseValidate — the same route
	// WHITELIST_CONVERGENCE takes.
	//
	// Read-only, and NON-FATAL to this phase: the SSH-safety chain from Rebuild to
	// RemoveEmergencySSH must not gain a new abort point, and a verification result is
	// not a reason to leave the host mid-transition. The verdict owns the outcome.
	conv := switchop.VerifyPostUpdateConvergence(exec, log, switchop.ConvergenceInputs{
		ProjectionGenerated:  pd.bootProjectionReady,
		ApplyClaimedComplete: rebuildObs.Disposition == switchop.DispositionComplete && rebuildObs.Committed,
		ApplyDeferred:        rebuildObs.Disposition == switchop.DispositionDeferredRuntime,
		GenerationBefore:     generationBefore,
	})
	sf.ConvergenceVerified = string(conv.Verdict)
	if conv.Verdict != switchop.ConvergenceVerified {
		log.Warn("post-update convergence %s: %s", conv.Verdict, conv.Detail)
	}

	// 8. Post-rebuild: re-assert SSH in live sets (belt-and-suspenders)
	switchop.AssertSSHInLiveSet(exec, pd.allSSHPorts(), log)

	// 9. Hand SSH protection off from the emergency table to NFTBan's own rules.
	//
	// ⛔ v1.234.0 BUG-INSTALL-EMERGENCY-SSH-TABLE-LEFT-AFTER-REINSTALL. This used to run
	// only when THIS run injected the table (Takeover/Fresh/Ambiguous). A reinstall is
	// decided UPDATE, so a table left behind by an earlier failed run was never removed
	// and every later transaction ended DEGRADED on no_emergency_table. It now runs on
	// EVERY decision whenever the table is present — and on every decision only after
	// switchop.SSHHandoffProven (sshd port(s) in ip+ip6 tcp_ports_in AND the
	// `tcp dport @tcp_ports_in ct state new … accept` rule, read from the kernel).
	// Unproven => the table is KEPT (and assertNoEmergencyTable reports DEGRADED):
	// the failure-path protection is preserved, never traded for a clean verdict.
	if emergencyInjected || switchop.EmergencyTablePresent(exec) {
		ports := pd.allSSHPorts()
		if len(ports) == 0 && sf.SSHPort > 0 {
			ports = []int{sf.SSHPort}
		}
		switchop.HandOffEmergencySSH(exec, ports, log)
	}

	log.PhaseEnd("Switch")
	phaseEndMarker(log, "switch")
	return sf.Transition(state.StateSwitchComplete, state.PhaseSwitch, "")
}

// stateForRebuildError maps a switchop.Rebuild error onto the install state it
// actually describes.
//
// ⛔ THREE OUTCOMES, THREE STATES, NEVER ONE.
//
//	REFUSED_BUSY   no rebuild executed (lock held)      -> REBUILD_REFUSED_BUSY
//	NOT_EXECUTED   no contract AND no witness           -> REBUILD_NOT_EXECUTED
//	anything else  a rebuild executed and did not pass  -> FAILED_REBUILD
//
// The discriminator is a TYPED ERROR derived from the shell's machine-readable
// contract. ⛔ It is never message text: the production defect was diagnosed from an
// stderr sentence, which is exactly why the fix must not read one.
func stateForRebuildError(err error) state.InstallState {
	switch {
	case errors.Is(err, switchop.ErrRebuildRefusedBusy):
		return state.StateRebuildRefusedBusy
	case errors.Is(err, switchop.ErrRebuildNotExecuted):
		return state.StateRebuildNotExecuted
	}
	return state.StateFailedRebuild
}

// phaseConfigure starts daemon, timers, panel, login, whitelist sync.
//
// V125 R-3: honors ctx cancellation at phase entry. Interior service
// operations are short-running systemctl calls; the entry guard plus the
// existing between-phase check in main.go covers the realistic
// cancellation surface without splitting service-start ordering.
func phaseConfigure(ctx context.Context, exec executor.Executor, sf *state.StateFile, log *logging.Logger) error {
	phaseStartMarker(log, "configure")
	pd := &globalPhaseData

	// V125 R-3: context cancellation guard at phase entry.
	// StateFailedRebuild is used here (consistent with the between-phase
	// check pattern in main.go and the other phase ctx guards) because
	// phaseConfigure has no dedicated FAILED_CONFIGURE state in the
	// install_state machine — services are runtime concerns and a
	// cancelled configure leaves the host in a degraded but recoverable
	// state that `--repair` will resume.
	if err := ctx.Err(); err != nil {
		log.Error("phaseConfigure: context cancelled before start: %v", err)
		return sf.Transition(state.StateFailedRebuild, state.PhaseConfigure, "context cancelled: "+err.Error())
	}

	// v1.235 row 486: the early-boot guard units are enabled in EVERY mode (even
	// disabled or bypassed): the bypass must be able to act at the next boot and the
	// normal-boot guard keeps a disabled NFTBan from loading at boot. Never started.
	resolveLifecycleMode(exec, pd, log)
	services.EnableBootGuards(exec, log)

	if pd.enforcementSkipped() {
		// Disabled or bypassed: no NFTBan unit is started or enabled (owner D5: the
		// operator's per-unit choices are restored only by `nftban enable`).
		log.Info("daemon/timers/panel/login NOT started or enabled: %s", pd.skipReason())
		if pd.gaveBack && pd.nftbanDisabled && !pd.bypassActive {
			settleOwnUnits(exec, log)
		}
	} else {
		// 1. Start daemon (socket + service)
		services.StartDaemon(exec, log)

		// 2. Reconcile timers
		services.ReconcileTimers(exec, log)

		// 3. Enable panel integration
		services.EnablePanel(exec, pd.panel, log)

		// 4. Enable login monitoring (an operator who turned it off keeps it off on an upgrade)
		services.EnableLogin(exec, sf.Mode, log)
	}

	// v1.98.x PR-14-pre (G-14-H): Safety whitelist seed for source install.
	// Must run BEFORE SyncWhitelist so the file exists before the sync reads
	// it. Package installs skip this block (pd.source=false) because their
	// 99-manual.conf comes through the package payload (%config(noreplace)).
	// Non-fatal: SSH safety backstop (switchop.InjectEmergencySSH) runs in
	// phaseSwitch independently.
	if pd.source {
		if err := safety.SeedManualWhitelist(exec, log); err != nil {
			log.Warn("safety whitelist seed failed (non-fatal): %v", err)
		}
	}

	// v1.120 (D-UPDATE-OPERATOR-SELF-BAN-GAP-001): operator-session whitelist
	// auto-seed. UNGATED (runs for both --source AND package installs/upgrades)
	// to close the gap proven by the 2026-05-18 lab2 self-ban incident. If
	// the connection of this session cannot be identified (cron, systemd timer,
	// console, tmux), CaptureSSHPeerIP returns "" and we skip without seeding.
	// v1.242: through sudo it is read from the sshd process of the login. TTL is bounded so stale entries auto-expire even
	// if cleanup never runs. Non-fatal: failure to seed does NOT block the
	// install/upgrade — the operator can still recover via the V119 runbook
	// (manual whitelist edit + reload via OOB console).
	if peerIP := safety.CaptureSSHPeerIP(); peerIP != "" {
		entry := safety.SessionWhitelistEntry{
			IP:        peerIP,
			ExpiresAt: time.Now().UTC().Add(pd.sessionWhitelistTTL),
			Reason:    "v120-update-session",
			AddedBy:   "nftban-installer",
		}
		if err := safety.AddSessionWhitelist(exec, log, entry); err != nil {
			log.Warn("session whitelist seed failed (non-fatal): %v", err)
		} else {
			pd.sessionWhitelistedIP = peerIP
		}
	} else {
		log.Info("no SSH address was kept: the connection of this session is not known (to keep yours: nftban whitelist add --static <IP>)")
	}

	// 5. Whitelist sync (loads whitelists and feeds)
	//
	// v1.228.5: this is the SOLE installer convergence authority for the durable
	// whitelist.d layer - switchop.Rebuild ran pre-daemon with --install-context and
	// explicitly deferred it. A failure here is therefore NOT a cosmetic warning: it
	// means the durable whitelist (including the operator session IP written just
	// above by AddSessionWhitelist) never reached the running set. Recorded so the
	// final install verdict can reflect it instead of reporting a silent COMMITTED.
	if pd.enforcementSkipped() {
		// No daemon runs, so there is nothing to project the durable layer into.
		// NOT EVALUATED (""), never CONVERGED and never FAILED.
		pd.whitelistSyncErr = nil
		sf.WhitelistConvergence = ""
		log.Info("durable whitelist sync skipped: %s", pd.skipReason())
	} else if pd.whitelistSyncErr = services.SyncWhitelist(exec, log); pd.whitelistSyncErr != nil {
		log.Error("durable whitelist convergence FAILED: %v", pd.whitelistSyncErr)
		log.Error("the configured whitelist.d layer is NOT projected into the running set")
		log.Error("operator management IPs (including the session IP seeded above) may be unenforced")
		sf.WhitelistConvergence = "FAILED"
	} else {
		sf.WhitelistConvergence = "CONVERGED"
	}

	// 6. Restart polkit (picks up new/removed polkit rules)
	services.RestartPolkit(exec, log)

	// 7. v1.222.1 HEALTH-OOM Lane 2: reconcile the profile-derived
	// nftban-health.service memory drop-in (generate → daemon-reload-if-changed
	// → verify effective systemd properties → classify). The verdict is stashed
	// for the phaseValidate health_resource_policy_active assertion, which turns
	// a medium/large FALLBACK_UNDERSIZED into installer DEGRADED. Runs BEFORE
	// phaseValidate. Non-fatal to this phase; the assertion owns the verdict.
	pd.healthResource = services.ReconcileHealthResource(exec, sf, log, version.Version)

	log.PhaseEnd("Configure")
	phaseEndMarker(log, "configure")

	// v1.228.5: the convergence verdict is persisted via sf.WhitelistConvergence
	// (state/file.go: struct field + WHITELIST_CONVERGENCE write + parse case),
	// which is the repository's established pattern for a phase verdict — the same
	// one HealthResourceState uses. It is NOT threaded through Transition's reason:
	// Transition records `reason` only for IsFailed()/COMMITTED/DEGRADED states, so
	// a reason passed with StateServicesComplete would be silently discarded.
	return sf.Transition(state.StateServicesComplete, state.PhaseConfigure, "")
}

// phaseValidate runs post-install assertions, writes authority files, sets immutable flags.
//
// v1.98 flow (INV-I-010 through INV-I-013):
//  1. Write authority files
//  2. Run permissions enforce (safe auto-fix for FHS drift)
//  3. Run assertions (VALIDATE_1)
//  4. If assertions fail → try health fix once (safe auto-fix)
//  5. Re-run assertions (VALIDATE_2) — only post-fix result counts
//  6. Set immutable flags
//  7. Final result from VALIDATE_2 (or VALIDATE_1 if no fix needed)
//
// V125 R-3: honors ctx cancellation at phase entry and before the
// auto-fix retry path (VALIDATE_2). The retry path is the only place
// inside phaseValidate where a meaningful wall-clock budget is at risk
// — assertions themselves are quick.
func phaseValidate(ctx context.Context, exec executor.Executor, sf *state.StateFile, log *logging.Logger) error {
	phaseStartMarker(log, "validate")
	pd := &globalPhaseData

	// V125 R-3: context cancellation guard at phase entry.
	if err := ctx.Err(); err != nil {
		log.Error("phaseValidate: context cancelled before start: %v", err)
		return sf.Transition(state.StateFailedRebuild, state.PhaseValidate, "context cancelled: "+err.Error())
	}

	// v1.235 row 486: a disabled or bypassed run loaded no ruleset and started no unit,
	// so the runtime-health assertions do not apply. It proves the DISABLED invariants
	// instead and records NOT_APPLICABLE_DISABLED as the convergence verdict (never
	// VERIFIED). Authority files are NOT rewritten (nothing was taken over) and the
	// wedged-timer hardening does not run (nothing may be started).
	resolveLifecycleMode(exec, pd, log)
	if pd.enforcementSkipped() {
		return validateDisabledRun(exec, sf, log, pd)
	}

	// 1. Write authority files
	validate.WriteAuthorityFiles(exec, pd.decision, log)

	// 2. Run permissions enforce (G10 — full FHS permissions fix)
	validate.RunPermissionsEnforce(exec, log)
	// 2b. v1.238 D5: one advisory line for operator *.conf.local settings that need attention
	// (CLI update, DEB and RPM all reach this phase). Never fails the run.
	validate.RunConfigLocalNotice(exec, log)

	// 3. Run assertions (VALIDATE_1)
	// PR26.2: derive panel-survival policy from operator flags. The
	// adapter registry is consulted by panelfw (empty in PR26.2 —
	// effectively a no-op until PR26.3 lands the first adapter).
	policy := panelfw.DefaultPolicy()
	policy.OperatorDisabled = pd.noPanel
	opts := validate.AssertionOpts{}.WithPanelPolicy(policy)
	// v1.223.0 verdict-truth: systemd-payload assertion inputs come from the real
	// host by default (nil), or from a DATA test-injection carrier (nil-safe).
	opts.SSHPorts = pd.allSSHPorts()
	opts.SystemdPayloadInputs = pd.inject.payload()
	opts.LogRetentionValidator = pd.inject.logValidator()
	// v1.222.1 Lane 4: capture the FATAL failed-unit set and propagate the
	// STRUCTURED names into install_state (SERVICES_FAILED + attribution).
	var failedUnits []validate.FailedUnitPostInstall
	opts.FailedUnitsOut = &failedUnits
	// v1.228.5: feed the durable whitelist convergence verdict recorded by
	// phaseConfigure (phases.go:594/596) to the whitelist_convergence_ok assertion,
	// so a failed whitelist.d projection ends the run DEGRADED instead of COMMITTED.
	// opts is reused verbatim for VALIDATE_2 below, so the verdict carries to both
	// passes. On a repair/resume that starts at PhaseValidate (phaseConfigure
	// SKIPPED) this is the value main() read from disk (main.go:145) — the last
	// recorded convergence truth, and "" on a pre-v1.228.5 record, which the
	// assertion reports as UNKNOWN rather than as a pass or a failure.
	opts.WhitelistConvergence = sf.WhitelistConvergence
	// v1.230.0 Gate 6R: feed the post-update convergence verdict recorded by phaseSwitch
	// so an unproven convergence ends the run DEGRADED instead of COMMITTED. On a
	// repair/resume that starts at PhaseValidate this is the value read from disk — the
	// last recorded convergence truth, and "" on a pre-v1.230.0 record, which the
	// assertion reports as UNKNOWN rather than as a pass or a failure.
	opts.ConvergenceVerified = sf.ConvergenceVerified
	// v1.223.0 verdict-truth (owner ruling: per-pass resolution): VALIDATE_1
	// resolves ONE authoritative health verdict for the health_resource_policy_active
	// assertion. When phaseConfigure ran this process pd.healthResource is populated
	// and reused ("current"); on a repair/resume that begins at PhaseValidate
	// (phaseConfigure SKIPPED) pd.healthResource is the zero struct, so the resolver
	// verifies LIVE systemd read-only ("live") instead of feeding a zero verdict into
	// the assertion (BUG-REPAIR-HEALTH-VERDICT-EMPTY). The optional injected profile
	// forces a deterministic tier for execution-path tests (nil → canonical /proc).
	resolved1 := services.ResolveHealthResourceVerdict(exec, sf, log, pd.healthResource, version.Version, pd.inject.profile())
	opts.HealthResource = &resolved1
	results := validate.RunAssertionsWithOpts(exec, pd.sshPort, log, opts)
	persistFailedUnits(sf, failedUnits)

	// 4. Set immutable flags on security-critical files (G8)
	validate.SetImmutableFlags(exec, log)

	// 5. D-INSTALL-TIMER-RELOAD hardening (v1.154.0): conditional daemon-reload
	// + restart of any nftban timer left in the dns2-class wedged state
	// (active but never scheduled — Trigger=n/a). Single call site; covers all
	// terminal paths below (VALIDATE_1 COMMITTED, VALIDATE_2 COMMITTED, and
	// DEGRADED) because it runs after every unit/permission mutation in this
	// phase has settled and before any state transition. Warn-only / non-fatal,
	// matching the existing installer daemon-reload at phaseSwitch step 6.
	services.RestartWedgedTimers(ctx, exec, log, services.KnownTimers())

	if validate.AllPassed(results) {
		log.Info("all post-install assertions passed — COMMITTED")
		_ = exec.Remove(fhs.InstallFailedMarker)
		phaseEndMarker(log, "validate")
		return sf.Transition(state.StateCommitted, state.PhaseValidate, "")
	}

	// v1.98 INV-I-010: Some assertions failed → try safe auto-fix ONCE
	failed := validate.FailedNames(results)
	log.Warn("VALIDATE_1: %d assertions failed: %s", len(failed), strings.Join(failed, ", "))
	log.Info("attempting bounded safe auto-fix (permissions enforce only, INV-I-011/012)...")

	// V125 R-3: ctx check before the auto-fix retry. VALIDATE_1 has
	// already run; if the context expired between then and now, prefer
	// recording the cancellation over launching a 30-second permissions
	// enforce that the caller no longer wants to wait for.
	if err := ctx.Err(); err != nil {
		log.Error("phaseValidate: context cancelled before auto-fix retry: %v", err)
		return sf.Transition(state.StateFailedRebuild, state.PhaseValidate, "context cancelled: "+err.Error())
	}

	// Run ONLY permissions enforce — bounded, safe, idempotent (INV-I-011).
	// This fixes ownership/mode on NFTBan-managed paths only.
	// Does NOT run 'health fix all' which would cross authority boundaries
	// (disabling UFW/firewalld/fail2ban, triggering rebuild, GeoIP download, etc.)
	fixRes := exec.RunTimeout(30*time.Second, fhs.NftbanCLI, "permissions", "enforce")
	if fixRes.ExitCode == 0 {
		log.Info("permissions enforce completed — re-validating (INV-I-013)")
	} else {
		log.Warn("permissions enforce returned exit %d — re-validating anyway", fixRes.ExitCode)
	}

	// v1.223.0 verdict-truth (owner ruling: per-pass resolution): re-resolve the
	// health verdict FRESH before VALIDATE_2 so it reflects CURRENT live truth (e.g.
	// a drop-in that only becomes effective after the daemon-reload the retry may
	// have triggered), NOT a cached VALIDATE_1 verdict. The extra read-only
	// `systemctl show` happens ONLY on this DEGRADED retry path — accepted. The
	// verdict-truth invariant belongs to validation, not to the permissions-enforce
	// retry step.
	resolved2 := services.ResolveHealthResourceVerdict(exec, sf, log, pd.healthResource, version.Version, pd.inject.profile())
	opts.HealthResource = &resolved2

	// v1.98 INV-I-013: Re-run assertions (VALIDATE_2) — only this result counts
	results2 := validate.RunAssertionsWithOpts(exec, pd.sshPort, log, opts)
	persistFailedUnits(sf, failedUnits) // final-pass semantics: recovered units clear SERVICES_FAILED

	if validate.AllPassed(results2) {
		log.Info("VALIDATE_2: all assertions passed after safe auto-fix — COMMITTED")
		_ = exec.Remove(fhs.InstallFailedMarker)
		phaseEndMarker(log, "validate")
		return sf.Transition(state.StateCommitted, state.PhaseValidate, "")
	}

	// Still failing after auto-fix → DEGRADED (INV-I-008)
	failed2 := validate.FailedNames(results2)
	// v1.135: include each failing assertion's Detail (when present) so the
	// specific cause — e.g. the timer named by core_timers_active_or_scheduled_ok
	// — reaches FAILURE_REASON, not just the bare assertion name.
	var reasonParts []string
	for _, r := range results2 {
		if r.Passed {
			continue
		}
		if r.Detail != "" {
			reasonParts = append(reasonParts, r.Name+" ("+r.Detail+")")
		} else {
			reasonParts = append(reasonParts, r.Name)
		}
	}
	reason := "failed assertions after safe auto-fix: " + strings.Join(reasonParts, "; ")
	log.Warn("VALIDATE_2: %d assertions still failed — DEGRADED: %s", len(failed2), reason)
	pd.rules = readRules(exec)
	return sf.Transition(state.StateDegraded, state.PhaseValidate, reason)
}

// rulesState is what the kernel says about the NFTBan rules.
type rulesState int

const (
	rulesPresent rulesState = iota // both tables with their input chain
	rulesAbsent                    // the kernel was read and a table or an input chain is missing
	rulesUnknown                   // the kernel could not be read: never a success
)

// readRules reads the kernel. A table without its input chain protects nothing.
func readRules(exec executor.Executor) rulesState {
	if exec.Run("nft", "list", "tables").ExitCode != 0 {
		return rulesUnknown
	}
	for _, fam := range []string{"ip", "ip6"} {
		if !exec.NftTableExists(fam, "nftban") || exec.Run("nft", "list", "chain", fam, "nftban", "input").ExitCode != 0 {
			return rulesAbsent
		}
	}
	return rulesPresent
}

// validateDisabledRun is phaseValidate for a run that skipped enforcement
// (v1.235 row 486). It never mutates the firewall or starts a unit.
//
//	switch INVALID / UNKNOWN     -> FAILED_CONFIG_INVALID (K2 / K2-c), reason = the skip reason
//	all disabled invariants pass -> COMMITTED, reason = the skip reason
//	any fails                    -> DEGRADED,  reason = skip reason + failures
func validateDisabledRun(exec executor.Executor, sf *state.StateFile, log *logging.Logger, pd *phaseData) error {
	validate.RunPermissionsEnforce(exec, log)

	if pd.switchInvalid {
		// K2 / K2-c (owner 2026-10-08): a CONFIGURATION failure, never COMMITTED or DEGRADED
		// ("completed with warnings"), and never FAILED_NO_FIREWALL (the existing firewall was
		// deliberately left running). The package scripts fail the transaction on this state.
		validate.SetImmutableFlags(exec, log)
		reason := pd.skipReason()
		log.Error("%s", reason)
		return sf.Transition(state.StateFailedConfigInvalid, state.PhaseValidate, reason)
	}

	mode := validate.ModeStoredDisabled
	if pd.bypassActive {
		mode = validate.ModeEmergencyBypass
	}
	opts := validate.AssertionOpts{}
	opts.SystemdPayloadInputs = pd.inject.payload()
	results := validate.RunDisabledAssertions(exec, log, mode, switchop.BootProjectionPath, opts)

	validate.SetImmutableFlags(exec, log)

	sf.ConvergenceVerified = string(switchop.ConvergenceNotApplicableDisabled)
	if validate.AllPassed(results) {
		log.Info("%s — COMMITTED (disabled invariants verified)", pd.skipReason())
		_ = exec.Remove(fhs.InstallFailedMarker)
		phaseEndMarker(log, "validate")
		return sf.Transition(state.StateCommitted, state.PhaseValidate, "")
	}
	var parts []string
	for _, r := range results {
		if r.Passed {
			continue
		}
		if r.Detail != "" {
			parts = append(parts, r.Name+" ("+r.Detail+")")
		} else {
			parts = append(parts, r.Name)
		}
	}
	reason := pd.skipReason() + " — disabled invariants failed: " + strings.Join(parts, "; ")
	log.Warn("%s", reason)
	return sf.Transition(state.StateDegraded, state.PhaseValidate, reason)
}
