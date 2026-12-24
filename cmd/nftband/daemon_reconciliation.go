// =============================================================================
// NFTBan v1.34.0 - Periodic Reconciliation, Schema Validation, Overlap Detection
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftband"
// meta:type="cmd"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Periodic reconciliation loop with kernel drift detection and overlap checking"
//
// meta:inventory.files="/usr/lib/nftban/bin/nftband"
// meta:inventory.binaries="nftband"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"log"
	"time"

	"github.com/itcmsgr/nftban/internal/constants"
	"github.com/itcmsgr/nftban/internal/metrics"
	"github.com/itcmsgr/nftban/internal/nftlock"
	"github.com/itcmsgr/nftban/internal/opqueue"
	"github.com/itcmsgr/nftban/internal/rulefp"
)

// startPeriodicReconciliation runs reconciliation on a schedule (v1.34.0)
func (d *Daemon) startPeriodicReconciliation(wrapper *opqueue.NFTBackendWrapper) {
	interval := d.setCounters.ReconcileInterval()
	log.Printf("[RECONCILE] Periodic reconciliation enabled, interval=%s", interval)
	timer := time.NewTimer(interval)
	defer timer.Stop()

	for {
		select {
		case <-d.ctx.Done():
			return
		case <-timer.C:
			d.runReconciliation(wrapper)
			interval = d.setCounters.ReconcileInterval()
			timer.Reset(interval)
		}
	}
}

// Light recount pacing (v1.236). set_counts.json is written at most every 10 s, so recounts
// closer together than that would not be seen; a burst of writes yields one recount.
const (
	countRefreshDebounce = 2 * time.Second
	countRefreshMinGap   = 10 * time.Second
)

// startCountRefresh keeps the ACTIVE set counts in step with the kernel between full
// reconciliations (v1.236, COUNT-MECH-INCREMENTAL-COUNTER-DRIFT). The +/-1 tracking misses
// re-adds of an existing element, timeout expiry and writes by other processes. This re-reads
// the kernel with the reconciliation's reader: debounced after a daemon set write, and on the
// scale-aware exporter interval when there is none, so expiry is seen without a write.
// Cumulative ban-event counters (metrics, stats) are not touched: they never go down.
func (d *Daemon) startCountRefresh(wrapper *opqueue.NFTBackendWrapper) {
	last := time.Now()
	for {
		timer := time.NewTimer(d.setCounters.RecommendedExporterInterval())
		select {
		case <-d.ctx.Done():
			timer.Stop()
			return
		case <-d.countRefresh:
			timer.Stop()
			wait := countRefreshMinGap - time.Since(last)
			if wait < countRefreshDebounce {
				wait = countRefreshDebounce
			}
			select {
			case <-d.ctx.Done():
				return
			case <-time.After(wait):
			}
			select { // writes during the wait are covered by this recount
			case <-d.countRefresh:
			default:
			}
		case <-timer.C:
		}
		d.reconcileSetCountersFromKernel(wrapper, false)
		last = time.Now()
	}
}

// noteSetWrite asks startCountRefresh for a recount. It never blocks.
func (d *Daemon) noteSetWrite() {
	select {
	case d.countRefresh <- struct{}{}:
	default:
	}
}

// runReconciliation performs a single reconciliation cycle with metrics (v1.34.0)
func (d *Daemon) runReconciliation(wrapper *opqueue.NFTBackendWrapper) {
	start := time.Now()

	// Snapshot current in-memory counts before reconciliation
	oldCounts := make(map[string]int64)
	for _, name := range d.setCounters.AllSets() {
		oldCounts[name] = d.setCounters.Get(name)
	}

	// Acquire exclusive nft lock
	lock, err := nftlock.AcquireExclusive(constants.ReconciliationLockTimeout)
	if err != nil {
		log.Printf("[RECONCILE] Failed to acquire lock: %v", err)
		return
	}
	defer lock.Release()

	// Run reconciliation
	d.reconcileSetCountersFromKernel(wrapper, true)
	d.sourceIndex.ReconcileWithBackend(wrapper)

	// Prune expired source index entries (v1.38.0)
	if pruned := d.sourceIndex.PruneExpired(); pruned > 0 {
		log.Printf("[RECONCILE] Pruned %d expired source index entries", pruned)
	}

	// Check whitelist-blacklist overlap (hash sets only — interval sets too expensive)
	d.checkWhitelistOverlap(wrapper)

	// SEC-RULEFP (v1.138): verify the live ruleset against the fingerprint baseline.
	// Record-only — never mutate rules, never refresh the baseline here, never
	// downgrade protection. A mismatch is logged for the operator / health to act on.
	d.checkRulesetFingerprint()

	duration := time.Since(start)

	// Calculate drift
	driftCount := 0
	for _, name := range d.setCounters.AllSets() {
		newCount := d.setCounters.Get(name)
		oldCount := oldCounts[name]
		drift := newCount - oldCount
		if drift != 0 {
			driftCount++
			log.Printf("[RECONCILE] Drift: %s: %d -> %d (delta %+d)", name, oldCount, newCount, drift)
		}
		metrics.SetReconciliationDrift(name, float64(abs64(drift)))
	}

	// Record metrics
	metrics.RecordReconciliationDuration(duration.Seconds())
	metrics.SetReconciliationLastTimestamp(float64(time.Now().Unix()))
	metrics.RecordReconciliationRun()

	log.Printf("[RECONCILE] Periodic reconciliation complete: %d drift(s), took %s",
		driftCount, duration.Round(time.Millisecond))
}

// handleReconcileRequest triggers manual reconciliation via IPC (v1.35.0).
func (d *Daemon) handleReconcileRequest() SocketResponse {
	nft := d.backend.GetNFTManager()
	if nft == nil {
		return SocketResponse{Success: false, Error: "nftables backend not initialized"}
	}

	wrapper, err := opqueue.NewNFTBackendWrapper(nft)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to create wrapper: " + err.Error()}
	}

	start := time.Now()
	d.runReconciliation(wrapper)
	duration := time.Since(start)

	return SocketResponse{
		Success: true,
		Data:    "reconciliation completed in " + duration.Round(time.Millisecond).String(),
	}
}

// checkWhitelistOverlap detects IPs present in both whitelist and blacklist_manual sets (v1.34.0).
// Only checks hash sets (blacklist_manual_*) — interval sets (blacklist_*) contain 500K+ CIDRs
// and loading them would spike memory. Overlap with feed CIDRs is handled at sync time.
func (d *Daemon) checkWhitelistOverlap(wrapper *opqueue.NFTBackendWrapper) {
	overlapCount := 0

	// Whitelist/blacklist_manual pairs per address family
	type setPair struct {
		whitelist  string
		manualBans string
	}
	pairs := []setPair{
		{"whitelist_ipv4", "blacklist_manual_ipv4"},
		{"whitelist_ipv6", "blacklist_manual_ipv6"},
	}

	for _, pair := range pairs {
		wlIPs, err := wrapper.GetSetElements("nftban", pair.whitelist)
		if err != nil {
			continue // Set may not exist
		}
		if len(wlIPs) == 0 {
			continue
		}

		// Build whitelist lookup
		wlSet := make(map[string]bool, len(wlIPs))
		for _, ip := range wlIPs {
			wlSet[ip] = true
		}

		// Check manual blacklist
		blIPs, err := wrapper.GetSetElements("nftban", pair.manualBans)
		if err != nil {
			continue
		}
		for _, ip := range blIPs {
			if wlSet[ip] {
				overlapCount++
				log.Printf("[RECONCILE] WARNING: IP %s in both %s and %s", ip, pair.whitelist, pair.manualBans)
			}
		}
	}

	metrics.SetWhitelistOverlapCount(overlapCount)
	if overlapCount > 0 {
		log.Printf("[RECONCILE] Whitelist-blacklist overlap: %d IPs in both sets", overlapCount)
	}
}

// checkRulesetFingerprint (SEC-RULEFP, v1.138) verifies the live nftban ruleset
// against the captured fingerprint baseline during periodic reconciliation.
// It is RECORD-ONLY: it logs a mismatch for the operator / health to act on, and
// MUST NOT mutate rules, refresh the baseline, or downgrade protection — otherwise
// an injected rule could silently become the new "truth".
func (d *Daemon) checkRulesetFingerprint() {
	status, expected, actual, diff, err := rulefp.VerifyLive(d.ctx, rulefp.BaselineFile)
	switch status {
	case rulefp.StatusMismatch:
		if diff != nil {
			log.Printf("[RULEFP] first difference in %s: baseline=%q live=%q", diff.Where, diff.Baseline, diff.Live)
		}
		log.Printf("[RULEFP] MISMATCH — live ruleset differs from baseline (possible rule injection / chain-policy flip); expected=%s actual=%s (run '/usr/lib/nftban/bin/nftban-core verify-rules' to inspect; 'nftban firewall rebuild' re-baselines by replacing the nftban tables: rules NFTBan did not create are removed; hand-added forward rules stop the rebuild until migrated with 'nftban firewall forward migrate')", expected, actual)
	case rulefp.StatusNFTUnavailable:
		log.Printf("[RULEFP] verify skipped during reconcile: %v", err)
	case rulefp.StatusBaselineMissing, rulefp.StatusBaselineOutdated, rulefp.StatusOK:
		// OK: nothing to report. BASELINE_MISSING / BASELINE_OUTDATED: no comparable
		// baseline yet (a successful apply/rebuild will capture it) — not logged each
		// cycle; nftban health reports both.
	}
}

func abs64(n int64) int64 {
	if n < 0 {
		return -n
	}
	return n
}
