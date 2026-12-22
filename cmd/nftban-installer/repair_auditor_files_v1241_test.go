// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-repair-auditor-files-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="--repair sets owner and mode of the files in reports/auditors in every state; a failure changes neither the state nor the exit code"
// meta:inventory.files="cmd/nftban-installer/main.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package main

import (
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/fhs"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

func TestRepairSetsAuditorFiles(t *testing.T) {
	dir := fhs.DataDir + "/reports/auditors"
	for _, st := range []state.InstallState{state.StateCommitted, state.StateFailedRebuild, state.StateDegraded} {
		type outcome struct {
			state state.InstallState
			rc    int
		}
		var got [3]outcome
		for i, arm := range []string{"no directory", "set", "fails"} {
			inj, m, cleanup := newAllAssertionsPassFixture(t)
			inj.healthProfile = mediumProfilePtr()
			setHealthActiveMatch(m, mediumProfile())
			called := false
			if arm != "no directory" {
				m.Dirs[dir] = true
			}
			prev := m.RunHook
			m.RunHook = func(name string, args []string) (executor.Result, bool) {
				if name == "setdirfiles" {
					called = true
					if arm == "fails" {
						return executor.Result{ExitCode: 1, Stderr: "refused"}, true
					}
				}
				if prev != nil {
					return prev(name, args)
				}
				return executor.Result{}, false
			}
			sf, rc := driveRepair(t, st, inj, m, seedPersistedActiveMatch)
			cleanup()
			if want := arm != "no directory"; called != want {
				t.Errorf("%s, %s: auditor files set=%v, want %v", st, arm, called, want)
			}
			got[i] = outcome{sf.State, rc}
		}
		if got[1] != got[0] || got[2] != got[0] {
			t.Errorf("%s: outcome changed: without %v, set %v, failing %v", st, got[0], got[1], got[2])
		}
		t.Logf("%s: state=%s rc=%d in all three arms", st, got[0].state, got[0].rc)
	}
}
