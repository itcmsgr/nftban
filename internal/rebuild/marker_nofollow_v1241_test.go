// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="marker_nofollow_v1241_test.go"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 FS-NOFOLLOW-001: the rebuild recovery marker directory is created through safety.SafeMkdirAll. Fixture dirs under t.TempDir only: a planted link at the marker directory is refused and nothing is created in its destination."
// meta:inventory.files="internal/rebuild/marker_nofollow_v1241_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""

package rebuild

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMarkerNoFollow_PlantedDirLinkRefused(t *testing.T) {
	base := t.TempDir()
	victim := filepath.Join(t.TempDir(), "victim")
	if err := os.Mkdir(victim, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, filepath.Join(base, "state")); err != nil {
		t.Fatal(err)
	}
	m := &RecoveryMarker{}
	err := m.WriteTo(filepath.Join(base, "state", "sub", "rebuild_recovery.json"))
	if err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if ents, _ := os.ReadDir(victim); len(ents) != 0 {
		t.Fatalf("created %d entries inside the link destination", len(ents))
	}
}
