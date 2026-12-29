// =============================================================================
// NFTBan v1.240 - GeoBan health from the country files GeoBan blocks from
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="geoban_country_data"
// meta:type="lib"
// meta:version="1.240.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="GeoBan sub-health (M81-3, owner design 2026-11-23, BUG-GEOBAN-HEALTH-FOLLOWS-GEOIP-DB-NOT-COUNTRY-FILES): state from geoban.d/50-ban-<CC>.conf and 40-whitelist-<CC>.conf (the files the daemon loads), 'loaded' only when the daemon's full-sync record confirms a successful sync after the newest country-file change."
// meta:inventory.files="/etc/nftban/geoban.d/,/var/lib/nftban/feeds/full-sync.status"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/geoban.d/"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="nftban (group read of geoban.d: build/fhs-spec.yaml)"
// =============================================================================

package validator

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// The country files are read here, not through internal/geoban, because internal/geoban
// imports internal/feeds, which imports internal/metrics, which imports this package. The
// line rules below are those of feeds.ParseFeedLine (block files, via geoban.loadCountry) and
// geoban.parsePrefix (exception files); the record below is feeds.SyncRecord (subset).
const (
	geobanBanPrefix       = "50-ban-"
	geobanExceptionPrefix = "40-whitelist-"
	geobanSyncRecordName  = "full-sync.status" // feeds.SyncRecordName
)

// geobanCountryFile is what this check can tell about one country file.
type geobanCountryFile struct {
	country   string
	exception bool
	ipv4      int
	ipv6      int
	invalid   int
	modTime   time.Time
	err       error
}

// geobanSyncRecord is the subset of feeds.SyncRecord this check reads.
type geobanSyncRecord struct {
	At     time.Time `json:"at"`
	OK     bool      `json:"ok"`
	Effect string    `json:"effect,omitempty"`
	Reason string    `json:"reason,omitempty"`
}

// evaluateGeobanCountryData returns the GeoBan sub-state of an ENABLED GeoBan and appends its
// findings to moduleFindings:
//
//	idle     no 50-ban-<CC>.conf: no country is selected
//	degraded geoban.d cannot be read by this check, or a country file is unreadable, empty or
//	         has invalid lines (VAL-GEOBAN-002, names country, family and cause)
//	primed   the country data is valid; no full-sync record confirms it was applied after
//	         its last change (VAL-GEOBAN-003)
//	loaded   the country data is valid and the daemon's last full sync, completed after the
//	         newest country-file change, applied the blacklist sets
//
// The country files prove what is CONFIGURED. The kernel sets cannot prove a country is loaded:
// blacklist_ipv4/_ipv6 also hold feed and blacklist.d prefixes. The daemon's full-sync record is
// the proof of application that exists.
func evaluateGeobanCountryData() BlacklistSubHealth {
	dir := filepath.Join(ConfigDir, "geoban.d")
	files, err := inspectGeobanCountryFiles(dir)
	if err != nil {
		moduleFindings = append(moduleFindings, Finding{
			Code:        CodeGeobanCountryData,
			Severity:    SeverityWarn,
			Component:   "module",
			Message:     fmt.Sprintf("GeoBan country files not checked: %s cannot be read by this check (%v)", dir, err),
			Remediation: "Run: nftban permissions enforce (geoban.d is root:nftban 0750 in the FHS spec)",
		})
		return BlacklistSubHealth{State: "degraded"}
	}

	var selected []string
	var problems []string
	var newest time.Time
	for _, f := range files {
		if f.modTime.After(newest) {
			newest = f.modTime
		}
		kind := "country"
		if f.exception {
			kind = "exception"
		} else {
			selected = append(selected, f.country)
		}
		switch {
		case f.err != nil && f.exception:
			// ruleset.CountryBans loads no country while an exception is unknown (v1.242: the ranges in force stay).
			problems = append(problems, fmt.Sprintf("%s exception file unreadable (%v): the daemon loads no GeoBan country while it cannot read it; ranges already in the firewall are kept", f.country, f.err))
		case f.err != nil:
			problems = append(problems, fmt.Sprintf("%s IPv4: unreadable (%v)", f.country, f.err))
		case !f.exception && f.ipv4+f.ipv6 == 0:
			problems = append(problems, fmt.Sprintf("%s IPv4: empty (no valid prefix)", f.country))
		case f.invalid > 0:
			problems = append(problems, fmt.Sprintf("%s %s file: %d invalid line(s), skipped by the loader", f.country, kind, f.invalid))
		}
	}

	if len(selected) == 0 && len(problems) == 0 {
		return BlacklistSubHealth{State: "idle"}
	}
	if len(problems) > 0 {
		for _, p := range problems {
			moduleFindings = append(moduleFindings, Finding{
				Code:        CodeGeobanCountryData,
				Severity:    SeverityWarn,
				Component:   "module",
				Message:     "GeoBan country data: " + p + " (" + dir + ")",
				Remediation: "Run: nftban geoip refresh (or nftban geoban unban <CC> / nftban geoban ban <CC>)",
			})
		}
		return BlacklistSubHealth{State: "degraded"}
	}

	rec, ok, rerr := readGeobanSyncRecord(filepath.Join(DataDir, "feeds"))
	sev := SeverityInfo
	var why string
	switch {
	case rerr != nil:
		why = fmt.Sprintf("the full-sync record cannot be read (%v)", rerr)
	case !ok:
		why = "no full-sync record exists yet"
	case rec.At.Before(newest):
		why = fmt.Sprintf("the last full sync (%s) is older than the newest country file (%s)",
			rec.At.UTC().Format(time.RFC3339), newest.UTC().Format(time.RFC3339))
	case !rec.OK || strings.Contains(rec.Reason, "geoban_skipped") || strings.Contains(rec.Reason, "_replace_failed"):
		sev = SeverityWarn
		why = fmt.Sprintf("the last full sync (%s) did not apply the blacklist sets (effect %q, reason %q)",
			rec.At.UTC().Format(time.RFC3339), rec.Effect, rec.Reason)
	default:
		return BlacklistSubHealth{State: "loaded"}
	}
	moduleFindings = append(moduleFindings, Finding{
		Code:      CodeGeobanNotApplied,
		Severity:  sev,
		Component: "module",
		Message: fmt.Sprintf("GeoBan country data present for %s (IPv4); application not confirmed: %s",
			strings.Join(selected, ","), why),
		Remediation: "Check: nftban feeds status (last full sync); apply: nftban sync",
	})
	return BlacklistSubHealth{State: "primed"}
}

// inspectGeobanCountryFiles reads every block and exception file in dir. A missing directory
// is "nothing configured" (nil, nil); any other directory error is returned.
func inspectGeobanCountryFiles(dir string) ([]geobanCountryFile, error) {
	entries, err := os.ReadDir(dir)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []geobanCountryFile
	for _, e := range entries {
		name := e.Name()
		if e.IsDir() || !strings.HasSuffix(name, ".conf") {
			continue
		}
		var cf geobanCountryFile
		switch {
		case strings.HasPrefix(name, geobanBanPrefix):
			cf.country = strings.TrimSuffix(strings.TrimPrefix(name, geobanBanPrefix), ".conf")
		case strings.HasPrefix(name, geobanExceptionPrefix):
			cf.country = strings.TrimSuffix(strings.TrimPrefix(name, geobanExceptionPrefix), ".conf")
			cf.exception = true
		default:
			continue
		}
		inspectGeobanCountryFile(filepath.Join(dir, name), &cf)
		out = append(out, cf)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].country < out[j].country })
	return out, nil
}

func inspectGeobanCountryFile(path string, cf *geobanCountryFile) {
	f, err := os.Open(filepath.Clean(path))
	if err != nil {
		cf.err = err
		return
	}
	defer func() { _ = f.Close() }()
	if fi, serr := f.Stat(); serr == nil {
		cf.modTime = fi.ModTime()
	}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		var v4, valid bool
		if cf.exception {
			v4, valid = geobanParseExceptionLine(line)
		} else {
			var skip bool
			v4, valid, skip = geobanParseBlockLine(line)
			if skip {
				continue
			}
		}
		switch {
		case !valid:
			cf.invalid++
		case v4:
			cf.ipv4++
		default:
			cf.ipv6++
		}
	}
	if serr := sc.Err(); serr != nil {
		cf.err = serr
	}
}

// geobanParseBlockLine applies the feeds.ParseFeedLine rules: ";" comments, inline "#"/";"
// comments, first field only; CIDR, "a-b" range (start address) or single address.
func geobanParseBlockLine(line string) (v4, valid, skip bool) {
	if strings.HasPrefix(line, ";") {
		return false, false, true
	}
	for _, c := range []string{"#", ";"} {
		if i := strings.Index(line, c); i >= 0 {
			line = strings.TrimSpace(line[:i])
		}
	}
	fields := strings.Fields(line)
	if len(fields) == 0 {
		return false, false, true
	}
	s := fields[0]
	if strings.Contains(s, "/") {
		_, n, err := net.ParseCIDR(s)
		if err != nil {
			return false, false, false
		}
		return n.IP.To4() != nil, true, false
	}
	if strings.Contains(s, "-") {
		parts := strings.SplitN(s, "-", 2)
		a, b := net.ParseIP(strings.TrimSpace(parts[0])), net.ParseIP(strings.TrimSpace(parts[1]))
		if a == nil || b == nil {
			return false, false, false
		}
		return a.To4() != nil, true, false
	}
	ip := net.ParseIP(s)
	if ip == nil {
		return false, false, false
	}
	return ip.To4() != nil, true, false
}

// geobanParseExceptionLine applies the geoban.parsePrefix rules: a prefix or a single address.
func geobanParseExceptionLine(line string) (v4, valid bool) {
	if _, n, err := net.ParseCIDR(line); err == nil {
		return n.IP.To4() != nil, true
	}
	if ip := net.ParseIP(line); ip != nil {
		return ip.To4() != nil, true
	}
	return false, false
}

// readGeobanSyncRecord reads the daemon's full-sync record (feeds.ReadSync); ok=false when none
// exists yet.
func readGeobanSyncRecord(feedsDir string) (geobanSyncRecord, bool, error) {
	var rec geobanSyncRecord
	data, err := os.ReadFile(filepath.Join(filepath.Clean(feedsDir), geobanSyncRecordName))
	if os.IsNotExist(err) {
		return rec, false, nil
	}
	if err != nil {
		return rec, false, err
	}
	if err := json.Unmarshal(data, &rec); err != nil {
		return rec, false, fmt.Errorf("sync record: %w", err)
	}
	return rec, true, nil
}
