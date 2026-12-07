// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="feeds-removed-catalogue-v1240-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="v1.240 owner decision: ABUSECH_SSL, FIREHOL_PROXIES and FIREHOL_ANONYMOUS left the catalogue. Decide never enforces their files, whatever the selection or the recorded state (master on, CONFLICT_KEPT, the migration condition); the files are reported as Removed, not as not-enabled; Evaluate leaves the file on disk. Feed names only, no network, no firewall change."
// meta:inventory.files="internal/feeds/removed_v1240_test.go"
// meta:inventory.privileges="none"
package feeds

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestRemovedIn(t *testing.T) {
	for _, n := range []string{"ABUSECH_SSL", "firehol_proxies", "FIREHOL_ANONYMOUS"} {
		if RemovedIn(n) != "v1.240" {
			t.Errorf("%s: %q", n, RemovedIn(n))
		}
	}
	for _, n := range []string{"SPAMHAUS_DROP", "FIREHOL_LEVEL1", "TOR_EXITS", ""} {
		if RemovedIn(n) != "" {
			t.Errorf("%s must stay in the catalogue", n)
		}
	}
	if !reflect.DeepEqual(RemovedNames(), []string{"ABUSECH_SSL", "FIREHOL_ANONYMOUS", "FIREHOL_PROXIES"}) {
		t.Fatalf("names: %v", RemovedNames())
	}
}

func TestDecideNeverEnforcesRemovedFeeds(t *testing.T) {
	sel := map[string]bool{"FIREHOL_PROXIES": true, "ABUSECH_SSL": true, "SPAMHAUS_DROP": true}
	files := []string{"abusech_ssl", "firehol_proxies", "spamhaus_drop"}

	d := Decide(true, sel, files, "")
	if !reflect.DeepEqual(d.Enforced, []string{"spamhaus_drop"}) || !reflect.DeepEqual(d.Removed, []string{"abusech_ssl", "firehol_proxies"}) || len(d.NotEnabled) != 0 {
		t.Fatalf("master on: %+v", d)
	}
	d = Decide(false, sel, files, StateConflictKept)
	if !reflect.DeepEqual(d.Enforced, []string{"spamhaus_drop"}) || len(d.Removed) != 2 {
		t.Fatalf("CONFLICT_KEPT must not keep a removed feed: %+v", d)
	}
	// migration condition: only removed feeds selected and only their files on disk -> nothing kept
	d = Decide(false, map[string]bool{"FIREHOL_PROXIES": true}, []string{"firehol_proxies"}, "")
	if d.State != StateConsistent || len(d.Enforced) != 0 || !reflect.DeepEqual(d.Removed, []string{"firehol_proxies"}) {
		t.Fatalf("a removed selection must not trigger CONFLICT_KEPT: %+v", d)
	}
}

func TestEvaluateLeavesRemovedSnapshotOnDisk(t *testing.T) {
	root := t.TempDir()
	cfg, data := filepath.Join(root, "etc"), filepath.Join(root, "data")
	for _, d := range []string{filepath.Join(cfg, "conf.d"), filepath.Join(data, "feeds"), filepath.Join(data, "state")} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(cfg, "nftban.conf.local"), []byte("FEED_FIREHOL_PROXIES_ENABLED=\"true\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	snap := filepath.Join(data, "feeds", "firehol_proxies.txt")
	if err := os.WriteFile(snap, []byte("192.0.2.10\n198.51.100.0/24\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	d, err := Evaluate(cfg, data, true)
	if err != nil {
		t.Fatal(err)
	}
	if len(d.Enforced) != 0 || !reflect.DeepEqual(d.Removed, []string{"firehol_proxies"}) {
		t.Fatalf("decision: %+v", d)
	}
	if _, err := os.Stat(snap); err != nil {
		t.Fatalf("the snapshot must be left on disk: %v", err)
	}
}

func TestRemovedReasonOwnerWording(t *testing.T) {
	capacity := "removed in v1.240: exceeds the supported capacity of this version (the upstream list is still active)"
	for name, want := range map[string]string{
		"FIREHOL_PROXIES":   capacity,
		"firehol_anonymous": capacity,
		"ABUSECH_SSL":       "removed in v1.240: retired upstream 2025-01-03",
		"SPAMHAUS_DROP":     "",
	} {
		if got := RemovedReason(name); got != want {
			t.Errorf("RemovedReason(%s) = %q, want %q", name, got, want)
		}
	}
	if RemovedWhy("ABUSECH_SSL") != "retired upstream 2025-01-03" {
		t.Errorf("RemovedWhy: %q", RemovedWhy("ABUSECH_SSL"))
	}
}
