// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="sync_large_import_netns_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: a full sync loads 20000 IPv4 and 10000 IPv6 addresses of blacklist.d exactly and answers applied; bans and unbans made during the import are kept, also permanent ones, with their lifetime, and none waits long; an import that the kernel stops in the middle answers partial, keeps every ban and is completed by the next sync. The real sync handler and real nftables in a private network namespace; no traffic."
// meta:inventory.privileges="CAP_NET_ADMIN inside a private network and mount namespace"
package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/nftbackend"
	"github.com/itcmsgr/nftban/internal/ruleset"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

// importIP is address n of a group.
func importIP(v6 bool, group, n int) string {
	if v6 {
		return fmt.Sprintf("2a0b:%x:%x::1", group, n+1)
	}
	return fmt.Sprintf("11.%d.%d.%d", group, n>>8, n&255)
}

func importList(group, v4, v6 int) string {
	var b strings.Builder
	for n := range v4 {
		b.WriteString(importIP(false, group, n) + "\n")
	}
	for n := range v6 {
		b.WriteString(importIP(true, group, n) + "\n")
	}
	return b.String()
}

func liveAddresses(t *testing.T) map[string]ruleset.Element {
	t.Helper()
	out := map[string]ruleset.Element{}
	for _, s := range [][2]string{{"ip", "blacklist_manual_ipv4"}, {"ip6", "blacklist_manual_ipv6"}} {
		els, err := ruleset.NftSetReader(s[0], s[1])
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range els {
			out[e.Key] = e
		}
	}
	return out
}

// newImportHost is newUnreadHost with the two sets of single addresses as the schema has them (room for
// size addresses, 0 = no limit).
func newImportHost(t *testing.T, size int) *unreadHost {
	t.Helper()
	h := newUnreadHost(t)
	limit := ""
	if size > 0 {
		limit = fmt.Sprintf(" size %d;", size)
	}
	for _, s := range [][3]string{{"ip", "blacklist_manual_ipv4", "ipv4_addr"}, {"ip6", "blacklist_manual_ipv6", "ipv6_addr"}} {
		_ = exec.Command("nft", "delete", "set", s[0], "nftban", s[1]).Run()                                                                                // #nosec G204 -- fixed test values
		if out, err := exec.Command("nft", "add", "set", s[0], "nftban", s[1], "{ type "+s[2]+"; flags timeout;"+limit+" }").CombinedOutput(); err != nil { // #nosec G204 -- fixed test values
			t.Fatalf("%v %s", err, out)
		}
	}
	h.d.backend = nftbackend.New()
	return h
}

func (h *unreadHost) banFor(ip string, seconds int) {
	h.t.Helper()
	res, err := h.d.backend.Ban(h.d.ctx, nftbackend.BanRequest{IP: ip, Timeout: seconds, Source: "loginmon"})
	if err != nil || !res.Success || res.Exempt {
		h.t.Errorf("ban %s: %+v %v", ip, res, err)
	}
}

func TestFullSyncLoadsALargeListOfAddresses(t *testing.T) {
	h := newImportHost(t, 0)
	h.write("blacklist.d/60-import.conf", importList(20, 20000, 10000))
	start := time.Now()
	for _, v6 := range []bool{false, true} {
		h.banFor(importIP(v6, 50, 1), 3600) // not in the list
		h.banFor(importIP(v6, 20, 5), 3600) // in the list: becomes permanent
		h.banFor(importIP(v6, 50, 2), 0)
	}
	check := func(when string) {
		t.Helper()
		live := liveAddresses(t)
		if len(live) != 30004 {
			t.Errorf("%s: %d addresses in the kernel, want 30004", when, len(live))
		}
		missing := 0
		for _, ip := range strings.Fields(importList(20, 20000, 10000)) {
			if e, ok := live[ip]; !ok || e.HasTimeout {
				missing++
			}
		}
		if missing > 0 {
			t.Errorf("%s: %d addresses of the list missing or not permanent", when, missing)
		}
		for _, v6 := range []bool{false, true} {
			if e, ok := live[importIP(v6, 50, 1)]; !ok || !e.HasTimeout || e.Remaining < time.Hour-time.Since(start)-5*time.Second {
				t.Errorf("%s: timed ban: present=%v %+v", when, ok, e)
			}
			if e, ok := live[importIP(v6, 50, 2)]; !ok || e.HasTimeout {
				t.Errorf("%s: permanent ban: present=%v %+v", when, ok, e)
			}
		}
		if white, err := ruleset.NftSetReader("ip", "whitelist_ipv4"); err != nil || len(white) != 1 || white[0].Key != "9.9.9.9" {
			t.Errorf("%s: whitelist %v %v, want 9.9.9.9", when, white, err)
		}
	}
	for _, round := range []string{"first sync", "second sync"} {
		at := time.Now()
		effect, why := h.sync()
		t.Logf("%s: %v", round, time.Since(at))
		if effect != string(ipc.EffectApplied) {
			t.Errorf("%s: effect %q (%s), want applied", round, effect, why)
		}
		check(round)
	}
}

func TestBansAndUnbansDuringALargeImport(t *testing.T) {
	h := newImportHost(t, 0)
	h.write("blacklist.d/60-import.conf", importList(20, 40000, 20000))
	const each = 60
	stored := func(from int) { // bans on disk; those before from are lifted
		var b strings.Builder
		for n := from; n < each; n++ {
			b.WriteString(importIP(false, 60, n) + "\n" + importIP(true, 60, n) + "\n")
		}
		h.write("70-old.new", b.String())
		if err := os.Rename(filepath.Join(h.cfg, "70-old.new"), filepath.Join(h.cfg, "blacklist.d/70-old.conf")); err != nil {
			t.Error(err)
		}
	}
	stored(0)
	done := make(chan [2]string, 1)
	at := time.Now()
	go func() {
		effect, why := h.sync()
		done <- [2]string{effect, why}
	}()
	var slowest time.Duration
	timed := func(f func()) {
		s := time.Now()
		f()
		if d := time.Since(s); d > slowest {
			slowest = d
		}
	}
	during := 0
	var result [2]string
	for n := range each {
		stored(n + 1)
		for _, v6 := range []bool{false, true} {
			timed(func() {
				if _, err := h.d.backend.Unban(h.d.ctx, nftbackend.UnbanRequest{IP: importIP(v6, 60, n)}); err != nil {
					t.Errorf("unban: %v", err)
				}
			})
			timed(func() { h.banFor(importIP(v6, 50, n), 3600) })
			timed(func() { h.banFor(importIP(v6, 51, n), 0) })
		}
		select {
		case result = <-done:
		default:
			if result[0] == "" {
				during++
			}
		}
	}
	if result[0] == "" {
		result = <-done
	}
	t.Logf("import %v; %d of %d rounds of bans and unbans during it; the slowest took %v", time.Since(at), during, each, slowest)
	if during == 0 {
		t.Error("nothing ran during the import: the test proves nothing")
	}
	if result[0] != string(ipc.EffectApplied) {
		t.Errorf("effect %q (%s), want applied", result[0], result[1])
	}
	if slowest > 3*time.Second {
		t.Errorf("a ban or an unban took %v during the import", slowest)
	}
	live := liveAddresses(t)
	back, lost, wrong := 0, 0, 0
	for n := range each {
		for _, v6 := range []bool{false, true} {
			if _, ok := live[importIP(v6, 60, n)]; ok {
				back++
			}
			for group, wantTimed := range map[int]bool{50: true, 51: false} {
				if e, ok := live[importIP(v6, group, n)]; !ok {
					lost++
				} else if e.HasTimeout != wantTimed {
					wrong++
				}
			}
		}
	}
	if back+lost+wrong > 0 || len(live) != 60000+4*each {
		t.Errorf("%d unbanned addresses came back, %d bans lost, %d with a wrong lifetime; %d addresses, want %d", back, lost, wrong, len(live), 60000+4*each)
	}
}

func TestImportThatStopsInTheMiddle(t *testing.T) {
	h := newImportHost(t, 3000) // room for the 500 bans and 2500 addresses more
	for n := range 500 {
		h.banFor(importIP(false, 50, n), 3600)
		h.banFor(importIP(true, 50, n), 3600)
	}
	h.write("blacklist.d/60-import.conf", importList(20, 2900, 2900))
	effect, why := h.sync()
	if effect != string(ipc.EffectPartial) || !strings.Contains(why, "blacklist_manual_ipv4_") || !strings.Contains(why, "blacklist_manual_ipv6_") {
		t.Errorf("effect %q (%s), want partial with both sets", effect, why)
	}
	live := liveAddresses(t)
	loaded := len(live) - 1000
	for n := range 500 {
		for _, v6 := range []bool{false, true} {
			if e, ok := live[importIP(v6, 50, n)]; !ok || !e.HasTimeout {
				t.Fatalf("ban %s is gone or permanent after the failed import", importIP(v6, 50, n))
			}
		}
	}
	if loaded == 0 || loaded >= 5800 {
		t.Errorf("%d addresses of the list loaded, want a part of them", loaded)
	}
	t.Logf("stopped with %d of 5800 loaded: %s", loaded, why)
	for n := range 500 {
		for _, v6 := range []bool{false, true} {
			if _, err := h.d.backend.Unban(h.d.ctx, nftbackend.UnbanRequest{IP: importIP(v6, 50, n)}); err != nil {
				t.Fatal(err)
			}
		}
	}
	if effect, why := h.sync(); effect != string(ipc.EffectApplied) {
		t.Errorf("next sync: effect %q (%s), want applied", effect, why)
	}
	if n := len(liveAddresses(t)); n != 5800 {
		t.Errorf("next sync: %d addresses, want 5800", n)
	}
}
