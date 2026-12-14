// =============================================================================
// NFTBan v1.241 - nftband sync infrastructure gate
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="daemon_sync_infra_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="BOOT-RULESET-LOAD-FAILURE stage b: missing infrastructure -> sync refused (effect refused, INFRASTRUCTURE_MISSING) + SYNC_INFRA_MISSING marker max_retries=1 written once per daemon start; an existing marker (BOOT_LOAD_FAILED) is never overwritten; emergency / uninspectable refuse without a marker; READY passes. Hermetic: stubbed check, temp marker path."
// meta:input="stubbed syncInfraCheck, t.TempDir marker"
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
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/rebuild"
	"github.com/itcmsgr/nftban/internal/validator"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

func stubInfra(t *testing.T, state validator.InfraState, detail string) string {
	t.Helper()
	oldCheck, oldPath := syncInfraCheck, syncInfraMarkerPath
	path := filepath.Join(t.TempDir(), "rebuild_recovery.json")
	syncInfraCheck = func() (validator.InfraState, string) { return state, detail }
	syncInfraMarkerPath = path
	syncInfraGate.mu.Lock()
	syncInfraGate.markerHandled, syncInfraGate.lastLogged = false, ""
	syncInfraGate.mu.Unlock()
	t.Cleanup(func() { syncInfraCheck, syncInfraMarkerPath = oldCheck, oldPath })
	return path
}

func refusalData(t *testing.T, r *SocketResponse) map[string]any {
	t.Helper()
	if r == nil || r.Success {
		t.Fatalf("want a refusal, got %+v", r)
	}
	d, _ := r.Data.(map[string]any)
	if d[ipc.KeyEffect] != string(ipc.EffectRefused) {
		t.Fatalf("effect = %v, want refused", d[ipc.KeyEffect])
	}
	return d
}

func TestSyncRefusesMissingInfrastructureAndMarksOnce(t *testing.T) {
	path := stubInfra(t, validator.InfraMissing, "ip nftban table absent")
	d := refusalData(t, refuseWithoutInfrastructure("sync"))
	if d["reason"] != "INFRASTRUCTURE_MISSING" || d["recovery_marker"] != "written:SYNC_INFRA_MISSING" {
		t.Fatalf("data = %+v", d)
	}
	m, err := rebuild.ReadMarkerFrom(path)
	if err != nil || m == nil || m.FailureClass != rebuild.ClassSyncInfraMissing || m.MaxRetries != 1 || !m.DeferredRetryPending || m.Exhausted {
		t.Fatalf("marker = %+v err=%v", m, err)
	}
	// Once per daemon start: a second refusal neither rewrites nor resets it.
	m.RetryCount = 1
	if err := m.WriteTo(path); err != nil {
		t.Fatal(err)
	}
	d2 := refusalData(t, refuseWithoutInfrastructure("load_cidrs"))
	if _, ok := d2["recovery_marker"]; ok {
		t.Fatalf("second refusal touched the marker: %+v", d2)
	}
	if m2, _ := rebuild.ReadMarkerFrom(path); m2.RetryCount != 1 {
		t.Fatalf("marker reset: %+v", m2)
	}
}

func TestSyncNeverOverwritesAnExistingMarker(t *testing.T) {
	path := stubInfra(t, validator.InfraMissing, "hookless")
	if err := rebuild.NewInfraMarker(rebuild.ClassBootLoadFailed).WriteTo(path); err != nil {
		t.Fatal(err)
	}
	d := refusalData(t, refuseWithoutInfrastructure("sync"))
	if d["recovery_marker"] != "existing_kept:BOOT_LOAD_FAILED" {
		t.Fatalf("data = %+v", d)
	}
	if m, _ := rebuild.ReadMarkerFrom(path); m.FailureClass != rebuild.ClassBootLoadFailed {
		t.Fatalf("marker overwritten: %+v", m)
	}
}

func TestSyncRefusesWithoutMarkerWhenEmergencyOrUninspectable(t *testing.T) {
	for _, tc := range []struct {
		state  validator.InfraState
		reason string
	}{{validator.InfraEmergency, "EMERGENCY_RULESET_ACTIVE"}, {validator.InfraUninspectable, "INFRASTRUCTURE_UNINSPECTABLE"}} {
		path := stubInfra(t, tc.state, "x")
		d := refusalData(t, refuseWithoutInfrastructure("sync"))
		if d["reason"] != tc.reason {
			t.Errorf("reason = %v, want %s", d["reason"], tc.reason)
		}
		if m, err := rebuild.ReadMarkerFrom(path); m != nil || err != nil {
			t.Errorf("%s wrote a marker: %+v %v", tc.reason, m, err)
		}
	}
}

func TestSyncProceedsWhenInfrastructureReady(t *testing.T) {
	path := stubInfra(t, validator.InfraReady, "")
	if r := refuseWithoutInfrastructure("sync"); r != nil {
		t.Fatalf("READY refused: %+v", r)
	}
	if m, _ := rebuild.ReadMarkerFrom(path); m != nil {
		t.Fatalf("READY wrote a marker")
	}
	// The refusal text names the fix, never a creation.
	stubInfra(t, validator.InfraMissing, "ip nftban table absent")
	if r := refuseWithoutInfrastructure("sync"); !strings.Contains(r.Error, "INFRASTRUCTURE_MISSING") {
		t.Fatalf("error = %q", r.Error)
	}
}
