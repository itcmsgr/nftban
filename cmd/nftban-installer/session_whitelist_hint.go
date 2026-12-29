// =============================================================================
// NFTBan v1.241 - nftban-installer - operator session-whitelist hint
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="session_whitelist_hint.go"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-13"
// meta:description="v1.241 UX-OPERATOR-IP-ONLY-SESSION-WHITELISTED-NO-PERMANENT-HINT (Go installer half): after a fresh install, tell the operator that the SSH address seeded into 00-session.conf is whitelisted only for the session TTL, and print the command that makes it permanent. Same wording and conditions as the shell hint in cmd_update.sh (_update_session_whitelist_hint). Read-only: writes nothing. Reads only regular, non-symlink *.conf files (Lstat + O_NOFOLLOW + same-file check)."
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
	"syscall"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

// sessionHintWhitelistDir is the durable whitelist directory the hint consults.
// A var only so hermetic tests can point it at a temp dir.
//
// Ownership (build/fhs-spec.yaml, path /etc/nftban/whitelist.d): directory root:nftban 0750,
// files root:nftban 0640. Only root creates entries there; the installer runs as root. The
// reader still trusts no name the glob returns: a *.conf that is a symlink or anything other
// than a regular file is skipped (Lstat, then open with O_NOFOLLOW and compare the opened file
// with the Lstat result), so a link can never make the installer read a file outside the
// directory, and a FIFO or device can never block it.
var sessionHintWhitelistDir = "/etc/nftban/whitelist.d"

// sessionHintOpenRegular opens f read-only only if it is a regular file that is not a symlink,
// and is still that same file when opened. Anything else returns nil.
func sessionHintOpenRegular(f string) *os.File {
	li, err := os.Lstat(f)
	if err != nil || !li.Mode().IsRegular() {
		return nil // symlink, directory, FIFO, device, socket, or gone
	}
	// O_NOFOLLOW: a symlink swapped in after the Lstat fails the open (ELOOP).
	// O_NONBLOCK: a FIFO swapped in cannot block the open; it then fails the SameFile check.
	fh, err := os.OpenFile(filepath.Clean(f), os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0) // #nosec G304 -- regular, non-symlink file in the root-owned whitelist.d, re-checked below
	if err != nil {
		return nil
	}
	if oi, err := fh.Stat(); err != nil || !oi.Mode().IsRegular() || !os.SameFile(li, oi) {
		_ = fh.Close()
		return nil
	}
	return fh
}

// sessionHintPermanentlyListed reports whether ip appears as the first field of a
// line in any whitelist.d/*.conf other than 00-session.conf (the TTL-bounded file).
// Anchored like the shell hint: "192.0.2.100" never matches "192.0.2.10".
func sessionHintPermanentlyListed(dir, ip string) bool {
	files, _ := filepath.Glob(filepath.Join(dir, "*.conf"))
	for _, f := range files {
		if filepath.Base(f) == "00-session.conf" {
			continue
		}
		fh := sessionHintOpenRegular(f)
		if fh == nil {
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
	if globalPhaseData.conflictInactive {
		return // NFTBan blocks nothing: the session entry protects from nothing
	}
	for _, l := range sessionWhitelistHintLines(sf.Mode, globalPhaseData.sessionWhitelistedIP,
		globalPhaseData.sessionWhitelistTTL, sessionHintWhitelistDir) {
		log.Result("[NFTBan] %s", l)
	}
}
