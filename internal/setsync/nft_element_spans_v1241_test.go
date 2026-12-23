// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nft_element_spans_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: the reader of an nft set listing used by the unban: addresses, prefixes, ranges, timeouts, an empty set; an element it cannot read is an error, never skipped. Text only, reserved documentation addresses."
// meta:inventory.privileges="none"
package setsync

import (
	"fmt"
	"testing"
)

func TestNftElementSpans(t *testing.T) {
	const head = "table ip nftban {\n\tset blacklist_ipv4 {\n\t\ttype ipv4_addr\n\t\tflags interval,timeout\n\t\tauto-merge\n\t\tcomment \"feeds, geoban\"\n"
	for _, c := range []struct {
		name, in, want string
		v4, fails      bool
	}{
		{"empty set", head + "\t}\n}\n", "[]", true, false},
		{"IPv4", head + "\t\telements = { 192.0.2.5, 192.0.2.8/30 timeout 1h expires 59m2s10ms,\n\t\t\t     198.51.100.0-198.51.100.4 }\n\t}\n}\n",
			"[192.0.2.5 192.0.2.8-192.0.2.11 198.51.100.0-198.51.100.4]", true, false},
		{"IPv6", "elements = { 2001:db8::5, 2001:db8::100/120, 2001:db8:1::-2001:db8:1::4 }",
			"[2001:db8::5 2001:db8::100-2001:db8::1ff 2001:db8:1::-2001:db8:1::4]", false, false},
		{"unknown form", "elements = { 192.0.2.5, what }", "[]", true, true},
		{"cut off", "elements = { 192.0.2.5, 192.0.2", "[]", true, true},
	} {
		got, err := nftElementSpans(c.in, c.v4)
		if (err != nil) != c.fails || fmt.Sprint(got) != c.want {
			t.Errorf("%s: got %v, err %v; want %s, error %v", c.name, got, err, c.want, c.fails)
		}
	}
}
