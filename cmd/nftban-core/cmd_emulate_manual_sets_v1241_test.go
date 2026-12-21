// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_emulate_manual_sets_v1241_test.go"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1298: nftban-core emulate read whitelist_* and blacklist_* only, so a single-IP ban in blacklist_manual_* (dropped first by the input and forward chains) was reported as allow. Fake `nft list set` output: a detector single-IP ban (element with timeout) and an admin single-IP ban (plain element), IPv4 and IPv6, forward and input -> block naming blacklist_manual_*; the whitelist still wins; an address in no set is still allow. In-memory unit test, reserved documentation IPs, no nft."
package main

import (
	"errors"
	"strings"
	"testing"
)

func withFakeSets(t *testing.T, sets map[string]string) {
	t.Helper()
	old := nftListSet
	nftListSet = func(family, _ string, set string) (string, error) {
		if body, ok := sets[family+" "+set]; ok {
			return "table " + family + " nftban {\n\tset " + set + " {\n\t\telements = { " + body + " }\n\t}\n}\n", nil
		}
		return "", errors.New("No such file or directory")
	}
	t.Cleanup(func() { nftListSet = old })
}

func TestEmulate_ManualSingleIPBans_Block(t *testing.T) {
	withFakeSets(t, map[string]string{
		"ip blacklist_manual_ipv4":  "192.0.2.40 timeout 1h expires 59m58s, 192.0.2.41",
		"ip6 blacklist_manual_ipv6": "2001:db8::40 timeout 1h expires 59m58s, 2001:db8::41",
		"ip blacklist_ipv4":         "198.51.100.0/24",
	})
	cases := map[string]string{
		"192.0.2.40":   "blacklist_manual_ipv4", // detector ban (timed element)
		"192.0.2.41":   "blacklist_manual_ipv4", // admin ban
		"2001:db8::40": "blacklist_manual_ipv6",
		"2001:db8::41": "blacklist_manual_ipv6",
	}
	for ip, set := range cases {
		for _, dir := range []string{"forward", "in"} {
			r, err := emulatePacket(ip, "", "", dir)
			if err != nil {
				t.Fatalf("%s %s: %v", ip, dir, err)
			}
			if r.Result.Decision != "block" || r.Result.Nftables.SetName != set {
				t.Errorf("%s %s: got %s via %q, want block via %s (the row 1298 bug: allow)", ip, dir, r.Result.Decision, r.Result.Nftables.SetName, set)
			}
		}
	}
	if r, _ := emulatePacket("198.51.100.9", "", "", "forward"); r.Result.Decision != "block" || r.Result.Nftables.SetName != "blacklist_ipv4" {
		t.Errorf("unified blacklist CIDR: got %s via %q", r.Result.Decision, r.Result.Nftables.SetName)
	}
}

// The forward scope note names every ban kind the template scopes off internal ingress (both
// ban sets carry iifname != @fwd_antispoof_ifaces), on a manual and on a unified match.
func TestEmulate_ForwardScopeNote_NamesEveryBanKind(t *testing.T) {
	withFakeSets(t, map[string]string{
		"ip blacklist_manual_ipv4": "192.0.2.41",
		"ip blacklist_ipv4":        "198.51.100.0/24",
		"ip fwd_antispoof_ifaces":  `"br-app0"`,
	})
	for _, ip := range []string{"192.0.2.41", "198.51.100.9"} {
		r, _ := emulatePacket(ip, "", "", "forward")
		want := "bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only; they do not apply to forwarded traffic entering from internal interfaces (br-app0)"
		if r.Result.Decision != "block" || !strings.Contains(r.Result.ScopeNote, want) {
			t.Errorf("%s forward: decision=%s note=%q; want block with %q", ip, r.Result.Decision, r.Result.ScopeNote, want)
		}
	}
}

func TestEmulate_WhitelistWins_NoSetAllows(t *testing.T) {
	withFakeSets(t, map[string]string{
		"ip whitelist_ipv4":        "192.0.2.41",
		"ip blacklist_manual_ipv4": "192.0.2.41",
	})
	if r, _ := emulatePacket("192.0.2.41", "", "", "forward"); r.Result.Decision != "allow" || r.Result.Reason.Module != "whitelist" {
		t.Errorf("whitelisted + manual ban: got %s (%s), want allow (whitelist)", r.Result.Decision, r.Result.Reason.Module)
	}
	if r, _ := emulatePacket("192.0.2.42", "", "", "forward"); r.Result.Decision != "allow" {
		t.Errorf("address in no set: got %s, want allow", r.Result.Decision)
	}
}
