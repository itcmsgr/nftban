// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="class_prefix_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1297 (owner GO 2026-12-16, feeds): EnforcementClassRejectPrefix refuses a prefix whose network address is non-public (the AdmitPrefix class check) or that CONTAINS a non-public range (8.0.0.0/5 holds 10.0.0.0/8), IPv4 and IPv6. classPredicateRanges must agree with EnforcementClassReject's netip predicates, so it is not a second authority. In-memory, no traffic or firewall change."
package netutil

import (
	"net/netip"
	"testing"
)

func TestEnforcementClassRejectPrefix(t *testing.T) {
	for _, c := range []struct {
		in, reason string
		reject     bool
	}{
		{"10.0.0.0/8", "private-or-ula", true},
		{"fd00::/8", "private-or-ula", true},
		{"8.0.0.0/5", "contains private-or-ula", true},       // holds 10/8
		{"2000::/3", "contains reserved-doc-or-cgnat", true}, // holds 2001:db8::/32
		{"fc00::/6", "private-or-ula", true},
		{"0.0.0.0/0", "unspecified", true},
		{"::/0", "unspecified", true},
		{"96.0.0.0/4", "contains reserved-doc-or-cgnat", true}, // holds 100.64/10
		{"169.254.1.0/24", "link-local", true},
		{"::ffff:10.1.2.0/120", "private-or-ula", true},
		{"185.199.108.0/24", "", false},
		{"185.199.108.7", "", false},
		{"2600:1f00::/24", "", false},
		{"not-a-prefix", "unparseable", true},
	} {
		reject, why := EnforcementClassRejectPrefix(c.in)
		if reject != c.reject || why != c.reason {
			t.Errorf("%s: got (%v, %q), want (%v, %q)", c.in, reject, why, c.reject, c.reason)
		}
	}
}

// Each predicate range is exactly what EnforcementClassReject's predicates reject, with the same
// reason, at both ends; one address outside each end is not that class.
func TestClassPredicateRangesMatchPredicates(t *testing.T) {
	for _, r := range classPredicateRanges {
		first := r.p.Masked().Addr()
		last := lastAddr(r.p)
		for _, a := range []netip.Addr{first, last} {
			if reject, why := EnforcementClassReject(a.String()); !reject || why != r.reason {
				t.Errorf("%s: %s gives (%v, %q), want %q", r.p, a, reject, why, r.reason)
			}
		}
		for _, a := range []netip.Addr{first.Prev(), last.Next()} {
			if !a.IsValid() {
				continue
			}
			if _, why := EnforcementClassReject(a.String()); why == r.reason {
				t.Errorf("%s: %s outside the range still gives %q (range too narrow)", r.p, a, why)
			}
		}
	}
}

func lastAddr(p netip.Prefix) netip.Addr {
	b := p.Masked().Addr().AsSlice()
	for i := p.Bits(); i < len(b)*8; i++ {
		b[i/8] |= 1 << (7 - uint(i%8))
	}
	a, _ := netip.AddrFromSlice(b)
	return a
}
