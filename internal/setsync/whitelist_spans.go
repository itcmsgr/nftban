// =============================================================================
// NFTBan v1.241 - exact writer for the whitelist interval sets
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/whitelist_spans"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="The one writer of whitelist_ipv4/whitelist_ipv6 elements in nftband: sync, add and delete compute the whole wanted content as disjoint spans and replace the set in one netlink transaction, so neighbouring entries keep their own lifetime."
// meta:input="Wanted entries with absolute expiry, live set elements"
// meta:output="Set content; error with the previous content kept"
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
	"context"
	"fmt"
	"log"
	"net/netip"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/nftables"
)

// Why this file exists (v1.241). The whitelist sets are auto-merge interval sets, and the nft
// program merges neighbouring elements into one range that has ONE lifetime. Measured on nft
// 1.0.9 and 1.1.3:
//   - a stored .20 and a runtime .21 became .20/31; the next sync removed the range as "not
//     wanted" and the stored .20 left the kernel with it;
//   - a stored .20 and a timed .21 became .20/31 with a timeout; when it ran out the stored .20
//     was gone too;
//   - a timed .20 and a runtime .21 became permanent.
// The kernel itself keeps neighbouring intervals apart, each with its own timeout. So nftband
// writes these two sets over netlink, always as the complete wanted content in one transaction.

// wlSpan is an inclusive address range. A zero expires means permanent.
type wlSpan struct {
	from, to netip.Addr
	expires  time.Time
}

// wlWriteMu makes read, compute and write one step inside nftband.
var wlWriteMu sync.Mutex

// wlExpirySlack is how far a live expiry may be from the wanted one and still count as equal:
// kernel timeouts are relative and are read a moment later.
const wlExpirySlack = 5 * time.Second

// isWhitelistSet reports whether set is one of the two sets written by this file.
func isWhitelistSet(set *nftables.Set) bool {
	return set != nil && set.Interval && (set.Name == "whitelist_ipv4" || set.Name == "whitelist_ipv6")
}

// parseWLSpan parses an address, a prefix or "first-last" of the wanted family.
func parseWLSpan(token string, v4 bool) (wlSpan, error) {
	var s wlSpan
	token = strings.TrimSpace(token)
	if a, b, isRange := strings.Cut(token, "-"); isRange {
		from, err1 := netip.ParseAddr(strings.TrimSpace(a))
		to, err2 := netip.ParseAddr(strings.TrimSpace(b))
		if err1 != nil || err2 != nil {
			return s, fmt.Errorf("invalid address range %q", token)
		}
		s.from, s.to = from.Unmap(), to.Unmap()
	} else if strings.Contains(token, "/") {
		p, err := netip.ParsePrefix(token)
		if err != nil {
			return s, fmt.Errorf("invalid prefix %q: %w", token, err)
		}
		p = p.Masked()
		s.from, s.to = p.Addr(), lastAddr(p)
	} else {
		a, err := netip.ParseAddr(token)
		if err != nil {
			return s, fmt.Errorf("invalid address %q: %w", token, err)
		}
		s.from = a.Unmap()
		s.to = s.from
	}
	if s.from.Is4() != v4 || s.to.Is4() != v4 || s.from.Zone() != "" || s.to.Less(s.from) {
		return s, fmt.Errorf("%q does not fit this address family", token)
	}
	return s, nil
}

func lastAddr(p netip.Prefix) netip.Addr {
	b := p.Addr().AsSlice()
	for i := p.Bits(); i < len(b)*8; i++ {
		b[i/8] |= 1 << (7 - i%8)
	}
	a, _ := netip.AddrFromSlice(b)
	return a
}

// longer reports whether lifetime a outlasts b (zero = permanent).
func longer(a, b time.Time) bool {
	if b.IsZero() {
		return false
	}
	return a.IsZero() || a.After(b)
}

// normalizeWLSpans returns sorted, disjoint spans: every address keeps the longest lifetime that
// covers it, and neighbours are joined only when their lifetime is the same.
func normalizeWLSpans(in []wlSpan) []wlSpan {
	if len(in) == 0 {
		return nil
	}
	// Cut points: every start and every address after an end.
	cuts := make([]netip.Addr, 0, len(in)*2)
	for _, s := range in {
		cuts = append(cuts, s.from)
		if n := s.to.Next(); n.IsValid() {
			cuts = append(cuts, n)
		}
	}
	sort.Slice(cuts, func(i, j int) bool { return cuts[i].Less(cuts[j]) })
	spans := append([]wlSpan(nil), in...)
	sort.SliceStable(spans, func(i, j int) bool { return spans[i].from.Less(spans[j].from) })

	var out, active []wlSpan
	next := 0
	for i, c := range cuts {
		if i > 0 && c == cuts[i-1] {
			continue
		}
		for next < len(spans) && !c.Less(spans[next].from) {
			active = append(active, spans[next])
			next++
		}
		keep := active[:0]
		var best *wlSpan
		for k := range active {
			if active[k].to.Less(c) {
				continue
			}
			keep = append(keep, active[k])
		}
		active = keep
		for k := range active {
			if best == nil || longer(active[k].expires, best.expires) {
				best = &active[k]
			}
		}
		if best == nil {
			continue
		}
		// The piece ends before the next cut, or at the end of the covering span.
		end := best.to
		for j := i + 1; j < len(cuts); j++ {
			if c.Less(cuts[j]) {
				if p := cuts[j].Prev(); p.Less(end) {
					end = p
				}
				break
			}
		}
		if n := len(out); n > 0 && out[n-1].expires.Equal(best.expires) && out[n-1].to.Next() == c {
			out[n-1].to = end
			continue
		}
		out = append(out, wlSpan{from: c, to: end, expires: best.expires})
	}
	return out
}

// subtractWLSpan removes the addresses of cut; what is left keeps its lifetime.
func subtractWLSpan(in []wlSpan, cut wlSpan) (out []wlSpan, removed bool) {
	for _, s := range in {
		if s.to.Less(cut.from) || cut.to.Less(s.from) {
			out = append(out, s)
			continue
		}
		removed = true
		if s.from.Less(cut.from) {
			out = append(out, wlSpan{from: s.from, to: cut.from.Prev(), expires: s.expires})
		}
		if cut.to.Less(s.to) {
			out = append(out, wlSpan{from: cut.to.Next(), to: s.to, expires: s.expires})
		}
	}
	return out, removed
}

// sameWLSpans reports whether both contents grant the same addresses for the same time.
func sameWLSpans(a, b []wlSpan) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].from != b[i].from || a[i].to != b[i].to || a[i].expires.IsZero() != b[i].expires.IsZero() {
			return false
		}
		if d := a[i].expires.Sub(b[i].expires); !a[i].expires.IsZero() && (d > wlExpirySlack || d < -wlExpirySlack) {
			return false
		}
	}
	return true
}

func (s wlSpan) String() string {
	if s.from == s.to {
		return s.from.String()
	}
	return s.from.String() + "-" + s.to.String()
}

// wlSpansFromElements rebuilds the live spans. The kernel lists a start and an exclusive end per
// interval, in no useful order; intervals are disjoint, so a start belongs to the smallest end
// above it. A start without an end reaches the last address of the family.
func wlSpansFromElements(elements []nftables.SetElement, now time.Time) []wlSpan {
	return normalizeWLSpans(rawWLSpans(elements, now))
}

// rawWLSpans is the same without joining neighbours: one span for each kernel element, sorted. An
// element whose end is not in the dump ends where the next one starts.
func rawWLSpans(elements []nftables.SetElement, now time.Time) []wlSpan {
	var starts []wlSpan
	var ends []netip.Addr
	for _, e := range elements {
		a, ok := netip.AddrFromSlice(e.Key)
		if !ok {
			continue
		}
		if e.IntervalEnd {
			ends = append(ends, a)
			continue
		}
		s := wlSpan{from: a}
		if e.Timeout > 0 {
			left := e.Expires
			if left <= 0 {
				left = e.Timeout
			}
			s.expires = now.Add(left)
		}
		starts = append(starts, s)
	}
	sort.Slice(starts, func(i, j int) bool { return starts[i].from.Less(starts[j].from) })
	sort.Slice(ends, func(i, j int) bool { return ends[i].Less(ends[j]) })
	k := 0
	for i := range starts {
		for k < len(ends) && !starts[i].from.Less(ends[k]) {
			k++
		}
		if k < len(ends) {
			starts[i].to = ends[k].Prev()
		} else {
			starts[i].to = lastAddr(netip.PrefixFrom(starts[i].from, 0))
		}
		if i+1 < len(starts) && !starts[i].to.Less(starts[i+1].from) && starts[i].from.Less(starts[i+1].from) {
			starts[i].to = starts[i+1].from.Prev()
		}
	}
	return starts
}

// wlElements renders spans for netlink. A span that has less than a second left is dropped.
func wlElements(spans []wlSpan, now time.Time) []nftables.SetElement {
	els := make([]nftables.SetElement, 0, len(spans)*2)
	for _, s := range spans {
		e := nftables.SetElement{Key: s.from.AsSlice()}
		if !s.expires.IsZero() {
			left := s.expires.Sub(now)
			if left < time.Second {
				continue
			}
			e.Timeout = left
		}
		els = append(els, e)
		if n := s.to.Next(); n.IsValid() {
			els = append(els, nftables.SetElement{Key: n.AsSlice(), IntervalEnd: true})
		}
	}
	return els
}

// replaceWLOnConn queues flush and adds and commits once. On any error the set keeps its content.
func replaceWLOnConn(conn nftConn, set *nftables.Set, spans []wlSpan, now time.Time) error {
	if !set.HasTimeout {
		for _, s := range spans {
			if !s.expires.IsZero() {
				return fmt.Errorf("%s: the live set has no timeout support, a timed entry would become permanent; run 'nftban firewall rebuild'", set.Name)
			}
		}
	}
	conn.FlushSet(set)
	if _, _, err := queueInBatches(set, wlElements(spans, now), conn.SetAddElements); err != nil {
		return fmt.Errorf("%s: queue elements: %w", set.Name, err)
	}
	if err := conn.Flush(); err != nil {
		return fmt.Errorf("%s: commit: %w", set.Name, err)
	}
	return nil
}

func (m *NFTManager) readWLSpans(set *nftables.Set) ([]wlSpan, error) {
	conn, err := m.readConn()
	if err != nil {
		return nil, err
	}
	elements, err := conn.GetSetElements(set)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", set.Name, err)
	}
	return wlSpansFromElements(elements, time.Now()), nil
}

// A timed range can go on matching after its end. Measured on kernels 6.12.74 (Debian 13) and
// 6.8.0-136 (Ubuntu 24.04), also with the nft program alone: the first address of an ended range stops, the others are still accepted,
// and no dump shows the range any more. Any write to the set closes it. So nftband writes the set
// again right after the end of every timed range, and at the first write of each process, because a
// range can have ended while nftband was not running. A single timed address is not affected.
type wlRangeState struct {
	written bool        // this process has written the set
	due     time.Time   // earliest end of a timed range seen since that write; zero = none
	timer   *time.Timer // writes the set at due
	tries   int         // failed attempts at due
	table   int64       // ban sets: handle of the table at the last look
	looked  time.Time   // ban sets: time of the last look
}

const (
	wlRangeMargin = time.Second // after the end, so that the kernel has let the range run out
	wlRangeRetry  = 10 * time.Second
	wlRangeTries  = 30 // then the next sync does it
)

func (m *NFTManager) wlRangeOf(set *nftables.Set) *wlRangeState {
	if m.wlRange == nil {
		m.wlRange = map[string]*wlRangeState{}
	}
	st := m.wlRange[set.Name]
	if st == nil {
		st = &wlRangeState{}
		m.wlRange[set.Name] = st
	}
	return st
}

// watchWLRanges notes the earliest end of the timed ranges in live and sets the timer for it.
func (m *NFTManager) watchWLRanges(set *nftables.Set, st *wlRangeState, live []wlSpan) {
	earlier := false
	for _, s := range live {
		if s.from == s.to || s.expires.IsZero() {
			continue
		}
		if at := s.expires.Add(wlRangeMargin); st.due.IsZero() || at.Before(st.due) {
			st.due, earlier = at, true
		}
	}
	if earlier { // otherwise the timer, or a retry, is already set
		m.armWLRange(set, st, time.Until(st.due))
	}
}

func (m *NFTManager) armWLRange(set *nftables.Set, st *wlRangeState, in time.Duration) {
	if st.timer != nil {
		st.timer.Stop()
	}
	st.timer = time.AfterFunc(in, func() { m.closeEndedWLRange(set) })
}

// closeEndedWLRange writes the live content of the set again; in a ban set, which can hold many
// thousand elements, only one element of it (ban_spans.go).
func (m *NFTManager) closeEndedWLRange(set *nftables.Set) {
	what, still := "WHITELIST", "accepted"
	var err error
	if _, ban := closesRanges[set.Name]; ban {
		what, still = "BANS", "blocked"
		err = m.closeBanRanges(set)
	} else {
		_, _, err = m.updateWhitelistSet(set, func(cur []wlSpan) ([]wlSpan, error) { return cur, nil })
	}
	if err == nil {
		log.Printf("[%s] %s: written again, a timed range has ended", what, set.Name)
		return
	}
	wlWriteMu.Lock()
	defer wlWriteMu.Unlock()
	st := m.wlRangeOf(set)
	if st.tries++; st.tries > wlRangeTries {
		log.Printf("[%s] %s: a timed range has ended and may still be %s, the set could not be written: %v. Run: nftban sync", what, set.Name, still, err)
		return
	}
	m.armWLRange(set, st, wlRangeRetry)
}

// WatchTimedRanges looks at the sets with timed ranges at start and then at every interval, until ctx
// ends. A firewall load, reload or rollback writes the sets from another process; without this look
// nftband would not know the end of a timed range that came in that way. The first look writes the
// set once (wlRangeState.written). It never creates a table or a set, and a failed look is repeated.
func (m *NFTManager) WatchTimedRanges(ctx context.Context, every time.Duration) {
	tick := time.NewTicker(every)
	defer tick.Stop()
	for {
		m.lookAtWLRanges(nftables.TableFamilyIPv4, "whitelist_ipv4")
		m.lookAtWLRanges(nftables.TableFamilyIPv6, "whitelist_ipv6")
		m.lookAtBanRanges()
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
	}
}

func (m *NFTManager) lookAtWLRanges(family nftables.TableFamily, name string) {
	conn, err := m.readConn()
	if err != nil {
		return
	}
	set, err := conn.GetSetByName(&nftables.Table{Name: "nftban", Family: family}, name)
	if err != nil || !isWhitelistSet(set) {
		return // not loaded
	}
	wlWriteMu.Lock()
	st := m.wlRangeOf(set)
	if st.written { // only a read; an end that is due is written by the timer
		defer wlWriteMu.Unlock()
		if live, err := m.readWLSpans(set); err == nil {
			m.watchWLRanges(set, st, live)
		}
		return
	}
	wlWriteMu.Unlock()
	_, _, _ = m.updateWhitelistSet(set, func(cur []wlSpan) ([]wlSpan, error) { return cur, nil })
}

// updateWhitelistSet reads the set, lets change compute the wanted content and replaces the set in
// one transaction when it differs, or when a timed range has ended (wlRangeState). It returns the
// content before and the wanted content.
func (m *NFTManager) updateWhitelistSet(set *nftables.Set, change func([]wlSpan) ([]wlSpan, error)) (before, want []wlSpan, err error) {
	release, err := BeginWrite()
	if err != nil {
		return nil, nil, err
	}
	defer release()
	wlWriteMu.Lock()
	defer wlWriteMu.Unlock()
	if before, err = m.readWLSpans(set); err != nil {
		return nil, nil, err
	}
	if want, err = change(before); err != nil {
		return before, nil, err
	}
	want = normalizeWLSpans(want)
	st := m.wlRangeOf(set)
	ended := !st.due.IsZero() && !time.Now().Before(st.due)
	if st.written && !ended && sameWLSpans(before, want) {
		m.watchWLRanges(set, st, before)
		return before, want, nil
	}
	conn, err := m.txConn()
	if err != nil {
		return before, want, err
	}
	if err = replaceWLOnConn(conn, set, want, time.Now()); err != nil {
		return before, want, err
	}
	st.written, st.due, st.tries = true, time.Time{}, 0
	if st.timer != nil {
		st.timer.Stop()
	}
	m.watchWLRanges(set, st, want)
	return before, want, nil
}

// addWhitelistElement adds one entry (timeout 0 = until the next sync). The longer lifetime wins.
func (m *NFTManager) addWhitelistElement(set *nftables.Set, token string, timeout time.Duration) error {
	s, err := parseWLSpan(token, set.KeyType == nftables.TypeIPAddr)
	if err != nil {
		return err
	}
	if timeout > 0 {
		s.expires = time.Now().Add(timeout)
	}
	_, _, err = m.updateWhitelistSet(set, func(cur []wlSpan) ([]wlSpan, error) {
		return append(append([]wlSpan(nil), cur...), s), nil
	})
	return err
}

// deleteWhitelistElements removes the given entries; their neighbours stay as they are.
func (m *NFTManager) deleteWhitelistElements(set *nftables.Set, tokens []string) error {
	cuts := make([]wlSpan, 0, len(tokens))
	for _, t := range tokens {
		s, err := parseWLSpan(t, set.KeyType == nftables.TypeIPAddr)
		if err != nil {
			return err
		}
		cuts = append(cuts, s)
	}
	_, _, err := m.updateWhitelistSet(set, func(cur []wlSpan) ([]wlSpan, error) {
		for _, c := range cuts {
			cur, _ = subtractWLSpan(cur, c)
		}
		return cur, nil
	})
	return err
}

// desiredWLSpans converts the loaded entries. Entries whose time is over are left out.
func desiredWLSpans(entries []string, expiry map[string]time.Time, v4 bool, now time.Time) (spans []wlSpan, invalid []string) {
	for _, e := range entries {
		left, timed := remainingTimeout(expiry, e, now)
		if timed && left < time.Second {
			continue
		}
		s, err := parseWLSpan(e, v4)
		if err != nil {
			invalid = append(invalid, e)
			continue
		}
		if timed {
			s.expires = now.Add(left)
		}
		spans = append(spans, s)
	}
	return spans, invalid
}

// wlSpansNotIn returns the spans of a that b does not hold identically.
func wlSpansNotIn(a, b []wlSpan) (out []wlSpan) {
	for _, s := range a {
		found := false
		for _, o := range b {
			if sameWLSpans([]wlSpan{s}, []wlSpan{o}) {
				found = true
				break
			}
		}
		if !found {
			out = append(out, s)
		}
	}
	return out
}

// wlSpansNotCovered returns the wanted spans that live does not hold for at least the wanted time.
func wlSpansNotCovered(want, live []wlSpan, now time.Time) (missing []string) {
	for _, w := range want {
		if !w.expires.IsZero() && w.expires.Sub(now) < wlExpirySlack {
			continue // running out right now
		}
		rest := []wlSpan{w}
		for _, l := range live {
			if l.expires.IsZero() || (!w.expires.IsZero() && !l.expires.Add(wlExpirySlack).Before(w.expires)) {
				rest, _ = subtractWLSpan(rest, l)
			}
		}
		if len(rest) > 0 {
			missing = append(missing, w.String())
		}
	}
	return missing
}
