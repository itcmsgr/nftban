// =============================================================================
// NFTBan v1.241 - nftband Daemon - sync infrastructure gate
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftband"
// meta:type="cmd"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-14"
// meta:description="BOOT-RULESET-LOAD-FAILURE stages b+d: a sync / load_cidrs refuses (effect refused) unless the nftban tables exist with enforcing input/forward base chains in both families and the emergency ruleset is not loaded. Missing infrastructure writes the SYNC_INFRA_MISSING recovery marker once per daemon start (never over an existing marker); refusals are logged once per reason. Stage d (owner Option 2, 2026-12-15): nftband never starts a unit; the marker write triggers nftban-rebuild-recovery.path (PID 1), and the refusal / STATUS report the recovery state (pending = an eligible BOOT_LOAD_FAILED / SYNC_INFRA_MISSING marker: pending, not exhausted, retries left). After READY the enforcement state goes to STATUS= (EMERGENCY / UNPROTECTED / UNKNOWN); READY itself means the process is ready (U-4)."
// meta:inventory.files="/var/lib/nftban/state/rebuild_recovery.json"
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units="nftband.service"
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package main

import (
	"context"
	"log"
	"sync"
	"time"

	"github.com/itcmsgr/nftban/internal/rebuild"
	"github.com/itcmsgr/nftban/internal/validator"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

// syncInfraCheck answers whether a sync may write (doc 21 §5.2). A variable for tests.
var syncInfraCheck = func() (validator.InfraState, string) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	return validator.SyncInfrastructure(ctx)
}

// syncInfraMarkerPath is where the SYNC_INFRA_MISSING marker goes. A variable for tests.
var syncInfraMarkerPath = rebuild.DefaultMarkerPath

var syncInfraGate struct {
	mu              sync.Mutex
	markerHandled bool   // the marker decision was made in this daemon start
	lastLogged    string // reason of the last logged refusal ("" after a ready check)
}

// recoveryEligible: only the two infrastructure classes, still pending, not exhausted, with a
// retry left. Every other marker keeps its own handling, untouched.
func recoveryEligible(m *rebuild.RecoveryMarker) bool {
	if m == nil {
		return false
	}
	if m.FailureClass != rebuild.ClassBootLoadFailed && m.FailureClass != rebuild.ClassSyncInfraMissing {
		return false
	}
	return m.DeferredRetryPending && !m.Exhausted && m.RetryCount < m.MaxRetries
}

// infraRecoveryStateLocked REPORTS the recovery state; it starts nothing. v1.241 owner Option 2
// (2026-12-15): the one trigger is PID 1, nftban-rebuild-recovery.path (PathChanged= on the
// marker) plus the one-shot boot timer for a marker left from before the boot; the daemon never
// starts a unit (nftband_t has no right to, and needs none). "pending" = an eligible marker is
// on disk, so its write already triggered the path unit. Caller holds syncInfraGate.mu.
func infraRecoveryStateLocked() string {
	m, err := rebuild.ReadMarkerFrom(syncInfraMarkerPath)
	if err != nil {
		return "marker_unreadable"
	}
	if m == nil {
		return "no_marker"
	}
	if !recoveryEligible(m) {
		return "not_eligible:" + string(m.FailureClass)
	}
	return "pending"
}

// ensureInfraRecoveryLocked: for a missing infrastructure, the SYNC_INFRA_MISSING marker (once
// per daemon start, never over an existing one; writing it triggers the path unit); for both a
// missing infrastructure and an active E1 (whose marker boot-content wrote), the recovery state.
// Caller holds syncInfraGate.mu.
func ensureInfraRecoveryLocked(state validator.InfraState) (marker, recovery string) {
	if state == validator.InfraMissing && !syncInfraGate.markerHandled {
		syncInfraGate.markerHandled = true
		marker = writeSyncInfraMarker()
	}
	return marker, infraRecoveryStateLocked()
}

// enforcementStatusAtStart runs once after READY: the enforcement state goes to STATUS=
// (READY means the process is ready, U-4) with the recovery state when the infrastructure is
// missing or E1 is active.
func enforcementStatusAtStart(push func(string)) {
	state, detail := syncInfraCheck()
	syncInfraGate.mu.Lock()
	defer syncInfraGate.mu.Unlock()
	var text string
	switch state {
	case validator.InfraReady:
		return
	case validator.InfraEmergency, validator.InfraMissing:
		_, rec := ensureInfraRecoveryLocked(state)
		if state == validator.InfraEmergency {
			text = "EMERGENCY: emergency ruleset active (SSH + whitelist only); recovery " + rec
		} else {
			text = "UNPROTECTED: NFTBan rules not in force; recovery " + rec
		}
	default:
		text = "UNKNOWN: ruleset could not be inspected"
	}
	log.Printf("[STATUS] NFTBan ready (process); %s (%s)", text, detail)
	push("NFTBan ready; " + text)
}

// refuseWithoutInfrastructure returns a refusal response when the infrastructure is not in
// place, or nil when the sync may proceed. verb names the caller in logs.
func refuseWithoutInfrastructure(verb string) *SocketResponse {
	state, detail := syncInfraCheck()
	syncInfraGate.mu.Lock()
	defer syncInfraGate.mu.Unlock()
	if state == validator.InfraReady {
		if syncInfraGate.lastLogged != "" {
			log.Printf("[SYNC] infrastructure present again: %s writes resume", verb)
		}
		syncInfraGate.lastLogged = ""
		return nil
	}
	reason := state.String()
	if syncInfraGate.lastLogged != reason {
		syncInfraGate.lastLogged = reason
		log.Printf("[SYNC] REFUSED %s: %s (%s); the daemon never creates nftban tables or chains: run nftban firewall rebuild", verb, reason, detail)
	}
	marker, recovery := "", ""
	if state == validator.InfraMissing || state == validator.InfraEmergency {
		marker, recovery = ensureInfraRecoveryLocked(state)
	}
	data := map[string]any{ipc.KeyEffect: string(ipc.EffectRefused), "reason": reason, "detail": detail}
	if marker != "" {
		data["recovery_marker"] = marker
	}
	if recovery != "" {
		data["recovery"] = recovery
	}
	return &SocketResponse{Success: false, Error: "refused: " + reason + ": " + detail, Data: data}
}

// writeSyncInfraMarker writes the SYNC_INFRA_MISSING marker unless a marker already exists
// (that one, e.g. BOOT_LOAD_FAILED or a rebuild failure, keeps its own retry bounds; it is
// never overwritten or reset). Returns what happened, for the response.
func writeSyncInfraMarker() string {
	existing, err := rebuild.ReadMarkerFrom(syncInfraMarkerPath)
	if err != nil {
		log.Printf("[SYNC] recovery marker unreadable, not overwritten: %v", err)
		return "unreadable_kept"
	}
	if existing != nil {
		return "existing_kept:" + string(existing.FailureClass)
	}
	if err := rebuild.NewInfraMarker(rebuild.ClassSyncInfraMissing).WriteTo(syncInfraMarkerPath); err != nil {
		log.Printf("[SYNC] could not write the SYNC_INFRA_MISSING recovery marker: %v", err)
		return "write_failed"
	}
	log.Printf("[SYNC] recovery marker written: %s (max_retries=%d)", rebuild.ClassSyncInfraMissing, rebuild.MaxInfraRecoveryAttempts)
	return "written:" + string(rebuild.ClassSyncInfraMissing)
}
