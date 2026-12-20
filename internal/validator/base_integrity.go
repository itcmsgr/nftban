// =============================================================================
// NFTBan v1.241 - Base-chain integrity, set references and the emergency ruleset
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="base_integrity"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="v1.241 BOOT-RULESET-LOAD-FAILURE stage a: the one validator grades the hookless state explicitly (input/forward missing, unhooked or not policy drop = critical, family DOWN), checks base-chain type/priority, resolves every rule's set reference, and recognises the emergency ruleset E1 (marker rule comment nftban:emergency) only when it is installed AND verified in both families. Read-only."
// meta:inventory.files="internal/validator/base_integrity.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
//
// CRITICAL: ZERO-SIDE-EFFECT, like the rest of the validator.
// =============================================================================
package validator

import (
	"sort"
	"strconv"
	"strings"
)

// EmergencyMarker is the rule comment that identifies the emergency ruleset (E1). It is
// rendered by the boot-projection authority (lib/boot_projection.sh) into the input chain
// of both families. The marker alone proves nothing: E1 counts only when verified below.
const EmergencyMarker = "nftban:emergency"

// protectingBaseChains are the base chains whose absence or wrong hook/policy leaves the
// family without inbound or forwarded-traffic enforcement.
var protectingBaseChains = []string{"input", "forward"}

// baseChainPriority is the priority the canonical schema renders for every base chain
// (install/nftables/nftables.conf.tpl: "type filter hook <h> priority 0").
const baseChainPriority = 0

func isProtectingBaseChain(name string) bool {
	return name == "input" || name == "forward"
}

// checkBaseChainIntegrity grades the base chains of a present table. enforces is false when
// a protecting chain is missing, not hooked at its own hook, or not policy drop: the
// family does not enforce, so the caller grades it DOWN. degraded is true when a chain
// enforces but is not the canonical type/priority (or output is not hooked). Missing chains are reported by
// validateChains (VAL-CHAIN-001, critical for input/forward); this adds VAL-CHAIN-005
// (critical) and VAL-CHAIN-006 (error) for present chains.
func checkBaseChainIntegrity(doc *RulesetDocument, family string, result *ValidationResult) (enforces, degraded bool) {
	enforces = true
	for _, name := range RequiredBaseChains {
		c := doc.GetChain(family, "nftban", name)
		if c == nil {
			if isProtectingBaseChain(name) {
				enforces = false
			}
			continue
		}
		hookOK := c.Hook == name
		policyOK := !isProtectingBaseChain(name) || c.Policy == "drop"
		if !hookOK || !policyOK {
			sev := SeverityError
			want := "hook " + name
			degraded = true
			if isProtectingBaseChain(name) {
				sev = SeverityCritical
				enforces = false
				want += ", policy drop"
			}
			result.Findings = append(result.Findings, Finding{
				Code:        CodeBaseChainNotDrop,
				Severity:    sev,
				Component:   "chain",
				Family:      family,
				Message:     "Chain " + name + " does not protect: hook=" + orUnset(c.Hook) + " policy=" + orUnset(c.Policy) + " (expected " + want + ")",
				Remediation: "Run: nftban firewall rebuild",
			})
			continue
		}
		if c.Type != "filter" || c.Priority != baseChainPriority {
			degraded = true
			result.Findings = append(result.Findings, Finding{
				Code:        CodeBaseChainPriority,
				Severity:    SeverityError,
				Component:   "chain",
				Family:      family,
				Message:     "Chain " + name + " is type=" + orUnset(c.Type) + " priority=" + strconv.Itoa(c.Priority) + " (expected type filter, priority 0)",
				Remediation: "Run: nftban firewall rebuild",
			})
		}
	}
	return enforces, degraded
}

// ruleSetRefs returns the named sets a rule references (@name): match operands ("right"),
// dynamic set updates ("set") and verdict-map data ("data"). Other strings (log prefixes,
// comments) are never read as references.
func ruleSetRefs(expr []interface{}) []string {
	seen := map[string]bool{}
	var walk func(v interface{}, key string)
	walk = func(v interface{}, key string) {
		switch t := v.(type) {
		case map[string]interface{}:
			for k, child := range t {
				walk(child, k)
			}
		case []interface{}:
			for _, child := range t {
				walk(child, key)
			}
		case string:
			if (key == "right" || key == "set" || key == "data") && strings.HasPrefix(t, "@") && len(t) > 1 {
				seen[t[1:]] = true
			}
		}
	}
	for _, e := range expr {
		walk(e, "")
	}
	out := make([]string, 0, len(seen))
	for s := range seen {
		out = append(out, s)
	}
	sort.Strings(out)
	return out
}

// checkSetReferences reports every set referenced by a rule of the family's nftban table
// that does not exist in that table (VAL-SET-002, error). nft refuses such a rule at load,
// so this only fires for partial or hand-edited states. Returns false when any is missing.
func checkSetReferences(doc *RulesetDocument, family string, result *ValidationResult) bool {
	ok := true
	reported := map[string]bool{}
	for _, chain := range doc.GetChains(family, "nftban") {
		for _, rule := range doc.GetRules(family, "nftban", chain) {
			for _, ref := range ruleSetRefs(rule.Expr) {
				if doc.SetExists(family, "nftban", ref) || reported[ref] {
					continue
				}
				reported[ref] = true
				ok = false
				result.Findings = append(result.Findings, Finding{
					Code:        CodeSetRefMissing,
					Severity:    SeverityError,
					Component:   "set",
					Family:      family,
					Message:     "Chain " + chain + " references set @" + ref + ", which does not exist",
					Remediation: "Run: nftban firewall rebuild",
				})
			}
		}
	}
	return ok
}

// hasEmergencyMarker reports whether the family's input chain carries the E1 marker rule.
func hasEmergencyMarker(doc *RulesetDocument, family string) bool {
	for _, rule := range doc.GetRules(family, "nftban", "input") {
		if strings.Contains(rule.Comment, EmergencyMarker) {
			return true
		}
	}
	return false
}

// emergencyWhitelistSet is the family's whitelist set in E1 (the same names as the schema).
func emergencyWhitelistSet(family string) string {
	if family == "ip6" {
		return "whitelist_ipv6"
	}
	return "whitelist_ipv4"
}

// verifyEmergencyFamily checks that the family holds a working E1: the marker, input and
// forward hooked at policy drop (output hooked), the ssh_ports and whitelist sets present
// AND referenced by an input rule (the approved access contract), and every set reference
// resolved. It returns the reasons it is not verified (empty = verified).
func verifyEmergencyFamily(doc *RulesetDocument, family string) []string {
	var why []string
	if !doc.TableExists(family, "nftban") {
		return []string{family + " nftban table absent"}
	}
	if !hasEmergencyMarker(doc, family) {
		why = append(why, family+" input chain has no "+EmergencyMarker+" marker")
	}
	for _, name := range RequiredBaseChains {
		c := doc.GetChain(family, "nftban", name)
		switch {
		case c == nil:
			why = append(why, family+" chain "+name+" missing")
		case c.Hook != name:
			why = append(why, family+" chain "+name+" not hooked at "+name)
		case isProtectingBaseChain(name) && c.Policy != "drop":
			why = append(why, family+" chain "+name+" policy "+orUnset(c.Policy)+" (expected drop)")
		}
	}
	inputRefs := map[string]bool{}
	for _, rule := range doc.GetRules(family, "nftban", "input") {
		for _, ref := range ruleSetRefs(rule.Expr) {
			inputRefs[ref] = true
		}
	}
	for _, set := range []string{"ssh_ports", emergencyWhitelistSet(family)} {
		if !doc.SetExists(family, "nftban", set) {
			why = append(why, family+" set "+set+" missing")
		} else if !inputRefs[set] {
			why = append(why, family+" input chain does not admit @"+set)
		}
	}
	for _, chain := range doc.GetChains(family, "nftban") {
		for _, rule := range doc.GetRules(family, "nftban", chain) {
			for _, ref := range ruleSetRefs(rule.Expr) {
				if !doc.SetExists(family, "nftban", ref) {
					why = append(why, family+" chain "+chain+" references missing set @"+ref)
				}
			}
		}
	}
	return why
}

// evaluateEmergency decides the emergency verdict for the whole ruleset. It returns
// (active, findings-added): active is true only when E1 is verified in BOTH families
// (U-5). When either family carries the marker but E1 is not verified, it adds a critical
// VAL-EMERGENCY-002 (the caller grades DOWN). With no marker anywhere it does nothing.
func evaluateEmergency(doc *RulesetDocument, result *ValidationResult) (active bool, marked bool) {
	marked = hasEmergencyMarker(doc, "ip") || hasEmergencyMarker(doc, "ip6")
	if !marked {
		return false, false
	}
	var why []string
	for _, family := range []string{"ip", "ip6"} {
		why = append(why, verifyEmergencyFamily(doc, family)...)
	}
	if len(why) == 0 {
		result.Findings = append(result.Findings, Finding{
			Code:        CodeEmergencyActive,
			Severity:    SeverityError,
			Component:   "kernel",
			Message:     "Running on the emergency ruleset: SSH and whitelisted sources only; public services and forwarding are closed; no bans are enforced",
			Remediation: "Run: nftban firewall rebuild",
		})
		return true, true
	}
	result.Findings = append(result.Findings, Finding{
		Code:        CodeEmergencyInvalid,
		Severity:    SeverityCritical,
		Component:   "kernel",
		Message:     "Emergency ruleset marker present but the emergency ruleset is not verified: " + strings.Join(why, "; "),
		Remediation: "Run: nftban firewall rebuild",
	})
	return false, true
}
