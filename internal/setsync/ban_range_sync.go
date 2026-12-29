// =============================================================================
// NFTBan v1.242 - network bans that change while a full sync runs
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/ban_range_sync"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="One lock over the read and the replace of blacklist_ipv4/blacklist_ipv6, which every network ban and unban of the daemon takes too, and the list of permanent network bans and unbans that changed after a sync had read the stored bans."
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
	"net/netip"
	"slices"
	"sync"
	"time"
)

// Why this file exists. A full sync replaces the whole content of blacklist_ipv4/_ipv6 with what is
// stored plus the timed bans it has read from the kernel. A network ban that the kernel accepted
// between that read and the replace was gone afterwards, although the caller had the answer "banned"
// (LAB_CAPACITY 2026-12-29: 13 of 62 and 20 of 109). Two parts close this:
//   - banRangeMu: the sync reads and replaces under it, a network ban or unban writes under it. The
//     sync takes it only for that kernel part, not for the download, the parsing or the merge.
//   - banRangeLog: a permanent ban or an unban made after the sync had read the stored bans is not in
//     its list. It is applied to that list under the lock.

var banRangeMu sync.Mutex

// LockBanRanges makes the caller the only writer of blacklist_ipv4/_ipv6 in this process until unlock
// is called. Lock order: this lock, then Backend.mu, then the write section (BeginWrite).
func LockBanRanges() (unlock func()) {
	banRangeMu.Lock()
	return banRangeMu.Unlock
}

// IsBanRangeSetName reports whether name is one of the two sets behind LockBanRanges.
func IsBanRangeSetName(name string) bool { return name == "blacklist_ipv4" || name == "blacklist_ipv6" }

// storedAfter is how long a permanent ban may need from the kernel to its file: the command bans first
// and stores the ban with a second request.
const storedAfter = 10 * time.Second

type banRangeChange struct {
	at   time.Time
	cut  bool
	cidr string
	keep []string // cut only: what other bans still need inside cidr
}

var banRangeLog struct {
	mu      sync.Mutex
	syncs   int // running syncs
	changes []banRangeChange
}

func noteBanRange(c banRangeChange) {
	l := &banRangeLog
	l.mu.Lock()
	defer l.mu.Unlock()
	c.at = time.Now()
	if l.syncs == 0 {
		l.changes = slices.DeleteFunc(l.changes, func(o banRangeChange) bool {
			return c.at.Sub(o.at) > storedAfter || (c.cut && overlap(o.cidr, c.cidr))
		})
		if c.cut {
			return // the stored bans that the next sync reads know it
		}
	}
	l.changes = append(l.changes, c)
}

func overlap(a, b string) bool {
	p, err1 := netip.ParsePrefix(a)
	q, err2 := netip.ParsePrefix(b)
	return a == b || (err1 == nil && err2 == nil && p.Overlaps(q))
}

// NotePermanentBanRange records a permanent network ban that the kernel has accepted.
func NotePermanentBanRange(cidr string) { noteBanRange(banRangeChange{cidr: cidr}) }

// NoteUnbannedRange records an unban of cidr; the ranges in keep stay blocked.
func NoteUnbannedRange(cidr string, keep []string) {
	noteBanRange(banRangeChange{cut: true, cidr: cidr, keep: keep})
}

// BanRangeSync is one running sync. A nil one has no changes.
type BanRangeSync struct{ from time.Time }

// BeginBanRangeSync starts to collect the changes. Call it before the stored bans are read.
func BeginBanRangeSync() *BanRangeSync {
	banRangeLog.mu.Lock()
	defer banRangeLog.mu.Unlock()
	banRangeLog.syncs++
	return &BanRangeSync{from: time.Now().Add(-storedAfter)}
}

// End stops the collection.
func (s *BanRangeSync) End() {
	banRangeLog.mu.Lock()
	defer banRangeLog.mu.Unlock()
	if banRangeLog.syncs--; banRangeLog.syncs == 0 {
		// a ban that was lifted again must not reach the next sync, which no longer sees the unban
		var kept []banRangeChange
		for _, c := range banRangeLog.changes {
			if c.cut {
				kept = slices.DeleteFunc(kept, func(o banRangeChange) bool { return overlap(o.cidr, c.cidr) })
			} else if time.Since(c.at) <= storedAfter {
				kept = append(kept, c)
			}
		}
		banRangeLog.changes = kept
	}
}

// Apply brings the permanent elements of one family to what bans and unbans have made of them since
// the sync began. changed is false when there was nothing to do. The caller holds LockBanRanges.
func (s *BanRangeSync) Apply(elements []string, v4 bool) (out []string, changed bool) {
	if s == nil {
		return elements, false
	}
	banRangeLog.mu.Lock()
	changes := slices.Clone(banRangeLog.changes)
	banRangeLog.mu.Unlock()
	type item struct {
		text string
		span wlSpan
	}
	var items []item
	for _, c := range changes {
		target, err := parseWLSpan(c.cidr, v4)
		if err != nil || c.at.Before(s.from) {
			continue // the other family, or stored before the sync began
		}
		if !changed {
			changed = true
			items = make([]item, 0, len(elements)+1)
			for _, e := range elements {
				if sp, err := parseWLSpan(e, v4); err == nil {
					items = append(items, item{e, sp})
				}
			}
		}
		if !c.cut {
			items = append(items, item{c.cidr, target})
			continue
		}
		cuts := []wlSpan{target}
		for _, k := range c.keep {
			if sp, err := parseWLSpan(k, v4); err == nil {
				cuts, _ = subtractWLSpan(cuts, sp)
			}
		}
		next := make([]item, 0, len(items))
		for _, it := range items {
			if it.span.to.Less(target.from) || target.to.Less(it.span.from) {
				next = append(next, it)
				continue
			}
			rest, removed := []wlSpan{it.span}, false
			for _, cut := range cuts {
				var r bool
				rest, r = subtractWLSpan(rest, cut)
				removed = removed || r
			}
			if !removed {
				next = append(next, it)
				continue
			}
			for _, r := range rest {
				next = append(next, item{r.String(), r})
			}
		}
		items = next
	}
	if !changed {
		return elements, false
	}
	out = make([]string, len(items))
	for i, it := range items {
		out[i] = it.text
	}
	return out, true
}
