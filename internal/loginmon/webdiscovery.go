// =============================================================================
// NFTBan v1.179.0 - LoginMon web access-log discovery (auth_failure source)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: Panel-aware discovery of WEB access logs for the LoginMon auth_failure
//          event class (HTTP basic-auth 401/403 + WordPress wp-login failed-credential).
//
// meta:name="loginmon_webdiscovery"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-06-13"
// meta:description="Discovers panel-appropriate + generic web access-log files for the LoginMon WebAuth detector. The LoginMon module runs inside the root nftband.service (CAP_DAC_OVERRIDE) so it reads these directly — NOT via the BotScan collector/spool. Owns ONLY auth_failure events on these logs; web_abuse (xmlrpc/floods/scanners) stays with BotScan->BotGuard. Canonicalizes paths (handles the cPanel domlogs symlink chain), excludes error/compressed/rotated files, and bounds the set to the most-recently-modified files (one tail -F per file). Mirrors the shell discovery in cli/lib/nftban/lib/nftban_http_logs.sh for the Go daemon path."
//
// meta:inventory.files="webdiscovery.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// webAuthMaxFiles bounds how many access-log files LoginMon will tail concurrently
// (one tail -F per file). The most-recently-modified files are kept — active/attacked
// domains have recent traffic, so they are preferred. (Future optimization: a single
// poller over all files instead of one tail per file — tracked as a v1.18x item.)
const webAuthMaxFiles = 64

// webStackDetected reports whether any web server or panel that produces access logs
// is present — used to distinguish WARN_NO_LOGS (stack present, no logs) from NO_LOGS.
func (m *Module) webStackDetected() bool {
	return m.detectedServices["apache"] || m.detectedServices["nginx"] ||
		m.detectedServices["litespeed"] || m.detectedServices["directadmin"] ||
		m.detectedServices["cpanel"] || m.detectedServices["plesk"]
}

// webAccessLogGlobs returns panel-appropriate + generic access-log globs.
func (m *Module) webAccessLogGlobs() []string {
	var g []string
	if m.detectedServices["directadmin"] {
		// DA nginx-reverse-proxy-to-Apache logs EVERY request to BOTH
		// /var/log/httpd/domains AND /var/log/nginx/domains (a mirror). Watching both
		// double-counts each failed login → the scorer would ban at half the real
		// attempts (over-aggressive / false-ban risk on production). Prefer httpd
		// (the Apache backend, the canonical per-domain access log); fall back to the
		// nginx mirror only if httpd/domains has no logs (nginx-only host).
		const daHTTPd = "/var/log/httpd/domains/*.log"
		g = append(g, daHTTPd)
		if mm, _ := filepath.Glob(daHTTPd); len(mm) == 0 {
			g = append(g, "/var/log/nginx/domains/*.log")
		}
	}
	if m.detectedServices["cpanel"] {
		g = append(g, "/usr/local/apache/domlogs/*", "/usr/local/apache/domlogs/*/*", "/var/log/apache2/domlogs/*")
	}
	if m.detectedServices["plesk"] {
		g = append(g, "/var/www/vhosts/system/*/logs/access_log", "/var/www/vhosts/system/*/logs/access_ssl_log")
	}
	// generic stacks (harmless if absent)
	g = append(g,
		"/var/log/httpd/access_log",
		"/var/log/apache2/access.log",
		"/var/log/nginx/access.log",
		"/var/log/nginx/*access*",
		"/usr/local/lsws/logs/*access*",
	)
	return g
}

// rotatedDatedWebLog: rotated with a date (access.log-20261224, the logrotate default of
// Enterprise Linux). Same grammar as rotatedDated in internal/escalation/banlog_window.go.
var rotatedDatedWebLog = regexp.MustCompile(`-[0-9][0-9-]{7,}$`)

// isExcludedWebLog drops error/compressed/rotated files (access logs only).
func isExcludedWebLog(path string) bool {
	base := filepath.Base(path)
	if strings.Contains(base, "error_log") || strings.Contains(base, "error.log") ||
		strings.Contains(base, "-error") || strings.Contains(base, "_error") {
		return true
	}
	if strings.HasSuffix(base, ".gz") || rotatedDatedWebLog.MatchString(base) {
		return true
	}
	// rotated: trailing ".<digits>"
	if i := strings.LastIndexByte(base, '.'); i >= 0 {
		suf := base[i+1:]
		if suf != "" {
			allDigit := true
			for _, c := range suf {
				if c < '0' || c > '9' {
					allDigit = false
					break
				}
			}
			if allDigit {
				return true
			}
		}
	}
	return false
}

// discoverFromGlobs returns at most webAuthMaxFiles files of discoverAllFromGlobs.
func discoverFromGlobs(globs []string) []string {
	out := discoverAllFromGlobs(globs)
	if len(out) > webAuthMaxFiles {
		out = out[:webAuthMaxFiles]
	}
	return out
}

// discoverAllFromGlobs is the testable core: glob → canonicalize → regular-file +
// non-excluded filter → dedup → most recent first. Separated so it can be
// unit-tested with real temp files + injected globs.
func discoverAllFromGlobs(globs []string) []string {
	seen := make(map[string]bool)
	type fent struct {
		path  string
		mtime int64
	}
	var ents []fent
	for _, g := range globs {
		matches, _ := filepath.Glob(g)
		for _, p := range matches {
			// Canonicalize (handles cPanel domlogs symlink chain) then dedup on the
			// CANONICAL path only — two globs may resolve to the same real file.
			cp, err := filepath.EvalSymlinks(p)
			if err != nil {
				continue
			}
			if seen[cp] {
				continue
			}
			fi, err := os.Stat(cp)
			if err != nil || !fi.Mode().IsRegular() {
				continue
			}
			if isExcludedWebLog(cp) {
				continue
			}
			seen[cp] = true
			ents = append(ents, fent{path: cp, mtime: fi.ModTime().UnixNano()})
		}
	}
	sort.Slice(ents, func(i, j int) bool { return ents[i].mtime > ents[j].mtime })
	out := make([]string, 0, len(ents))
	for _, e := range ents {
		out = append(out, e.path)
	}
	return out
}

// WebLogNotRead is a web access-log location nftband found but cannot open (v1.240,
// BUG-LOGINMON-HTTP401-CHALLENGE-SCORED part 3, owner spec 2026-12-08). Measured on Rocky 9
// Enforcing before v1.240: `avc: denied { search } comm="nftband" name="httpd"
// tcontext=httpd_log_t tclass=dir`, so filepath.Glob saw no file and LoginMon watched no web log
// while `nftban login status` did not say so.
type WebLogNotRead struct {
	Path   string `json:"path"`
	Reason string `json:"reason"` // WebLogReasonDenied
}

// WebSources is what LoginMon reads from web access logs (status extra.web_sources).
type WebSources struct {
	Read    []string        `json:"read,omitempty"`
	NotRead []WebLogNotRead `json:"not_read,omitempty"`
	// v1.243: readable logs that are not watched because Limit is reached. 0: none.
	OverLimit int `json:"over_limit,omitempty"`
	Limit     int `json:"limit,omitempty"`
}

// WebLogReasonDenied: open/stat/list returned EACCES/EPERM (SELinux or AppArmor policy, or file permissions).
const WebLogReasonDenied = "permission_denied"

// globStaticPrefix returns the leading part of a glob pattern that holds no meta character
// (the directory a glob has to list), or the pattern itself when it has none.
func globStaticPrefix(pattern string) (prefix string, literal bool) {
	if !strings.ContainsAny(pattern, "*?[\\") {
		return pattern, true
	}
	parts := strings.Split(pattern, "/")
	var keep []string
	for _, p := range parts {
		if strings.ContainsAny(p, "*?[\\") {
			break
		}
		keep = append(keep, p)
	}
	return strings.Join(keep, "/"), false
}

// deniedErr reports a permission error (EACCES / EPERM).
func deniedErr(err error) bool {
	return err != nil && errors.Is(err, fs.ErrPermission)
}

// splitWebLogsByAccess checks every glob location and every discovered file and returns the
// files nftband can open and the locations it cannot. A location that does not exist is not
// reported (no web server of that kind). Only a permission error is reported: it means a web
// log is there and LoginMon does not monitor it.
func splitWebLogsByAccess(globs, found []string) (readable []string, notRead []WebLogNotRead) {
	seen := make(map[string]bool)
	add := func(p string) {
		if !seen[p] {
			seen[p] = true
			notRead = append(notRead, WebLogNotRead{Path: p, Reason: WebLogReasonDenied})
		}
	}
	for _, g := range globs {
		prefix, literal := globStaticPrefix(g)
		if prefix == "" {
			continue
		}
		if _, err := os.Stat(prefix); err != nil {
			if deniedErr(err) {
				add(prefix)
			}
			continue
		}
		if literal {
			continue // a single file: checked with the found files below
		}
		f, err := os.Open(filepath.Clean(prefix)) // #nosec G304 -- fixed glob prefix from webAccessLogGlobs
		if err != nil {
			if deniedErr(err) {
				add(prefix)
			}
			continue
		}
		_, rerr := f.Readdirnames(1)
		_ = f.Close()
		if deniedErr(rerr) {
			add(prefix)
		}
	}
	for _, p := range found {
		f, err := os.Open(filepath.Clean(p)) // #nosec G304 -- discovered access-log path (discoverFromGlobs)
		if err != nil {
			if deniedErr(err) {
				add(p)
			}
			continue
		}
		_ = f.Close()
		readable = append(readable, p)
	}
	return readable, notRead
}
