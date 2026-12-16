// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="banenforce_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1006: the shared ban-enforcement decision. Reachable enforcing reference -> enforced; set unreferenced -> recorded_not_enforced; read error and unparsable ruleset -> verification_failed (fails closed); IPv6 is evaluated in the ip6 family; Evaluate reads through the replaceable reader. In-memory nft JSON fixtures only, no kernel."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package banenforce

import (
	"errors"
	"strings"
	"testing"
)

func fixture(family, set string, hooked bool) string {
	hook := ""
	if hooked {
		hook = `,"type":"filter","hook":"input","prio":0,"policy":"accept"`
	}
	return `{"nftables":[
 {"chain":{"family":"` + family + `","table":"nftban","name":"input"` + hook + `}},
 {"rule":{"family":"` + family + `","table":"nftban","chain":"input","expr":[
   {"match":{"op":"==","left":{"payload":{"protocol":"ip","field":"saddr"}},"right":"@` + set + `"}},
   {"drop":null}]}}
]}`
}

func TestClassify(t *testing.T) {
	cases := []struct {
		name    string
		json    string
		readErr error
		set     string
		ipv4    bool
		want    Class
	}{
		{"enforced v4", fixture("ip", "blacklist_manual_ipv4", true), nil, "blacklist_manual_ipv4", true, Enforced},
		{"enforced v6", fixture("ip6", "blacklist_manual_ipv6", true), nil, "blacklist_manual_ipv6", false, Enforced},
		{"v6 set looked up in ip6, not ip", fixture("ip", "blacklist_manual_ipv6", true), nil, "blacklist_manual_ipv6", false, RecordedNotEnforced},
		{"chain not hooked", fixture("ip", "blacklist_manual_ipv4", false), nil, "blacklist_manual_ipv4", true, RecordedNotEnforced},
		{"other set referenced", fixture("ip", "blacklist_ipv4", true), nil, "blacklist_manual_ipv4", true, RecordedNotEnforced},
		{"read error", "", errors.New("exit status 1"), "blacklist_manual_ipv4", true, VerificationFailed},
		{"unparsable", "not json", nil, "blacklist_manual_ipv4", true, VerificationFailed},
	}
	for _, c := range cases {
		got, detail := Classify([]byte(c.json), c.readErr, c.set, c.ipv4)
		if got != c.want {
			t.Errorf("%s: class=%s want %s (detail %q)", c.name, got, c.want, detail)
		}
		if detail == "" {
			t.Errorf("%s: empty detail", c.name)
		}
	}
	if _, d := Classify(nil, errors.New("exit status 1"), "blacklist_manual_ipv4", true); !strings.Contains(d, "cannot read the nftables ruleset") {
		t.Errorf("read error detail: %q", d)
	}
}

func TestEvaluateUsesReader(t *testing.T) {
	saved := readRuleset
	t.Cleanup(func() { readRuleset = saved })
	readRuleset = func() ([]byte, error) { return []byte(fixture("ip", "blacklist_ipv4", true)), nil }
	if got, _ := Evaluate("blacklist_ipv4", true); got != Enforced {
		t.Fatalf("Evaluate: %s", got)
	}
	readRuleset = func() ([]byte, error) { return nil, errors.New("permission denied") }
	if got, _ := Evaluate("blacklist_ipv4", true); got != VerificationFailed {
		t.Fatalf("Evaluate with read error: %s", got)
	}
}
