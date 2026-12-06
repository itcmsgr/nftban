// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package validator

// v1.240 BUG-GEOBAN-HEALTH-FOLLOWS-GEOIP-DB-NOT-COUNTRY-FILES (owner design 2026-11-23, GO
// 2026-12-06): the GeoBan sub-state follows the country files in geoban.d and the daemon's
// full-sync record; the GeoIP lookup database keeps its own finding. Includes the owner's two
// inverse cases. In-memory unit test: temp directories, reserved documentation prefixes
// (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24, 2001:db8::/32), no traffic or firewall change.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type geobanFixture struct {
	files   map[string]string // geoban.d/<name> -> content
	db      bool              // GeoIP lookup DB present
	record  string            // feeds/full-sync.status content ("" = none)
	fileAge time.Duration     // country files' age
}

func runGeobanFixture(t *testing.T, fx geobanFixture) (BlacklistSubHealth, []Finding) {
	t.Helper()
	cfg := map[string]string{"conf.d/geoban/main.conf": `GEOBAN_ENABLED="true"`}
	for name, body := range fx.files {
		cfg[filepath.Join("geoban.d", name)] = body
	}
	cleanup := setupTestConfig(t, cfg)
	t.Cleanup(cleanup)
	data := t.TempDir()
	restore := withDataDir(t, data)
	t.Cleanup(restore)

	mt := time.Now().Add(-fx.fileAge)
	for name := range fx.files {
		if err := os.Chtimes(filepath.Join(ConfigDir, "geoban.d", name), mt, mt); err != nil {
			t.Fatal(err)
		}
	}
	if fx.db {
		p := filepath.Join(data, "geoip", "dbip-country-lite.mmdb")
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte("mmdb-bytes"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if fx.record != "" {
		p := filepath.Join(data, "feeds", "full-sync.status")
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(fx.record), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	moduleFindings = nil
	bh := evaluateBlacklist(buildDoc(nil, nil))
	return bh.Geoban, moduleFindings
}

func findingWith(fs []Finding, code, substr string) *Finding {
	for i := range fs {
		if fs[i].Code == code && strings.Contains(fs[i].Message, substr) {
			return &fs[i]
		}
	}
	return nil
}

func syncRecord(at time.Time, ok bool, effect, reason string) string {
	r := `{"at":"` + at.UTC().Format(time.RFC3339Nano) + `","ok":`
	if ok {
		r += "true"
	} else {
		r += "false"
	}
	return r + `,"effect":"` + effect + `","reason":"` + reason + `"}`
}

const geobanValidCN = "# NFTBan GeoBan - Country: CN\n# Coverage: IPv4 only\n192.0.2.0/24\n198.51.100.0/24\n"

// Owner case 1: GeoIP DB present, the file of a selected country unusable -> GeoBan not OK,
// the finding names the country and the family. Before v1.240 this read "loaded".
func TestGeobanHealth_DBPresentCountryFileEmpty_NotOK(t *testing.T) {
	st, fs := runGeobanFixture(t, geobanFixture{
		files: map[string]string{"50-ban-CN.conf": "# NFTBan GeoBan - Country: CN\n#\n"},
		db:    true,
	})
	if st.State != "degraded" {
		t.Errorf("state=%q want degraded (selected country file has no prefix)", st.State)
	}
	if findingWith(fs, CodeGeobanCountryData, "CN IPv4: empty") == nil {
		t.Errorf("want %s naming 'CN IPv4: empty'; findings=%+v", CodeGeobanCountryData, fs)
	}
	if findingWith(fs, CodeGeobanDBMissing, "") != nil {
		t.Error("GeoIP DB present: no VAL-GEOBAN-001 expected")
	}
}

// Owner case 2: GeoIP DB missing, valid country file applied by a later full sync -> GeoBan OK
// (loaded); the DB is a separate lookup finding. Before v1.240 this read "stale".
func TestGeobanHealth_DBMissingValidCountryFile_OKWithSeparateLookupFinding(t *testing.T) {
	st, fs := runGeobanFixture(t, geobanFixture{
		files:   map[string]string{"50-ban-CN.conf": geobanValidCN},
		record:  syncRecord(time.Now(), true, "applied", ""),
		fileAge: time.Hour,
	})
	if st.State != "loaded" {
		t.Errorf("state=%q want loaded (valid country data, full sync after the change)", st.State)
	}
	f := findingWith(fs, CodeGeobanDBMissing, "lookup")
	if f == nil {
		t.Fatalf("want a separate %s lookup finding; findings=%+v", CodeGeobanDBMissing, fs)
	}
	if strings.Contains(f.Message, "enforcement unavailable") {
		t.Errorf("lookup finding must not claim GeoBan enforcement is unavailable: %q", f.Message)
	}
}

// Valid data without a record that confirms application -> primed, never loaded.
func TestGeobanHealth_NoSyncRecord_Primed(t *testing.T) {
	st, fs := runGeobanFixture(t, geobanFixture{
		files: map[string]string{"50-ban-CN.conf": geobanValidCN},
		db:    true,
	})
	if st.State != "primed" {
		t.Errorf("state=%q want primed (no full-sync record)", st.State)
	}
	f := findingWith(fs, CodeGeobanNotApplied, "CN")
	if f == nil || f.Severity != SeverityInfo {
		t.Errorf("want %s (info) naming CN; got %+v", CodeGeobanNotApplied, f)
	}
}

// A full sync older than the newest country file does not confirm the current data.
func TestGeobanHealth_SyncOlderThanCountryFile_Primed(t *testing.T) {
	st, _ := runGeobanFixture(t, geobanFixture{
		files:   map[string]string{"50-ban-CN.conf": geobanValidCN},
		db:      true,
		record:  syncRecord(time.Now().Add(-2*time.Hour), true, "applied", ""),
		fileAge: time.Hour,
	})
	if st.State != "primed" {
		t.Errorf("state=%q want primed (sync predates the country file)", st.State)
	}
}

// A later sync that skipped GeoBan (memory pressure) did not apply it: warn, not loaded.
func TestGeobanHealth_SyncSkippedGeoban_PrimedWarn(t *testing.T) {
	st, fs := runGeobanFixture(t, geobanFixture{
		files:   map[string]string{"50-ban-CN.conf": geobanValidCN},
		db:      true,
		record:  syncRecord(time.Now(), true, "partial", "geoban_skipped_memory"),
		fileAge: time.Hour,
	})
	if st.State != "primed" {
		t.Errorf("state=%q want primed (geoban skipped by the last sync)", st.State)
	}
	f := findingWith(fs, CodeGeobanNotApplied, "geoban_skipped_memory")
	if f == nil || f.Severity != SeverityWarn {
		t.Errorf("want %s (warn) with the reason; got %+v", CodeGeobanNotApplied, f)
	}
}

// Invalid data lines are named (the loader skips them).
func TestGeobanHealth_InvalidLines_Degraded(t *testing.T) {
	st, fs := runGeobanFixture(t, geobanFixture{
		files: map[string]string{"50-ban-RU.conf": "203.0.113.0/24\nnot-a-prefix\n"},
		db:    true,
	})
	if st.State != "degraded" {
		t.Errorf("state=%q want degraded", st.State)
	}
	if findingWith(fs, CodeGeobanCountryData, "RU country file: 1 invalid line") == nil {
		t.Errorf("want invalid-line finding for RU; findings=%+v", fs)
	}
}

// Enabled with no selected country -> idle (exceptions alone select nothing).
func TestGeobanHealth_NoCountry_Idle(t *testing.T) {
	st, fs := runGeobanFixture(t, geobanFixture{
		files: map[string]string{"40-whitelist-DE.conf": "2001:db8::/32\n"},
		db:    true,
	})
	if st.State != "idle" {
		t.Errorf("state=%q want idle", st.State)
	}
	for _, f := range fs {
		if strings.HasPrefix(f.Code, "VAL-GEOBAN") {
			t.Errorf("unexpected finding %+v", f)
		}
	}
}

// An unreadable geoban.d (the pre-v1.240 root:root 0750 dir seen by User=nftban) is reported,
// not presented as "no country".
func TestGeobanHealth_UnreadableDir_Degraded(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads a 0000 directory; run unprivileged")
	}
	cleanup := setupTestConfig(t, map[string]string{
		"conf.d/geoban/main.conf": `GEOBAN_ENABLED="true"`,
		"geoban.d/50-ban-CN.conf": geobanValidCN,
	})
	defer cleanup()
	restore := withDataDir(t, t.TempDir())
	defer restore()
	dir := filepath.Join(ConfigDir, "geoban.d")
	if err := os.Chmod(dir, 0o000); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.Chmod(dir, 0o750) }()

	moduleFindings = nil
	bh := evaluateBlacklist(buildDoc(nil, nil))
	if bh.Geoban.State != "degraded" {
		t.Errorf("state=%q want degraded (geoban.d unreadable)", bh.Geoban.State)
	}
	if findingWith(moduleFindings, CodeGeobanCountryData, "cannot be read") == nil {
		t.Errorf("want unreadable-dir finding; findings=%+v", moduleFindings)
	}
}
