// =============================================================================
// NFTBan v1.241 - whitelist_spans_v1241_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="whitelist_spans_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="A stored whitelist entry keeps its address and its lifetime whatever is next to it: spans, delete, expiry, order of the transaction. In-memory test with reserved documentation addresses."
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
	"errors"
	"testing"
	"time"

	"github.com/google/nftables"
)

func spansOf(t *testing.T, now time.Time, perm []string, timed map[string]time.Duration) []wlSpan {
	t.Helper()
	exp := map[string]time.Time{}
	all := append([]string(nil), perm...)
	for k, d := range timed {
		exp[k] = now.Add(d)
		all = append(all, k)
	}
	v4 := true
	for _, a := range all {
		if s, err := parseWLSpan(a, false); err == nil && s.from.Is6() {
			v4 = false
		}
	}
	out, invalid := desiredWLSpans(all, exp, v4, now)
	if len(invalid) > 0 {
		t.Fatalf("invalid: %v", invalid)
	}
	return normalizeWLSpans(out)
}

func show(spans []wlSpan, now time.Time) (out []string) {
	for _, s := range spans {
		x := s.String()
		if !s.expires.IsZero() {
			x += " " + s.expires.Sub(now).Round(time.Second).String()
		}
		out = append(out, x)
	}
	return out
}

func wantSpans(t *testing.T, got []string, want ...string) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	for i := range got {
		if got[i] != want[i] {
			t.Fatalf("got %v, want %v", got, want)
		}
	}
}

func TestWhitelistSpans_NeighboursKeepTheirOwnLifetime(t *testing.T) {
	now := time.Now()
	wantSpans(t, show(spansOf(t, now, []string{"192.0.2.20"}, map[string]time.Duration{"192.0.2.21": 30 * time.Minute}), now),
		"192.0.2.20", "192.0.2.21 30m0s")
	wantSpans(t, show(spansOf(t, now, []string{"192.0.2.21"}, map[string]time.Duration{"192.0.2.20": 30 * time.Minute}), now),
		"192.0.2.20 30m0s", "192.0.2.21")
	wantSpans(t, show(spansOf(t, now, []string{"2001:db8::20"}, map[string]time.Duration{"2001:db8::21": time.Hour}), now),
		"2001:db8::20", "2001:db8::21 1h0m0s")
	// same lifetime: one range
	wantSpans(t, show(spansOf(t, now, []string{"192.0.2.20", "192.0.2.21"}, nil), now), "192.0.2.20-192.0.2.21")
	// a stored address inside a timed network, and a timed address inside a stored network
	wantSpans(t, show(spansOf(t, now, []string{"192.0.2.20"}, map[string]time.Duration{"192.0.2.16/28": time.Hour}), now),
		"192.0.2.16-192.0.2.19 1h0m0s", "192.0.2.20", "192.0.2.21-192.0.2.31 1h0m0s")
	wantSpans(t, show(spansOf(t, now, []string{"192.0.2.0/24"}, map[string]time.Duration{"192.0.2.20": time.Hour}), now),
		"192.0.2.0-192.0.2.255")
	// two timed entries over the same address: the later end wins there
	wantSpans(t, show(spansOf(t, now, nil, map[string]time.Duration{"192.0.2.16/30": time.Hour, "192.0.2.18": 2 * time.Hour}), now),
		"192.0.2.16-192.0.2.17 1h0m0s", "192.0.2.18 2h0m0s", "192.0.2.19 1h0m0s")
	// the ends of the address space
	wantSpans(t, show(spansOf(t, now, []string{"255.255.255.254/31", "0.0.0.0"}, nil), now), "0.0.0.0", "255.255.255.254-255.255.255.255")
}

func TestWhitelistSpans_DeleteLeavesNeighbours(t *testing.T) {
	now := time.Now()
	cut, _ := parseWLSpan("192.0.2.21", true)
	left, removed := subtractWLSpan(spansOf(t, now, []string{"192.0.2.20/30"}, nil), cut)
	if !removed {
		t.Fatal("not removed")
	}
	wantSpans(t, show(left, now), "192.0.2.20", "192.0.2.22-192.0.2.23")
	left, _ = subtractWLSpan(spansOf(t, now, nil, map[string]time.Duration{"192.0.2.20/30": time.Hour}), cut)
	wantSpans(t, show(left, now), "192.0.2.20 1h0m0s", "192.0.2.22-192.0.2.23 1h0m0s")
	if _, removed = subtractWLSpan(left, cut); removed {
		t.Fatal("second delete must change nothing")
	}
}

func TestWhitelistSpans_KernelRoundTrip(t *testing.T) {
	now := time.Now()
	for _, w := range [][]wlSpan{
		spansOf(t, now, []string{"192.0.2.20", "198.51.100.0/24", "255.255.255.255"}, map[string]time.Duration{"192.0.2.21": time.Hour}),
		spansOf(t, now, []string{"2001:db8::20"}, map[string]time.Duration{"2001:db8::21": time.Hour}),
	} {
		els := wlElements(w, now)
		// the kernel gives no useful order
		for i, j := 0, len(els)-1; i < j; i, j = i+1, j-1 {
			els[i], els[j] = els[j], els[i]
		}
		for i := range els {
			els[i].Expires = els[i].Timeout
		}
		if got := wlSpansFromElements(els, now); !sameWLSpans(got, w) {
			t.Fatalf("round trip: got %v, want %v", show(got, now), show(w, now))
		}
	}
}

func TestWhitelistSpans_VerificationSeesLifetime(t *testing.T) {
	now := time.Now()
	want := spansOf(t, now, []string{"192.0.2.20"}, map[string]time.Duration{"192.0.2.30": time.Hour})
	if m := wlSpansNotCovered(want, want, now); len(m) > 0 {
		t.Fatalf("identical content reported missing: %v", m)
	}
	// present, but only for 30 minutes: a stored entry is not live as wanted
	if m := wlSpansNotCovered(want, spansOf(t, now, nil, map[string]time.Duration{"192.0.2.20": 30 * time.Minute, "192.0.2.30": time.Hour}), now); len(m) != 1 || m[0] != "192.0.2.20" {
		t.Fatalf("missing = %v, want [192.0.2.20]", m)
	}
	// a timed entry that is not live is reported too
	if m := wlSpansNotCovered(want, spansOf(t, now, []string{"192.0.2.20"}, nil), now); len(m) != 1 || m[0] != "192.0.2.30" {
		t.Fatalf("missing = %v, want [192.0.2.30]", m)
	}
}

func TestWhitelistSpans_OneTransaction(t *testing.T) {
	now := time.Now()
	spans := spansOf(t, now, []string{"192.0.2.20"}, map[string]time.Duration{"192.0.2.21": time.Hour})
	set := &nftables.Set{Name: "whitelist_ipv4", KeyType: nftables.TypeIPAddr, Interval: true, HasTimeout: true}
	c := &recordingConn{}
	if err := replaceWLOnConn(c, set, spans, now); err != nil {
		t.Fatal(err)
	}
	if c.flushCalls != 1 || c.order[0] != "flushset" || c.order[len(c.order)-1] != "flush" || c.addedTotal != 4 {
		t.Fatalf("want one commit with flush and adds together, got %v (%d elements)", c.order, c.addedTotal)
	}
	c = &recordingConn{addErr: errors.New("x")}
	if err := replaceWLOnConn(c, set, spans, now); err == nil || c.flushCalls != 0 {
		t.Fatalf("a failed queue must not commit (err=%v, commits=%d)", err, c.flushCalls)
	}
	set.HasTimeout = false
	c = &recordingConn{}
	if err := replaceWLOnConn(c, set, spans, now); err == nil || len(c.order) != 0 {
		t.Fatalf("a timed entry must not become permanent in a set without timeouts (err=%v, %v)", err, c.order)
	}
}

func TestWhitelistSpans_InvalidEntry(t *testing.T) {
	spans, invalid := desiredWLSpans([]string{"192.0.2.20", "not-an-address", "2001:db8::1"}, nil, true, time.Now())
	if len(spans) != 1 || len(invalid) != 2 {
		t.Fatalf("spans=%v invalid=%v", spans, invalid)
	}
}
