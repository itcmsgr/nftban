// =============================================================================
// NFTBan v1.241 - sync infrastructure check (lookup only)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="validator"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="SyncInfrastructure: may a sync write into the nftban tables? Present table + enforcing input/forward base chains in both families + not the emergency ruleset. Read-only (nft -j list ruleset)."
// meta:input="nft -j list ruleset"
// meta:output="InfraState"
// meta:depends="context"
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="CAP_NET_ADMIN (read)"
// =============================================================================
package validator

import (
	"context"
	"strings"
)

// InfraState is the answer of SyncInfrastructure.
type InfraState int

const (
	// InfraReady: tables present, input/forward enforce in both families, not E1.
	InfraReady InfraState = iota
	// InfraMissing: a table is absent or a base chain does not enforce (ABSENT/INVALID).
	InfraMissing
	// InfraEmergency: the emergency ruleset E1 is loaded; syncs must not write into it.
	InfraEmergency
	// InfraUninspectable: the ruleset could not be read (U-1: not the same as absent).
	InfraUninspectable
)

// String returns the refusal reason used in sync responses and logs.
func (s InfraState) String() string {
	switch s {
	case InfraReady:
		return "READY"
	case InfraMissing:
		return "INFRASTRUCTURE_MISSING"
	case InfraEmergency:
		return "EMERGENCY_RULESET_ACTIVE"
	default:
		return "INFRASTRUCTURE_UNINSPECTABLE"
	}
}

// SyncInfrastructure reports whether the canonical nftban infrastructure is in place.
// The detail names what is missing. It never writes.
func SyncInfrastructure(ctx context.Context) (InfraState, string) {
	raw, err := LoadRulesetJSON(ctx)
	if err != nil {
		return InfraUninspectable, err.Error()
	}
	return syncInfrastructureOf(ParseRuleset(raw))
}

func syncInfrastructureOf(doc *RulesetDocument) (InfraState, string) {
	for _, family := range []string{"ip", "ip6"} {
		if hasEmergencyMarker(doc, family) {
			return InfraEmergency, family + " nftban carries the emergency ruleset"
		}
	}
	var missing []string
	for _, family := range []string{"ip", "ip6"} {
		if !doc.TableExists(family, "nftban") {
			missing = append(missing, family+" nftban table absent")
			continue
		}
		scratch := &ValidationResult{}
		if enforces, _ := checkBaseChainIntegrity(doc, family, scratch); !enforces {
			// Absent chains raise no finding here (validateChains reports them); name them.
			for _, name := range protectingBaseChains {
				if doc.GetChain(family, "nftban", name) == nil {
					missing = append(missing, family+": Required base chain missing: "+name)
				}
			}
			for _, f := range scratch.Findings {
				if f.Severity == SeverityCritical {
					missing = append(missing, family+": "+f.Message)
				}
			}
		}
	}
	if len(missing) > 0 {
		return InfraMissing, strings.Join(missing, "; ")
	}
	return InfraReady, ""
}
