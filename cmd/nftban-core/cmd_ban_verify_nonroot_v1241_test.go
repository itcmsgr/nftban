// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="cmd_ban_verify_nonroot_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1006: a non-root operator's ban is verified through the daemon's read-only check method (with enforcement), not nft. Member + daemon reports enforced -> ENFORCED (the success banner, rc 0); member + recorded_not_enforced -> RECORDED_NOT_ENFORCED with the daemon's reason; member + no class (older daemon) or verification_failed -> VERIFICATION_FAILED; not found -> 'not found'; query error or refusal -> 'could not be verified' (UNKNOWN is never ABSENT). Fake checker and reserved documentation IP only."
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
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/pkg/ipc"
)

type fakeChecker struct {
	resp *ipc.Response
	err  error
	n    int
}

func (f *fakeChecker) CheckEnforcement(string) (*ipc.Response, error) {
	f.n++
	return f.resp, f.err
}

func asNonRoot(t *testing.T) {
	t.Helper()
	saved := banVerifyEUID
	t.Cleanup(func() { banVerifyEUID = saved })
	banVerifyEUID = func() int { return 1000 }
}

const testIP = "192.0.2.10"

func bannedReply(extra map[string]any) *fakeChecker {
	data := map[string]any{"ip": testIP, "banned": true, "set": "blacklist_manual_ipv4"}
	for k, v := range extra {
		data[k] = v
	}
	return &fakeChecker{resp: &ipc.Response{Success: true, Data: data}}
}

func TestVerifyBan_NonRoot_DaemonReportsEnforced(t *testing.T) {
	asNonRoot(t)
	f := bannedReply(map[string]any{"enforcement": "enforced", "enforcement_detail": "reached from input"})
	set, class, detail, err := verifyBan(f, testIP, "blacklist_manual_ipv4", true)
	if err != nil || f.n != 1 || class != banEnforced || detail != "reached from input" ||
		!strings.Contains(set, "blacklist_manual_ipv4") || !strings.Contains(set, "nftband") {
		t.Fatalf("enforced: set=%q class=%v detail=%q err=%v calls=%d", set, class, detail, err, f.n)
	}
}

func TestVerifyBan_NonRoot_NotEnforcedCarriesReason(t *testing.T) {
	asNonRoot(t)
	f := bannedReply(map[string]any{"enforcement": "recorded_not_enforced", "enforcement_detail": "no rule references set blacklist_manual_ipv4"})
	_, class, detail, err := verifyBan(f, testIP, "blacklist_manual_ipv4", true)
	if err != nil || class != banRecordedNotEnforced || !strings.Contains(detail, "no rule references") {
		t.Fatalf("not enforced: class=%v detail=%q err=%v", class, detail, err)
	}
}

func TestVerifyBan_NonRoot_NoClassOrFailedIsNotVerified(t *testing.T) {
	asNonRoot(t)
	for name, f := range map[string]*fakeChecker{
		"older daemon, no class": bannedReply(nil),
		"verification_failed":    bannedReply(map[string]any{"enforcement": "verification_failed", "enforcement_detail": "cannot read the nftables ruleset"}),
		"unknown class":          bannedReply(map[string]any{"enforcement": "something-new"}),
	} {
		_, class, detail, err := verifyBan(f, testIP, "blacklist_manual_ipv4", true)
		if err != nil || class != banVerificationFailed || detail == "" {
			t.Errorf("%s: must be VERIFICATION_FAILED with a reason, got class=%v detail=%q err=%v", name, class, detail, err)
		}
	}
}

func TestVerifyBan_NonRoot_AbsentAndUnknown(t *testing.T) {
	asNonRoot(t)
	f := &fakeChecker{resp: &ipc.Response{Success: true, Data: map[string]any{"ip": testIP, "banned": false, "set": ""}}}
	if _, _, _, err := verifyBan(f, testIP, "blacklist_manual_ipv4", true); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("absent: err=%v", err)
	}
	for name, f := range map[string]*fakeChecker{
		"transport error": {err: errors.New("connection refused")},
		"role refusal":    {resp: &ipc.Response{Success: false, Error: "refused: method check is not permitted for role suricata"}},
		"nil response":    {},
	} {
		_, class, _, err := verifyBan(f, testIP, "blacklist_manual_ipv4", true)
		if err == nil || class == banEnforced || !strings.Contains(err.Error(), "could not be verified") || strings.Contains(err.Error(), "not found") {
			t.Errorf("%s: must be UNKNOWN (could not be verified), got class=%v err=%v", name, class, err)
		}
	}
}
