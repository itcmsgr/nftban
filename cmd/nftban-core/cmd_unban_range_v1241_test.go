// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="cmd_unban_range_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: nftban unban of a range names the parts that other bans keep blocked, and a kernel range that only the removed entry explained is not called free. In-memory unit test with reserved documentation addresses; no daemon, no nft, no firewall change."
// meta:inventory.privileges="none"
package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

func TestUnbanCIDR_NamesWhatStaysBlocked(t *testing.T) {
	for _, c := range []struct {
		name, status string
		still        []any
		count        float64
		want, never  []string
	}{
		{"all open", "unbanned", nil, 0, []string{"✅ The ban on 198.51.100.0/24 was removed"}, []string{"still cover"}},
		{"in part", "unbanned", []any{"198.51.100.128-198.51.100.255"}, 1, []string{"was removed, but other bans", "   - 198.51.100.128-198.51.100.255"}, []string{"✅ The ban"}},
		{"as a whole", "not_banned", []any{"198.51.100.0-198.51.100.255"}, 1, []string{"was not found, but other bans", "Nothing to delete"}, []string{"✅ The ban", "is not banned"}},
		{"many", "unbanned", []any{"a", "b", "c", "d", "e", "f"}, 40, []string{"   - e\n", "and 35 more"}, []string{"   - f\n"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			data := map[string]any{"status": c.status}
			if c.count > 0 {
				data["still_covered"], data["still_covered_count"] = c.still, c.count
			}
			f := &fakeUnbanIPC{unbanResp: &ipc.Response{Success: true, Data: data}}
			cfg := withUnbanFakes(t, f, noKernel(t))
			out := unbanStdout(t, func() {
				if err := cmdUnban("198.51.100.0/24", cfg); err != nil {
					t.Errorf("unexpected error: %v", err)
				}
			})
			for _, w := range c.want {
				if !strings.Contains(out, w) {
					t.Errorf("missing %q in:\n%s", w, out)
				}
			}
			for _, n := range c.never {
				if strings.Contains(out, n) {
					t.Errorf("unexpected %q in:\n%s", n, out)
				}
			}
		})
	}
}

// Two stored neighbours that a feed lists too: the feed range stays in the kernel.
func TestUnban_KernelRangeStaysAfterTheOwnEntry(t *testing.T) {
	const rng = "blacklist_ipv4 192.0.2.10-192.0.2.11"
	f := &seqUnbanIPC{before: reply(true, "blacklist_manual_ipv4", rng), after: reply(false, "", rng)}
	cfg := withUnbanFakes(t, &f.fakeUnbanIPC, noKernel(t))
	newUnbanIPC = func() unbanIPC { return f }
	old := unbanInFeeds
	unbanInFeeds = func(string, bool, *nftbanconf.Config) bool { return true }
	t.Cleanup(func() { unbanInFeeds = old })
	dir := filepath.Join(cfg.ConfigDir, "blacklist.d")
	if err := os.MkdirAll(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "99-manual.conf"), []byte("192.0.2.10\n192.0.2.11\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	out := unbanStdout(t, func() {
		if err := cmdUnban("192.0.2.10", cfg); err != nil {
			t.Errorf("unexpected error: %v", err)
		}
	})
	if strings.Contains(out, "UNBANNED!") || !strings.Contains(out, "a threat feed lists it") {
		t.Errorf("want still covered by the feed, got:\n%s", out)
	}
}

// oneRequestIPC is an nftband that removes the stored and the kernel entry in one request.
type oneRequestIPC struct {
	seqUnbanIPC
	kernel map[string]any
	refuse string
}

func (f *oneRequestIPC) UnpersistBan(string) (*ipc.Response, error) {
	if f.refuse != "" {
		return &ipc.Response{Success: false, Error: f.refuse}, nil
	}
	return &ipc.Response{Success: true, Data: map[string]any{"files_modified": 1.0, "unban": f.kernel}}, nil
}

func TestUnban_StoredBanIsOneRequest(t *testing.T) {
	still := map[string]any{"status": "unbanned", "still_covered": []any{"192.0.2.128-192.0.2.255"}, "still_covered_count": 1.0}
	for _, c := range []struct {
		name, ip, refuse, want string
		kernel                 map[string]any
		fails                  bool
	}{
		{"address", "192.0.2.10", "", "has been UNBANNED!", map[string]any{"status": "unbanned"}, false},
		{"range", "192.0.2.0/24", "", "✅ The ban on 192.0.2.0/24 was removed", map[string]any{"status": "unbanned"}, false},
		{"range, in part", "192.0.2.0/24", "", "   - 192.0.2.128-192.0.2.255", still, false},
		{"refused", "192.0.2.0/24", "country lists: permission denied; its stored entry was put back; if part of it is open now, nftban sync blocks it again", "", nil, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			f := &oneRequestIPC{seqUnbanIPC: seqUnbanIPC{before: reply(true, "blacklist_manual_ipv4"), after: reply(false, "")}, kernel: c.kernel, refuse: c.refuse}
			cfg := withUnbanFakes(t, &f.fakeUnbanIPC, noKernel(t))
			newUnbanIPC = func() unbanIPC { return f }
			dir := filepath.Join(cfg.ConfigDir, "blacklist.d")
			if err := os.MkdirAll(dir, 0o750); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(dir, "99-manual.conf"), []byte(c.ip+"\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			var err error
			out := unbanStdout(t, func() { err = cmdUnban(c.ip, cfg) })
			if (err != nil) != c.fails || (c.fails && !strings.Contains(err.Error(), c.refuse)) {
				t.Errorf("error = %v", err)
			}
			if !strings.Contains(out, c.want) || (c.fails && (strings.Contains(out, "was removed") || strings.Contains(out, "UNBANNED!"))) {
				t.Errorf("want %q in:\n%s", c.want, out)
			}
			if f.unbanCalls != 0 {
				t.Errorf("a second kernel request was sent (%d)", f.unbanCalls)
			}
		})
	}
}
