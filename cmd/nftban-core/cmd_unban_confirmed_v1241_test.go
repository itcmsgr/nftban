// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="cmd_unban_confirmed_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: nftban unban says UNBANNED and exits 0 only when the stored entry and the kernel entry are both confirmed gone. Fake daemon: it removes no stored entry, refuses the removal, or cannot answer the check after it. In-memory unit test with reserved documentation addresses; no daemon, no nft, no firewall change."
package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/pkg/ipc"
)

// confirmIPC is a daemon whose file removal and second check can fail.
type confirmIPC struct {
	storedUnbanIPC
	refuse    string // UnpersistBan answers with this error
	recheckEr error  // the check after the removal fails
}

func (f *confirmIPC) UnpersistBan(ip string) (*ipc.Response, error) {
	if f.refuse != "" {
		return &ipc.Response{Success: false, Error: f.refuse}, nil
	}
	return f.storedUnbanIPC.UnpersistBan(ip)
}

func (f *confirmIPC) CheckCoverage(ip string) (*ipc.Response, error) {
	if f.checkCalls > 0 && f.recheckEr != nil {
		return nil, f.recheckEr
	}
	return f.seqUnbanIPC.CheckCoverage(ip)
}

func TestUnban_UnbannedOnlyWhenBothRemovalsAreConfirmed(t *testing.T) {
	refused := &ipc.Response{Success: false, Error: "nft delete failed"}
	for _, fam := range []struct{ ip, set string }{{"192.0.2.10", "blacklist_manual_ipv4"}, {"2001:db8::10", "blacklist_manual_ipv6"}} {
		for _, c := range []struct {
			name    string
			f       confirmIPC
			unbanR  *ipc.Response
			unbans  int
			wantErr string // "" = UNBANNED, no error
		}{
			{"both removed", confirmIPC{storedUnbanIPC: storedUnbanIPC{stored: 1}}, nil, 1, ""},
			{"nftband removed no stored entry", confirmIPC{}, nil, 0, "still in"},
			{"nftband refuses the file removal", confirmIPC{refuse: "read-only file system"}, nil, 0, "read-only file system"},
			{"nftband refuses the kernel removal", confirmIPC{storedUnbanIPC: storedUnbanIPC{stored: 1}}, refused, 1, "stored entry was removed, the kernel entry may remain"},
			{"the kernel cannot be read again", confirmIPC{storedUnbanIPC: storedUnbanIPC{stored: 1}, recheckEr: errors.New("connection refused")}, nil, 1, "could not be read again"},
		} {
			t.Run(fam.ip+" "+c.name, func(t *testing.T) {
				f := c.f
				f.before, f.after, f.unbanResp = reply(true, fam.set), reply(false, ""), c.unbanR
				cfg := withUnbanFakes(t, &f.fakeUnbanIPC, noKernel(t))
				newUnbanIPC = func() unbanIPC { return &f }
				dir := filepath.Join(cfg.ConfigDir, "blacklist.d")
				if err := os.MkdirAll(dir, 0o750); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(dir, "99-manual.conf"), []byte(fam.ip+"\n"), 0o600); err != nil {
					t.Fatal(err)
				}
				var err error
				out := unbanStdout(t, func() { err = cmdUnban(fam.ip, cfg) })
				if (err == nil) != (c.wantErr == "") || (err != nil && !strings.Contains(err.Error(), c.wantErr)) {
					t.Errorf("error = %v, want %q", err, c.wantErr)
				}
				if strings.Contains(out, "UNBANNED!") != (c.wantErr == "") {
					t.Errorf("want UNBANNED = %v in:\n%s", c.wantErr == "", out)
				}
				if f.unbanCalls != c.unbans {
					t.Errorf("kernel removals = %d, want %d", f.unbanCalls, c.unbans)
				}
			})
		}
	}
}
