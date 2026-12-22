// =============================================================================
// NFTBan v1.219.0 PR-B - BotScan daemon-truth surfaces (handoff status + ban evidence)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: botguard
// Purpose: v1.219.0 PR-B — two durable, bounded artifacts written next to batch_signals.jsonl
//          (DataDir/botguard) so the SHELL operator surfaces can tell the truth about the
//          BotScan consumer without a daemon IPC:
//            botscan_consumer_status.json — hand-off/consumer counters (BatchHandoffErrors,
//              malformed, expired, stale-backlog). Lets `nftban health` render a BROKEN hand-off
//              as WARN/DEGRADED instead of healthy/protected. Atomic snapshot, written via defer
//              on EVERY consumer cycle so an error path is always surfaced.
//            botscan_ban_evidence.jsonl — a per-ban side-record (ts/ip/reason(s)/action/…) that
//              SURVIVES the batch_signals.jsonl consume/delete, so a support operator can still
//              explain WHY an IP was BotScan-banned after the hand-off file is gone.
//          Both are bounded (atomic status snapshot; tail-capped evidence log) and carry no
//          secrets. The matched raw URL/path is NOT in BatchSignal today (shell-producer
//          follow-up); sig.Reasons carries the pattern/why and is recorded verbatim.
//
// meta:name="botguard_botscan_truth"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="botguard"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-07-09"
// meta:description="v1.219.0 PR-B BotScan daemon-truth surfaces: botscan_consumer_status.json (hand-off counters for shell health) + botscan_ban_evidence.jsonl (durable per-ban side-record surviving batch_signals consume)"
// meta:inventory.files="botscan_truth.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package botguard

import (
	"bytes"
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"time"

	"github.com/itcmsgr/nftban/internal/safety"
)

const (
	botscanConsumerStatusName = "botscan_consumer_status.json"
	botscanBanEvidenceName    = "botscan_ban_evidence.jsonl"
	botscanEvidenceMaxBytes   = 512 * 1024 // soft cap; tail-trim to ~half when exceeded (bounded growth)
)

// botscanTruthDir is the root-owned state directory beside the batch-signal directory:
// DataDir/botguard/batch_signals.jsonl -> DataDir/state.
// v1.241 FS-NOFOLLOW (D13 B): only root (nftband) writes these two files, and health/status
// report enforcement from them, so they no longer live in botguard/, which the service account
// owns and where it could replace them. state/ is root:nftban 2750 (build/fhs-spec.yaml).
func (m *Module) botscanTruthDir() string {
	if m.config.BatchSignalFile != "" {
		return filepath.Join(filepath.Dir(filepath.Dir(m.config.BatchSignalFile)), "state")
	}
	return "/var/lib/nftban/state"
}

// writeBotscanConsumerStatus atomically snapshots the consumer/hand-off counters so the shell
// health check can read them cheaply (no daemon IPC). Call via defer on every consumer cycle,
// so a broken hand-off (BatchHandoffErrors) is always surfaced. Never fatal.
func (m *Module) writeBotscanConsumerStatus() {
	dir := m.botscanTruthDir()
	if dir == "" {
		return
	}
	m.mu.RLock()
	rec := map[string]any{
		"ts":                           time.Now().Unix(),
		"batch_consumer_runs":          m.stats.BatchConsumerRuns,
		"batch_signals_processed":      m.stats.BatchSignalsProcessed,
		"batch_signals_applied":        m.stats.BatchSignalsApplied,
		"batch_signals_expired":        m.stats.BatchSignalsExpired,
		"batch_signals_malformed":      m.stats.BatchSignalsMalformed,
		"batch_handoff_errors":         m.stats.BatchHandoffErrors,
		"batch_consumer_stale_backlog": m.stats.BatchConsumerStaleBacklog,

		// v1.234.0: BotScan signals refused because the address is a shared CDN edge
		"batch_signals_shared_edge_skipped": m.stats.BatchSignalsSharedEdgeSkipped,

		// BotScan HTTP campaign: detected (signals) vs requested (enqueued) vs the reasons not;
		// campaign_apply_refused (below) is what the queue refused at application. Enforcement
		// evidence is the kernel counter input_campaign_prefix_drop.
		"campaign_signals":        m.stats.CampaignSignals,
		"campaign_requested":      m.stats.CampaignRequested,
		"campaign_duplicate":      m.stats.CampaignDuplicate,
		"campaign_refused":        m.stats.CampaignRefused,
		"campaign_not_enforced":   m.stats.CampaignNotEnforced,
		"campaign_recurrence":     m.stats.CampaignRecurrence,
		"campaign_over_cycle_cap": m.stats.CampaignCycleCapHits,
		"campaign_disabled":       m.stats.CampaignDisabled,
	}
	m.mu.RUnlock()
	if m.opQueue != nil {
		rec["campaign_apply_refused"] = m.opQueue.Stats().ApplyGuardRefused
	}
	b, err := json.Marshal(rec)
	if err != nil {
		return
	}
	b = append(b, '\n')
	// Durable atomic write via the project's fsync-before-rename safety writer (v1.176 idiom).
	//
	// The reader is the shell health check, which nftban-health.service runs as the nftban
	// account (v1.240, fleet audit 2026-12-06: with 0600 root:root it could never open the file).
	// v1.241: 0640; the setgid state directory gives the file group nftban at creation.
	if err := safety.SafeMkdirAll(dir, 0o750); err != nil {
		return
	}
	_ = safety.SafeWriteFile(filepath.Join(dir, botscanConsumerStatusName), b, 0o640)
}

// appendBotscanEvidence appends a bounded durable evidence record for an ENFORCED BotScan ban.
// This SURVIVES the batch_signals.jsonl consume/delete (separate file), preserving the "why".
// Best-effort: any error is ignored (never blocks a ban). No secrets are recorded.
func (m *Module) appendBotscanEvidence(sig *BatchSignal, setName string, ttlSec uint32) {
	dir := m.botscanTruthDir()
	if dir == "" || sig == nil {
		return
	}
	rec := map[string]any{
		"ts":            time.Now().Unix(),
		"source":        botscanProvenanceSrc, // "botscan" — distinguishes from admin/feed manual bans
		"ip":            sig.IP,
		"action":        sig.Action,
		"family":        sig.ResolvedFamily(),
		"request_class": sig.NormalizedRequestClass(),
		"reasons":       sig.Reasons, // pattern/why: e.g. "wp_probe","404_flood","Matched patterns: …"
		"set":           setName,
		"ttl_sec":       ttlSec, // EFFECTIVE (enforced) timeout
		"url":           "",     // reserved: matched URL/path not in BatchSignal (shell-producer follow-up)
		// v1.234.0: the rule's REQUESTED duration beside the effective one (0 = not sent by an older producer)
		"requested_ttl_sec": sig.RequestedTTLSec,
		// BotScan HTTP campaign ("" for a per-IP ban): the /24 or member it escalated, and why
		"kind":        sig.Kind,
		"prefix":      sig.Prefix,
		"campaign_id": sig.CampaignID,
	}
	b, err := json.Marshal(rec)
	if err != nil {
		return
	}
	b = append(b, '\n')
	if err := safety.SafeMkdirAll(dir, 0o750); err != nil {
		return
	}
	path := filepath.Join(dir, botscanBanEvidenceName)
	// Bounded growth: tail-trim before appending if the log has grown past the soft cap.
	if fi, serr := os.Stat(path); serr == nil && fi.Size() > botscanEvidenceMaxBytes {
		trimBotscanEvidence(path)
	}
	// Append-only bounded JSONL log in the root-owned state directory.
	f, err := safety.SafeOpenFile(path, safety.SafeAppendFlags(), 0o640)
	if err != nil {
		return
	}
	_, _ = f.Write(b)
	_ = f.Close()
}

// trimBotscanEvidence keeps the most-recent line-aligned tail of the evidence log. Best-effort.
func trimBotscanEvidence(path string) {
	data, err := os.ReadFile(filepath.Clean(path)) // #nosec G304 -- path from trusted config (DataDir/state)
	if err != nil {
		return
	}
	keep := botscanEvidenceMaxBytes / 2
	if len(data) <= keep {
		return
	}
	tail := data[len(data)-keep:]
	if i := bytes.IndexByte(tail, '\n'); i >= 0 && i+1 <= len(tail) {
		tail = tail[i+1:] // drop the partial first line so records stay whole
	}
	// Durable atomic replace via the project's fsync-before-rename safety writer (v1.176 idiom).
	_ = safety.SafeWriteFile(path, tail, 0o640)
}

// botscanMovedFiles are the pre-v1.241 locations, below the data directory, of the three files
// that nftband now writes in state/.
var botscanMovedFiles = []string{
	"botguard/" + botscanConsumerStatusName,
	"botguard/" + botscanBanEvidenceName,
	"botscan/exempt.list",
}

// removeMovedBotscanFiles deletes those old copies, each only when its replacement exists in
// state/ (the evidence log is created by the first BotScan ban, so the old one stays until then).
// Nothing reads them, and v1.240.0 creates them again after a rollback. The data directory is
// root-owned; its botguard/ and botscan/ belong to the service account, so entries are unlinked
// through an os.Root: only a regular file, a link is left in place, nothing recursive. A failure
// is logged and not retried until the next start.
func (m *Module) removeMovedBotscanFiles() {
	if m.movedFilesDone {
		return
	}
	stateDir := m.botscanTruthDir()
	root, err := os.OpenRoot(filepath.Dir(stateDir))
	if err != nil {
		return
	}
	defer func() { _ = root.Close() }()
	pending := false
	for _, old := range botscanMovedFiles {
		if d, err := root.Lstat(filepath.Dir(old)); err != nil || !d.IsDir() {
			continue
		}
		fi, err := root.Lstat(old)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil || !fi.Mode().IsRegular() {
			log.Printf("[botguard] old file %s left in place: not a regular file (%v)", old, err)
			continue
		}
		if n, err := root.Lstat(filepath.Join(filepath.Base(stateDir), filepath.Base(old))); err != nil || !n.Mode().IsRegular() {
			pending = true
			continue
		}
		if err := root.Remove(old); err != nil {
			log.Printf("[botguard] old file %s left in place: %v", old, err)
			continue
		}
		log.Printf("[botguard] removed %s: as of v1.241 it is written in %s", old, stateDir)
	}
	m.movedFilesDone = !pending
}
