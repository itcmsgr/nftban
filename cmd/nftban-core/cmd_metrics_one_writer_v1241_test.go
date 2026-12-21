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
	cases := []struct {
		path string
		ok   bool
	}{
		{"", false},
		{"/var/lib/node_exporter/textfile_collector/nftban.prom", false},
		{"/var/lib/prometheus/node-exporter/nftban.prom", false},
		{"/tmp/x/../y/nftban.prom", false},
		{"/tmp/oneoff.prom", true},
		{"/tmp/nftban.prom.copy", true},
	}
	for _, c := range cases {
		err := checkExportTarget(c.path)
		if (err == nil) != c.ok {
			t.Errorf("checkExportTarget(%q) err=%v, want ok=%v", c.path, err, c.ok)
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
