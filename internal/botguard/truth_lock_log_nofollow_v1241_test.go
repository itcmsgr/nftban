// =============================================================================
// NFTBan v1.241 - BotScan evidence, hand-off lock and BotGuard logs never follow a link (FS-NOFOLLOW)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="truth_lock_log_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. Before, nftband (root) wrote these files by name in directories the service account owns. T1: evidence and consumer status go to state/ beside botguard/, not into botguard/. T2: a link at the evidence file is refused. T3: a link at the hand-off lock is refused and its target not created. T4: a link at botguard.log or decisions.log is refused. Hermetic: temp dirs only."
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

package botguard

import (
	"os"
	"path/filepath"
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

func truthModule(t *testing.T) (m *Module, data, victim string) {
	t.Helper()
	data, victim = linkFixture(t)
	for _, d := range []string{"botguard", "state"} {
		if err := os.Mkdir(filepath.Join(data, d), 0o750); err != nil {
			t.Fatal(err)
		}
	}
	return &Module{config: &Config{BatchSignalFile: filepath.Join(data, "botguard", "batch_signals.jsonl")}}, data, victim
}

func TestBotscanTruthFilesInRootOwnedStateDir(t *testing.T) {
	m, data, _ := truthModule(t)
	m.writeBotscanConsumerStatus()
	m.appendBotscanEvidence(&BatchSignal{IP: "203.0.113.9", Action: "ban"}, "blacklist_manual_ipv4", 60)
	for _, n := range []string{botscanConsumerStatusName, botscanBanEvidenceName} {
		if fi, err := os.Lstat(filepath.Join(data, "state", n)); err != nil || fi.Mode().Perm() != 0o640 {
			t.Errorf("T1 state/%s: want a 0640 file, got %v %v", n, fi, err)
		}
		if _, err := os.Lstat(filepath.Join(data, "botguard", n)); !os.IsNotExist(err) {
			t.Errorf("T1 %s still written in the service account's directory", n)
		}
	}
}

func TestBotscanEvidenceRefusesLink(t *testing.T) {
	m, data, victim := truthModule(t)
	for _, d := range []string{"botguard", "state"} { // the old and the new location
		link(t, victim, filepath.Join(data, d, botscanBanEvidenceName))
	}
	m.appendBotscanEvidence(&BatchSignal{IP: "203.0.113.9", Action: "ban"}, "blacklist_manual_ipv4", 60)
	untouched(t, victim, "T2")
}

func TestSignalLockRefusesLink(t *testing.T) {
	m, data, _ := truthModule(t)
	target := filepath.Join(data, "created-by-root")
	link(t, target, m.config.BatchSignalFile+".lock")
	if _, err := m.renameSignalForConsume(m.config.BatchSignalFile, m.config.BatchSignalFile+".consuming"); err == nil {
		t.Error("T3: a link at the lock was accepted")
	}
	if _, err := os.Lstat(target); !os.IsNotExist(err) {
		t.Error("T3: the link's target was created")
	}
}

func TestBotguardLogsRefuseLink(t *testing.T) {
	for _, n := range []string{"botguard.log", "decisions.log"} {
		dir, victim := linkFixture(t)
		link(t, victim, filepath.Join(dir, n))
		if l, err := NewLogger(dir); err == nil {
			_ = l.Close()
			t.Errorf("T4 %s: a link was accepted", n)
		}
	}
}
