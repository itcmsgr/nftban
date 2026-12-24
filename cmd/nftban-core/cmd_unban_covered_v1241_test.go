// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="cmd_unban_covered_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: nftban unban said 'UNBANNED ... no longer blocked' for an address that a banned range kept blocking, and 'not currently banned' for one inside a feed range. The result must name what still covers the address, and call it unbanned only after a re-read finds nothing. In-memory unit test with reserved documentation addresses; no daemon, no nft, no firewall change."
package main

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

// seqUnbanIPC answers the first check with before and every later one with after.
type seqUnbanIPC struct {
	fakeUnbanIPC
	before, after map[string]any
}

func (f *seqUnbanIPC) CheckCoverage(string) (*ipc.Response, error) {
	f.checkCalls++
	if f.checkCalls == 1 {
		return &ipc.Response{Success: true, Data: f.before}, nil
	}
	return &ipc.Response{Success: true, Data: f.after}, nil
}

func reply(banned bool, set string, covers ...string) map[string]any {
	list := []any{}
	for _, c := range covers {
		s, r, _ := strings.Cut(c, " ")
		list = append(list, map[string]any{"set": s, "range": r})
	}
	return map[string]any{"banned": banned, "set": set, "covered_by": list}
}

func TestUnban_NamesWhatStillCovers(t *testing.T) {
	const freed = "has been UNBANNED!"
	cases := []struct {
		name, ip, file string
		before, after  map[string]any
		feeds          bool
		unbans         int
		want, never    []string
	}{
		{"range only, IPv4", "192.0.2.5", "192.0.2.0/29\n", reply(false, "", "blacklist_ipv4 192.0.2.0-192.0.2.7"), nil, false, 0,
			[]string{"Nothing was removed", "range 192.0.2.0/29", "nftban unban 192.0.2.0/29", "whitelist add --static 192.0.2.5"}, []string{freed, "not currently banned"}},
		{"range only, IPv6", "2001:db8::5", "2001:db8::/120\n", reply(false, "", "blacklist_ipv6 2001:db8::-2001:db8::ff"), nil, false, 0,
			[]string{"Nothing was removed", "range 2001:db8::/120"}, []string{freed}},
		{"first address of the range", "192.0.2.0", "192.0.2.0/29\n", reply(true, "blacklist_ipv4", "blacklist_ipv4 192.0.2.0-192.0.2.7"), nil, false, 0,
			[]string{"Nothing was removed"}, []string{freed}},
		{"own ban and range; the hole after the delete is not 'free'", "192.0.2.5", "192.0.2.5\n192.0.2.0/29\n",
			reply(true, "blacklist_manual_ipv4", "blacklist_ipv4 192.0.2.0-192.0.2.7"), reply(false, ""), false, 1,
			[]string{"itself was removed, but it is still covered by", "range 192.0.2.0/29"}, []string{freed}},
		{"feed range only", "198.51.100.9", "", reply(false, "", "blacklist_ipv4 198.51.100.0-198.51.100.255"), nil, true, 0,
			[]string{"Nothing was removed", "a threat feed lists it"}, []string{freed, "not currently banned"}},
		{"single feed entry", "198.51.100.9", "", reply(true, "blacklist_ipv4"), reply(false, ""), true, 1,
			[]string{"still covered by", "next feed update loads it again"}, []string{freed}},
		{"kernel range of unknown source", "203.0.113.9", "", reply(false, "", "blacklist_ipv4 203.0.113.0-203.0.113.255"), nil, false, 0,
			[]string{"Nothing was removed", "203.0.113.0-203.0.113.255 (blacklist_ipv4)", "country bans are one possible source"}, []string{freed}},
		{"campaign range", "203.0.113.9", "203.0.113.9\n", reply(true, "blacklist_manual_ipv4", "campaign_prefix_ipv4 203.0.113.0-203.0.113.255"),
			reply(false, "", "campaign_prefix_ipv4 203.0.113.0-203.0.113.255"), false, 1,
			[]string{"HTTP campaign range"}, []string{freed}},
		{"merged neighbours are not a range ban", "192.0.2.10", "192.0.2.10\n192.0.2.11\n",
			reply(true, "blacklist_ipv4", "blacklist_ipv4 192.0.2.10-192.0.2.11"), reply(false, ""), false, 1,
			[]string{freed, "were read again"}, []string{"still covered"}},
		{"own ban only", "192.0.2.10", "192.0.2.10\n", reply(true, "blacklist_manual_ipv4"), reply(false, ""), false, 1,
			[]string{freed, "were read again"}, []string{"still covered"}},
		{"banned again at once", "192.0.2.10", "192.0.2.10\n", reply(true, "blacklist_manual_ipv4"), reply(true, "blacklist_manual_ipv4"), false, 1,
			[]string{"in a ban set again"}, []string{freed}},
		{"coverage not reported by the daemon", "192.0.2.10", "192.0.2.10\n", map[string]any{"banned": true}, map[string]any{"banned": false}, false, 1,
			[]string{"was removed", "Could not verify"}, []string{freed}},
		{"no ban, coverage unreadable", "192.0.2.99", "", map[string]any{"banned": false, "coverage_error": "blacklist_ipv4 could not be read"}, nil, false, 0,
			[]string{"Could not verify", "blacklist_ipv4 could not be read"}, []string{freed, "not currently banned"}},
		{"no ban at all", "192.0.2.99", "", reply(false, ""), nil, false, 0,
			[]string{"not currently banned"}, []string{freed, "covered"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := &seqUnbanIPC{before: c.before, after: c.after}
			cfg := withUnbanFakes(t, &f.fakeUnbanIPC, noKernel(t))
			newUnbanIPC = func() unbanIPC { return f }
			old := unbanInFeeds
			unbanInFeeds = func(string, bool, *nftbanconf.Config) bool { return c.feeds }
			t.Cleanup(func() { unbanInFeeds = old })
			dir := filepath.Join(cfg.ConfigDir, "blacklist.d")
			if err := os.MkdirAll(dir, 0o750); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(dir, "99-manual.conf"), []byte(c.file), 0o600); err != nil {
				t.Fatal(err)
			}
			out := unbanStdout(t, func() {
				// Still banned after the removal is a failure; every other case here is not.
				if err := cmdUnban(c.ip, cfg); (err != nil) != (c.name == "banned again at once") {
					t.Errorf("unexpected result: %v", err)
				}
			})
			if f.unbanCalls != c.unbans {
				t.Errorf("Unban calls = %d, want %d", f.unbanCalls, c.unbans)
			}
			for _, w := range c.want {
				if !strings.Contains(out, w) {
					t.Errorf("missing %q in:\n%s", w, out)
				}
			}
			for _, n := range append(c.never, "no longer blocked by the firewall") {
				if strings.Contains(out, n) {
					t.Errorf("false statement %q in:\n%s", n, out)
				}
			}
		})
	}
}

// storedUnbanIPC counts the requests to remove the stored entry.
type storedUnbanIPC struct {
	seqUnbanIPC
	stored, asked int
}

func (f *storedUnbanIPC) UnpersistBan(string) (*ipc.Response, error) {
	f.asked++
	return &ipc.Response{Success: true, Data: map[string]any{"files_modified": float64(f.stored)}}, nil
}

// An operator who cannot read the blacklist file: the stored ban stayed and returned at the next
// rebuild, while the command said UNBANNED.
func TestUnban_UnreadableFile_AsksNftband(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads every file")
	}
	const cover = "blacklist_ipv4 192.0.2.8-192.0.2.15"
	cases := []struct {
		name          string
		before, after map[string]any
		stored        int
		unbans        int
		want, never   string
	}{
		{"stored and in the kernel", reply(true, "blacklist_manual_ipv4"), reply(false, ""), 1, 1, "has been UNBANNED!", "orphan"},
		{"stored only", reply(false, ""), reply(false, ""), 1, 1, "has been UNBANNED!", "not currently banned"},
		{"kernel only", reply(true, "blacklist_manual_ipv4"), reply(false, ""), 0, 1, "has been UNBANNED!", "Removed from the blacklist files"},
		{"no ban", reply(false, ""), nil, 0, 0, "not currently banned", "UNBANNED!"},
		{"range only", reply(false, "", cover), nil, 0, 0, "Nothing was removed", "UNBANNED!"},
		{"stored, inside a kernel range of unknown origin", reply(true, "blacklist_ipv4", cover), reply(false, ""), 1, 1, "Could not verify", "UNBANNED!"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := &storedUnbanIPC{seqUnbanIPC: seqUnbanIPC{before: c.before, after: c.after}, stored: c.stored}
			cfg := withUnbanFakes(t, &f.fakeUnbanIPC, noKernel(t))
			newUnbanIPC = func() unbanIPC { return f }
			old := unbanInFeeds
			unbanInFeeds = func(string, bool, *nftbanconf.Config) bool { return false }
			t.Cleanup(func() { unbanInFeeds = old })
			dir := filepath.Join(cfg.ConfigDir, "blacklist.d")
			if err := os.MkdirAll(dir, 0o750); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(dir, "99-manual.conf"), []byte("192.0.2.10\n"), 0o000); err != nil {
				t.Fatal(err)
			}
			out := unbanStdout(t, func() {
				if err := cmdUnban("192.0.2.10", cfg); err != nil {
					t.Errorf("unexpected error: %v", err)
				}
			})
			if f.asked != 1 || f.unbanCalls != c.unbans {
				t.Errorf("stored-entry requests = %d (want 1), Unban calls = %d (want %d)", f.asked, f.unbanCalls, c.unbans)
			}
			if !strings.Contains(out, c.want) || strings.Contains(out, c.never) {
				t.Errorf("want %q, never %q, in:\n%s", c.want, c.never, out)
			}
		})
	}
}

func unbanStdout(t *testing.T, fn func()) string {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	old := os.Stdout
	os.Stdout = w
	fn()
	os.Stdout = old
	_ = w.Close()
	b, err := io.ReadAll(r)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}
