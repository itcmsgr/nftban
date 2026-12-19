// =============================================================================
// NFTBan v1.241 - backend: absent table is logged once per transition
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="table_absent_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="BOOT-RULESET-LOAD-FAILURE stage b: an absent nftban table is logged once (ERROR with authority, INFO without), not on every retry; a found table logs the resume once; refreshIfTablesAbsent is bounded. Hermetic (no netlink)."
// meta:input="captured log output"
// meta:output="t.Error on mismatch"
// meta:depends="testing"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package nftbackend

import (
	"bytes"
	"errors"
	"fmt"
	"log"
	"strings"
	"testing"
	"time"

	nftsync "github.com/itcmsgr/nftban/internal/setsync"
)

func captureLog(t *testing.T) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	old, oldFlags := log.Writer(), log.Flags()
	log.SetOutput(&buf)
	log.SetFlags(0)
	t.Cleanup(func() { log.SetOutput(old); log.SetFlags(oldFlags) })
	return &buf
}

func TestAbsentTableLoggedOncePerTransition(t *testing.T) {
	oldGate := nftsync.WriteGate
	t.Cleanup(func() { nftsync.WriteGate = oldGate })
	nftsync.WriteGate = nil
	buf := captureLog(t)
	b := &Backend{}
	absent := fmt.Errorf("ip %w", nftsync.ErrTableAbsent)
	for i := 0; i < 5; i++ {
		b.logFamilyInit("ipv4", absent)
	}
	if n := strings.Count(buf.String(), "ERROR: ipv4 nftban table absent"); n != 1 {
		t.Fatalf("absent logged %d times, want 1:\n%s", n, buf.String())
	}
	b.logFamilyInit("ipv4", nil)
	b.logFamilyInit("ipv4", nil)
	if n := strings.Count(buf.String(), "table found"); n != 1 {
		t.Fatalf("resume logged %d times, want 1:\n%s", n, buf.String())
	}
	// Without firewall authority the absence is intended: INFO, not ERROR.
	nftsync.WriteGate = func() error { return errors.New("no authority") }
	buf.Reset()
	b.logFamilyInit("ipv6", absent)
	if !strings.Contains(buf.String(), "INFO: ipv6 nftban table absent") || strings.Contains(buf.String(), "ERROR") {
		t.Fatalf("no-authority log = %q", buf.String())
	}
	// Another error is still an ERROR (and is not the absent wording).
	buf.Reset()
	b.logFamilyInit("ipv4", errors.New("netlink: permission denied"))
	if !strings.Contains(buf.String(), "ERROR: ipv4 table init failed") {
		t.Fatalf("other error log = %q", buf.String())
	}
}

func TestRefreshIfTablesAbsentIsBounded(t *testing.T) {
	b := &Backend{} // nft == nil: refresh is a no-op and must not panic
	b.refreshIfTablesAbsent()
	b.lastAbsentRetry = time.Now()
	before := b.lastAbsentRetry
	b.refreshIfTablesAbsent()
	if b.lastAbsentRetry != before {
		t.Fatalf("refresh ran inside the bound")
	}
}
