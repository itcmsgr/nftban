// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_ban_persist_after_accept_v1241_test.go"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 owner decision (A1 finding): `nftban ban` wrote blacklist.d/99-manual.conf (PersistBan) BEFORE nftband refused the ban (class gate, never-ban exempt), so a refused address stayed in the file. Fake daemon: a refused ban never calls PersistBan; an accepted permanent ban is persisted once, after Ban; a persist failure after an accepted ban is an error that says the address is in nftables but not saved. In-memory unit test, reserved documentation IPs, no daemon, no nft."
package main

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

type fakeBanIPC struct {
	banResp     *ipc.Response
	persistResp *ipc.Response
	calls       []string
}

func (f *fakeBanIPC) Ban(string, int, string, string) (*ipc.Response, error) {
	f.calls = append(f.calls, "ban")
	return f.banResp, nil
}
func (f *fakeBanIPC) PersistBan(string, string, string) (*ipc.Response, error) {
	f.calls = append(f.calls, "persist")
	if f.persistResp != nil {
		return f.persistResp, nil
	}
	return &ipc.Response{Success: true, Data: map[string]any{"filename": "99-manual.conf"}}, nil
}
func (f *fakeBanIPC) CheckEnforcement(ip string) (*ipc.Response, error) {
	return &ipc.Response{Success: true, Data: map[string]any{"ip": ip, "banned": true,
		"set": "blacklist_manual_ipv4", "enforcement": "enforced", "enforcement_detail": "test"}}, nil
}

func withBanFakes(t *testing.T, f *fakeBanIPC) *nftbanconf.Config {
	t.Helper()
	oldIPC, oldPriv, oldEUID, oldGeo := newBanIPC, banPrivilegeCheck, banVerifyEUID, banGeoLookup
	newBanIPC = func() banIPC { return f }
	banPrivilegeCheck = func() error { return nil }
	banVerifyEUID = func() int { return 1000 } // verify through the (fake) daemon
	banGeoLookup = func(string) (string, string) { return "unknown", "unknown" }
	t.Cleanup(func() {
		newBanIPC, banPrivilegeCheck, banVerifyEUID, banGeoLookup = oldIPC, oldPriv, oldEUID, oldGeo
	})
	return &nftbanconf.Config{ConfigDir: t.TempDir(), LogDir: t.TempDir()}
}

func TestBan_Refused_IsNeverPersisted(t *testing.T) {
	for _, refusal := range []string{
		"refused: never-ban exempt: 192.0.2.50 is a documentation address",
		"IP 192.0.2.50 is whitelisted, cannot ban",
	} {
		f := &fakeBanIPC{banResp: &ipc.Response{Success: false, Error: refusal}}
		cfg := withBanFakes(t, f)
		err := cmdBan("192.0.2.50", "test", "", 0, cfg)
		if err == nil {
			t.Fatalf("refused ban returned nil")
		}
		if strings.Join(f.calls, ",") != "ban" {
			t.Errorf("refused ban: calls = %v, want [ban] only (the bug: persist before the refusal)", f.calls)
		}
	}
}

func TestBan_AcceptedPermanent_PersistedAfterBan(t *testing.T) {
	f := &fakeBanIPC{banResp: &ipc.Response{Success: true, Data: map[string]any{"status": "banned"}}}
	cfg := withBanFakes(t, f)
	if err := cmdBan("192.0.2.51", "test", "", 0, cfg); err != nil {
		t.Fatalf("accepted permanent ban: %v", err)
	}
	if strings.Join(f.calls, ",") != "ban,persist" {
		t.Errorf("calls = %v, want [ban persist]", f.calls)
	}
}

func TestBan_PersistFailsAfterAccept_SaysNotSaved(t *testing.T) {
	f := &fakeBanIPC{banResp: &ipc.Response{Success: true},
		persistResp: &ipc.Response{Success: false, Error: "write failed"}}
	cfg := withBanFakes(t, f)
	err := cmdBan("192.0.2.53", "test", "", 0, cfg)
	if err == nil || !strings.Contains(err.Error(), "not saved") {
		t.Fatalf("want a 'not saved' error, got %v", err)
	}
}
