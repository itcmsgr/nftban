// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="sync_network_bans_netns_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: network bans, timed and permanent, and unbans that the daemon accepts while full syncs run are all in force afterwards, for both families: no accepted ban is lost, no timed ban becomes permanent or gets a new lifetime, no unbanned network comes back. A list load by load_cidrs keeps the timed bans too. The real sync handler and real nftables in a private network namespace; no traffic."
// meta:inventory.privileges="CAP_NET_ADMIN inside a private network and mount namespace"
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/nftbackend"
	"github.com/itcmsgr/nftban/internal/ruleset"
)

// raceNet is network n of a group; the networks have a gap, so nftables never joins two of them.
func raceNet(v6 bool, group, n int) string {
	if v6 {
		return fmt.Sprintf("2a0b:%x:%x::/64", group, n*2+1)
	}
	return fmt.Sprintf("11.%d.%d.%d/28", group, n/4, n%4*64)
}

func liveBans(t *testing.T) map[string]ruleset.Element {
	t.Helper()
	out := map[string]ruleset.Element{}
	for _, s := range [][2]string{{"ip", "blacklist_ipv4"}, {"ip6", "blacklist_ipv6"}} {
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

func TestFullSyncKeepsNetworkBansMadeMeanwhile(t *testing.T) {
	h := newUnreadHost(t)
	var list strings.Builder
	for n := 0; n < 1000; n++ { // enough elements that a sync takes a while
		for g := 20; g < 32; g++ {
			fmt.Fprintf(&list, "%s\n%s\n", raceNet(false, g, n), raceNet(true, g, n))
		}
	}
	h.write("blacklist.d/60-import.conf", list.String())
	const lifetime = 3600
	ban := func(ip string, timeout int) bool {
		res, err := h.d.backend.Ban(h.d.ctx, nftbackend.BanRequest{IP: ip, Timeout: timeout, Source: "loginmon"})
		if err != nil || !res.Success || res.Exempt {
			t.Errorf("ban %s: %+v %v", ip, res, err)
			return false
		}
		return true
	}
	unban := func(ip string) {
		if _, err := h.d.backend.Unban(h.d.ctx, nftbackend.UnbanRequest{IP: ip}); err != nil {
			t.Errorf("unban %s: %v", ip, err)
		}
	}
	const stored = 40 // permanent bans that are in the file before the first sync and are unbanned later
	for n := 0; n < stored; n++ {
		h.write(fmt.Sprintf("blacklist.d/70-old-%d.conf", n), raceNet(false, 60, n)+"\n"+raceNet(true, 60, n)+"\n")
	}
	h.sync()

	var done atomic.Bool
	var wg sync.WaitGroup
	start := time.Now()
	present, absent, timed := map[string]bool{}, map[string]bool{}, map[string]bool{}
	wg.Add(1)
	go func() {
		defer wg.Done()
		for n := 0; !done.Load() && n < 1000; n++ {
			for _, v6 := range []bool{false, true} {
				keep, drop, perm := raceNet(v6, 50, n), raceNet(v6, 51, n), raceNet(v6, 52, n)
				if ban(keep, lifetime) {
					present[keep], timed[keep] = true, true
				}
				if ban(drop, lifetime) {
					unban(drop)
					absent[drop] = true
				}
				if ban(perm, 0) { // the command stores it with a second request
					h.write(fmt.Sprintf("blacklist.d/80-new-%d-%v.conf", n, v6), perm+"\n")
					present[perm] = true
				}
			}
			if n < stored {
				if err := os.Remove(filepath.Join(h.cfg, fmt.Sprintf("blacklist.d/70-old-%d.conf", n))); err != nil {
					t.Error(err)
				}
				for _, v6 := range []bool{false, true} {
					unban(raceNet(v6, 60, n))
					absent[raceNet(v6, 60, n)] = true
				}
			}
			time.Sleep(5 * time.Millisecond)
		}
	}()
	for i := 0; i < 8; i++ {
		h.sync()
		live := liveBans(t) // directly after each sync, not only at the end
		if len(live) < 24000 {
			t.Fatalf("round %d: only %d elements in the kernel", i, len(live))
		}
	}
	done.Store(true)
	wg.Wait()
	live := liveBans(t)
	lost, back, wrong := 0, 0, 0
	for ip := range present {
		e, ok := live[ip]
		if !ok {
			lost++
		} else if e.HasTimeout != timed[ip] || (timed[ip] && (e.Remaining > lifetime*time.Second || e.Remaining < (lifetime-60)*time.Second-time.Since(start))) {
			wrong++
			t.Errorf("%s: timeout %v, %v left", ip, e.HasTimeout, e.Remaining)
		}
	}
	for ip := range absent {
		if _, ok := live[ip]; ok {
			back++
		}
	}
	t.Logf("%d bans kept, %d lost; %d unbanned, %d came back; %d with a wrong lifetime", len(present)-lost, lost, len(absent), back, wrong)
	if lost > 0 || back > 0 {
		t.Errorf("lost %d of %d accepted bans, %d of %d unbanned networks came back", lost, len(present), back, len(absent))
	}
	h.sync()
	live = liveBans(t)
	for ip := range present {
		if _, ok := live[ip]; !ok {
			t.Errorf("after one more sync: %s is gone", ip)
		}
	}
}

func TestLoadCIDRsKeepsTimedNetworkBans(t *testing.T) {
	h := newUnreadHost(t)
	h.sync()
	for _, v6 := range []bool{false, true} {
		if _, err := h.d.backend.Ban(h.d.ctx, nftbackend.BanRequest{IP: raceNet(v6, 50, 1), Timeout: 600, Source: "loginmon"}); err != nil {
			t.Fatal(err)
		}
	}
	list := [2]string{raceNet(false, 20, 1), raceNet(true, 20, 1)}
	if resp := h.d.loadCIDRsIntoSets("blacklist", list[:1], list[1:], false); !resp.Success {
		t.Fatalf("load: %+v", resp)
	}
	h.want("loaded list", list, true)
	h.want("timed ban", [2]string{raceNet(false, 50, 1), raceNet(true, 50, 1)}, true)
	if resp := h.d.loadCIDRsIntoSets("blacklist", nil, nil, true); !resp.Success {
		t.Fatalf("empty: %+v", resp)
	}
	h.want("explicit empty", [2]string{raceNet(false, 50, 1), raceNet(true, 50, 1)}, false)
}
