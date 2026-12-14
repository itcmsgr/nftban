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
// meta:description="BOOT-RULESET-LOAD-FAILURE stage b: a sync / load_cidrs refuses (effect refused) unless the nftban tables exist with enforcing input/forward base chains in both families and the emergency ruleset is not loaded. Missing infrastructure writes the SYNC_INFRA_MISSING recovery marker once per daemon start (never over an existing marker); refusals are logged once per reason."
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
	mu            sync.Mutex
	markerHandled bool   // the marker decision was made in this daemon start
	lastLogged    string // reason of the last logged refusal ("" after a ready check)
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
	marker := ""
	if state == validator.InfraMissing && !syncInfraGate.markerHandled {
		syncInfraGate.markerHandled = true
		marker = writeSyncInfraMarker()
	}
	data := map[string]any{ipc.KeyEffect: string(ipc.EffectRefused), "reason": reason, "detail": detail}
	if marker != "" {
		data["recovery_marker"] = marker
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
