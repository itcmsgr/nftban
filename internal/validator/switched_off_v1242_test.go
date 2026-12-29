// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// =============================================================================
// meta:name="switched_off_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="A switched-off NFTBan has one INFO finding and stays DOWN; every other state keeps its errors (v1.242)"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars="NFTBAN_VALIDATE_IN_REBUILD"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package validator

import (
	"os"
	"path/filepath"
	"testing"
)

// 'nftban enable' starts the maintenance timer only after its rebuild: no timer is then no reason to undo it.
func TestNoTimerDuringRebuild(t *testing.T) {
	for env, want := range map[string]Severity{"": SeverityError, "1": SeverityWarn} {
		t.Setenv("NFTBAN_VALIDATE_IN_REBUILD", env)
		if got := timerNoneSeverity(); got != want {
			t.Errorf("env %q: %s, want %s", env, got, want)
		}
	}
}

func TestSwitchedOff(t *testing.T) {
	old := ConfigDir
	defer func() { ConfigDir = old }()
	for name, c := range map[string]struct {
		choice, rebuild string
		daemon          RuntimeState
		table           bool
		off             bool
	}{
		"off":                     {choice: "false", daemon: RuntimeStopped, off: true},
		"on: a real failure":      {choice: "true", daemon: RuntimeStopped},
		"invalid choice":          {choice: "maybe", daemon: RuntimeStopped},
		"daemon runs":             {choice: "false", daemon: RuntimeRunning},
		"tables are still loaded": {choice: "false", daemon: RuntimeStopped, table: true},
		"during a rebuild":        {choice: "false", daemon: RuntimeStopped, rebuild: "1"},
	} {
		t.Run(name, func(t *testing.T) {
			ConfigDir = t.TempDir()
			t.Setenv("NFTBAN_VALIDATE_IN_REBUILD", c.rebuild)
			if err := os.MkdirAll(filepath.Join(ConfigDir, "conf.d"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(ConfigDir, "conf.d", "services.conf"), []byte("NFTBAN_ENABLED=\""+c.choice+"\"\n"), 0o644); err != nil {
				t.Fatal(err)
			}
			r := &ValidationResult{
				Status:       StatusDown,
				ServiceState: ServiceState{Nftband: c.daemon},
				Families:     []FamilyResult{{TablePresent: c.table}},
				Findings: []Finding{
					{Code: CodeTableBothMissing, Severity: SeverityCritical},
					{Code: CodeServiceDown, Severity: SeverityError, Remediation: "systemctl start nftband"},
					{Code: CodeFirewallConflict, Severity: SeverityError},
					{Code: "VAL-OTHER-001", Severity: SeverityError},
				},
			}
			applySwitchedOff(r)
			if r.Status != StatusDown {
				t.Errorf("status = %s, want down", r.Status)
			}
			if !c.off {
				if len(r.Findings) != 4 || r.Findings[1].Severity != SeverityError {
					t.Errorf("findings were changed: %+v", r.Findings)
				}
				return
			}
			if len(r.Findings) != 3 || r.Findings[0].Code != CodeSwitchedOff || r.Findings[0].Severity != SeverityInfo ||
				r.Findings[1].Severity != SeverityInfo || r.Findings[2].Severity != SeverityError {
				t.Errorf("findings = %+v; want the INFO finding, the conflict as INFO, the other error unchanged", r.Findings)
			}
		})
	}
}
