// =============================================================================
// NFTBan v1.242 - exact writer for network bans
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/ban_spans"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-25"
// meta:description="Writes single network bans into blacklist_ipv4/blacklist_ipv6 with the span code of the whitelist: only the elements that change are written, in one netlink transaction, so a permanent ban keeps its place when a timed neighbour ends. SettleBanRanges corrects what the nft program joined during a load. Right after the end of a timed range one element of the set is written again, because some kernels go on matching the range until then."
// meta:input="Ban entries with absolute expiry, live set elements"
// meta:output="Changed set elements; error with the previous content kept"
// meta:depends="github.com/google/nftables"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root (CAP_NET_ADMIN)"
// =============================================================================

package setsync

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/google/nftables"
)

// Why this file exists (v1.242). The network ban sets are auto-merge interval sets, like the
// whitelist (see whitelist_spans.go): the nft program joined a permanent 45.33.32.56/31 and a timed
// 45.33.32.54/31 into one range with the timeout, and the permanent ban ended with the timed one.
// These sets also hold the feeds, many thousand elements, so here only the elements that change are
// written, never the whole set.

// closesRanges are the ban sets with timed ranges. The end of such a range needs a write to the set,
// see wlRangeState. campaign_prefix_ipv4 has only timed networks and is written by its own path.
var closesRanges = map[string]nftables.TableFamily{
	"blacklist_ipv4":       nftables.TableFamilyIPv4,
	"blacklist_ipv6":       nftables.TableFamilyIPv6,
	"campaign_prefix_ipv4": nftables.TableFamilyIPv4,
}

// isBanRangeSet reports whether set is one of the two network ban sets.
func isBanRangeSet(set *nftables.Set) bool {
	return set != nil && set.Interval && (set.Name == "blacklist_ipv4" || set.Name == "blacklist_ipv6")
}

// overlapping returns the spans of sorted (disjoint) that share an address with s.
func overlapping(sorted []wlSpan, s wlSpan) []wlSpan {
	i, _ := slices.BinarySearchFunc(sorted, s, func(e, t wlSpan) int {
		if e.to.Less(t.from) {
			return -1
		}
		return 1
	})
	j := i
	for j < len(sorted) && !s.to.Less(sorted[j].from) {
		j++
	}
	return sorted[i:j]
}

// clipTo returns the parts of in that lie inside s.
func clipTo(in []wlSpan, s wlSpan) []wlSpan {
	out := make([]wlSpan, 0, len(in))
	for _, p := range in {
		if p.from.Less(s.from) {
			p.from = s.from
		}
		if s.to.Less(p.to) {
			p.to = s.to
		}
		out = append(out, p)
	}
	return out
}

// spanDelta returns what has to be deleted from and added to live to get want.
func spanDelta(live, want []wlSpan) (del, add []wlSpan) {
	for _, l := range live {
		if !slices.Contains(want, l) {
			del = append(del, l)
		}
	}
	for _, w := range want {
		if !slices.Contains(live, w) {
			add = append(add, w)
		}
	}
	return del, add
}

// updateBanSpans reads the set, lets change name the elements to delete and to add, and writes them
// in one transaction. live is not the whole set, which can have 100000 elements, but what a change can
// need: see listBanSpans. An element can run out between the read and the write; then it reads again.
func (m *NFTManager) updateBanSpans(set *nftables.Set, near []wlSpan, change func(live []wlSpan) (del, add []wlSpan)) error {
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()
	wlWriteMu.Lock()
	defer wlWriteMu.Unlock()
	st := m.wlRangeOf(set)
	const tries = 3
	for try := 1; ; try++ {
		// The listing of the nft program costs a small part of the memory of a netlink dump, but it does
		// not show which ends are elements of their own. boundariesNear takes it that all are, as this
		// file and the kernel write them; if one is not, the kernel refuses the write as a whole, and the
		// second try reads the dump.
		now := time.Now()
		live, sorted, err := m.listBanSpans(set, near, now)
		if err != nil {
			return err
		}
		m.watchWLRanges(set, st, live)
		del, add := change(live)
		if len(del) == 0 && len(add) == 0 {
			return nil
		}
		elements, shared := boundariesNear(live, del)
		if try > 1 || !sorted {
			rconn, err := m.readConn()
			if err != nil {
				return err
			}
			if elements, err = rconn.GetSetElements(set); err != nil {
				return fmt.Errorf("read %s: %w", set.Name, err)
			}
			shared = nil
			del, add = change(rawWLSpans(elements, now))
			if len(del) == 0 && len(add) == 0 {
				return nil
			}
		}
		delEls, addEls, err := banDeltaElements(set, elements, del, add, now)
		if err != nil {
			return err
		}
		delEls, addEls = append(delEls, shared...), append(addEls, shared...)
		conn, err := m.txConn()
		if err != nil {
			return err
		}
		if len(delEls) > 0 {
			if _, _, err := queueInBatches(set, delEls, conn.SetDeleteElements); err != nil {
				return fmt.Errorf("%s: queue delete: %w", set.Name, err)
			}
		}
		if len(addEls) > 0 {
			if _, _, err := queueInBatches(set, addEls, conn.SetAddElements); err != nil {
				return fmt.Errorf("%s: queue add: %w", set.Name, err)
			}
		}
		err = conn.Flush()
		if err == nil {
			m.watchWLRanges(set, st, add)
			return nil
		}
		if try == tries || !(errors.Is(err, os.ErrNotExist) || errors.Is(err, os.ErrExist)) {
			return fmt.Errorf("%s: commit: %w", set.Name, err)
		}
	}
}

// listBanSpans returns every timed span, every span that shares an address with near, the span before
// each of these, and the first ones (rewriteOne). sorted is false when the listing had another order;
// then the span before is not known.
func (m *NFTManager) listBanSpans(set *nftables.Set, near []wlSpan, now time.Time) (spans []wlSpan, sorted bool, err error) {
	v4 := set.KeyType == nftables.TypeIPAddr
	near = normalizeWLSpans(near)
	sorted = true
	var before wlSpan
	n, kept := 0, true
	err = runNftStream(func(r io.Reader) error {
		return scanTimedSpans(r, v4, now, func(s wlSpan) {
			if n++; n > 1 && !before.to.Less(s.from) {
				sorted = false
			}
			keep := n <= 4 || !s.expires.IsZero() || len(overlapping(near, s)) > 0
			if keep && !kept {
				spans = append(spans, before)
			}
			if keep {
				spans = append(spans, s)
			}
			before, kept = s, keep
		})
	}, "-n", "list", "set", nftFamily(v4), set.Table.Name, set.Name)
	if err != nil {
		return nil, false, fmt.Errorf("read %s: %w", set.Name, err)
	}
	return spans, sorted, nil
}

// boundariesNear renders the start and end elements of del. shared are the ends that a span which
// stays has where a deleted one starts: they are deleted and added again, which proves that they exist.
func boundariesNear(live, del []wlSpan) (els, shared []nftables.SetElement) {
	for _, s := range del {
		els = append(els, nftables.SetElement{Key: s.from.AsSlice()})
		if n := s.to.Next(); n.IsValid() {
			els = append(els, nftables.SetElement{Key: n.AsSlice(), IntervalEnd: true})
		}
		p := s.from.Prev()
		if !p.IsValid() {
			continue
		}
		for _, b := range overlapping(live, wlSpan{from: p, to: p}) {
			end := nftables.SetElement{Key: s.from.AsSlice(), IntervalEnd: true}
			els = append(els, nftables.SetElement{Key: b.from.AsSlice()}, end)
			if !slices.Contains(del, b) {
				shared = append(shared, end)
			}
		}
	}
	return els, shared
}

// rewriteOne names one element to delete and to add again in the same transaction: the smallest write
// that closes ended ranges, and it changes no ban. In an empty set an ended range does not match.
func rewriteOne(live []wlSpan) (del, add []wlSpan) {
	pick := -1
	for i, s := range live {
		if i > 0 && live[i-1].to.Next() == s.from {
			continue // shares a boundary with the element before it
		}
		if s.expires.IsZero() {
			pick = i
			break
		}
		if pick < 0 || longer(s.expires, live[pick].expires) {
			pick = i
		}
	}
	if pick < 0 {
		return nil, nil
	}
	return live[pick : pick+1], live[pick : pick+1]
}

// closeBanRanges closes the timed ranges of a ban set that have ended.
func (m *NFTManager) closeBanRanges(set *nftables.Set) error {
	wlWriteMu.Lock()
	st := m.wlRangeOf(set)
	st.due = time.Time{} // the read below notes the next end
	wlWriteMu.Unlock()
	if err := m.updateBanSpans(set, nil, rewriteOne); err != nil {
		return err
	}
	wlWriteMu.Lock()
	st.tries = 0
	wlWriteMu.Unlock()
	return nil
}

// LoadedTables returns the handles of the loaded NFTBan tables by family ("ip", "ip6"). A firewall
// load, reload or rollback makes the tables new, with new handles.
func LoadedTables() (map[string]int64, error) {
	out, err := runNft("-j", "list", "tables")
	if err != nil {
		return nil, fmt.Errorf("list tables: %w", err)
	}
	return tableHandles(out)
}

func tableHandles(listing []byte) (map[string]int64, error) {
	var doc struct {
		Nftables []struct {
			Table *struct {
				Family, Name string
				Handle       int64
			}
		}
	}
	if err := json.Unmarshal(listing, &doc); err != nil {
		return nil, fmt.Errorf("list tables: %w", err)
	}
	loaded := map[string]int64{}
	for _, o := range doc.Nftables {
		if o.Table != nil && o.Table.Name == "nftban" {
			loaded[o.Table.Family] = o.Table.Handle
		}
	}
	return loaded, nil
}

// banLookEvery: a set can hold many thousand elements, so it is not read at each look.
const banLookEvery = 5 * time.Minute

// lookAtBanRanges is lookAtWLRanges for the ban sets. After a start of nftband and after each load of
// the tables it writes one element again, because a range can have ended unseen.
func (m *NFTManager) lookAtBanRanges() {
	loaded, err := LoadedTables()
	if err != nil {
		return
	}
	for name, family := range closesRanges {
		v4 := family == nftables.TableFamilyIPv4
		handle, ok := loaded[nftFamily(v4)]
		if !ok {
			continue
		}
		key := &nftables.Set{Name: name}
		wlWriteMu.Lock()
		st := m.wlRangeOf(key)
		fresh, old := st.table != handle, time.Since(st.looked) >= banLookEvery
		wlWriteMu.Unlock()
		if !fresh && !old {
			continue
		}
		conn, err := m.readConn()
		if err != nil {
			return
		}
		set, err := conn.GetSetByName(&nftables.Table{Name: "nftban", Family: family}, name)
		if err != nil || !set.Interval {
			continue
		}
		if fresh {
			err = m.closeBanRanges(set)
		} else {
			err = m.updateBanSpans(set, nil, func([]wlSpan) (del, add []wlSpan) { return nil, nil })
		}
		if err != nil {
			log.Printf("[BANS] %s: the end of timed ranges could not be read: %v", name, err)
			continue // the next look tries again
		}
		wlWriteMu.Lock()
		st.table, st.looked = handle, time.Now()
		wlWriteMu.Unlock()
	}
}

// banDeltaElements renders the delta. An interval is a start and an end element. Some versions of the
// nft program leave out the end when the next interval starts right there, so only ends that exist are
// deleted, and an end that a neighbour needs is added.
func banDeltaElements(set *nftables.Set, live []nftables.SetElement, del, add []wlSpan, now time.Time) (delEls, addEls []nftables.SetElement, err error) {
	if !set.HasTimeout {
		for _, s := range add {
			if !s.expires.IsZero() {
				return nil, nil, fmt.Errorf("%s: the live set has no timeout support, a timed ban would become permanent; run 'nftban firewall rebuild'", set.Name)
			}
		}
	}
	starts, ends := map[string]bool{}, map[string]bool{}
	for _, e := range live {
		if e.IntervalEnd {
			ends[string(e.Key)] = true
		} else {
			starts[string(e.Key)] = true
		}
	}
	openEnd := map[string]bool{} // starts that also closed the interval before them
	for _, s := range del {
		k := s.from.AsSlice()
		delEls = append(delEls, nftables.SetElement{Key: k})
		delete(starts, string(k))
		if !ends[string(k)] {
			openEnd[string(k)] = true
		}
		if n := s.to.Next(); n.IsValid() && ends[string(n.AsSlice())] {
			delEls = append(delEls, nftables.SetElement{Key: n.AsSlice(), IntervalEnd: true})
			delete(ends, string(n.AsSlice()))
		}
	}
	for _, e := range wlElements(add, now) {
		k := string(e.Key)
		if e.IntervalEnd && ends[k] {
			continue
		}
		if e.IntervalEnd {
			ends[k] = true
		} else {
			starts[k] = true
		}
		addEls = append(addEls, e)
	}
	// An element that stays and had no end of its own needs one when the start behind it is gone.
	for _, s := range rawWLSpans(live, now) {
		n := s.to.Next()
		if !n.IsValid() || slices.Contains(del, s) {
			continue
		}
		if k := string(n.AsSlice()); openEnd[k] && !starts[k] && !ends[k] {
			addEls = append(addEls, nftables.SetElement{Key: n.AsSlice(), IntervalEnd: true})
			ends[k] = true
		}
	}
	return delEls, addEls, nil
}

// addBanSpan adds one ban (timeout 0 = permanent). Every address keeps the longest lifetime that
// covers it; elements that do not share an address with the new ban are not written.
func (m *NFTManager) addBanSpan(set *nftables.Set, token string, timeout time.Duration) error {
	s, err := parseWLSpan(token, set.KeyType == nftables.TypeIPAddr)
	if err != nil {
		return err
	}
	if timeout > 0 {
		s.expires = time.Now().Add(timeout)
	}
	return m.updateBanSpans(set, []wlSpan{s}, func(live []wlSpan) (del, add []wlSpan) {
		near := overlapping(live, s)
		return spanDelta(near, normalizeWLSpans(append(slices.Clone(near), s)))
	})
}

// cutBanSpans removes addresses. os.ErrNotExist when none of them was in the set.
func (m *NFTManager) cutBanSpans(set *nftables.Set, cuts []wlSpan) error {
	cuts = normalizeWLSpans(cuts)
	found := false
	err := m.updateBanSpans(set, cuts, func(live []wlSpan) (del, add []wlSpan) {
		for _, l := range live {
			hit := overlapping(cuts, l)
			if len(hit) == 0 {
				continue
			}
			rest := []wlSpan{l}
			for _, c := range hit {
				rest, _ = subtractWLSpan(rest, c)
			}
			del, add = append(del, l), append(add, rest...)
		}
		found = found || len(del) > 0
		return del, add
	})
	if err == nil && !found {
		return os.ErrNotExist
	}
	return err
}

// cutBanTokens is cutBanSpans for addresses, prefixes and ranges as text.
func (m *NFTManager) cutBanTokens(set *nftables.Set, tokens []string) error {
	cuts := make([]wlSpan, 0, len(tokens))
	for _, t := range tokens {
		s, err := parseWLSpan(t, set.KeyType == nftables.TypeIPAddr)
		if err != nil {
			return err
		}
		cuts = append(cuts, s)
	}
	return m.cutBanSpans(set, cuts)
}

// settledBanSpans computes the correction for a set that nft has loaded as text: inside every live
// element, the wanted spans get back their own lifetime; what nobody wants there stays as it is.
func settledBanSpans(live, want []wlSpan) (del, add []wlSpan) {
	for _, l := range live {
		in := clipTo(overlapping(want, l), l)
		if len(in) == 0 {
			continue
		}
		rest := []wlSpan{l}
		same := true
		for _, w := range in {
			rest, _ = subtractWLSpan(rest, w)
			same = same && sameLifetime(w.expires, l.expires)
		}
		if same {
			continue
		}
		del, add = append(del, l), append(add, normalizeWLSpans(append(in, rest...))...)
	}
	return del, add
}

func sameLifetime(a, b time.Time) bool {
	if a.IsZero() || b.IsZero() {
		return a.IsZero() && b.IsZero()
	}
	d := a.Sub(b)
	return d <= wlExpirySlack && d >= -wlExpirySlack
}

// ErrBanLifetimes: the set is loaded, but joined elements could not be given their own lifetime.
var ErrBanLifetimes = errors.New("network bans that nft joined during the load could not be separated")

// SettleBanRanges gives the wanted entries their own lifetime again after the nft program has loaded
// them as text and joined neighbours. The set is read once; only the joined elements are written.
func (m *NFTManager) SettleBanRanges(set *nftables.Set, entries []string, expiry map[string]time.Time) (changed int, err error) {
	if !isBanRangeSet(set) {
		return 0, nil
	}
	spans, invalid := desiredWLSpans(entries, expiry, set.KeyType == nftables.TypeIPAddr, time.Now())
	if len(invalid) > 0 {
		return 0, fmt.Errorf("%w: %s: invalid entry %q", ErrBanLifetimes, set.Name, invalid[0])
	}
	return m.settleBanSpans(set, spans)
}

func (m *NFTManager) settleBanSpans(set *nftables.Set, spans []wlSpan) (changed int, err error) {
	want := normalizeWLSpans(spans)
	// Only a timed entry can have been joined wrongly with another one.
	var timed []wlSpan
	for _, s := range want {
		if !s.expires.IsZero() {
			timed = append(timed, s)
		}
	}
	err = m.updateBanSpans(set, timed, func(live []wlSpan) (del, add []wlSpan) {
		del, add = settledBanSpans(live, want)
		changed = len(del)
		return del, add
	})
	if err != nil {
		return 0, fmt.Errorf("%w: %w", ErrBanLifetimes, err)
	}
	return changed, nil
}

// WithoutCovered takes the addresses that a permanent element already covers out of the timed ones. nft
// 1.0.9 refuses to load a set whose elements overlap with different lifetimes ("File exists"), and then
// nothing of the set is loaded. Elements are rendered ones; an unreadable one is left for nft to report.
func WithoutCovered(elements []string, v4 bool) []string {
	if !slices.ContainsFunc(elements, isTimed) {
		return elements
	}
	perm := make([]wlSpan, 0, len(elements))
	for _, e := range elements {
		if s, err := parseWLSpan(e, v4); err == nil && !isTimed(e) {
			perm = append(perm, s)
		}
	}
	perm = normalizeWLSpans(perm)
	out := make([]string, 0, len(elements))
	for _, e := range elements {
		key, life, timed := strings.Cut(e, " timeout ")
		s, err := parseWLSpan(key, v4)
		if !timed || err != nil || len(overlapping(perm, s)) == 0 {
			out = append(out, e)
			continue
		}
		rest := []wlSpan{s}
		for _, p := range overlapping(perm, s) {
			rest, _ = subtractWLSpan(rest, p)
		}
		for _, r := range rest {
			out = append(out, r.String()+" timeout "+life)
		}
	}
	return out
}

func isTimed(element string) bool { return strings.Contains(element, " timeout ") }

// settleRendered is SettleBanRanges for rendered elements ("<key>" or "<key> timeout <n>s"). Without a
// timed element nothing can have been joined wrongly, and nothing is read.
func (m *NFTManager) settleRendered(set *nftables.Set, elements []string, at time.Time) error {
	if !isBanRangeSet(set) || !slices.ContainsFunc(elements, isTimed) {
		return nil
	}
	spans := make([]wlSpan, 0, len(elements))
	for _, e := range elements {
		key, life, timed := strings.Cut(e, " timeout ")
		s, err := parseWLSpan(key, set.KeyType == nftables.TypeIPAddr)
		if err != nil {
			return fmt.Errorf("%w: %s: %w", ErrBanLifetimes, set.Name, err)
		}
		if timed {
			left, err := time.ParseDuration(strings.TrimSpace(life))
			if err != nil || left <= 0 {
				return fmt.Errorf("%w: %s: invalid lifetime in %q", ErrBanLifetimes, set.Name, e)
			}
			s.expires = at.Add(left)
		}
		spans = append(spans, s)
	}
	_, err := m.settleBanSpans(set, spans)
	return err
}
