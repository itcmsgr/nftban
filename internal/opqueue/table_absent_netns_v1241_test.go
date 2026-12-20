// =============================================================================
// NFTBan v1.241 - opqueue wrapper made while the ruleset is absent
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="table_absent_netns_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="BOOT-RULESET-LOAD-FAILURE stage b, real kernel in a private netns: the opqueue wrapper is created with NO nftban tables (daemon start before the ruleset) and creates none; a write fails naming the absent table; after the ruleset is installed (stand-in for nftban firewall rebuild) the SAME wrapper writes the element without being recreated (no daemon restart). Documentation IPs, no traffic."
// meta:input="private network namespace"
// meta:output="t.Error on mismatch"
// meta:depends="testing, nft"
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars="NFTBAN_NETNS_TEST"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root inside a private netns"
// =============================================================================
package opqueue

import (
	"errors"
	"os/exec"
	"strings"
	"testing"

	nftsync "github.com/itcmsgr/nftban/internal/setsync"
)

func TestWrapperStartsWithoutTablesAndResumesAfterRebuild(t *testing.T) {
	requirePrivateNetns(t)
	_ = exec.Command("nft", "flush", "ruleset").Run() // private netns only (checked above)

	nft, err := nftsync.NewNFTManager()
	if err != nil {
		t.Fatal(err)
	}
	w, err := NewNFTBackendWrapper(nft)
	if err != nil {
		t.Fatalf("wrapper with absent tables must still be created (degradable start): %v", err)
	}
	if out, _ := exec.Command("nft", "list", "tables").CombinedOutput(); strings.Contains(string(out), "nftban") {
		t.Fatalf("the wrapper created a table: %s", out)
	}
	elem := []SetElement{{Value: "192.0.2.61", TTL: 600}}
	if n, err := w.AddElements("nftban", "http_bot_ban", elem); n != 0 || !errors.Is(err, nftsync.ErrTableAbsent) {
		t.Fatalf("write with the table absent: applied=%d err=%v, want 0 + ErrTableAbsent", n, err)
	}
	if out, _ := exec.Command("nft", "list", "tables").CombinedOutput(); strings.Contains(string(out), "nftban") {
		t.Fatalf("a failed write created a table: %s", out)
	}

	// Stand-in for `nftban firewall rebuild`: the ruleset (table + set) appears.
	load := exec.Command("nft", "-f", "-")
	load.Stdin = strings.NewReader("table ip nftban {\n set http_bot_ban { type ipv4_addr; flags timeout; }\n}\n")
	if out, err := load.CombinedOutput(); err != nil {
		t.Fatalf("install ruleset: %v: %s", err, out)
	}
	if n, err := w.AddElements("nftban", "http_bot_ban", elem); n != 1 || err != nil {
		t.Fatalf("same wrapper after the ruleset appeared: applied=%d err=%v, want 1 + nil", n, err)
	}
	if got := strings.Join(nftSetElems(t, "ip", "http_bot_ban"), ","); !strings.Contains(got, "192.0.2.61") {
		t.Fatalf("element not in the kernel set: %q", got)
	}
}
