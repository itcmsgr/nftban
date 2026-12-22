// =============================================================================
// NFTBan v1.241 - nftban-core geoip writes never follow a link (FS-NOFOLLOW, D13 B)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="geoip_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001 group S2 (cmd/nftban-core/cmd_geoip.go:242,289,310,651,704,717,826,839; D13 B, owner GO 2026-12-22). Before, nftban-core geoip update (root) created the backup copy and the download temp file with os.Create and renamed with os.Rename, so a link planted at the backup or temp name made root write through it. B1: copyFile refuses a link at the destination, its target untouched. B2: downloadAndDecompressGzip refuses a link at the fixed temp name (<db>.tmp), its target and the database untouched. B3: the normal download writes a regular 0640 database and leaves no temp. Hermetic: temp dirs and a local httptest server; documentation-free synthetic content."
// meta:input="None"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath,net/http/httptest,compress/gzip,bytes"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network="loopback httptest server only"
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"bytes"
	"compress/gzip"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func geoipFixture(t *testing.T) (dir, victim string) {
	t.Helper()
	base := t.TempDir()
	dir = filepath.Join(base, "geoip")
	if err := os.Mkdir(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	victim = filepath.Join(base, "victim")
	if err := os.WriteFile(victim, []byte("precious\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return dir, victim
}

func gzipServer(t *testing.T, payload []byte) *httptest.Server {
	t.Helper()
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	if _, err := zw.Write(payload); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(buf.Bytes())
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestGeoipCopyFileRefusesLinkAtBackup(t *testing.T) {
	dir, victim := geoipFixture(t)
	db := filepath.Join(dir, "dbip-country-lite.mmdb")
	if err := os.WriteFile(db, []byte("database\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	backup := db + ".backup"
	if err := os.Symlink(victim, backup); err != nil {
		t.Fatal(err)
	}
	_ = copyFile(db, backup)
	if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
		t.Fatalf("B1 the link target was written: %q", b)
	}
}

func TestGeoipDownloadRefusesLinkAtTemp(t *testing.T) {
	dir, victim := geoipFixture(t)
	db := filepath.Join(dir, "dbip-country-lite.mmdb")
	if err := os.WriteFile(db, []byte("old database\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, db+".tmp"); err != nil {
		t.Fatal(err)
	}
	srv := gzipServer(t, []byte("FORGED\n"))
	if err := downloadAndDecompressGzip(srv.URL, db); err == nil {
		t.Fatal("B2 a link at the temp name was accepted")
	}
	if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
		t.Fatalf("B2 the link target was written: %q", b)
	}
	if b, _ := os.ReadFile(db); string(b) != "old database\n" {
		t.Fatalf("B2 the database changed: %q", b)
	}
}

func TestGeoipDownloadWritesRegular0640(t *testing.T) {
	dir, _ := geoipFixture(t)
	db := filepath.Join(dir, "dbip-country-lite.mmdb")
	srv := gzipServer(t, []byte("new database\n"))
	if err := downloadAndDecompressGzip(srv.URL, db); err != nil {
		t.Fatalf("B3 download: %v", err)
	}
	fi, err := os.Lstat(db)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode().Perm() != 0o640 {
		t.Fatalf("B3 database not a regular 0640 file: %v %v", fi, err)
	}
	if b, _ := os.ReadFile(db); string(b) != "new database\n" {
		t.Fatalf("B3 content %q", b)
	}
	if _, err := os.Lstat(db + ".tmp"); !os.IsNotExist(err) {
		t.Fatalf("B3 temp left behind: %v", err)
	}
}
