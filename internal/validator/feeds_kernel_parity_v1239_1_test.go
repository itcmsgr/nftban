// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package validator

// v1.239.1 O1 (v1.239.0 RC R1/R2): feeds enforced while blacklist_ipv4 + blacklist_ipv6 hold 0
// elements was judged only by the shell diagnostics path (#1579); `nftban health`, `health check`
// and `health json` run this validator and said nothing. In-memory unit tests: the feed authority
// and the kernel set reads are seams, no host nft, no nftban-core.

import (
	"fmt"
	"strings"
	"testing"
	"time"
)

// No unit test in this package may reach a real nftban-core on a lab host: the authority seam
// defaults to "undecidable" for every test; the tests below set it explicitly.
func init() { feedsAuthorityFunc = func() feedsAuthority { return feedsAuthority{} } }

func feedsParityRun(t *testing.T, enforced int, authOK bool, sets map[string][3]int) ([]Finding, Status) {
	t.Helper()
	cleanup := setupTestConfig(t, map[string]string{
		"conf.d/feeds.conf":       feedsConfWithTorExits,
		"nftban.conf.local":       "FEED_TOR_EXITS_ENABLED=\"true\"\n",
		"conf.d/geoban/main.conf": `GEOBAN_ENABLED="false"`,
	})
	t.Cleanup(cleanup)
	tmp := t.TempDir()
	t.Cleanup(withDataDir(t, tmp))
	writeFeedFile(t, tmp, "tor_exits.txt", time.Hour)

	oldA, oldS := feedsAuthorityFunc, countSetElementsStateFunc
	t.Cleanup(func() { feedsAuthorityFunc, countSetElementsStateFunc = oldA, oldS })
	feedsAuthorityFunc = func() feedsAuthority {
		return feedsAuthority{OK: authOK, MasterKnown: authOK, Master: authOK, Enforced: enforced}
	}
	countSetElementsStateFunc = func(_, name string) (int, bool, bool) {
		v, ok := sets[name] // {count, exists(0/1), unknown(0/1)}
		if !ok {
			return 0, true, false
		}
		return v[0], v[1] == 1, v[2] == 1
	}
	moduleFindings = nil
	evaluateBlacklist(buildDoc(nil, nil))
	res := &ValidationResult{Status: StatusProtected, Findings: append([]Finding(nil), moduleFindings...)}
	return moduleFindings, evaluateOverallStatus(res)
}

func findCode(fs []Finding, code string) *Finding {
	for i := range fs {
		if fs[i].Code == code {
			return &fs[i]
		}
	}
	return nil
}

func TestFeedsKernelParity_EnforcedButBothSetsEmpty_ErrorDegraded(t *testing.T) {
	fs, st := feedsParityRun(t, 2, true, map[string][3]int{"blacklist_ipv4": {0, 1, 0}, "blacklist_ipv6": {0, 1, 0}})
	f := findCode(fs, CodeFeedsKernelEmpty)
	if f == nil {
		t.Fatalf("no %s finding: %+v", CodeFeedsKernelEmpty, fs)
	}
	if f.Severity != SeverityError || !strings.Contains(f.Message, "kernel blacklist set is empty") ||
		!strings.Contains(f.Message, "2 feed(s) enforced") || f.Remediation != "Run: nftban sync" {
		t.Fatalf("finding = %+v", *f)
	}
	if st != StatusDegraded {
		t.Fatalf("overall status = %s, want DEGRADED (firewall is up; feed protection is gone)", st)
	}
}

func TestFeedsKernelParity_SetUnreadable_WarnNeverOK(t *testing.T) {
	fs, _ := feedsParityRun(t, 1, true, map[string][3]int{"blacklist_ipv4": {0, 0, 1}, "blacklist_ipv6": {0, 1, 0}})
	if f := findCode(fs, CodeFeedsKernelUnknown); f == nil || f.Severity != SeverityWarn {
		t.Fatalf("want %s warn, got %+v", CodeFeedsKernelUnknown, fs)
	}
	if findCode(fs, CodeFeedsKernelEmpty) != nil {
		t.Fatalf("an unreadable set was taken as empty: %+v", fs)
	}
}

func TestFeedsKernelParity_NoFalseAlarms(t *testing.T) {
	cases := []struct {
		name     string
		enforced int
		authOK   bool
		sets     map[string][3]int
	}{
		{"ipv4 set has elements", 2, true, map[string][3]int{"blacklist_ipv4": {5, 1, 0}, "blacklist_ipv6": {0, 1, 0}}},
		{"ipv6 set has elements", 2, true, map[string][3]int{"blacklist_ipv4": {0, 1, 0}, "blacklist_ipv6": {3, 1, 0}}},
		{"nothing enforced (expired/master off)", 0, true, map[string][3]int{"blacklist_ipv4": {0, 1, 0}, "blacklist_ipv6": {0, 1, 0}}},
		{"authority undecidable", 2, false, map[string][3]int{"blacklist_ipv4": {0, 1, 0}, "blacklist_ipv6": {0, 1, 0}}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			fs, _ := feedsParityRun(t, c.enforced, c.authOK, c.sets)
			if findCode(fs, CodeFeedsKernelEmpty) != nil || findCode(fs, CodeFeedsKernelUnknown) != nil {
				t.Fatalf("unexpected feeds finding: %+v", fs)
			}
		})
	}
}

// v1.242: the stored entries are looked up, so a set filled by country ranges, a set that lost most
// feed entries and an empty IPv6 set beside a full IPv4 set are seen.
func TestFeedsKernelParity_StoredEntriesAbsent(t *testing.T) {
	doc := `{"master":true,"enforced":["tor_exits"],"kernel":{"v4":{"stored":%d,"loaded":%d},"v6":{"stored":%d,"loaded":%d}}}`
	for _, c := range []struct {
		name string
		n    [4]int
		want string // "" = no finding
	}{
		{"all present", [4]int{15071, 15071, 40, 40}, ""},
		{"new file, not synced yet", [4]int{1000, 600, 0, 0}, ""},
		{"country ranges only", [4]int{15071, 0, 0, 0}, "only 0 of 15071 stored IPv4 feed entries"},
		{"most lost", [4]int{15071, 120, 0, 0}, "only 120 of 15071 stored IPv4 feed entries"},
		{"IPv6 empty", [4]int{15071, 15071, 40, 0}, "only 0 of 40 stored IPv6 feed entries"},
	} {
		t.Run(c.name, func(t *testing.T) {
			auth := parseFeedsAuthority([]byte(fmt.Sprintf(doc, c.n[0], c.n[1], c.n[2], c.n[3])))
			old := countSetElementsStateFunc
			t.Cleanup(func() { countSetElementsStateFunc = old })
			countSetElementsStateFunc = func(string, string) (int, bool, bool) { return 500, true, false }
			moduleFindings = nil
			evaluateFeedsKernelParity(auth)
			f := findCode(moduleFindings, CodeFeedsKernelEmpty)
			if c.want == "" {
				if f != nil {
					t.Fatalf("false alarm: %+v", *f)
				}
				return
			}
			if f == nil || f.Severity != SeverityError || !strings.Contains(f.Message, c.want) || f.Remediation != "Run: nftban sync" {
				t.Fatalf("want error with %q, got %+v", c.want, moduleFindings)
			}
		})
	}
}
