// =============================================================================
// NFTBan v1.241 - the alerts log never follows a link (FS-NOFOLLOW, D13 A)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="alerts_log_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. Before, the collector (nftband, root) opened alerts.log by name. L1: a link at the file is refused. L2: a linked watchdog directory cannot lead the write outside the log directory. L3: an ordinary alert is written. Hermetic: temp dirs only."
// meta:input="None"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package stats

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// linkFixture returns a private directory and a victim file outside it.
func linkFixture(t *testing.T) (dir, victim string) {
	t.Helper()
	base := t.TempDir()
	dir, victim = filepath.Join(base, "d"), filepath.Join(base, "victim")
	if err := os.Mkdir(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(victim, []byte("precious\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return dir, victim
}

func link(t *testing.T, target, name string) {
	t.Helper()
	if err := os.Symlink(target, name); err != nil {
		t.Fatal(err)
	}
}

func untouched(t *testing.T, victim, what string) {
	t.Helper()
	if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
		t.Errorf("%s: the link target was written (%d bytes)", what, len(b))
	}
}

func TestAlertsLogStaysInLogDirectory(t *testing.T) {
	dir, victim := linkFixture(t)
	write := func(p string) { (&Collector{config: &Config{AlertsLog: p}}).logAlert(Alert{Message: "fixture"}) }
	wd := filepath.Join(dir, "watchdog")
	write(filepath.Join(wd, "alerts.log"))
	if b, err := os.ReadFile(filepath.Join(wd, "alerts.log")); err != nil || !strings.Contains(string(b), "fixture") {
		t.Fatalf("L3: alert not written: %q %v", b, err)
	}
	link(t, victim, filepath.Join(wd, "linked.log"))
	write(filepath.Join(wd, "linked.log"))
	untouched(t, victim, "L1")

	out := t.TempDir()
	link(t, out, filepath.Join(dir, "wd2"))
	write(filepath.Join(dir, "wd2", "alerts.log"))
	if ents, _ := os.ReadDir(out); len(ents) != 0 {
		t.Error("L2: the log was created through a linked directory")
	}
}
