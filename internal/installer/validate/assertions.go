// =============================================================================
// NFTBan v1.73 - Installer Post-Install Assertions
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-validate-assertions"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Post-install kernel + service + state assertions"
// meta:inventory.files="internal/installer/validate/assertions.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package validate

import (
	"context"
	"fmt"
	"os"
	"strings"

	"github.com/itcmsgr/nftban/internal/healthresource"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/fhs"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/panelfw"
	"github.com/itcmsgr/nftban/internal/installer/payload"
	"github.com/itcmsgr/nftban/internal/installer/services"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
	lr "github.com/itcmsgr/nftban/internal/logretention"
)

// AssertionResult holds the outcome of a single assertion.
type AssertionResult struct {
	Name   string
	Passed bool
	Detail string
}

// AssertionOpts carries policy + dependency injections that downstream
// assertions need. New in PR26.2 to thread the panel-survival policy
// through without forcing every existing caller to construct one.
//
// Zero-value AssertionOpts is safe: PanelPolicy defaults to
// panelfw.DefaultPolicy() (RequirePanelSuccess=true, AllowPanelAbsent=true,
// OperatorDisabled=false) when unset, and PanelAdapters defaults to
// the global registry (currently empty in PR26.2).
type AssertionOpts struct {
	// PanelPolicy controls how the panel-survival assertion converts
	// adapter outcomes into a pass/fail verdict. PR26.3+ wires this
	// from the operator's --no-panel flag and any future policy
	// flags through the installer's globalPhaseData.
	PanelPolicy panelfw.PanelPolicy

	// PanelAdapters is an optional adapter slice override. When nil,
	// the assertion uses panelfw.RegisteredAdapters(). Tests pass a
	// fixture-controlled slice (typically containing FakePanelAdapter)
	// to exercise the framework without touching the global registry.
	PanelAdapters []panelfw.PanelAdapter

	// panelPolicySet records whether the caller explicitly set
	// PanelPolicy. Internal — used by RunAssertionsWithOpts to
	// decide between caller-provided and DefaultPolicy(). Exposed
	// via WithPanelPolicy.
	panelPolicySet bool

	// SSHPorts are all SSH ports that must be open (ssh_in_set). Empty: only the sshPort argument.
	SSHPorts []int

	// HealthResource is the v1.222.1 health-resource reconciliation verdict
	// produced in phaseConfigure. When non-nil, the health_resource_policy_active
	// assertion consumes it (single policy path — no recomputation). Nil in
	// contexts that did not run the reconciler (assertion is skipped/PASS).
	HealthResource *healthresource.Verdict

	// SystemdPayloadInputs, when non-nil, is used VERBATIM by RunAssertionsWithOpts
	// in place of GatherSystemdPayloadInputs(real host). v1.223.0 verdict-truth:
	// DATA-only dependency-injection so the systemd-payload assertions are
	// exercisable off-host WITHOUT a mutable package global or var-func seam.
	// Production leaves it nil → the real host gather runs (byte-identical default).
	// Fail-safe is PRESERVED: an empty/zero injected value is fed to
	// ValidateInstalledSystemdPayload exactly like an empty real gather — there is
	// NO nil/empty→PASS shortcut, so PAYLOAD-INVENTORY-001 (and the failed-unit
	// query-error fail-closed) still fire on injected inputs that warrant them.
	SystemdPayloadInputs *SystemdPayloadInputs

	// LogRetentionValidator, when non-nil, overrides the logrotate policy validator
	// used by the logretention_policy_ready assertion. v1.223.0 verdict-truth: nil in
	// production (the assertion then uses the package readinessValidator → the real
	// `logrotate -d`); execution-path tests inject a deterministic validator so the
	// assertion does NOT depend on the `logrotate` binary being installed (it is
	// absent in CI containers). Bounded DI, mirrors SystemdPayloadInputs.
	LogRetentionValidator lr.Validator

	// FailedUnitsOut, when non-nil, receives the FINAL-pass FATAL failed-unit set
	// (spr.FailedUnits) so the caller (phaseValidate) can propagate the STRUCTURED
	// names into install_state SERVICES_FAILED — the v1.222.1 Lane 4 fix for
	// BUG-INSTALLER-FAILED-UNITS-STRUCTURED-STATE-NOT-POPULATED. Recovered/auxiliary
	// units are excluded (only fatal, DEGRADED-causing units).
	FailedUnitsOut *[]FailedUnitPostInstall

	// WhitelistConvergence is the v1.228.5 durable whitelist convergence verdict
	// as persisted in install_state WHITELIST_CONVERGENCE. Callers pass the value
	// they hold (phaseValidate: the verdict phaseConfigure just recorded on the
	// live StateFile; revalidate: the value read back from disk). Consumed by the
	// whitelist_convergence_ok assertion — DATA only, no recomputation here
	// (SyncWhitelist is a mutation and must never run inside validation).
	//
	// BACKWARD COMPATIBILITY (explicit, not incidental): "" means NOT EVALUATED —
	// either an install_state written before v1.228.5 (no WHITELIST_CONVERGENCE=
	// line at all → the parser leaves the field zero) or a caller that does not
	// evaluate this dimension. "" is never read as CONVERGED and never converted
	// into a FAILED. It mirrors the nil-HealthResource SKIP convention above.
	WhitelistConvergence string

	// ConvergenceVerified is the v1.230.0 Gate 6R post-update convergence verdict as
	// persisted in install_state CONVERGENCE_VERIFIED. DATA only — the verification
	// itself (switchop.VerifyPostUpdateConvergence) runs in phaseSwitch, where the
	// BEFORE reading of the effective generation exists; re-probing here could only see
	// the AFTER value and would prove nothing.
	//
	// "" means NOT EVALUATED — a pre-v1.230.0 install_state, or a caller that does not
	// evaluate this dimension. ⛔ Never read as VERIFIED, never converted into a FAIL.
	ConvergenceVerified string
}

// WithPanelPolicy returns a copy of opts with PanelPolicy set and the
// internal "set" flag enabled, so RunAssertionsWithOpts honors the
// override even when the caller passes a zero-value PanelPolicy.
func (o AssertionOpts) WithPanelPolicy(p panelfw.PanelPolicy) AssertionOpts {
	o.PanelPolicy = p
	o.panelPolicySet = true
	return o
}

// RunAssertions performs all post-install assertions with default
// AssertionOpts (panelfw.DefaultPolicy, empty adapter override).
// Equivalent to RunAssertionsWithOpts(exec, sshPort, log, AssertionOpts{}).
//
// Existing callers stay source-compatible. Production paths that need
// to feed an operator-derived policy use RunAssertionsWithOpts.
func RunAssertions(exec executor.Executor, sshPort int, log *logging.Logger) []AssertionResult {
	return RunAssertionsWithOpts(exec, sshPort, log, AssertionOpts{})
}

// RunAssertionsWithOpts is the policy-aware entry point. The new
// panel-survival assertion (PR26.2) consumes opts.PanelPolicy /
// opts.PanelAdapters; every other assertion is unchanged from the
// pre-PR26.2 surface.
func RunAssertionsWithOpts(exec executor.Executor, sshPort int, log *logging.Logger, opts AssertionOpts) []AssertionResult {
	var results []AssertionResult

	results = append(results, assertNftablesActive(exec, log))
	results = append(results, assertNftbanTable(exec, "ip", log))
	results = append(results, assertNftbanTable(exec, "ip6", log))
	results = append(results, assertNftbanChain(exec, log))
	sshPorts := opts.SSHPorts
	if len(sshPorts) == 0 {
		sshPorts = []int{sshPort}
	}
	results = append(results, assertSSHInSet(exec, sshPorts, log))
	results = append(results, assertNoEmergencyTable(exec, log))
	results = append(results, assertDaemonActive(exec, log))
	results = append(results, assertSELinuxDomain(exec, log))
	results = append(results, assertInstallStateFile(exec, log))
	results = append(results, assertPayloadInventory(exec, log))
	results = append(results, assertConfigIntegrity(exec, log))
	results = append(results, assertLogretentionPolicyReady(opts, log))

	// PR26.1: systemd-payload invariants. One gather call feeds four
	// assertions so we don't walk the unit dirs (or call systemctl)
	// four times. Inventory paths are derived from existing
	// payload.VerifyInventory's required-set; PAYLOAD-INVENTORY-001
	// fails closed when nothing is supplied (every nftban-owned
	// referenced path becomes "unknown"), so the gatherer SHOULD
	// pass a populated set in production.
	// v1.223.0: use the injected inputs verbatim when supplied (tests), else gather
	// from the real host (production default). Substitution ONLY — the validator and
	// its fail-safe semantics are unchanged: an empty injected value validates the
	// same as an empty real gather.
	var in SystemdPayloadInputs
	if opts.SystemdPayloadInputs != nil {
		in = *opts.SystemdPayloadInputs
	} else {
		in, _ = GatherSystemdPayloadInputs(exec, log, defaultInventoryPaths())
	}
	spr := ValidateInstalledSystemdPayload(in)
	// v1.222.1 Lane 4: hand the FATAL failed-unit set back to the caller so the
	// STRUCTURED names reach install_state (single source of truth for remediation).
	if opts.FailedUnitsOut != nil {
		*opts.FailedUnitsOut = append((*opts.FailedUnitsOut)[:0], spr.FailedUnits...)
	}
	results = append(results,
		assertSystemdExecStartPaths(spr, log),
		assertSystemdTimerPair(spr, log),
		assertSystemdPayloadInventory(spr, log),
		assertFailedUnitsPostInstall(spr, log),
	)
	// v1.174: clear the stale systemd failed-state latch for units classified
	// WARN_PRE_EXISTING_RECOVERED (and ONLY those) — see resetRecoveredPreExistingUnits.
	resetRecoveredPreExistingUnits(exec, log, spr)

	// v1.135 CORE-TIMER-ENABLED-001: critical core timers must be enabled +
	// active/scheduled (or NFTBAN_RECONCILE_CORE_TIMERS=false — intentional).
	tin := GatherTimerInputs(exec, log)
	results = append(results, assertCriticalTimersEnabled(ValidateCriticalTimers(tin), log))
	// v1.234.0: VAL-TIMER-001 parity, evaluated HERE, after phaseConfigure started the
	// core timers. The install-context rebuild defers exactly this finding to the
	// installer (TIMER_LIVENESS_DEFERRED_TO_INSTALLER); this is where it is discharged.
	results = append(results, assertTimerLiveness(exec, log))

	// PR26.2: PANEL-SURVIVAL-001. The framework runs registered
	// adapters and produces a Fatal verdict per policy; failure
	// blocks StateCommitted via the existing AllPassed gate.
	results = append(results, assertPanelSurvival(exec, log, opts))
	results = append(results, assertHealthResourcePolicyActive(opts, log))
	// v1.228.5: durable whitelist convergence verdict → final-state effect.
	// DATA-only (opts.WhitelistConvergence); issues no commands. An unset field
	// ("") is the legacy/not-evaluated case and PASSES as UNKNOWN, so every
	// existing caller (RunAssertions, RunWithBoundedFix, fixtures) is unchanged.
	results = append(results, assertWhitelistConvergence(opts, log))
	// v1.230.0 Gate 6R: end-to-end convergence verdict → final-state effect. DATA-only
	// (opts.ConvergenceVerified); issues no commands. "" is the legacy/not-evaluated
	// case and PASSES as UNKNOWN, so every existing caller is unchanged.
	results = append(results, assertPostUpdateConvergence(opts, log))

	passed := 0
	for _, r := range results {
		if r.Passed {
			passed++
		}
	}
	log.Info("assertions: %d/%d passed", passed, len(results))
	return results
}

// AllPassed returns true if all assertions passed.
func AllPassed(results []AssertionResult) bool {
	for _, r := range results {
		if !r.Passed {
			return false
		}
	}
	return true
}

// FailedNames returns the names of all failed assertions.
func FailedNames(results []AssertionResult) []string {
	var names []string
	for _, r := range results {
		if !r.Passed {
			names = append(names, r.Name)
		}
	}
	return names
}

func assertNftablesActive(exec executor.Executor, log *logging.Logger) AssertionResult {
	active := exec.ServiceActive("nftables")
	r := AssertionResult{Name: "nftables_active", Passed: active || switchop.NftablesUnitOptional(exec)}
	if !r.Passed {
		r.Detail = "nftables.service not active"
		if held := switchop.NftablesHeldBy(exec); held != "" {
			r.Detail += ": starting it would stop " + held + ", which NFTBan never changes"
		}
		log.Warn("ASSERT nftables_active: FAIL")
	} else {
		log.Debug("ASSERT nftables_active: PASS")
	}
	return r
}

func assertNftbanTable(exec executor.Executor, family string, log *logging.Logger) AssertionResult {
	name := "nftban_table_" + family
	exists := exec.NftTableExists(family, "nftban")
	r := AssertionResult{Name: name, Passed: exists}
	if !exists {
		r.Detail = family + " nftban table missing from kernel"
		log.Warn("ASSERT %s: FAIL", name)
	} else {
		log.Debug("ASSERT %s: PASS", name)
	}
	return r
}

func assertNftbanChain(exec executor.Executor, log *logging.Logger) AssertionResult {
	// Check for input chain in ip nftban
	res := exec.Run("nft", "list", "chain", "ip", "nftban", "input")
	passed := res.ExitCode == 0
	r := AssertionResult{Name: "nftban_input_chain", Passed: passed}
	if !passed {
		r.Detail = "ip nftban input chain missing"
		log.Warn("ASSERT nftban_input_chain: FAIL")
	} else {
		log.Debug("ASSERT nftban_input_chain: PASS")
	}
	return r
}

// assertSSHInSet: every SSH port is in tcp_ports_in, for IPv4 and IPv6, by an exact question to the
// kernel (executor.PortInSet). A family whose table is missing is reported by nftban_table_<family>.
func assertSSHInSet(exec executor.Executor, sshPorts []int, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "ssh_in_set"}
	checked := 0
	var bad []string
	for _, family := range []string{"ip", "ip6"} {
		if family == "ip6" && !exec.NftTableExists(family, "nftban") {
			continue
		}
		for _, port := range sshPorts {
			if port <= 0 {
				continue
			}
			checked++
			present, err := executor.PortInSet(exec, family, "tcp_ports_in", port)
			if err != nil {
				bad = append(bad, "cannot list "+family+" nftban tcp_ports_in: "+err.Error())
				break
			}
			if !present {
				bad = append(bad, fmt.Sprintf("SSH port %d not in %s nftban tcp_ports_in", port, family))
			}
		}
	}
	switch {
	case checked == 0:
		r.Passed, r.Detail = true, "no SSH port configured"
	case len(bad) > 0:
		r.Detail = strings.Join(bad, "; ")
		log.Warn("ASSERT ssh_in_set: FAIL — %s", r.Detail)
	default:
		r.Passed = true
		log.Debug("ASSERT ssh_in_set: PASS — ports %v present", sshPorts)
	}
	return r
}

func assertNoEmergencyTable(exec executor.Executor, log *logging.Logger) AssertionResult {
	exists := exec.NftTableExists("inet", "nftban_install_emergency")
	r := AssertionResult{Name: "no_emergency_table", Passed: !exists}
	if exists {
		r.Detail = "inet nftban_install_emergency table still present"
		log.Warn("ASSERT no_emergency_table: FAIL")
	} else {
		log.Debug("ASSERT no_emergency_table: PASS")
	}
	return r
}

func assertDaemonActive(exec executor.Executor, log *logging.Logger) AssertionResult {
	active := exec.ServiceActive("nftband.service")
	r := AssertionResult{Name: "daemon_active", Passed: active}
	if !active {
		r.Detail = "nftband.service not active"
		log.Warn("ASSERT daemon_active: FAIL")
	} else {
		log.Debug("ASSERT daemon_active: PASS")
	}
	return r
}

// selinuxDomainFix is the operator action printed when the NFTBan SELinux policy
// module is not in force on an Enforcing host.
const selinuxDomainFix = "fix: install selinux-policy-devel, then reinstall nftban-core (it compiles the module for this host)"

// assertSELinuxDomain — v1.240 (SEL-EL10-1-POLICY-PP-VERSION-24-NOT-LOADABLE).
//
// On an SELinux Enforcing host nftband must run in its own domain (nftband_t).
// When the shipped policy module cannot be loaded (measured: Rocky 10.1 rejected
// a module built at policy module version 24, range 4-23) the package %post only
// printed a WARNING; nftband then ran as init_t, NoNewPrivileges blocked every
// exec of /usr/sbin/nft, and the install ended DEGRADED for an unrelated-looking
// reason (whitelist convergence). This assertion names the real cause and the
// fix in one line.
//
// Not Enforcing (Permissive, Disabled, no SELinux tooling, Debian/Ubuntu): PASS.
// Enforcing: FAIL when the nftban module is not listed by `semodule -l`, or when
// the running nftband is labelled with a domain other than nftband_t.
func assertSELinuxDomain(exec executor.Executor, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "selinux_domain", Passed: true}
	ge := exec.Run("getenforce")
	if ge.ExitCode != 0 || strings.TrimSpace(ge.Stdout) != "Enforcing" {
		log.Debug("ASSERT selinux_domain: PASS (SELinux not enforcing)")
		return r
	}
	loaded := false
	if sm := exec.Run("semodule", "-l"); sm.ExitCode == 0 {
		for _, line := range strings.Split(sm.Stdout, "\n") {
			f := strings.Fields(line)
			if len(f) > 0 && f[0] == "nftban" {
				loaded = true
				break
			}
		}
	}
	if !loaded {
		r.Passed = false
		r.Detail = "SELinux Enforcing but the nftban policy module is not loaded, so nftband runs without its domain and cannot run nft; " + selinuxDomainFix
		log.Warn("ASSERT selinux_domain: FAIL — %s", r.Detail)
		return r
	}
	if ps := exec.Run("ps", "-C", "nftband", "-o", "label="); ps.ExitCode == 0 {
		for _, line := range strings.Split(ps.Stdout, "\n") {
			label := strings.TrimSpace(line)
			if label != "" && !strings.Contains(label, ":nftband_t:") {
				r.Passed = false
				r.Detail = "SELinux Enforcing and the nftban module is loaded, but nftband runs as " + label + " instead of nftband_t (file labels not applied: restorecon -R /usr/lib/nftban/bin, then systemctl restart nftband)"
				log.Warn("ASSERT selinux_domain: FAIL — %s", r.Detail)
				return r
			}
		}
	}
	log.Debug("ASSERT selinux_domain: PASS")
	return r
}

func assertInstallStateFile(exec executor.Executor, log *logging.Logger) AssertionResult {
	exists := exec.FileExists(fhs.StateDir + "/install_state")
	r := AssertionResult{Name: "state_file_exists", Passed: exists}
	if !exists {
		r.Detail = "install_state file missing"
		log.Warn("ASSERT state_file_exists: FAIL")
	} else {
		log.Debug("ASSERT state_file_exists: PASS")
	}
	return r
}

// assertPayloadInventory (v1.98.2 R-3, issue #463): material install
// completeness check. Every install (source OR package) must produce the
// canonical set of destinations defined in payload.VerifyInventory. Missing
// entries indicate either a broken payload stage or a tampered install —
// both must surface as a failed assertion rather than a clean COMMITTED.
func assertPayloadInventory(exec executor.Executor, log *logging.Logger) AssertionResult {
	ok, missing := payload.VerifyInventory(exec)
	r := AssertionResult{Name: "payload_inventory_ok", Passed: ok}
	if !ok {
		r.Detail = "missing required payload: " + strings.Join(missing, ", ")
		log.Warn("ASSERT payload_inventory_ok: FAIL — missing %d: %s",
			len(missing), strings.Join(missing, ", "))
	} else {
		log.Debug("ASSERT payload_inventory_ok: PASS")
	}
	return r
}

// assertLogretentionPolicyReady (v1.222.0 DELTA-L1): the POST-GENERATION
// readiness invariant. /etc/logrotate.d/nftban is derived state (removed from the
// static payload inventory), so its presence is NOT proved by
// payload_inventory_ok. This assertion closes the gap: after generation + the
// fail-safe template copy have run, an install may only be COMMITTED when a VALID
// ACTIVE policy exists — the generated policy (state hash matches => generated) OR
// a valid bounded fallback (validates, self-heal pending). A missing / empty /
// invalid / hash-drifted / journal-stuck policy fails here => DEGRADED, never a
// false-clean COMMITTED. Paths are the fixed production defaults (env-overridable
// for tests via NFTBAN_LR_MAIN / NFTBAN_LR_STATE).
// readinessValidator is nil in production — lr.Readiness then uses the real
// logrotate DefaultValidator. Tests set it to a stub so the assertion is
// exercisable without logrotate installed.
var readinessValidator lr.Validator

func assertLogretentionPolicyReady(opts AssertionOpts, log *logging.Logger) AssertionResult {
	envOr := func(k, def string) string {
		if v := os.Getenv(k); v != "" {
			return v
		}
		return def
	}
	// v1.223.0: prefer the caller-injected validator (execution-path tests); nil in
	// production → the package readinessValidator (itself nil → real `logrotate -d`).
	validator := opts.LogRetentionValidator
	if validator == nil {
		validator = readinessValidator
	}
	res := lr.Readiness(lr.ReadinessOptions{
		MainPath:     envOr("NFTBAN_LR_MAIN", "/etc/logrotate.d/nftban"),
		SuricataPath: envOr("NFTBAN_LR_SURICATA", "/etc/logrotate.d/nftban-suricata"),
		StatePath:    envOr("NFTBAN_LR_STATE", "/var/lib/nftban/generated/logrotate/nftban-effective.state.json"),
		TemplatePath: envOr("NFTBAN_LR_TEMPLATE", "/etc/nftban/templates/nftban.logrotate"),
		Validator:    validator,
	})
	r := AssertionResult{Name: "logretention_policy_ready", Passed: res.Ready()}
	if res.Ready() {
		r.Detail = fmt.Sprintf("%s (source=%s)", res.Verdict, res.PolicySource)
		if res.Verdict == lr.ReadyFallback {
			// truthful COMMITTED_WITH_WARNING: policy present + valid, but it is the
			// bounded fallback, not the generated one — self-heal pending.
			log.Warn("ASSERT logretention_policy_ready: PASS (FALLBACK) — bounded template policy active; generation self-heals on the next maintenance cycle")
		} else {
			log.Debug("ASSERT logretention_policy_ready: PASS — %s", r.Detail)
		}
	} else {
		r.Detail = fmt.Sprintf("%s: %s", res.Verdict, res.Reason)
		log.Warn("ASSERT logretention_policy_ready: FAIL — %s (validation=%s); remediation: %s",
			r.Detail, res.ValidationResult, res.Remediation)
	}
	return r
}

// assertHealthResourcePolicyActive (v1.222.1 HEALTH-OOM Lane 2) is a DEDICATED
// assertion — it is deliberately NOT folded into failed_units_postinstall_ok
// (different defect class). It consumes the structured reconciliation verdict
// stashed by phaseConfigure (opts.HealthResource, single policy path — no
// recomputation) and enforces the host-class contract: small → FALLBACK_MATCH or
// ACTIVE_MATCH passes; medium/large → ACTIVE_MATCH required because the packaged
// fallback (256M hard) is the proven-defective limit there.
func assertHealthResourcePolicyActive(opts AssertionOpts, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "health_resource_policy_active", Passed: true}
	v := opts.HealthResource
	// nil = this caller does not evaluate the health verdict (e.g. a context that
	// never wires it) → legitimate SKIP.
	if v == nil {
		r.Detail = "not evaluated (health verdict not supplied in this context)"
		log.Debug("ASSERT health_resource_policy_active: SKIP — no verdict supplied")
		return r
	}
	// v1.223.0: a zero STRUCT must NEVER reach the assertion — every validation
	// entry point resolves a real verdict first (services.ResolveHealthResourceVerdict).
	// If one does, the wiring regressed: FAIL CLOSED. Never silently pass unverified
	// protection (the inverse of BUG-REPAIR-HEALTH-VERDICT-EMPTY) and never fabricate
	// the misleading 0/0 policy failure.
	if v.IsZero() {
		r.Passed = false
		r.Detail = "health verdict UNRESOLVED (resolver did not run for this path) — failing closed rather than committing unverified protection"
		log.Error("ASSERT health_resource_policy_active: FAIL-CLOSED — a zero verdict reached validation; ResolveHealthResourceVerdict must run before the assertion")
		return r
	}
	// v1.223.0 LOCKED UNAVAILABLE policy: live protection genuinely could not be
	// verified (no systemd read AND no persisted evidence). A protection-REQUIRED
	// tier (medium/large) must NOT commit unverified → FAIL (prevents the inverse
	// bug: false SUCCESS from missing truth). A non-required tier (small) is
	// advisory only. UNAVAILABLE is never a silent COMMIT path for medium/large.
	if v.EffectiveState == healthresource.StateUnavailable {
		if healthresource.ProtectionRequired(v.Profile.Tier) {
			r.Passed = false
			r.Detail = fmt.Sprintf("OOM protection REQUIRED (tier=%s) but UNVERIFIABLE: %s", v.Profile.Tier, v.ValidationError)
			log.Warn("ASSERT health_resource_policy_active: FAIL — required OOM protection UNVERIFIABLE on %s: %s", v.Profile.Tier, v.ValidationError)
			return r
		}
		r.Detail = fmt.Sprintf("protection UNVERIFIABLE but not required (tier=%s): %s", v.Profile.Tier, v.ValidationError)
		log.Warn("ASSERT health_resource_policy_active: advisory UNVERIFIABLE (tier not protection-required) — %s", v.ValidationError)
		return r
	}
	if v.Acceptable() {
		r.Detail = fmt.Sprintf("%s tier=%s effective=%d/%d protection_active=%t",
			v.EffectiveState, v.Profile.Tier, v.EffectiveHigh, v.EffectiveMax, v.ProtectionActive)
		log.Debug("ASSERT health_resource_policy_active: PASS — %s", r.Detail)
		return r
	}
	r.Passed = false
	suffix := ""
	if v.ValidationError != "" {
		suffix = " error=" + v.ValidationError
	}
	r.Detail = fmt.Sprintf("profile=%s state=%s protection NOT active: calculated %d/%d effective %d/%d (dropins=%s)%s",
		v.Profile.Tier, v.EffectiveState, v.CalculatedHigh, v.CalculatedMax,
		v.EffectiveHigh, v.EffectiveMax, strings.Join(v.LoadedDropIns, " "), suffix)
	log.Warn("ASSERT health_resource_policy_active: FAIL — health resource policy calculated for profile %s but the profile-derived OOM protection is NOT active (state=%s)",
		v.Profile.Tier, v.EffectiveState)
	log.Warn("  expected MemoryHigh=%d MemoryMax=%d; effective MemoryHigh=%d MemoryMax=%d",
		v.CalculatedHigh, v.CalculatedMax, v.EffectiveHigh, v.EffectiveMax)
	return r
}

// Whitelist convergence vocabulary. These are the literals the installer writes
// into install_state WHITELIST_CONVERGENCE:
//   - written by cmd/nftban-installer/phases.go:594 (FAILED) and :596 (CONVERGED)
//   - persisted/parsed by internal/installer/state/file.go:110, :281, :370-371
//
// Deliberately duplicated as literals rather than imported: package validate does
// not depend on package state today, and this assertion consumes a plain string
// handed in by the caller (DATA-only, same shape as the other AssertionOpts
// injections). DEFERRED is part of the contract vocabulary even though no writer
// emits it yet — it is the pre-convergence placeholder, and a reader that ignored
// it would silently accept it as "not FAILED".
const (
	whitelistConvergenceConverged = "CONVERGED"
	whitelistConvergenceFailed    = "FAILED"
	whitelistConvergenceDeferred  = "DEFERRED"
)

// assertWhitelistConvergence (v1.228.5, BUG-REBUILD-DISCARDS-FAILED-WHITELIST-RECONCILE)
// turns the durable whitelist convergence verdict recorded in phaseConfigure into a
// final-state effect, exactly as assertHealthResourcePolicyActive does for the
// health-resource verdict. Without it the field is written and never read, so a
// failed projection of whitelist.d — the layer that carries the operator's
// management IPs and the session IP seeded by safety.AddSessionWhitelist — would
// still report a clean COMMITTED install.
//
// It performs NO live probe: services.SyncWhitelist runs `nftban sync`
// (internal/installer/services/whitelist.go:52), which mutates the running set.
// Validation must stay read-only, so the persisted verdict is the authority.
//
// Verdict mapping:
//
//	CONVERGED  → PASS (healthy for this dimension)
//	FAILED     → FAIL (never clean; blocks COMMITTED via AllPassed)
//	DEFERRED   → FAIL (valid only BEFORE the post-daemon convergence step; reaching
//	             validation means convergence never ran → must not become COMMITTED)
//	""         → PASS-as-UNKNOWN (legacy/not-evaluated; explicitly NOT "converged")
//	other      → FAIL closed (an unrecognized verdict is not evidence of success)
func assertWhitelistConvergence(opts AssertionOpts, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "whitelist_convergence_ok", Passed: true}
	switch opts.WhitelistConvergence {
	case whitelistConvergenceConverged:
		r.Detail = "CONVERGED — durable whitelist.d projected into the running set"
		log.Debug("ASSERT whitelist_convergence_ok: PASS — %s", r.Detail)

	case "":
		// BACKWARD COMPATIBILITY. An install_state written before v1.228.5 carries
		// no WHITELIST_CONVERGENCE= line, so state.StateFile.Read leaves the field
		// "". That is an absence of evidence, not evidence of failure — turning it
		// into a FAIL would mark every pre-v1.228.5 host DEGRADED on its next
		// revalidate. It is equally not evidence of success, so it is reported as
		// UNKNOWN rather than folded into the CONVERGED branch, and it is logged at
		// WARN (a passing assertion's Detail is only surfaced on failure, so a Debug
		// line here would make the unknown genuinely silent).
		r.Detail = "UNKNOWN — no WHITELIST_CONVERGENCE verdict for this path (install_state predates v1.228.5, or this caller does not evaluate it); NOT a convergence claim"
		log.Warn("ASSERT whitelist_convergence_ok: UNKNOWN — no durable-whitelist convergence verdict is available for this path; recorded as not-evaluated, NOT as CONVERGED")

	case whitelistConvergenceFailed:
		r.Passed = false
		r.Detail = "FAILED — the durable whitelist.d layer (including the operator management/session IPs) is NOT projected into the running set"
		log.Error("ASSERT whitelist_convergence_ok: FAIL — install_state records WHITELIST_CONVERGENCE=FAILED; configured whitelist entries are not enforced")
		log.Error("  remediation: re-project with 'nftban sync', then re-run the install/update — the install_state verdict is re-recorded ONLY by an installer run (phaseConfigure); 'nftban update revalidate' alone will NOT clear it")

	case whitelistConvergenceDeferred:
		r.Passed = false
		r.Detail = "DEFERRED reached validation — the post-daemon whitelist convergence step never produced a verdict; DEFERRED is valid only before that step and must not survive as final install truth"
		log.Error("ASSERT whitelist_convergence_ok: FAIL — WHITELIST_CONVERGENCE is still DEFERRED at validation time; the durable whitelist projection was never completed")

	default:
		r.Passed = false
		r.Detail = fmt.Sprintf("unrecognized WHITELIST_CONVERGENCE value %q — failing closed rather than reading an unknown verdict as converged", opts.WhitelistConvergence)
		log.Error("ASSERT whitelist_convergence_ok: FAIL-CLOSED — %s", r.Detail)
	}
	return r
}

const (
	convergenceVerified     = "VERIFIED"
	convergenceNotConverged = "NOT_CONVERGED"
	convergenceDeferred     = "DEFERRED"
	convergenceUnverified   = "UNVERIFIED"
	// v1.232.2: this transaction path does not evaluate convergence at all.
	// Distinct from NOT_CONVERGED (ran and failed) and UNVERIFIED (ran, leg
	// unobservable). Replaces the EMPTY string for that condition.
	convergenceNotEvaluated = "NOT_EVALUATED"
	// v1.235 row 486: NFTBan disabled or bypassed; no ruleset was loaded on purpose.
	convergenceNotApplicableDisabled = "NOT_APPLICABLE_DISABLED"
)

// assertPostUpdateConvergence (v1.230.0 Gate 6R) turns the post-update convergence
// verdict into a final-state effect, exactly as assertWhitelistConvergence does for the
// whitelist verdict.
//
// ⛔ THE FACT IT DEFENDS:
//
//	PACKAGE UPDATED != PROJECTION GENERATED != PROJECTION VALIDATED
//	                != KERNEL RULESET APPLIED != RUNTIME CONVERGED
//
// Without it the installer could report a successful update while convergence was never
// proven — the dns1 shape, where every surface said PASS.
//
// Verdict mapping:
//
//	VERIFIED       → PASS (the only value that may support COMMITTED)
//	NOT_CONVERGED  → FAIL (T3/T4/T6; blocks COMMITTED via AllPassed)
//	DEFERRED       → PASS + WARN — see the note below
//	UNVERIFIED     → PASS + WARN (a leg could not be OBSERVED; absence of evidence)
//	""             → PASS-as-UNKNOWN (legacy/not-evaluated; explicitly NOT "verified")
//	other          → FAIL closed
//
// ⛔ WHY DEFERRED DOES NOT FAIL.
// DEFERRED_RUNTIME is the EXPECTED pre-daemon module-projection deferral, and v1.229.12
// P12-A01 exists precisely because escalating it to a fatal outcome was a production
// defect. Failing it here would re-commit that error for every upgrade. It is equally
// not a verified convergence, so it PASSES with an explicit WARN rather than silently.
//
// ⛔ OWNER RULING (v1.230.0) — THE POLICY QUESTION IS ANSWERED; DO NOT RE-DECIDE IT HERE.
// This arm is the enforcement point of the ruling documented at the top of
// internal/installer/state/machine.go:
//
//	COMPLETE                        -> eligible for COMMITTED
//	DEFERRED_RUNTIME                -> eligible for COMMITTED ONLY when the deferral is
//	                                   explicitly EXPECTED AND the post-start
//	                                   convergence contract proves the runtime converged
//	REFUSED / NOT_EXECUTED / FAILED
//	  / unknown                     -> NEVER COMMITTED
//
// `DEFERRED_RUNTIME == success` IS INCORRECT. This arm passing is NOT that claim: it
// is a PERMITTED INTERMEDIATE DISPOSITION being allowed to continue, while the verdict
// recorded in install_state stays DEFERRED and the WARN stays on the record. Two edits
// are forbidden here, in opposite directions:
//   - setting r.Passed = false on this arm re-introduces P12-A01 for every upgrade;
//   - folding this arm into the convergenceVerified case (or rewriting its Detail to
//     claim convergence) manufactures proof that the deferral itself denies.
//
// What still has to hold before COMMITTED on a deferred run is enforced by the OTHER
// assertions this one deliberately does not duplicate — chiefly
// assertWhitelistConvergence above, which runs on the POST-DAEMON-START verdict
// recorded by phaseConfigure (cmd/nftban-installer/phases.go SyncWhitelist) and FAILS
// on FAILED, on a surviving DEFERRED and on any unrecognised value.
//
// Pinned by the Ruling-1 arms in internal/installer/switchop/convergence_v1230_test.go
// and cmd/nftban-installer/convergence_contract_v1230_test.go.
func assertPostUpdateConvergence(opts AssertionOpts, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "post_update_convergence_verified", Passed: true}
	switch opts.ConvergenceVerified {
	case convergenceVerified:
		r.Detail = "VERIFIED — projection generated and nft -c valid, apply confirmed, effective convergence generation advanced, kernel tables present"
		log.Debug("ASSERT post_update_convergence_verified: PASS — %s", r.Detail)

	case "":
		r.Detail = "UNKNOWN — no CONVERGENCE_VERIFIED verdict for this path (install_state predates v1.230.0, or this caller does not evaluate it); NOT a convergence claim"
		log.Warn("ASSERT post_update_convergence_verified: UNKNOWN — no post-update convergence verdict is available for this path; recorded as not-evaluated, NOT as VERIFIED")

	case convergenceNotConverged:
		r.Passed = false
		r.Detail = "NOT_CONVERGED — end-to-end nftables convergence was NOT established for this transaction; the update is INCOMPLETE"
		log.Error("ASSERT post_update_convergence_verified: FAIL — install_state records CONVERGENCE_VERIFIED=NOT_CONVERGED")
		log.Error("  the package may be current and the daemon may be active; neither is evidence that the kernel converged")
		log.Error("  remediation: re-run the rebuild ('nftban firewall rebuild') or the install/update; the verdict is re-recorded only by an installer run")

	case convergenceDeferred:
		r.Detail = "DEFERRED — the rebuild deferred its module projection; convergence debt is outstanding and this is NOT a verified convergence"
		log.Warn("ASSERT post_update_convergence_verified: DEFERRED — the generation was deliberately not advanced; convergence debt outstanding, NOT recorded as VERIFIED")

	case convergenceNotEvaluated:
		// v1.232.2. Explicit, and deliberately NOT a failure: this transaction
		// path does not evaluate convergence (e.g. update_apply, which renders no
		// current-run boot projection). Such a run terminates APPLIED_UNVERIFIED,
		// never COMMITTED, so the absence of a verdict here is expected and
		// already reflected in the transaction state.
		r.Detail = "NOT_EVALUATED — this transaction path does not evaluate convergence; the run terminates APPLIED_UNVERIFIED, NOT COMMITTED. This is NOT a convergence claim"
		log.Warn("ASSERT post_update_convergence_verified: NOT_EVALUATED — convergence was not evaluated by this path; recorded as not-evaluated, NOT as VERIFIED")

	case convergenceNotApplicableDisabled:
		// v1.235 row 486: the disabled invariants are asserted separately
		// (RunDisabledAssertions); there is no convergence to verify, and this is
		// never recorded as VERIFIED.
		log.Info("ASSERT post_update_convergence_verified: NOT_APPLICABLE_DISABLED: NFTBan disabled or bypassed; no ruleset loaded by design")
	case convergenceUnverified:
		r.Detail = "UNVERIFIED — a convergence leg could not be OBSERVED; absence of evidence, recorded as neither pass nor failure"
		log.Warn("ASSERT post_update_convergence_verified: UNVERIFIED — convergence could not be observed on this path; NOT recorded as VERIFIED")

	default:
		r.Passed = false
		r.Detail = fmt.Sprintf("unrecognized CONVERGENCE_VERIFIED value %q — failing closed rather than reading an unknown verdict as converged", opts.ConvergenceVerified)
		log.Error("ASSERT post_update_convergence_verified: FAIL-CLOSED — %s", r.Detail)
	}
	return r
}

// assertConfigIntegrity (v1.100 PR-P2-6): minimum-sanity integrity check
// on the critical config files that the rest of the install depends on.
//
// Complements assertPayloadInventory:
//   - inventory checks presence — "the file exists"
//   - integrity checks minimum viability — "the file is not empty /
//     truncated and still carries its required header tokens"
//
// Scope lock (per PR-P2-6 contract): minimum-size + required-token only.
// No checksum, no signature, no semantic parse. The fixed two-file set
// (nftban.conf + nftables.conf) lives in payload.criticalConfigs; adding
// a file or a signal type requires an explicit contract update.
func assertConfigIntegrity(exec executor.Executor, log *logging.Logger) AssertionResult {
	ok, issues := payload.VerifyConfigIntegrity(exec)
	r := AssertionResult{Name: "config_integrity_ok", Passed: ok}
	if !ok {
		parts := make([]string, 0, len(issues))
		for _, i := range issues {
			parts = append(parts, i.Path+": "+i.Reason)
		}
		r.Detail = "config integrity issues: " + strings.Join(parts, "; ")
		log.Warn("ASSERT config_integrity_ok: FAIL — %d issue(s): %s",
			len(issues), strings.Join(parts, "; "))
	} else {
		log.Debug("ASSERT config_integrity_ok: PASS")
	}
	return r
}

// PR26.1 assertions ----------------------------------------------------------
//
// These four assertions implement, respectively:
//
//	SYSTEMD-EXECSTART-001         systemd_execstart_paths_ok
//	SYSTEMD-TIMER-PAIR-001        systemd_timer_pair_ok
//	PAYLOAD-INVENTORY-001         systemd_payload_inventory_ok
//	FAILED-UNIT-POSTINSTALL-001   failed_units_postinstall_ok
//
// All four are derived from a single SystemdPayloadValidationResult
// computed once per RunAssertions pass. Each contributes a distinct
// AssertionResult so FailedNames pinpoints which invariant fired.

func assertSystemdExecStartPaths(spr SystemdPayloadValidationResult, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "systemd_execstart_paths_ok", Passed: spr.ExecStartOK()}
	if r.Passed {
		log.Debug("ASSERT systemd_execstart_paths_ok: PASS")
		return r
	}
	parts := make([]string, 0, len(spr.MissingExecPaths))
	for _, m := range spr.MissingExecPaths {
		parts = append(parts, m.UnitFile+":"+m.Directive+"="+m.Path)
	}
	r.Detail = "missing ExecStart paths: " + strings.Join(parts, "; ")
	log.Warn("ASSERT systemd_execstart_paths_ok: FAIL — %d missing: %s",
		len(spr.MissingExecPaths), strings.Join(parts, "; "))
	return r
}

func assertSystemdTimerPair(spr SystemdPayloadValidationResult, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "systemd_timer_pair_ok", Passed: spr.TimerPairOK()}
	if r.Passed {
		log.Debug("ASSERT systemd_timer_pair_ok: PASS")
		return r
	}
	parts := make([]string, 0, len(spr.MissingTimerTargets))
	for _, m := range spr.MissingTimerTargets {
		parts = append(parts, m.TimerUnit+"->"+m.TargetUnit)
	}
	r.Detail = "timers activate missing services: " + strings.Join(parts, "; ")
	log.Warn("ASSERT systemd_timer_pair_ok: FAIL — %d unpaired: %s",
		len(spr.MissingTimerTargets), strings.Join(parts, "; "))
	return r
}

func assertSystemdPayloadInventory(spr SystemdPayloadValidationResult, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "systemd_payload_inventory_ok", Passed: spr.PayloadInventoryOK()}
	if r.Passed {
		log.Debug("ASSERT systemd_payload_inventory_ok: PASS")
		return r
	}
	parts := make([]string, 0, len(spr.UnknownPayloadRefs))
	for _, m := range spr.UnknownPayloadRefs {
		parts = append(parts, m.UnitFile+":"+m.Path)
	}
	r.Detail = "nftban-owned paths not in payload inventory: " + strings.Join(parts, "; ")
	log.Warn("ASSERT systemd_payload_inventory_ok: FAIL — %d unknown: %s",
		len(spr.UnknownPayloadRefs), strings.Join(parts, "; "))
	return r
}

// assertCriticalTimersEnabled — CORE-TIMER-ENABLED-001 (v1.135). A critical
// core timer (e.g. nftban-maintenance.timer) that is not enabled + active must
// DEGRADE the install, not land COMMITTED. NFTBAN_RECONCILE_CORE_TIMERS=false
// is an intentional opt-out (Skipped → PASS). The Detail names the timer(s) so
// it reaches FAILURE_REASON via phaseValidate.
func assertCriticalTimersEnabled(tvr TimerValidationResult, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "core_timers_active_or_scheduled_ok", Passed: tvr.OK}
	if r.Passed {
		if tvr.Skipped {
			log.Debug("ASSERT core_timers_active_or_scheduled_ok: PASS (NFTBAN_RECONCILE_CORE_TIMERS=false — intentional)")
		} else {
			log.Debug("ASSERT core_timers_active_or_scheduled_ok: PASS")
		}
		return r
	}
	r.Detail = "critical core timer(s) not enabled+active: " + strings.Join(tvr.Missing, ", ")
	log.Warn("ASSERT core_timers_active_or_scheduled_ok: FAIL — %s", r.Detail)
	return r
}

// TimerLivenessCode is the validator finding assertTimerLiveness discharges.
const TimerLivenessCode = "VAL-TIMER-001"

// assertTimerLiveness — VAL-TIMER-001 parity (v1.234.0 installer lifecycle).
//
// The kernel validator raises VAL-TIMER-001 (severity ERROR) when NO nftban timer is
// active. In install context the firewall rebuild runs in phaseSwitch, BEFORE
// phaseConfigure starts the timers, so it cannot evaluate this truthfully; it records
// TIMER_LIVENESS_DEFERRED_TO_INSTALLER instead of rolling back. This assertion is the
// deferred evaluation, after Configure: zero active nftban timers DEGRADES the install.
// Same predicate as the validator (an active nftban-*.timer), over the canonical
// shipped timer set (services.KnownTimers, drift-guarded against install/systemd).
//
// NFTBAN_RECONCILE_CORE_TIMERS=false is the operator's explicit opt-out of installer
// timer management: the installer starts nothing, so it cannot owe liveness. PASS as
// Skipped, exactly like CORE-TIMER-ENABLED-001. The validator still reports
// VAL-TIMER-001 on such a host; that finding is unchanged.
func assertTimerLiveness(exec executor.Executor, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "timer_liveness_ok"}
	if !services.ShouldReconcile(exec) {
		r.Passed = true
		log.Debug("ASSERT timer_liveness_ok: PASS (NFTBAN_RECONCILE_CORE_TIMERS=false — intentional)")
		return r
	}
	active := 0
	for _, t := range services.KnownTimers() {
		if exec.ServiceActive(t) {
			active++
		}
	}
	r.Passed = active > 0
	if r.Passed {
		log.Debug("ASSERT timer_liveness_ok: PASS (%d active nftban timers)", active)
		return r
	}
	r.Detail = TimerLivenessCode + ": no active nftban timers after Configure — maintenance, watchdog, and exports will not run"
	// v1.237 (BUG-INSTALLER-TIMER-LIVENESS-DETAIL-NAMES-ONE-TIMER): name every timer the installer
	// reconciles that is not active, so the operator does not fix one and fail again. (With all of
	// them masked, the only timer named was the critical one, from core_timers_active_or_scheduled_ok.)
	var inactive []string
	for _, t := range services.ReconciledTimers() {
		if !exec.ServiceActive(t) {
			inactive = append(inactive, t)
		}
	}
	if len(inactive) > 0 {
		r.Detail += "; not active: " + strings.Join(inactive, ", ")
	}
	log.Warn("ASSERT timer_liveness_ok: FAIL — %s", r.Detail)
	return r
}

func assertFailedUnitsPostInstall(spr SystemdPayloadValidationResult, log *logging.Logger) AssertionResult {
	r := AssertionResult{Name: "failed_units_postinstall_ok", Passed: spr.FailedUnitsOK()}
	// v1.239.2 (owner 2026-12-05): an optional module switched off in NFTBan's configuration
	// whose unit was already failed before this upgrade is reported as INFO, in plain words, and
	// is not counted against the upgrade. Printed whether or not other units failed. The token
	// INFO_PREEXISTING_MODULE_OFF and the unit=/key= fields are read by `nftban update`.
	for _, f := range spr.FailedUnitsPreExistingModuleOff {
		log.Info("INFO_PREEXISTING_MODULE_OFF unit=%s key=%s: this unit was already failed before this upgrade started; its module is switched off in NFTBan configuration, so the old failure is not counted against the upgrade (systemctl reset-failed %s clears it)",
			f.Unit, f.ModuleSwitchKey, f.Unit)
	}
	if r.Passed {
		// v1.174 D-INSTALL-FAILED-UNITS-STALE-LATCHED-STATE: a protection-
		// critical unit that was ALREADY failed before this install window
		// AND whose live `nftban health` probe is clean is a stale latch, not
		// a fresh break. The assertion still PASSES (install COMMITTED-with-
		// warning, not DEGRADED), but the recovered units are surfaced so the
		// operator can reset-failed them. A newly-failed unit, or a pre-
		// existing one with live health not clean/unknown, is in FailedUnits
		// and would have failed FailedUnitsOK() above (fail safe → DEGRADED).
		if len(spr.FailedUnitsPreExistingRecovered) > 0 {
			rec := make([]string, 0, len(spr.FailedUnitsPreExistingRecovered))
			for _, f := range spr.FailedUnitsPreExistingRecovered {
				rec = append(rec, f.Unit+"("+f.Detail+")")
			}
			r.Detail = "WARN_PRE_EXISTING_RECOVERED: pre-existing failed unit(s), live health clean — non-fatal: " + strings.Join(rec, "; ")
			log.Warn("ASSERT failed_units_postinstall_ok: PASS — WARN_PRE_EXISTING_RECOVERED (pre-existing failed unit(s), live health clean): %s",
				strings.Join(rec, "; "))
			return r
		}
		// v1.201 (A2 + stale-oneshot/SOAK): cadence oneshot(s) whose failed latch
		// was a transient (the v1.198.3 watchdog/update-swap EXEC-203 class) and
		// re-ran CLEAN under the host-side gated re-verify — non-fatal, surfaced
		// honestly. A re-run that still failed would NOT be here (it stays in
		// FailedUnits → DEGRADED).
		if len(spr.FailedUnitsTransientRecovered) > 0 {
			tr := make([]string, 0, len(spr.FailedUnitsTransientRecovered))
			for _, f := range spr.FailedUnitsTransientRecovered {
				tr = append(tr, f.Unit+"("+f.Detail+")")
			}
			r.Detail = "WARN_TRANSIENT_RECOVERED: cadence oneshot(s) re-ran clean after a transient latch — non-fatal: " + strings.Join(tr, "; ")
			log.Warn("ASSERT failed_units_postinstall_ok: PASS — WARN_TRANSIENT_RECOVERED (cadence oneshot re-ran clean; gated re-verify): %s",
				strings.Join(tr, "; "))
			return r
		}
		// v1.135 D-EXPORTER-SETTLE-WINDOW: a failed auxiliary (metrics/
		// observability) unit does NOT fail this assertion, but it IS
		// surfaced as a non-fatal warning so operators still see it.
		if len(spr.FailedAuxiliaryUnits) > 0 {
			aux := make([]string, 0, len(spr.FailedAuxiliaryUnits))
			for _, f := range spr.FailedAuxiliaryUnits {
				aux = append(aux, f.Unit+"("+f.Detail+")")
			}
			r.Detail = "auxiliary (non-protection) units degraded — non-fatal: " + strings.Join(aux, "; ")
			log.Warn("ASSERT failed_units_postinstall_ok: PASS — auxiliary units degraded (non-fatal): %s",
				strings.Join(aux, "; "))
			return r
		}
		log.Debug("ASSERT failed_units_postinstall_ok: PASS")
		return r
	}
	// Fail-closed query error takes precedence — surfaces the
	// enumeration failure rather than misreporting "no failed units".
	if spr.FailedUnitQueryError != "" {
		r.Detail = "failed-unit enumeration error: " + spr.FailedUnitQueryError
		log.Warn("ASSERT failed_units_postinstall_ok: FAIL — %s", spr.FailedUnitQueryError)
		return r
	}
	parts := make([]string, 0, len(spr.FailedUnits))
	for _, f := range spr.FailedUnits {
		parts = append(parts, f.Unit+"("+f.Detail+")")
	}
	r.Detail = "nftban units in failed state: " + strings.Join(parts, "; ")
	log.Warn("ASSERT failed_units_postinstall_ok: FAIL — %d failed: %s",
		len(spr.FailedUnits), strings.Join(parts, "; "))
	return r
}

// resetRecoveredPreExistingUnits issues a BOUNDED `systemctl reset-failed` for
// exactly the nftban units classified WARN_PRE_EXISTING_RECOVERED — i.e. units
// that (a) failed strictly before the install window, (b) on a host whose live
// nftban health is known-clean, and (c) had no in-window failure. Those three
// conditions are already proven by membership in spr.FailedUnitsPreExistingRecovered
// (ValidateInstalledSystemdPayload), so clearing exactly that set is safe and keeps
// the fail-safe rule intact: IN_WINDOW / unknown-timestamp / unknown-or-unhealthy-
// live-health units are NOT in this bucket and stay DEGRADED (they remain in
// spr.FailedUnits). Without this, v1.174 leaves install_state COMMITTED-with-warning
// but `systemctl --failed` polluted, so the next diagnostic/support/operator check
// still distrusts the host.
//
// Contract: always an explicit unit name (never a blanket `reset-failed`), never a
// non-nftban unit. A reset-failed error is NON-FATAL — the host is already proven
// healthy, so failing to clear cosmetic systemd state must not re-poison the
// install; it is logged WARN and the install stays COMMITTED-with-warning.
func resetRecoveredPreExistingUnits(exec executor.Executor, log *logging.Logger, spr SystemdPayloadValidationResult) {
	for _, f := range spr.FailedUnitsPreExistingRecovered {
		if !IsNftbanUnit(f.Unit) { // defense-in-depth; the bucket is already nftban-only
			continue
		}
		if err := exec.ServiceResetFailed(f.Unit); err != nil {
			log.Warn("reset-failed %s (WARN_PRE_EXISTING_RECOVERED) failed: %v — leaving cosmetic systemd failed-state; install stays COMMITTED-with-warning", f.Unit, err)
			continue
		}
		log.Info("reset-failed %s: cleared stale pre-existing systemd failed-state latch (failure pre-dates the install window; live health clean)", f.Unit)
	}
}

// defaultInventoryPaths returns the set of nftban-owned paths the
// staged install is known to populate. Mirrors payload.VerifyInventory's
// canonical required set, expressed as a set instead of a slice.
//
// Kept local to validate/ so the systemd-payload assertion does not
// import payload.buildEntries (which would couple validation against
// the full destination table). The set is intentionally narrow: a
// missing path here surfaces as a PAYLOAD-INVENTORY-001 finding with
// actionable detail (the unit file + path), prompting the operator
// to either expand this set or stop the unit from referencing the
// path. Either is a deliberate decision — not a silent pass.
func defaultInventoryPaths() map[string]bool {
	return map[string]bool{
		// CLI shim + Go binaries
		"/usr/sbin/nftban":                      true,
		"/usr/lib/nftban/bin/nftban-core":       true,
		"/usr/lib/nftban/bin/nftband":           true,
		"/usr/lib/nftban/bin/nftban-validate":   true,
		"/usr/lib/nftban/bin/nftban-installer":  true,
		"/usr/lib/nftban/lib/commit_confirm.sh": true, // nftban-commit-confirm-boot.service
		"/usr/lib/nftban/lib/log_append.sh":     true, // nftban-core-feeds.service
		// Shell-side privileged helpers (cli/sbin/* → /usr/lib/nftban/sbin/)
		"/usr/lib/nftban/sbin/nftban-apply":             true,
		"/usr/lib/nftban/sbin/nftban-confirm":           true,
		"/usr/lib/nftban/sbin/nftban-queue-processor":   true,
		"/usr/lib/nftban/sbin/nftban-rollback":          true,
		"/usr/lib/nftban/sbin/nftban-service-alert":     true,
		"/usr/lib/nftban/sbin/nftban-botscan-processor": true,
		"/usr/lib/nftban/sbin/nftban-botscan-collector": true,
		// PR26.5: shell payload destinations referenced by installed
		// systemd units. Each lives at the corresponding source-side
		// path under cli/lib/nftban/{core,cron,exporters} or scripts/
		// or install/helpers/, and is staged by payload.StageAll.
		// Without these entries `systemd_payload_inventory_ok` falsely
		// flags legitimate staged shell payload as "unknown".
		"/usr/lib/nftban/core/nftban_rebuild_recovery.sh":      true,
		"/usr/lib/nftban/cron/maintenance.sh":                  true,
		"/usr/lib/nftban/exporters/nftban_unified_exporter.sh": true,
		"/usr/lib/nftban/helpers/firewall-init-with-delay.sh":  true,
		// v1.131.4 (D-D13-PAYLOAD-INVENTORY-MISS): ExecStart of the V130/V131
		// D13 unit nftban-firewall-validate.service. Added by #687/#689 but
		// omitted here, so systemd_payload_inventory_ok flagged it "unknown"
		// → install_state DEGRADED on every install carrying the validate unit.
		"/usr/lib/nftban/helpers/firewall_validate_run.sh": true,
		"/usr/lib/nftban/scripts/nftban-soak-check.sh":     true,
		// v1.235 (same class): ExecStart of the R-DEC boot units nftban-boot-bypass.service,
		// nftban-boot-bypass-guard.service and nftban-boot-normal.service. Missing here, every
		// native systemd install reaching Validate landed DEGRADED (Ubuntu 26.04 VM, f355f603).
		// TestSystemdPayload_RepoUnits_InDefaultInventory now checks every shipped unit.
		"/usr/lib/nftban/helpers/nftban-boot-early.sh": true,
	}
}

// PR26.2: PANEL-SURVIVAL-001 -------------------------------------------------
//
// assertPanelSurvival evaluates the registered (or test-injected)
// panel adapters under opts.PanelPolicy and converts the result into
// an AssertionResult. Failure → AllPassed false → StateCommitted
// blocked (via the existing gate at cmd/nftban-installer/phases.go).
//
// PR26.2 ships with an empty adapter registry. With no adapters and
// the default policy (AllowPanelAbsent=true), this assertion always
// passes. PR26.3 wires the first adapter (DirectAdmin) and the
// production policy gains the operator-flag-derived OperatorDisabled
// override.
func assertPanelSurvival(exec executor.Executor, log *logging.Logger, opts AssertionOpts) AssertionResult {
	policy := opts.PanelPolicy
	if !opts.panelPolicySet {
		policy = panelfw.DefaultPolicy()
	}

	adapters := opts.PanelAdapters
	if adapters == nil {
		adapters = panelfw.RegisteredAdapters()
	}

	result := panelfw.EvaluateAdapters(context.Background(), exec, log, adapters, policy)

	r := AssertionResult{Name: "panel_survival_ok", Passed: !result.Fatal}
	if result.Fatal {
		r.Detail = result.Reason
		log.Warn("ASSERT panel_survival_ok: FAIL — %s", result.Reason)
		return r
	}
	if result.Detection.Detected {
		log.Debug("ASSERT panel_survival_ok: PASS — panel=%s reachable=%v",
			string(result.Detection.ID), result.ReachableAfter)
	} else {
		log.Debug("ASSERT panel_survival_ok: PASS — no panel detected")
	}
	return r
}
