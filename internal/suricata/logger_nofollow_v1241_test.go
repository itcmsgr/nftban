// =============================================================================
// NFTBan v1.241 - the Suricata event log never follows a link (FS-NOFOLLOW, D13 A)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="logger_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. Before, the event logger opened its file by name in the service account's log directory. E1: a link is refused, its target untouched. E2: an ordinary log opens. Hermetic: temp dirs only."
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

package suricata

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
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

// TestMain points nftbanconf at a temp log directory before the first Load (sync.Once).
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "nftban-log-nofollow-*")
	if err != nil {
		panic(err)
	}
	conf := filepath.Join(dir, "nftban.conf")
	if err := os.WriteFile(conf, []byte("NFTBAN_LOG_DIR="+dir+"\nNFTBAN_DATA_DIR="+dir+"\n"), 0o600); err != nil {
		panic(err)
	}
	nftbanconf.DefaultConfigFile = conf
	code := m.Run()
	_ = os.RemoveAll(dir)
	os.Exit(code)
}

func TestEventLogRefusesLink(t *testing.T) {
	dir, victim := linkFixture(t)
	p := filepath.Join(dir, "suricata-events.log")
	link(t, victim, p)
	if l, err := NewEventLogger(p); err == nil {
		_ = l.LogError("fixture", os.ErrInvalid)
		_ = l.Close()
		t.Error("E1: a link was accepted")
	}
	untouched(t, victim, "E1")
	l, err := NewEventLogger(filepath.Join(dir, "ordinary.log"))
	if err != nil {
		t.Fatalf("E2: %v", err)
	}
	_ = l.Close()
}
