// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="daemon_load_cidrs_refusal_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1283: load_cidrs replaces blacklist_ipv4/_ipv6 (or whitelist_ipv4/_ipv6) in one flush+add transaction per set. A list whose entries were all invalid, bogon/oversized-filtered or never-ban exempt used to reach that replace with nothing and EMPTY the set (blacklist fails open, whitelist loses the admin addresses). Now both families are canonicalized before any write and such a request is refused with both sets kept; emptying a set on purpose is the explicit replace_empty request, reported as emptied. In-memory unit tests with reserved documentation addresses; no traffic or firewall change (a zero Daemon has no backend, so any request that is not refused stops at 'nftables backend not initialized')."
package main

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/pkg/ipc"
)

const noBackend = "nftables backend not initialized"

func TestCIDRLoadRefusal(t *testing.T) {
	if r := cidrLoadRefusal(0, nil, "whitelist_ipv6"); r != "" {
		t.Errorf("no input must not refuse (family untouched): %q", r)
	}
	if r := cidrLoadRefusal(3, nil, "blacklist_ipv4"); !strings.Contains(r, "all 3 entries for blacklist_ipv4") {
		t.Errorf("all filtered must refuse: %q", r)
	}
	if r := cidrLoadRefusal(3, []string{"2001:db8::/48"}, "blacklist_ipv6"); r != "" {
		t.Errorf("something to load must not refuse: %q", r)
	}
}

func loadCIDRs(params map[string]any) SocketResponse {
	return (&Daemon{}).handleLoadCIDRsRequest(params)
}

func refusedNothingValid(r SocketResponse) bool {
	data, _ := r.Data.(map[string]any)
	return !r.Success && strings.Contains(r.Error, "both sets kept unchanged") &&
		data != nil && data["reason"] == "load_cidrs_nothing_valid" && data[ipc.KeyEffect] == string(ipc.EffectRefused)
}

// Every entry invalid (bad text, a non-string, documentation IPv4 = bogon-filtered): refused,
// before the backend is reached. Before row 1283 these reached the replace with nothing.
func TestLoadCIDRs_NothingValidIsRefused(t *testing.T) {
	for name, cidrs := range map[string][]any{
		"invalid text":        {"not-a-cidr", "999.1.1.1/32"},
		"non-string":          {5, true},
		"bogon-filtered only": {"192.0.2.0/24", "198.51.100.7/32"},
		"one family all bad":  {"2001:db8::/48", "192.0.2.0/24"}, // v6 valid, v4 all filtered: whole request refused
	} {
		r := loadCIDRs(map[string]any{"set_type": "whitelist", "cidrs": cidrs})
		if !refusedNothingValid(r) {
			t.Errorf("%s: not refused as nothing-valid: %+v", name, r)
		}
	}
}

// A list with something valid in every family it touches still goes to the replace (valid
// replace workflows keep working): with no backend it stops there, not at the refusal.
func TestLoadCIDRs_ValidListIsNotRefused(t *testing.T) {
	for name, cidrs := range map[string][]any{
		"valid v6":              {"2001:db8::/48"},
		"valid v6 with v6 junk": {"2001:db8::/48", "zz::zz/64"},
	} {
		r := loadCIDRs(map[string]any{"set_type": "whitelist", "cidrs": cidrs})
		if r.Success || r.Error != noBackend {
			t.Errorf("%s: want the write path (%q), got %+v", name, noBackend, r)
		}
	}
}

// Emptying a set is its own explicit request; it is never refused as nothing-valid, and it
// cannot be combined with a list.
func TestLoadCIDRs_ReplaceEmptyIsExplicit(t *testing.T) {
	r := loadCIDRs(map[string]any{"set_type": "whitelist", "replace_empty": true})
	if r.Success || r.Error != noBackend {
		t.Errorf("replace_empty must go to the write path, got %+v", r)
	}
	r = loadCIDRs(map[string]any{"set_type": "whitelist", "replace_empty": true, "cidrs": []any{"2001:db8::/48"}})
	if r.Success || !strings.Contains(r.Error, "replace_empty with a non-empty cidrs list") {
		t.Errorf("replace_empty + cidrs must be refused, got %+v", r)
	}
}
