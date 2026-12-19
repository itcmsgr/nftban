// =============================================================================
// NFTBan v1.241 - status: input/forward only protect at their hook with policy drop
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="base_chain_policy_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-13"
// meta:description="STATUS-PROTECTED-IGNORES-FORWARD (v1.241 N-5): the validator only checked that the nftban input/forward chains EXIST, so a forward chain at policy accept (or a chain that is not hooked) left the status PROTECTED. Now each present input/forward chain must be a base chain at its own hook with policy drop; otherwise VAL-CHAIN-005. v1.241 BOOT-RULESET-LOAD-FAILURE (doc 21 §6, owner GO 2026-12-14) regraded it critical with the family DOWN (an unenforced input/forward chain is not partial protection). Arms: both drop -> PROTECTED, no VAL-CHAIN-005; forward policy accept -> DOWN + critical VAL-CHAIN-005 naming forward; input not hooked -> DOWN + critical VAL-CHAIN-005 naming input; output at policy accept stays allowed."
// meta:input="helperChainObjects variants -> validateFamily"
// meta:output="t.Errorf on a wrong status or finding"
// meta:depends="testing"
// meta:inventory.files="internal/validator/validator.go,internal/validator/nftjson.go,internal/validator/types.go"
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

// withChainAttrs replaces the base chain <name> of helperChainObjects() with the given hook/policy.
func withChainAttrs(objs []NftObject, name, hook, policy string) []NftObject {
	out := make([]NftObject, 0, len(objs))
	for _, o := range objs {
		if o.Chain != nil && o.Chain.Family == "ip" && o.Chain.Table == "nftban" && o.Chain.Name == name {
			c := *o.Chain
			c.Hook, c.Policy = hook, policy
			if hook == "" {
				c.Type = ""
			}
			o = NftObject{Chain: &c}
		}
		out = append(out, o)
	}
	return out
}

func TestBaseChainMustBeHookedPolicyDrop(t *testing.T) {
	tests := []struct {
		name       string
		objects    []NftObject
		wantStatus Status
		wantIn     string // substring of the VAL-CHAIN-005 message; "" = no such finding
	}{
		{"input+forward policy drop -> PROTECTED", helperChainObjects(), StatusProtected, ""},
		{"forward policy accept -> DOWN", withChainAttrs(helperChainObjects(), "forward", "forward", "accept"), StatusDown, "Chain forward does not protect: hook=forward policy=accept"},
		{"input not hooked -> DOWN", withChainAttrs(helperChainObjects(), "input", "", ""), StatusDown, "Chain input does not protect: hook=unset policy=unset"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			defer setupTestConfig(t, map[string]string{})()
			doc := ParseRuleset(&NftRuleset{Nftables: tt.objects})
			result := &ValidationResult{Findings: make([]Finding, 0)}
			fr := validateFamily(doc, "ip", result)
			if fr.Status != tt.wantStatus {
				t.Errorf("status = %s, want %s", fr.Status, tt.wantStatus)
			}
			var got []Finding
			for _, f := range result.Findings {
				if f.Code == CodeBaseChainNotDrop {
					got = append(got, f)
				}
			}
			if tt.wantIn == "" {
				if len(got) != 0 {
					t.Errorf("unexpected VAL-CHAIN-005: %+v", got)
				}
				return
			}
			if len(got) != 1 || got[0].Severity != SeverityCritical || !strings.Contains(got[0].Message, tt.wantIn) {
				t.Errorf("VAL-CHAIN-005 = %+v, want one critical containing %q", got, tt.wantIn)
			}
		})
	}
}
