// =============================================================================
// NFTBan v1.78 - Kernel Truth Validator
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="validator"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-05"
// meta:description="Validates live nftables kernel state against NFTBan requirements"
// meta:inventory.files="internal/validator/validator.go"
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
//
// CRITICAL: This validator is ZERO-SIDE-EFFECT.
// It MUST NEVER write files, modify nft, or call mutating shell scripts.
// =============================================================================
package validator

import (
	"context"
	"os"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/procenv"
)

// ServiceChecker abstracts service-state queries so unit tests can mock
// systemd without requiring a real init system. The default implementation
// calls `systemctl is-active <unit>`.
type ServiceChecker interface {
	// CheckUnit returns (RuntimeState, detail string).
	// RuntimeState: RUNNING / STOPPED / ERROR.
	// detail: the raw systemctl output (e.g. "active", "inactive", "failed").
	CheckUnit(unit string) (RuntimeState, string)
}

// SystemdChecker is the default production ServiceChecker.
type SystemdChecker struct{}

// CheckUnit queries systemd for the unit's active state.
// This is a read-only query — zero side effects.
func (SystemdChecker) CheckUnit(unit string) (RuntimeState, string) {
	out, err := procenv.Command("systemctl", "is-active", unit).Output()
	detail := strings.TrimSpace(string(out))
	if err != nil {
		if detail == "" {
			detail = "unknown"
		}
		// Distinguish known systemd states from exec errors.
		// "activating"/"deactivating"/"reloading" are transition states —
		// the daemon is not yet running, so they map to STOPPED (not ERROR).
		// This prevents misleading ERROR findings during rebuild/startup.
		if detail == "inactive" || detail == "failed" || detail == "dead" ||
			detail == "activating" || detail == "deactivating" || detail == "reloading" {
			return RuntimeStopped, detail
		}
		return RuntimeError, detail
	}
	if detail == "active" {
		return RuntimeRunning, detail
	}
	return RuntimeStopped, detail
}

// defaultServiceChecker is set at package level and can be overridden
// by tests via SetServiceChecker.
var defaultServiceChecker ServiceChecker = SystemdChecker{}

// SetServiceChecker replaces the service checker (for testing only).
func SetServiceChecker(sc ServiceChecker) {
	defaultServiceChecker = sc
}

// TimerChecker abstracts timer-count queries so unit tests can mock
// systemd without requiring a real init system.
type TimerChecker interface {
	// CountActiveTimers returns the number of active nftban-* timers.
	// On query error it returns (0, error).
	CountActiveTimers() (int, error)
}

// SystemdTimerChecker is the default production TimerChecker.
type SystemdTimerChecker struct{}

// CountActiveTimers queries systemd for active nftban-* timers.
// Read-only — zero side effects.
func (SystemdTimerChecker) CountActiveTimers() (int, error) {
	out, err := procenv.Command("systemctl", "list-timers", "nftban-*", "--no-legend").Output()
	if err != nil {
		return 0, err
	}
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	if len(lines) == 1 && lines[0] == "" {
		return 0, nil
	}
	return len(lines), nil
}

// defaultTimerChecker is set at package level and can be overridden
// by tests via SetTimerChecker.
var defaultTimerChecker TimerChecker = SystemdTimerChecker{}

// SetTimerChecker replaces the timer checker (for testing only).
func SetTimerChecker(tc TimerChecker) {
	defaultTimerChecker = tc
}

// ValidateKernel performs complete kernel state validation.
// This is the main entrypoint for the validator.
//
// CRITICAL: This function is PURE - it only reads, never modifies.
func ValidateKernel(ctx context.Context) (*ValidationResult, error) {
	result := &ValidationResult{
		SchemaVersion: SchemaVersionCurrent,
		Timestamp:     time.Now(),
		Findings:      make([]Finding, 0),
		Families:      make([]FamilyResult, 0, 2),
	}

	// Load ruleset from kernel
	ruleset, err := LoadRulesetJSON(ctx)
	if err != nil {
		// v1.241 (owner U-1): a ruleset that cannot be inspected is UNKNOWN, never DOWN.
		// Inability to inspect is not confirmed absence; nothing may act on it as absence.
		result.Status = StatusUnknown
		errText := err.Error()
		message := "Failed to load nftables ruleset: " + errText
		remediation := "Check nft command availability and permissions"
		// V129 PR-C D6.B + V130 PR-A Option C: polkit-aware capability wording
		// when nft fails on permission. The upstream nft binary emits
		// "(you must be root)" which contradicts NFTBan's polkit/group-based
		// authorization framing. V130 PR-A Option C made the
		// nftban-firewall-validate.service unit real, so the remediation
		// reference is now truthful — nftban-group operators trigger the
		// polkit-authorized oneshot unit which holds CAP_NET_ADMIN.
		if strings.Contains(errText, "Operation not permitted") || strings.Contains(errText, "permission denied") {
			cleaned := strings.TrimSpace(strings.ReplaceAll(errText, "(you must be root)", ""))
			message = "Failed to load nftables ruleset: " + cleaned
			remediation = "Direct nft access requires CAP_NET_ADMIN. The nftban CLI normally routes through nftban-firewall-validate.service for operators in the nftban group (polkit-authorized via /etc/polkit-1/rules.d/10-nftban-systemd.rules); if you reached this message you are either invoking nftban-validate directly OR the v1.130+ service is not installed. Fix: run 'systemctl start --wait nftban-firewall-validate.service' (nftban group polkit-authorized) or invoke nftban-validate from a context that holds CAP_NET_ADMIN."
		}
		result.Findings = append(result.Findings, Finding{
			Code:        CodeNftFailed,
			Severity:    SeverityCritical,
			Component:   "kernel",
			Message:     message,
			Remediation: remediation,
		})
		result.Summary = computeSummary(result)
		return result, nil // Return result, not error - DOWN is a valid state
	}

	if ruleset == nil || len(ruleset.Nftables) == 0 {
		result.Status = StatusDown
		result.Findings = append(result.Findings, Finding{
			Code:        CodeNftNoOutput,
			Severity:    SeverityCritical,
			Component:   "kernel",
			Message:     "nft returned empty ruleset",
			Remediation: "Run: nftban firewall rebuild",
		})
		applySwitchedOff(result)
		result.Summary = computeSummary(result)
		return result, nil
	}

	// Parse into structured document
	doc := ParseRuleset(ruleset)

	// v1.241 (BOOT-RULESET-LOAD-FAILURE, owner U-5): the emergency ruleset E1 is graded on
	// its own contract. EMERGENCY only when E1 is installed AND verified in both families;
	// a marker without a verified E1 is a critical finding (DOWN). Normal families are not
	// graded against the full schema while E1 is in place: E1 is a deliberate subset.
	var ipv4Result, ipv6Result FamilyResult
	emergencyActive, emergencyMarked := evaluateEmergency(doc, result)
	if emergencyMarked {
		ipv4Result = emergencyFamilyResult(doc, "ip", emergencyActive)
		ipv6Result = emergencyFamilyResult(doc, "ip6", emergencyActive)
		if emergencyActive {
			result.Status = StatusEmergency
		}
	} else {
		ipv4Result = validateFamily(doc, "ip", result)
		ipv6Result = validateFamily(doc, "ip6", result)
	}

	result.Families = append(result.Families, ipv4Result, ipv6Result)

	// Check for both tables missing = DOWN
	if !ipv4Result.TablePresent && !ipv6Result.TablePresent {
		result.Status = StatusDown
		result.Findings = append(result.Findings, Finding{
			Code:        CodeTableBothMissing,
			Severity:    SeverityCritical,
			Component:   "kernel",
			Message:     "Neither ip nor ip6 nftban table exists",
			Remediation: "Run: nftban firewall rebuild",
		})
	}

	// Compute chain counts for relative comparison
	result.ChainCount = ChainCounts{
		IPv4Total:  doc.CountChains("ip"),
		IPv6Total:  doc.CountChains("ip6"),
		IPv4Base:   countFoundChains(ipv4Result.BaseChains.Found),
		IPv4Helper: countFoundChains(ipv4Result.HelperChains.Found),
		IPv6Base:   countFoundChains(ipv6Result.BaseChains.Found),
		IPv6Helper: countFoundChains(ipv6Result.HelperChains.Found),
	}
	result.ChainCount.TotalChains = result.ChainCount.IPv4Total + result.ChainCount.IPv6Total

	// v1.89 INV-M-001/002: Expose parsed kernel document for evidence layer.
	// Evidence extracts counters + chains from this instead of making nft calls.
	result.Doc = doc

	// Derive module truth from kernel state
	// B80-4: Check required service state.
	// A system with correct kernel structure but a dead daemon is not truly
	// protected — the daemon manages runtime objects (BotGuard, LoginMon,
	// scoring) that exist only while it runs. Kernel tables alone are not
	// sufficient for full protection.
	//
	// We check nftband only (not nftables.service) because:
	// - if nftables were down, LoadRulesetJSON above would already fail
	//   or return an empty ruleset → StatusDown via the existing checks
	// - nftband being down is a separate, subtler failure: kernel structure
	//   looks correct but runtime detection/scoring is absent
	result.ServiceState = checkServiceState()
	if result.ServiceState.Nftband != RuntimeRunning {
		result.Findings = append(result.Findings, Finding{
			Code:        CodeServiceDown,
			Severity:    SeverityError,
			Component:   "service",
			Message:     "nftband daemon is not running (state: " + string(result.ServiceState.Nftband) + ", detail: " + result.ServiceState.NftbandDetail + ")",
			Remediation: "Run: systemctl start nftband",
		})
	} else if f := daemonDomainFinding(); f != nil {
		result.Findings = append(result.Findings, *f)
	}

	// v1.83: Check timer liveness — a system with zero active nftban timers
	// is operationally incomplete (maintenance, watchdog, exports won't run).
	timerCount, timerErr := checkTimerState()
	result.ServiceState.TimerCount = timerCount
	if timerErr != nil {
		result.Findings = append(result.Findings, Finding{
			Code:        CodeTimerError,
			Severity:    SeverityWarn,
			Component:   "service",
			Message:     "timer liveness query failed: " + timerErr.Error(),
			Remediation: "Check systemctl access and permissions",
		})
	} else if timerCount == 0 {
		result.Findings = append(result.Findings, Finding{
			Code:        CodeTimerNone,
			Severity:    timerNoneSeverity(),
			Component:   "service",
			Message:     "no active nftban timers found — maintenance, watchdog, and exports will not run",
			Remediation: "Run: systemctl enable --now nftban-maintenance.timer nftban-watchdog.timer",
		})
	}

	// M81-4: Per-module health evaluation
	result.Modules = evaluateModuleHealth(doc, result.ServiceState)
	// Collect any module-specific findings (e.g. VAL-GEOBAN-001)
	result.Findings = append(result.Findings, moduleFindings...)

	// v1.89 INV-M-001: Collect set element counts for evidence layer.
	// Validator is the sole kernel-query authority — evidence reads from here.
	result.SetElementCounts, result.SetElementUnknown = collectEvidenceSetElementsState()

	// v1.82 Step 3: Consistency axis — cross-source verification
	consistencyResult := evaluateConsistency(result.Modules)
	result.Findings = append(result.Findings, consistencyResult.Findings...)
	// Store for mapper to use
	result.ConsistencyOverall = consistencyResult.Overall

	// CSF-CLOSE-5: a contested host must not be reported PROTECTED.
	//
	// NFTBan's own structure can be perfectly healthy while CSF is still
	// effective or able to re-enter — proven twice on el9-clean (arms 3 and 4),
	// where `nftban status` said PROTECTED with CSF re-armable and, in arm 3,
	// 129 CSF rules recoverable by simply starting a still-enabled unit.
	//
	//     NFTBAN HEALTHY != SOLE EFFECTIVE AUTHORITY
	//
	// Read-only and conservative: UNKNOWN also produces a finding, so an
	// unqueryable host degrades rather than silently passing.
	if f := conflictSeverity(csfConflictFinding(DetectCSFConflict())); f != nil {
		result.Findings = append(result.Findings, *f)
	}
	// v1.242: the same for ufw, firewalld, the iptables services and fail2ban.
	if f := conflictSeverity(firewallConflictFinding(detectFirewallConflicts())); f != nil {
		result.Findings = append(result.Findings, *f)
	}

	// v1.237 (BUG-STATUS-PROTECTED-DURING-BOOT-SET-LOAD-WINDOW): after THIS boot's content
	// load failed or was refused, no PROTECTED until every durable ban element is in the
	// kernel. Error severity = DEGRADED (not DOWN): the firewall structure is up.
	if f := bootContentFinding(); f != nil {
		result.Findings = append(result.Findings, *f)
	}

	// v1.242: a switched-off NFTBan is not broken.
	applySwitchedOff(result)

	// Compute summary
	result.Summary = computeSummary(result)

	// Determine overall status
	result.Status = evaluateOverallStatus(result)

	return result, nil
}

// validateFamily validates a single address family.
func validateFamily(doc *RulesetDocument, family string, result *ValidationResult) FamilyResult {
	fr := FamilyResult{
		Family: family,
		Status: StatusProtected,
	}

	// Check table exists
	fr.TablePresent = doc.TableExists(family, "nftban")
	if !fr.TablePresent {
		fr.Status = StatusDegraded
		result.Findings = append(result.Findings, Finding{
			Code:      CodeTableMissing,
			Severity:  SeverityError,
			Component: "table",
			Family:    family,
			Message:   family + " nftban table not found",
		})
		return fr
	}

	// Count chains and sets
	fr.ChainCount = doc.CountChains(family)
	fr.SetCount = doc.CountSets(family)

	// Validate base chains
	fr.BaseChains = validateChains(doc, family, RequiredBaseChains, result)
	if !fr.BaseChains.AllFound {
		fr.Status = StatusDegraded
	}
	// v1.241 N-5 + BOOT-RULESET-LOAD-FAILURE (doc 21 §6): a present input/forward chain only
	// protects when it is a base chain at its own hook with policy drop. Missing, unhooked or
	// not-drop input/forward = critical, family DOWN, stated explicitly (it used to reach DOWN
	// only through the anchor check). A wrong type/priority is an error (DEGRADED).
	if enforces, degraded := checkBaseChainIntegrity(doc, family, result); !enforces {
		fr.Status = StatusDown
	} else if degraded {
		fr.Status = StatusDegraded
	}

	// Validate helper chains
	fr.HelperChains = validateChains(doc, family, RequiredHelperChains, result)
	if !fr.HelperChains.AllFound && fr.Status != StatusDown {
		fr.Status = StatusDegraded
		for _, missing := range fr.HelperChains.Missing {
			result.Findings = append(result.Findings, Finding{
				Code:        CodeHelperChainMissing,
				Severity:    SeverityError,
				Component:   "chain",
				Family:      family,
				Message:     "Helper chain missing: " + missing,
				Remediation: "Run: nftban ddos enable",
			})
		}
	}

	// B80-3 (INV-S-008): Detect empty helper chains among ALL known helpers.
	// Helper chains are module-scoped (not base-required), so a MISSING chain
	// is fine (module disabled). But a chain that EXISTS with zero rules is a
	// no-op jump target — traffic enters, nothing happens, traffic exits.
	// That silently defeats the protection the module was supposed to provide.
	// This MUST report DEGRADED via SeverityError.
	for _, chain := range AllHelperChains {
		if doc.ChainExists(family, "nftban", chain) {
			ruleCount := doc.CountRulesInChain(family, "nftban", chain)
			if ruleCount == 0 && helperChainModuleSwitchedOff(chain) {
				// v1.240 (BUG-MODULE-DISABLE-LEAVES-EMPTY-HELPER-CHAINS-STATUS-DEGRADED):
				// `<module> disable` flushes its chain and keeps it. With the owning module
				// switched off in the config there is no protection to defeat: the empty
				// chain is reported (INFO), never DEGRADED. An enabled module, or one whose
				// switch cannot be read, keeps the DEGRADED finding below.
				result.Findings = append(result.Findings, Finding{
					Code:        CodeChainEmpty,
					Severity:    SeverityInfo,
					Component:   "chain",
					Family:      family,
					Message:     "Helper chain left empty by a disabled module: " + chain + " (no rules; the module is off)",
					Remediation: "None required; nftban firewall rebuild removes it",
				})
			} else if ruleCount == 0 {
				fr.Status = StatusDegraded
				result.Findings = append(result.Findings, Finding{
					Code:        CodeChainEmpty,
					Severity:    SeverityError,
					Component:   "chain",
					Family:      family,
					Message:     "Helper chain exists but has no rules: " + chain + " (no-op jump target)",
					Remediation: "Run: nftban ddos enable (or nftban portscan enable)",
				})
			}
		}
	}

	// Validate anchors
	fr.Anchors = validateAnchors(doc, family, result)
	if (!fr.Anchors.Ordered || fr.Anchors.FoundCount < fr.Anchors.RequiredCount) && fr.Status != StatusDown {
		fr.Status = StatusDegraded
	}

	// FINAL GUARD: Check input chain ends with ANCHOR_FINAL
	if !fr.Anchors.FinalPresent {
		if fr.Status != StatusDown {
			fr.Status = StatusDegraded
		}
		result.Findings = append(result.Findings, Finding{
			Code:        CodeAnchorFinal,
			Severity:    SeverityCritical,
			Component:   "anchor",
			Family:      family,
			Message:     "Input chain does not end with ANCHOR_FINAL - pipeline incomplete",
			Remediation: "Run: nftban firewall rebuild",
		})
	}

	// Validate sets
	var requiredSets []string
	if family == "ip" {
		requiredSets = RequiredSetsIPv4
	} else {
		requiredSets = RequiredSetsIPv6
	}
	fr.Sets = validateSets(doc, family, requiredSets, result)
	if !fr.Sets.AllFound && fr.Status != StatusDown {
		fr.Status = StatusDegraded
	}
	// v1.241: every set a rule references must exist in the table.
	if !checkSetReferences(doc, family, result) && fr.Status != StatusDown {
		fr.Status = StatusDegraded
	}

	return fr
}

// emergencyFamilyResult is the family result while the emergency marker is present. The
// verdict itself comes from evaluateEmergency (both families together).
func emergencyFamilyResult(doc *RulesetDocument, family string, active bool) FamilyResult {
	fr := FamilyResult{Family: family, Status: StatusDown}
	fr.TablePresent = doc.TableExists(family, "nftban")
	fr.ChainCount = doc.CountChains(family)
	fr.SetCount = doc.CountSets(family)
	if active {
		fr.Status = StatusEmergency
	}
	return fr
}

// validateChains checks for required chains.
func validateChains(doc *RulesetDocument, family string, required []string, result *ValidationResult) ChainCheck {
	check := ChainCheck{
		Required: required,
		Found:    make([]string, 0),
		Missing:  make([]string, 0),
	}

	for _, name := range required {
		if doc.ChainExists(family, "nftban", name) {
			check.Found = append(check.Found, name)
		} else {
			check.Missing = append(check.Missing, name)
			// v1.241: a missing input/forward base chain leaves the family unenforced.
			sev := SeverityError
			if isProtectingBaseChain(name) && sameChainList(required, RequiredBaseChains) {
				sev = SeverityCritical
			}
			result.Findings = append(result.Findings, Finding{
				Code:      CodeChainMissing,
				Severity:  sev,
				Component: "chain",
				Family:    family,
				Message:   "Required chain missing: " + name,
			})
		}
	}

	check.AllFound = len(check.Missing) == 0
	return check
}

// sameChainList reports whether two chain lists are the same slice contents.
func sameChainList(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// validateAnchors checks anchor presence and order.
func validateAnchors(doc *RulesetDocument, family string, result *ValidationResult) AnchorCheck {
	check := AnchorCheck{
		RequiredCount: len(RequiredAnchors),
		OrderExpected: RequiredAnchors,
		AnchorsFound:  make([]string, 0),
		Missing:       make([]string, 0),
	}

	// Extract anchors from input chain rules
	anchors := doc.ExtractAnchorsFromChain(family, "nftban", "input")
	check.OrderActual = anchors
	check.FoundCount = len(anchors)

	// Build found set for lookup
	foundSet := make(map[string]bool)
	for _, a := range anchors {
		foundSet[a] = true
		check.AnchorsFound = append(check.AnchorsFound, a)
	}

	// Check for missing anchors
	for _, required := range RequiredAnchors {
		if !foundSet[required] {
			check.Missing = append(check.Missing, required)
			result.Findings = append(result.Findings, Finding{
				Code:      CodeAnchorMissing,
				Severity:  SeverityError,
				Component: "anchor",
				Family:    family,
				Message:   "Required anchor missing: " + required,
			})
		}
	}

	// Check order (strict sequence)
	check.Ordered = checkAnchorOrder(anchors, RequiredAnchors)
	if !check.Ordered && len(check.Missing) == 0 {
		result.Findings = append(result.Findings, Finding{
			Code:      CodeAnchorOrder,
			Severity:  SeverityError,
			Component: "anchor",
			Family:    family,
			Message:   "Anchor order incorrect - expected strict sequence",
		})
	}

	// FINAL GUARD: Check if ANCHOR_FINAL is present and is last
	check.FinalPresent = false
	if len(anchors) > 0 && anchors[len(anchors)-1] == "ANCHOR_FINAL" {
		check.FinalPresent = true
	}

	return check
}

// checkAnchorOrder verifies anchors appear in the expected order.
// Extra anchors between expected ones are allowed, but the sequence must be preserved.
func checkAnchorOrder(actual, expected []string) bool {
	if len(actual) == 0 {
		return false
	}

	// Find each expected anchor in order
	actualIdx := 0
	for _, exp := range expected {
		found := false
		for actualIdx < len(actual) {
			if actual[actualIdx] == exp {
				found = true
				actualIdx++
				break
			}
			actualIdx++
		}
		if !found {
			return false
		}
	}
	return true
}

// validateSets checks for required sets.
func validateSets(doc *RulesetDocument, family string, required []string, result *ValidationResult) SetCheck {
	check := SetCheck{
		Required: required,
		Found:    make([]string, 0),
		Missing:  make([]string, 0),
	}

	for _, name := range required {
		if doc.SetExists(family, "nftban", name) {
			check.Found = append(check.Found, name)
		} else {
			check.Missing = append(check.Missing, name)
			result.Findings = append(result.Findings, Finding{
				Code:      CodeSetMissing,
				Severity:  SeverityWarn,
				Component: "set",
				Family:    family,
				Message:   "Required set missing: " + name,
			})
		}
	}

	check.AllFound = len(check.Missing) == 0
	return check
}

// v1.86 B86-1: deriveModuleTruth() deleted. ModuleHealthMap is the only module inventory.

// checkServiceState queries the runtime state of required services.
// B80-4: nftband must be RUNNING for full protection. STOPPED or ERROR
// both produce findings that evaluateOverallStatus will catch.
func checkServiceState() ServiceState {
	ss := ServiceState{}
	state, detail := defaultServiceChecker.CheckUnit("nftband")
	ss.Nftband = state
	ss.NftbandDetail = detail
	return ss
}

// checkTimerState returns the count of active nftban-* timers and any query error.
// v1.83: zero active timers means maintenance/watchdog/exports won't run,
// which is an operationally degraded state even if kernel structure is correct.
// On query error, returns (0, err) so callers can distinguish real zero from failure.
func checkTimerState() (int, error) {
	return defaultTimerChecker.CountActiveTimers()
}

// timerNoneSeverity: a rebuild cannot start timers ('nftban enable' starts the maintenance timer only
// after it), so in its own before/after comparison (NFTBAN_VALIDATE_IN_REBUILD) no timer is a warning.
func timerNoneSeverity() Severity {
	if os.Getenv("NFTBAN_VALIDATE_IN_REBUILD") == "1" {
		return SeverityWarn
	}
	return SeverityError
}

// evaluateOverallStatus determines the final status from results.
func evaluateOverallStatus(result *ValidationResult) Status {
	// Already set to DOWN if nft failed
	if result.Status == StatusDown {
		return StatusDown
	}
	// v1.241 (U-1): uninspectable stays UNKNOWN.
	if result.Status == StatusUnknown {
		return StatusUnknown
	}

	// Check for critical findings
	hasCritical := false
	hasError := false
	for _, f := range result.Findings {
		if f.Severity == SeverityCritical {
			hasCritical = true
		}
		if f.Severity == SeverityError {
			hasError = true
		}
	}

	if hasCritical {
		return StatusDown
	}

	// v1.241 (U-5): E1 verified in both families and nothing critical. Its own finding is
	// an error (exit 1), but the label is EMERGENCY, never DEGRADED or PROTECTED.
	if result.Status == StatusEmergency {
		return StatusEmergency
	}

	if hasError {
		return StatusDegraded
	}

	// Check family status
	allProtected := true
	for _, fr := range result.Families {
		if fr.Status != StatusProtected {
			allProtected = false
			break
		}
	}

	if !allProtected {
		return StatusDegraded
	}

	// M81-4: Distinguish PROTECTED from IDLE based on module effective states.
	// If any module is ENFORCING or OBSERVING → PROTECTED.
	// If all enabled modules are IDLE → IDLE.
	// Per derivation algorithm: WARN + active module = PROTECTED, WARN + all idle = IDLE.
	hasActiveModule := false
	if result.Modules.BotGuard != nil && result.Modules.BotGuard.Config == ConfigEnabled {
		if result.Modules.BotGuard.Effective == EffectiveEnforcing || result.Modules.BotGuard.Effective == EffectiveObserving {
			hasActiveModule = true
		}
	}
	// v1.242: the DDoS evidence is a drop counter. It counts only beside the chains it belongs to,
	// so that a counter alone never proves protection.
	if result.Modules.DDoS != nil && result.Modules.DDoS.Config == ConfigEnabled {
		if result.Modules.DDoS.Effective == EffectiveEnforcing && result.Modules.DDoS.Structural == StructuralPresent {
			hasActiveModule = true
		}
	}
	if result.Modules.LoginMon != nil && result.Modules.LoginMon.Config == ConfigEnabled {
		if result.Modules.LoginMon.Effective == EffectiveEnforcing || result.Modules.LoginMon.Effective == EffectiveObserving {
			hasActiveModule = true
		}
	}
	if result.Modules.Portscan != nil && result.Modules.Portscan.Config == ConfigEnabled {
		if result.Modules.Portscan.Effective == EffectiveEnforcing || result.Modules.Portscan.Effective == EffectiveObserving {
			hasActiveModule = true
		}
	}
	if result.Modules.Blacklist != nil {
		if result.Modules.Blacklist.Manual.State == "enforcing" || result.Modules.Blacklist.Feeds.InKernel {
			hasActiveModule = true
		}
	}

	if hasActiveModule {
		return StatusProtected
	}

	// v1.232.0: CONVERGING must never fall through to IDLE.
	//
	// IDLE is a positive claim — "all axes pass, no relevant traffic observed".
	// When a mode plan is mid-convergence the effective mode is not yet knowable,
	// so no module can register as active, and the old unconditional fall-through
	// turned "we cannot tell yet" into "quiet and healthy". An operator watching
	// a reload saw IDLE and had no way to know the mode authority had not settled.
	//
	// Checked only HERE, at the fall-through: a module that is actually enforcing
	// still reports PROTECTED above (protection genuinely exists), and DOWN /
	// DEGRADED still win earlier (a real fault outranks a transient window).
	if hasConvergingModule(result) {
		return StatusConverging
	}
	return StatusIdle
}

// hasConvergingModule reports whether any module's structural verdict is unknown
// SPECIFICALLY because a convergence window is in progress, as opposed to an
// expectation that is genuinely unestablished. Only the former resolves itself.
func hasConvergingModule(result *ValidationResult) bool {
	for _, h := range []*ModuleHealth{
		result.Modules.DDoS,
		result.Modules.Portscan,
	} {
		if h != nil && h.StructuralReason == ReasonConverging {
			return true
		}
	}
	return false
}

// computeSummary calculates summary counts.
func computeSummary(result *ValidationResult) SummaryCounts {
	s := SummaryCounts{
		CheckedFamilies: len(result.Families),
	}

	for _, f := range result.Findings {
		s.TotalFindings++
		switch f.Severity {
		case SeverityCritical:
			s.CriticalFindings++
		case SeverityError:
			s.ErrorFindings++
		case SeverityWarn:
			s.WarnFindings++
		}
	}

	for _, fr := range result.Families {
		switch fr.Status {
		case StatusProtected:
			s.ProtectedFams++
		case StatusDegraded:
			s.DegradedFams++
		}
	}

	return s
}

func countFoundChains(found []string) int {
	return len(found)
}

// orUnset renders an empty chain attribute as "unset" in a finding message.
func orUnset(s string) string {
	if s == "" {
		return "unset"
	}
	return s
}
