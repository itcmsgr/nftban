// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="cmd_ban_verify_nonroot_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1006: a non-root operator's ban is verified through the daemon's read-only check method, not nft. Membership found -> verified with the set name; not found -> 'not found'; query error or refusal -> 'could not be verified' (UNKNOWN is never ABSENT); the enforcement step for a non-root caller is VERIFICATION_FAILED with the reason stated (the v1.228.0 contract: only ENFORCED permits the success banner). Fake checker and reserved documentation IP only."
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

func (f *fakeChecker) Check(string) (*ipc.Response, error) { f.n++; return f.resp, f.err }

func asNonRoot(t *testing.T) {
	t.Helper()
	saved := banVerifyEUID
	t.Cleanup(func() { banVerifyEUID = saved })
	banVerifyEUID = func() int { return 1000 }
}

func TestVerifyBanMembership_NonRootUsesDaemonCheck(t *testing.T) {
	asNonRoot(t)
	const ip = "192.0.2.10"

	f := &fakeChecker{resp: &ipc.Response{Success: true, Data: map[string]any{"ip": ip, "banned": true, "set": "blacklist_manual_ipv4"}}}
	set, err := verifyBanMembership(f, ip, "blacklist_manual_ipv4", true)
	if err != nil || f.n != 1 || !strings.Contains(set, "blacklist_manual_ipv4") || !strings.Contains(set, "nftband") {
		t.Fatalf("member: set=%q err=%v calls=%d", set, err, f.n)
	}

	f = &fakeChecker{resp: &ipc.Response{Success: true, Data: map[string]any{"ip": ip, "banned": false, "set": ""}}}
	if _, err := verifyBanMembership(f, ip, "blacklist_manual_ipv4", true); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("absent: err=%v", err)
	}

	for name, f := range map[string]*fakeChecker{
		"transport error": {err: errors.New("connection refused")},
		"role refusal":    {resp: &ipc.Response{Success: false, Error: "refused: method check is not permitted for role suricata"}},
		"nil response":    {},
	} {
		_, err := verifyBanMembership(f, ip, "blacklist_manual_ipv4", true)
		if err == nil || !strings.Contains(err.Error(), "could not be verified") || strings.Contains(err.Error(), "not found") {
			t.Errorf("%s: must be UNKNOWN (could not be verified), got %v", name, err)
		}
	}
}

func TestEvaluateBanEnforcementAs_NonRootStatesWhy(t *testing.T) {
	asNonRoot(t)
	class, detail := evaluateBanEnforcementAs("blacklist_manual_ipv4", true)
	if class != banVerificationFailed || !strings.Contains(detail, "without root as of v1.241") {
		t.Fatalf("non-root enforcement: class=%v detail=%q", class, detail)
	}
}
