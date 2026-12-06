// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.240 BUG-GEOBAN-GEOIP-STATUS-IGNORE-JSON-FLAG: `nftban-core geoip status --json` printed the
// text report (the flag was never read). Driven through cmdGeoip with the real os.Args shape; the
// output must be one JSON object, with rc != 0 when the database is missing or unreadable, as in
// the text form. Temp data dir only; no network.

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
)

// geoipStatusViaArgs runs `nftban-core geoip status <extra...>` and returns stdout and the error.
func geoipStatusViaArgs(t *testing.T, dataDir string, extra ...string) (string, error) {
	t.Helper()
	oldArgs, oldStdout := os.Args, os.Stdout
	defer func() { os.Args, os.Stdout = oldArgs, oldStdout }()
	os.Args = append([]string{"nftban-core", "geoip", "status"}, extra...)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stdout = w
	done := make(chan string)
	go func() { b, _ := io.ReadAll(r); done <- string(b) }()
	runErr := cmdGeoip("status", &nftbanconf.Config{DataDir: dataDir})
	_ = w.Close()
	return <-done, runErr
}

func TestGeoipStatusJSON_MissingDatabase(t *testing.T) {
	out, err := geoipStatusViaArgs(t, t.TempDir(), "--json")
	var rep map[string]any
	if jerr := json.Unmarshal([]byte(out), &rep); jerr != nil {
		t.Fatalf("geoip status --json is not JSON: %v\n%s", jerr, out)
	}
	if rep["found"] != false || rep["ok"] != false {
		t.Errorf("missing DB: found=%v ok=%v, want false/false", rep["found"], rep["ok"])
	}
	if checked, _ := rep["checked"].([]any); len(checked) != 3 {
		t.Errorf("checked paths = %v, want the 3 candidates", rep["checked"])
	}
	if err == nil {
		t.Error("missing DB must return an error (rc 1), as the text form does")
	}
}

func TestGeoipStatusJSON_UnreadableDatabase(t *testing.T) {
	d := t.TempDir()
	db := filepath.Join(d, "geoip", "dbip-country-lite.mmdb")
	if err := os.MkdirAll(filepath.Dir(db), 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(db, []byte("not an mmdb"), 0o640); err != nil {
		t.Fatal(err)
	}
	out, err := geoipStatusViaArgs(t, d, "--json")
	var rep map[string]any
	if jerr := json.Unmarshal([]byte(out), &rep); jerr != nil {
		t.Fatalf("geoip status --json is not JSON: %v\n%s", jerr, out)
	}
	if rep["found"] != true || rep["path"] != db || rep["ok"] != false {
		t.Errorf("found=%v path=%v ok=%v, want true/%s/false", rep["found"], rep["path"], rep["ok"], db)
	}
	if s, _ := rep["error"].(string); s == "" {
		t.Error("an unreadable DB must carry an error text")
	}
	if err == nil {
		t.Error("an unreadable DB must return an error (rc 1)")
	}
}

func TestGeoipStatusText_Unchanged(t *testing.T) {
	out, _ := geoipStatusViaArgs(t, t.TempDir())
	if json.Valid([]byte(out)) {
		t.Fatalf("text status printed JSON: %s", out)
	}
}
