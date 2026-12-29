// =============================================================================
// NFTBan v1.242 - an import in bounded parts (hermetic)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/permanent_upsert_parts_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="v1.242: UpsertPermanentElements writes a large list in transactions of at most 1000 addresses; a part that fails is an error with the number of missing addresses, the other parts are loaded and the next call completes the list; a part that is too large for the socket is halved; an address unbanned during the import is not written; without authority nothing more is written. In-memory set; no nft, no netlink, no root."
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
	"os"
	"strings"
	"testing"
	"time"

	"github.com/google/nftables"
	"golang.org/x/sys/unix"
)

// partSet is a hash set that commits a transaction as a whole or not at all.
type partSet struct {
	els     map[string]nftables.SetElement
	parts   []int                       // elements of each transaction that was sent
	flushed func(n, elements int) error // the kernel's answer to transaction n (from 1)
}

func (p *partSet) GetSetElements(*nftables.Set) ([]nftables.SetElement, error) {
	out := make([]nftables.SetElement, 0, len(p.els))
	for _, e := range p.els {
		out = append(out, e)
	}
	return out, nil
}

type partTx struct {
	p        *partSet
	del, add []nftables.SetElement
}

func (x *partTx) SetDeleteElements(_ *nftables.Set, v []nftables.SetElement) error {
	x.del = append(x.del, v...)
	return nil
}
func (x *partTx) SetAddElements(_ *nftables.Set, v []nftables.SetElement) error {
	x.add = append(x.add, v...)
	return nil
}
func (x *partTx) Flush() error {
	x.p.parts = append(x.p.parts, len(x.add))
	if x.p.flushed != nil {
		if err := x.p.flushed(len(x.p.parts), len(x.add)); err != nil {
			return err
		}
	}
	for _, e := range x.del {
		if _, ok := x.p.els[string(e.Key)]; !ok {
			return os.ErrNotExist
		}
	}
	for _, e := range x.del {
		delete(x.p.els, string(e.Key))
	}
	for _, e := range x.add {
		if _, ok := x.p.els[string(e.Key)]; !ok {
			x.p.els[string(e.Key)] = e
		}
	}
	return nil
}

func (p *partSet) upsert(ips []string) (*SyncStats, error) {
	return upsertPermanentElements(v4Set(), ips,
		func() (setReader, error) { return p, nil },
		func() (upsertConn, error) { return &partTx{p: p}, nil })
}

func partIPs(n int) []string {
	out := make([]string, n)
	for i := range out {
		out[i] = fmt.Sprintf("198.18.%d.%d", i/250, i%250)
	}
	return out
}

func (p *partSet) permanent(ips []string) (n int) {
	for _, ip := range ips {
		if e, ok := p.els[string(k4(ip))]; ok && e.Timeout == 0 {
			n++
		}
	}
	return n
}

func newPartSet(els ...nftables.SetElement) *partSet {
	p := &partSet{els: map[string]nftables.SetElement{}}
	for _, e := range els {
		p.els[string(e.Key)] = e
	}
	return p
}

func TestUpsertWritesALargeListInParts(t *testing.T) {
	ips := partIPs(20500)
	p := newPartSet(timedEl(ips[7]), timedEl("192.0.2.7"), perm("192.0.2.8"))
	st, err := p.upsert(ips)
	if err != nil || !st.Converged || st.IPsAdded != 20499 || st.IPsReplaced != 1 {
		t.Fatalf("err=%v stats=%+v, want 20499 added, 1 replaced, converged", err, *st)
	}
	for i, n := range p.parts {
		if n > 1000 {
			t.Errorf("transaction %d has %d elements, want at most 1000", i+1, n)
		}
	}
	if len(p.parts) != 21 {
		t.Errorf("%d transactions, want 21", len(p.parts))
	}
	if n := p.permanent(ips); n != 20500 || len(p.els) != 20502 {
		t.Errorf("%d of 20500 permanent, %d elements in all, want 20502", n, len(p.els))
	}
	if p.els[string(k4("192.0.2.7"))].Timeout != time.Hour {
		t.Error("another timed ban changed")
	}
}

func TestUpsertPartThatFailsIsReportedAndCompletedLater(t *testing.T) {
	ips := partIPs(3500)
	p := newPartSet(timedEl("192.0.2.7"), perm("192.0.2.8"))
	p.flushed = func(n, _ int) error {
		if n == 2 {
			return unix.ENOMEM
		}
		return nil
	}
	st, err := p.upsert(ips)
	if !errors.Is(err, unix.ENOMEM) || !strings.Contains(err.Error(), "; 1000 addresses not written") {
		t.Errorf("error %v, want ENOMEM and 1000 addresses not written", err)
	}
	if st.Converged || st.IPsAdded != 2500 || p.permanent(ips) != 2500 {
		t.Errorf("stats=%+v, %d in the set; want 2500 added and not converged", *st, p.permanent(ips))
	}
	if len(p.els) != 2502 {
		t.Errorf("%d elements, want 2502: what was in the set stays", len(p.els))
	}
	p.flushed = nil
	if st, err := p.upsert(ips); err != nil || !st.Converged || st.IPsAdded != 1000 || p.permanent(ips) != 3500 {
		t.Errorf("next call: err=%v stats=%+v, %d in the set; want the missing 1000", err, *st, p.permanent(ips))
	}
}

func TestUpsertHalvesAPartThatDoesNotFit(t *testing.T) {
	ips := partIPs(2300)
	p := newPartSet(timedEl(ips[0]), timedEl(ips[1]), timedEl(ips[2]))
	p.flushed = func(_, elements int) error {
		if elements > 300 {
			return unix.EMSGSIZE
		}
		return nil
	}
	st, err := p.upsert(ips)
	if err != nil || !st.Converged || st.IPsAdded != 2297 || st.IPsReplaced != 3 || p.permanent(ips) != 2300 {
		t.Errorf("err=%v stats=%+v, %d in the set; want all 2300", err, *st, p.permanent(ips))
	}
	p = newPartSet()
	p.flushed = func(int, int) error { return unix.EMSGSIZE }
	if st, err := p.upsert(partIPs(3)); !errors.Is(err, unix.EMSGSIZE) || !strings.Contains(err.Error(), "; 3 addresses not written") || st.IPsAdded != 0 {
		t.Errorf("nothing fits: err=%v stats=%+v, want EMSGSIZE and 3 not written", err, *st)
	}
}

func TestUpsertDoesNotBringBackAnUnban(t *testing.T) {
	end := CollectUnbans()
	defer end()
	ips := partIPs(3000)
	p := newPartSet(perm(ips[0]), timedEl(ips[1]))
	gone := []string{ips[0], ips[1], ips[5], ips[1500], ips[2999]}
	oldSection, sections := WriteSection, 0
	defer func() { WriteSection = oldSection }()
	WriteSection = func() (func(), error) { // opened before each part: the unbans come before the second
		if sections++; sections == 2 {
			hashWriteMu.Lock()
			defer hashWriteMu.Unlock()
			for _, ip := range gone {
				delete(p.els, string(k4(ip)))
				noteUnbanned(v4Set(), []nftables.SetElement{{Key: k4(ip)}})
			}
		}
		return func() {}, nil
	}
	st, err := p.upsert(ips)
	if err != nil || !st.Converged || st.IPsUnbanned != len(gone) || sections < 3 {
		t.Fatalf("err=%v stats=%+v, %d write sections; want %d left out", err, *st, sections, len(gone))
	}
	for _, ip := range gone {
		if _, ok := p.els[string(k4(ip))]; ok {
			t.Errorf("%s was unbanned during the import and is back", ip)
		}
	}
	if len(p.els) != len(ips)-len(gone) {
		t.Errorf("%d elements, want %d", len(p.els), len(ips)-len(gone))
	}
}

func TestUnbanNotesEndWithTheSync(t *testing.T) {
	el := []nftables.SetElement{{Key: k4("192.0.2.1")}}
	note := func() int {
		hashWriteMu.Lock()
		defer hashWriteMu.Unlock()
		noteUnbanned(v4Set(), el)
		return len(withoutUnbanned(v4Set(), [][]byte{el[0].Key}))
	}
	if note() != 1 {
		t.Error("an unban without a running sync was noted")
	}
	end, end2 := CollectUnbans(), CollectUnbans()
	if note() != 0 {
		t.Error("an unban during a sync was not noted")
	}
	end()
	end()
	if note() != 0 {
		t.Error("the notes are gone although a sync still runs")
	}
	end2()
	if note() != 1 || unbanNotes.gone != nil {
		t.Error("the notes stay after the sync")
	}
}

func TestUpsertStopsWithoutAuthority(t *testing.T) {
	p, asked := newPartSet(), 0
	st, err := upsertPermanentElements(v4Set(), partIPs(5000),
		func() (setReader, error) { return p, nil },
		func() (upsertConn, error) {
			if asked++; asked > 2 {
				return nil, errors.New("no firewall authority")
			}
			return &partTx{p: p}, nil
		})
	if err == nil || !strings.Contains(err.Error(), "; 3000 addresses not written") || asked != 3 || st.IPsAdded != 2000 {
		t.Errorf("err=%v stats=%+v, %d transactions asked for; want a stop after the refusal and 3000 not written", err, *st, asked)
	}
}
