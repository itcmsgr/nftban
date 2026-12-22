// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.241 G1/G2 (metrics reconciliation): `nftban-core metrics export` replaced the published
// nftban.prom whole, without the unified exporter's lock, and erased the shell writer's series
// (77 -> 17 families on the lab). As of v1.241 the unified exporter is the ONE writer of
// nftban.prom: this command refuses an empty target and any file named nftban.prom, and still
// writes an explicit one-off file. Temp dirs only; nothing is collected on the refusal paths.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
)

func TestCheckExportTarget_V1241(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "taken.prom"), []byte("old\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(dir, "elsewhere"), filepath.Join(dir, "link.prom")); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		path string
		ok   bool
	}{
		{"", false},
		{"/var/lib/node_exporter/textfile_collector/nftban.prom", false},
		{"/var/lib/prometheus/node-exporter/nftban.prom", false},
		{"/tmp/x/../y/nftban.prom", false},
		// D18: a new .prom file directly in the exports directory, or refused
		{"oneoff.prom", true},
		{filepath.Join(dir, "oneoff.prom"), true},
		{"/tmp/oneoff.prom", false},
		{"../oneoff.prom", false},
		{dir + "/../oneoff.prom", false},
		{dir + "/sub/oneoff.prom", false},
		{"nftban.prom.copy", false},
		{"one off.prom", false},
		{".prom", false},
		{"-o.prom", false},
		{"one\noff.prom", false},
		{strings.Repeat("a", 124) + ".prom", false},
		{"taken.prom", false},
		{"link.prom", false},
	}
	for _, c := range cases {
		got, err := checkExportTarget(c.path, dir)
		if (err == nil) != c.ok {
			t.Errorf("checkExportTarget(%q) err=%v, want ok=%v", c.path, err, c.ok)
		}
		if c.ok && got != filepath.Join(dir, "oneoff.prom") {
			t.Errorf("checkExportTarget(%q) = %q", c.path, got)
		}
	}
}

// The real command: no output -> refused before any collection, and nothing is written;
// -o <dir>/nftban.prom -> refused, the file is not created.
func TestCmdMetricsExportRefusesPublishedFile_V1241(t *testing.T) {
	dir := t.TempDir()
	cfg := &nftbanconf.Config{DataDir: dir, LogDir: dir}
	t.Setenv("NFTBAN_METRICS_FILE", "")
	oldArgs := os.Args
	defer func() { os.Args = oldArgs }()

	os.Args = []string{"nftban-core", "metrics", "export"}
	err := cmdMetrics("export", cfg)
	if err == nil || !strings.Contains(err.Error(), "needs an output file") {
		t.Fatalf("export without -o: err=%v, want the needs-an-output-file refusal", err)
	}

	pub := filepath.Join(dir, "nftban.prom")
	os.Args = []string{"nftban-core", "metrics", "export", "-o", pub}
	err = cmdMetrics("export", cfg)
	if err == nil || !strings.Contains(err.Error(), "written only by nftban-unified-exporter.timer") {
		t.Fatalf("export -o %s: err=%v, want the one-writer refusal", pub, err)
	}
	if _, statErr := os.Stat(pub); !os.IsNotExist(statErr) {
		t.Fatalf("export -o %s created the file (stat err=%v)", pub, statErr)
	}
	if _, statErr := os.Stat(pub + ".tmp"); !os.IsNotExist(statErr) {
		t.Fatalf("export -o %s left %s.tmp (stat err=%v)", pub, pub, statErr)
	}
}

// D18: the real command writes only a new file in <data>/exports. A path elsewhere is refused and
// not created; an existing file keeps its content; a good name is written there.
func TestCmdMetricsExportOnlyExportsDir_V1241(t *testing.T) {
	base := t.TempDir()
	data := filepath.Join(base, "data")
	exports := filepath.Join(data, "exports")
	if err := os.MkdirAll(exports, 0o750); err != nil {
		t.Fatal(err)
	}
	cfg := &nftbanconf.Config{DataDir: data, LogDir: base}
	t.Setenv("NFTBAN_METRICS_FILE", "")
	t.Setenv("NFTBAN_DATA_DIR", "")
	oldArgs := os.Args
	defer func() { os.Args = oldArgs }()
	run := func(out string) error {
		os.Args = []string{"nftban-core", "metrics", "export", "-o", out}
		return cmdMetrics("export", cfg)
	}

	// the collector lists the ruleset with nft from PATH; an empty ruleset stands in for the kernel
	bin := filepath.Join(base, "bin")
	if err := os.Mkdir(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bin, "nft"), []byte("#!/bin/sh\necho '{\"nftables\":[]}'\n"), 0o755); err != nil { //nolint:gosec // test stub must be executable
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))

	outside := filepath.Join(base, "oneoff.prom")
	if err := run(outside); err == nil {
		t.Errorf("export -o %s was accepted", outside)
	}
	if _, err := os.Lstat(outside); !os.IsNotExist(err) {
		t.Errorf("export wrote outside the exports directory (stat err=%v)", err)
	}
	taken := filepath.Join(exports, "taken.prom")
	if err := os.WriteFile(taken, []byte("old\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := run(taken); err == nil {
		t.Errorf("export over an existing file was accepted")
	}
	if b, _ := os.ReadFile(taken); string(b) != "old\n" {
		t.Errorf("existing export changed: %q", b)
	}
	if err := run("oneoff.prom"); err != nil {
		t.Fatalf("export -o oneoff.prom: %v", err)
	}
	fi, err := os.Lstat(filepath.Join(exports, "oneoff.prom"))
	if err != nil || fi.Size() == 0 || fi.Mode().Perm()&0o007 != 0 {
		t.Fatalf("export not published as expected: %v %v", fi, err)
	}
	if _, err := os.Lstat(filepath.Join(exports, "oneoff.prom.tmp")); !os.IsNotExist(err) {
		t.Fatalf("temporary file left behind (stat err=%v)", err)
	}
}
