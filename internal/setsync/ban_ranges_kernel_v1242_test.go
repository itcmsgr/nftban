// =============================================================================
// NFTBan v1.242 - ban_ranges_kernel_v1242_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ban_ranges_kernel_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-25"
// meta:description="Against a real kernel, IPv4 and IPv6: a permanent network ban stays when a timed one that is next to it, inside it or around it ends, in both orders, through the set replace of a sync, and among 120000 other elements; an unban of a network leaves its neighbours; an ended range does not match packets any more. Only exported functions are used, so that the same file runs on an older tree. Runs only as root with NFTBAN_NETNS_KERNEL_TEST=1 in a throwaway network namespace."
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars="NFTBAN_NETNS_KERNEL_TEST"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root for the kernel arm (inside a throwaway network namespace)"
// =============================================================================

package setsync

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/google/nftables"
)

type banFam struct {
	fam, name, set string
	family         nftables.TableFamily
	v4             bool
	perm           string   // the permanent network
	permIPs        []string // all of its addresses, or its ends
	timed          map[string]string
	outside        map[string]string // an address that only the timed ban covers
	many           func(i int) string
}

var banFams = []banFam{
	{fam: "ip", name: "ipv4", set: "blacklist_ipv4", family: nftables.TableFamilyIPv4, v4: true,
		perm: "45.33.32.52/30", permIPs: []string{"45.33.32.52", "45.33.32.53", "45.33.32.54", "45.33.32.55"},
		timed:   map[string]string{"before": "45.33.32.50/31", "behind": "45.33.32.56/31", "inside": "45.33.32.54/31", "around": "45.33.32.48/28", "same": "45.33.32.52/30"},
		outside: map[string]string{"before": "45.33.32.51", "behind": "45.33.32.56", "around": "45.33.32.58"},
		many:    func(i int) string { return fmt.Sprintf("60.%d.%d.%d/31", i>>14&255, i>>6&255, i<<2&255) }},
	{fam: "ip6", name: "ipv6", set: "blacklist_ipv6", family: nftables.TableFamilyIPv6,
		perm: "2600:3c01::f03c:9100/120", permIPs: []string{"2600:3c01::f03c:9100", "2600:3c01::f03c:91ff"},
		timed:   map[string]string{"before": "2600:3c01::f03c:9000/120", "behind": "2600:3c01::f03c:9200/120", "inside": "2600:3c01::f03c:9180/121", "around": "2600:3c01::f03c:9000/118", "same": "2600:3c01::f03c:9100/120"},
		outside: map[string]string{"before": "2600:3c01::f03c:90ff", "behind": "2600:3c01::f03c:9200", "around": "2600:3c01::f03c:9300"},
		many:    func(i int) string { return fmt.Sprintf("2600:%x:%x::/48", 0x4000+i>>15, i<<1&0xffff) }},
}

func banKernel(t *testing.T) *NFTManager {
	t.Helper()
	if os.Getenv("NFTBAN_NETNS_KERNEL_TEST") != "1" || os.Geteuid() != 0 {
		t.Skip("kernel arm: root + NFTBAN_NETNS_KERNEL_TEST=1 inside a throwaway network namespace only")
	}
	scriptTempDir = t.TempDir()
	m, err := NewNFTManager()
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// freshBanSet makes an empty set as the shipped ruleset declares it.
func freshBanSet(t *testing.T, m *NFTManager, f banFam) *nftables.Set {
	t.Helper()
	typ := "ipv4_addr"
	if !f.v4 {
		typ = "ipv6_addr"
	}
	c := exec.Command("nft", "-f", "-")
	c.Stdin = strings.NewReader("add table " + f.fam + " nftban\ndelete table " + f.fam + " nftban\nadd table " + f.fam + " nftban\n" +
		"add set " + f.fam + " nftban " + f.set + " { type " + typ + "; flags interval,timeout; auto-merge; }\n")
	if out, err := c.CombinedOutput(); err != nil {
		t.Fatalf("set: %v %s", err, out)
	}
	t.Cleanup(func() { _ = exec.Command("nft", "delete", "table", f.fam, "nftban").Run() })
	s, err := m.FindSetInTable(&nftables.Table{Name: "nftban", Family: f.family}, f.set)
	if err != nil || s == nil {
		t.Fatalf("set not found: %v", err)
	}
	return s
}

func inBanSet(f banFam, ip string) bool {
	return exec.Command("nft", "get", "element", f.fam, "nftban", f.set, "{ "+ip+" }").Run() == nil
}

func listBanSet(f banFam) string {
	out, _ := exec.Command("nft", "list", "set", f.fam, "nftban", f.set).CombinedOutput()
	if len(out) > 1500 {
		out = out[:1500]
	}
	return string(out)
}

func TestPermanentNetworkBanSurvivesTimed_Kernel(t *testing.T) {
	m := banKernel(t)
	const life = 2 * time.Second
	for _, f := range banFams {
		for where, timed := range f.timed {
			for _, way := range []string{"permanent first", "timed first", "sync"} {
				t.Run(f.name+"/"+where+"/"+way, func(t *testing.T) {
					set := freshBanSet(t, m, f)
					var err error
					switch way {
					case "permanent first":
						if err = m.AddIPWithTimeout(set, f.perm, 0); err == nil {
							err = m.AddIPWithTimeout(set, timed, life)
						}
					case "timed first":
						if err = m.AddIPWithTimeout(set, timed, life); err == nil {
							err = m.AddIPWithTimeout(set, f.perm, 0)
						}
					case "sync":
						err = m.ReplaceCIDRUnion(set, []string{f.perm, f.many(1), timed + " timeout 2s"})
					}
					if err != nil {
						t.Fatal(err)
					}
					for _, ip := range append([]string{}, f.permIPs...) {
						if !inBanSet(f, ip) {
							t.Fatalf("%s is not banned at once:\n%s", ip, listBanSet(f))
						}
					}
					if ip := f.outside[where]; ip != "" && !inBanSet(f, ip) {
						t.Fatalf("the timed ban of %s is not in the set:\n%s", ip, listBanSet(f))
					}
					time.Sleep(life + time.Second)
					for _, ip := range f.permIPs {
						if !inBanSet(f, ip) {
							t.Errorf("the permanent ban of %s ended with the timed one:\n%s", ip, listBanSet(f))
						}
					}
					if ip := f.outside[where]; ip != "" && inBanSet(f, ip) {
						t.Errorf("the timed ban of %s is still listed after its end:\n%s", ip, listBanSet(f))
					}
				})
			}
		}
	}
}

// An unban cuts exactly its addresses, also next to a ban with another lifetime.
func TestUnbanNetworkNextToTimed_Kernel(t *testing.T) {
	m := banKernel(t)
	for _, f := range banFams {
		set := freshBanSet(t, m, f)
		if err := m.AddIPWithTimeout(set, f.perm, 0); err != nil {
			t.Fatal(err)
		}
		if err := m.AddIPWithTimeout(set, f.timed["behind"], time.Hour); err != nil {
			t.Fatal(err)
		}
		if removed, _, err := m.OpenRange(set, f.timed["behind"], nil); err != nil || !removed {
			t.Fatalf("%s: unban: removed=%v err=%v", f.name, removed, err)
		}
		if inBanSet(f, f.outside["behind"]) || !inBanSet(f, f.permIPs[0]) || !inBanSet(f, f.permIPs[len(f.permIPs)-1]) {
			t.Fatalf("%s: wrong content after the unban:\n%s", f.name, listBanSet(f))
		}
		if removed, _, err := m.OpenRange(set, f.perm, nil); err != nil || !removed || inBanSet(f, f.permIPs[0]) {
			t.Fatalf("%s: unban of the permanent network: removed=%v err=%v\n%s", f.name, removed, err, listBanSet(f))
		}
		if err := m.DeleteSetElementExact(set, f.perm); err == nil {
			t.Errorf("%s: the delete of an absent network must say so", f.name)
		}
	}
}

// The set can hold many thousand feed elements. Prints time and memory for one ban and one sync.
func TestNetworkBanInLargeSet_Kernel(t *testing.T) {
	m := banKernel(t)
	const n = 120000 // the size of a large feed set
	for _, f := range banFams {
		set := freshBanSet(t, m, f)
		elements := make([]string, 0, n+2)
		for i := 0; i < n; i++ {
			elements = append(elements, f.many(i))
		}
		measure := func(what string, fn func() error) time.Duration {
			runtime.GC()
			var a, b runtime.MemStats
			runtime.ReadMemStats(&a)
			at := time.Now()
			if err := fn(); err != nil {
				t.Fatalf("%s %s: %v", f.name, what, err)
			}
			d := time.Since(at)
			runtime.ReadMemStats(&b)
			t.Logf("%s %-34s %6d ms, allocated %4d MB in this process", f.name, what, d.Milliseconds(), (b.TotalAlloc-a.TotalAlloc)>>20)
			return d
		}
		measure("load, nothing timed", func() error { return m.ReplaceCIDRUnion(set, elements) })
		measure("permanent network ban", func() error { return m.AddIPWithTimeout(set, f.perm, 0) })
		if d := measure("timed network ban next to it", func() error { return m.AddIPWithTimeout(set, f.timed["behind"], 3*time.Second) }); d > 5*time.Second {
			t.Errorf("%s: one ban took %v", f.name, d)
		}
		time.Sleep(4 * time.Second)
		if !inBanSet(f, f.permIPs[0]) || !inBanSet(f, f.permIPs[len(f.permIPs)-1]) || !inBanSet(f, strings.Split(f.many(n-1), "/")[0]) {
			t.Errorf("%s: a permanent ban is gone among %d elements", f.name, n)
		}
		measure("sync with one timed neighbour", func() error {
			return m.ReplaceCIDRUnion(set, append(elements[:n:n], f.perm, f.timed["behind"]+" timeout 3s"))
		})
		time.Sleep(4 * time.Second)
		if !inBanSet(f, f.permIPs[0]) || !inBanSet(f, f.permIPs[len(f.permIPs)-1]) || !inBanSet(f, strings.Split(f.many(0), "/")[0]) {
			t.Errorf("%s: a permanent ban is gone after the sync", f.name)
		}
		if c, ok := any(m).(interface{ closeBanRanges(*nftables.Set) error }); ok {
			measure("close an ended range", func() error { return c.closeBanRanges(set) })
		}
		_ = exec.Command("nft", "delete", "table", f.fam, "nftban").Run()
	}
}

// Some kernels (6.8, 6.12) go on matching an ended range until the next write to the set, and no
// listing shows it. So this test looks at packets.
func TestEndedNetworkBanStopsMatching_Kernel(t *testing.T) {
	m := banKernel(t)
	ipCmd := func(args ...string) {
		if out, err := exec.Command("ip", args...).CombinedOutput(); err != nil {
			t.Fatalf("ip %v: %v %s", args, err, out)
		}
	}
	ipCmd("link", "set", "lo", "up")
	const life = 4 * time.Second
	for _, f := range banFams {
		inner, last, host, below, bits := "45.33.32.53", "45.33.32.55", "45.33.32.51", "5.188.10.0/24", "/32"
		if !f.v4 {
			inner, last, host, below, bits = "2600:3c01::f03c:9122", "2600:3c01::f03c:91ff", "2600:3c01::f03c:8001", "2001:67c:100::/48", "/128"
		}
		for _, a := range []string{inner, last, host} {
			ipCmd("addr", "add", a+bits, "dev", "lo")
		}
		for _, way := range []string{"ban", "loaded by nft", "nftband restarted before the end", "nftband restarted after the end", "sync before the end"} {
			t.Run(f.name+"/"+way, func(t *testing.T) {
				set := freshBanSet(t, m, f)
				nft := func(in string) {
					t.Helper()
					c := exec.Command("nft", "-f", "-")
					c.Stdin = strings.NewReader(in)
					if out, err := c.CombinedOutput(); err != nil {
						t.Fatalf("%s: %v %s", in, err, out)
					}
				}
				nft("add chain " + f.fam + " nftban c { type filter hook input priority 0; }\nadd rule " + f.fam + " nftban c " + f.fam + " saddr @" + f.set + " counter\n")
				matches := func(from string) bool {
					t.Helper()
					list := func() string {
						out, _ := exec.Command("nft", "list", "chain", f.fam, "nftban", "c").CombinedOutput()
						return string(out)
					}
					before := list()
					c, err := net.DialUDP("udp", &net.UDPAddr{IP: net.ParseIP(from)}, &net.UDPAddr{IP: net.ParseIP(host), Port: 9})
					if err != nil {
						t.Fatal(err)
					}
					_, _ = c.Write([]byte("x"))
					_ = c.Close()
					return list() != before
				}
				watch := func(m *NFTManager) {
					w, ok := any(m).(interface {
						WatchTimedRanges(context.Context, time.Duration)
					})
					if !ok {
						return // before v1.242
					}
					ctx, stop := context.WithCancel(context.Background())
					t.Cleanup(stop)
					go w.WatchTimedRanges(ctx, 500*time.Millisecond)
				}
				start := time.Now()
				add := func(m *NFTManager) {
					t.Helper()
					if err := m.AddIPWithTimeout(set, below, 0); err != nil {
						t.Fatal(err)
					}
					if err := m.AddIPWithTimeout(set, f.perm, life); err != nil {
						t.Fatal(err)
					}
				}
				other := func() *NFTManager {
					n, err := NewNFTManager()
					if err != nil {
						t.Fatal(err)
					}
					return n
				}
				switch way {
				case "ban":
					add(m)
				case "loaded by nft":
					watch(m)
					time.Sleep(time.Second)
					start = time.Now()
					nft("delete table " + f.fam + " nftban\nadd table " + f.fam + " nftban\nadd set " + f.fam + " nftban " + f.set + " { type " + map[bool]string{true: "ipv4_addr", false: "ipv6_addr"}[f.v4] + "; flags interval,timeout; auto-merge; elements = { " + below + ", " + f.perm + " timeout 4s } }\n" +
						"add chain " + f.fam + " nftban c { type filter hook input priority 0; }\nadd rule " + f.fam + " nftban c " + f.fam + " saddr @" + f.set + " counter\n")
				case "nftband restarted before the end":
					old := other()
					add(old)
					forgetRangeTimers(old)
					watch(other())
				case "nftband restarted after the end":
					old := other()
					add(old)
					forgetRangeTimers(old)
				case "sync before the end":
					add(m)
					if err := m.ReplaceCIDRUnion(set, []string{below, f.perm + " timeout 4s"}); err != nil {
						t.Fatal(err)
					}
					start = time.Now()
				}
				if !matches(inner) || !matches(last) {
					t.Fatal("the ban does not match before its end")
				}
				time.Sleep(time.Until(start.Add(life + 2500*time.Millisecond)))
				if way == "nftband restarted after the end" {
					watch(other())
					time.Sleep(time.Second)
				}
				if matches(inner) || matches(last) {
					t.Error("the range still matches packets after its end")
				}
				if !inBanSet(f, strings.Split(below, "/")[0]) {
					t.Error("the permanent ban is gone")
				}
			})
		}
	}
}

// forgetRangeTimers makes m a process that has ended.
func forgetRangeTimers(m *NFTManager) {
	wlWriteMu.Lock()
	defer wlWriteMu.Unlock()
	for _, st := range m.wlRange {
		if st.timer != nil {
			st.timer.Stop()
		}
	}
}
