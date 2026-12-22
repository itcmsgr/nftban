// =============================================================================
// NFTBan v1.241 - emergency SSH rule never goes through a name in /tmp (D21)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-switchop-sshguard-planted-name-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="D21: InjectEmergencySSH wrote the emergency rule to the fixed name /tmp/.nftban-emergency-ssh.nft and root ran `nft -f` on that name. Drives the REAL executor with a fake nft first on PATH that records argv, where it read the rules from, the text, and whether the fixed name existed while it ran. Pins: nft reads the rules from stdin (`-f -`) and never by name; no file exists under the fixed name during the load; a regular file, a symlink or a DIRECTORY pre-planted under the fixed name changes nothing: the load succeeds with NFTBan's own rule text and the planted object is left as it was. The pre-v1.241 code fails the directory case (the write cannot replace a directory, so the safety net is not installed) and the by-name cases. Skips when the fixed name already exists (never touches a name it did not create)."
// meta:inventory.files="internal/installer/switchop/sshguard.go, internal/installer/executor/real.go"
// meta:inventory.binaries="sh,cat"
// meta:inventory.env_vars="PATH,NFTBAN_TEST_NFT_REC"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package switchop

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

// legacyEmergencyName is the fixed name the pre-v1.241 code wrote and loaded by name.
const legacyEmergencyName = "/tmp/.nftban-emergency-ssh.nft"

const attackerRules = "table inet attacker { chain input { type filter hook input priority -2; policy drop; } }\n"

// fakeNft records each `nft -f ...` call; every other nft call (list/delete table)
// reports "no such table" so InjectEmergencySSH has nothing to clean up.
const fakeNft = `#!/bin/sh
if [ "$1" != "-f" ]; then echo "Error: No such file or directory" >&2; exit 1; fi
{
  printf 'ARGV:%s\n' "$*"
  if [ -e "` + legacyEmergencyName + `" ] || [ -L "` + legacyEmergencyName + `" ]; then printf 'NAME_AT_LOAD:present\n'; else printf 'NAME_AT_LOAD:absent\n'; fi
  if [ "$2" = "-" ]; then printf 'SRC:stdin\n'; cat; else printf 'SRC:file %s\n' "$2"; cat "$2"; fi
} >> "$NFTBAN_TEST_NFT_REC"
exit 0
`

func setupFakeNft(t *testing.T) string {
	t.Helper()
	if _, err := os.Lstat(legacyEmergencyName); err == nil {
		t.Skipf("%s already exists on this host; not touching a name this test did not create", legacyEmergencyName)
	}
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "nft"), []byte(fakeNft), 0o755); err != nil {
		t.Fatal(err)
	}
	rec := filepath.Join(t.TempDir(), "nft.rec")
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("NFTBAN_TEST_NFT_REC", rec)
	t.Cleanup(func() { _ = os.RemoveAll(legacyEmergencyName) })
	return rec
}

func readRec(t *testing.T, rec string) string {
	t.Helper()
	b, err := os.ReadFile(rec)
	if err != nil {
		t.Fatalf("fake nft was never asked to load anything: %v", err)
	}
	return string(b)
}

// assertOwnRuleFromStdin: one load, from stdin, NFTBan's rule only, nothing at the fixed name.
func assertOwnRuleFromStdin(t *testing.T, rec string, wantNameAtLoad string) {
	t.Helper()
	got := readRec(t, rec)
	if strings.Count(got, "ARGV:") != 1 {
		t.Fatalf("want exactly one nft -f call, got:\n%s", got)
	}
	if !strings.Contains(got, "ARGV:-f -\n") || !strings.Contains(got, "SRC:stdin\n") {
		t.Errorf("nft must read the rules from stdin (`nft -f -`), not by name:\n%s", got)
	}
	if !strings.Contains(got, "table inet nftban_install_emergency") || !strings.Contains(got, "tcp dport 22 accept") {
		t.Errorf("nft did not receive NFTBan's emergency rule:\n%s", got)
	}
	if strings.Contains(got, "attacker") {
		t.Errorf("nft received the planted rules:\n%s", got)
	}
	if !strings.Contains(got, "NAME_AT_LOAD:"+wantNameAtLoad+"\n") {
		t.Errorf("fixed name at load time: want %s:\n%s", wantNameAtLoad, got)
	}
}

func TestEmergencySSH_D21_NoFileByName(t *testing.T) {
	rec := setupFakeNft(t)
	if err := InjectEmergencySSH(&executor.RealExecutor{}, 22, newTestLogger()); err != nil {
		t.Fatalf("inject: %v", err)
	}
	assertOwnRuleFromStdin(t, rec, "absent")
	if _, err := os.Lstat(legacyEmergencyName); err == nil {
		t.Errorf("%s exists after the call", legacyEmergencyName)
	}
}

func TestEmergencySSH_D21_PlantedFile(t *testing.T) {
	rec := setupFakeNft(t)
	if err := os.WriteFile(legacyEmergencyName, []byte(attackerRules), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := InjectEmergencySSH(&executor.RealExecutor{}, 22, newTestLogger()); err != nil {
		t.Fatalf("inject with a planted file: %v", err)
	}
	assertOwnRuleFromStdin(t, rec, "present")
	if b, err := os.ReadFile(legacyEmergencyName); err != nil || string(b) != attackerRules {
		t.Errorf("the planted file was touched (err=%v)", err)
	}
}

func TestEmergencySSH_D21_PlantedSymlink(t *testing.T) {
	rec := setupFakeNft(t)
	target := filepath.Join(t.TempDir(), "attacker.nft")
	if err := os.WriteFile(target, []byte(attackerRules), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, legacyEmergencyName); err != nil {
		t.Fatal(err)
	}
	if err := InjectEmergencySSH(&executor.RealExecutor{}, 22, newTestLogger()); err != nil {
		t.Fatalf("inject with a planted symlink: %v", err)
	}
	assertOwnRuleFromStdin(t, rec, "present")
	if l, err := os.Readlink(legacyEmergencyName); err != nil || l != target {
		t.Errorf("the planted symlink was touched (%q, %v)", l, err)
	}
}

func TestEmergencySSH_D21_PlantedDirectory(t *testing.T) {
	rec := setupFakeNft(t)
	if err := os.Mkdir(legacyEmergencyName, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := InjectEmergencySSH(&executor.RealExecutor{}, 22, newTestLogger()); err != nil {
		t.Fatalf("a directory planted at %s blocked the safety net: %v", legacyEmergencyName, err)
	}
	assertOwnRuleFromStdin(t, rec, "present")
}
