// =============================================================================
// NFTBan v1.241 - nftban-installer - operator session-whitelist hint
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="session_whitelist_hint.go"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-13"
// meta:description="v1.241 UX-OPERATOR-IP-ONLY-SESSION-WHITELISTED-NO-PERMANENT-HINT (Go installer half): after a fresh install, tell the operator that the SSH address seeded into 00-session.conf is whitelisted only for the session TTL, and print the command that makes it permanent. Same wording and conditions as the shell hint in cmd_update.sh (_update_session_whitelist_hint). Read-only: writes nothing."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/whitelist.d/*.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package main

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

// sessionHintWhitelistDir is the durable whitelist directory the hint consults.
// A var only so hermetic tests can point it at a temp dir.
var sessionHintWhitelistDir = "/etc/nftban/whitelist.d"

// sessionHintPermanentlyListed reports whether ip appears as the first field of a
// line in any whitelist.d/*.conf other than 00-session.conf (the TTL-bounded file).
// Anchored like the shell hint: "192.0.2.100" never matches "192.0.2.10".
func sessionHintPermanentlyListed(dir, ip string) bool {
	files, _ := filepath.Glob(filepath.Join(dir, "*.conf"))
	for _, f := range files {
		if filepath.Base(f) == "00-session.conf" {
			continue
		}
		fh, err := os.Open(f) // #nosec G304 -- f comes from filepath.Glob over the fixed root-owned whitelist.d directory
		if err != nil {
			continue
		}
		sc := bufio.NewScanner(fh)
		found := false
		for sc.Scan() {
			line := strings.TrimSpace(sc.Text())
			if i := strings.IndexByte(line, '#'); i >= 0 {
				line = line[:i]
			}
			if fields := strings.Fields(line); len(fields) > 0 && fields[0] == ip {
				found = true
				break
			}
		}
		_ = fh.Close()
		if found {
			return true
		}
	}
	return false
}

// sessionWhitelistHintLines returns the hint lines, or nil when the hint must stay
// silent: not a fresh install, no session IP seeded in this run, or the IP already
// has a permanent whitelist.d entry. Upgrades are left to the shell hint printed
// by `nftban update`, so the operator never sees it twice.
func sessionWhitelistHintLines(mode, ip string, ttl time.Duration, dir string) []string {
	if mode != "install" || ip == "" || ttl <= 0 {
		return nil
	}
	if sessionHintPermanentlyListed(dir, ip) {
		return nil
	}
	return []string{
		fmt.Sprintf("ℹ️  Your SSH address %s is whitelisted for %d minutes only (install safety).", ip, int(ttl.Round(time.Minute)/time.Minute)),
		fmt.Sprintf("    To keep it whitelisted: nftban whitelist add --static %s", ip),
	}
}

// reportSessionWhitelistHint prints the hint in the final summary. Info only.
func reportSessionWhitelistHint(sf *state.StateFile, log *logging.Logger) {
	for _, l := range sessionWhitelistHintLines(sf.Mode, globalPhaseData.sessionWhitelistedIP,
		globalPhaseData.sessionWhitelistTTL, sessionHintWhitelistDir) {
		log.Result("[NFTBan] %s", l)
	}
}
