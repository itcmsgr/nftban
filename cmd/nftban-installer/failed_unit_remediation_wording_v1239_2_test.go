// =============================================================================
// NFTBan v1.239.2 - a failed unit from BEFORE the upgrade is described in plain words
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="failed_unit_remediation_wording_v1239_2_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="v1.239.1 RC lab2 (owner 2026-12-05: PREEXISTING_STILL_FAILED must not confuse the operator): renderFailedUnitRemediation says the unit failed before this upgrade started and was not caused by it, says whether its timer schedules it (timerEnabledState stubbed, no systemctl), says reset-failed only clears the old state, and no longer prints the internal label. An in-window failure is described as failed during this upgrade, with no reset-failed line. Writes only a temp installer log file; no host, no systemd."
// meta:input="renderFailedUnitRemediation with a temp logging.Logger"
// meta:output="t.Error on wording"
// meta:depends="testing"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

func renderToString(t *testing.T, sf *state.StateFile, timerState string) string {
	t.Helper()
	orig := timerEnabledState
	timerEnabledState = func(string) string { return timerState }
	defer func() { timerEnabledState = orig }()
	logPath := filepath.Join(t.TempDir(), "installer.log")
	log := logging.New(logPath, false)
	renderFailedUnitRemediation(sf, log)
	b, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatalf("read temp installer log: %v", err)
	}
	return string(b)
}

func TestRemediation_PreexistingFailure_PlainWords_v1239_2(t *testing.T) {
	sf := &state.StateFile{ServicesFailed: "nftban-tunnel.service", ServicesFailedPreexisting: "nftban-tunnel.service"}
	out := renderToString(t, sf, "disabled")
	for _, want := range []string{
		"This upgrade did not cause the failure below",
		"Failed unit: nftban-tunnel.service",
		"Failed before this upgrade started (not caused by this upgrade).",
		"Its timer nftban-tunnel.timer is disabled: this module is not scheduled to run",
		"To clear the old failed state (this does not show that the service works):",
		"systemctl reset-failed nftban-tunnel.service",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in:\n%s", want, out)
		}
	}
	for _, gone := range []string{"PREEXISTING_STILL_FAILED", "Failure classification", "confirmed stale latch"} {
		if strings.Contains(out, gone) {
			t.Errorf("internal wording %q still printed:\n%s", gone, out)
		}
	}
	if out := renderToString(t, sf, "enabled"); !strings.Contains(out, "Its timer nftban-tunnel.timer is enabled: this module is in use") {
		t.Errorf("enabled timer not described:\n%s", out)
	}
	if out := renderToString(t, sf, ""); strings.Contains(out, "Its timer") {
		t.Errorf("unknown timer state must print no timer line:\n%s", out)
	}
}

func TestRemediation_InWindowFailure_NoResetHint_v1239_2(t *testing.T) {
	sf := &state.StateFile{ServicesFailed: "nftband.service"}
	out := renderToString(t, sf, "enabled")
	if !strings.Contains(out, "Failed during this upgrade.") {
		t.Errorf("in-window failure not described:\n%s", out)
	}
	if strings.Contains(out, "reset-failed") || strings.Contains(out, "did not cause") {
		t.Errorf("in-window failure must not get the pre-existing wording or a reset-failed hint:\n%s", out)
	}
}
