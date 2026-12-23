// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="unban_range_netns_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: an unban inside a banned range cut a hole into the range, and an unban of a range that the kernel held in parts removed nothing. Real nftables in a private network namespace, reserved documentation addresses, no traffic."
// meta:inventory.privileges="unprivileged user inside unshare -Urn"
package nftbackend

import (
	"context"
	"os"
	"os/exec"
	"testing"
)

type unbanRangeFamily struct {
	fam, manual, interval  string
	addr, other            string // single addresses inside net
	net, half, next, wider string // half lies in net, next follows it, wider = net + next
	first, last            string // of net
}

var unbanRangeFamilies = []unbanRangeFamily{
	{"ip", "blacklist_manual_ipv4", "blacklist_ipv4", "192.0.2.5", "192.0.2.77",
		"192.0.2.0/24", "192.0.2.128/25", "192.0.3.0/24", "192.0.2.0/23", "192.0.2.0", "192.0.2.255"},
	{"ip6", "blacklist_manual_ipv6", "blacklist_ipv6", "2001:db8::5", "2001:db8::77",
		"2001:db8::/120", "2001:db8::80/121", "2001:db8::100/120", "2001:db8::/119", "2001:db8::", "2001:db8::ff"},
}

// unbanRangeBackend loads the two ban sets of one family as the installed ruleset defines them.
func unbanRangeBackend(t *testing.T, f unbanRangeFamily) (*Backend, func(set, el string), func(set, el string) bool) {
	t.Helper()
	if os.Getenv("NFTBAN_TEST_PRIVATE_NETNS") != "1" {
		t.Skip("needs a private network namespace (NFTBAN_TEST_PRIVATE_NETNS=1 under unshare -Urn); never the host firewall")
	}
	nft := func(args ...string) {
		t.Helper()
		if out, err := exec.Command("nft", args...).CombinedOutput(); err != nil { // #nosec G204 -- fixed test values
			t.Fatalf("nft %v: %v: %s", args, err, out)
		}
	}
	typ := map[string]string{"ip": "ipv4_addr", "ip6": "ipv6_addr"}[f.fam]
	for _, fam := range []string{"ip", "ip6"} {
		_ = exec.Command("nft", "delete", "table", fam, "nftban").Run() // #nosec G204 -- fixed test values
		nft("add", "table", fam, "nftban")
	}
	nft("add", "set", f.fam, "nftban", f.manual, "{ type "+typ+"; flags timeout; }")
	nft("add", "set", f.fam, "nftban", f.interval, "{ type "+typ+"; flags interval,timeout; auto-merge; }")
	b := New()
	if b.nft == nil {
		t.Skip("netlink unavailable in this namespace")
	}
	add := func(set, el string) { t.Helper(); nft("add", "element", f.fam, "nftban", set, "{ "+el+" }") }
	has := func(set, el string) bool {
		return exec.Command("nft", "get", "element", f.fam, "nftban", set, "{ "+el+" }").Run() == nil // #nosec G204 -- fixed test values
	}
	return b, add, has
}

func TestUnbanAddressInsideBannedRangeKeepsTheRange(t *testing.T) {
	for _, f := range unbanRangeFamilies {
		t.Run(f.fam, func(t *testing.T) {
			b, add, has := unbanRangeBackend(t, f)
			add(f.interval, f.net)
			add(f.manual, f.addr)
			res, err := b.Unban(context.Background(), UnbanRequest{IP: f.addr})
			if err != nil || !res.Removed || res.Set != f.manual || has(f.manual, f.addr) {
				t.Fatalf("own ban: res=%+v err=%v, still in the set: %v", res, err, has(f.manual, f.addr))
			}
			if !has(f.interval, f.net) {
				t.Fatalf("the ban on %s has a hole after the unban of %s", f.net, f.addr)
			}
			// no ban of its own: nothing to remove; the first address is also the key of the range
			for _, ip := range []string{f.addr, f.first} {
				if res, err = b.Unban(context.Background(), UnbanRequest{IP: ip}); err != nil || res.Removed || !has(f.interval, f.net) {
					t.Fatalf("second unban of %s: res=%+v err=%v, range complete: %v", ip, res, err, has(f.interval, f.net))
				}
			}
		})
	}
}

func TestUnbanRangeOpensEveryPart(t *testing.T) {
	for _, f := range unbanRangeFamilies {
		t.Run(f.fam, func(t *testing.T) {
			b, add, has := unbanRangeBackend(t, f)
			add(f.interval, f.wider) // net and its neighbour, merged as the kernel holds them
			add(f.manual, f.other)
			if out, err := exec.Command("nft", "delete", "element", f.fam, "nftban", f.interval, "{ "+f.addr+" }").CombinedOutput(); err != nil { // #nosec G204 -- fixed test values
				t.Fatalf("make the hole: %v: %s", err, out)
			}
			res, err := b.Unban(context.Background(), UnbanRequest{IP: f.net})
			if err != nil || !res.Removed {
				t.Fatalf("res=%+v err=%v", res, err)
			}
			for _, ip := range []string{f.first, f.other, f.last} {
				if has(f.interval, ip) {
					t.Errorf("%s is still blocked after the unban of %s", ip, f.net)
				}
			}
			if !has(f.interval, f.next) || !has(f.manual, f.other) {
				t.Errorf("other bans were lost: %s %v, %s %v", f.next, has(f.interval, f.next), f.other, has(f.manual, f.other))
			}
			if res, err = b.Unban(context.Background(), UnbanRequest{IP: f.net}); err != nil || res.Removed {
				t.Errorf("nothing left to remove: res=%+v err=%v", res, err)
			}
		})
	}
}

// Unchanged behaviour: a permanent or timed ban of one address, and a single feed entry.
func TestUnbanSingleElement(t *testing.T) {
	for _, f := range unbanRangeFamilies {
		t.Run(f.fam, func(t *testing.T) {
			b, add, has := unbanRangeBackend(t, f)
			for _, c := range [][2]string{{f.manual, ""}, {f.manual, " timeout 600s"}, {f.interval, ""}} {
				add(c[0], f.addr+c[1])
				res, err := b.Unban(context.Background(), UnbanRequest{IP: f.addr})
				if err != nil || !res.Removed || res.Set != c[0] || has(c[0], f.addr) {
					t.Errorf("%s%s: res=%+v err=%v, still in the set: %v", c[0], c[1], res, err, has(c[0], f.addr))
				}
			}
		})
	}
}
