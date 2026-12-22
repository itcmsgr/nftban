// =============================================================================
// NFTBan v1.241 - persistent-offenders.log: a link is refused, the service account's directory is not (FS-NOFOLLOW, D13 A)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="offenders_log_service_dir_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. O1: a link is refused. O2 (root only): root still writes in a directory another account owns; the strict helper refused it. Hermetic: temp dirs only."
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

package escalation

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

func TestOffendersLogRefusesLink(t *testing.T) {
	dir, victim := linkFixture(t)
	p := filepath.Join(dir, "persistent-offenders.log")
	link(t, victim, p)
	if err := LogPersistentOffender(p, "192.0.2.10", "sshd", 3); err == nil {
		t.Error("O1: a link was accepted")
	}
	untouched(t, victim, "O1")
}

func TestOffendersLogWrittenInServiceAccountDirectory(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("O2 needs root: a directory owned by another account (precondition, not a verdict)")
	}
	dir, _ := linkFixture(t)
	if err := os.Chown(dir, 65534, 65534); err != nil {
		t.Fatal(err)
	}
	if err := LogPersistentOffender(filepath.Join(dir, "persistent-offenders.log"), "192.0.2.10", "sshd", 3); err != nil {
		t.Errorf("O2: root refused the shipped log directory: %v", err)
	}
}
