// =============================================================================
// NFTBan v1.241 - base-chain integrity, set references, emergency ruleset grading
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="base_integrity_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="BOOT-RULESET-LOAD-FAILURE stage a: the hookless state (tables + sets, no base chains) grades DOWN through explicit critical base-chain findings; unhooked / not-drop input or forward = family DOWN; wrong priority = DEGRADED; a missing set reference = DEGRADED (log-prefix strings are not references); E1 = EMERGENCY only when verified in both families (exit 1); marker without a verified E1 = DOWN; uninspectable = UNKNOWN (exit 2). In-memory fixtures, no kernel access."
// meta:input="in-memory NftObject fixtures"
// meta:output="t.Error on mismatch"
// meta:depends="testing"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"strings"
	"testing"
)

func findingsWith(result *ValidationResult, code string) []Finding {
	var out []Finding
	for _, f := range result.Findings {
		if f.Code == code {
			out = append(out, f)
		}
	}
	return out
}

// hooklessObjects is the shape the daemon's auto-sync used to create: tables and sets, no chains.
func hooklessObjects() []NftObject {
	objs := []NftObject{
		{Table: &NftTable{Family: "ip", Name: "nftban"}},
		{Table: &NftTable{Family: "ip6", Name: "nftban"}},
	}
	for _, s := range RequiredSetsIPv4 {
		objs = append(objs, NftObject{Set: &NftSet{Family: "ip", Table: "nftban", Name: s}})
	}
	for _, s := range RequiredSetsIPv6 {
		objs = append(objs, NftObject{Set: &NftSet{Family: "ip6", Table: "nftban", Name: s}})
	}
	return objs
}

func setRefRule(family, chain, set, comment string) NftObject {
	return NftObject{Rule: &NftRule{Family: family, Table: "nftban", Chain: chain, Comment: comment,
		Expr: []interface{}{map[string]interface{}{"match": map[string]interface{}{
			"op": "==", "left": map[string]interface{}{"payload": map[string]interface{}{"protocol": "tcp", "field": "dport"}},
			"right": "@" + set}}, map[string]interface{}{"accept": nil}}}}
}

// emergencyFamily renders the E1 shape for one family (the contract of doc 21 §3).
func emergencyFamily(family string, inputPolicy, forwardPolicy string, withWhitelistRef bool) []NftObject {
	wl := emergencyWhitelistSet(family)
	objs := []NftObject{
		{Table: &NftTable{Family: family, Name: "nftban"}},
		{Chain: &NftChain{Family: family, Table: "nftban", Name: "input", Type: "filter", Hook: "input", Policy: inputPolicy}},
		{Chain: &NftChain{Family: family, Table: "nftban", Name: "forward", Type: "filter", Hook: "forward", Policy: forwardPolicy}},
		{Chain: &NftChain{Family: family, Table: "nftban", Name: "output", Type: "filter", Hook: "output", Policy: "accept"}},
		{Set: &NftSet{Family: family, Table: "nftban", Name: "ssh_ports"}},
		{Set: &NftSet{Family: family, Table: "nftban", Name: wl}},
		{Rule: &NftRule{Family: family, Table: "nftban", Chain: "input", Comment: EmergencyMarker}},
		setRefRule(family, "input", "ssh_ports", ""),
	}
	if withWhitelistRef {
		objs = append(objs, setRefRule(family, "input", wl, ""))
	}
	return objs
}

func gradeAll(objs []NftObject) *ValidationResult {
	doc := ParseRuleset(&NftRuleset{Nftables: objs})
	result := &ValidationResult{Findings: make([]Finding, 0)}
	active, marked := evaluateEmergency(doc, result)
	if marked {
		result.Families = []FamilyResult{emergencyFamilyResult(doc, "ip", active), emergencyFamilyResult(doc, "ip6", active)}
		if active {
			result.Status = StatusEmergency
		}
	} else {
		result.Families = []FamilyResult{validateFamily(doc, "ip", result), validateFamily(doc, "ip6", result)}
	}
	result.Status = evaluateOverallStatus(result)
	return result
}

func TestHooklessStateIsDownExplicitly(t *testing.T) {
	defer setupTestConfig(t, map[string]string{})()
	result := gradeAll(hooklessObjects())
	if result.Status != StatusDown {
		t.Fatalf("hookless status = %s, want down", result.Status)
	}
	var critInputForward int
	for _, f := range findingsWith(result, CodeChainMissing) {
		if f.Severity == SeverityCritical && (strings.HasSuffix(f.Message, ": input") || strings.HasSuffix(f.Message, ": forward")) {
			critInputForward++
		}
		if strings.HasSuffix(f.Message, ": output") && f.Severity != SeverityError {
			t.Errorf("missing output chain should stay an error, got %s", f.Severity)
		}
	}
	if critInputForward != 4 { // input + forward, both families
		t.Errorf("critical VAL-CHAIN-001 for input/forward = %d, want 4: %+v", critInputForward, result.Findings)
	}
	for _, fr := range result.Families {
		if fr.Status != StatusDown {
			t.Errorf("family %s = %s, want down", fr.Family, fr.Status)
		}
	}
}

func TestBaseChainHookPolicyIsCritical(t *testing.T) {
	tests := []struct {
		name, chain, hook, policy string
		wantIn                    string
	}{
		{"forward policy accept", "forward", "forward", "accept", "Chain forward does not protect: hook=forward policy=accept"},
		{"input not hooked", "input", "", "", "Chain input does not protect: hook=unset policy=unset"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			defer setupTestConfig(t, map[string]string{})()
			doc := ParseRuleset(&NftRuleset{Nftables: withChainAttrs(helperChainObjects(), tt.chain, tt.hook, tt.policy)})
			result := &ValidationResult{Findings: make([]Finding, 0)}
			fr := validateFamily(doc, "ip", result)
			if fr.Status != StatusDown {
				t.Errorf("family status = %s, want down", fr.Status)
			}
			got := findingsWith(result, CodeBaseChainNotDrop)
			if len(got) != 1 || got[0].Severity != SeverityCritical || !strings.Contains(got[0].Message, tt.wantIn) {
				t.Errorf("VAL-CHAIN-005 = %+v, want one critical containing %q", got, tt.wantIn)
			}
		})
	}
}

func TestBaseChainPriorityIsDegraded(t *testing.T) {
	defer setupTestConfig(t, map[string]string{})()
	objs := helperChainObjects()
	for i := range objs {
		if c := objs[i].Chain; c != nil && c.Name == "input" {
			cc := *c
			cc.Priority = 10
			objs[i] = NftObject{Chain: &cc}
		}
	}
	doc := ParseRuleset(&NftRuleset{Nftables: objs})
	result := &ValidationResult{Findings: make([]Finding, 0)}
	fr := validateFamily(doc, "ip", result)
	got := findingsWith(result, CodeBaseChainPriority)
	if len(got) != 1 || got[0].Severity != SeverityError || !strings.Contains(got[0].Message, "priority=10") {
		t.Errorf("VAL-CHAIN-006 = %+v", got)
	}
	if fr.Status != StatusDegraded {
		t.Errorf("family status = %s, want degraded", fr.Status)
	}
	// Negative arm: the canonical priority 0 raises nothing.
	result2 := &ValidationResult{Findings: make([]Finding, 0)}
	validateFamily(ParseRuleset(&NftRuleset{Nftables: helperChainObjects()}), "ip", result2)
	if len(findingsWith(result2, CodeBaseChainPriority)) != 0 {
		t.Errorf("priority 0 must not be reported")
	}
}

func TestSetReferenceMustResolve(t *testing.T) {
	defer setupTestConfig(t, map[string]string{})()
	objs := append(helperChainObjects(), setRefRule("ip", "input", "ghost_set", ""))
	// A log prefix that starts with @ is not a set reference.
	objs = append(objs, NftObject{Rule: &NftRule{Family: "ip", Table: "nftban", Chain: "input",
		Expr: []interface{}{map[string]interface{}{"log": map[string]interface{}{"prefix": "@nftban "}}}}})
	doc := ParseRuleset(&NftRuleset{Nftables: objs})
	result := &ValidationResult{Findings: make([]Finding, 0)}
	fr := validateFamily(doc, "ip", result)
	got := findingsWith(result, CodeSetRefMissing)
	if len(got) != 1 || !strings.Contains(got[0].Message, "@ghost_set") {
		t.Errorf("VAL-SET-002 = %+v, want one for @ghost_set only", got)
	}
	if fr.Status != StatusDegraded {
		t.Errorf("family status = %s, want degraded", fr.Status)
	}
	// Negative arm: a reference to an existing set is not reported.
	result2 := &ValidationResult{Findings: make([]Finding, 0)}
	validateFamily(ParseRuleset(&NftRuleset{Nftables: append(helperChainObjects(), setRefRule("ip", "input", "ssh_ports", ""))}), "ip", result2)
	if n := len(findingsWith(result2, CodeSetRefMissing)); n != 0 {
		t.Errorf("existing set reported %d times", n)
	}
}

func TestEmergencyOnlyWhenVerifiedInBothFamilies(t *testing.T) {
	tests := []struct {
		name       string
		objs       []NftObject
		wantStatus Status
		wantExit   int
		wantCode   string
	}{
		{"E1 verified v4+v6", append(emergencyFamily("ip", "drop", "drop", true), emergencyFamily("ip6", "drop", "drop", true)...), StatusEmergency, 1, CodeEmergencyActive},
		{"E1 only in ip, ip6 absent", emergencyFamily("ip", "drop", "drop", true), StatusDown, 2, CodeEmergencyInvalid},
		{"E1 forward accept", append(emergencyFamily("ip", "drop", "accept", true), emergencyFamily("ip6", "drop", "drop", true)...), StatusDown, 2, CodeEmergencyInvalid},
		{"E1 input accept", append(emergencyFamily("ip", "accept", "drop", true), emergencyFamily("ip6", "drop", "drop", true)...), StatusDown, 2, CodeEmergencyInvalid},
		{"E1 whitelist not admitted", append(emergencyFamily("ip", "drop", "drop", true), emergencyFamily("ip6", "drop", "drop", false)...), StatusDown, 2, CodeEmergencyInvalid},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			defer setupTestConfig(t, map[string]string{})()
			result := gradeAll(tt.objs)
			if result.Status != tt.wantStatus || result.ExitCode() != tt.wantExit {
				t.Errorf("status = %s exit %d, want %s exit %d: %+v", result.Status, result.ExitCode(), tt.wantStatus, tt.wantExit, result.Findings)
			}
			if len(findingsWith(result, tt.wantCode)) != 1 {
				t.Errorf("want one %s, findings %+v", tt.wantCode, result.Findings)
			}
		})
	}
	// Negative arm: the normal schema carries no marker and is never EMERGENCY.
	defer setupTestConfig(t, map[string]string{})()
	result := &ValidationResult{Findings: make([]Finding, 0)}
	if active, marked := evaluateEmergency(ParseRuleset(&NftRuleset{Nftables: helperChainObjects()}), result); active || marked {
		t.Errorf("normal schema read as emergency: active=%v marked=%v", active, marked)
	}
}

func TestUnknownIsNotDown(t *testing.T) {
	r := &ValidationResult{Status: StatusUnknown, Findings: []Finding{{Code: CodeNftFailed, Severity: SeverityCritical}}}
	if got := evaluateOverallStatus(r); got != StatusUnknown {
		t.Errorf("evaluateOverallStatus = %s, want unknown", got)
	}
	if r.StatusString() != "UNKNOWN" || r.ExitCode() != 2 {
		t.Errorf("UNKNOWN label/exit = %s/%d", r.StatusString(), r.ExitCode())
	}
	e := &ValidationResult{Status: StatusEmergency}
	if e.StatusString() != "EMERGENCY" || e.ExitCode() != 1 {
		t.Errorf("EMERGENCY label/exit = %s/%d", e.StatusString(), e.ExitCode())
	}
}
