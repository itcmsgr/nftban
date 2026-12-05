// =============================================================================
// NFTBan v1.240 - empty helper chain of a DISABLED module is not DEGRADED
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="empty_helper_chain_disabled_module_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="BUG-MODULE-DISABLE-LEAVES-EMPTY-HELPER-CHAINS-STATUS-DEGRADED: `nftban portscan disable` / `nftban ddos disable` flush their helper chains and keep them; the validator reported VAL-CHAIN-004 (error) and status DEGRADED:D-CHAIN although the module is off. Owner 2026-11-24: distinguish an empty chain of an inactive module from one that should protect. Table: module switched off (module main.conf, main.conf.local or central nftban.conf.local) -> INFO finding, family PROTECTED; module switched on, or switch absent/unrecognised -> VAL-CHAIN-004 error, DEGRADED (unchanged)."
// meta:input="setupTestConfig (temp ConfigDir) + helperChainObjects → validateFamily"
// meta:output="t.Errorf on a wrong status or severity"
// meta:depends="testing"
// meta:inventory.files="internal/validator/validator.go,internal/validator/module_health.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="conf.d/ddos/main.conf,conf.d/portscan/main.conf,nftban.conf.local"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"strings"
	"testing"
)

func TestEmptyHelperChainOfDisabledModule(t *testing.T) {
	// The 2026-11-17 lab2/lab4 shape after portscan + ddos disable: four empty chains.
	afterDisable := helperChainObjects(
		withRulesInChain("portscan_detection", 0),
		withRulesInChain("ddos_protection", 0),
		withRulesInChain("ddos_prefix", 0),
		withRulesInChain("ddos_sanity", 0),
	)
	cases := []struct {
		name       string
		files      map[string]string
		wantStatus Status
		wantSev    Severity
	}{
		{"both modules off in main.conf", map[string]string{
			"conf.d/ddos/main.conf":     `DDOS_ENABLED="false"`,
			"conf.d/portscan/main.conf": `PORTSCAN_ENABLED="false"`,
		}, StatusProtected, SeverityInfo},
		{"off via main.conf.local over shipped true", map[string]string{
			"conf.d/ddos/main.conf":           `DDOS_ENABLED="true"`,
			"conf.d/ddos/main.conf.local":     `DDOS_ENABLED="false"`,
			"conf.d/portscan/main.conf":       `PORTSCAN_ENABLED="true"`,
			"conf.d/portscan/main.conf.local": `PORTSCAN_ENABLED="no"`,
		}, StatusProtected, SeverityInfo},
		{"off via central nftban.conf.local", map[string]string{
			"conf.d/ddos/main.conf":     `DDOS_ENABLED="true"`,
			"conf.d/portscan/main.conf": `PORTSCAN_ENABLED="true"`,
			"nftban.conf.local":         "DDOS_ENABLED=\"false\"\nPORTSCAN_ENABLED=\"false\"\n",
		}, StatusProtected, SeverityInfo},
		{"modules on: empty chains defeat protection", map[string]string{
			"conf.d/ddos/main.conf":     `DDOS_ENABLED="true"`,
			"conf.d/portscan/main.conf": `PORTSCAN_ENABLED="true"`,
		}, StatusDegraded, SeverityError},
		{"switch absent: state unknown, keep DEGRADED", map[string]string{}, StatusDegraded, SeverityError},
		{"unrecognised value: keep DEGRADED", map[string]string{
			"conf.d/ddos/main.conf":     `DDOS_ENABLED="maybe"`,
			"conf.d/portscan/main.conf": `PORTSCAN_ENABLED="maybe"`,
		}, StatusDegraded, SeverityError},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			defer setupTestConfig(t, c.files)()
			result := &ValidationResult{Findings: make([]Finding, 0)}
			fr := validateFamily(ParseRuleset(&NftRuleset{Nftables: afterDisable}), "ip", result)
			if fr.Status != c.wantStatus {
				t.Errorf("status = %s, want %s", fr.Status, c.wantStatus)
			}
			n := 0
			for _, f := range result.Findings {
				if f.Code != CodeChainEmpty {
					continue
				}
				n++
				if f.Severity != c.wantSev {
					t.Errorf("%s severity = %s, want %s", f.Message, f.Severity, c.wantSev)
				}
			}
			if n != 4 {
				t.Errorf("VAL-CHAIN-004 findings = %d, want 4 (one per empty chain, always reported)", n)
			}
		})
	}
}

// One module off, the other on: only the enabled module's empty chain degrades.
func TestEmptyHelperChainMixedModules(t *testing.T) {
	defer setupTestConfig(t, map[string]string{
		"conf.d/ddos/main.conf":     `DDOS_ENABLED="false"`,
		"conf.d/portscan/main.conf": `PORTSCAN_ENABLED="true"`,
	})()
	objs := helperChainObjects(
		withRulesInChain("portscan_detection", 0),
		withRulesInChain("ddos_protection", 0),
	)
	result := &ValidationResult{Findings: make([]Finding, 0)}
	fr := validateFamily(ParseRuleset(&NftRuleset{Nftables: objs}), "ip", result)
	if fr.Status != StatusDegraded {
		t.Fatalf("status = %s, want DEGRADED (portscan on, chain empty)", fr.Status)
	}
	for _, f := range result.Findings {
		if f.Code != CodeChainEmpty {
			continue
		}
		want := SeverityInfo
		if strings.Contains(f.Message, "portscan_detection") {
			want = SeverityError
		}
		if f.Severity != want {
			t.Errorf("%q severity = %s, want %s", f.Message, f.Severity, want)
		}
	}
}

