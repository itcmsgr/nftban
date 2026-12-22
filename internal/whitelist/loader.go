// =============================================================================
// NFTBan - Whitelist Loader
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loader"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2025-10-26"
// meta:description="Loads and manages IP whitelist entries from config files"
// meta:input="Whitelist configuration files"
// meta:output="IPv4 and IPv6 address sets"
// meta:depends="github.com/itcmsgr/nftban/internal/feeds,github.com/itcmsgr/nftban/internal/netutil"
// meta:inventory.files="/etc/nftban/whitelist.conf,/etc/nftban/whitelist.d/*.conf"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package whitelist

import (
	"errors"
	"fmt"
	"io/fs"
	"log"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/feeds"
	"github.com/itcmsgr/nftban/internal/util"
)

// WhitelistEntry is the typed loader output preserving IsCIDR semantics so
// the daemon pre-ban guard can detect IP-in-CIDR membership instead of the
// pre-V119 exact-key map[ip] match. Mirror of blacklist.BlacklistEntry —
// closes the symmetric whitelist half of D-MANUAL-CIDR-LOAD-GAP per
// V116_CAND3_MANUAL_CIDR_DESIGN_FIX_SCOPE.md §3.
type WhitelistEntry struct {
	Value  string // exact normalized form as written: "1.2.3.4" or "1.2.3.0/27"
	IsCIDR bool   // true if Value contains "/"
	// ExpiresAt carries the absolute RFC3339 timestamp from an inline
	// `# EXPIRES_AT=<ts>` marker (V120 session-whitelist convention). Zero
	// value = non-expiring (durable/trust entry) → permanent in the kernel.
	// A future timestamp = the element must carry a kernel timeout anchored
	// to this absolute instant, so a daemon FullSync/rebuild REFRESHES the
	// remaining TTL instead of clobbering the entry to permanent (CLI-BUG-2,
	// v1.168). Past timestamps are skipped at load and never reach here.
	ExpiresAt time.Time
	// OwnershipOnly (v1.238.2, SEC-WHITELIST-SELF-ADDRESSES-INCLUDE-DOCKER-BRIDGE-AND-LINK-LOCAL-
	// INPUT-ACCEPT): every occurrence of this address was recorded by NFTBan only because the host
	// owns it (see ownershipOnlyLine). It keeps self-ban protection — every guard reads this full
	// map — but grants NO kernel whitelist accept. One trusted occurrence anywhere (operator entry,
	// session, localhost, whitelistme) clears it and supplies the entry's ExpiresAt. The zero value
	// is today's behaviour: an entry built anywhere else stays an accept.
	OwnershipOnly bool
}

// ownershipComments are the comments NFTBan writes when it records an address because the host owns
// it. Unchanged since v1.0.0-beta (214ef759): nftban_system_ip.sh (interface, public IPv4/IPv6) and
// maintenance.sh (file re-creation). The shell twin is nftban_whitelist_line_is_ownership_only
// (cli/lib/nftban/lib/nft_ipc.sh); both MUST classify the same lines.
var ownershipComments = []string{
	"Server interface (auto-detected)",
	"Server public IPv4 (auto-detected)",
	"Server public IPv6 (auto-detected)",
	"Server IPv4 (auto-detected)",
	"Server IPv6 (auto-detected)",
}

// seedInterfaceComment is the exact comment the source-install seed writes into 99-manual.conf
// for an interface address (internal/installer/safety/whitelist.go: "%s   # %s" with
// "Interface <if> IP (auto-detected)"). v1.241 (owner GO 2026-12-20, IPv6 spoof RC1 blocker):
// such a line was written only because the host owns the address; as a trusted entry a
// WAN-side packet spoofing it (the host's IPv6 or a Docker bridge's IPv6 gateway; the kernel
// drops a local IPv4 source itself) was accepted on INPUT before every ban, limit and port rule.
// Only this exact comment: any other 99-manual.conf line (operator, none, edited) stays trusted.
var seedInterfaceComment = regexp.MustCompile(`^#[ \t]*Interface [^\s#]{1,15} IP \(auto-detected\)[ \t]*$`)

// ownershipOnlyLine reports whether a whitelist line was written by NFTBan only because the host owns
// the address. base is the file name, prev the line before it.
//   - 00-system-ip.conf holds only the default-route source address (_nftban_auto_whitelist_system_ip);
//   - 00-system.conf: an ownership comment, or a bare line right after maintenance's
//     "# Auto-added by maintenance:" / "# Auto-added IPv6 by maintenance:" (public address changed);
//   - 99-manual.conf: only a line whose comment is exactly the source-install seed's
//     "# Interface <if> IP (auto-detected)" (v1.241); every operator line stays trusted;
//   - everything else is trusted, including a bare 00-system.conf line of unknown origin: nothing is
//     taken away on a guess.
func ownershipOnlyLine(base, line, prev string) bool {
	switch base {
	case "00-system-ip.conf":
		return true
	case "99-manual.conf":
		i := strings.Index(line, "#")
		return i >= 0 && seedInterfaceComment.MatchString(strings.TrimRight(line[i:], "\r"))
	case "00-system.conf":
	default:
		return false
	}
	i := strings.Index(line, "#")
	if i < 0 {
		p := strings.TrimSpace(prev)
		return strings.HasPrefix(p, "# Auto-added by maintenance:") ||
			strings.HasPrefix(p, "# Auto-added IPv6 by maintenance:")
	}
	c := line[i:]
	for _, m := range ownershipComments {
		if strings.Contains(c, m) {
			return true
		}
	}
	return false
}

// LoadAllWhitelists loads IPs from all whitelist sources and returns two
// map[string]bool sets for backward compatibility with pre-V119 callers
// (notably cmd/nftban-core/profile_sync.go which iterates keys for pprof
// diff profiling and does not perform membership tests).
//
// New consumers needing CIDR semantics should call LoadAllWhitelistsTyped
// + IsIPInWhitelistFile instead.
//
// V119: thin wrapper around LoadAllWhitelistsTyped (single scanning/parsing
// path, two return shapes) per the dual-API pattern in
// V119_MANUAL_CIDR_PREFLIGHT_PROFILE_SYNC_AUDIT.md §5.
func LoadAllWhitelists(configDir string) (map[string]bool, map[string]bool, error) {
	ipv4Typed, ipv6Typed, err := LoadAllWhitelistsTyped(configDir)
	if err != nil {
		return nil, nil, err
	}
	ipv4Map := make(map[string]bool, len(ipv4Typed))
	for k := range ipv4Typed {
		ipv4Map[k] = true
	}
	ipv6Map := make(map[string]bool, len(ipv6Typed))
	for k := range ipv6Typed {
		ipv6Map[k] = true
	}
	return ipv4Map, ipv6Map, nil
}

// LoadAllWhitelistsTyped loads IPs from all whitelist sources and returns
// map[string]WhitelistEntry preserving IsCIDR semantics. Use in tandem
// with IsIPInWhitelistFile for CIDR-aware membership checks.
//
// V119 A1: closes whitelist half of D-MANUAL-CIDR-LOAD-GAP. Callers in
// V116 §4 allowlist (cmd_check.go, cmd_ban.go, daemon_handlers_ban.go)
// use this typed loader; profile_sync.go remains on legacy LoadAllWhitelists.
// v1.228.10 PR-3 (audit finding A3) — OBSERVATION FAILURE IS NOT AN EMPTY WHITELIST.
//
// This loader produces DESIRED STATE. FullSync treats its output as authoritative and
// deletes every kernel whitelist element absent from it, so a read failure that returns
// success-with-empty removes the operator's whitelist from the kernel — an admin-lockout
// enabler, because the input chain drops blacklisted sources BEFORE the established-state
// accept, so a lost whitelist entry kills a live session and not merely new connections.
//
// Three states are now distinguished, and only the first may yield an empty result:
//
//	whitelist.d legitimately absent    -> empty desired state, no error (first install)
//	whitelist.d present, unenumerable  -> error; caller preserves kernel state
//	any participating file unreadable/
//	  unparseable                      -> error; NO partial union may become authoritative
//
// The third case is the one that matters most: a partial union is indistinguishable from a
// deliberate removal, so "file A parsed, file B failed" must not produce "desired = A".
// On any error the maps are returned nil so a partial result cannot be consumed by accident.
//
// INV-P0-03 / INV-P0-04. Callers already abort correctly on error
// (internal/runtime/state.go LoadWhitelists -> daemon_handlers_sync.go), which is why this
// is an authority correction and not a FullSync redesign.
func LoadAllWhitelistsTyped(configDir string) (map[string]WhitelistEntry, map[string]WhitelistEntry, error) {
	ipv4 := make(map[string]WhitelistEntry)
	ipv6 := make(map[string]WhitelistEntry)

	// 1. Load main whitelist.conf. The file is OPTIONAL — absence is a legitimate
	//    configuration, not a failure. But if it exists and cannot be read or parsed it
	//    is a participating source whose contribution is unknown, and an unknown
	//    contribution may not be silently dropped from the desired state.
	mainFile := filepath.Join(configDir, "whitelist.conf")
	if err := loadWhitelistFileTyped(mainFile, ipv4, ipv6); err != nil {
		// Same ENOENT-is-not-absence rule as whitelist.d below: a dangling symlink at
		// whitelist.conf opens with ENOENT while Lstat proves the path is present.
		// Treating that as "optional file absent" would silently drop a participating
		// source from the desired state.
		if !errors.Is(err, fs.ErrNotExist) {
			return nil, nil, fmt.Errorf("whitelist source %s unreadable: %w", mainFile, err)
		}
		if _, lerr := os.Lstat(mainFile); lerr == nil {
			return nil, nil, fmt.Errorf(
				"whitelist source %s unreadable: path is present but cannot be opened "+
					"(dangling symlink); its contribution is unknown, not absent: %w", mainFile, err)
		}
	}

	// 2. Load all files from whitelist.d/
	whitelistDir := filepath.Join(configDir, "whitelist.d")
	entries, err := os.ReadDir(whitelistDir)
	if err != nil {
		// Absent directory = legitimate first-install shape: empty, not degraded.
		//
		// But ENOENT does NOT prove absence. A dangling symlink or a broken bind
		// mount at this path makes ReadDir return ENOENT while the path itself is
		// demonstrably PRESENT: Lstat does not follow the final link, so it succeeds
		// on exactly the shapes ReadDir cannot see through. Measured on lab4 (real
		// RPM, v1.228.9): `ln -s /nonexistent /etc/nftban/whitelist.d` was classified
		// as first-install, FullSync consumed the empty desired state as authoritative
		// and flushed whitelist_ipv4 to EMPTY — losing 127.0.0.1 and the host's own
		// address — while the rebuild exited 0 and reported the reconcile "verified".
		//
		// OBSERVATION FAILURE MUST NEVER BE INTERPRETED AS DESIRED SECURITY STATE EMPTY.
		if errors.Is(err, fs.ErrNotExist) {
			if _, lerr := os.Lstat(whitelistDir); lerr == nil {
				return nil, nil, fmt.Errorf(
					"whitelist directory %s unreadable: path is present but not enumerable "+
						"(dangling symlink or broken mount); the whitelist is UNKNOWN, not empty: %w",
					whitelistDir, err)
			}
			return ipv4, ipv6, nil
		}
		// Present but unenumerable (EACCES from a packaging perms slip, EIO, an SELinux
		// denial, or a non-directory at that path). The whitelist is UNKNOWN, not empty.
		return nil, nil, fmt.Errorf("whitelist directory %s unreadable: %w", whitelistDir, err)
	}

	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		if !strings.HasSuffix(entry.Name(), ".conf") {
			continue
		}

		filePath := filepath.Join(whitelistDir, entry.Name())
		if err := loadWhitelistFileTyped(filePath, ipv4, ipv6); err != nil {
			// Per-file failure shortens the union. Previously warn-and-continue, which
			// let one unreadable file silently delete its IPs from the kernel.
			return nil, nil, fmt.Errorf("whitelist source %s unreadable: %w", filePath, err)
		}
	}

	return ipv4, ipv6, nil
}

// IsIPInWhitelistFile returns true if ip is present as an exact key OR is
// contained within any CIDR entry in the typed map. 1:1 replacement for
// the pre-V119 exact-key `entries[ip]` pattern at callsites needing
// CIDR-aware membership (notably the daemon pre-ban guard).
//
// The ip argument must be a single IP literal (e.g. "1.2.3.45"), not a CIDR.
// To check whether an exact CIDR string is in the file (e.g. "1.2.3.0/27"
// as a literal), use direct map lookup `_, ok := entries[cidr]` instead.
//
// V119 A1: closes whitelist half of D-MANUAL-CIDR-LOAD-GAP — protects an
// IP inside a whitelisted /27 from being banned.
func IsIPInWhitelistFile(ip string, entries map[string]WhitelistEntry) bool {
	// Fast path: exact key match (single-IP entries or literal-CIDR lookups)
	if _, ok := entries[ip]; ok {
		return true
	}
	// Slow path: iterate CIDR entries for containment check
	parsedIP, err := netip.ParseAddr(ip)
	if err != nil {
		return false
	}
	for _, entry := range entries {
		if !entry.IsCIDR {
			continue
		}
		prefix, err := netip.ParsePrefix(entry.Value)
		if err != nil {
			continue
		}
		if prefix.Contains(parsedIP) {
			return true
		}
	}
	return false
}

// loadWhitelistFileTyped loads IPs from a single whitelist file into typed
// maps, preserving IsCIDR semantics from feeds.ParsedEntry.
//
// V120 (D-UPDATE-OPERATOR-SELF-BAN-GAP-001): if the line carries an inline
// `# EXPIRES_AT=<RFC3339>` marker, the entry is loaded only when the
// timestamp is in the future. Expired entries are skipped at load time so
// the runtime CIDR-aware membership check never sees them. Lines without an
// EXPIRES_AT marker continue to be loaded unchanged (backward compatibility
// with 00-system.conf, 99-manual.conf, and any pre-V120 whitelist files).
// Malformed EXPIRES_AT markers (no value, unparseable RFC3339) cause the
// entry to be skipped conservatively — operator-intent ambiguity is treated
// as "do not honor as whitelist."
func loadWhitelistFileTyped(filePath string, ipv4, ipv6 map[string]WhitelistEntry) error {
	base := filepath.Base(filePath)
	prev := ""
	return util.LoadLines(filePath, func(line string) error {
		p := prev
		prev = line
		entry := feeds.ParseFeedLineSilent(line)
		if entry == nil {
			return nil
		}
		// v1.241: a whole-internet line is never loaded. The sync refused it, but the firewall
		// load (internal/ruleset), the ban check and the never-ban list read the files here.
		if pfx, err := netip.ParsePrefix(entry.Value); err == nil && pfx.Bits() == 0 {
			log.Printf("[WHITELIST] %s: %s is ignored: a /0 entry would exempt every source from banning", filePath, entry.Value)
			return nil
		}
		// V120: skip if the entry carries an EXPIRES_AT marker that is past
		// or unparseable. No marker → load normally (backward compat).
		// v1.168 (CLI-BUG-2): for future markers, carry the absolute timestamp
		// so the daemon sync can apply a kernel timeout (not skip-only).
		expiresAt, skip := parseExpiresAt(line)
		if skip {
			return nil
		}
		we := WhitelistEntry{
			Value:         entry.Value,
			IsCIDR:        entry.IsCIDR,
			ExpiresAt:     expiresAt,
			OwnershipOnly: ownershipOnlyLine(base, line, p),
		}
		m := ipv6
		if entry.IPv4 {
			m = ipv4
		}
		// An ownership-only occurrence never replaces an entry already loaded: it would turn an
		// operator's accept (and its expiry) into ownership. A trusted occurrence replaces as before.
		if _, ok := m[entry.Value]; ok && we.OwnershipOnly {
			return nil
		}
		m[entry.Value] = we
		return nil
	})
}

// shouldSkipDueToExpiresAt inspects the raw whitelist line for an inline
// `EXPIRES_AT=<RFC3339>` marker (V120 session-whitelist convention) and
// returns true if the entry should be SKIPPED — either because the marker
// is present-but-malformed, or because the timestamp has already passed.
// Returns false when there is no marker (the entry is non-expiring and
// loads normally) or when the marker is parseable and the timestamp is
// still in the future.
//
// V120 (D-UPDATE-OPERATOR-SELF-BAN-GAP-001): keeps the EXPIRES_AT contract
// in one place so AddSessionWhitelist (writer) and the loader (reader)
// stay byte-compatible. See internal/installer/safety/session_whitelist.go.
//
// v1.168 (CLI-BUG-2): thin wrapper over parseExpiresAt, preserving the
// original skip-only boolean contract for callers/tests that only care
// whether an entry must be dropped.
func shouldSkipDueToExpiresAt(line string) bool {
	_, skip := parseExpiresAt(line)
	return skip
}

// parseExpiresAt inspects the raw whitelist line for an inline
// `EXPIRES_AT=<RFC3339>` marker and returns:
//   - expiresAt: the parsed absolute timestamp for a still-future marker
//     (zero time when there is no marker — i.e. a non-expiring entry);
//   - skip: true when the entry must be DROPPED — marker present-but-malformed
//     (no value / unparseable) or already past.
//
// v1.168 (CLI-BUG-2): the daemon needs the absolute timestamp (not just a
// skip decision) so FullSync can apply a kernel timeout anchored to it. A
// re-sync recomputes remaining = expiresAt − now, so the timeout is REFRESHED
// rather than clobbered to permanent. Entries with no marker return
// (zero, false) → loaded as permanent (durable/trust).
func parseExpiresAt(line string) (expiresAt time.Time, skip bool) {
	const marker = "EXPIRES_AT="
	idx := strings.Index(line, marker)
	if idx < 0 {
		// No marker — entry is non-expiring; load normally as permanent.
		return time.Time{}, false
	}
	rest := line[idx+len(marker):]
	fields := strings.Fields(rest)
	if len(fields) == 0 {
		// Marker present but no value — malformed; skip conservatively.
		return time.Time{}, true
	}
	ts, err := time.Parse(time.RFC3339, fields[0])
	if err != nil {
		// Unparseable timestamp — skip conservatively.
		return time.Time{}, true
	}
	if time.Now().UTC().After(ts) {
		// Already expired — skip.
		return time.Time{}, true
	}
	// Still future — carry the absolute timestamp for kernel-timeout sync.
	return ts.UTC(), false
}
