// =============================================================================
// NFTBan v1.241 - nftband: bounded recovery trigger + enforcement STATUS (stage d)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="daemon_boot_recovery_v1241_test"
// meta:type="test"
// meta:version="1.1.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-15"
// meta:description="BOOT-RULESET-LOAD-FAILURE stage d, owner Option 2 (2026-12-15). The daemon never starts a unit: the one trigger is PID 1 (nftban-rebuild-recovery.path on the marker write, plus the one-shot boot timer). When the infrastructure is missing or E1 is active (daemon start, refused sync incl. the 60 s auto-sync) the daemon writes SYNC_INFRA_MISSING once (never over an existing marker, never counting an attempt) and REPORTS the state: pending only for BOOT_LOAD_FAILED / SYNC_INFRA_MISSING that is pending, not exhausted, with a retry left; not_eligible:<class> otherwise; nothing for an uninspectable ruleset. STATUS after READY: EMERGENCY / UNPROTECTED / UNKNOWN, nothing for READY. Static: daemon_sync_infra.go has no systemctl call. Hermetic: stubbed check and notifier; temp marker."
// meta:input="stubbed syncInfraCheck, t.TempDir marker, daemon_sync_infra.go source"
// meta:output="t.Error on mismatch"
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
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/rebuild"
	"github.com/itcmsgr/nftban/internal/validator"
)

// Owner Option 2: the daemon starts no unit (nftband_t may not, and the path unit is the trigger).
func TestDaemonStartsNoRecoveryUnit(t *testing.T) {
	src, err := os.ReadFile("daemon_sync_infra.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{`"systemctl"`, `"os/exec"`, "--no-block"} {
		if strings.Contains(string(src), bad) {
			t.Errorf("daemon_sync_infra.go contains %s: the daemon must not start the recovery unit", bad)
		}
	}
}

func TestAutoSyncMarkerReportsPendingWithoutCounting(t *testing.T) {
	path := stubInfra(t, validator.InfraMissing, "ip nftban table absent")
	d := refusalData(t, refuseWithoutInfrastructure("sync"))
	if d["recovery_marker"] != "written:SYNC_INFRA_MISSING" || d["recovery"] != "pending" {
		t.Fatalf("first refusal: data=%+v", d)
	}
	for i := 0; i < 5; i++ {
		d = refusalData(t, refuseWithoutInfrastructure("sync"))
	}
	if _, again := d["recovery_marker"]; again || d["recovery"] != "pending" {
		t.Fatalf("later refusals: data=%+v", d)
	}
	if m, _ := rebuild.ReadMarkerFrom(path); m == nil || m.RetryCount != 0 || m.Exhausted {
		t.Fatalf("the daemon must not count attempts (the recovery script does): %+v", m)
	}
}

func TestBootMarkerUnderE1ReportsPending(t *testing.T) {
	path := stubInfra(t, validator.InfraEmergency, "ip nftban carries the emergency ruleset")
	if err := rebuild.NewInfraMarker(rebuild.ClassBootLoadFailed).WriteTo(path); err != nil {
		t.Fatal(err)
	}
	d := refusalData(t, refuseWithoutInfrastructure("sync"))
	if d["recovery"] != "pending" {
		t.Fatalf("data=%+v", d)
	}
	if _, ok := d["recovery_marker"]; ok {
		t.Fatalf("E1 must not write a marker of its own: %+v", d)
	}
}

func TestIneligibleMarkersAreReportedNotPending(t *testing.T) {
	for _, tc := range []struct {
		name string
		mut  func(m *rebuild.RecoveryMarker)
		want string
	}{
		{"exhausted", func(m *rebuild.RecoveryMarker) { m.Exhausted = true }, "not_eligible:BOOT_LOAD_FAILED"},
		{"no retry left", func(m *rebuild.RecoveryMarker) { m.RetryCount = 1 }, "not_eligible:BOOT_LOAD_FAILED"},
		{"not pending", func(m *rebuild.RecoveryMarker) { m.DeferredRetryPending = false }, "not_eligible:BOOT_LOAD_FAILED"},
		{"other class", func(m *rebuild.RecoveryMarker) { m.FailureClass = rebuild.ClassApplyFailed }, "not_eligible:APPLY_FAILED"},
	} {
		path := stubInfra(t, validator.InfraEmergency, "x")
		m := rebuild.NewInfraMarker(rebuild.ClassBootLoadFailed)
		tc.mut(m)
		if err := m.WriteTo(path); err != nil {
			t.Fatal(err)
		}
		if d := refusalData(t, refuseWithoutInfrastructure("sync")); d["recovery"] != tc.want {
			t.Errorf("%s: data=%+v", tc.name, d)
		}
	}
	// Uninspectable: unknown is not absent: no marker, no recovery state.
	path := stubInfra(t, validator.InfraUninspectable, "nft: Operation not permitted")
	d := refusalData(t, refuseWithoutInfrastructure("sync"))
	if _, ok := d["recovery"]; ok {
		t.Fatalf("uninspectable reported a recovery: %+v", d)
	}
	if m, _ := rebuild.ReadMarkerFrom(path); m != nil {
		t.Fatalf("uninspectable wrote a marker: %+v", m)
	}
}

func TestEnforcementStatusAtStart(t *testing.T) {
	for _, tc := range []struct {
		state  validator.InfraState
		marker bool
		want   string // "" = no STATUS push
	}{
		{validator.InfraReady, false, ""},
		{validator.InfraEmergency, true, "NFTBan ready; EMERGENCY: emergency ruleset active (SSH + whitelist only); recovery pending"},
		{validator.InfraMissing, false, "NFTBan ready; UNPROTECTED: NFTBan rules not in force; recovery pending"},
		{validator.InfraUninspectable, false, "NFTBan ready; UNKNOWN: ruleset could not be inspected"},
	} {
		path := stubInfra(t, tc.state, "detail")
		if tc.marker {
			if err := rebuild.NewInfraMarker(rebuild.ClassBootLoadFailed).WriteTo(path); err != nil {
				t.Fatal(err)
			}
		}
		var pushed []string
		enforcementStatusAtStart(func(s string) { pushed = append(pushed, s) })
		got := strings.Join(pushed, "|")
		if got != tc.want {
			t.Errorf("%v: status=%q, want %q", tc.state, got, tc.want)
		}
		if len(got) > 120 {
			t.Errorf("%v: STATUS over the 120-byte bound: %d", tc.state, len(got))
		}
	}
}
