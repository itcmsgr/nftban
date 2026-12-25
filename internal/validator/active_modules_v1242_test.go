// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package validator

// v1.242 BUG-HEALTH-PROTECTION-SEMANTICS-IDLE-VERDICT: a host whose only working protection is
// feeds or PortScan was called IDLE, and a DDoS drop counter counted without its chains. In-memory
// unit tests: the feed authority and the kernel set reads are seams, no host nft.

import (
	"encoding/json"
	"testing"
	"time"
)

const (
	ruleFeed4   = `{"rule":{"family":"ip","table":"nftban","chain":"input","expr":[{"match":{"op":"==","left":{"payload":{"protocol":"ip","field":"saddr"}},"right":"@blacklist_ipv4"}},{"counter":"input_blacklist_drop"},{"drop":null}]}}`
	ruleFeed4Go = `{"rule":{"family":"ip","table":"nftban","chain":"input","expr":[{"match":{"op":"==","left":{"payload":{"protocol":"ip","field":"saddr"}},"right":"@blacklist_ipv4"}},{"accept":null}]}}`
	ruleScan    = `{"rule":{"family":"ip","table":"nftban","chain":"input","expr":[{"jump":{"target":"portscan_detection"}}]}}`
	chainScan   = `{"chain":{"family":"ip","table":"nftban","name":"portscan_detection"}}`
	loggedSyn   = `{"counter":{"family":"ip","table":"nftban","name":"portscan_syn_logged","packets":7}}`
	quietSyn    = `{"counter":{"family":"ip","table":"nftban","name":"portscan_syn_logged","packets":0}}`
	feedDrops   = `{"counter":{"family":"ip","table":"nftban","name":"input_blacklist_drop","packets":900}}`
)

func activeDoc(t *testing.T, objects ...string) *RulesetDocument {
	t.Helper()
	s := `{"nftables":[{"table":{"family":"ip","name":"nftban"}},{"chain":{"family":"ip","table":"nftban","name":"input"}}`
	for _, o := range objects {
		s += "," + o
	}
	var raw NftRuleset
	if err := json.Unmarshal([]byte(s+"]}"), &raw); err != nil {
		t.Fatal(err)
	}
	return ParseRuleset(&raw)
}

func activeStatus(m ModuleHealthMap) Status {
	return evaluateOverallStatus(&ValidationResult{Families: []FamilyResult{{Status: StatusProtected}}, Modules: m})
}

func TestActiveFeedsAreNotIdle(t *testing.T) {
	const full = `{"master":true,"enforced":["tor_exits"],"kernel":{"v4":{"stored":1000,"loaded":1000},"v6":{"stored":0,"loaded":0}}}`
	for _, c := range []struct {
		name string
		auth string
		doc  []string
		want Status
	}{
		{"stored entries in the kernel, dropped by the input chain", full, []string{ruleFeed4}, StatusProtected},
		{"no rule uses the set, the drop counter is high", full, []string{feedDrops}, StatusIdle},
		{"the rule does not drop", full, []string{ruleFeed4Go}, StatusIdle},
		{"kernel numbers not known", `{"master":true,"enforced":["tor_exits"]}`, []string{ruleFeed4, feedDrops}, StatusIdle},
		{"country ranges only", `{"master":true,"enforced":["tor_exits"],"kernel":{"v4":{"stored":1000,"loaded":0}}}`, []string{ruleFeed4, feedDrops}, StatusIdle},
		{"master switch off", `{"master":false,"enforced":[],"kernel":{"v4":{"stored":0,"loaded":0}}}`, []string{ruleFeed4, feedDrops}, StatusIdle},
		{"IPv6 entries stored, not loaded", `{"master":true,"enforced":["tor_exits"],"kernel":{"v4":{"stored":1000,"loaded":1000},"v6":{"stored":40,"loaded":0}}}`, []string{ruleFeed4}, StatusIdle},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Cleanup(setupTestConfig(t, map[string]string{
				"conf.d/feeds.conf":       feedsConfWithTorExits,
				"nftban.conf.local":       "FEED_TOR_EXITS_ENABLED=\"true\"\n",
				"conf.d/geoban/main.conf": `GEOBAN_ENABLED="false"`,
			}))
			tmp := t.TempDir()
			t.Cleanup(withDataDir(t, tmp))
			writeFeedFile(t, tmp, "tor_exits.txt", time.Hour)
			oldA, oldS := feedsAuthorityFunc, countSetElementsStateFunc
			t.Cleanup(func() { feedsAuthorityFunc, countSetElementsStateFunc = oldA, oldS })
			feedsAuthorityFunc = func() feedsAuthority { return parseFeedsAuthority([]byte(c.auth)) }
			countSetElementsStateFunc = func(_, name string) (int, bool, bool) {
				if name == "blacklist_ipv4" {
					return 500, true, false
				}
				return 0, true, false
			}
			moduleFindings = nil
			bh := evaluateBlacklist(activeDoc(t, c.doc...))
			if got := activeStatus(ModuleHealthMap{Blacklist: bh}); got != c.want {
				t.Fatalf("status = %s, want %s", got, c.want)
			}
			if j, _ := json.Marshal(bh.Feeds); string(j) != `{"state":"`+bh.Feeds.State+`"}` {
				t.Fatalf("the frozen JSON changed: %s", j)
			}
		})
	}
}

func TestActivePortscanIsNotIdle(t *testing.T) {
	for _, c := range []struct {
		name, enabled, mode string
		doc                 []string
		want                Status
	}{
		{"logged SYNs", "true", "classic", []string{chainScan, ruleScan, loggedSyn}, StatusProtected},
		{"no SYN yet", "true", "classic", []string{chainScan, ruleScan, quietSyn}, StatusIdle},
		{"counter without a jump to the chain", "true", "classic", []string{chainScan, loggedSyn}, StatusIdle},
		{"switched off", "false", "classic", []string{chainScan, ruleScan, loggedSyn}, StatusIdle},
		{"suricata mode has no kernel evidence", "true", "suricata", nil, StatusIdle},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Cleanup(setupTestConfig(t, map[string]string{
				"conf.d/portscan/main.conf": "PORTSCAN_ENABLED=\"" + c.enabled + "\"\nPORTSCAN_MODE=\"" + c.mode + "\"",
			}))
			if got := activeStatus(ModuleHealthMap{Portscan: evaluatePortscan(activeDoc(t, c.doc...))}); got != c.want {
				t.Fatalf("status = %s, want %s", got, c.want)
			}
		})
	}
}

// A drop counter alone never proves protection.
func TestDDoSCounterAloneIsNotProtection(t *testing.T) {
	for st, want := range map[StructuralState]Status{
		StructuralPresent: StatusProtected, StructuralUnknown: StatusIdle, StructuralMissing: StatusIdle,
	} {
		h := &ModuleHealth{Config: ConfigEnabled, Structural: st, Effective: EffectiveEnforcing}
		if got := activeStatus(ModuleHealthMap{DDoS: h}); got != want {
			t.Errorf("structural %s: status = %s, want %s", st, got, want)
		}
	}
}
