// =============================================================================
// NFTBan v1.241 - installer arms the marker-triggered rebuild recovery (stage d)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="recovery_path_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-15"
// meta:description="BOOT-RULESET-LOAD-FAILURE stage d, owner Option 2 (2026-12-15): StartDaemon enables and starts nftban-rebuild-recovery.path (the one runtime trigger of the recovery), after the daemon. It never enables or starts nftban-rebuild-recovery.timer (opt-in, lcOptInTimers) or the recovery service itself (the path unit starts it when the marker is written). Hermetic: MockExecutor."
// meta:input="MockExecutor"
// meta:output="t.Error on mismatch"
// meta:depends="testing"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units="nftban-rebuild-recovery.path"
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package services

import (
	"os"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func TestStartDaemonArmsRecoveryPathOnly(t *testing.T) {
	mock := executor.NewMockExecutor()
	StartDaemon(mock, newTestLogger())

	idx := func(verb, unit string) int {
		for i, c := range mock.Commands {
			if c.Name == "systemctl" && len(c.Args) >= 2 && c.Args[0] == verb && c.Args[1] == unit {
				return i
			}
		}
		return -1
	}
	en, st, daemon := idx("enable", RecoveryPathUnit), idx("start", RecoveryPathUnit), idx("start", "nftband.service")
	if en < 0 || st < 0 || st < en {
		t.Fatalf("%s: enable at %d, start at %d (want both, enable first)", RecoveryPathUnit, en, st)
	}
	if daemon < 0 || st < daemon {
		t.Errorf("%s started at %d, before the daemon start at %d", RecoveryPathUnit, st, daemon)
	}
	for _, u := range []string{"nftban-rebuild-recovery.timer", "nftban-rebuild-recovery.service"} {
		if idx("enable", u) >= 0 || idx("start", u) >= 0 {
			t.Errorf("StartDaemon enabled or started %s: the path unit is the only trigger it arms", u)
		}
	}
}

// The boot rules writer (nftban-boot-content.service) runs before the network and writes the marker
// when the rules do not load. PathChanged= sees only later writes, so the watcher must start first.
func TestRecoveryPathWatchesBeforeTheBootRules(t *testing.T) {
	b, err := os.ReadFile("../../../install/systemd/" + RecoveryPathUnit)
	if err != nil {
		t.Fatal(err)
	}
	has := func(key, val string) bool {
		for _, l := range strings.Split(string(b), "\n") {
			if v, ok := strings.CutPrefix(l, key+"="); ok {
				for _, w := range strings.Fields(v) {
					if w == val {
						return true
					}
				}
			}
		}
		return false
	}
	for _, c := range [][2]string{
		{"DefaultDependencies", "no"},
		{"Before", "nftban-boot-content.service"},
		{"Conflicts", "shutdown.target"},
		{"PathChanged", "/var/lib/nftban/state/rebuild_recovery.json"},
	} {
		if !has(c[0], c[1]) {
			t.Errorf("%s: no %s=%s", RecoveryPathUnit, c[0], c[1])
		}
	}
	if has("PathExists", "/var/lib/nftban/state/rebuild_recovery.json") {
		t.Error("PathExists= would start the recovery again every time it ends")
	}
}
