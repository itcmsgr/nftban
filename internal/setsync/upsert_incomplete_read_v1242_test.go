// =============================================================================
// NFTBan v1.242 - the last check of an import when the kernel's list is incomplete
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/upsert_incomplete_read_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="v1.242: a read of a whole set leaves out elements when another writer removes elements meanwhile. UpsertPermanentElements then looks up the addresses that the last read did not show: all there = converged; really missing, with a time, or a lookup that fails = not converged; unbanned during the import = not missing; the first missing address ends the pass. The kernel arm bans and unbans beside real imports."
// meta:inventory.files=""
// meta:inventory.binaries="nft (kernel arm only)"
// meta:inventory.env_vars="NFTBAN_NETNS_KERNEL_TEST (kernel arm: 1 = run, inside a throwaway network namespace)"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none; root in a throwaway network namespace for the kernel arm"
// =============================================================================

package setsync

import (
	"errors"
	"fmt"
	"os"
	"testing"
	"time"

	"github.com/google/nftables"
	"github.com/mdlayher/netlink"
	"github.com/mdlayher/netlink/nltest"
	"golang.org/x/sys/unix"
)

func TestUpsertLastReadIncomplete(t *testing.T) {
	absent := func(m netlink.Message) ([]netlink.Message, error) {
		return nltest.Error(int(unix.ENOENT), []netlink.Message{m})
	}
	for _, tc := range []struct {
		name          string
		v6            bool
		change        func(m *NFTManager, k *kleKernel, set *nftables.Set)
		want          bool
		unbanned, max int // addresses left out; lookups at most
	}{
		{name: "all are there", want: true, max: 3},
		{name: "all are there, IPv6", v6: true, want: true, max: 3},
		{name: "really missing", max: 1, change: func(_ *NFTManager, k *kleKernel, _ *nftables.Set) { k.lookup = absent }},
		{name: "a ban with a time", max: 3, change: func(_ *NFTManager, k *kleKernel, _ *nftables.Set) {
			k.elems[kleKey("192.0.2.2")] = kleElem{timeout: time.Hour, remaining: time.Hour}
		}},
		{name: "the lookup fails", max: 1, change: func(_ *NFTManager, k *kleKernel, _ *nftables.Set) {
			k.lookup = func(m netlink.Message) ([]netlink.Message, error) {
				return nltest.Error(int(unix.EPERM), []netlink.Message{m})
			}
		}},
		{name: "no connection for the lookup", change: func(m *NFTManager, _ *kleKernel, _ *nftables.Set) {
			m.dialLookup = func() (*netlink.Conn, error) { return nil, unix.EMFILE }
		}},
		{name: "unbanned after the last read", want: true, unbanned: 3, max: 3, change: func(_ *NFTManager, k *kleKernel, set *nftables.Set) {
			k.lookup = func(m netlink.Message) ([]netlink.Message, error) {
				asked, err := kleParse(m.Data)
				if err != nil {
					return nil, err
				}
				hashWriteMu.Lock()
				defer hashWriteMu.Unlock()
				noteUnbanned(set, []nftables.SetElement{{Key: asked[0].key}})
				return absent(m)
			}
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, k, set := kleSetup(t, tc.v6)
			ips := []string{"192.0.2.1", "192.0.2.2", "192.0.2.3", "192.0.2.4"}
			if tc.v6 {
				ips = []string{"2001:db8::1", "2001:db8::2", "2001:db8::3", "2001:db8::4"}
			}
			k.hide = map[string]bool{}
			for _, ip := range ips[1:] {
				k.hide[kleKey(ip)] = true
			}
			if tc.change != nil {
				tc.change(m, k, set)
			}
			lookups, answer := 0, k.lookup
			k.lookup = func(msg netlink.Message) ([]netlink.Message, error) {
				lookups++
				if answer != nil {
					return answer(msg)
				}
				asked, err := kleParse(msg.Data)
				if err != nil {
					return nil, err
				}
				key := string(asked[0].key)
				return k.answer(msg, map[string]kleElem{key: k.elems[key]})
			}
			defer CollectUnbans()()
			st, err := m.UpsertPermanentElements(set, ips)
			if err != nil || st.Converged != tc.want || st.IPsUnbanned != tc.unbanned {
				t.Errorf("err=%v stats=%+v, want converged=%v and %d unbanned", err, *st, tc.want, tc.unbanned)
			}
			if lookups > tc.max || k.dumps != 3 {
				t.Errorf("%d lookups and %d reads of the set, want at most %d and 3", lookups, k.dumps, tc.max)
			}
		})
	}
}

// Kernel arm: imports of 20000 addresses while bans of other addresses come and go.
func TestUpsertBesideBansAndUnbans_Kernel(t *testing.T) {
	if os.Getenv("NFTBAN_NETNS_KERNEL_TEST") != "1" || os.Geteuid() != 0 {
		t.Skip("kernel arm: root + NFTBAN_NETNS_KERNEL_TEST=1 inside a throwaway network namespace only")
	}
	nftOut(t, "add", "table", "ip", "nftban")
	t.Cleanup(func() { nftOut(t, "delete", "table", "ip", "nftban") })
	nftOut(t, "add", "set", "ip", "nftban", "blacklist_manual_ipv4", "{ type ipv4_addr; flags timeout; }")
	m, err := NewNFTManager()
	if err != nil {
		t.Fatal(err)
	}
	set := &nftables.Set{Name: "blacklist_manual_ipv4", KeyType: nftables.TypeIPAddr, HasTimeout: true,
		Table: &nftables.Table{Name: "nftban", Family: nftables.TableFamilyIPv4}}

	stop, stopped := make(chan struct{}), make(chan error, 1)
	go func() {
		for i := 0; ; i++ {
			select {
			case <-stop:
				stopped <- nil
				return
			default:
			}
			ip := func(i int) string { return fmt.Sprintf("192.0.2.%d", i%250) }
			err := m.AddIPWithTimeout(set, ip(i), time.Hour)
			if err == nil && i >= 100 {
				err = m.DeleteSetElements(set, []string{ip(i - 100)})
			}
			if err != nil && !errors.Is(err, os.ErrNotExist) {
				stopped <- err
				return
			}
		}
	}()
	for round := range 5 {
		ips := make([]string, 20000)
		for i := range ips {
			ips[i] = fmt.Sprintf("10.%d.%d.%d", round, i/250, i%250)
		}
		st, err := m.UpsertPermanentElements(set, ips)
		if err != nil || !st.Converged || st.IPsAdded != len(ips) {
			t.Errorf("import %d: err=%v stats=%+v, want 20000 added and converged", round+1, err, *st)
		}
	}
	close(stop)
	if err := <-stopped; err != nil {
		t.Errorf("the bans beside the import: %v", err)
	}
}
