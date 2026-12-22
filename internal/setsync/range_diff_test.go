// =============================================================================
// NFTBan - Tests for range-aware whitelist diff
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync_range_diff_test"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-06-25"
// meta:description="Tests for range-aware whitelist diff"
// meta:input="None"
// meta:output="None"
// meta:depends="testing"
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
	"net"
	"sort"
	"testing"
	"time"
)

func sortedEq(a, b []string) bool {
	sort.Strings(a)
	sort.Strings(b)
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// The live content as the kernel reports it (coalesced) against the desired tokens.
func noChange(t *testing.T, desired []string, live string, v4 bool) {
	t.Helper()
	now := time.Now()
	want, invalid := desiredWLSpans(desired, nil, v4, now)
	have, err := parseWLSpan(live, v4)
	if err != nil || len(invalid) > 0 {
		t.Fatalf("parse: %v %v", err, invalid)
	}
	if w := normalizeWLSpans(want); !sameWLSpans(w, []wlSpan{have}) {
		t.Fatalf("coverage-equivalent content must not be rewritten: want %v, live %v", w, have)
	}
}

func TestWhitelistSpans_CoverageEquivalentNoChurn(t *testing.T) {
	noChange(t, []string{"104.16.0.0/13", "104.24.0.0/14"}, "104.16.0.0-104.27.255.255", true)
	noChange(t, []string{"104.16.0.0/13", "104.20.0.5", "104.24.0.0/14"}, "104.16.0.0-104.27.255.255", true)
	noChange(t, []string{"2606:4700::/32"}, "2606:4700::-2606:4700:ffff:ffff:ffff:ffff:ffff:ffff", false)
}

func TestDecrementIP(t *testing.T) {
	cases := []struct{ in, want string }{
		{"104.28.0.0", "104.27.255.255"},
		{"1.2.3.5", "1.2.3.4"},
		{"10.0.0.0", "9.255.255.255"},
	}
	for _, c := range cases {
		got := decrementIP(net.ParseIP(c.in).To4())
		if got.String() != c.want {
			t.Fatalf("decrementIP(%s)=%s want %s", c.in, got.String(), c.want)
		}
	}
}
