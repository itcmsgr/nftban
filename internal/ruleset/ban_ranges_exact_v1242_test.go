// =============================================================================
// NFTBan v1.242 - ban_ranges_exact_v1242_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ban_ranges_exact_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-25"
// meta:description="The step after a boot, reload, rebuild or rollback load also separates network bans: a stored ban stays when the timed one next to it ends, from the loaded content and from the stored bans after a kernel dump was loaded, IPv4 and IPv6; without NFTBan tables nothing is created. The kernel arms run only as root with NFTBAN_NETNS_KERNEL_TEST=1 in a throwaway network namespace."
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars="NFTBAN_NETNS_KERNEL_TEST"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root for the kernel arm (inside a throwaway network namespace)"
// =============================================================================

package ruleset

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestBanRangesExact_Kernel(t *testing.T) {
	if os.Getenv("NFTBAN_NETNS_KERNEL_TEST") != "1" || os.Geteuid() != 0 {
		t.Skip("kernel arm: root + NFTBAN_NETNS_KERNEL_TEST=1 inside a throwaway network namespace only")
	}
	type fam struct{ name, set, typ, stored, storedIP, timed, timedIP string }
	fams := []fam{
		{"ip", "blacklist_ipv4", "ipv4_addr", "45.33.32.56/31", "45.33.32.57", "45.33.32.54/31", "45.33.32.54"},
		{"ip6", "blacklist_ipv6", "ipv6_addr", "2600:3c01::f03c:9200/120", "2600:3c01::f03c:9201", "2600:3c01::f03c:9100/120", "2600:3c01::f03c:9101"},
	}
	nft := func(in string, args ...string) (string, error) {
		c := exec.Command("nft", args...)
		c.Stdin = strings.NewReader(in)
		out, err := c.CombinedOutput()
		return string(out), err
	}
	has := func(f fam, ip string) bool {
		_, err := nft("", "get", "element", f.name, "nftban", f.set, "{ "+ip+" }")
		return err == nil
	}
	drop := func() {
		for _, f := range fams {
			_, _ = nft("", "delete", "table", f.name, "nftban")
		}
	}
	t.Cleanup(drop)
	load := func() (string, time.Time) {
		t.Helper()
		var schema, content strings.Builder
		for _, f := range fams {
			schema.WriteString("add table " + f.name + " nftban\ndelete table " + f.name + " nftban\nadd table " + f.name + " nftban\n" +
				"add set " + f.name + " nftban " + f.set + " { type " + f.typ + "; flags interval,timeout; auto-merge; }\n")
			writeAdds(&content, f.name, f.set, []string{f.stored, withTimeout(f.timed, 3*time.Second)})
		}
		at := time.Now()
		if out, err := nft(schema.String()+content.String(), "-f", "-"); err != nil {
			t.Fatalf("load: %v %s", err, out)
		}
		return content.String(), at
	}
	cfg, data := t.TempDir(), t.TempDir()
	if err := os.MkdirAll(filepath.Join(cfg, "blacklist.d"), 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cfg, "blacklist.d", "manual.conf"), []byte(fams[0].stored+"\n"+fams[1].stored+"\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	for _, way := range []string{"loaded content", "stored bans"} {
		content, at := load()
		var err error
		if way == "loaded content" {
			_, err = WriteWhitelistExact(strings.NewReader(content), at)
		} else {
			_, err = SettleStoredBans(Options{ConfigDir: cfg, DataDir: data})
		}
		if err != nil {
			t.Fatalf("%s: %v", way, err)
		}
		for _, f := range fams {
			if !has(f, f.storedIP) || !has(f, f.timedIP) {
				t.Fatalf("%s %s: a ban is missing right after the step", way, f.name)
			}
		}
		time.Sleep(4 * time.Second)
		for _, f := range fams {
			if !has(f, f.storedIP) {
				t.Errorf("%s %s: the stored ban ended with the timed one", way, f.name)
			}
			if has(f, f.timedIP) {
				t.Errorf("%s %s: the timed ban did not end", way, f.name)
			}
		}
	}
	drop()
	if _, err := SettleStoredBans(Options{ConfigDir: cfg, DataDir: data}); err != nil {
		t.Errorf("no NFTBan table is not an error: %v", err)
	}
	if out, _ := nft("", "list", "tables"); strings.Contains(out, "nftban") {
		t.Errorf("the step made a table: %s", out)
	}
}
