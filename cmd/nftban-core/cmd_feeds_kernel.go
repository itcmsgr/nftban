// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="cmd_feeds_kernel"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="nftban-core feeds effective --kernel: how many stored entries of the enforced feeds are in the kernel blacklist sets, per family. Read by the health checks (BUG-HEALTH-NO-FEED-KERNEL-PARITY-CHECK-EMPTY-FEED-SET-INVISIBLE)."
// meta:inventory.files="/var/lib/nftban/feeds/*.txt"
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"

package main

import (
	"fmt"
	"net/netip"
	"slices"
	"sort"
	"strings"

	"github.com/itcmsgr/nftban/internal/feeds"
	"github.com/itcmsgr/nftban/internal/netutil"
	"github.com/itcmsgr/nftban/internal/ruleset"
	"github.com/itcmsgr/nftban/internal/setsync"
)

// feedKernelCount compares one family. Stored are the entries of the enforced feed files that
// the full sync loads (public, not oversized, not covered by the whitelist). Loaded are those
// with at least one address in the kernel set. Entries are looked up one by one, never compared
// by number: blacklist_ipv4/_ipv6 also hold country ranges and the kernel merges neighbours.
type feedKernelCount struct {
	Stored int `json:"stored"`
	Loaded int `json:"loaded"`
}

type addrSpan struct{ lo, hi netip.Addr }

// parseSpan reads "a", "a/n" or "a-b".
func parseSpan(s string) (addrSpan, bool) {
	if a, b, ok := strings.Cut(s, "-"); ok {
		lo, err1 := netip.ParseAddr(a)
		hi, err2 := netip.ParseAddr(b)
		return addrSpan{lo, hi}, err1 == nil && err2 == nil
	}
	if !strings.Contains(s, "/") {
		a, err := netip.ParseAddr(s)
		return addrSpan{a, a}, err == nil
	}
	p, err := netip.ParsePrefix(s)
	if err != nil {
		return addrSpan{}, false
	}
	p = p.Masked()
	hi := p.Addr().AsSlice()
	for i := p.Bits(); i < len(hi)*8; i++ {
		hi[i/8] |= 0x80 >> (i % 8)
	}
	last, _ := netip.AddrFromSlice(hi)
	return addrSpan{p.Addr(), last}, true
}

// spansOf parses the elements of a kernel set, sorted, overlaps joined.
func spansOf(elems []ruleset.Element) []addrSpan {
	in := make([]addrSpan, 0, len(elems))
	for _, e := range elems {
		if s, ok := parseSpan(e.Key); ok {
			in = append(in, s)
		}
	}
	slices.SortFunc(in, func(a, b addrSpan) int { return a.lo.Compare(b.lo) })
	var out []addrSpan
	for _, s := range in {
		if n := len(out); n > 0 && s.lo.Compare(out[n-1].hi) <= 0 {
			if out[n-1].hi.Less(s.hi) {
				out[n-1].hi = s.hi
			}
			continue
		}
		out = append(out, s)
	}
	return out
}

// find returns the first span that ends at or after a.
func find(spans []addrSpan, a netip.Addr) (addrSpan, bool) {
	i := sort.Search(len(spans), func(i int) bool { return !spans[i].hi.Less(a) })
	if i == len(spans) {
		return addrSpan{}, false
	}
	return spans[i], true
}

// feedsInKernel counts per family ("v4", "v6"). A family whose blacklist set does not exist is
// left out. An unreadable set or feed file is an error, never a count of zero.
func feedsInKernel(feedsDir string, enforced []string, read func(family, set string) ([]ruleset.Element, bool, error)) (map[string]feedKernelCount, error) {
	ip4, ip6, cidr4, cidr6, err := feeds.LoadEnforcedFeeds(feedsDir, enforced)
	if err != nil {
		return nil, err
	}
	out := map[string]feedKernelCount{}
	for _, f := range []struct {
		key, family, bits string
		single, cidr      map[string]bool
	}{{"v4", "ip", "/32", ip4, cidr4}, {"v6", "ip6", "/128", ip6, cidr6}} {
		elems, present, err := read(f.family, "blacklist_ip"+f.key)
		if err != nil {
			return nil, err
		}
		if !present {
			continue
		}
		white, _, err := read(f.family, "whitelist_ip"+f.key)
		if err != nil {
			return nil, err
		}
		live, trusted := spansOf(elems), spansOf(white)

		entries := make(map[string]bool, len(f.single)+len(f.cidr))
		for ip := range f.single {
			entries[ip+f.bits] = true
		}
		for c := range f.cidr {
			entries[c] = true
		}
		list := make([]string, 0, len(entries))
		for e := range entries {
			if reject, _ := netutil.EnforcementClassRejectPrefix(e); !reject {
				list = append(list, e)
			}
		}
		list, _ = setsync.FilterProblematicCIDRs(list)

		var c feedKernelCount
		for _, e := range list {
			s, ok := parseSpan(e)
			if !ok {
				continue
			}
			if l, ok := find(live, s.lo); ok && l.lo.Compare(s.hi) <= 0 {
				c.Stored++
				c.Loaded++
				continue
			}
			if t, ok := find(trusted, s.lo); ok && t.lo.Compare(s.lo) <= 0 && t.hi.Compare(s.hi) >= 0 {
				continue // the full sync takes whitelisted addresses out
			}
			c.Stored++
		}
		out[f.key] = c
	}
	return out, nil
}

// addFeedsInKernel puts the counts into the `feeds effective` document: "kernel" on success,
// "kernel_error" when they could not be established.
func addFeedsInKernel(out map[string]interface{}, feedsDir string, enforced []string) {
	k, err := feedsInKernel(feedsDir, enforced, ruleset.NftSetReaderPresent)
	if err != nil {
		out["kernel_error"] = fmt.Sprint(err)
		return
	}
	out["kernel"] = k
}
