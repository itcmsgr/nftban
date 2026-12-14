// =============================================================================
// NFTBan v1.241 - sync infrastructure check
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="infrastructure_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="BOOT-RULESET-LOAD-FAILURE stage b: syncInfrastructureOf answers READY only for present tables with enforcing input/forward in both families; hookless / one family absent / forward accept = MISSING; E1 = EMERGENCY. In-memory fixtures."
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

func bothFamilies(objs []NftObject) []NftObject {
	out := append([]NftObject{}, objs...)
	for _, o := range objs {
		switch {
		case o.Table != nil:
			t := *o.Table
			t.Family = "ip6"
			out = append(out, NftObject{Table: &t})
		case o.Chain != nil:
			c := *o.Chain
			c.Family = "ip6"
			out = append(out, NftObject{Chain: &c})
		}
	}
	return out
}

func TestSyncInfrastructureOf(t *testing.T) {
	tests := []struct {
		name   string
		objs   []NftObject
		want   InfraState
		detail string
	}{
		{"canonical both families", bothFamilies(helperChainObjects()), InfraReady, ""},
		{"hookless (tables + sets, no chains)", hooklessObjects(), InfraMissing, "Required base chain missing: input"},
		{"ip6 table absent", helperChainObjects(), InfraMissing, "ip6 nftban table absent"},
		{"forward policy accept", bothFamilies(withChainAttrs(helperChainObjects(), "forward", "forward", "accept")), InfraMissing, "Chain forward does not protect"},
		{"emergency ruleset", append(emergencyFamily("ip", "drop", "drop", true), emergencyFamily("ip6", "drop", "drop", true)...), InfraEmergency, "emergency"},
		{"nothing at all", nil, InfraMissing, "ip nftban table absent; ip6 nftban table absent"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, detail := syncInfrastructureOf(ParseRuleset(&NftRuleset{Nftables: tt.objs}))
			if got != tt.want || !strings.Contains(detail, tt.detail) {
				t.Errorf("state=%s detail=%q, want %s containing %q", got, detail, tt.want, tt.detail)
			}
		})
	}
	if InfraMissing.String() != "INFRASTRUCTURE_MISSING" || InfraUninspectable.String() != "INFRASTRUCTURE_UNINSPECTABLE" {
		t.Errorf("reason strings changed")
	}
}
