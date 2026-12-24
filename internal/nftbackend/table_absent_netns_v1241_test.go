// =============================================================================
// NFTBan v1.241 - backend started while the ruleset is absent
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="table_absent_netns_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="BOOT-RULESET-LOAD-FAILURE stage b, real kernel in a private netns (NFTBAN_TEST_PRIVATE_NETNS=1 under unshare -Urn): nftbackend.New() with NO nftban tables creates none (before v1.241 it created the hookless tables+sets); writes fail and create nothing; after the tables appear (stand-in for nftban firewall rebuild) the SAME backend re-resolves its tables and sets within the bounded refresh and writes, no restart. Documentation IP into the whitelist set (ban paths refuse documentation ranges by design), no traffic."
// meta:input="private network namespace"
// meta:output="t.Error on mismatch"
// meta:depends="testing, nft"
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars="NFTBAN_TEST_PRIVATE_NETNS"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="unprivileged user inside unshare -Urn"
// =============================================================================
package nftbackend

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestBackendStartsWithoutTablesAndResumesAfterRebuild(t *testing.T) {
	if os.Getenv("NFTBAN_TEST_PRIVATE_NETNS") != "1" {
		t.Skip("needs a private network namespace (NFTBAN_TEST_PRIVATE_NETNS=1 under unshare -Urn); never the host firewall")
	}
	tables := func() string { out, _ := exec.Command("nft", "list", "tables").CombinedOutput(); return string(out) }
	if strings.Contains(tables(), "nftban") {
		t.Fatalf("precondition: the namespace already has nftban tables: %s", tables())
	}
	b := New()
	if b.nft == nil {
		t.Skip("netlink unavailable in this namespace")
	}
	if got := tables(); strings.Contains(got, "nftban") {
		t.Fatalf("backend start CREATED a table (hookless state): %s", got)
	}
	ctx := context.Background()
	add := AddElementRequest{Table: "ip nftban", Set: "whitelist_ipv4", Element: "192.0.2.62"}
	if err := b.AddElement(ctx, add); err == nil {
		t.Fatalf("element add succeeded with no table")
	}
	_, _ = b.Unban(ctx, UnbanRequest{IP: "192.0.2.62"}) // a write attempt while absent
	if got := tables(); strings.Contains(got, "nftban") {
		t.Fatalf("a write attempt created a table: %s", got)
	}

	// Stand-in for `nftban firewall rebuild`: the tables appear (the rebuild brings chains and
	// sets too; the backend creates its cached sets inside an existing table).
	for _, fam := range []string{"ip", "ip6"} {
		if out, err := exec.Command("nft", "add", "table", fam, "nftban").CombinedOutput(); err != nil {
			t.Fatalf("add table %s: %v: %s", fam, err, out)
		}
	}
	time.Sleep(absentRetryInterval + 200*time.Millisecond)
	// The next ban-path call refreshes the cached tables/sets (bounded), no restart.
	if _, err := b.Unban(ctx, UnbanRequest{IP: "192.0.2.62"}); err != nil {
		t.Fatalf("unban after the tables appeared: %v", err)
	}
	b.mu.Lock()
	ready := b.tableIPv4 != nil && b.tableIPv6 != nil && b.setBlacklistManualIPv4 != nil && b.setBlacklistIPv4 != nil && b.setWhitelistIPv4 != nil
	b.mu.Unlock()
	if !ready {
		t.Fatalf("backend did not pick up the installed tables")
	}
	if err := b.AddElement(ctx, add); err != nil {
		t.Fatalf("element add after the tables appeared: %v", err)
	}
	out, _ := exec.Command("nft", "list", "set", "ip", "nftban", "whitelist_ipv4").CombinedOutput()
	if !strings.Contains(string(out), "192.0.2.62") {
		t.Fatalf("element not in the kernel set: %s", out)
	}

	// The manual ban sets are hash sets: flush empties them, and a missing one comes back as a hash set.
	for _, c := range [][3]string{{"ip", "blacklist_manual_ipv4", "192.0.2.5"}, {"ip6", "blacklist_manual_ipv6", "2001:db8::5"}} {
		req := FlushSetRequest{Table: c[0] + " nftban", Set: c[1]}
		if out, err := exec.Command("nft", "add", "element", c[0], "nftban", c[1], "{ "+c[2]+" }").CombinedOutput(); err != nil { // #nosec G204 -- fixed test values
			t.Fatalf("add %s: %v: %s", c[1], err, out)
		}
		for _, step := range []string{"with an element", "set missing"} {
			if step == "set missing" {
				if out, err := exec.Command("nft", "delete", "set", c[0], "nftban", c[1]).CombinedOutput(); err != nil { // #nosec G204 -- fixed test values
					t.Fatalf("delete %s: %v: %s", c[1], err, out)
				}
			}
			if err := b.FlushSet(ctx, req); err != nil {
				t.Fatalf("flush %s (%s): %v", c[1], step, err)
			}
			out, err := exec.Command("nft", "list", "set", c[0], "nftban", c[1]).CombinedOutput() // #nosec G204 -- fixed test values
			if err != nil || strings.Contains(string(out), "elements") || strings.Contains(string(out), "interval") {
				t.Fatalf("%s after the flush (%s): %v: %s", c[1], step, err, out)
			}
		}
	}
}
