// =============================================================================
// NFTBan v1.0 - nftband Daemon - Ban/unban request handlers with whitelist and escalation
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftband"
// meta:type="cmd"
// meta:version="1.41.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Ban/unban request handlers with whitelist and escalation"
//
// meta:inventory.files="/usr/lib/nftban/bin/nftband"
// meta:inventory.binaries="nftband"
// meta:inventory.env_vars="NFTBAN_CONFIG_DIR, NFTBAN_LOG_DIR"
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units="nftband.service, nftband.socket"
// meta:inventory.network="9580/tcp (HTTP API), /run/nftban/nftband.sock (Unix)"
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"fmt"
	"log"
	"math"
	"net"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/analytics"
	"github.com/itcmsgr/nftban/internal/banlog"
	"github.com/itcmsgr/nftban/internal/bansource"
	"github.com/itcmsgr/nftban/internal/escalation"
	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/geoip"
	"github.com/itcmsgr/nftban/internal/metrics"
	"github.com/itcmsgr/nftban/internal/nftbackend"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/persistence"
	"github.com/itcmsgr/nftban/internal/ruleset"
	"github.com/itcmsgr/nftban/internal/whitelist"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

// isWhitelisted checks if an IP is in the whitelist.
// Returns true if the IP should NOT be banned.
//
// V119: CIDR-aware via whitelist.IsIPInWhitelistFile — an IP inside a
// whitelisted CIDR (e.g. "1.2.3.5" against stored "1.2.3.0/27") is now
// correctly protected from being banned. Closes the daemon-side half of
// D-MANUAL-CIDR-LOAD-GAP per V116 §4 file 8.
func (d *Daemon) isWhitelisted(ip string) bool {
	if d.configDir == "" {
		return false
	}
	ipv4Set, ipv6Set, err := whitelist.LoadAllWhitelistsTyped(d.configDir)
	if err != nil {
		log.Printf("[WHITELIST] Warning: failed to load whitelists: %v", err)
		return false
	}
	if strings.Contains(ip, ":") {
		return whitelist.IsIPInWhitelistFile(ip, ipv6Set)
	}
	return whitelist.IsIPInWhitelistFile(ip, ipv4Set)
}

// recordPromotionBan counts one successful promotion to permanent in nftban_bans_total.
func recordPromotionBan(ip string) {
	family := "ipv4"
	if strings.Contains(ip, ":") {
		family = "ipv6"
	}
	metrics.RecordBanWithIP(escalationPromotionSource, family, ip)
}

// eventBanClass is the bans.log class of a module (EventBan) ban. v1.240 (srv4 review, phase E):
// every timeout > 900 s used to be labelled "escalated", so a first PortScan (7200 s) or BotScan
// (86400 s) ban read as an escalation. "escalated" now means the producer says so: LoginMon sends
// is_new=false when the ban comes from its repeat-offender ladder. Any other timed ban is temp.
func eventBanClass(timeout int, data map[string]any) string {
	if timeout == 0 {
		return banlog.ClassPermanent
	}
	if isNew, ok := data["is_new"].(bool); ok && !isNew {
		return banlog.ClassEscalated
	}
	return banlog.ClassTemp
}

// ipcBanClass is the bans.log class of an IPC ban. The IPC request carries no escalation marker,
// so a timed non-manual ban is temp whatever its length (v1.240, same cause as eventBanClass).
func ipcBanClass(classSource string, permanent bool, timeout int) string {
	switch {
	case classSource == banlog.SourceManual:
		return banlog.ClassManual
	case permanent || timeout == 0:
		return banlog.ClassPermanent
	default:
		return banlog.ClassTemp
	}
}

// backendBan applies a ban in the kernel and banLogWriter writes its bans.log row, for the IPC
// ban handler and the escalation promotion alike. Package variables only so tests can observe
// them; production never reassigns them.
var (
	backendBan = func(d *Daemon, req nftbackend.BanRequest) (*nftbackend.BanResult, error) {
		return d.backend.Ban(d.ctx, req)
	}
	banLogWriter = banlog.LogBanFull
)

// checkAndEscalate checks if a temp-banned IP has exceeded the persistent
// offender threshold and should be escalated to a permanent ban.
// Called asynchronously after each temp ban from EventBan handler.
// Reads thresholds from conf.d/persistent.conf (per-filter or global defaults).
// Uses banMutex to prevent race conditions during concurrent escalation.
//
// v1.240 mail-auth cap (owner GO 2026-12-08): reason is the ban's reason. A mail-auth ban
// (escalation.IsMailAuthBan: LoginMon, mail service) never goes to the permanent path; it
// has its own rule (escalateMailAuth: 20 distinct mail-auth bans in 24 h → one 24 h ban).
func (d *Daemon) checkAndEscalate(ip, source, reason, country string) {
	// Acquire mutex to prevent race conditions when multiple goroutines
	// attempt to escalate the same IP simultaneously
	banMutex.Lock()
	defer banMutex.Unlock()

	if d.configDir == "" {
		return
	}

	filterName := source
	if filterName == "" {
		filterName = "unknown"
	}

	// Load persistent offender configuration
	cfg, err := escalation.LoadConfig(d.configDir)
	if err != nil {
		log.Printf("[ESCALATE] Failed to load persistent config: %v", err)
		return
	}
	if !cfg.Enabled {
		return
	}

	if logSource, _ := subscriberBanLabel(source, ""); escalation.IsMailAuthBan(logSource, reason) {
		d.escalateMailAuth(cfg, ip, country)
		return
	}

	filterCfg := cfg.GetFilterConfig(filterName)

	// v1.236 BUG-ESCALATION-TEMP-BAN-WRITES-TWO-BANNED-ROWS: the EventBan handler
	// (daemon_init.go) already wrote this ban's BANNED row before calling here. A
	// second row (escalation.LogTempBan) made every module temp ban count twice, so
	// the threshold was effectively halved (lab2: 5 genuine bans escalated at 10).

	// Count recent bans within the configured period (this ban's row included)
	banCount, err := escalation.CountRecentBans(cfg.BanLog, ip, filterCfg.Period)
	if err != nil {
		log.Printf("[ESCALATE] Failed to count bans for %s: %v", ip, err)
		return
	}

	if banCount < filterCfg.Threshold {
		return // Below threshold, no escalation needed
	}

	log.Printf("[ESCALATE] IP %s exceeded threshold (%d/%d bans in %s from %s) - escalating to permanent",
		ip, banCount, filterCfg.Threshold, filterCfg.Period, filterName)

	// Log persistent offender event
	_ = escalation.LogPersistentOffender(cfg.OffendersLog, ip, filterName, banCount)

	promoReason := fmt.Sprintf(">=%d bans in %s from %s", filterCfg.Threshold, filterCfg.Period, filterName)

	// Re-ban as permanent (timeout=0). v1.240 (srv4 review F7): the kernel ban comes FIRST and
	// the blacklist.d file entry only after it was accepted, so a refused promotion (backend
	// error, never-ban exempt) leaves no permanent file entry behind (it used to be written
	// before the ban, so an exempt IP landed in 30-persistent-offenders.conf).
	result, err := backendBan(d, nftbackend.BanRequest{
		IP:      ip,
		Timeout: 0, // permanent
		Reason:  promoReason,
		Source:  "persistent",
		// v1.229.13 LANE-BST: an operator/IPC command produced this ban, so the label
		// is ARBITRARY and must not be pattern-matched. `--source customer-rule` is a
		// manual decision because an operator made it.
		Origin: bansource.OriginOperator,
	})
	if err != nil {
		log.Printf("[ESCALATE] Failed to permanent-ban %s: %v", ip, err)
		return
	}
	if result != nil && result.Exempt {
		log.Printf("[ESCALATE] %s is never-ban exempt: permanent ban refused, nothing recorded", ip)
		return
	}

	// The permanent entry lives in the FILE (blacklist.d/30-persistent-offenders.conf, through
	// the single persistence writer), which the full sync reloads into blacklist_manual_* after
	// a reboot. If it cannot be written, no bans.log row is written either; the next
	// re-escalation of this IP retries the file (created=true then) and writes the row.
	newOffender, err := escalation.AddToPersistentOffenders(cfg.OffendersConf, ip, promoReason)
	if err != nil {
		log.Printf("[ESCALATE] Failed to add %s to persistent offenders file: %v (kernel-only until the next escalation retries)", ip, err)
		return
	}

	// v1.240 (srv4 review F7): the promotion is a ban of its own (permanent), so it gets ONE
	// bans.log BANNED row with timeout 0 / class permanent. Without it `nftban search` showed
	// "Banned: unknown" for every escalated IP. Written only after the kernel accepted it, and
	// only for a NEW persistent offender (a re-escalation of a known one writes no second row).
	if newOffender {
		// v1.240 (portal symmetry): the promotion counts once in nftban_bans_total{source=
		// "persistent"}, the same series the IPC handler increments for nftban-core's
		// escalation (source "persistent"). The original timed ban keeps its own count.
		recordPromotionBan(ip)
		if lerr := banLogWriter(ip, escalationPromotionSource, country, promoReason, banlog.GenerateBanID(), 0, banlog.ClassPermanent); lerr != nil {
			log.Printf("[ESCALATE] Warning: failed to write the bans.log record for %s: %v", ip, lerr)
		}
	}

	// Persist to blacklist.d/30-persistent-offenders.conf via persistence package
	_, _, err = persistence.PersistBan(d.configDir, ip, promoReason, "persistent")
	if err == nil {
		// v1.237 (BUG-PERMANENT-BANS-TRACKING-LIST-NOT-FED-BY-MODULE-PERMANENT-BANS): escalation is a real
		// ban event, so it is tracked with its ban-time age (it used to persist without tracking).
		if terr := trackAtBanTime(d.configDir, ip, promoReason, "persistent", false); terr != nil {
			log.Printf("[ESCALATE] Warning: failed to track permanent ban for %s: %v", ip, terr)
		}
	}
	if err != nil {
		log.Printf("[ESCALATE] Failed to persist permanent ban for %s: %v", ip, err)
	}

	// Record analytics
	if st := analytics.StateOrNil(); st != nil {
		st.RecordPersistentOffender(ip, country, filterName, time.Now())
	}

	log.Printf("[ESCALATE] IP %s permanently banned and persisted (source: %s, bans: %d)", ip, filterName, banCount)
}

// escalateMailAuth is the mail-auth repeat-offender rule (v1.240, owner GO 2026-12-08).
// Called by checkAndEscalate under banMutex after a mail-auth temp ban was applied and logged.
//
// When ip has escalation.MailAuthEscalationThreshold (20) DISTINCT mail-auth bans within
// escalation.MailAuthEscalationPeriod (24 h) and no mail-auth 24 h ban is in force, the ban
// is raised to escalation.MailAuthEscalationBan (24 h) with an expiry. Never permanent: no
// blacklist.d entry, no persistent-offenders.log line, no permanent tracking.
//
// SCOPE (unchanged by this rule): the ban uses the same set as the LoginMon ban, which has no
// port match, so the 24 h ban drops ALL traffic from the IP, not only the mail ports. The
// reason says so ("... 24h ban, all ports"), and nftban search prints it.
//
// The IP is already in the set (the temp ban that reached the threshold), so this is the
// same enforcement made longer: one bans.log row (class escalated, timeout 86400) for the
// reason, and nftban_bans_total is not incremented a second time.
func (d *Daemon) escalateMailAuth(cfg *escalation.Config, ip, country string) {
	now := time.Now()
	h, err := escalation.MailAuthBanHistory(cfg.BanLog, ip, escalation.MailAuthEscalationPeriod, now)
	if err != nil {
		log.Printf("[ESCALATE] Failed to count mail-auth bans for %s: %v", ip, err)
		return
	}
	if !escalation.MailAuthShouldEscalate(h, now) {
		return
	}

	timeout := int(escalation.MailAuthEscalationBan / time.Second)
	reason := escalation.MailAuthEscalationReason(h.Distinct)
	log.Printf("[ESCALATE] IP %s reached %d distinct mail-auth bans in %s - %s ban (all ports, expires; mail-auth never escalates to permanent)",
		ip, h.Distinct, escalation.MailAuthEscalationPeriod, escalation.MailAuthEscalationBan)

	result, err := backendBan(d, nftbackend.BanRequest{
		IP:      ip,
		Timeout: timeout,
		Reason:  reason,
		Source:  "loginmon",
		Origin:  bansource.OriginDetector,
	})
	if err != nil {
		log.Printf("[ESCALATE] Failed to apply the mail-auth %s ban to %s: %v", escalation.MailAuthEscalationBan, ip, err)
		return
	}
	if result != nil && result.Exempt {
		log.Printf("[ESCALATE] %s is never-ban exempt: mail-auth %s ban refused, nothing recorded", ip, escalation.MailAuthEscalationBan)
		return
	}
	if lerr := banLogWriter(ip, banlog.SourceLogin, country, reason, banlog.GenerateBanID(), timeout, banlog.ClassEscalated); lerr != nil {
		log.Printf("[ESCALATE] Warning: failed to write the bans.log record for %s: %v", ip, lerr)
	}
	log.Printf("[ESCALATE] IP %s banned for %s (mail-auth repeat offender, all ports, expires)", ip, escalation.MailAuthEscalationBan)
}

// lookupCountry performs GeoIP lookup and returns country code.
// Returns "UNK" if lookup fails.
func lookupCountry(ip string) string {
	country, _ := geoip.LookupIP(ip)
	if country == "" {
		return "UNK"
	}
	return country
}

// timeoutParam reads the lifetime of a ban in seconds; absent or 0 = permanent. v1.242: a value that
// is not a whole number of seconds is an error, it was taken as permanent.
func timeoutParam(params map[string]any) (int, error) {
	v, given := params["timeout"]
	if !given {
		return 0, nil
	}
	t, ok := v.(float64)
	if !ok || t < 0 || t > math.MaxInt32 || t != math.Trunc(t) {
		return 0, fmt.Errorf("invalid timeout %v: want a whole number of seconds; nothing added", v)
	}
	return int(t), nil
}

// handleBanRequest bans an IP
func (d *Daemon) handleBanRequest(params map[string]any) SocketResponse {
	ip, ok := params["ip"].(string)
	if !ok || ip == "" {
		return SocketResponse{Success: false, Error: "missing ip parameter"}
	}

	// SECURITY: Validate IP address before processing
	if net.ParseIP(ip) == nil {
		// Also accept CIDR notation
		if _, _, err := net.ParseCIDR(ip); err != nil {
			return SocketResponse{Success: false, Error: "invalid IP address"}
		}
	}

	// SECURITY: Check whitelist before banning (defense-in-depth)
	if d.isWhitelisted(ip) {
		log.Printf("[BAN] BLOCKED: %s is whitelisted, refusing IPC ban", ip)
		return SocketResponse{
			Success: false,
			Error:   fmt.Sprintf("IP %s is whitelisted, cannot ban", ip),
		}
	}

	// Parse optional parameters
	timeout, err := timeoutParam(params)
	if err != nil {
		return SocketResponse{Success: false, Error: err.Error()}
	}
	reason := ""
	if r, ok := params["reason"].(string); ok {
		reason = r
	}
	source := "cli"
	if s, ok := params["source"].(string); ok {
		source = s
	}

	// Parse permanent ban parameters
	permanent := false
	if p, ok := params["permanent"].(bool); ok {
		permanent = p
	}
	protected := false
	if p, ok := params["protected"].(bool); ok {
		protected = p
	}

	// Perform the ban via AUTHORITATIVE backend
	result, err := backendBan(d, nftbackend.BanRequest{
		IP:      ip,
		Timeout: timeout,
		Reason:  reason,
		Source:  source,
		// v1.229.13 LANE-BST: an operator/IPC command produced this ban, so the label
		// is ARBITRARY and must not be pattern-matched. `--source customer-rule` is a
		// manual decision because an operator made it.
		Origin: bansource.OriginOperator,
	})
	if err != nil {
		return SocketResponse{
			Success: false,
			Error:   err.Error(),
		}
	}

	// v1.236 BUG-REFUSED-EXEMPT-BAN-REPORTED-AS-BANNED: the never-ban guard refused the
	// ban (backend.Ban: Success with Exempt). Nothing was written to a drop set, so it is
	// not counted, not logged as BANNED and not reported as banned: completed, effect
	// "exempt" (pkg/ipc/operation.go). Same shape as the whitelist refusal above.
	if result != nil && result.Exempt {
		log.Printf("[BAN] Exempt (not banned) %s (source=%s): %s", ip, source, result.Message)
		// v1.241 DEF-02: Backend.Ban's message names the refusal class itself (never-ban
		// exempt, non-bannable class, prefix not admitted, or internal interface with the
		// port/route hint). It was prefixed "never-ban exempt" for every class, so an
		// internal-network refusal was reported as a never-ban exemption.
		why := strings.TrimPrefix(result.Message, "not banned: ")
		if why == "" {
			why = "exempt"
		}
		return SocketResponse{
			Success: false,
			Error:   "refused: " + why,
			Data: map[string]any{
				"ip":             ip,
				"status":         "exempt",
				ipc.KeyExecution: string(ipc.ExecCompleted),
				ipc.KeyEffect:    string(ipc.EffectExempt),
			},
		}
	}

	// Record in stats collector
	d.stats.RecordBan()

	// Record Prometheus metric
	family := "ipv4"
	if strings.Contains(ip, ":") {
		family = "ipv6"
	}
	metrics.RecordBanWithIP(source, family, ip)

	// Log ban to bans.log for stats tracking.
	// v1.238: classSource drives the ban class exactly as before; logSource is what bans.log shows
	// (ban_label.go) — a direct BotScan ban keeps class manual but is logged as botscan.
	classSource, logSource := ipcBanLabels(source)
	banSource := classSource
	country := lookupCountry(ip)
	// BLC-1: determine ban class for lifecycle logging
	banClass := ipcBanClass(banSource, permanent, timeout)
	banID := banlog.GenerateBanID()
	_ = banLogWriter(ip, logSource, country, reason, banID, timeout, banClass)

	// Track permanent ban if requested (timeout=0 and permanent flag set)
	if permanent && timeout == 0 {
		// v1.237: tracked at ban time under the shared reason-file lock set (cleanup repair).
		if err := trackAtBanTime(d.configDir, ip, reason, source, protected); err != nil {
			log.Printf("[BAN] Warning: failed to track permanent ban for %s: %v", ip, err)
		}
	}

	// NOTE: Do NOT publish EventBan here - the IPC handler already executed the ban
	// and logged it. The EventBan subscriber is for module-initiated bans only.
	// Publishing EventBan here would cause:
	// 1. Duplicate ban execution (subscriber calls d.backend.Ban again)
	// 2. Duplicate bans.log entries

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"ip":        ip,
			"set":       result.Set,
			"status":    "banned",
			"message":   result.Message,
			"permanent": permanent && timeout == 0,
			"protected": protected,
		},
	}
}

// unbanLogWriter writes the bans.log UNBANNED record (a variable so tests count calls
// without touching the host's bans.log).
var unbanLogWriter = banlog.LogUnbanWithID

// recordUnbanResult records one IPC unban: counters and EXACTLY ONE bans.log UNBANNED line for a
// real removal (removed=true), nothing for an unban that removed nothing.
// v1.239 counted only real removals but still wrote UNBANNED for "was not in the blocklist".
// v1.239.2 (v1.239.1 RC, BUG-BANLOG-MANUAL-UNBAN-LOGGED-TWICE-DAEMON-UTC-CLI-LOCAL): nftband is
// the ONLY writer of the unban record. `nftban unban` (cmd/nftban-core) also wrote one, so every
// manual unban had two UNBANNED lines (Rocky 10.3: identical pair; RHEL 9.9: local + UTC pair).
// Every unban caller (Go CLI, shell nft_ipc_unban, DDoS classic) goes through this handler.
func (d *Daemon) recordUnbanResult(ip string, removed bool) {
	if !removed {
		return
	}
	d.stats.RecordUnban()
	family := "ipv4"
	if strings.Contains(ip, ":") {
		family = "ipv6"
	}
	metrics.RecordUnbanWithIP("manual", family, ip)

	// v1.41.0: correlation ID from the original ban
	banID := ""
	if storedID, ok := d.banIDMap.LoadAndDelete(ip); ok {
		if id, ok := storedID.(string); ok {
			banID = id
		}
	}
	if err := unbanLogWriter(ip, banlog.SourceManual, lookupCountry(ip), "", banID); err != nil {
		log.Printf("unban %s applied but bans.log record failed: %v", ip, err)
	}
}

// handleUnbanRequest unbans an IP
func (d *Daemon) handleUnbanRequest(params map[string]any) SocketResponse {
	ip, ok := params["ip"].(string)
	if !ok || ip == "" {
		return SocketResponse{Success: false, Error: "missing ip parameter"}
	}

	// SECURITY: Validate IP address before processing
	if net.ParseIP(ip) == nil {
		// Also accept CIDR notation
		if _, _, err := net.ParseCIDR(ip); err != nil {
			return SocketResponse{Success: false, Error: "invalid IP address"}
		}
	}

	// Perform the unban via AUTHORITATIVE backend
	req, err := unbanRequest(ip)
	if err != nil {
		return SocketResponse{Success: false, Error: err.Error()}
	}
	result, err := d.backend.Unban(d.ctx, req)
	if err != nil {
		return SocketResponse{
			Success: false,
			Error:   err.Error(),
		}
	}

	d.recordUnbanResult(ip, result.Removed)

	// Publish unban event
	d.bus.Publish(eventbus.NewEvent(eventbus.EventUnban, "cli").
		WithIP(ip).
		WithMessage("Manual unban via CLI").
		WithSeverity(eventbus.SeverityInfo))

	data := map[string]any{
		"ip":      ip,
		"set":     result.Set,
		"status":  unbanStatus(result.Removed),
		"message": result.Message,
	}
	if n := len(result.StillCovered); n > 0 { // a CIDR that other bans block in part or as a whole
		data["still_covered"] = result.StillCovered[:min(n, 20)]
		data["still_covered_count"] = n
	}
	return SocketResponse{Success: true, Data: data}
}

// storedBanRanges reads the ranges that the stored bans, the feeds and the country lists need (a
// variable so tests run without the host's configuration).
var storedBanRanges = func(v4 bool) ([]string, error) {
	_, configDir, dataDir, _ := getDaemonPaths()
	eff, err := nftbanconf.LoadEffective()
	if err != nil {
		return nil, err
	}
	return ruleset.StoredBanRanges(ruleset.Options{ConfigDir: configDir, DataDir: dataDir, FeedsMaster: eff.FeedsEnabled}, v4)
}

// unbanRequest builds the backend request. For a CIDR it names the ranges that other bans still
// need (v1.241); when they cannot be read nothing is removed, so no other ban is opened.
func unbanRequest(ip string) (nftbackend.UnbanRequest, error) {
	req := nftbackend.UnbanRequest{IP: ip}
	if !strings.Contains(ip, "/") {
		return req, nil
	}
	keep, err := storedBanRanges(!strings.Contains(ip, ":"))
	if err != nil {
		return req, fmt.Errorf("the other bans inside %s could not be read, nothing was removed from the kernel: %w", ip, err)
	}
	req.Keep = keep
	return req, nil
}

// =============================================================================
// PERMANENT BAN MANAGEMENT IPC HANDLERS
// =============================================================================

// handleProtectBanRequest marks a permanent ban as protected (cannot be evicted)
func (d *Daemon) handleProtectBanRequest(params map[string]any) SocketResponse {
	ip, ok := params["ip"].(string)
	if !ok || ip == "" {
		return SocketResponse{Success: false, Error: "missing ip parameter"}
	}

	// v1.237: under the shared reason-file lock set; works for every durable ban (an untracked one is
	// tracked with an unknown age, never an invented one).
	if err := cleanupProtect(d.configDir, ip, true); err != nil {
		return SocketResponse{
			Success: false,
			Error:   err.Error(),
		}
	}

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"ip":        ip,
			"protected": true,
		},
	}
}

// handleUnprotectBanRequest marks a permanent ban as unprotected (can be evicted)
func (d *Daemon) handleUnprotectBanRequest(params map[string]any) SocketResponse {
	ip, ok := params["ip"].(string)
	if !ok || ip == "" {
		return SocketResponse{Success: false, Error: "missing ip parameter"}
	}

	if err := cleanupProtect(d.configDir, ip, false); err != nil {
		return SocketResponse{
			Success: false,
			Error:   err.Error(),
		}
	}

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"ip":        ip,
			"protected": false,
		},
	}
}

// handleGetEvictableBansRequest returns IPs that can be evicted (old, unprotected)
func (d *Daemon) handleGetEvictableBansRequest(params map[string]any) SocketResponse {
	count := 100 // default
	if c, ok := params["count"].(float64); ok && c > 0 {
		count = int(c)
	}

	// v1.237: the dry-run is the SAME eligibility calculation execute uses (EvaluateCleanup), with every
	// exclusion and its reason.
	decs, st, err := cleanupEvaluate(d.configDir, time.Now())
	if err != nil {
		return SocketResponse{
			Success: false,
			Error:   err.Error(),
		}
	}
	r := cleanupSummarize(decs, st, count)
	d.setPermanentBanMetrics(r)

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"count":    len(r.Selected),
			"ips":      r.Selected,
			"eligible": r.Eligible,
			"excluded": r.Excluded,
			"items":    r.Items,
		},
	}
}

// setPermanentBanMetrics refreshes the permanent-ban gauges from a cleanup evaluation (every run).
func (d *Daemon) setPermanentBanMetrics(r cleanupReport) {
	metrics.SetPermanentBansTotal(r.Tracked)
	metrics.SetPermanentBansProtected(r.Protected)
	metrics.SetPermanentBansEvictable(r.Eligible)
}

// daemonCleanupKernel adapts the backend to cleanupKernel and records the unban metrics.
type daemonCleanupKernel struct{ d *Daemon }

func (k daemonCleanupKernel) Unban(ip string) error {
	req, err := unbanRequest(ip)
	if err != nil {
		return err
	}
	result, err := k.d.backend.Unban(k.d.ctx, req)
	if err != nil {
		return err
	}
	// v1.239: count only a real removal (same rule as the manual unban); "not in the set"
	// (Removed=false) is not an unban and must not move the counters.
	if !result.Removed {
		return nil
	}
	family := "ipv4"
	if strings.Contains(ip, ":") {
		family = "ipv6"
	}
	metrics.RecordUnbanWithIP("eviction", family, ip)
	k.d.stats.RecordUnban()
	return nil
}

// handleEvictOldBansRequest evicts old unprotected bans
func (d *Daemon) handleEvictOldBansRequest(params map[string]any) SocketResponse {
	count := 100 // default
	if c, ok := params["count"].(float64); ok && c > 0 {
		count = int(c)
	}

	// v1.237 cleanup repair: one eligibility calculation; per-IP re-validation, per-reason removal,
	// kernel delete only when no reason remains, and the intent marker for recovery — all under the
	// shared reason-file lock set (cleanupExecute / cleanupRemoveOne).
	r, err := cleanupExecute(d.configDir, time.Now(), count, daemonCleanupKernel{d: d}, cleanupHooks{})
	if err != nil {
		return SocketResponse{
			Success: false,
			Error:   "cleanup evaluation failed: " + err.Error(),
		}
	}
	for _, it := range r.Items {
		log.Printf("[EVICT] %s source=%s result=%s", it.IP, it.Source, it.Result)
	}
	if decs, st, e := cleanupEvaluate(d.configDir, time.Now()); e == nil {
		d.setPermanentBanMetrics(cleanupSummarize(decs, st, 0)) // gauges follow the real result
	}

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"evicted":          r.Removed,
			"requested":        len(r.Selected),
			"finished_pending": r.Finished,
			"failed":           r.Failed,
			"excluded":         r.Excluded,
			"items":            r.Items,
		},
	}
}

// handlePermanentBanStatsRequest returns statistics about permanent bans
func (d *Daemon) handlePermanentBanStatsRequest() SocketResponse {
	// v1.237: stats use the same eligibility calculation as dry-run and execute.
	decs, st, err := cleanupEvaluate(d.configDir, time.Now())
	if err != nil {
		return SocketResponse{
			Success: false,
			Error:   err.Error(),
		}
	}
	r := cleanupSummarize(decs, st, 0)
	d.setPermanentBanMetrics(r)

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"total":     r.Tracked,
			"protected": r.Protected,
			"evictable": r.Eligible,
			"excluded":  r.Excluded,
		},
	}
}

// unbanStatus is the unban answer's status: "unbanned" only when an element was deleted
// (v1.236 F7: "not_banned" was reported as "unbanned").
func unbanStatus(removed bool) string {
	if removed {
		return "unbanned"
	}
	return "not_banned"
}

// reportBanNotApplied tells the module that asked for ban e that it is not in the firewall, so that
// the module asks again at the next detection (v1.242). Nothing is sent when err is nil.
func (d *Daemon) reportBanNotApplied(e eventbus.Event, err error) {
	if err == nil {
		return
	}
	d.bus.Publish(eventbus.NewEvent(eventbus.EventBanFailed, e.Source).
		WithIP(e.IP).
		WithSeverity(eventbus.SeverityWarning).
		WithMessage("ban not applied, the next detection asks for it again: " + err.Error()))
}
