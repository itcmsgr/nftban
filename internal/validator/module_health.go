// =============================================================================
// NFTBan v1.81 - Module Health Evaluator
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="module_health"
// meta:type="lib"
// meta:version="1.81.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Per-module 4-axis health evaluation per M81-4 HEALTH_METRIC_DERIVATION_v1.81.md"
// meta:inventory.files="internal/validator/module_health.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="conf.d/botguard/main.conf,conf.d/ddos/main.conf,conf.d/portscan/main.conf,conf.d/login/main.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
//
// This evaluator implements the truth tables from HEALTH_METRIC_DERIVATION_v1.81.md.
// It MUST NOT invent derivation logic outside that specification.
// All state values are vocabulary-approved terms from NFTBAN_VOCABULARY_REFERENCE_v1.81.md.
// =============================================================================
package validator

import (
	"context"
	"encoding/json"
	"fmt"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/procenv"
	"github.com/itcmsgr/nftban/internal/util"
)

// ConfigDir is the base config directory. Overridable for testing.
var ConfigDir = "/etc/nftban"

// RunDir holds the transient runtime records. A package var, like ConfigDir, so
// the plan-record failure contract is testable without a real /run.
var RunDir = nftbanconf.PlanRecordDir

// modeUnknown is returned when the effective mode CANNOT be established.
// It is never a mode the system runs in -- it is the refusal to guess one.
const modeUnknown = nftbanconf.ModeUnknown

// DataDir is the base data directory (project NFTBAN_DATA_DIR). Resolved from the
// environment with the project-canonical default; overridable for testing.
// Mirrors the shell rule `${NFTBAN_DATA_DIR:-/var/lib/nftban}` used by
// cmd_geoip.sh / cmd_selftest.sh so the validator looks for the GeoIP DB in the
// same place the geoip sync writes it (instead of a hardcoded /var/lib/nftban).
var DataDir = resolveDataDir()

// resolveDataDir honors NFTBAN_DATA_DIR when set, else the canonical default.
func resolveDataDir() string {
	if d := os.Getenv("NFTBAN_DATA_DIR"); d != "" {
		return d
	}
	return "/var/lib/nftban"
}

// evaluateModuleHealth evaluates all modules and returns the health map.
// Called from ValidateKernel after structural + runtime checks.
// evaluateModuleHealth evaluates all modules and returns the health map.
// Also populates moduleFindings with any module-specific findings.
// The caller MUST append moduleFindings to result.Findings after this call.
func evaluateModuleHealth(doc *RulesetDocument, svcState ServiceState) ModuleHealthMap {
	moduleFindings = nil // reset for this evaluation cycle
	m := ModuleHealthMap{}

	// One question to the service for all modules (UPDATE-15): the same answer, one timeout.
	mods, why := daemonModules(svcState)
	svcState.daemon = &daemonAnswer{mods: mods, why: why}

	m.BotGuard = evaluateBotGuard(doc, svcState)
	m.DDoS = evaluateDDoS(doc)
	m.Portscan = evaluatePortscan(doc)
	evaluatePortscanRuns(m.Portscan, svcState)
	m.LoginMon = evaluateLoginMon(svcState)
	m.Blacklist = evaluateBlacklist(doc)

	return m
}

// =============================================================================
// BotGuard — daemon-dependent, set-based evidence
// =============================================================================

func evaluateBotGuard(doc *RulesetDocument, svcState ServiceState) *ModuleHealth {
	h := &ModuleHealth{}

	// Config axis
	h.Config = readModuleSwitch("conf.d/botguard/main.conf", "HTTP_BOTGUARD_ENABLED")
	if h.Config == ConfigDisabled {
		return h // disabled → skip all other axes
	}

	// Structural axis: 6 sets + chain per family.
	// Per M81 Rule 9 (per-family aggregation): check each active family.
	// IPv4 is always checked. IPv6 checked only if ip6 nftban table exists.
	bgSetsV4 := []string{"http_bot_suspect", "http_bot_pending", "http_bot_allow",
		"http_bot_grey", "http_bot_ban", "http_bot_emergency"}
	bgSetsV6 := []string{"http_bot_suspect6", "http_bot_pending6", "http_bot_allow6",
		"http_bot_grey6", "http_bot_ban6", "http_bot_emergency6"}

	v4Present := true
	for _, s := range bgSetsV4 {
		if !doc.SetExists("ip", "nftban", s) {
			v4Present = false
			break
		}
	}
	v4Present = v4Present && doc.ChainExists("ip", "nftban", "http_bot_guard")

	// IPv6: only required if ip6 nftban table exists
	v6Required := doc.TableExists("ip6", "nftban")
	v6Present := true
	if v6Required {
		for _, s := range bgSetsV6 {
			if !doc.SetExists("ip6", "nftban", s) {
				v6Present = false
				break
			}
		}
		v6Present = v6Present && doc.ChainExists("ip6", "nftban", "http_bot_guard")
	}

	if v4Present && (!v6Required || v6Present) {
		h.Structural = StructuralPresent
	} else {
		h.Structural = StructuralMissing
	}

	// Runtime axis: daemon required for BotGuard.
	// v1.242 (UPDATE-15): the running service says whether BotGuard runs. The old check looked for
	// the start line in the last 15 minutes of the journal, so every healthy host got the finding
	// "no recent evidence" from minute 15 on. The runtime axis itself stays the state of nftband.
	h.Runtime = svcState.Nftband
	if h.Structural == StructuralPresent {
		mods, why := daemonModules(svcState)
		bg, ok := mods["botguard"]
		if why == "" && (!ok || bg.Running == nil) {
			why = "the answer of nftband does not contain the BotGuard state"
		}
		switch {
		case why != "":
			moduleFindings = append(moduleFindings, Finding{
				Code:        CodeBotGuardStateUnknown,
				Severity:    SeverityWarn,
				Component:   "module",
				Message:     "BotGuard state UNKNOWN: " + why,
				Remediation: "Run: systemctl status nftband",
			})
		case !*bg.Running:
			moduleFindings = append(moduleFindings, Finding{
				Code:        CodeBotGuardNoEvidence,
				Severity:    SeverityWarn,
				Component:   "module",
				Message:     "BotGuard is enabled in the configuration, but the running service reports it as not running",
				Remediation: "Run: systemctl restart nftband",
			})
		}
	}

	// Effective axis: set population as evidence
	if h.Structural == StructuralMissing || h.Runtime != RuntimeRunning {
		// Cannot determine effective state without structure + runtime
		h.Effective = EffectiveIdle
		return h
	}

	// v1.211 HEALTH-FALSE-ZERO: read enforcement-relevant sets with the 3-valued
	// reader. A FAILED read (unknown) must NOT collapse to a false "idle"/"enforcing":
	// a populated/empty set proves state, but a failed query proves nothing.
	readUnknown := false

	// Check enforcement sets (ban, grey, emergency)
	enforcementSets := []string{"http_bot_ban", "http_bot_grey", "http_bot_emergency"}
	for _, s := range enforcementSets {
		count, _, unknown := countSetElementsState("ip", s)
		if unknown {
			readUnknown = true
			continue
		}
		if count > 0 {
			h.Effective = EffectiveEnforcing
			return h
		}
	}

	// Check observation sets (suspect, pending)
	observationSets := []string{"http_bot_suspect", "http_bot_pending"}
	for _, s := range observationSets {
		count, _, unknown := countSetElementsState("ip", s)
		if unknown {
			readUnknown = true
			continue
		}
		if count > 0 {
			h.Effective = EffectiveObserving
			return h
		}
	}

	// A set read FAILED and no live set proved enforcing/observing → we cannot
	// prove "empty". Degrade (WARN) instead of rendering a false idle/clean.
	if readUnknown {
		markEnforcementUnknown(h, "botguard")
		return h
	}

	// All sets confirmed empty/absent → idle (valid per BUG-3 lesson; empty set on
	// an enabled module is NEUTRAL, not noisy).
	h.Effective = EffectiveIdle
	return h
}

// =============================================================================
// DDoS — kernel-only enforcement, daemon NOT required
// =============================================================================

func evaluateDDoS(doc *RulesetDocument) *ModuleHealth {
	h := &ModuleHealth{}

	// Config axis
	h.Config = readModuleSwitch("conf.d/ddos/main.conf", "DDOS_ENABLED")

	// Structural axis: 4 required chains in IPv4.
	// GAP-D1: Also check IPv6 if ip6 table exists — DDoS chains should
	// be present in both families for full dual-stack protection.
	//
	// v1.229.7 PR-3A: the classic chain set is the expectation for CLASSIC mode
	// only. In suricata mode those chains are correctly ABSENT -- demanding them
	// would false-fail every properly configured Suricata host.
	ddosMode, ddosBasis := readEffectiveModeWithBasis("ddos", "conf.d/ddos/main.conf.local", "conf.d/ddos/main.conf", "DDOS_MODE")
	if h.Config == ConfigEnabled && (ddosMode == "auto" || ddosMode == "unknown" || ddosMode == "") {
		// ⛔ Unresolved. This process MUST NOT resolve `auto` -- that would make
		// the validator a second mode authority, the exact defect this lane
		// removes. No valid plan record means the expectation is genuinely not
		// established, so neither present nor missing may be claimed.
		//   EXPECTATION UNKNOWN != EXPECTATION SATISFIED
		//
		// ⛔ Scoped to the STRUCTURAL axis only. The effective axis below reads
		// enforcement counters straight out of the observed ruleset -- a fact
		// that does not depend on knowing which mode was planned. Returning here
		// would suppress evidence we actually have.
		//   UNKNOWN MUST NOT BE CONTAGIOUS ACROSS AXES
		h.Structural = StructuralUnknown
		// Converging is a DIFFERENT unknown from unestablished: it resolves on
		// its own, and it must not be reported as a quiet/idle system.
		if ddosBasis == nftbanconf.BasisConverging {
			h.StructuralReason = ReasonConverging
		} else {
			h.StructuralReason = ReasonExpectationUnknown
		}
	} else if h.Config == ConfigEnabled && ddosMode == "suricata" {
		// Suricata mode contributes no classic objects. Structural expectation is
		// the ABSENCE of the classic pipeline; its presence is cross-mode DRIFT.
		classicPresent := false
		for _, c := range []string{"ddos_sanity", "ddos_penalty", "ddos_prefix", "ddos_protection"} {
			if doc.ChainExists("ip", "nftban", c) || doc.ChainExists("ip6", "nftban", c) {
				classicPresent = true
				break
			}
		}
		if classicPresent {
			// CLASSIC_ACTIVE + SURICATA mode = the forbidden dual-mode state.
			// EXPECTED MISSING + OBSERVED PRESENT = DRIFT, not absence.
			h.Structural = StructuralMissing
			h.StructuralReason = ReasonDriftPresent
		} else {
			h.Structural = StructuralPresent
		}
		// Suricata mode publishes no classic counters, so the classic effective
		// evaluation below does not apply to it.
		return h
	} else {
		ddosChains := []string{"ddos_sanity", "ddos_penalty", "ddos_prefix", "ddos_protection"}
		allPresent := true
		for _, c := range ddosChains {
			if !doc.ChainExists("ip", "nftban", c) {
				allPresent = false
				break
			}
		}
		// Check IPv6 if table exists
		if allPresent && doc.TableExists("ip6", "nftban") {
			for _, c := range ddosChains {
				if !doc.ChainExists("ip6", "nftban", c) {
					allPresent = false
					break
				}
			}
		}
		if allPresent {
			h.Structural = StructuralPresent
		} else {
			h.Structural = StructuralMissing
		}
	}

	// Runtime: not required for DDoS (kernel-only enforcement)
	// Omit from output

	// Effective axis: check DDoS enforcement counters from kernel.
	// Per M81-3 DDoS contract: each counter is PRIMARY ENFORCEMENT evidence.
	// Any counter > 0 = ENFORCING. All zero = IDLE (neutral).
	// Gate on "not contradicted" rather than "confirmed present": with an
	// unknown expectation the counters are still real observations, and an
	// enforcing counter is evidence regardless of which mode resolved.
	if h.Structural == StructuralPresent || h.Structural == StructuralUnknown {
		ddosCounters := []string{
			"input_ct_ssh_drop",
			"input_ct_http_drop",
			"input_ct_mail_drop",
			"input_syn_rate_exceeded",
		}
		enforcing := false
		// Track whether the evidence EXISTS at all. "All counters read zero"
		// and "no counter was found in the ruleset" produce the same numbers
		// but mean opposite things: the first is a module deployed and quiet,
		// the second is a module whose enforcement evidence we never located.
		// Only the first may be reported idle.
		anyCounterPresent := false
		for _, name := range ddosCounters {
			v, ok := doc.GetCounterOK("ip", "nftban", name)
			if ok {
				anyCounterPresent = true
			}
			if ok && v > 0 {
				enforcing = true
				break
			}
		}
		// Also check IPv6 SYN prefix counter
		if !enforcing {
			if v, ok := doc.GetCounterOK("ip6", "nftban", "input_syn_prefix_drop"); ok {
				anyCounterPresent = true
				if v > 0 {
					enforcing = true
				}
			}
		}

		switch {
		case enforcing:
			h.Effective = EffectiveEnforcing
		case anyCounterPresent:
			h.Effective = EffectiveIdle // zero = NEUTRAL per vocabulary Rule 1
		default:
			// Structurally present but not one enforcement counter was found.
			// The effective axis is UNESTABLISHED: leave it unset (an already
			// representable state, omitted from output) rather than assert the
			// module is idle on evidence we do not have.
			h.Effective = ""
		}
	}

	return h
}

// =============================================================================
// Portscan — kernel-only, no counter evidence available
// =============================================================================

func evaluatePortscan(doc *RulesetDocument) *ModuleHealth {
	h := &ModuleHealth{}

	h.Config = readModuleSwitch("conf.d/portscan/main.conf", "PORTSCAN_ENABLED")

	// v1.229.7 PR-3A: mode-aware, symmetric with evaluateDDoS. Before this the
	// portscan arm demanded portscan_detection whenever PORTSCAN_ENABLED=true,
	// with no regard for PORTSCAN_MODE -- so a correctly configured Suricata
	// host reported StructuralMissing. Same defect class as the DDoS arm above,
	// on the other half of the same subject population.
	psMode, psBasis := readEffectiveModeWithBasis("portscan", "conf.d/portscan/main.conf.local", "conf.d/portscan/main.conf", "PORTSCAN_MODE")
	if h.Config == ConfigEnabled && (psMode == modeUnknown || psMode == "auto" || psMode == "") {
		// Expectation unestablished. Scoped to the structural axis: the
		// effective assignment below is unconditional and unaffected.
		h.Structural = StructuralUnknown
		if psBasis == nftbanconf.BasisConverging {
			h.StructuralReason = ReasonConverging
		} else {
			h.StructuralReason = ReasonExpectationUnknown
		}
	} else if h.Config == ConfigEnabled && psMode == "suricata" {
		// Suricata mode contributes no classic portscan chain. Its presence is
		// cross-mode DRIFT -- EXPECTED MISSING + OBSERVED PRESENT -- not absence.
		if doc.ChainExists("ip", "nftban", "portscan_detection") || doc.ChainExists("ip6", "nftban", "portscan_detection") {
			h.Structural = StructuralMissing
			h.StructuralReason = ReasonDriftPresent
		} else {
			h.Structural = StructuralPresent
		}
	} else {
		// GAP-P1: Check both IPv4 and IPv6 (if ip6 table exists).
		if doc.ChainExists("ip", "nftban", "portscan_detection") {
			if doc.TableExists("ip6", "nftban") && !doc.ChainExists("ip6", "nftban", "portscan_detection") {
				h.Structural = StructuralMissing // IPv4 present but IPv6 missing
			} else {
				h.Structural = StructuralPresent
			}
		} else {
			h.Structural = StructuralMissing
		}
	}

	// PortScan bans from the logged SYNs, so its evidence is a detection counter and not a drop
	// counter: the input chain sends traffic to portscan_detection and the log rule there has
	// admitted SYNs. Without that evidence (also in Suricata mode, which has no such chain) it
	// stays IDLE.
	h.Effective = EffectiveIdle
	if h.Config == ConfigEnabled && h.Structural == StructuralPresent {
		for _, family := range []string{"ip", "ip6"} {
			if logged := doc.GetCounter(family, "nftban", "portscan_syn_logged"); logged > 0 &&
				inputRuleExists(doc, family, func(e map[string]interface{}) bool {
					j, ok := e["jump"].(map[string]interface{})
					return ok && j["target"] == "portscan_detection"
				}) {
				h.Effective = EffectiveObserving
			}
		}
	}

	return h
}

// evaluatePortscanRuns adds a finding when the detection runs of the service do not end well. The
// rules in the kernel only log; without the runs nobody is found and banned. Only for the classic mode
// and a service that runs PortScan: in the other cases the module is judged as before. v1.242.
func evaluatePortscanRuns(h *ModuleHealth, svcState ServiceState) {
	if h.Config != ConfigEnabled || h.Structural != StructuralPresent || svcState.Nftband != RuntimeRunning {
		return
	}
	mode, _ := readEffectiveModeWithBasis("portscan", "conf.d/portscan/main.conf.local", "conf.d/portscan/main.conf", "PORTSCAN_MODE")
	if mode != "classic" {
		return
	}
	mods, why := daemonModules(svcState)
	ps, ok := mods["portscan"]
	if why == "" && ok && ps.Running != nil && !*ps.Running {
		return // maintenance reads the logs then
	}
	f := Finding{Severity: SeverityWarn, Component: "module"}
	switch run := ps.Extra; {
	case why == "" && (run.RunState == "ok" || run.RunState == "starting"):
		return
	case why == "" && run.RunState == "failing":
		f.Code = CodePortscanRunsFail
		f.Message = fmt.Sprintf("PortScan detection fails: %d failed run(s) in a row, last good run: %s; port scans are not detected",
			run.RunsFailed, orText(run.LastGoodRun, "none since the start of nftband"))
		if run.RunError != "" {
			f.Message += " (" + run.RunError + ")"
		}
		f.Remediation = "Run: journalctl -u nftband -n 50"
	case why == "" && run.RunState == "bans_refused":
		f.Code = CodePortscanBansRefused
		f.Message = fmt.Sprintf("PortScan detection works, but its bans are refused (%d runs in a row)", run.RunsRefused)
		f.Remediation = "Run: grep PORTSCAN_BAN_FAILED /var/log/nftban/portscan-classic.log"
	default:
		f.Code = CodePortscanRunsUnknown
		f.Message = "PortScan detection runs UNKNOWN: " + orText(why, "the answer of nftband does not contain them (an older nftband is still running?)")
		f.Remediation = "Run: systemctl status nftband"
	}
	moduleFindings = append(moduleFindings, f)
}

func orText(s, other string) string {
	if s == "" {
		return other
	}
	return s
}

// inputRuleExists reports whether a rule of the family's input chain holds a statement that
// matches is.
func inputRuleExists(doc *RulesetDocument, family string, is func(map[string]interface{}) bool) bool {
	for _, rule := range doc.GetRules(family, "nftban", "input") {
		for _, e := range rule.Expr {
			if m, ok := e.(map[string]interface{}); ok && is(m) {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// LoginMon — daemon-dependent, no dedicated kernel objects
// =============================================================================

func evaluateLoginMon(svcState ServiceState) *ModuleHealth {
	h := &ModuleHealth{}

	h.Config = readLoginMonEnabled()
	if h.Config == ConfigDisabled {
		return h
	}

	// Structural: LoginMon has no dedicated kernel objects.
	// Its presence is proven by runtime evidence (daemon + bindings).
	// Base blacklist sets are always present (required by base schema).
	h.Structural = StructuralPresent

	// Runtime: daemon required.
	// A1-3: Refine with journal evidence — check for module registration
	// AND source binding. LoginMon runtime is meaningful only when sources
	// are actually bound (path resolution succeeded).
	if svcState.Nftband == RuntimeRunning {
		h.Runtime = RuntimeRunning
		// Check for LoginMon module registration AND source binding.
		// Both must be present — module_start alone proves the module loaded,
		// but sources must be bound for LoginMon to actually process events.
		// Two separate queries with AND semantics (not OR).
		// v1.216.2 health-truth: also accept the periodic source-binding heartbeat
		// ("loginmon_source_binding_heartbeat", emitted every 5m while running) as
		// registration evidence. The one-shot "module_start: loginmon" line ages out
		// of this bounded 15m window on quiet/long-running (and volatile-journald)
		// hosts; the heartbeat keeps a healthy running+bound module from tripping a
		// false VAL-LOGINMON-001. When sources are bound the heartbeat also carries
		// "resolved_by=", so the binding query below refreshes from the same line.
		regEvidence := queryJournal(context.Background(), JournalQuery{
			Patterns: []string{"module_start: loginmon", "loginmon_source_binding_heartbeat"},
			Since:    15 * time.Minute,
		})
		bindEvidence := queryJournal(context.Background(), JournalQuery{
			Patterns: []string{"resolved_by="},
			Since:    15 * time.Minute,
		})
		// Only emit finding when both queries succeeded (no error) and
		// at least one required evidence is missing.
		regOK := regEvidence.ErrKind == ErrNone
		bindOK := bindEvidence.ErrKind == ErrNone
		if regOK && bindOK && (!regEvidence.Found || !bindEvidence.Found) {
			moduleFindings = append(moduleFindings, Finding{
				Code:      CodeLoginMonNoEvidence,
				Severity:  SeverityInfo,
				Component: "module",
				Message:   "no recent LoginMon runtime + source-binding evidence in journal (last 15m)",
			})
		}
	} else {
		h.Runtime = svcState.Nftband
	}

	// Effective: LoginMon enforcement is through shared blacklist sets.
	// Journal-based evidence (login_failed/banned events) could prove
	// activity but counter attribution is not possible (shared set).
	// Default to idle from validator perspective.
	h.Effective = EffectiveIdle

	// Input axis (v1.183 HEALTH-NO-INPUT-AXIS increment 2). The daemon is the authority on its
	// own watchers. v1.242 (UPDATE-15): its state comes from the answer to the "modules" call, at
	// any time after the start, not from the start lines in the last 15 minutes of the journal.
	// VAL-LOGINMON-002-UX: classify per-source, distinguishing a benign absent
	// input (no stack/source on this host) from real starvation (stack present
	// but no readable logs). The daemon already separates these — NO_LOGS carries
	// reason=no_<stack> (absent), WARN_NO_LOGS carries reason=<stack>_present_...
	// (starved): an absent source is INFO (no action), a starved source is WARN
	// (actionable), and the source + reason are preserved. A source without an
	// observation is UNKNOWN (WARN), never healthy and never left out.
	srcs, why := loginMonSourceStates(svcState)
	if why == loginMonNotRunning {
		h.Input = InputNoLogs
		moduleFindings = append(moduleFindings, Finding{
			Code:        CodeLoginMonNoInput,
			Severity:    SeverityWarn,
			Component:   "module",
			Message:     "LoginMon " + why + "; login failures are not detected",
			Remediation: "Run: systemctl restart nftband",
		})
		return h
	}
	if why != "" {
		h.Input = InputUnknown
		moduleFindings = append(moduleFindings, Finding{
			Code:        CodeLoginMonInputUnknown,
			Severity:    SeverityWarn,
			Component:   "module",
			Message:     "LoginMon log sources UNKNOWN (" + strings.Join(loginMonSourceNames, ", ") + "): " + why,
			Remediation: "Run: systemctl status nftband",
		})
		return h
	}
	for _, s := range srcs {
		h.Input = worseInputState(h.Input, s.State)
	}
	for _, s := range srcs {
		f := Finding{Code: CodeLoginMonNoInput, Severity: SeverityWarn, Component: "module"}
		switch s.State {
		case InputOK:
			continue
		case InputWarnNoLogs:
			// Stack/source present but produced no readable logs → actionable.
			f.Message = "LoginMon " + s.Name + " source present but produced no readable logs" + loginMonReasonSuffix(s.Reason)
			if s.Reason == roundcubeUnsupported {
				f.Message = "LoginMon " + s.Name + " log is read, but its failed logins have a form that NFTBan does not know; they are not counted" + loginMonReasonSuffix(s.Reason)
			}
			if loginMonSourceAcked(s.Name) {
				f.Severity = SeverityInfo
				f.Message += " — operator-acked via LOGINMON_SOURCE_ACK (starved by design); no action needed"
			} else {
				f.Remediation = loginMonRemediation(s.Name)
				if s.Action != "" {
					f.Remediation = s.Action + " If this is intended, ack it: add '" + s.Name + "' to LOGINMON_SOURCE_ACK in conf.d/login/main.conf.local."
				}
			}
		case InputNoLogs:
			// Source/stack structurally absent on this host → benign, no action.
			f.Severity = SeverityInfo
			f.Message = "LoginMon " + s.Name + " source not present on this host" + loginMonReasonSuffix(s.Reason) + "; no action needed"
			if s.Reason == roundcubeNotChecked {
				f.Message = "LoginMon " + s.Name + ": " + s.Action
			}
		case InputWatcherDegraded:
			f.Message = "LoginMon " + s.Name + " watcher is DEGRADED: it stopped and is being restarted; login failures can be missed" + loginMonReasonSuffix(s.Reason)
			f.Remediation = "Run: journalctl -u nftband -n 50"
		case InputWatcherDown:
			f.Message = "LoginMon " + s.Name + " watcher is DOWN: it fails again and again; login failures from this source are not detected" + loginMonReasonSuffix(s.Reason)
			f.Remediation = "Run: journalctl -u nftband -n 50; correct the cause, then: systemctl restart nftband"
		default:
			f.Code = CodeLoginMonInputUnknown
			f.Message = "LoginMon " + s.Name + " source UNKNOWN" + loginMonReasonSuffix(s.Reason)
			f.Remediation = "Run: nftban login status"
		}
		moduleFindings = append(moduleFindings, f)
	}

	return h
}

// loginMonSource is the state of one LoginMon source, as the running service reports it.
type loginMonSource struct {
	Name   string
	State  InputState
	Reason string
	Action string // what the service says is to do (roundcube, v1.243)
}

// Words of internal/loginmon/roundcubediscovery.go.
const (
	roundcubeUnsupported = "unsupported_format"
	roundcubeNotChecked  = "roundcube_not_checked"
)

// loginMonSourceNames are the sources that a running LoginMon always reports
// (internal/loginmon/module.go runJournalWatcher and startFileWatchers).
var loginMonSourceNames = []string{"journal", "webauth", "ftpauth", "roundcube"}

// loginMonNotRunning: observed, not unknown. The service answered and LoginMon does not run in it.
const loginMonNotRunning = "is enabled in the configuration, but the running service reports it as not running"

// loginMonSourceStates returns the state of every LoginMon source from the service answer, or the
// reason why no state can be given. An expected source that the answer does not contain is in the
// list as InputUnknown; a source this version does not know is listed after the expected ones.
func loginMonSourceStates(svcState ServiceState) ([]loginMonSource, string) {
	mods, why := daemonModules(svcState)
	if why != "" {
		return nil, why
	}
	lm, ok := mods["loginmon"]
	if !ok || lm.Running == nil {
		return nil, "the answer of nftband does not contain the LoginMon state"
	}
	if !*lm.Running {
		return nil, loginMonNotRunning
	}
	names := append([]string(nil), loginMonSourceNames...)
	var extra []string
	for name := range lm.Extra.InputSources {
		if !slices.Contains(names, name) {
			extra = append(extra, name)
		}
	}
	slices.Sort(extra)
	var out []loginMonSource
	for _, name := range append(names, extra...) {
		tok, reported := lm.Extra.InputSources[name]
		s := loginMonSource{Name: name, State: loginMonInputState(tok), Reason: lm.Extra.InputReasons[name]}
		if s.State == InputUnknown {
			s.Reason = "nftband has not reported this source"
			if reported {
				s.Reason = fmt.Sprintf("nftband reports the state %q, which this version does not know", tok)
			}
		}
		if rc := lm.Extra.Roundcube; name == "roundcube" && rc != nil {
			s.Action = rc.Action
			if s.State == InputOK && rc.State == roundcubeUnsupported {
				s.State, s.Reason = InputWarnNoLogs, rc.State
			}
		}
		out = append(out, s)
	}
	return out, ""
}

// loginMonReasonSuffix renders a " (reason=<r>)" suffix, or empty when absent.
func loginMonReasonSuffix(reason string) string {
	if reason == "" {
		return ""
	}
	return " (reason=" + reason + ")"
}

// loginMonSourceAcked reports whether the operator has acknowledged a
// starved-by-design LoginMon source via LOGINMON_SOURCE_ACK in the login module
// config (.local override first). An acked starved source is reported as INFO
// (still visible in findings), never silently hidden. v1.200 (VAL-LOGINMON-002).
func loginMonSourceAcked(name string) bool {
	ack := readKeyFromFile(filepath.Join(ConfigDir, "conf.d/login/main.conf.local"), "LOGINMON_SOURCE_ACK")
	if ack == "" {
		ack = readKeyFromFile(filepath.Join(ConfigDir, "conf.d/login/main.conf"), "LOGINMON_SOURCE_ACK")
	}
	for _, f := range strings.Fields(ack) {
		if strings.EqualFold(strings.TrimSpace(f), name) {
			return true
		}
	}
	return false
}

// loginMonRemediation returns the EXACT remediation for a starved LoginMon source,
// keyed by source name. v1.200 (VAL-LOGINMON-002): turns an actionable WARN into a
// step the operator can follow, and points at the ack knob for starved-by-design hosts.
func loginMonRemediation(name string) string {
	switch name {
	case "roundcube":
		return "Roundcube is present but NFTBan finds no log of it. Roundcube writes failed logins to its errors log by default: check log_driver and log_dir in the Roundcube config (config.inc.php). With $config['log_logins'] = true; it writes userlogins.log, which NFTBan reads too. A new log is found within 5 minutes. If this host intentionally does not collect Roundcube login logs, ack it: add 'roundcube' to LOGINMON_SOURCE_ACK in conf.d/login/main.conf.local."
	case "webauth":
		return "The web stack is present but NFTBan reads no auth logs: confirm the web/panel access or auth log exists and is readable and that login attempts are logged there, then run: systemctl restart nftband. If web login monitoring is not wanted on this host, ack it: add 'webauth' to LOGINMON_SOURCE_ACK in conf.d/login/main.conf.local."
	case "ftpauth":
		return "The FTP stack is present but NFTBan reads no auth logs: confirm the FTP daemon auth log path exists and is readable and that login attempts are logged, then run: systemctl restart nftband. If FTP login monitoring is not wanted on this host, ack it: add 'ftpauth' to LOGINMON_SOURCE_ACK in conf.d/login/main.conf.local."
	default:
		return "Confirm the " + name + " log path is present and readable and that the application logs auth events; or ack it via LOGINMON_SOURCE_ACK in conf.d/login/main.conf.local if starved by design."
	}
}

// loginMonInputState maps a state word of the service (internal/loginmon/module.go inputState*)
// to the InputState vocabulary. Anything else is unknown, never ok.
func loginMonInputState(tok string) InputState {
	switch tok {
	case "OK":
		return InputOK
	case "WARN_NO_LOGS":
		return InputWarnNoLogs
	case "NO_LOGS":
		return InputNoLogs
	case "WATCHER_DEGRADED":
		return InputWatcherDegraded
	case "WATCHER_DOWN":
		return InputWatcherDown
	default:
		return InputUnknown
	}
}

// worseInputState returns the higher-severity of two input states (watcher_down >
// watcher_degraded > no_logs > warn_no_logs > unknown > ok; "" is "nothing seen yet").
// v1.242: unknown ranks above ok, so one source that was not observed is never hidden by
// another one that is fine.
func worseInputState(a, b InputState) InputState {
	rank := map[InputState]int{InputOK: 1, InputUnknown: 2, InputWarnNoLogs: 3, InputNoLogs: 4,
		InputWatcherDegraded: 5, InputWatcherDown: 6}
	if rank[b] > rank[a] {
		return b
	}
	return a
}

// =============================================================================
// Blacklist — unified: manual + feeds + geoban
// =============================================================================

// ModuleFindings collects findings from module health evaluation.
// These are appended to the main ValidationResult.Findings by the caller.
var moduleFindings []Finding

func evaluateBlacklist(doc *RulesetDocument) *BlacklistHealth {
	bh := &BlacklistHealth{}

	// Manual blacklist
	// GAP-BL1 fix: Read dedicated counter to distinguish ENFORCING from PRIMED.
	// input_blacklist_manual_drop is a dedicated counter for manual bans
	// (shared with LoginMon + portscan bans that land in the same set).
	// elements > 0 + drops > 0 = ENFORCING (traffic is being blocked)
	// elements > 0 + drops = 0 = PRIMED (rules loaded, no matches yet)
	// elements = 0 = IDLE
	// v1.85 GAP-185-9: Count both IPv4 and IPv6 manual blacklist elements.
	// v1.211 HEALTH-FALSE-ZERO: blacklist_manual is THE enforcement set. Read it with
	// the 3-valued reader (countSetElementsState) so a FAILED read (permission/timeout/
	// malformed) degrades to "unknown" instead of collapsing to a false "idle" ("no
	// bans"). Sum counts ONLY from successful reads; a confirmed-empty set on both
	// families stays neutral (idle), exactly as before.
	mv4, _, unknownV4 := countSetElementsState("ip", "blacklist_manual_ipv4")
	mv6, _, unknownV6 := countSetElementsState("ip6", "blacklist_manual_ipv6")
	manualElements := 0
	if !unknownV4 {
		manualElements += mv4
	}
	if !unknownV6 {
		manualElements += mv6
	}
	// Counter: check both families
	manualDrops := doc.GetCounter("ip", "nftban", "input_blacklist_manual_drop")
	manualDrops += doc.GetCounter("ip6", "nftban", "input_blacklist_manual_drop")
	if unknownV4 || unknownV6 {
		// EITHER family read FAILED on THE enforcement set: we cannot prove "no bans".
		// Degrade (WARN) instead of rendering a false idle/primed/enforcing. Mirrors the
		// markEnforcementUnknown mechanism used for BotGuard (CodeModuleDegraded /
		// SeverityWarn finding is the schema-safe surface; State carries "unknown").
		bh.Manual = BlacklistSubHealth{State: "unknown", Entries: manualElements}
		moduleFindings = append(moduleFindings, Finding{
			Code:      CodeModuleDegraded,
			Severity:  SeverityWarn,
			Component: "module",
			Message:   "blacklist_manual set read failed — enforcement state unknown (kernel set query failed; cannot confirm bans loaded vs empty)",
		})
	} else if manualElements > 0 && manualDrops > 0 {
		bh.Manual = BlacklistSubHealth{State: "enforcing", Entries: manualElements, Drops: manualDrops}
	} else if manualElements > 0 {
		bh.Manual = BlacklistSubHealth{State: "primed", Entries: manualElements}
	} else {
		bh.Manual = BlacklistSubHealth{State: "idle", Entries: 0}
	}

	// Feeds: per M81-3 contract, feeds configured + data available = LOADED
	// (not ACTIVE — feeds are data pipeline, not traffic processing).
	// v1.238 (owner 2026-11-21): "loaded" here means a recent SNAPSHOT FILE is available; it is
	// a file-age check and does NOT verify kernel loading. The state value and the verdict are
	// kept; operator text says "snapshot available" (cmd_health.sh, validator cli.go). The
	// per-feed refresh state and the one stale policy are `nftban feeds status`.
	// Feeds share blacklist_ipv4 with geoban so element count is shared.
	// v1.229.11 FEEDS-HEALTH-TRUTH: enablement, not config presence, and the
	// feed data dir under DataDir instead of a hardcoded /var/lib/nftban.
	// v1.241 (BUG-HEALTH-FEEDS-STALE-WHILE-FEEDS-SWITCHED-OFF): the master switch
	// (NFTBAN_FEEDS_ENABLED) ranks above the per-feed selection. feedsEnabledNames reads only
	// FEED_<NAME>_ENABLED, so with the master off and feeds still selected the sub-health said
	// "stale". The master value comes from the same `nftban-core feeds effective` document the
	// kernel-parity check reads (one call, one authority). Undecidable authority or a document
	// without "master" keeps the previous path: "off" is never guessed.
	auth := feedsAuthorityFunc()
	enabledFeeds := feedsEnabledNames()
	if (auth.OK && auth.MasterKnown && !auth.Master) || len(enabledFeeds) == 0 {
		bh.Feeds = BlacklistSubHealth{State: "disabled"}
	} else {
		// At least one feed is enabled → check data freshness.
		// GAP-BL5: Check feed data directory for actual downloaded data.
		// If no data files or all data > 7 days old → stale sync.
		feedDataDir := filepath.Join(DataDir, "feeds")
		feedFresh := feedDataIsFresh(feedDataDir, enabledFeeds, 7*24*time.Hour)
		if feedFresh {
			bh.Feeds = BlacklistSubHealth{State: "loaded"}
		} else {
			bh.Feeds = BlacklistSubHealth{State: "stale"}
		}
		// v1.240: the last full sync's outcome for the feed sets ranks above file age
		// (disabled > refused > partial > stale > loaded).
		if st := feedsSyncOutcome(feedDataDir); st != "" {
			bh.Feeds = BlacklistSubHealth{State: st}
		}
	}
	// v1.239.1 O1: judged on the feed authority's own "enforced" list, not on the enablement
	// reader above, so there is one answer to "which feeds should be in the kernel".
	evaluateFeedsKernelParity(auth)
	bh.Feeds.InKernel = feedsEnforcedInKernel(doc, auth)

	// Geoban
	// v1.241: the switch the daemon and the ruleset render use.
	if util.GeobanSwitchedOff(ConfigDir) {
		bh.Geoban = BlacklistSubHealth{State: "disabled"}
	} else {
		// v1.240 (owner design 2026-11-23, BUG-GEOBAN-HEALTH-FOLLOWS-GEOIP-DB-NOT-COUNTRY-FILES):
		// the GeoBan state follows the country files GeoBan blocks from (geoban_country_data.go),
		// not the GeoIP lookup database. "loaded" needs the daemon's full-sync record.
		bh.Geoban = evaluateGeobanCountryData()

		// The GeoIP lookup database (mmdb) keeps its own finding: it serves `nftban geoip
		// lookup`, not GeoBan blocking. Canonical path ${NFTBAN_DATA_DIR}/geoip/dbip-country-lite.mmdb,
		// downloaded by nftban-core-geoip.timer; operator command `nftban geoip update`.
		dbPath := filepath.Join(DataDir, "geoip", "dbip-country-lite.mmdb")
		info, err := os.Stat(dbPath)
		if err != nil || info.Size() == 0 {
			moduleFindings = append(moduleFindings, Finding{
				Code:        CodeGeobanDBMissing,
				Severity:    SeverityWarn,
				Component:   "module",
				Message:     "GeoIP lookup database missing or empty — country lookups (nftban geoip lookup) unavailable; GeoBan blocking uses the country files, not this database",
				Remediation: "Run: nftban geoip update",
			})
		} else if time.Since(info.ModTime()) > 45*24*time.Hour {
			// GAP-BL3: DB exists but older than 45 days
			moduleFindings = append(moduleFindings, Finding{
				Code:        CodeGeobanDBMissing,
				Severity:    SeverityWarn,
				Component:   "module",
				Message:     "GeoIP lookup database older than 45 days — country lookups may be inaccurate",
				Remediation: "Run: nftban geoip update",
			})
		}
	}

	return bh
}

// coreBinPath is the nftban-core that serves the feed authority: the sibling of the running
// validator (both ship in /usr/lib/nftban/bin), else the installed default.
func coreBinPath() string {
	if exe, err := os.Executable(); err == nil {
		if p := filepath.Join(filepath.Dir(exe), "nftban-core"); fileIsExecutable(p) {
			return p
		}
	}
	return "/usr/lib/nftban/bin/nftban-core"
}

func fileIsExecutable(p string) bool {
	fi, err := os.Stat(p)
	return err == nil && fi.Mode().IsRegular() && fi.Mode().Perm()&0o111 != 0
}

// feedsAuthority is what this validator takes from `nftban-core feeds effective`.
// OK=false: the authority could not be decided (exec or parse failure). MasterKnown=false: the
// document carried no "master" field.
type feedsAuthority struct {
	OK          bool
	MasterKnown bool
	Master      bool
	Enforced    int
	// The stored entries of the enforced feeds and how many of them are in the kernel; zero when
	// nftban-core could not establish it.
	V4, V6 feedKernelCount
}

type feedKernelCount struct {
	Stored int `json:"stored"`
	Loaded int `json:"loaded"`
}

// feedsAuthorityFunc is the test seam for the feed authority.
var feedsAuthorityFunc = feedsAuthorityReal

// feedsAuthorityReal reads the feed authority once: the master switch (NFTBAN_FEEDS_ENABLED as
// resolved by the authority) and how many feeds it enforces ("enforced" = enabled feeds whose
// file holds >= 1 entry, after the master switch and expiry), via `nftban-core feeds effective`
// — the same authority `nftban feeds status`, the sync and the #1579 diagnostics check use.
// Executed, not imported: internal/feeds imports internal/metrics, which imports this package.
// OK=false when the authority cannot be decided.
func feedsAuthorityReal() feedsAuthority {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	out, err := procenv.CommandContext(ctx, coreBinPath(), "feeds", "effective", "--kernel").Output()
	if err != nil {
		return feedsAuthority{}
	}
	return parseFeedsAuthority(out)
}

// parseFeedsAuthority decodes the `nftban-core feeds effective` JSON document.
func parseFeedsAuthority(out []byte) feedsAuthority {
	var d struct {
		Master   *bool                      `json:"master"`
		Enforced []string                   `json:"enforced"`
		Kernel   map[string]feedKernelCount `json:"kernel"`
	}
	if json.Unmarshal(out, &d) != nil {
		return feedsAuthority{}
	}
	a := feedsAuthority{OK: true, Enforced: len(d.Enforced), V4: d.Kernel["v4"], V6: d.Kernel["v6"]}
	if d.Master != nil {
		a.MasterKnown, a.Master = true, *d.Master
	}
	return a
}

// evaluateFeedsKernelParity — v1.239.1 O1 (v1.239.0 RC R1/R2: the #1579 "feeds enforced, kernel
// blacklist set empty" verdict existed only in `nftban health diagnostics`; `nftban health`,
// `health check` and `health json` run this validator and showed nothing). A failed set read is
// never taken as empty.
//
// The set size alone proves little: blacklist_ipv4/6 also hold geoban ranges and interval sets merge
// CIDRs. v1.242 therefore also judges the stored entries themselves (looked up in the kernel by
// `feeds effective --kernel`), per family: less than half of them present = the feed protection of
// that family is gone, also when country ranges fill the set or only the other family is loaded.
// Half, not all: a feed file is newer than the kernel between a download and the next sync.
//
// Severity is ERROR (verdict DEGRADED, rc 1), not CRITICAL: a critical finding makes the whole
// verdict DOWN (evaluateOverallStatus), while manual bans, ports and the other modules still
// enforce when the feed sets are empty.
func evaluateFeedsKernelParity(auth feedsAuthority) {
	enforced := auth.Enforced
	if !auth.OK || enforced == 0 {
		return // nothing enforced, or the authority itself is undecidable (diagnostics reports that)
	}
	v4, _, u4 := countSetElementsState("ip", "blacklist_ipv4")
	v6, _, u6 := countSetElementsState("ip6", "blacklist_ipv6")
	switch {
	case u4 || u6:
		moduleFindings = append(moduleFindings, Finding{
			Code:        CodeFeedsKernelUnknown,
			Severity:    SeverityWarn,
			Component:   "module",
			Message:     fmt.Sprintf("Feeds: %d feed(s) enforced, but the kernel blacklist sets could not be read, so feed loading is NOT confirmed", enforced),
			Remediation: "Check: nft list set ip nftban blacklist_ipv4",
		})
	case v4+v6 == 0:
		moduleFindings = append(moduleFindings, Finding{
			Code:        CodeFeedsKernelEmpty,
			Severity:    SeverityError,
			Component:   "module",
			Message:     fmt.Sprintf("Feeds are enabled but the kernel blacklist set is empty (%d feed(s) enforced with entries; blacklist_ipv4 = 0, blacklist_ipv6 = 0 elements). Feed addresses are NOT blocked. Next: nftban sync", enforced),
			Remediation: "Run: nftban sync",
		})
	default:
		for i, k := range []feedKernelCount{auth.V4, auth.V6} {
			if k.Loaded*2 >= k.Stored {
				continue
			}
			moduleFindings = append(moduleFindings, Finding{
				Code:        CodeFeedsKernelEmpty,
				Severity:    SeverityError,
				Component:   "module",
				Message:     fmt.Sprintf("Feeds: only %d of %d stored IPv%d feed entries are in the kernel. The other feed addresses are NOT blocked. Next: nftban sync", k.Loaded, k.Stored, 4+2*i),
				Remediation: "Run: nftban sync",
			})
		}
	}
}

// feedsEnforcedInKernel reports whether feed addresses are blocked now: the stored entries of the
// enforced feeds are in the kernel (same half rule as evaluateFeedsKernelParity) and the input
// chain drops the set, in every family that has stored entries. No drop counter is read: a
// counter says that a rule matched once, not that feeds are loaded.
func feedsEnforcedInKernel(doc *RulesetDocument, auth feedsAuthority) bool {
	if !auth.OK || auth.Enforced == 0 || auth.V4.Loaded+auth.V6.Loaded == 0 {
		return false
	}
	for _, f := range []struct {
		family, set string
		n           feedKernelCount
	}{{"ip", "blacklist_ipv4", auth.V4}, {"ip6", "blacklist_ipv6", auth.V6}} {
		if f.n.Stored == 0 {
			continue
		}
		if f.n.Loaded*2 < f.n.Stored || !inputDropsSet(doc, f.family, f.set) {
			return false
		}
	}
	return true
}

// inputDropsSet reports whether a rule of the family's input chain matches the set and drops.
func inputDropsSet(doc *RulesetDocument, family, set string) bool {
	for _, rule := range doc.GetRules(family, "nftban", "input") {
		refs, drops := false, false
		for _, ref := range ruleSetRefs(rule.Expr) {
			refs = refs || ref == set
		}
		for _, e := range rule.Expr {
			if m, ok := e.(map[string]interface{}); ok {
				_, d := m["drop"]
				drops = drops || d
			}
		}
		if refs && drops {
			return true
		}
	}
	return false
}

// =============================================================================
// Config helpers
// =============================================================================

// readConfigBool reads a boolean config key from .local then base conf.
// Returns ConfigEnabled if key="true", ConfigDisabled otherwise.
// readEffectiveMode returns the module's EFFECTIVE mode for this transaction.
//
// v1.229.7 PR-3A. Prefers the transient plan record published by the shell
// reconcile root (/run/nftban-writers/module-plan-<module>.env.<gen>), which carries the
// single authorised resolution of `auto`. Falls back to the configured mode
// when no record exists.
//
// ⛔ This process NEVER resolves `auto` itself. It CONSUMES a resolution or
//
//	reports the configured value; becoming a second resolver is prohibited.
//
// currentConvergenceGeneration returns the generation of the convergence that is
// actually rendered. Every convergence root bumps it before converging; every
// plan publication stamps the value current at publish time.
//
// An absent file is generation 0 -- the coherent pre-convergence generation, not
// an error -- so a host that has never converged still compares cleanly against
// records stamped 0. ENOENT != ABSENCE OF MEANING.

// readEffectiveMode resolves the effective mode WITHOUT ever resolving `auto`
// itself. It is a READER of the transient plan record published by the shell
// reconcile root; it never writes, never regenerates a resolution_id, and never
// re-interprets configured_mode.
//
// v1.229.7 PR-3A failure contract. Every arm below returns modeUnknown rather
// than a guess, because for MODE=auto:
//
//	MISSING PLAN != CLASSIC · != SURICATA · != DISABLED
//
// The earlier shape fell back to the configured mode on ANY unusable record,
// which turned "the record is broken" into "the operator said auto" and then
// into a structural verdict. A present-but-invalid record is evidence of a
// BROKEN CONTRACT, not evidence of absence, so it must not be treated as if no
// record existed.
func readEffectiveMode(module, localPath, basePath, key string) string {
	mode, _ := readEffectiveModeWithBasis(module, localPath, basePath, key)
	return mode
}

// readEffectiveModeWithBasis returns the effective mode AND the basis on which
// it was decided.
//
// v1.232.0: readEffectiveMode used to discard the basis with `_`. That single
// underscore was the whole defect behind "convergence window reported as IDLE":
// nftbanconf.ReadEffectiveMode returns (ModeUnknown, BasisConverging) while a
// convergence is in flight, the basis was dropped here, the module fell into
// the generic unknown branch, no module registered as active, and computeStatus
// fell through to StatusIdle. The mode was unknowable and the health surface
// said "quiet".
//
//	A DISCARDED REASON IS A DISCARDED TRUTH.
//
// The mode value itself is unchanged, so every existing caller and the whole
// mode-resolution contract behave exactly as before; only the reason survives
// now, which is what lets the caller distinguish converging from unresolved.
func readEffectiveModeWithBasis(module, localPath, basePath, key string) (string, string) {
	// v1.229.7 PR-4B: DELEGATES to the single Go implementation in nftbanconf.
	// This function previously carried its own copy of the rule set; the daemon
	// then needed the same rules, and three copies of one contract is three
	// chances to drift. localPath/basePath/key are retained for call-site
	// compatibility -- the shared reader derives them from the module name.
	return nftbanconf.ReadEffectiveMode(module, ConfigDir, RunDir)
}

// NOTE (v1.229.7 PR-4B): readConfiguredMode lived here and was removed when
// readEffectiveMode began delegating to nftbanconf.ReadEffectiveMode, which owns
// the base + .local layering for the MODE key. It was dead code, not a lost
// capability -- staticcheck U1000 caught it. readKeyFromFile is retained: it
// still has 7 other callers.

func readConfigBool(localPath, basePath, key string) ConfigState {
	// Try .local first
	if val := readKeyFromFile(filepath.Join(ConfigDir, localPath), key); val != "" {
		if val == "true" {
			return ConfigEnabled
		}
		return ConfigDisabled
	}
	// Fallback to base
	if val := readKeyFromFile(filepath.Join(ConfigDir, basePath), key); val != "" {
		if val == "true" {
			return ConfigEnabled
		}
	}
	return ConfigDisabled
}

// readModuleSwitch — v1.238 D1/D2 (owner 2026-11-23): the enable switch of DDoS, PortScan and BotGuard,
// resolved like every other reader: main.conf, then main.conf.local, then the central nftban.conf.local
// (an explicit central value wins); the LAST definition in each file counts; truth table
// module.SwitchValue (true|yes|1|on|enabled). Before this, health read the first line of the module
// .local, accepted only "true" and ignored the central file, so it reported a module off while the
// kernel enforced it (lab4).
func readModuleSwitch(basePath, key string) ConfigState {
	val, found := "", false
	for _, p := range []string{basePath, basePath + ".local", "nftban.conf.local"} {
		if v, ok := readLastKeyFromFile(filepath.Join(ConfigDir, p), key); ok {
			val, found = v, true
		}
	}
	if !found {
		return ConfigDisabled
	}
	if on, _ := util.ModuleSwitchValue(val); on {
		return ConfigEnabled
	}
	return ConfigDisabled
}

// helperChainModuleSwitchedOff reports whether the module that owns a helper chain is
// explicitly switched off in the config (same resolution as readModuleSwitch). An
// absent or unrecognised value is NOT off: the caller then keeps its DEGRADED finding.
func helperChainModuleSwitchedOff(chain string) bool {
	var base, key string
	switch {
	case strings.HasPrefix(chain, "ddos_"):
		base, key = "conf.d/ddos/main.conf", "DDOS_ENABLED"
	case chain == "portscan_detection":
		base, key = "conf.d/portscan/main.conf", "PORTSCAN_ENABLED"
	case chain == "http_bot_guard":
		base, key = "conf.d/botguard/main.conf", "HTTP_BOTGUARD_ENABLED"
	default:
		return false
	}
	val, found := "", false
	for _, p := range []string{base, base + ".local", "nftban.conf.local"} {
		if v, ok := readLastKeyFromFile(filepath.Join(ConfigDir, p), key); ok {
			val, found = v, true
		}
	}
	if !found {
		return false
	}
	on, valid := util.ModuleSwitchValue(val)
	return valid && !on
}

// loginMonConfigFiles is the ordered list of files nftband's LoginMon parses (last definition
// wins); it mirrors internal/loginmon/module.go loginmonConfigFiles.
var loginMonConfigFiles = []string{
	"conf.d/login/main.conf",
	"conf.d/login/scorer.conf",
	"conf.d/login/main.conf.local",
	"conf.d/login/scorer.conf.local",
	"nftban.conf.local",
}

// readLoginMonEnabled — v1.240 (BUG-VALIDATOR-LOGINMON-STATE-READS-ALERT-KEY-NOT-LOGIN-ENABLED):
// the LoginMon config state as nftband resolves it: LOGIN_ENABLED over loginMonConfigFiles,
// the last definition wins, exactly "true" enables, and an absent key keeps the daemon's
// default (enabled). Before this, health read NFTBAN_LOGIN_ALERT_ENABLED (the e-mail alert
// switch in login_alert.conf) and reported LoginMon disabled on a default install while it banned.
func readLoginMonEnabled() ConfigState {
	if val, found := EffectiveLoginEnabled(); found && val != "true" {
		return ConfigDisabled
	}
	return ConfigEnabled
}

// EffectiveLoginEnabled returns the LOGIN_ENABLED value that nftband uses and whether any of
// its files sets it. The installer uses it to keep LoginMon off on an upgrade.
func EffectiveLoginEnabled() (string, bool) {
	val, found := "", false
	for _, p := range loginMonConfigFiles {
		if v, ok := readLastKeyFromFile(filepath.Join(ConfigDir, p), "LOGIN_ENABLED"); ok {
			val, found = v, true
		}
	}
	return val, found
}

// readLastKeyFromFile returns the last KEY=value definition in a shell config file.
func readLastKeyFromFile(path, key string) (string, bool) {
	data, err := os.ReadFile(filepath.Clean(path))
	if err != nil {
		return "", false
	}
	prefix := key + "="
	val, found := "", false
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, prefix) {
			v := strings.TrimSpace(strings.TrimPrefix(line, prefix))
			if i := strings.Index(v, " #"); i >= 0 && v[0] != '"' && v[0] != '\'' {
				v = v[:i]
			}
			val, found = strings.Trim(strings.TrimSpace(v), "\"'"), true
		}
	}
	return val, found
}

// readKeyFromFile reads a KEY="value" line from a shell config file.
func readKeyFromFile(path, key string) string {
	data, err := os.ReadFile(path) // #nosec G304 — path is constructed from hardcoded ConfigDir + known config filenames, not user input
	if err != nil {
		return ""
	}
	prefix := key + "="
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, prefix) {
			val := strings.TrimPrefix(line, prefix)
			val = strings.Trim(val, "\"'")
			return val
		}
	}
	return ""
}

// feedDataIsFresh reports whether any ENABLED feed has materialized data newer
// than maxAge under dir.
// GAP-BL5: detects stale feed sync (no data or old data = sync not working).
//
// v1.229.11 FEEDS-HEALTH-TRUTH: scoped to the enabled feeds' own files instead
// of "any file in the directory". Feed data files are never removed when a feed
// is disabled, so an orphan file from a previously-enabled feed used to be able
// to report a freshly-synced pipeline that no longer exists. The name→file
// resolution (lowercase(name) + ".txt") is the one declared by the shell feed
// counters, the single source of truth for this mapping since v1.167 PR-1
// (cli/lib/nftban/lib/nftban_feed_counters.sh:62-66).
func feedDataIsFresh(dir string, enabled map[string]bool, maxAge time.Duration) bool {
	for name := range enabled {
		p := filepath.Join(dir, strings.ToLower(name)+".txt") // #nosec G304 — name derives from FEED_<NAME>_ENABLED keys in root-owned config
		info, err := os.Stat(p)
		if err != nil || info.IsDir() {
			continue
		}
		if time.Since(info.ModTime()) < maxAge {
			return true // at least one enabled feed has recent data
		}
	}
	return false // no enabled feed has recent data
}

// feedsEnabledNames returns the feeds whose FEED_<NAME>_ENABLED resolves true.
//
// v1.229.11 FEEDS-HEALTH-TRUTH. The predicate this replaces (feedsExist) probed
// ConfigDir/conf.d/feeds as a DIRECTORY of *.conf files. No NFTBan artifact has
// ever created that directory: both packaging paths install the feeds config as
// the FILE conf.d/feeds.conf (packaging/build_nftban.sh:593 RPM, :2467 deb), and
// that same file is what every feeds authority reads (cmd/nftban-core/
// cmd_feeds.go:99, cli/lib/nftban/core/nftban_feeds.sh:68). os.ReadDir therefore
// failed on every installed host and the feeds sub-health rendered a constant
// "disabled" while `nftban feeds list` and `nftban status` reported enabled,
// populated feeds.
//
// PRESENCE IS NOT ENABLEMENT: feeds.conf always ships and always defines all
// feeds (with every one disabled), so "the config exists" would have been the
// wrong predicate even at the right path. The predicate is per-feed enablement —
// the same one the feeds surfaces use.
//
// Precedence mirrors the feeds config authority exactly, last wins
// (cmd/nftban-core/cmd_feeds.go:134-136):
//
//	conf.d/feeds.conf → conf.d/feeds.conf.local → nftban.conf.local
//
// This is a READER of that authority. It never writes, and it does not become a
// second enablement authority: feeds remains a blacklist sub-health served by
// evaluateBlacklist, not a ModuleClassification module.
func feedsEnabledNames() map[string]bool {
	enabled := make(map[string]bool)
	for _, rel := range []string{"conf.d/feeds.conf", "conf.d/feeds.conf.local", "nftban.conf.local"} {
		data, err := os.ReadFile(filepath.Join(ConfigDir, rel)) // #nosec G304 — ConfigDir + fixed filenames, not user input
		if err != nil {
			continue // absent override is normal, not an error
		}
		for _, line := range strings.Split(string(data), "\n") {
			name, val, ok := parseFeedEnabledLine(line)
			if !ok {
				continue
			}
			enabled[name] = val
		}
	}
	// Keep only the feeds that resolved to true.
	for name, on := range enabled {
		if !on {
			delete(enabled, name)
		}
	}
	return enabled
}

// parseFeedEnabledLine extracts (name, enabled) from a FEED_<NAME>_ENABLED line.
// Returns ok=false for anything else, including comments and malformed lines.
func parseFeedEnabledLine(line string) (name string, enabled, ok bool) {
	line = strings.TrimSpace(line)
	if !strings.HasPrefix(line, "FEED_") {
		return "", false, false // comments and every other key
	}
	eq := strings.Index(line, "=")
	if eq < 0 {
		return "", false, false
	}
	key := strings.TrimSpace(line[:eq])
	if !strings.HasSuffix(key, "_ENABLED") {
		return "", false, false // FEED_*_URL / _CATEGORY / _DESCRIPTION
	}
	name = strings.TrimSuffix(strings.TrimPrefix(key, "FEED_"), "_ENABLED")
	if name == "" {
		return "", false, false
	}
	// Value may be quoted and may carry a trailing comment.
	val := strings.TrimSpace(line[eq+1:])
	if strings.HasPrefix(val, `"`) {
		if end := strings.Index(val[1:], `"`); end >= 0 {
			val = val[1 : 1+end]
		} else {
			val = strings.TrimPrefix(val, `"`)
		}
	} else if fields := strings.Fields(val); len(fields) > 0 {
		val = fields[0]
	} else {
		val = ""
	}
	return name, val == "true", true
}

// Evidence-set collection. See evidenceSetNames and collectEvidenceSetElementsState.
// v1.89 INV-M-001: Validator is the sole kernel-query authority.
// Evidence layer reads from ValidationResult.SetElementCounts instead of
// making its own nft -j list set calls.
// evidenceSetNames is the single population of evidence-relevant sets. Both
// collectors read it so there is only ONE authority for "which sets matter".
//
//	ONE POPULATION, ONE AUTHORITY — A SECOND LIST IS A SECOND TRUTH.
func evidenceSetNames() map[string][]string {
	return map[string][]string{
		"ip": {
			"blacklist_manual_ipv4", "blacklist_ipv4",
			"http_bot_suspect", "http_bot_pending", "http_bot_allow",
			"http_bot_grey", "http_bot_ban", "http_bot_emergency",
		},
		"ip6": {
			"blacklist_manual_ipv6", "blacklist_ipv6",
			"http_bot_suspect6", "http_bot_pending6", "http_bot_allow6",
			"http_bot_grey6", "http_bot_ban6", "http_bot_emergency6",
		},
	}
}

// collectEvidenceSetElementsState returns element counts AND the keys that could
// not be observed.
//
// v1.229.11 (OPEN_NFT_PARSER_FAILURE_TRUTH_TAIL): the previous collector returned
// map[string]int via countSetElements, so an exec or decode failure arrived here
// as 0 — indistinguishable from a genuinely empty set, and published downstream
// as a confirmed count. For an enforcement set that reads as proof of no
// protection.
//
//	A FAILED READ IS NOT A COUNT OF ZERO.
//	INSTRUMENT FAILURE IS NOT SUBJECT STATE.
//
// Uses countSetElementsState — the three-valued reader ALREADY in this file
// (countSetElementsStateReal). This applies an existing in-tree pattern; it does
// not introduce a new mechanism.
func collectEvidenceSetElementsState() (counts map[string]int, unknown map[string]bool) {
	counts, unknown = make(map[string]int), make(map[string]bool)
	for family, sets := range evidenceSetNames() {
		for _, name := range sets {
			key := family + ":" + name
			c, _, unk := countSetElementsState(family, name)
			if unk {
				// Record the FAILURE, not a number we never observed.
				unknown[key] = true
				continue
			}
			counts[key] = c
		}
	}
	return counts, unknown
}

// v1.241 (OPEN_NFT_PARSER_FAILURE_TRUTH_TAIL, the two TIER-2 waivers): the
// int-returning countSetElementsReal and its seam countSetElementsFunc were
// REMOVED. Their wrapper went in v1.229.11 and nothing read the seam since: the
// function returned 0 for an exec error and for a decode error. Set counts in
// this package come only from the three-valued countSetElementsState below.
//   A FAILED READ IS NOT A COUNT OF ZERO.

// countSetElementsState is the 3-valued set counter (v1.211
// HEALTH-FALSE-ZERO). It distinguishes a FAILED read (unknown — cannot prove
// state) from a genuinely EMPTY set and from a CONFIRMED-ABSENT set, so a set
// read failure on an enforcement-relevant set degrades the verdict instead of
// rendering a false idle/clean. It mirrors internal/metrics
// evidence_sets.go:countSetElementsJSON's contract WITHOUT importing
// internal/metrics (that would create a package cycle).
//
// Returns (count, exists, unknown):
//
//	count>0, exists=true,  unknown=false → set present with elements
//	count=0, exists=true,  unknown=false → set present, empty (NEUTRAL — idle ok)
//	count=0, exists=false, unknown=false → set confirmed absent (NEUTRAL — idle ok)
//	count=0, exists=false, unknown=true  → read failed (enforcement state UNKNOWN)
//
// countSetElementsStateFunc is the test seam.
var countSetElementsStateFunc = countSetElementsStateReal

func countSetElementsState(family, setName string) (count int, exists bool, unknown bool) {
	return countSetElementsStateFunc(family, setName)
}

func countSetElementsStateReal(family, setName string) (count int, exists bool, unknown bool) {
	table := "nftban"
	out, err := procenv.Command("nft", "-j", "list", "set", family, table, setName).Output()
	if err != nil {
		// Command failure: could be a missing set, but also a timeout/permission/
		// exec error. Mark unknown so callers never treat failure as confirmed empty.
		return 0, false, true
	}

	// Parse JSON: {"nftables": [{"metainfo":...}, {"set": {..., "elem": [...]}}]}
	var result struct {
		Nftables []struct {
			Set *struct {
				Elem []interface{} `json:"elem"`
			} `json:"set,omitempty"`
		} `json:"nftables"`
	}
	if err := json.Unmarshal(out, &result); err != nil {
		return 0, false, true
	}

	for _, obj := range result.Nftables {
		if obj.Set != nil {
			return len(obj.Set.Elem), true, false
		}
	}
	// Valid JSON, no set object for this name → confirmed absent (NEUTRAL).
	return 0, false, false
}

// markEnforcementUnknown records that a set read FAILED for an enforcement-relevant
// module (v1.211 HEALTH-FALSE-ZERO). The verdict MUST NOT render idle/enforcing as
// if the set were empty, so the module's Effective axis is left UNSET (omitted from
// the frozen M81-6 JSON via omitempty — never the false-idle "idle" token) and a
// SeverityWarn finding is appended. The finding is the schema-safe surface that
// makes the degraded state visible in `--json` (result.Findings) and the human
// verdict, the same mechanism used for CodeLoginMonNoInput (see the ModuleHealth
// note in types.go). This avoids extending the frozen ModuleHealth JSON schema.
func markEnforcementUnknown(h *ModuleHealth, module string) {
	h.Effective = "" // never false-idle / false-enforcing on a failed read
	moduleFindings = append(moduleFindings, Finding{
		Code:      CodeModuleDegraded,
		Severity:  SeverityWarn,
		Component: "module",
		Message:   module + ": set read failed — enforcement state unknown (kernel set query failed; cannot confirm enforcing vs empty)",
	})
}
