// =============================================================================
// NFTBan v1.242 - a timed ban reads one element (hermetic)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/element_lookup_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="v1.242: a timed ban asks the kernel for its one element and never reads the whole set; a lookup that fails, a missing set, an empty answer and an answer about another address are errors and write nothing. In-memory kernel of ban_keep_later_expiry_v1239_test.go; no nft, no netlink, no root."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package setsync

import (
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/mdlayher/netlink"
	"github.com/mdlayher/netlink/nltest"
	"golang.org/x/sys/unix"
)

func TestTimedBanNeverReadsTheWholeSet(t *testing.T) {
	for _, v6 := range []bool{false, true} {
		m, k, set := kleSetup(t, v6)
		ip := func(i int) string {
			if v6 {
				return fmt.Sprintf("2001:db8::%x", i+1)
			}
			return fmt.Sprintf("198.51.100.%d", i+1)
		}
		for i := range 50 {
			kleBan(t, m, set, ip(i), time.Hour)
			kleBan(t, m, set, ip(i), 2*time.Hour)
			kleBan(t, m, set, ip(i), time.Minute)
		}
		if k.dumps != 0 {
			t.Errorf("v6=%v: 150 timed bans read the whole set %d times, want 0", v6, k.dumps)
		}
		for i := range 50 {
			if e, ok := k.get(t, ip(i)); !ok || e.remaining != 2*time.Hour {
				t.Errorf("%s: present=%v remaining=%s, want 2h", ip(i), ok, e.remaining)
			}
		}
	}
}

func TestTimedBanFailsWhenTheElementIsNotKnown(t *testing.T) {
	const ip = "192.0.2.10"
	fail := func(e unix.Errno) func(netlink.Message) ([]netlink.Message, error) {
		return func(m netlink.Message) ([]netlink.Message, error) {
			return nltest.Error(int(e), []netlink.Message{m})
		}
	}
	for name, tc := range map[string]struct {
		arrange func(k *kleKernel)
		is      error
		text    string
	}{
		"permission":     {func(k *kleKernel) { k.lookup = fail(unix.EPERM) }, unix.EPERM, "blacklist_manual_ipv4"},
		"no buffer":      {func(k *kleKernel) { k.lookup = fail(unix.ENOBUFS) }, unix.ENOBUFS, "blacklist_manual_ipv4"},
		"no set":         {func(k *kleKernel) { k.noSet = true }, unix.ENOENT, "look for the set"},
		"nothing at all": {func(k *kleKernel) { k.lookup = func(netlink.Message) ([]netlink.Message, error) { return nil, nil } }, nil, "0 elements"},
		"another address": {func(k *kleKernel) {
			k.lookup = func(m netlink.Message) ([]netlink.Message, error) {
				return k.answer(m, map[string]kleElem{kleKey("192.0.2.99"): {}})
			}
		}, nil, "not with the one asked for"},
	} {
		t.Run(name, func(t *testing.T) {
			m, k, set := kleSetup(t, false)
			k.elems[kleKey(ip)] = kleElem{timeout: 24 * time.Hour, remaining: 24 * time.Hour}
			tc.arrange(k)
			err := m.AddIPWithTimeout(set, ip, time.Hour)
			if err == nil || (tc.is != nil && !errors.Is(err, tc.is)) || !strings.Contains(err.Error(), tc.text) {
				t.Errorf("error %v, want %v with %q", err, tc.is, tc.text)
			}
			if e := k.elems[kleKey(ip)]; e.remaining != 24*time.Hour {
				t.Errorf("the ban was changed to %s although the lookup failed", e.remaining)
			}
		})
	}
}

func TestTimedBanFailsWithoutNetlink(t *testing.T) {
	m, k, set := kleSetup(t, false)
	m.dialLookup = func() (*netlink.Conn, error) { return nil, unix.EMFILE }
	if err := m.AddIPWithTimeout(set, "192.0.2.10", time.Hour); !errors.Is(err, unix.EMFILE) {
		t.Errorf("error %v, want EMFILE", err)
	}
	if len(k.elems) != 0 {
		t.Error("a ban was written although the lookup was not possible")
	}
}
