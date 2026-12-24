// =============================================================================
// NFTBan v1.241 - whitelist_spans_kernel_v1241_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="whitelist_spans_kernel_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="The whitelist writer against a real kernel, IPv4 and IPv6: neighbour of a stored entry added, removed, timed and expired; first and second sync; the stored address is never absent while the set is rewritten. Runs only as root with NFTBAN_NETNS_KERNEL_TEST=1 in a throwaway network namespace."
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
	"os"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/nftables"
)

func TestWhitelistSpans_Kernel(t *testing.T) {
	if os.Getenv("NFTBAN_NETNS_KERNEL_TEST") != "1" || os.Geteuid() != 0 {
		t.Skip("kernel arm: root + NFTBAN_NETNS_KERNEL_TEST=1 inside a throwaway network namespace only")
	}
	for _, f := range []struct {
		fam, name, typ, a, b, net, other string
		v4                               bool
		tf                               nftables.TableFamily
	}{
		{"ip", "whitelist_ipv4", "ipv4_addr", "192.0.2.20", "192.0.2.21", "192.0.2.16/28", "198.51.100.7", true, nftables.TableFamilyIPv4},
		{"ip6", "whitelist_ipv6", "ipv6_addr", "2001:db8::20", "2001:db8::21", "2001:db8::/120", "2001:db8:1::7", false, nftables.TableFamilyIPv6},
	} {
		t.Run(f.fam, func(t *testing.T) {
			if err := exec.Command("nft", "list", "table", f.fam, "nftban").Run(); err == nil {
				t.Fatalf("a %s nftban table already exists: refusing (run inside a fresh network namespace)", f.fam)
			}
			nftOut(t, "add", "table", f.fam, "nftban")
			t.Cleanup(func() { _ = exec.Command("nft", "delete", "table", f.fam, "nftban").Run() })
			nftOut(t, "add", "set", f.fam, "nftban", f.name, "{ type "+f.typ+"; flags interval,timeout; auto-merge; }")
			m, err := NewNFTManager()
			if err != nil {
				t.Fatal(err)
			}
			set, err := m.GetOrCreateIntervalSet(&nftables.Table{Name: "nftban", Family: f.tf}, f.name, f.v4)
			if err != nil {
				t.Fatal(err)
			}
			has := func(ip string) bool {
				return exec.Command("nft", "get", "element", f.fam, "nftban", f.name, "{ "+ip+" }").Run() == nil
			}
			list := func() string { return nftOut(t, "list", "set", f.fam, "nftban", f.name) }
			conns := 0
			must := func(step string, err error, present, absent []string) {
				t.Helper()
				if err != nil {
					t.Fatalf("%s: %v", step, err)
				}
				for _, ip := range present {
					if !has(ip) {
						t.Fatalf("%s: %s is not in the kernel:\n%s", step, ip, list())
					}
				}
				for _, ip := range absent {
					if has(ip) {
						t.Fatalf("%s: %s is still in the kernel:\n%s", step, ip, list())
					}
				}
			}
			sync1 := func(want []string, exp map[string]time.Time) error {
				_, err := SyncWhitelistSetToNFT(m, set, want, exp)
				return err
			}

			must("first sync", sync1([]string{f.a}, nil), []string{f.a}, []string{f.b})
			must("runtime neighbour", m.AddIPWithTimeout(set, f.b, 0), []string{f.a, f.b}, nil)
			must("sync drops the neighbour only", sync1([]string{f.a}, nil), []string{f.a}, []string{f.b})
			st, err := SyncWhitelistSetToNFT(m, set, []string{f.a}, nil)
			if err != nil || st.IPsAdded+st.IPsRemoved != 0 {
				t.Fatalf("second sync must change nothing: %+v %v", st, err)
			}

			// what an installed system may hold already: merged by the nft program
			nftOut(t, "add", "element", f.fam, "nftban", f.name, "{ "+f.b+" }")
			must("one sync repairs a merged range", sync1([]string{f.a}, nil), []string{f.a}, []string{f.b})
			nftOut(t, "add", "element", f.fam, "nftban", f.name, "{ "+f.b+" timeout 2s }")
			must("one sync repairs a range that got a timeout", sync1([]string{f.a}, nil), []string{f.a}, nil)
			time.Sleep(3 * time.Second)
			must("the stored entry outlives that timeout", nil, []string{f.a}, []string{f.b})

			must("timed neighbour", m.AddIPWithTimeout(set, f.b, 3*time.Second), []string{f.a, f.b}, nil)
			time.Sleep(4 * time.Second)
			must("only the timed neighbour expires", nil, []string{f.a}, []string{f.b})

			exp := map[string]time.Time{f.b: time.Now().Add(time.Hour)}
			must("stored and timed neighbours", sync1([]string{f.a, f.b}, exp), []string{f.a, f.b}, nil)
			if l := list(); strings.Count(l, "expires") != 1 {
				t.Fatalf("want one timed and one permanent element:\n%s", l)
			}
			must("a runtime neighbour does not make the timed one lost", m.AddIPWithTimeout(set, f.other, 0), []string{f.a, f.b, f.other}, nil)
			must("sync keeps both", sync1([]string{f.a, f.b}, exp), []string{f.a, f.b}, []string{f.other})
			must("delete the timed one", m.DeleteSetElements(set, []string{f.b}), []string{f.a}, []string{f.b})
			must("runtime network over the stored address", m.AddIPWithTimeout(set, f.net, 0), []string{f.a, f.b}, nil)
			must("sync drops the network, keeps the address", sync1([]string{f.a}, nil), []string{f.a}, []string{f.b})
			must("delete inside a range", m.AddIPWithTimeout(set, f.net, 0), []string{f.a}, nil)
			must("delete inside a range", m.DeleteSetElements(set, []string{f.b}), []string{f.a}, []string{f.b})

			// a timed range: the set is written again after its end (some kernels go on
			// accepting the inner addresses of an ended range until the next write to the set)
			writes := func() int { // connections beyond the one that reads
				wlWriteMu.Lock()
				defer wlWriteMu.Unlock()
				return conns
			}
			must("only the stored address again", sync1([]string{f.a}, nil), []string{f.a}, []string{f.b})
			wlWriteMu.Lock()
			conns = 0
			m.newConn = func() (*nftables.Conn, error) { conns++; return nftables.New() }
			wlWriteMu.Unlock()
			must("timed range over the stored address", m.AddIPWithTimeout(set, f.net, 3*time.Second), []string{f.a, f.b}, nil)
			added := writes()
			time.Sleep(6 * time.Second)
			if got := writes() - added; got != 2 {
				t.Fatalf("after the end of a timed range: %d connections, want 2 (one read, one write)", got)
			}
			must("the stored address stays, the range is gone", nil, []string{f.a}, []string{f.b})
			time.Sleep(3 * time.Second)
			if got := writes() - added; got != 2 {
				t.Fatalf("the set is written once after the end, got %d connections", got)
			}
			fresh, err := NewNFTManager()
			if err != nil {
				t.Fatal(err)
			}
			n := 0
			fresh.newConn = func() (*nftables.Conn, error) { n++; return nftables.New() }
			for i, want := range []int{3, 2} { // read, write, verify; then read, verify
				n = 0
				if _, err := SyncWhitelistSetToNFT(fresh, set, []string{f.a}, nil); err != nil || n != want {
					t.Fatalf("sync %d of a new process: %d connections, want %d (%v)", i+1, n, want, err)
				}
			}

			// a range that another process loaded, without a sync afterwards: seen by the look
			must("before the look", sync1([]string{f.a}, nil), []string{f.a}, []string{f.b})
			nftOut(t, "add", "element", f.fam, "nftban", f.name, "{ "+strings.Replace(f.b, "21", "64", 1)+"-"+strings.Replace(f.b, "21", "70", 1)+" timeout 3s }")
			before := writes()
			m.lookAtWLRanges(f.tf, f.name)
			time.Sleep(6 * time.Second)
			if got := writes() - before; got != 4 { // look: set and elements; at the end: read and write
				t.Fatalf("range of another process: %d connections, want 4", got)
			}
			must("after the look", nil, []string{f.a}, []string{strings.Replace(f.b, "21", "66", 1)})
			m.lookAtWLRanges(f.tf, "whitelist_absent")
			if out := nftOut(t, "list", "sets", f.fam); strings.Contains(out, "whitelist_absent") {
				t.Fatalf("the look created a set:\n%s", out)
			}

			// the stored address is never absent while the set is rewritten
			stop := make(chan struct{})
			var wg sync.WaitGroup
			reads, gone := 0, 0
			wg.Add(1)
			go func() {
				defer wg.Done()
				a, _ := parseWLSpan(f.a, f.v4)
				for {
					select {
					case <-stop:
						return
					default:
					}
					conn, err := nftables.New()
					if err != nil {
						continue
					}
					els, err := conn.GetSetElements(set)
					if err != nil {
						continue // the dump was interrupted by a commit; not a reading
					}
					reads++
					if len(wlSpansNotCovered([]wlSpan{a}, wlSpansFromElements(els, time.Now()), time.Now())) > 0 {
						gone++
					}
				}
			}()
			for i := 0; i < 200; i++ {
				if err := m.AddIPWithTimeout(set, f.b, 0); err != nil {
					t.Fatal(err)
				}
				if err := sync1([]string{f.a}, nil); err != nil {
					t.Fatal(err)
				}
			}
			close(stop)
			wg.Wait()
			if reads == 0 || gone > 0 {
				t.Fatalf("stored address absent in %d of %d readings during 400 writes", gone, reads)
			}
			t.Logf("%s: stored address present in all %d readings during 400 writes", f.fam, reads)
		})
	}
}
