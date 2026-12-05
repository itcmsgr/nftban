// =============================================================================
// NFTBan v1.239.2 - one real unban = exactly one UNBANNED record, written by nftband only
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="unban_single_record_v1239_2_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="In-memory unit test, reserved documentation IPs, no traffic/firewall change. BUG-BANLOG-MANUAL-UNBAN-LOGGED-TWICE-DAEMON-UTC-CLI-LOCAL (v1.239.1 RC: every manual unban had two UNBANNED lines, nftband + nftban-core). recordUnbanResult with removed=true writes exactly one record through unbanLogWriter (recorded, never the host bans.log); removed=false writes none. Source guard: cmd/nftban-core/cmd_unban.go no longer calls banlog, and no other non-test Go file calls banlog.LogUnban*. The real path (installed package, kernel removal, bans.log line count) is a v1.239.2 RC row."
// meta:input="recordUnbanResult; repo Go sources (read-only)"
// meta:output="t.Error on a wrong record count or a second writer"
// meta:depends="testing"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

func TestRecordUnbanResult_OneRecordPerRealRemoval_v1239_2(t *testing.T) {
	var calls []string
	orig := unbanLogWriter
	unbanLogWriter = func(ip, source, country, reason, banID string) error {
		calls = append(calls, ip+"|"+source+"|"+banID)
		return nil
	}
	defer func() { unbanLogWriter = orig }()

	d := newTestDaemon()
	defer d.bus.Close()
	d.banIDMap.Store("192.0.2.10", "abc123")

	d.recordUnbanResult("192.0.2.10", true)
	if len(calls) != 1 {
		t.Fatalf("real removal: %d UNBANNED records, want exactly 1: %q", len(calls), calls)
	}
	if calls[0] != "192.0.2.10|manual|abc123" {
		t.Errorf("record = %q, want ip|manual|<ban id of the original ban>", calls[0])
	}

	calls = nil
	d.recordUnbanResult("192.0.2.11", false)
	if len(calls) != 0 {
		t.Errorf("nothing removed: %d UNBANNED records, want 0: %q", len(calls), calls)
	}
}

// TestUnbanRecord_SingleWriterInSource_v1239_2 fails if a second writer of the UNBANNED record
// comes back (the v1.41.0..v1.239.1 shape: nftban-core wrote one after nftband had written one).
func TestUnbanRecord_SingleWriterInSource_v1239_2(t *testing.T) {
	root := filepath.Join("..", "..")
	cli, err := os.ReadFile(filepath.Join(root, "cmd", "nftban-core", "cmd_unban.go"))
	if err != nil {
		t.Fatalf("read cmd_unban.go: %v", err)
	}
	if strings.Contains(string(cli), "banlog.") {
		t.Error("cmd/nftban-core/cmd_unban.go calls banlog: nftband already writes the UNBANNED record (second line per unban)")
	}
	// A call or a function reference (unbanLogWriter = banlog.LogUnbanWithID) both count.
	writer := regexp.MustCompile(`banlog\.LogUnban(WithID|WithReason)?\b`)
	var found []string
	for _, dir := range []string{"cmd", "internal", "pkg"} {
		_ = filepath.Walk(filepath.Join(root, dir), func(p string, info os.FileInfo, err error) error {
			if err != nil || info.IsDir() || !strings.HasSuffix(p, ".go") || strings.HasSuffix(p, "_test.go") {
				return nil
			}
			b, rerr := os.ReadFile(p)
			if rerr == nil && writer.Match(b) {
				found = append(found, filepath.ToSlash(p))
			}
			return nil
		})
	}
	if len(found) != 1 || !strings.HasSuffix(found[0], "cmd/nftband/daemon_handlers_ban.go") {
		t.Errorf("UNBANNED writers outside banlog itself = %v; want only cmd/nftband/daemon_handlers_ban.go", found)
	}
}
