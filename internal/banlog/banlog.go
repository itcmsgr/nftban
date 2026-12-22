// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Copyright (c) 2024-2026 Antonios Voulvoulis
//
// Package banlog provides centralized ban logging for NFTBan
// All ban actions (from any source) should log here for stats tracking
//
// meta:name="banlog"
// meta:type="package"
// meta:version="1.41.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Central ban logging with audit trail support"
// meta:inventory.files="/var/log/nftban/bans.log"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="write:/var/log/nftban/"
package banlog

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/safety"
)

// =============================================================================
// NFTBan Central Ban Log
// =============================================================================
// Format: DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID
// Example: 2025-12-09|14:30:45|manual|192.168.1.100|US|BANNED|brute_force_ssh|a1b2c3d4e5f6g7h8
// Note: REASON field is optional (empty string if not provided)
// Note: BAN_ID field (v1.41.0) links BAN→UNBAN entries. Empty for pre-v1.41.0 compat.
//
// This log is read by nftban_stats.sh for ACTIVITY HISTORY dashboard:
// - login (SSH/auth failures)
// - portscan (port scan detection)
// - ddos (DDoS protection)
// - manual (manual bans)
// - feeds (threat intelligence feeds)
// - suricata (IDS alerts)
// =============================================================================

// Source constants for ban log entries
const (
	SourceManual   = "manual"
	SourceLogin    = "login"
	SourcePortscan = "portscan"
	SourceDDoS     = "ddos"
	SourceFeeds    = "feeds"
	SourceSuricata = "suricata"
	// SourceBotScan: v1.238 BUG-BANS-LOG-LABELS-BOTSCAN-ESCALATION-AS-DDOS — BotScan bans were written as
	// "ddos" (signal path) or "manual" (direct path). Same label as internal/bansource's detector vocabulary.
	SourceBotScan = "botscan"
)

// Status constants
const (
	StatusBanned   = "BANNED"
	StatusUnbanned = "UNBANNED"

	// V127 UX-3 item 2.5: idempotent-ban marker.
	// Emitted when `nftban ban <ip>` is invoked against an IP that is ALREADY
	// in the relevant blacklist file AND the kernel set is just being
	// re-synced (no real mutation; no new permanent record being added).
	// Distinguishes operator-visible "re-sync of existing state" from real
	// "new ban mutation" — pre-V127 both emitted STATUS=BANNED and operators
	// could not tell from the log whether a row represented a new ban or
	// an idempotent re-push to the kernel.
	// (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-3 item 2.5)
	StatusResync = "RESYNC"
)

// BanClass identifies the type of ban for lifecycle tracking (BLC-2).
//
// BanClass is recorded in the ban log (field 10) and in the future
// active_bans.json index (BLC-3). It is determined at ban-emission time
// by the scorer or the CLI and must never be empty for BANNED entries.
const (
	ClassTemp      = "temp"      // auto-ban with kernel TTL (default 15m)
	ClassEscalated = "escalated" // auto-ban with extended TTL (repeat offender)
	ClassPermanent = "permanent" // auto-ban promoted to permanent (score≥100 or persistent)
	ClassManual    = "manual"    // operator-issued via nftban ban CLI

	// V127 UX-3 item 2.5: marks an idempotent re-sync as a separate class
	// so it can be filtered out of "real ban count" aggregations while still
	// being audited as an event.
	ClassResync = "resync"
)

var (
	logMutex sync.Mutex
)

// getBanLogPath returns the path to bans.log from central config
// NO FALLBACK - path must come from /etc/nftban/nftban.conf
func getBanLogPath() string {
	paths := nftbanconf.MustLoadPaths()
	if paths.BansLog != "" {
		return paths.BansLog
	}
	cfg := nftbanconf.MustLoad()
	return cfg.LogDir + "/bans.log"
}

// LogBan writes a ban entry to the central ban.log
// Parameters:
//   - ip: IP address being banned
//   - source: Ban source (manual, login, portscan, ddos, feeds, suricata)
//   - country: Country code (e.g., "US", "CN", "UNK" if unknown)
//
// Format: DATE|TIME|SOURCE|IP|COUNTRY|BANNED|REASON (reason empty for this func)
// Use LogBanWithReason for audit trail with reason
func LogBan(ip, source, country string) error {
	return writeEntry(ip, source, country, StatusBanned)
}

// LogUnban writes an unban entry to the central ban.log
// Parameters:
//   - ip: IP address being unbanned
//   - source: Unban source (usually "manual")
//   - country: Country code
//
// Format: DATE|TIME|SOURCE|IP|COUNTRY|UNBANNED
func LogUnban(ip, source, country string) error {
	return writeEntry(ip, source, country, StatusUnbanned)
}

// writeEntry writes a log entry to ban.log (legacy compat — timeout=0, class empty)
func writeEntry(ip, source, country, status string) error {
	return writeEntryFull(ip, source, country, status, "", "", 0, "")
}

// writeEntryWithReason writes a log entry with reason (legacy compat)
func writeEntryWithReason(ip, source, country, status, reason string) error {
	return writeEntryFull(ip, source, country, status, reason, "", 0, "")
}

// writeEntryWithReasonAndID writes with reason + ban ID (legacy compat)
func writeEntryWithReasonAndID(ip, source, country, status, reason, banID string) error {
	return writeEntryFull(ip, source, country, status, reason, banID, 0, "")
}

// writeEntryFull writes a log entry with all 10 fields (BLC-1).
// v1.80: Format is 10 fields: DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS
// Fields 9-10 are backward compatible — existing parsers using cut -d'|' -fN with N<=8 ignore them.
// timeoutSec: original timeout in seconds at ban time (0 = permanent). Only meaningful for BANNED.
// class: BanClass string (temp/escalated/permanent/manual). Empty for UNBANNED entries.
func writeEntryFull(ip, source, country, status, reason, banID string, timeoutSec int, class string) error {
	logMutex.Lock()
	defer logMutex.Unlock()

	logPath := getBanLogPath()

	// Ensure log directory exists (use LogDir from central config)
	cfg := nftbanconf.MustLoad()
	if _, err := os.Stat(cfg.LogDir); os.IsNotExist(err) {
		if err := safety.SafeMkdirAll(cfg.LogDir, 0755); err != nil {
			return fmt.Errorf("failed to create log directory: %w", err)
		}
	}

	// Open file for append. v1.241 FS-NOFOLLOW (D13 A; trust boundary: fhs-spec /var/log/nftban
	// note): the service account owns the log directory and writes this file too, so the strict
	// safety.SafeOpenFile would refuse it and every ban would go unlogged. A link at the name is
	// refused and a FIFO never blocks the daemon.
	f, err := os.OpenFile(filepath.Clean(logPath), os.O_CREATE|os.O_WRONLY|os.O_APPEND|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0644) // #nosec G304 -- configured bans.log path
	if err != nil {
		return fmt.Errorf("failed to open ban log: %w", err)
	}
	defer f.Close()
	if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() {
		return fmt.Errorf("ban log %s is not a regular file", logPath)
	}

	// Format: DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID
	now := time.Now()
	date := now.Format("2006-01-02")
	timeStr := now.Format("15:04:05")

	// Default country if empty
	if country == "" {
		country = "UNK"
	}

	// Normalize source
	source = normalizeSource(source)

	// Sanitize reason (remove pipe characters to preserve format)
	reason = sanitizeReason(reason)

	logLine := fmt.Sprintf("%s|%s|%s|%s|%s|%s|%s|%s|%d|%s\n", date, timeStr, source, ip, country, status, reason, banID, timeoutSec, class)

	if _, err := f.WriteString(logLine); err != nil {
		return fmt.Errorf("failed to write to ban log: %w", err)
	}

	return nil
}

// normalizeSource ensures source string matches expected values for stats parsing
func normalizeSource(source string) string {
	switch source {
	case "manual", "user":
		return SourceManual
	case "login", "ssh", "auth", "login-monitor", "nftban-sshd":
		return SourceLogin
	case "portscan", "scan", "port-scan":
		return SourcePortscan
	case "ddos", "flood", "synflood", "rate-limit":
		return SourceDDoS
	case "feeds", "feed", "threat-intel":
		return SourceFeeds
	case "suricata", "ids":
		return SourceSuricata
	default:
		// Keep original for unknown sources
		return source
	}
}

// LogBanWithReason writes a ban entry with a reason for audit trail
// Format: DATE|TIME|SOURCE|IP|COUNTRY|BANNED|REASON
func LogBanWithReason(ip, source, country, reason string) error {
	return writeEntryWithReason(ip, source, country, StatusBanned, reason)
}

// LogUnbanWithReason writes an unban entry with a reason for audit trail
// Format: DATE|TIME|SOURCE|IP|COUNTRY|UNBANNED|REASON
func LogUnbanWithReason(ip, source, country, reason string) error {
	return writeEntryWithReason(ip, source, country, StatusUnbanned, reason)
}

// LogBanFull writes a ban entry with all lifecycle fields (BLC-1).
// This is the preferred function for new callers. It records timeout and class
// so the ban log can answer lifecycle questions (when does this expire? what
// kind of ban is it?).
//
// timeoutSec: original timeout in seconds at ban time. 0 = permanent.
// class: one of ClassTemp, ClassEscalated, ClassPermanent, ClassManual.
func LogBanFull(ip, source, country, reason, banID string, timeoutSec int, class string) error {
	return writeEntryFull(ip, source, country, StatusBanned, reason, banID, timeoutSec, class)
}

// LogBanWithID writes a ban entry with a reason and correlation ID (v1.41.0)
// The banID links this BAN entry to a future UNBAN entry for the same incident
// Format: DATE|TIME|SOURCE|IP|COUNTRY|BANNED|REASON|BAN_ID
func LogBanWithID(ip, source, country, reason, banID string) error {
	return writeEntryWithReasonAndID(ip, source, country, StatusBanned, reason, banID)
}

// LogUnbanWithID writes an unban entry with a correlation ID (v1.41.0)
// The banID should match the ID from the original ban entry
// Format: DATE|TIME|SOURCE|IP|COUNTRY|UNBANNED|REASON|BAN_ID
func LogUnbanWithID(ip, source, country, reason, banID string) error {
	return writeEntryWithReasonAndID(ip, source, country, StatusUnbanned, reason, banID)
}

// LogResync writes an idempotent-resync entry to bans.log (V127 UX-3 item 2.5).
// Use when an operator-initiated ban command targets an IP that is ALREADY
// in the relevant blacklist file AND no real mutation is happening — the
// kernel set is just being re-pushed in case it drifted from config. The
// resulting row has STATUS=RESYNC and CLASS=resync so operators (and any
// downstream consumer) can distinguish re-sync events from real ban events
// when grep'ing or aggregating bans.log.
func LogResync(ip, source, country, reason string) error {
	return writeEntryFull(ip, source, country, StatusResync, reason, "", 0, ClassResync)
}

// GenerateBanID creates a unique 16-char hex ban correlation ID
func GenerateBanID() string {
	b := make([]byte, 8)
	if _, err := rand.Read(b); err != nil {
		// Fallback: use timestamp-based ID if crypto/rand fails
		return fmt.Sprintf("%016x", time.Now().UnixNano())
	}
	return hex.EncodeToString(b)
}

// sanitizeReason removes pipe characters from reason to preserve log format
func sanitizeReason(reason string) string {
	// Replace pipes with dashes to preserve field separation
	result := ""
	for _, c := range reason {
		if c == '|' {
			result += "-"
		} else if c == '\n' || c == '\r' {
			result += " "
		} else {
			result += string(c)
		}
	}
	return result
}
