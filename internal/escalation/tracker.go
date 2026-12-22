// =============================================================================
// NFTBan v1.0 - Persistent Offender Tracker
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="tracker"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Tracks persistent offenders from ban log entries"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package escalation

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/itcmsgr/nftban/internal/banlog"
	"github.com/itcmsgr/nftban/internal/persistence"
)

// BanEntry represents a ban logged in bans.log (v1.0: removed fail2ban prefix)
type BanEntry struct {
	Timestamp time.Time
	IP        string
	Jail      string // BLC-1 SOURCE field
	Reason    string
	Status    string // BLC-1 STATUS field (BANNED/UNBANNED/RESYNC)
	BanID     string // BLC-1 BAN_ID field ("" for rows written by LogTempBan)
	Timeout   int    // BLC-1 TIMEOUT field in seconds (0 = permanent or not recorded)
}

// escalationEchoReasonPrefix marks the rows LogTempBan wrote for the escalation paths
// before v1.236: reason "temp ban from <source>" with no BAN_ID. Each echoed a ban
// whose own BANNED row was already in the log (BUG-ESCALATION-TEMP-BAN-WRITES-TWO-BANNED-ROWS).
const escalationEchoReasonPrefix = "temp ban from "

// escalationPromotionSource is the bans.log SOURCE of the row nftband writes when it
// promotes a repeat offender to a permanent ban (cmd/nftband checkAndEscalate).
const escalationPromotionSource = "persistent"

// isEscalationEcho reports a pre-v1.236 echo row, which is not a ban of its own.
func isEscalationEcho(e *BanEntry) bool {
	return e.BanID == "" && strings.HasPrefix(e.Reason, escalationEchoReasonPrefix)
}

// LogTempBan logs a temporary ban to the tracking file for escalation tracking.
//
// V127 UX-3 item 2.4 (A1 facade convergence):
// Pre-V127 this function wrote a SPACE-DELIMITED legacy format
// ("2025-11-27T10:00:00Z 1.2.3.4 nftban-sshd SSH brute force") to logPath.
// Callers passed cfg.BanLog (= /var/log/nftban/bans.log), which is the SAME
// file internal/banlog/banlog.go::writeEntryFull writes in BLC-1 pipe format
// to — producing interleaved mixed-format rows that broke nftban stats recent
// (audit item 2.4).
//
// LogTempBan is RETAINED as a backward-compatibility facade so existing
// call sites (cmd/nftban-core/cmd_ban.go, cmd/nftband/daemon_handlers_ban.go,
// and any future callers) keep their unchanged signature, but the body now
// delegates to banlog.LogBanFull so bans.log has ONE writer path and ONE
// canonical 10-field BLC-1 pipe format.
//
// Any future caller of LogTempBan automatically gets BLC-1 — the legacy
// space-delimited format CANNOT reappear unless this function is rewritten
// or a new direct-write code path is added (regression test guards against
// that). For new code, prefer calling banlog.LogBanFull directly with an
// explicit BanClass; reach for LogTempBan only when wrapping an existing
// jail/reason-pair shape from legacy escalation callers.
//
// The logPath parameter is preserved in the signature for backward
// compatibility but is NOT used — banlog routes to the canonical path via
// nftbanconf.MustLoadPaths(). If a legacy caller passes a non-canonical
// path, the entry STILL lands in /var/log/nftban/bans.log (intentional —
// the convergence is the whole point).
//
// (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-3 item 2.4)
//
// ⛔ v1.236: NO escalation path may call this. Both former callers wrote a SECOND
// BANNED row for a ban that already had one, which halved the persistent-offender
// threshold (BUG-ESCALATION-TEMP-BAN-WRITES-TWO-BANNED-ROWS); CountRecentBans now
// skips such rows. A ban is logged once, by the code that applied it.
func LogTempBan(logPath, ip, jail, reason string) error {
	_ = logPath // intentionally unused; banlog.LogBanFull routes to canonical path
	// Map jail -> banlog source via banlog.normalizeSource (called inside
	// writeEntryFull). "jail" was the fail2ban-era field name; for modern
	// callers it carries the source string (login/portscan/ddos/etc.) directly.
	// The escalation-relevant temp-ban shape: country unknown (caller doesn't
	// have it; banlog defaults to "UNK"), banID empty (LogTempBan callers
	// don't generate a correlation ID), timeoutSec=0 (we don't know the TTL
	// at this layer; the kernel set TTL is the source of truth), class=temp
	// (this function exists specifically for temp bans by name).
	return banlog.LogBanFull(ip, jail, "", reason, "", 0, banlog.ClassTemp)
}

// CountRecentBans counts how many times an IP was banned in the given period.
//
// v1.240 rotation (owner GO 2026-12-06): the period is read across log rotation. It read
// only logPath, so a rotation inside the period (weekly, or at 10M) reset the count and an
// offender over the threshold was not escalated. Now: the live log plus every rotated copy
// (bans.log.N / bans.log-YYYYMMDD, plain or .gz) whose mtime can hold the period, each event
// once (mergeMax: an identical line in two files is one event). The same history gives the
// same count, and so the same permanent-ban decision, before and after a rotation.
// A rotated copy that cannot be read is skipped (before v1.240 none was read); an error on
// the live log is returned as before.
func CountRecentBans(logPath, ip string, period time.Duration) (int, error) {
	cutoff := time.Now().Add(-period)

	// Count only BANNED events for this IP after the cutoff time.
	// (BLC-1 also logs UNBANNED/RESYNC rows for the same IP — those are
	// not bans and must not inflate the repeat-offender count.)
	// v1.236: pre-v1.236 escalation echo rows are skipped too, so history written
	// before the upgrade does not keep the threshold halved for one period.
	keep := func(line string) bool {
		if !strings.Contains(line, ip) {
			return false
		}
		entry, err := parseBanEntry(line)
		if err != nil {
			return false // Skip malformed lines
		}
		// v1.240: the promotion row itself (source "persistent", written by nftband when it
		// escalates) is the result of the count, not a detector ban, so it is not counted.
		// v1.240 mail-auth cap (owner GO 2026-12-08): a mail-auth ban (LoginMon, mail service)
		// and the mail-auth 24 h ban are not counted here. They have their own count
		// (MailAuthBanHistory) and never feed the permanent escalation, so 19 mail-auth bans
		// + 1 SSH ban in the period are 1 ban for this counter, not 20.
		return entry.IP == ip && entry.Status == banlog.StatusBanned && entry.Timestamp.After(cutoff) &&
			!isEscalationEcho(entry) && entry.Jail != escalationPromotionSource &&
			!IsMailAuthBan(entry.Jail, entry.Reason)
	}

	events, err := windowEvents(logPath, cutoff, keep)
	if err != nil {
		return 0, err
	}
	count := 0
	for _, n := range events {
		count += n
	}
	return count, nil
}

// windowEvents returns, per identical line, how many times it occurs in the live log and
// the rotated copies that can hold an event at or after cutoff, among the lines keep
// accepts (dedup rule: mergeMax). A rotated copy that cannot be read is skipped; an error
// on the live log is returned.
func windowEvents(logPath string, cutoff time.Time, keep func(string) bool) (map[string]int, error) {
	events := map[string]int{}
	for _, p := range windowBanLogs(logPath, cutoff) {
		r, closeFn, err := openBanLog(p)
		if err != nil {
			continue
		}
		counts, err := countMatchingLines(r, keep)
		closeFn()
		if err != nil {
			continue
		}
		mergeMax(events, counts)
	}

	f, err := os.Open(filepath.Clean(logPath)) // #nosec G304 -- configured bans.log path (cfg.BanLog)
	if err != nil {
		if !os.IsNotExist(err) {
			return nil, fmt.Errorf("failed to open ban log: %w", err)
		}
		// Log doesn't exist (yet, or between rename and create): the rotated copies count.
	} else {
		counts, err := countMatchingLines(f, keep)
		_ = f.Close()
		if err != nil {
			return nil, fmt.Errorf("failed to read ban log: %w", err)
		}
		mergeMax(events, counts)
	}
	return events, nil
}

// parseBanEntry parses a canonical BLC-1 bans.log line into a BanEntry.
//
// D-UXV-16 fix: bans.log is written by internal/banlog in BLC-1 pipe format
// (DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS), where DATE
// is "2006-01-02", TIME is "15:04:05", both in local time (see banlog
// writeEntryFull). The pre-fix parser used strings.Fields + RFC3339 — the
// long-dead space-delimited format — so it failed on EVERY BLC-1 row, making
// CountRecentBans return 0 for every IP and silently disabling repeat-offender
// escalation. BLC-1 is now canonical; the legacy space format is not parsed.
func parseBanEntry(line string) (*BanEntry, error) {
	fields := strings.Split(line, "|")
	if len(fields) < 6 {
		return nil, fmt.Errorf("not a BLC-1 bans.log line: %q", line)
	}

	timestamp, err := time.ParseInLocation("2006-01-02 15:04:05", fields[0]+" "+fields[1], time.Local)
	if err != nil {
		return nil, fmt.Errorf("invalid BLC-1 timestamp %q %q: %w", fields[0], fields[1], err)
	}

	reason, banID, timeout := "", "", 0
	if len(fields) > 6 {
		reason = fields[6]
	}
	if len(fields) > 7 {
		banID = fields[7]
	}
	if len(fields) > 8 {
		if n, err := strconv.Atoi(fields[8]); err == nil && n > 0 {
			timeout = n
		}
	}

	return &BanEntry{
		Timestamp: timestamp,
		IP:        fields[3],
		Jail:      fields[2],
		Reason:    reason,
		Status:    fields[5],
		BanID:     banID,
		Timeout:   timeout,
	}, nil
}

// AddToPersistentOffenders adds an IP to the persistent offenders config file.
//
// D-UXV-17 fix: this used an UNLOCKED O_APPEND write that raced the persistence
// package's flock+temp+rename writer on the SAME file
// (blacklist.d/30-persistent-offenders.conf) — a concurrent rename could clobber
// the appended line, and the two paths emitted different comment formats. It now
// delegates to persistence.PersistBan, the single canonical writer (stable-lock
// flock + atomic temp+rename + IP dedup + normalized "IP  # reason" format), so
// there is exactly ONE writer path for that file.
//
// v1.240: created reports whether the IP was newly added (false = already a persistent
// offender), so the caller writes the promotion's bans.log row once, not on every re-escalation.
func AddToPersistentOffenders(confPath, ip, reason string) (created bool, err error) {
	// confPath is <configDir>/blacklist.d/<file>; PersistBan takes the config
	// root and derives blacklist.d/30-persistent-offenders.conf for source
	// "persistent" (see persistence fileMapping).
	configDir := filepath.Dir(filepath.Dir(confPath))
	res, _, err := persistence.PersistBan(configDir, ip, reason, "persistent")
	if err != nil {
		return false, fmt.Errorf("failed to persist offender %s: %w", ip, err)
	}
	return res == persistence.Created, nil
}

// LogPersistentOffender logs to persistent-offenders.log
func LogPersistentOffender(logPath, ip, jail string, banCount int) error {
	// v1.241 FS-NOFOLLOW (D13 A; trust boundary: fhs-spec /var/log/nftban note): the service account
	// owns the log directory, so the strict safety.SafeOpenFile would refuse it. A link at the name
	// is refused and a FIFO never blocks the daemon. No NFTBan code reads this file.
	f, err := os.OpenFile(filepath.Clean(logPath), os.O_APPEND|os.O_CREATE|os.O_WRONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0644) // #nosec G304 -- configured path (cfg.OffendersLog)
	if err != nil {
		return fmt.Errorf("failed to open offenders log: %w", err)
	}
	defer f.Close()
	if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() {
		return fmt.Errorf("offenders log %s is not a regular file", logPath)
	}

	timestamp := time.Now().Format(time.RFC3339)
	logLine := fmt.Sprintf("%s %s %s %d bans - escalated to permanent\n",
		timestamp, ip, jail, banCount)

	if _, err := f.WriteString(logLine); err != nil {
		return fmt.Errorf("failed to write to offenders log: %w", err)
	}

	return nil
}
