// =============================================================================
// NFTBan v1.241 - bans.log: a link is refused, the service account's log directory is not (FS-NOFOLLOW, D13 A)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="banlog_service_dir_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. B1: a link at bans.log is refused. B2 (root only): with the log directory and bans.log owned by another account, as shipped, root still records the ban; the strict helper refused it. B3: an ordinary ban is recorded. Hermetic: temp dirs only."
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

package banlog

import (
	"os"
	"path/filepath"
	"strings"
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

var logDirForTest string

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
	logDirForTest = dir
	code := m.Run()
	_ = os.RemoveAll(dir)
	os.Exit(code)
}

func freshBanLog(t *testing.T) string {
	t.Helper()
	p := filepath.Join(logDirForTest, "bans.log")
	if err := os.Remove(p); err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return p
}

func TestBanLogRefusesLink(t *testing.T) {
	_, victim := linkFixture(t)
	p := freshBanLog(t)
	link(t, victim, p)
	if err := LogBan("192.0.2.10", "manual", "ZZ"); err == nil {
		t.Error("B1: a link was accepted")
	}
	untouched(t, victim, "B1")
}

func TestBanLogWrittenInServiceAccountDirectory(t *testing.T) {
	p := freshBanLog(t)
	if err := LogBan("192.0.2.10", "manual", "ZZ"); err != nil {
		t.Fatalf("B3: %v", err)
	}
	if os.Geteuid() != 0 {
		t.Skip("B2 needs root: a directory owned by another account (precondition, not a verdict)")
	}
	for _, f := range []string{logDirForTest, p} {
		if err := os.Chown(f, 65534, 65534); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() { _ = os.Chown(logDirForTest, 0, 0) })
	if err := LogBan("192.0.2.11", "manual", "ZZ"); err != nil {
		t.Fatalf("B2: root refused the shipped log directory: %v", err)
	}
	if b, _ := os.ReadFile(p); !strings.Contains(string(b), "192.0.2.11") {
		t.Error("B2: the ban was not recorded")
	}
}
