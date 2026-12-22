// =============================================================================
// NFTBan v1.241 - internal/stats JSON writer never follows a link (FS-NOFOLLOW, D13 B)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="writer_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001 group S4 (internal/stats/writer.go:35,41,68; D13 B, owner GO 2026-12-22). Before, WriteJSONAtomic (nftband, root) opened the fixed temp name <path>.tmp with O_CREATE|O_TRUNC by name and renamed it, so a link planted at <path>.tmp made root write through it. W1: a link at <path>.tmp is not followed (its target untouched) and the file is written. W2: a link at the file name itself is refused, its target untouched. W3: the result is a regular 0640 file with the same bytes as json.Encoder with two-space indent. Hermetic: temp dirs only."
// meta:input="None"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath,bytes,encoding/json"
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
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func nofollowFixture(t *testing.T) (dir, victim string) {
	t.Helper()
	base := t.TempDir()
	dir = filepath.Join(base, "stats")
	if err := os.Mkdir(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	victim = filepath.Join(base, "victim")
	if err := os.WriteFile(victim, []byte("precious\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return dir, victim
}

func TestWriteJSONAtomicIgnoresLinkAtOldTempName(t *testing.T) {
	dir, victim := nofollowFixture(t)
	p := filepath.Join(dir, "current.json")
	if err := os.Symlink(victim, p+".tmp"); err != nil {
		t.Fatal(err)
	}
	data := map[string]int{"bans": 7}
	if err := WriteJSONAtomic(p, data); err != nil {
		t.Fatalf("W1 write: %v", err)
	}
	if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
		t.Fatalf("W1 the link target was written: %q", b)
	}
	var want bytes.Buffer
	enc := json.NewEncoder(&want)
	enc.SetIndent("", "  ")
	_ = enc.Encode(data)
	got, _ := os.ReadFile(p)
	if !bytes.Equal(got, want.Bytes()) {
		t.Fatalf("W3 bytes %q, want %q", got, want.Bytes())
	}
	fi, err := os.Lstat(p)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode().Perm() != 0o640 {
		t.Fatalf("W3 not a regular 0640 file: %v %v", fi, err)
	}
}

func TestWriteJSONAtomicRefusesLinkAtName(t *testing.T) {
	dir, victim := nofollowFixture(t)
	p := filepath.Join(dir, "current.json")
	if err := os.Symlink(victim, p); err != nil {
		t.Fatal(err)
	}
	_ = WriteJSONAtomic(p, map[string]int{"bans": 7})
	if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
		t.Fatalf("W2 the link target was written: %q", b)
	}
}
