// =============================================================================
// NFTBan v1.242 - ban_spans_v1242_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ban_spans_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-25"
// meta:description="In-memory test of the network ban writer: which elements one ban, one unban and the correction after a text load delete and add, the missing end elements of older nft versions, and the retry when an element ran out. No kernel, no traffic."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package setsync

import (
	"fmt"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/google/nftables"
)

var banT0 = time.Unix(1_800_000_000, 0)

func banSpan(t *testing.T, s string, min int) wlSpan {
	t.Helper()
	sp, err := parseWLSpan(s, true)
	if err != nil {
		t.Fatal(err)
	}
	if min > 0 {
		sp.expires = banT0.Add(time.Duration(min) * time.Minute)
	}
	return sp
}

func banText(in []wlSpan) string {
	var out []string
	for _, s := range in {
		v := s.String()
		if !s.expires.IsZero() {
			v += fmt.Sprintf(" %dm", int(s.expires.Sub(banT0).Minutes()))
		}
		out = append(out, v)
	}
	return strings.Join(out, ", ")
}

func TestSettledBanSpans(t *testing.T) {
	sp := func(s string, min int) wlSpan { return banSpan(t, s, min) }
	for _, c := range []struct {
		name       string
		live, want []wlSpan
		del, add   string
	}{
		{"joined with a timed neighbour", []wlSpan{sp("45.33.32.52-45.33.32.57", 5)}, []wlSpan{sp("45.33.32.52/30", 0), sp("45.33.32.56/31", 5)},
			"45.33.32.52-45.33.32.57 5m", "45.33.32.52-45.33.32.55, 45.33.32.56-45.33.32.57 5m"},
		{"only the permanent part is known", []wlSpan{sp("45.33.32.52-45.33.32.57", 5)}, []wlSpan{sp("45.33.32.52/30", 0)},
			"45.33.32.52-45.33.32.57 5m", "45.33.32.52-45.33.32.55, 45.33.32.56-45.33.32.57 5m"},
		{"a timed one became permanent", []wlSpan{sp("45.33.32.48/28", 0)}, []wlSpan{sp("45.33.32.48/28", 5), sp("45.33.32.52/30", 0)},
			"45.33.32.48-45.33.32.63", "45.33.32.48-45.33.32.51 5m, 45.33.32.52-45.33.32.55, 45.33.32.56-45.33.32.63 5m"},
		{"nothing to do", []wlSpan{sp("45.33.32.52/30", 0), sp("45.33.32.56/31", 5)}, []wlSpan{sp("45.33.32.52/30", 0), sp("45.33.32.56/31", 5)}, "", ""},
		{"never adds an address that is not in the set", []wlSpan{sp("45.33.32.52", 5)}, []wlSpan{sp("45.33.32.48/28", 0)}, "45.33.32.52 5m", "45.33.32.52"},
		{"a ban that nobody asked for stays", []wlSpan{sp("45.33.32.58", 5)}, []wlSpan{sp("45.33.32.52/30", 0)}, "", ""},
	} {
		del, add := settledBanSpans(c.live, normalizeWLSpans(c.want))
		if banText(del) != c.del || banText(add) != c.add {
			t.Errorf("%s:\n del %q want %q\n add %q want %q", c.name, banText(del), c.del, banText(add), c.add)
		}
	}
}

func banElText(els []nftables.SetElement) string {
	var out []string
	for _, e := range els {
		a, _ := netip.AddrFromSlice(e.Key)
		v := a.String()
		if e.IntervalEnd {
			v = "end:" + v
		}
		if e.Timeout > 0 {
			v += " timed"
		}
		out = append(out, v)
	}
	return strings.Join(out, " ")
}

func TestBanDeltaElements(t *testing.T) {
	set := &nftables.Set{Name: "blacklist_ipv4", Interval: true, HasTimeout: true, KeyType: nftables.TypeIPAddr}
	el := func(ip string, end bool, timeout time.Duration) nftables.SetElement {
		return nftables.SetElement{Key: netip.MustParseAddr(ip).AsSlice(), IntervalEnd: end, Timeout: timeout, Expires: timeout}
	}
	// 45.33.32.52-53 has no end of its own: the next element starts right behind it.
	live := []nftables.SetElement{el("45.33.32.52", false, 0), el("45.33.32.54", false, time.Hour), el("45.33.32.56", true, 0)}
	spans := rawWLSpans(live, banT0)
	if got := banText(spans); got != "45.33.32.52-45.33.32.53, 45.33.32.54-45.33.32.55 60m" {
		t.Fatalf("read %q", got)
	}
	del, add, err := banDeltaElements(set, live, spans[1:], nil, banT0)
	if err != nil || banElText(del) != "45.33.32.54 end:45.33.32.56" || banElText(add) != "end:45.33.32.54" {
		t.Errorf("cut behind an open end: del %q add %q err %v", banElText(del), banElText(add), err)
	}
	del, add, err = banDeltaElements(set, live, spans[:1], nil, banT0)
	if err != nil || banElText(del) != "45.33.32.52" || len(add) != 0 {
		t.Errorf("cut of the open element: del %q add %q err %v", banElText(del), banElText(add), err)
	}
	// A new ban next to a permanent one writes only itself.
	near := overlapping(spans, banSpan(t, "45.33.32.50/31", 5))
	if len(near) != 0 {
		t.Errorf("a neighbour is not an overlap: %s", banText(near))
	}
	set.HasTimeout = false
	if _, _, err := banDeltaElements(set, nil, nil, []wlSpan{banSpan(t, "45.33.32.50/31", 5)}, banT0); err == nil {
		t.Error("a timed ban in a set without timeouts must be refused, it would never end")
	}
}

func TestNftTimedSpans(t *testing.T) {
	in := "table ip nftban {\n\tset blacklist_ipv4 {\n\t\telements = { 45.33.32.52/30, 45.33.32.56/31 timeout 1h expires 59m58s120ms,\n\t\t\t     45.33.32.58 timeout 1d2h }\n\t}\n}\n"
	got, err := nftTimedSpans(in, true, banT0)
	if err != nil || len(got) != 3 || !got[0].expires.IsZero() ||
		got[1].expires.Sub(banT0) != 59*time.Minute+58120*time.Millisecond || got[2].expires.Sub(banT0) != 26*time.Hour {
		t.Fatalf("%s %v", banText(got), err)
	}
	if _, err := nftTimedSpans("elements = { 45.33.32.52 timeout soon }", true, banT0); err == nil {
		t.Error("an unreadable lifetime must be an error, never a permanent ban")
	}
}

func TestWithoutCovered(t *testing.T) {
	for _, tc := range []struct{ in, want string }{
		{"45.33.32.52/30|45.33.32.57", "45.33.32.52/30|45.33.32.57"},
		{"45.33.32.52/30|45.33.32.48/28 timeout 9s", "45.33.32.52/30|45.33.32.48-45.33.32.51 timeout 9s|45.33.32.56-45.33.32.63 timeout 9s"},
		{"45.33.32.48/28|45.33.32.52/30 timeout 9s", "45.33.32.48/28"},
		{"45.33.32.52/30|45.33.32.56/31 timeout 9s", "45.33.32.52/30|45.33.32.56/31 timeout 9s"},
		{"bad|45.33.32.56/31 timeout 9s", "bad|45.33.32.56/31 timeout 9s"},
	} {
		if got := strings.Join(WithoutCovered(strings.Split(tc.in, "|"), true), "|"); got != tc.want {
			t.Errorf("%s: got %s, want %s", tc.in, got, tc.want)
		}
	}
}

func TestRewriteOne(t *testing.T) {
	sp := func(tok string, in time.Duration) wlSpan {
		s, err := parseWLSpan(tok, true)
		if err != nil {
			t.Fatal(err)
		}
		if in > 0 {
			s.expires = banT0.Add(in)
		}
		return s
	}
	a, b, c := sp("45.33.32.51", time.Minute), sp("45.33.32.52/30", 0), sp("45.33.32.57", 0)
	for _, tc := range []struct {
		name string
		live []wlSpan
		want string
	}{
		{"empty", nil, banText(nil)},
		{"permanent before timed, no shared boundary", []wlSpan{a, b, c}, banText([]wlSpan{c})},
		{"timed only", []wlSpan{a}, banText([]wlSpan{a})},
	} {
		del, add := rewriteOne(tc.live)
		if banText(del) != tc.want || banText(add) != tc.want {
			t.Errorf("%s: del %s add %s, want %s", tc.name, banText(del), banText(add), tc.want)
		}
	}
}

func TestTableHandles(t *testing.T) {
	got, err := tableHandles([]byte(`{"nftables": [{"metainfo": {"version": "1.1.3"}}, {"table": {"family": "inet", "name": "firewalld", "handle": 3}}, {"table": {"family": "ip", "name": "nftban", "handle": 49}}]}`))
	if err != nil || len(got) != 1 || got["ip"] != 49 {
		t.Errorf("%v %v", got, err)
	}
	if _, err := tableHandles([]byte("no json")); err == nil {
		t.Error("an unreadable listing must be an error")
	}
}

func TestIsBanRangeSet(t *testing.T) {
	for name, want := range map[string]bool{"blacklist_ipv4": true, "blacklist_ipv6": true, "whitelist_ipv4": false, "campaign_prefix_ipv4": false, "blacklist_manual_ipv4": false} {
		if got := isBanRangeSet(&nftables.Set{Name: name, Interval: true}); got != want {
			t.Errorf("%s: %v", name, got)
		}
	}
	if isBanRangeSet(nil) || isBanRangeSet(&nftables.Set{Name: "blacklist_ipv4"}) {
		t.Error("only the interval set")
	}
}
