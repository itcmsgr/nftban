// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// BUG-HEALTH-NO-FEED-KERNEL-PARITY-CHECK-EMPTY-FEED-SET-INVISIBLE (v1.242): in-memory unit test,
// the kernel read is a seam; no nft, no traffic, no firewall change.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/ruleset"
)

func TestFeedsInKernel(t *testing.T) {
	dir := t.TempDir()
	put := func(name, body string) {
		if err := os.WriteFile(filepath.Join(dir, name+".txt"), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	// 10.0.0.1 is private: the full sync never loads it.
	put("a", "# list\n45.0.0.0\n45.0.0.2\n45.0.1.0/24\n10.0.0.1\n2a00:1450::1\n2a00:1451::/32\n")
	put("b", "45.0.0.2 # also in a\n45.0.0.4\n")

	run := func(sets map[string][]string) map[string]feedKernelCount {
		t.Helper()
		got, err := feedsInKernel(dir, []string{"a", "b"}, func(_, set string) ([]ruleset.Element, bool, error) {
			keys, ok := sets[set]
			var out []ruleset.Element
			for _, k := range keys {
				out = append(out, ruleset.Element{Key: k})
			}
			return out, ok, nil
		})
		if err != nil {
			t.Fatal(err)
		}
		return got
	}
	empty := map[string][]string{"blacklist_ipv4": {}, "blacklist_ipv6": {}}
	for name, c := range map[string]struct {
		sets   map[string][]string
		v4, v6 feedKernelCount
	}{
		"both sets empty": {empty, feedKernelCount{4, 0}, feedKernelCount{2, 0}},
		"all present, merged by the kernel": {map[string][]string{
			"blacklist_ipv4": {"45.0.0.0-45.0.1.255"}, "blacklist_ipv6": {"2a00:1450::1", "2a00:1451::/32"}},
			feedKernelCount{4, 4}, feedKernelCount{2, 2}},
		"only country ranges in the set": {map[string][]string{
			"blacklist_ipv4": {"5.0.0.0/16", "46.0.0.0/12", "200.0.0.0/16"}, "blacklist_ipv6": {"2a00:1450::1"}},
			feedKernelCount{4, 0}, feedKernelCount{2, 1}},
		"whitelisted entries are not expected": {map[string][]string{
			"blacklist_ipv4": {"45.0.0.4", "45.0.1.1-45.0.1.255"}, "blacklist_ipv6": {},
			"whitelist_ipv4": {"45.0.0.0/30", "45.0.1.0"}, "whitelist_ipv6": {"2a00:1450::/31"}},
			feedKernelCount{2, 2}, feedKernelCount{0, 0}},
	} {
		if got := run(c.sets); got["v4"] != c.v4 || got["v6"] != c.v6 {
			t.Errorf("%s: got %+v, want v4 %+v v6 %+v", name, got, c.v4, c.v6)
		}
	}
	if got := run(map[string][]string{"blacklist_ipv4": {}}); len(got) != 1 {
		t.Errorf("a family without a set must be left out: %+v", got)
	}
	if _, err := feedsInKernel(dir, []string{"a"}, func(string, string) ([]ruleset.Element, bool, error) {
		return nil, false, errors.New("no permission")
	}); err == nil {
		t.Error("an unreadable set was counted")
	}
}

func TestFeedsInKernelLargeList(t *testing.T) {
	dir := t.TempDir()
	const n = 100000
	var body strings.Builder
	elems := make([]ruleset.Element, 0, n)
	for i := 0; i < n; i++ {
		ip := fmt.Sprintf("45.%d.%d.%d", i>>15, i>>7&255, i<<1&255)
		body.WriteString(ip + "\n")
		elems = append(elems, ruleset.Element{Key: ip})
	}
	if err := os.WriteFile(filepath.Join(dir, "big.txt"), []byte(body.String()), 0o600); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	got, err := feedsInKernel(dir, []string{"big"}, func(_, set string) ([]ruleset.Element, bool, error) {
		if set == "blacklist_ipv4" {
			return elems[:n/4], true, nil
		}
		return nil, true, nil
	})
	if err != nil || got["v4"] != (feedKernelCount{n, n / 4}) {
		t.Fatalf("got %+v, %v", got, err)
	}
	if d := time.Since(start); d > 10*time.Second {
		t.Errorf("%d entries took %s", n, d)
	}
}
