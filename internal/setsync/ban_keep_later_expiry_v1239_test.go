// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="setsync/ban_keep_later_expiry_v1239_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.239 BUG-BAN-LATER-SHORTER-BAN-SHORTENS-EXISTING-LONGER-BAN (owner rule 2026-11-30): a timed add over an existing element keeps the LATER expiry. Drives the real AddIPWithTimeout / DeleteSetElements against an in-memory fake netlink kernel (nftables.WithTestDial) that, like the fleet kernels measured on v1.238.4, replaces an existing element's timeout on a timed add. Reserved documentation addresses only; no nft, no real netlink, no root, no firewall change."

package setsync

import (
	"encoding/binary"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/google/nftables"
	"github.com/mdlayher/netlink"
	"github.com/mdlayher/netlink/nltest"
	"golang.org/x/sys/unix"
)

var (
	kleNewElem = netlink.HeaderType((unix.NFNL_SUBSYS_NFTABLES << 8) | unix.NFT_MSG_NEWSETELEM)
	kleDelElem = netlink.HeaderType((unix.NFNL_SUBSYS_NFTABLES << 8) | unix.NFT_MSG_DELSETELEM)
	kleGetElem = netlink.HeaderType((unix.NFNL_SUBSYS_NFTABLES << 8) | unix.NFT_MSG_GETSETELEM)
	kleGetSet  = netlink.HeaderType((unix.NFNL_SUBSYS_NFTABLES << 8) | unix.NFT_MSG_GETSET)
	kleNewSet  = netlink.HeaderType((unix.NFNL_SUBSYS_NFTABLES << 8) | unix.NFT_MSG_NEWSET)
)

type kleElem struct {
	timeout   time.Duration // 0 = permanent
	remaining time.Duration
}

type klePending struct {
	key     []byte
	timeout time.Duration
}

// kleKernel is an in-memory model of ONE hash set with timeouts. Clock frozen: remaining only
// changes when an add writes it. A batch commits all or nothing (a delete of an absent element
// rejects the whole batch with ENOENT, as the kernel does). An add of an existing element WITH
// a timeout replaces the element's timeout (the behaviour the fleet measurement shows); an add
// without a timeout leaves it unchanged (audit H11).
type kleKernel struct {
	mu    sync.Mutex
	fam   byte
	elems map[string]kleElem
	dumps int  // reads of the whole set
	noSet bool // the set (or its table) is not there

	hide map[string]bool // keys that a read of the whole set leaves out (v1.242)

	lookup func(netlink.Message) ([]netlink.Message, error) // another answer to a lookup
}

func (k *kleKernel) dial(req []netlink.Message) ([]netlink.Message, error) {
	if len(req) == 0 {
		return nil, nil
	}
	if req[0].Header.Type == netlink.HeaderType(unix.NFNL_MSG_BATCH_BEGIN) {
		return k.commit(req)
	}
	for _, m := range req {
		switch {
		case m.Header.Type == kleGetElem && m.Header.Flags&netlink.Dump != netlink.Dump:
			return k.one(m)
		case m.Header.Type == kleGetElem:
			k.mu.Lock()
			defer k.mu.Unlock()
			k.dumps++
			seen := map[string]kleElem{}
			for key, e := range k.elems {
				if !k.hide[key] {
					seen[key] = e
				}
			}
			return k.answer(m, seen)
		case m.Header.Type == kleGetSet && !k.noSet:
			return []netlink.Message{{Header: netlink.Header{Type: kleNewSet, Sequence: m.Header.Sequence, PID: m.Header.PID}, Data: []byte{k.fam, 0, 0, 0}}}, nil
		case m.Header.Type == kleGetSet:
			return nltest.Error(int(unix.ENOENT), []netlink.Message{m})
		}
	}
	return nil, nil
}

// one answers the request for one element as the kernel does (v1.242): that element, or ENOENT when
// the element, the set or the table is not there.
func (k *kleKernel) one(m netlink.Message) ([]netlink.Message, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.lookup != nil {
		return k.lookup(m)
	}
	want, err := kleParse(m.Data)
	if err != nil {
		return nil, err
	}
	if len(want) == 1 && !k.noSet {
		if e, ok := k.elems[string(want[0].key)]; ok {
			return k.answer(m, map[string]kleElem{string(want[0].key): e})
		}
	}
	return nltest.Error(int(unix.ENOENT), []netlink.Message{m})
}

func (k *kleKernel) commit(req []netlink.Message) ([]netlink.Message, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	staged := make(map[string]kleElem, len(k.elems))
	for key, e := range k.elems {
		staged[key] = e
	}
	for _, m := range req {
		if m.Header.Type != kleNewElem && m.Header.Type != kleDelElem {
			continue
		}
		pend, err := kleParse(m.Data)
		if err != nil {
			return nil, err
		}
		for _, p := range pend {
			cur, exists := staged[string(p.key)]
			if m.Header.Type == kleDelElem {
				if !exists {
					return nil, unix.ENOENT // whole batch rejected, nothing applied
				}
				delete(staged, string(p.key))
				continue
			}
			switch {
			case !exists:
				staged[string(p.key)] = kleElem{timeout: p.timeout, remaining: p.timeout}
			case p.timeout > 0 && cur.timeout > 0:
				staged[string(p.key)] = kleElem{timeout: p.timeout, remaining: p.timeout}
			}
		}
	}
	k.elems = staged
	return req, nil
}

func kleParse(data []byte) ([]klePending, error) {
	ad, err := netlink.NewAttributeDecoder(data[4:])
	if err != nil {
		return nil, err
	}
	ad.ByteOrder = binary.BigEndian
	var out []klePending
	for ad.Next() {
		if ad.Type() != unix.NFTA_SET_ELEM_LIST_ELEMENTS {
			continue
		}
		ad.Nested(func(list *netlink.AttributeDecoder) error {
			list.ByteOrder = binary.BigEndian
			for list.Next() {
				if list.Type() != unix.NFTA_LIST_ELEM {
					continue
				}
				var p klePending
				list.Nested(func(el *netlink.AttributeDecoder) error {
					el.ByteOrder = binary.BigEndian
					for el.Next() {
						switch el.Type() {
						case unix.NFTA_SET_ELEM_KEY:
							el.Nested(func(kd *netlink.AttributeDecoder) error {
								for kd.Next() {
									if kd.Type() == unix.NFTA_DATA_VALUE {
										p.key = append([]byte(nil), kd.Bytes()...)
									}
								}
								return nil
							})
						case unix.NFTA_SET_ELEM_TIMEOUT:
							p.timeout = time.Duration(el.Uint64()) * time.Millisecond
						}
					}
					return nil
				})
				out = append(out, p)
			}
			return nil
		})
	}
	return out, ad.Err()
}

func (k *kleKernel) answer(m netlink.Message, elems map[string]kleElem) ([]netlink.Message, error) {
	ae := netlink.NewAttributeEncoder()
	ae.ByteOrder = binary.BigEndian
	ae.String(unix.NFTA_SET_ELEM_LIST_TABLE, "nftban")
	ae.Nested(unix.NFTA_SET_ELEM_LIST_ELEMENTS, func(list *netlink.AttributeEncoder) error {
		list.ByteOrder = binary.BigEndian
		for key, e := range elems {
			key, e := key, e
			list.Nested(unix.NFTA_LIST_ELEM, func(el *netlink.AttributeEncoder) error {
				el.ByteOrder = binary.BigEndian
				el.Nested(unix.NFTA_SET_ELEM_KEY, func(kd *netlink.AttributeEncoder) error {
					kd.Bytes(unix.NFTA_DATA_VALUE, []byte(key))
					return nil
				})
				if e.timeout > 0 {
					el.Uint64(unix.NFTA_SET_ELEM_TIMEOUT, uint64(e.timeout/time.Millisecond))
					el.Uint64(unix.NFTA_SET_ELEM_EXPIRATION, uint64(e.remaining/time.Millisecond))
				}
				return nil
			})
		}
		return nil
	})
	b, err := ae.Encode()
	if err != nil {
		return nil, err
	}
	return []netlink.Message{{
		Header: netlink.Header{Type: kleNewElem, Sequence: m.Header.Sequence, PID: m.Header.PID},
		Data:   append([]byte{k.fam, 0, 0, 0}, b...),
	}}, nil
}

func (k *kleKernel) get(t *testing.T, ip string) (kleElem, bool) {
	t.Helper()
	k.mu.Lock()
	defer k.mu.Unlock()
	e, ok := k.elems[kleKey(ip)]
	return e, ok
}

func kleKey(ip string) string {
	a := net.ParseIP(ip)
	if v4 := a.To4(); v4 != nil {
		return string(v4)
	}
	return string(a.To16())
}

// kleSetup returns a real NFTManager whose every connection dials the fake kernel, and the
// blacklist_manual hash set of the requested family.
func kleSetup(t *testing.T, v6 bool) (*NFTManager, *kleKernel, *nftables.Set) {
	t.Helper()
	oldGate, oldSection := WriteGate, WriteSection
	WriteGate, WriteSection = nil, nil
	t.Cleanup(func() { WriteGate, WriteSection = oldGate, oldSection })

	k := &kleKernel{fam: unix.NFPROTO_IPV4, elems: map[string]kleElem{}}
	set := &nftables.Set{Name: "blacklist_manual_ipv4", KeyType: nftables.TypeIPAddr, HasTimeout: true,
		Table: &nftables.Table{Name: "nftban", Family: nftables.TableFamilyIPv4}}
	if v6 {
		k.fam = unix.NFPROTO_IPV6
		set = &nftables.Set{Name: "blacklist_manual_ipv6", KeyType: nftables.TypeIP6Addr, HasTimeout: true,
			Table: &nftables.Table{Name: "nftban", Family: nftables.TableFamilyIPv6}}
	}
	m := &NFTManager{
		cachedTables: map[nftables.TableFamily]*nftables.Table{},
		newConn: func() (*nftables.Conn, error) {
			return nftables.New(nftables.WithTestDial(k.dial))
		},
		dialLookup: func() (*netlink.Conn, error) { return nltest.Dial(k.dial), nil },
	}
	return m, k, set
}

func kleBan(t *testing.T, m *NFTManager, set *nftables.Set, ip string, d time.Duration) {
	t.Helper()
	if err := m.AddIPWithTimeout(set, ip, d); err != nil {
		t.Fatalf("AddIPWithTimeout(%s, %s): %v", ip, d, err)
	}
}

// (1) A long automatic ban followed by a shorter one keeps the long expiry (dns2 BotScan
// 86400 s then 3600 s; dns4 BotScan 86400 s then LoginMon 900 s; srv2 86400 s and 900 s).
func TestBanKeepLaterExpiry_LongThenShortKeepsLong(t *testing.T) {
	for _, tc := range []struct {
		name, ip    string
		v6          bool
		long, short time.Duration
	}{
		{"v4 botscan 24h then botscan 1h", "192.0.2.10", false, 86400 * time.Second, 3600 * time.Second},
		{"v4 loginmon 12h then portscan 10m", "198.51.100.20", false, 43200 * time.Second, 600 * time.Second},
		{"v6 botscan 24h then loginmon 15m", "2001:db8::30", true, 86400 * time.Second, 900 * time.Second},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, k, set := kleSetup(t, tc.v6)
			kleBan(t, m, set, tc.ip, tc.long)
			kleBan(t, m, set, tc.ip, tc.short)
			e, ok := k.get(t, tc.ip)
			if !ok {
				t.Fatalf("%s absent after the second ban", tc.ip)
			}
			if e.remaining != tc.long || e.timeout != tc.long {
				t.Fatalf("SHORTENED: %s timeout=%s remaining=%s after a %s ban then a %s ban; want the later expiry (%s) kept",
					tc.ip, e.timeout, e.remaining, tc.long, tc.short, tc.long)
			}
		})
	}
}

// (2) A short ban followed by a longer one extends to the long one, including a short ban
// arriving near the end of a long one (remaining 10 min of a 24 h ban, new 1 h ban).
func TestBanKeepLaterExpiry_ShortThenLongExtends(t *testing.T) {
	m, k, set := kleSetup(t, false)
	kleBan(t, m, set, "192.0.2.40", 3600*time.Second)
	kleBan(t, m, set, "192.0.2.40", 86400*time.Second)
	if e, ok := k.get(t, "192.0.2.40"); !ok || e.remaining != 86400*time.Second {
		t.Fatalf("1h then 24h: present=%v remaining=%s, want 24h", ok, e.remaining)
	}

	k.mu.Lock()
	k.elems[kleKey("203.0.113.50")] = kleElem{timeout: 86400 * time.Second, remaining: 10 * time.Minute}
	k.mu.Unlock()
	kleBan(t, m, set, "203.0.113.50", 3600*time.Second)
	if e, ok := k.get(t, "203.0.113.50"); !ok || e.remaining != 3600*time.Second {
		t.Fatalf("10 min left of 24h, new 1h ban: present=%v remaining=%s, want extended to 1h", ok, e.remaining)
	}

	m6, k6, set6 := kleSetup(t, true)
	kleBan(t, m6, set6, "2001:db8::40", 900*time.Second)
	kleBan(t, m6, set6, "2001:db8::40", 43200*time.Second)
	if e, ok := k6.get(t, "2001:db8::40"); !ok || e.remaining != 43200*time.Second {
		t.Fatalf("v6 15m then 12h: present=%v remaining=%s, want 12h", ok, e.remaining)
	}
}

// (3) A permanent ban is never shortened or given a timeout by an automatic ban.
func TestBanKeepLaterExpiry_PermanentStaysPermanent(t *testing.T) {
	m, k, set := kleSetup(t, false)
	kleBan(t, m, set, "198.51.100.60", 0)
	kleBan(t, m, set, "198.51.100.60", 3600*time.Second)
	e, ok := k.get(t, "198.51.100.60")
	if !ok || e.timeout != 0 || e.remaining != 0 {
		t.Fatalf("permanent then 1h: present=%v timeout=%s remaining=%s, want permanent", ok, e.timeout, e.remaining)
	}
}

// (4) An explicit operator unban still removes the element (and a later ban is a fresh ban).
func TestBanKeepLaterExpiry_OperatorUnbanStillRemoves(t *testing.T) {
	m, k, set := kleSetup(t, false)
	kleBan(t, m, set, "203.0.113.70", 86400*time.Second)
	if err := m.DeleteSetElements(set, []string{"203.0.113.70"}); err != nil {
		t.Fatalf("unban: %v", err)
	}
	if _, ok := k.get(t, "203.0.113.70"); ok {
		t.Fatalf("203.0.113.70 still present after the operator unban")
	}
	kleBan(t, m, set, "203.0.113.70", 900*time.Second)
	if e, ok := k.get(t, "203.0.113.70"); !ok || e.remaining != 900*time.Second {
		t.Fatalf("ban after unban: present=%v remaining=%s, want a fresh 15m ban", ok, e.remaining)
	}
}
