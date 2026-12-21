// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_unban_cidr_v1241_test.go"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1299: `nftban unban <CIDR>` went through the daemon's single-address check, which refuses a CIDR ('invalid IP'); the refusal was reported as 'daemon unavailable' while nftband was running, and no CIDR could be unbanned. Fake IPC client: a CIDR never calls check and is removed by the unban; a daemon that answers (check or unban) with an error is never called 'unavailable'; 'unavailable' only when the request was not delivered. In-memory unit test, reserved documentation IPs, no daemon, no nft."
package main

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/pkg/ipc"
)

// The running daemon's real answer to `check` for a CIDR.
var checkRefusesCIDR = &ipc.Response{Success: false, Error: "invalid IP: 198.51.100.0/24"}

func noKernel(t *testing.T) func(string, bool) (string, bool, error) {
	return func(string, bool) (string, bool, error) {
		t.Error("kernel reader used while the daemon is running")
		return "", false, nil
	}
}

func TestUnbanCIDR_DaemonRunning_IsUnbanned(t *testing.T) {
	for _, cidr := range []string{"198.51.100.0/24", "2001:db8:10::/48"} {
		f := &fakeUnbanIPC{checkResp: checkRefusesCIDR}
		cfg := withUnbanFakes(t, f, noKernel(t))
		if err := cmdUnban(cidr, cfg); err != nil {
			t.Fatalf("%s: running daemon, CIDR held: got %v (the row 1299 bug: 'daemon unavailable')", cidr, err)
		}
		if f.checkCalls != 0 {
			t.Errorf("%s: the single-address check was called %d times for a CIDR", cidr, f.checkCalls)
		}
		if f.unbanCalls != 1 {
			t.Errorf("%s: Unban calls = %d, want 1", cidr, f.unbanCalls)
		}
	}
}

func TestUnbanCIDR_UnbanRefused_NamesTheRealCause(t *testing.T) {
	f := &fakeUnbanIPC{checkResp: checkRefusesCIDR,
		unbanResp: &ipc.Response{Success: false, Error: "refused: method unban is not permitted for role user"}}
	cfg := withUnbanFakes(t, f, noKernel(t))
	err := cmdUnban("198.51.100.0/24", cfg)
	if err == nil || !strings.Contains(err.Error(), "not permitted for role user") {
		t.Fatalf("want the daemon's own reason, got %v", err)
	}
	if strings.Contains(err.Error(), "unavailable") {
		t.Errorf("a daemon that answered is called unavailable: %v", err)
	}
}

func TestUnbanSingle_CheckErrorAnswer_NeverUnavailable(t *testing.T) {
	f := &fakeUnbanIPC{
		checkResp: &ipc.Response{Success: false, Error: "could not read set blacklist_manual_ipv4"},
		unbanResp: &ipc.Response{Success: true, Data: map[string]any{"status": "not_banned"}},
	}
	cfg := withUnbanFakes(t, f, noKernel(t))
	if err := cmdUnban("192.0.2.30", cfg); err != nil {
		t.Fatalf("check error answer + unban 'not_banned': want nil, got %v", err)
	}
	if f.unbanCalls != 1 {
		t.Errorf("Unban calls = %d, want 1 (the unban decides)", f.unbanCalls)
	}
}

func TestUnbanIPCError_OnlyUndeliveredIsUnavailable(t *testing.T) {
	if err := unbanIPCError("x", "192.0.2.31", errDaemonDown); strings.Contains(err.Error(), "unavailable") {
		t.Errorf("a plain error (not ErrNotDelivered) is called unavailable: %v", err)
	}
	f := &fakeUnbanIPC{checkErr: wrapNotDelivered(), unbanErr: wrapNotDelivered()}
	cfg := withUnbanFakes(t, f, noKernel(t))
	if err := cmdUnban("198.51.100.0/24", cfg); err == nil || !strings.Contains(err.Error(), "daemon unavailable") {
		t.Fatalf("undelivered unban: want 'daemon unavailable', got %v", err)
	}
}

func wrapNotDelivered() error { return &wrapped{ipc.ErrNotDelivered} }

type wrapped struct{ e error }

func (w *wrapped) Error() string { return "failed to connect to daemon: " + w.e.Error() }
func (w *wrapped) Unwrap() error { return w.e }
