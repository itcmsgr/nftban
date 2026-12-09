// =============================================================================
// NFTBan v1.240 - LoginMon names the web logs it cannot open
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="web_sources_not_read_v1240_test"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-09"
// meta:description="BUG-LOGINMON-HTTP401-CHALLENGE-SCORED part 3 (owner spec 2026-12-08). On Rocky 9 Enforcing nftband could not search /var/log/httpd (httpd_log_t): filepath.Glob saw nothing and status did not say that the web log was not monitored. splitWebLogsByAccess reports a glob location or a found file that returns a permission error, and only that (a missing location is not reported); Status().Extra carries web_sources {read, not_read}. The permission case uses a mode-000 directory and is skipped as root (root bypasses DAC). Temp files only, no daemon."
//
// meta:inventory.files="web_sources_not_read_v1240_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestGlobStaticPrefix(t *testing.T) {
	cases := map[string][2]string{
		"/var/log/httpd/access_log":                    {"/var/log/httpd/access_log", "lit"},
		"/var/log/httpd/domains/*.log":                 {"/var/log/httpd/domains", ""},
		"/var/www/vhosts/system/*/logs/access_log":     {"/var/www/vhosts/system", ""},
		"/var/log/nginx/*access*":                      {"/var/log/nginx", ""},
		"/usr/local/apache/domlogs/*/*":                {"/usr/local/apache/domlogs", ""},
	}
	for in, want := range cases {
		got, lit := globStaticPrefix(in)
		if got != want[0] || lit != (want[1] == "lit") {
			t.Errorf("globStaticPrefix(%q) = %q,%v want %q,%v", in, got, lit, want[0], want[1] == "lit")
		}
	}
}

func TestSplitWebLogsByAccess(t *testing.T) {
	dir := t.TempDir()
	ok := filepath.Join(dir, "ok")
	if err := os.MkdirAll(ok, 0o755); err != nil {
		t.Fatal(err)
	}
	okLog := filepath.Join(ok, "access_log")
	if err := os.WriteFile(okLog, []byte("x\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	globs := []string{okLog, filepath.Join(dir, "absent", "*.log"), filepath.Join(dir, "absent2", "access_log")}
	read, notRead := splitWebLogsByAccess(globs, discoverFromGlobs(globs))
	if len(read) != 1 || read[0] != okLog || len(notRead) != 0 {
		t.Fatalf("readable+missing: read=%v notRead=%v, want [%s] and none (a missing location is not reported)", read, notRead, okLog)
	}

	if os.Geteuid() == 0 {
		t.Skip("permission case: root bypasses DAC (run as a normal user)")
	}
	denied := filepath.Join(dir, "httpd")
	if err := os.MkdirAll(denied, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(denied, "access_log"), []byte("x\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(denied, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(denied, 0o755) })
	globs = []string{okLog, filepath.Join(denied, "access_log"), filepath.Join(denied, "domains", "*.log")}
	read, notRead = splitWebLogsByAccess(globs, discoverFromGlobs(globs))
	if len(read) != 1 || read[0] != okLog {
		t.Errorf("read=%v, want only %s", read, okLog)
	}
	want := map[string]bool{filepath.Join(denied, "access_log"): true, filepath.Join(denied, "domains"): true}
	if len(notRead) != len(want) {
		t.Fatalf("notRead=%v, want %v", notRead, want)
	}
	for _, nr := range notRead {
		if !want[nr.Path] || nr.Reason != WebLogReasonDenied {
			t.Errorf("unexpected not_read entry %+v", nr)
		}
	}

	// A file the daemon finds but cannot open is not read.
	unreadable := filepath.Join(ok, "other_access_log")
	if err := os.WriteFile(unreadable, []byte("x\n"), 0); err != nil {
		t.Fatal(err)
	}
	read, notRead = splitWebLogsByAccess(nil, []string{okLog, unreadable})
	if len(read) != 1 || len(notRead) != 1 || notRead[0].Path != unreadable {
		t.Errorf("found-but-unopenable: read=%v notRead=%v", read, notRead)
	}
}

func TestStatusExtra_WebSources(t *testing.T) {
	m := New()
	if _, ok := m.Status().Extra["web_sources"]; ok {
		t.Fatal("web_sources present before discovery")
	}
	m.recordWebSources(WebSources{NotRead: []WebLogNotRead{{Path: "/var/log/httpd", Reason: WebLogReasonDenied}}})
	raw, err := json.Marshal(m.Status().Extra["web_sources"])
	if err != nil {
		t.Fatal(err)
	}
	var got WebSources
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatalf("web_sources: %s", raw)
	}
	if len(got.NotRead) != 1 || got.NotRead[0].Path != "/var/log/httpd" || got.NotRead[0].Reason != "permission_denied" || len(got.Read) != 0 {
		t.Fatalf("web_sources = %s", raw)
	}
}
