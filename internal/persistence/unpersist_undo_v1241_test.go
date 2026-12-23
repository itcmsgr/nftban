// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="unpersist_undo_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: when the kernel step of an unban fails, the removed blacklist lines are put back exactly, with comment and expiry; a change made to the file in between is kept. Temporary files, reserved documentation addresses."
// meta:inventory.privileges="none"
package persistence

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestUnpersistBanWithUndo(t *testing.T) {
	const (
		cidr   = "192.0.2.0/24"
		manual = "# Manual Blacklist Entries\n\n192.0.2.7\n  192.0.2.0/24\t# scan; expires=2027-01-01T00:00:00Z\n# note\n2001:db8::/120  # v6"
		login  = "192.0.2.0/24  # login\n198.51.100.1\n"
	)
	setup := func(t *testing.T) (string, func(name string) string) {
		cfg := t.TempDir()
		dir := filepath.Join(cfg, "blacklist.d")
		if err := os.Mkdir(dir, 0o750); err != nil {
			t.Fatal(err)
		}
		for name, body := range map[string]string{"99-manual.conf": manual, "login-auto.conf": login} {
			if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		return cfg, func(name string) string {
			b, err := os.ReadFile(filepath.Join(dir, name)) // #nosec G304 -- test directory
			if err != nil {
				t.Fatal(err)
			}
			return string(b)
		}
	}

	cfg, read := setup(t)
	n, undo, err := UnpersistBanWithUndo(cfg, cidr)
	if err != nil || n != 2 || strings.Contains(read("99-manual.conf")+read("login-auto.conf"), cidr) {
		t.Fatalf("removal: n=%d err=%v", n, err)
	}
	if err := undo(); err != nil || read("99-manual.conf") != manual || read("login-auto.conf") != login {
		t.Fatalf("not put back exactly: %v\n%s\n%s", err, read("99-manual.conf"), read("login-auto.conf"))
	}

	// another ban is stored in between, and in the other file the same entry comes back by itself
	cfg, read = setup(t)
	if _, undo, err = UnpersistBanWithUndo(cfg, cidr); err != nil {
		t.Fatal(err)
	}
	for file, line := range map[string]string{"99-manual.conf": "198.51.100.9  # new\n", "login-auto.conf": cidr + "  # again\n"} {
		p := filepath.Join(cfg, "blacklist.d", file)
		if err := os.WriteFile(p, []byte(read(file)+line), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := undo(); err != nil {
		t.Fatal(err)
	}
	if got := read("99-manual.conf"); !strings.HasSuffix(got, "198.51.100.9  # new\n  192.0.2.0/24\t# scan; expires=2027-01-01T00:00:00Z\n") {
		t.Errorf("the change in between or the entry is lost:\n%s", got)
	}
	if got := read("login-auto.conf"); strings.Count(got, cidr) != 1 || !strings.Contains(got, "# again") {
		t.Errorf("the entry must be there once:\n%s", got)
	}
}
