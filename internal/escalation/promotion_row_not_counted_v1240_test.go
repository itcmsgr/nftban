// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="escalation_promotion_row_not_counted_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, no traffic/firewall change; documentation IPs except the persistence fixture 5.6.7.8 (the writer refuses documentation ranges by design). v1.240 srv4 review F7: nftband now writes one bans.log BANNED row (source persistent, timeout 0, class permanent) when it promotes a repeat offender. That row is the result of the count, not a detector ban: CountRecentBans does not count it, and AddToPersistentOffenders reports created=true only the first time."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package escalation

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestCountRecentBans_SkipsPromotionRow_V1240(t *testing.T) {
	path := filepath.Join(t.TempDir(), "bans.log")
	now := time.Now()
	d, tm := now.Format("2006-01-02"), now.Format("15:04:05")
	rows := fmt.Sprintf("%s|%s|login|203.0.113.81|UNK|BANNED|ssh|a1|900|temp\n", d, tm) +
		fmt.Sprintf("%s|%s|login|203.0.113.81|UNK|BANNED|ssh|a2|900|temp\n", d, tm) +
		fmt.Sprintf("%s|%s|persistent|203.0.113.81|UNK|BANNED|>=2 bans in 24h0m0s from login|a3|0|permanent\n", d, tm)
	if err := os.WriteFile(path, []byte(rows), 0o600); err != nil {
		t.Fatal(err)
	}
	n, err := CountRecentBans(path, "203.0.113.81", time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	if n != 2 {
		t.Fatalf("CountRecentBans = %d, want 2 (the promotion row is not a detector ban)", n)
	}
}

// 5.6.7.8 as in internal/persistence tests: the writer refuses documentation ranges by design.
func TestAddToPersistentOffenders_CreatedOnlyOnce_V1240(t *testing.T) {
	dir := t.TempDir()
	confPath := filepath.Join(dir, "blacklist.d", "30-persistent-offenders.conf")
	if err := os.MkdirAll(filepath.Dir(confPath), 0o750); err != nil {
		t.Fatal(err)
	}
	created, err := AddToPersistentOffenders(confPath, "5.6.7.8", "test")
	if err != nil || !created {
		t.Fatalf("first add: created=%v err=%v, want true/nil", created, err)
	}
	created, err = AddToPersistentOffenders(confPath, "5.6.7.8", "test")
	if err != nil || created {
		t.Fatalf("second add: created=%v err=%v, want false/nil", created, err)
	}
}
