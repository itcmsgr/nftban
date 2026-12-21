// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_emulate_manual_sets_v1241_test.go"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 rows 1298/1305 against the one engine (recorded rendered input and forward chains, fake nft -j): a single-IP ban in blacklist_manual_* (detector element with timeout, admin plain element), IPv4 and IPv6, forward and input -> block naming blacklist_manual_*; a unified CIDR ban -> block naming blacklist_*; the forward scope note names every ban kind the template scopes off internal ingress (manual, CIDR, feed, GeoBan), with the forward anti-spoof that makes the WAN-routed case exact; a whitelisted source on forward is exempt from the bans only: the rest of the forward chain decides (here its policy drop), never allow because it is whitelisted; an address in no set on forward is decided by the forward chain too. In-memory unit test, reserved documentation IPs, no nft."
package main

import (
	"strings"
	"testing"
)

func TestEmulate_ManualSingleIPBans_Block(t *testing.T) {
	f := newFake(t)
	f.sets["ip nftban blacklist_manual_ipv4"] = []any{elemTimeout("192.0.2.40"), "192.0.2.41"}
	f.sets["ip6 nftban blacklist_manual_ipv6"] = []any{elemTimeout("2001:db8::40"), "2001:db8::41"}
	f.sets["ip nftban blacklist_ipv4"] = []any{prefix("198.51.100.0", 24)}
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
				t.Errorf("%s %s: got %s via %q (%s), want block via %s (the row 1298 bug: allow)", ip, dir, r.Result.Decision, r.Result.Nftables.SetName, r.Result.Reason.Detail, set)
			}
		}
	}
	if r, _ := emulatePacket("198.51.100.9", "", "", "forward"); r.Result.Decision != "block" || r.Result.Nftables.SetName != "blacklist_ipv4" {
		t.Errorf("unified blacklist CIDR: got %s via %q (%s)", r.Result.Decision, r.Result.Nftables.SetName, r.Result.Reason.Detail)
	}
}

// The forward scope note names every ban kind the template scopes off internal ingress (both
// ban sets carry iifname != @fwd_antispoof_ifaces), on a manual and on a unified match. The
// sources route via a WAN interface and the forward anti-spoof covers every internal
// interface, so the block is exact.
func TestEmulate_ForwardScopeNote_NamesEveryBanKind(t *testing.T) {
	f := newFake(t)
	f.sets["ip nftban blacklist_manual_ipv4"] = []any{"192.0.2.41"}
	f.sets["ip nftban blacklist_ipv4"] = []any{prefix("198.51.100.0", 24)}
	f.sets["ip nftban fwd_antispoof_ifaces"] = []any{"br-app0"}
	emulateRouteDev = func(string) (string, error) { return "wan9", nil }
	for _, ip := range []string{"192.0.2.41", "198.51.100.9"} {
		r, _ := emulatePacket(ip, "", "", "forward")
		want := "bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only; they do not apply to forwarded traffic entering from internal interfaces (br-app0)"
		if r.Result.Decision != "block" || !strings.Contains(r.Result.ScopeNote, want) || !strings.Contains(r.Result.ScopeNote, `"nftban:fwd:antispoof"`) {
			t.Errorf("%s forward: decision=%s note=%q; want block with %q and the forward anti-spoof rule", ip, r.Result.Decision, r.Result.ScopeNote, want)
		}
	}
}

// Owner FINAL 2026-12-16: a whitelisted source is exempt from the forward bans only; the rest
// of the forward chain decides. With no forward rows (empty egress/publish sets, no route
// rows) that is the forward policy drop: block by the policy, not by a ban, and never allow
// because the source is whitelisted. An address in no set gets the same answer.
func TestEmulate_WhitelistExemptsFromBansOnly(t *testing.T) {
	f := newFake(t)
	f.sets["ip nftban whitelist_ipv4"] = []any{"192.0.2.41"}
	f.sets["ip nftban blacklist_manual_ipv4"] = []any{"192.0.2.41"}
	for _, ip := range []string{"192.0.2.41", "192.0.2.42"} {
		r, _ := emulatePacket(ip, "", "", "forward")
		if r.Result.Decision != "block" || r.Result.Nftables.SetName != "" || !strings.Contains(r.Result.Reason.Detail, "ip nftban forward chain policy drop") {
			t.Errorf("%s forward: got %s via %q (%s), want block by the forward chain policy drop, not by a ban", ip, r.Result.Decision, r.Result.Nftables.SetName, r.Result.Reason.Detail)
		}
	}
	// a forward row that can accept it (egress from an internal interface to an uplink) -> the
	// engine does not model the arrival and output interfaces: not simulated, never allow
	f.sets["ip nftban fwd_egress_ifaces"] = []any{"br-app0"}
	f.sets["ip nftban fwd_uplink_ifaces"] = []any{"wan9"}
	if r, _ := emulatePacket("192.0.2.41", "", "", "forward"); r.Result.Decision != "not_simulated" {
		t.Errorf("whitelisted, egress row: got %s (%s), want not_simulated", r.Result.Decision, r.Result.Reason.Detail)
	}
}
