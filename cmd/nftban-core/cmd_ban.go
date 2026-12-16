// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Copyright (c) 2024-2026 Antonios Voulvoulis
//
// meta:name="cmd_ban"
// meta:type="go"
// meta:package="main"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2025-01-01"
// meta:description="Ban IP subcommand with timeout and reason support"
// meta:input="IP address, timeout, reason, source"
// meta:output="nftables ban operation, logging"
// meta:depends="go,nftables"
//
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="cap_net_admin"

package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/itcmsgr/nftban/internal/analytics"
	"github.com/itcmsgr/nftban/internal/banlog"
	"github.com/itcmsgr/nftban/internal/blacklist"
	"github.com/itcmsgr/nftban/internal/escalation"
	"github.com/itcmsgr/nftban/internal/geoip"
	"github.com/itcmsgr/nftban/internal/netutil"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/opqueue"
	"github.com/itcmsgr/nftban/internal/persistence"
	"github.com/itcmsgr/nftban/internal/safety"
	"github.com/itcmsgr/nftban/internal/timeutil"
	"github.com/itcmsgr/nftban/internal/whitelist"
	"github.com/itcmsgr/nftban/pkg/ipc"
	"github.com/itcmsgr/nftban/pkg/version"
)

// getBanConfigDir returns the config directory from passed config
func getBanConfigDir(cfg *nftbanconf.Config) string {
	return cfg.ConfigDir
}

// banIPC is the daemon surface cmdBan uses (a seam for tests).
type banIPC interface {
	banChecker
	Ban(ip string, timeout int, reason, source string) (*ipc.Response, error)
	PersistBan(ip, reason, source string) (*ipc.Response, error)
}

var (
	newBanIPC         = func() banIPC { return ipc.NewClient() }
	banPrivilegeCheck = checkPrivilege
	banGeoLookup      = lookupCountryAndCity
)

func cmdBan(ipStr string, reason string, source string, timeoutSeconds int, cfg *nftbanconf.Config) error {
	// Check for privilege (root OR CAP_NET_ADMIN capability)
	if err := banPrivilegeCheck(); err != nil {
		return err
	}

	fmt.Printf("%s: %s\n", version.BannerWithEmoji("🛡️", "Ban IP"), ipStr)
	fmt.Println(strings.Repeat("=", 70))
	fmt.Println()

	// Validate IP
	fmt.Println("Step 1: Validating IP address...")
	normalizedIP, isIPv4, err := netutil.ValidateAndNormalizeIP(ipStr)
	if err != nil {
		return fmt.Errorf("invalid IP: %w", err)
	}
	ipType := "IPv6"
	if isIPv4 {
		ipType = "IPv4"
	}
	fmt.Printf("  ✅ Valid %s address: %s\n", ipType, normalizedIP)
	fmt.Println()

	// Check if IP is whitelisted (V119: CIDR-aware via IsIPInWhitelistFile)
	fmt.Println("Step 2: Checking whitelist...")
	configDir := getBanConfigDir(cfg)
	whitelistIPv4, whitelistIPv6, err := whitelist.LoadAllWhitelistsTyped(configDir)
	if err != nil {
		return fmt.Errorf("failed to load whitelists: %w", err)
	}

	if isIPv4 {
		if whitelist.IsIPInWhitelistFile(normalizedIP, whitelistIPv4) {
			return fmt.Errorf("IP %s is whitelisted, cannot ban", normalizedIP)
		}
	} else {
		if whitelist.IsIPInWhitelistFile(normalizedIP, whitelistIPv6) {
			return fmt.Errorf("IP %s is whitelisted, cannot ban", normalizedIP)
		}
	}
	fmt.Printf("  ✅ IP is not whitelisted\n")
	fmt.Println()

	// Check if already banned (V119: CIDR-aware via IsIPInBlacklistFile)
	fmt.Println("Step 3: Checking if already banned...")
	blacklistIPv4, blacklistIPv6, err := blacklist.LoadAllBlacklistsTyped(configDir)
	if err != nil {
		return fmt.Errorf("failed to load blacklists: %w", err)
	}

	alreadyBanned := false
	if isIPv4 {
		alreadyBanned = blacklist.IsIPInBlacklistFile(normalizedIP, blacklistIPv4)
	} else {
		alreadyBanned = blacklist.IsIPInBlacklistFile(normalizedIP, blacklistIPv6)
	}

	// Step 4: Check for persistent offender escalation (all temp ban sources)
	fmt.Println("Step 4: Checking persistent offender status...")
	shouldEscalate := false
	filterName := source
	if filterName == "" {
		filterName = "manual"
	}

	if timeoutSeconds > 0 {
		// Check if this IP should escalate to permanent ban
		// Uses per-filter thresholds from conf.d/persistent.conf
		escalate, err := checkPersistentOffender(configDir, normalizedIP, filterName)
		if err != nil {
			fmt.Printf("  ⚠️  Warning: Failed to check persistent offender status: %v\n", err)
		} else if escalate {
			shouldEscalate = true
			fmt.Println()
			fmt.Println("🚨 PERSISTENT OFFENDER DETECTED")
			fmt.Printf("  ⚠️  This IP has exceeded the ban threshold\n")
			fmt.Printf("  🔒 Escalating to PERMANENT ban\n")
			fmt.Println()
			// Override: make it permanent
			timeoutSeconds = 0
		} else {
			fmt.Printf("  ✅ Not a repeat offender\n")
		}
	} else {
		fmt.Printf("  ✅ Permanent ban requested\n")
	}
	fmt.Println()

	// Step 5: Add to appropriate location
	fmt.Println("Step 5: Adding ban...")
	// v1.241 (owner decision, A1 finding): the blacklist.d entry is written only AFTER nftband
	// accepted the ban (Step 6). It was written first, so a ban the daemon refused (class gate,
	// never-ban exempt, whitelist) left a persistent line that every sync re-read.
	persistAfterBan := false
	persistReason, persistSource := "", ""

	if timeoutSeconds > 0 {
		// Temporary ban - add directly to NFT with timeout (no config file)
		fmt.Printf("  ⏱️  Temporary ban: %d seconds (%s)\n", timeoutSeconds, timeutil.FormatDurationSeconds(timeoutSeconds))
		if reason != "" {
			fmt.Printf("  ✅ Reason: %s\n", reason)
		}
		fmt.Println()
	} else {
		// Permanent ban - add to config file via IPC (daemon owns all writes)
		if alreadyBanned {
			fmt.Printf("  ⚠️  IP %s is already banned\n", normalizedIP)
			fmt.Println()
			fmt.Println("Re-syncing to ensure nftables is up to date...")
			// V127 UX-3 item 2.5: emit a STATUS=RESYNC banlog entry so operators
			// can distinguish this idempotent re-push from a real new ban when
			// grep'ing or aggregating bans.log. Pre-V127 this path was silent
			// in the log AND the kernel re-push (Step 6 below) emitted STATUS=
			// BANNED via the daemon, so the log was indistinguishable from a
			// fresh ban — hiding whether the operator-visible "Re-syncing..."
			// message reflected a no-op or a real mutation.
			// (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-3 item 2.5)
			rsSource := source
			if rsSource == "" {
				rsSource = "manual"
			}
			rsReason := reason
			if rsReason == "" {
				rsReason = "idempotent operator re-sync"
			}
			if err := banlog.LogResync(normalizedIP, rsSource, "", rsReason); err != nil {
				// Don't fail the operator command on banlog write error;
				// surface as a non-fatal warning. The actual re-sync still proceeds.
				fmt.Printf("  ⚠️  Note: failed to write RESYNC marker to bans.log: %v\n", err)
			}
		} else {
			// Determine source for file mapping
			banSource := source
			if banSource == "" {
				banSource = "manual"
			}
			banReason := reason

			if shouldEscalate {
				// Use persistent offenders file (overrides source-based file)
				banReason = fmt.Sprintf("persistent offender (%s)", filterName)
				banSource = "persistent"
			}

			// Persisted via IPC after the daemon accepts the ban (Step 6).
			persistAfterBan, persistReason, persistSource = true, banReason, banSource
			fmt.Printf("  ⏳ Permanent ban: saved to %s/blacklist.d once nftband accepts it\n", configDir)
			if banReason != "" {
				fmt.Printf("  ✅ Reason: %s\n", banReason)
			}
			fmt.Println()
		}
	}

	// Step 6: Add to nftables via IPC (daemon is the single nft writer)
	fmt.Println("Step 6: Adding to nftables via IPC...")

	// v1.33.0: Determine target set for display (P0-10)
	banSource := source
	if banSource == "" {
		banSource = "manual"
	}
	targetSet := opqueue.GetTargetSet(banSource, normalizedIP)
	setType := "hash set"
	if strings.Contains(targetSet, "blacklist_ipv4") && !strings.Contains(targetSet, "manual") ||
		strings.Contains(targetSet, "blacklist_ipv6") && !strings.Contains(targetSet, "manual") {
		setType = "interval set"
	}

	// v1.33.0: Set size warning for large interval sets (P1-7)
	if setType == "interval set" {
		if count := getSetCountFromCache(targetSet); count > 100000 {
			fmt.Printf("  ⚠️  Target set %s has %d entries. Ban may take longer on interval sets.\n", targetSet, count)
		}
	}

	ipcClient := newBanIPC()
	startTime := time.Now()

	// v1.33.0: Progress indicator for slow operations (P0-9)
	// Show spinner if ban takes >2s (typically interval set operations on large sets)
	var banResp *ipc.Response
	var banErr error
	var wg sync.WaitGroup
	done := make(chan struct{})

	// v1.240 (srv4 review F7): an escalated ban is the promotion to permanent. The daemon writes its
	// one bans.log row (it is the only writer), so the request carries source "persistent" and the
	// escalation reason: row = persistent / timeout 0 / class permanent, like the daemon's own
	// escalation path (checkAndEscalate).
	ipcBanSource, ipcBanReason := source, reason
	if shouldEscalate {
		ipcBanSource = "persistent"
		ipcBanReason = fmt.Sprintf("persistent offender (%s)", filterName)
	}

	wg.Add(1)
	go func() {
		defer wg.Done()
		banResp, banErr = ipcClient.Ban(normalizedIP, timeoutSeconds, ipcBanReason, ipcBanSource)
		close(done)
	}()

	// Spinner loop — only activate after 2s
	spinnerShown := false
	ticker := time.NewTicker(500 * time.Millisecond)
	spinChars := []rune{'⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'}
	spinIdx := 0

waitLoop:
	for {
		select {
		case <-done:
			break waitLoop
		case <-ticker.C:
			if time.Since(startTime) > 2*time.Second {
				if !spinnerShown {
					fmt.Printf("  %c Banning %s... (large %s, please wait)", spinChars[spinIdx], normalizedIP, setType)
					spinnerShown = true
				} else {
					fmt.Printf("\r  %c Banning %s... (large %s, please wait)", spinChars[spinIdx], normalizedIP, setType)
				}
				spinIdx = (spinIdx + 1) % len(spinChars)
			}
		}
	}
	ticker.Stop()
	wg.Wait()

	if spinnerShown {
		fmt.Print("\r" + strings.Repeat(" ", 80) + "\r") // Clear spinner line
	}

	if banErr != nil {
		return fmt.Errorf("failed to ban via IPC: %w", banErr)
	}
	if !banResp.Success {
		if persistAfterBan {
			fmt.Printf("  ⚠️  Not saved to blacklist.d: nftband refused the ban\n")
		}
		return fmt.Errorf("failed to ban: %s", banResp.Error)
	}
	duration := time.Since(startTime)

	// The daemon accepted the ban: now persist it (the existing writer, via IPC).
	if persistAfterBan {
		resp, err := ipcClient.PersistBan(normalizedIP, persistReason, persistSource)
		if err != nil {
			return fmt.Errorf("%s is in nftables but was not saved to blacklist.d (it will not survive a reload): failed to persist ban via IPC: %w", normalizedIP, err)
		}
		if !resp.Success {
			return fmt.Errorf("%s is in nftables but was not saved to blacklist.d (it will not survive a reload): %s", normalizedIP, resp.Error)
		}
		if data, ok := resp.Data.(map[string]any); ok {
			if filename, ok := data["filename"].(string); ok {
				fmt.Printf("  ✅ Added to %s/blacklist.d/%s\n", configDir, filename)
			}
		}
	}

	// v1.33.0: Human-friendly timing with set type (P0-10)
	durationStr := formatBanDuration(duration)
	if timeoutSeconds > 0 {
		fmt.Printf("  ✅ Added to nftables with %s timeout in %s (%s)\n", timeutil.FormatDurationSeconds(timeoutSeconds), durationStr, setType)
	} else {
		fmt.Printf("  ✅ Added to nftables (permanent) in %s (%s)\n", durationStr, setType)
	}

	// v1.33.0: Post-ban verification — confirm element is in kernel set (P0-8)
	//
	// v1.228.0: membership alone is NOT enforcement. This check answers "is the
	// address in the set"; it cannot answer "is the set applied to traffic". A
	// failure here is now fatal rather than a warning printed above a success
	// banner — see cmd_ban_enforcement.go for why.
	// v1.241 row 1006: a non-root operator cannot read the kernel with nft; membership is then
	// verified through the daemon's read-only `check` IPC method, which also reports the
	// enforcement class computed in the daemon by the same shared decision (verifyBan).
	foundIn, enfClass, enfDetail, verifyErr := verifyBan(ipcClient, normalizedIP, targetSet, isIPv4)
	if verifyErr != nil {
		fmt.Println()
		return reportBanNotEnforced(normalizedIP, targetSet, verifyErr.Error(), banVerificationFailed)
	}
	fmt.Printf("  ✓  Verified: %s is in %s\n", normalizedIP, foundIn)

	// v1.228.0 P0: prove the set is actually enforced before claiming the address
	// is blocked. Requires a rule referencing this exact set, in a chain reachable
	// from a base chain with an active hook, reaching an enforcing verdict.
	if enfClass != banEnforced {
		fmt.Println()
		return reportBanNotEnforced(normalizedIP, targetSet, enfDetail, enfClass)
	}
	fmt.Printf("  ✓  Enforced: %s\n", enfDetail)
	fmt.Println()

	// ════════════════════════════════════════════════════════════
	// Step 7: Record analytics and central ban log
	// ════════════════════════════════════════════════════════════
	fmt.Println("Step 7: Recording analytics...")
	country, city := banGeoLookup(normalizedIP)

	// Record to analytics (JSON files for dashboard)
	if st := analytics.StateOrNil(); st != nil {
		st.RecordBan(normalizedIP, country, city, source, reason, time.Now())
		fmt.Printf("  ✅ Analytics recorded: %s (%s)\n", country, city)
	} else {
		fmt.Printf("  ⚠️  Analytics not available\n")
	}

	// NOTE: bans.log is written by the daemon (nftband) via IPC handler
	// Do NOT log here to avoid duplicate entries
	fmt.Printf("  ✅ Ban logged to %s/bans.log (via daemon)\n", cfg.LogDir)
	fmt.Println()

	// Success!
	fmt.Println(strings.Repeat("=", 70))
	fmt.Printf("✅ IP %s has been BANNED!\n", normalizedIP)
	fmt.Println()
	// Show total ban count
	totalBans := len(blacklistIPv4) + len(blacklistIPv6)
	if !alreadyBanned {
		totalBans++ // Count the one we just added
	}

	// V127 UX-3 item 2.6: source/set/total breakdown footer.
	// Pre-V127 the footer was a single inline line: "The IP is now blocked by
	// the firewall. (Total bans: %d)" — operators could not tell from the
	// output which named set the entry landed in, or what the per-set count
	// was, or whether this was a resync vs new entry. The audit (§2.6) flagged
	// this as a Persona B scriptability blocker. The new footer breaks out
	// Source, Set, and Total into individual labeled lines that grep/awk
	// pipelines can parse field-by-field.
	// (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-3 item 2.6)
	footerSource := source
	if footerSource == "" {
		footerSource = "manual"
	}
	footerEventType := "new ban"
	if alreadyBanned {
		footerEventType = "resync (idempotent; no new entry)"
	}
	fmt.Println("Ban summary:")
	fmt.Printf("  Source:        %s\n", footerSource)
	fmt.Printf("  Set:           %s (%s)\n", targetSet, setType)
	fmt.Printf("  Event type:    %s\n", footerEventType)
	fmt.Printf("  Total bans:    %d (across all blacklist sets)\n", totalBans)
	fmt.Println()
	// v1.228.0: reachable only when evaluateBanEnforcement returned banEnforced —
	// this sentence is now a verified statement about the kernel, not an assumption.
	fmt.Println("The IP is now blocked by the firewall (enforcement verified).")
	if !alreadyBanned && timeoutSeconds == 0 {
		// Show correct file based on source
		savedFile := "99-manual.conf"
		switch source {
		case "login":
			savedFile = "login-auto.conf"
		case "portscan":
			savedFile = "portscan-auto.conf"
		case "ddos":
			savedFile = "ddos-auto.conf"
		}
		if shouldEscalate {
			savedFile = "30-persistent-offenders.conf"
		}
		fmt.Printf("Entry saved to: /etc/nftban/blacklist.d/%s\n", savedFile)
	}
	fmt.Println()

	return nil
}

// lookupCountryAndCity performs GeoIP lookup for an IP address.
// Returns country code and city name, or "UNK"/"Unknown" if lookup fails.
func lookupCountryAndCity(ip string) (string, string) {
	country, city := geoip.LookupIP(ip)

	// Use defaults if lookup failed
	if country == "" {
		country = "UNK"
	}
	if city == "" {
		city = "Unknown"
	}

	return country, city
}

// checkPersistentOffender checks if an IP should be escalated to permanent ban.
// Uses per-filter thresholds from conf.d/persistent.conf (falls back to global defaults).
// Returns true if ban count within the configured period exceeds the threshold.
func checkPersistentOffender(configDir, ip, filterName string) (bool, error) {
	// Load configuration
	cfg, err := escalation.LoadConfig(configDir)
	if err != nil {
		return false, fmt.Errorf("failed to load persistent offender config: %w", err)
	}

	if !cfg.Enabled {
		return false, nil // Feature disabled
	}

	// Get filter-specific configuration (or global defaults)
	filterCfg := cfg.GetFilterConfig(filterName)

	// Count recent bans for this IP within the configured period, plus THIS ban.
	//
	// v1.236 BUG-ESCALATION-TEMP-BAN-WRITES-TWO-BANNED-ROWS: this used to write an
	// extra BANNED row here (escalation.LogTempBan) before the daemon's ban handler
	// wrote the real one, so every temp ban counted twice and the threshold was
	// effectively halved (measured on lab2: escalation after 5 genuine bans at
	// threshold 10). The daemon writes the ONE row for this ban; it is not in the
	// log yet, so it is added to the count here.
	banCount, err := escalation.CountRecentBans(cfg.BanLog, ip, filterCfg.Period)
	if err != nil {
		return false, fmt.Errorf("failed to count bans: %w", err)
	}
	banCount++

	// Check if threshold exceeded
	if banCount >= filterCfg.Threshold {
		// Log persistent offender
		if err := escalation.LogPersistentOffender(cfg.OffendersLog, ip, filterName, banCount); err != nil {
			// Log error but don't fail the ban
			fmt.Printf("  ⚠️  Warning: Failed to log persistent offender: %v\n", err)
		}

		// Add to persistent offenders file
		reason := fmt.Sprintf(">=%d bans in %s from %s", filterCfg.Threshold, filterCfg.Period, filterName)
		if _, err := escalation.AddToPersistentOffenders(cfg.OffendersConf, ip, reason); err != nil {
			return false, fmt.Errorf("failed to add to persistent offenders: %w", err)
		}
		// v1.237 (BUG-PERMANENT-BANS-TRACKING-LIST-NOT-FED-BY-MODULE-PERMANENT-BANS): this escalation is
		// the ban event, so it is tracked with its ban-time age under the shared reason-file lock set
		// (same as the daemon's escalation path). Non-fatal: the durable ban is already written.
		confDir := filepath.Dir(filepath.Dir(cfg.OffendersConf))
		if err := persistence.WithAllReasonLocks(confDir, func() error {
			return safety.TrackPermanentBan(ip, reason, "persistent", false)
		}); err != nil {
			fmt.Printf("  ⚠️  Warning: persistent offender %s persisted but not tracked: %v\n", ip, err)
		}

		return true, nil
	}

	return false, nil
}

// verifyBanInKernel confirms that an IP is present in the specified nft set.
// Uses "nft get element" which returns exit 0 if found, non-zero if not.
func verifyBanInKernel(ip, setName string, isIPv4 bool) error {
	family := "ip"
	if !isIPv4 {
		family = "ip6"
	}
	// Validate setName contains only safe characters (alphanumeric + underscore)
	for _, c := range setName {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
			return fmt.Errorf("invalid set name: %s", setName)
		}
	}
	// ip is already validated by net.ParseIP upstream in the ban flow
	// nft get element ip nftban blacklist_manual_ipv4 { 1.2.3.4 }
	args := []string{"get", "element", family, "nftban", setName, "{ " + ip + " }"}
	cmd := exec.Command("nft", args...) //#nosec G204 -- args validated above
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s not found in %s (kernel verification failed)", ip, setName)
	}
	return nil
}

// getSetCountFromCache reads the daemon's set count cache file to get element count.
// Returns 0 if cache is unavailable (non-blocking, best-effort).
func getSetCountFromCache(setName string) int {
	data, err := os.ReadFile("/run/nftban/set_counts.json")
	if err != nil {
		return 0
	}
	var cache map[string]json.RawMessage
	if err := json.Unmarshal(data, &cache); err != nil {
		return 0
	}
	setsData, ok := cache["sets"]
	if !ok {
		return 0
	}
	var sets map[string]map[string]any
	if err := json.Unmarshal(setsData, &sets); err != nil {
		return 0
	}
	if setInfo, ok := sets[setName]; ok {
		if count, ok := setInfo["count"].(float64); ok {
			return int(count)
		}
	}
	return 0
}

// formatBanDuration returns a human-friendly duration string.
func formatBanDuration(d time.Duration) string {
	switch {
	case d < time.Millisecond:
		return fmt.Sprintf("%dµs", d.Microseconds())
	case d < time.Second:
		return fmt.Sprintf("%dms", d.Milliseconds())
	case d < time.Minute:
		return fmt.Sprintf("%.1fs", d.Seconds())
	default:
		return fmt.Sprintf("%.0fs", d.Seconds())
	}
}
