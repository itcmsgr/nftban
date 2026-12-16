// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="daemon_check_enforcement_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1006: the check reply carries the enforcement class only when asked and only for a banned address; the class comes from the shared decision (internal/banenforce) for the set the address was found in, in the right family. Stubbed decision and reserved documentation IPs; no kernel."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"errors"
	"reflect"
	"testing"

	"github.com/itcmsgr/nftban/internal/banenforce"
)

func TestCheckReply_Enforcement(t *testing.T) {
	saved := checkEnforcement
	t.Cleanup(func() { checkEnforcement = saved })
	var gotSet string
	var gotV4 bool
	calls := 0
	checkEnforcement = func(set string, isIPv4 bool) (banenforce.Class, string) {
		calls++
		gotSet, gotV4 = set, isIPv4
		return banenforce.RecordedNotEnforced, "no rule references set " + set
	}
	ask := map[string]any{"ip": "192.0.2.10", "enforcement": true}

	d := checkReply("192.0.2.10", true, "blacklist_ipv4", ask)
	if d["enforcement"] != "recorded_not_enforced" || d["enforcement_detail"] != "no rule references set blacklist_ipv4" ||
		gotSet != "blacklist_ipv4" || !gotV4 {
		t.Fatalf("v4 banned: reply=%v set=%q v4=%v", d, gotSet, gotV4)
	}
	d = checkReply("2001:db8::10", true, "blacklist_manual_ipv6", ask)
	if d["enforcement"] == nil || gotSet != "blacklist_manual_ipv6" || gotV4 {
		t.Fatalf("v6 banned: reply=%v set=%q v4=%v", d, gotSet, gotV4)
	}

	calls = 0
	plain := map[string]any{"ip": "192.0.2.10", "banned": true, "set": "blacklist_ipv4"}
	if d := checkReply("192.0.2.10", true, "blacklist_ipv4", map[string]any{"ip": "192.0.2.10"}); !reflect.DeepEqual(d, plain) {
		t.Errorf("not asked: reply must stay {ip,banned,set}, got %v", d)
	}
	if d := checkReply("192.0.2.11", false, "", ask); d["enforcement"] != nil {
		t.Errorf("not banned: no class expected, got %v", d)
	}
	if calls != 0 {
		t.Errorf("the ruleset was read %d times for replies that must not read it", calls)
	}
}

func TestAddWhitelistReply_UnknownIsNotAbsent(t *testing.T) {
	d := map[string]any{}
	addWhitelistReply(d, true, "whitelist_ipv4", nil)
	if d["whitelisted"] != true || d["whitelist_set"] != "whitelist_ipv4" || d["whitelist_error"] != nil {
		t.Fatalf("present: %v", d)
	}
	d = map[string]any{}
	addWhitelistReply(d, false, "whitelist_ipv6", nil)
	if d["whitelisted"] != false {
		t.Fatalf("absent: %v", d)
	}
	d = map[string]any{}
	addWhitelistReply(d, false, "", errors.New("whitelist_ipv4 could not be read: set not initialised"))
	if _, has := d["whitelisted"]; has || d["whitelist_error"] == nil {
		t.Fatalf("read error must be whitelist_error, never whitelisted=false: %v", d)
	}
}
