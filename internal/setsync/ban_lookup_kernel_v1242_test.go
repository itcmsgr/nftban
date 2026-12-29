// =============================================================================
// NFTBan v1.242 - bans in a large set (kernel arm)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/ban_lookup_kernel_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="v1.242: a timed ban of one address takes the same time in an empty set and in a set of 30000 addresses, and keeps every rule: new, repeated, shorter, longer, permanent, lifted, expired, a missing set, a missing table, and network bans in the interval set. IPv4 and IPv6, real kernel. Runs only as root with NFTBAN_NETNS_KERNEL_TEST=1 in a throwaway network namespace."
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars="NFTBAN_NETNS_KERNEL_TEST"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root (inside a throwaway network namespace)"
// =============================================================================

package setsync

import (
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/nftables"
)

// banSets makes the two ban sets of both families in an empty namespace.
func banSets(t *testing.T) (m *NFTManager, sets map[string]*nftables.Set) {
	t.Helper()
	if os.Getenv("NFTBAN_NETNS_KERNEL_TEST") != "1" || os.Geteuid() != 0 {
		t.Skip("kernel arm: root + NFTBAN_NETNS_KERNEL_TEST=1 inside a throwaway network namespace only")
	}
	m, err := NewNFTManager()
	if err != nil {
		t.Fatal(err)
	}
	conn, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	sets = map[string]*nftables.Set{}
	for _, f := range []struct {
		fam string
		tf  nftables.TableFamily
		sfx string
	}{{"ip", nftables.TableFamilyIPv4, "ipv4"}, {"ip6", nftables.TableFamilyIPv6, "ipv6"}} {
		if err := exec.Command("nft", "list", "table", f.fam, "nftban").Run(); err == nil { // #nosec G204 -- fixed test values
			t.Fatalf("a %s nftban table already exists: refusing (run inside a fresh network namespace)", f.fam)
		}
		nftOut(t, "add", "table", f.fam, "nftban")
		t.Cleanup(func() { _ = exec.Command("nft", "delete", "table", f.fam, "nftban").Run() }) // #nosec G204 -- fixed test values
		nftOut(t, "add", "set", f.fam, "nftban", "blacklist_manual_"+f.sfx, "{ type "+f.sfx+"_addr; flags timeout; }")
		nftOut(t, "add", "set", f.fam, "nftban", "blacklist_"+f.sfx, "{ type "+f.sfx+"_addr; flags interval,timeout; auto-merge; }")
		for _, name := range []string{"blacklist_manual_" + f.sfx, "blacklist_" + f.sfx} {
			s, err := conn.GetSetByName(&nftables.Table{Name: "nftban", Family: f.tf}, name)
			if err != nil {
				t.Fatal(err)
			}
			sets[name] = s
		}
	}
	return m, sets
}

// life says what nft shows for one address: "absent", "permanent" or the seconds of its timeout.
func life(t *testing.T, sfx, set, ip string) string {
	t.Helper()
	fam := map[string]string{"ipv4": "ip", "ipv6": "ip6"}[sfx]
	out, err := exec.Command("nft", "-n", "get", "element", fam, "nftban", set, "{ "+ip+" }").CombinedOutput() // #nosec G204 -- fixed test values
	if err != nil {
		return "absent"
	}
	_, after, timed := strings.Cut(string(out), " expires ")
	if !timed {
		return "permanent"
	}
	d, err := time.ParseDuration(strings.Fields(after)[0])
	if err != nil {
		t.Fatal(err)
	}
	return fmt.Sprint(int(d.Seconds() + 1))
}

func fillSet(t *testing.T, sfx string, n int) {
	t.Helper()
	fam := map[string]string{"ipv4": "ip", "ipv6": "ip6"}[sfx]
	els := make([]string, n)
	for i := range els {
		els[i] = fmt.Sprintf("11.%d.%d.%d", i>>16, i>>8&255, i&255)
		if sfx == "ipv6" {
			els[i] = fmt.Sprintf("2a00:%x::1", i)
		}
	}
	cmd := exec.Command("nft", "-f", "-")
	cmd.Stdin = strings.NewReader("add element " + fam + " nftban blacklist_manual_" + sfx + " { " + strings.Join(els, ", ") + " }\n")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("fill: %v %s", err, out)
	}
}

func TestTimedBanTimeDoesNotGrowWithTheSet_Kernel(t *testing.T) {
	m, sets := banSets(t)
	for _, sfx := range []string{"ipv4", "ipv6"} {
		set, n := sets["blacklist_manual_"+sfx], 0
		median := func() time.Duration {
			var all []time.Duration
			for range 21 {
				n++
				ip := map[string]string{"ipv4": fmt.Sprintf("12.0.0.%d", n), "ipv6": fmt.Sprintf("2a01::%x", n)}[sfx]
				at := time.Now()
				if err := m.AddIPWithTimeout(set, ip, time.Hour); err != nil {
					t.Fatal(err)
				}
				all = append(all, time.Since(at))
			}
			slices.Sort(all)
			return all[len(all)/2]
		}
		empty := median()
		fillSet(t, sfx, 30000)
		full := median()
		t.Logf("%s: median of a timed ban: empty set %v, 30000 addresses %v", sfx, empty, full)
		if full > 4*empty+10*time.Millisecond {
			t.Errorf("%s: a timed ban takes %v with 30000 addresses and %v in an empty set", sfx, full, empty)
		}
	}
}

func TestBanRulesInALargeSet_Kernel(t *testing.T) {
	m, sets := banSets(t)
	for _, f := range []struct {
		sfx, net string
		ip       func(int) string
	}{
		{"ipv4", "12.9.0.0/24", func(i int) string { return fmt.Sprintf("12.0.1.%d", i) }},
		{"ipv6", "2a01:9::/64", func(i int) string { return fmt.Sprintf("2a01:1::%x", i) }},
	} {
		fillSet(t, f.sfx, 5000)
		name := "blacklist_manual_" + f.sfx
		set := sets[name]
		ban := func(i int, seconds int) {
			t.Helper()
			if err := m.AddIPWithTimeout(set, f.ip(i), time.Duration(seconds)*time.Second); err != nil {
				t.Errorf("%s: ban %s for %d s: %v", f.sfx, f.ip(i), seconds, err)
			}
		}
		want := func(what string, i int, life1 string) {
			t.Helper()
			if got := life(t, f.sfx, name, f.ip(i)); got != life1 {
				t.Errorf("%s: %s: %s, want %s", f.sfx, what, got, life1)
			}
		}
		ban(1, 600)
		want("new", 1, "600")
		ban(1, 600)
		want("repeated", 1, "600")
		ban(1, 60)
		want("shorter ban on a longer one", 1, "600")
		ban(1, 3600)
		want("longer ban on a shorter one", 1, "3600")
		ban(1, 0)
		want("permanent on a timed one", 1, "permanent")
		ban(1, 60)
		want("timed on a permanent one", 1, "permanent")
		if err := m.DeleteSetElements(set, []string{f.ip(1)}); err != nil {
			t.Error(err)
		}
		want("lifted", 1, "absent")
		ban(1, 60)
		want("banned again", 1, "60")
		ban(2, 1)
		time.Sleep(1500 * time.Millisecond)
		want("run out", 2, "absent")
		ban(2, 600)
		want("banned after it ran out", 2, "600")
		if got := life(t, f.sfx, name, map[string]string{"ipv4": "11.0.0.7", "ipv6": "2a00:7::1"}[f.sfx]); got != "permanent" {
			t.Errorf("%s: another address of the set changed: %s", f.sfx, got)
		}

		// a network ban goes to the interval set, by its own path
		for _, step := range []struct {
			seconds int
			life    string
		}{{600, "600"}, {60, "600"}, {3600, "3600"}, {0, "permanent"}, {60, "permanent"}} {
			if err := m.AddIPWithTimeout(sets["blacklist_"+f.sfx], f.net, time.Duration(step.seconds)*time.Second); err != nil {
				t.Errorf("network ban %d s: %v", step.seconds, err)
			}
			if got := life(t, f.sfx, "blacklist_"+f.sfx, f.net); got != step.life {
				t.Errorf("%s: network ban of %d s: %s, want %s", f.sfx, step.seconds, got, step.life)
			}
		}

		// a set or a table that is not there is an error, not "absent"
		gone := *set
		gone.Name = "no_such_set"
		if err := m.AddIPWithTimeout(&gone, f.ip(3), time.Minute); err == nil {
			t.Errorf("%s: a ban into a missing set gave no error", f.sfx)
		}
		gone = *set
		gone.Table = &nftables.Table{Name: "no_such_table", Family: set.Table.Family}
		if err := m.AddIPWithTimeout(&gone, f.ip(3), time.Minute); err == nil {
			t.Errorf("%s: a ban into a missing table gave no error", f.sfx)
		}
	}
}
