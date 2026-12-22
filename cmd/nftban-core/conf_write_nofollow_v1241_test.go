// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="conf_write_nofollow_v1241_test.go"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 FS-NOFOLLOW-001: nftban-core root-owned writers (writeCountryConfig -> nftban.conf.local, appendFilterToLocal -> filters.conf.local). Fixture dirs under t.TempDir only. A planted link at nftban.conf.local is refused and its destination untouched; a group-writable config dir is refused naming the path and the reason; a regular rewrite keeps the existing file's mode (and, as root, its group)."
// meta:inventory.files="cmd/nftban-core/conf_write_nofollow_v1241_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""

package main

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/itcmsgr/nftban/internal/suricata"
)

// countryFixture returns <base>/etc (0700) and the country.conf path under conf.d.
func countryFixture(t *testing.T) (etc, confPath string) {
	t.Helper()
	etc = filepath.Join(t.TempDir(), "etc")
	if err := os.MkdirAll(filepath.Join(etc, "conf.d"), 0o700); err != nil {
		t.Fatal(err)
	}
	return etc, filepath.Join(etc, "conf.d", "country.conf")
}

func TestCoreConfNoFollow_PlantedLocalConfLinkRefused(t *testing.T) {
	etc, confPath := countryFixture(t)
	victim := filepath.Join(t.TempDir(), "victim")
	if err := os.WriteFile(victim, []byte("keep\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, filepath.Join(etc, "nftban.conf.local")); err != nil {
		t.Fatal(err)
	}
	err := writeCountryConfig(confPath, CountryConfig{Enabled: true, Mode: "block"})
	if err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if b, _ := os.ReadFile(victim); string(b) != "keep\n" {
		t.Fatalf("victim written through the link: %q", b)
	}
}

func TestCoreConfNoFollow_GroupWritableDirRefusedWithReason(t *testing.T) {
	etc, confPath := countryFixture(t)
	if err := os.Chmod(etc, 0o770); err != nil {
		t.Fatal(err)
	}
	err := writeCountryConfig(confPath, CountryConfig{Enabled: true, Mode: "block"})
	if err == nil || !strings.Contains(err.Error(), etc) || !strings.Contains(err.Error(), "group-writable") {
		t.Fatalf("want a refusal naming %s and group-writable, got %v", etc, err)
	}
}

func TestCoreConfNoFollow_RewriteKeepsModeAndGroup(t *testing.T) {
	etc, confPath := countryFixture(t)
	local := filepath.Join(etc, "nftban.conf.local")
	if err := os.WriteFile(local, []byte("# operator\nFOO=\"1\"\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	wantGid := os.Getegid()
	if os.Geteuid() == 0 {
		wantGid = 65534 // as root: a group other than the writer's must survive the rewrite
		if err := os.Chown(local, 0, wantGid); err != nil {
			t.Fatal(err)
		}
	}
	if err := writeCountryConfig(confPath, CountryConfig{Enabled: true, Mode: "block", Blocked: []string{"XX"}}); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(local)
	if !strings.Contains(string(b), "FOO=\"1\"") || !strings.Contains(string(b), "COUNTRY_BLOCKED=\"XX\"") {
		t.Fatalf("content %q", b)
	}
	fi, err := os.Lstat(local)
	if err != nil || fi.Mode().Perm() != 0o640 {
		t.Fatalf("mode %v (%v), want 640", fi.Mode().Perm(), err)
	}
	if st := fi.Sys().(*syscall.Stat_t); int(st.Gid) != wantGid {
		t.Fatalf("group %d, want %d", st.Gid, wantGid)
	}
}

func TestCoreConfNoFollow_SuricataFilterLinkRefused(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "suricata")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	victim := filepath.Join(t.TempDir(), "victim")
	if err := os.WriteFile(victim, []byte("keep\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	local := filepath.Join(dir, "filters.conf.local")
	if err := os.Symlink(victim, local); err != nil {
		t.Fatal(err)
	}
	err := appendFilterToLocal(local, &suricata.FilterConfig{Name: "f2", Keywords: []string{"k"}, Threshold: 1, Action: "log", BanType: "temporary"})
	if err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if b, _ := os.ReadFile(victim); string(b) != "keep\n" {
		t.Fatalf("victim written: %q", b)
	}
}
