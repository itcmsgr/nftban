// =============================================================================
// NFTBan v1.240 - bans.log history across log rotation (escalation window)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="banlog_window"
// meta:type="package"
// meta:version="1.240.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Rotated bans.log copies that can hold a time window (numbered or dated, plain or .gz) and the max-per-file dedup rule"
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
	"bufio"
	"compress/gzip"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// maxRotatedCopies bounds the rotated copies considered (the shell reader uses the same 32).
const maxRotatedCopies = 32

var (
	// Same grammar as cli/lib/nftban/lib/nftban_banlog_history.sh nftban_banlog_rotated_files.
	rotatedNumbered = regexp.MustCompile(`^\.([0-9]+)$`)
	rotatedDated    = regexp.MustCompile(`^-([0-9][0-9-]{7,})$`)
)

// rotatedBanLogs returns the rotated copies of live that exist, OLDEST first, at most
// maxRotatedCopies newest ones. install/config/nftban.logrotate sets neither dateext nor
// nodateext, so the host decides the names:
//
//	numbered  bans.log.1, bans.log.2.gz, ...           (higher N = older)
//	dated     bans.log-20261115, bans.log-20260819.gz  (later date = newer; dashes allowed)
//
// Either may be .gz. When both styles exist the numbered copies are listed first.
func rotatedBanLogs(live string) []string {
	type cand struct {
		key  int64
		path string
	}
	var num, dat []cand
	matches, _ := filepath.Glob(live + "*")
	for _, p := range matches {
		sfx := strings.TrimSuffix(strings.TrimPrefix(p, live), ".gz")
		if st, err := os.Stat(p); err != nil || !st.Mode().IsRegular() {
			continue
		}
		if m := rotatedNumbered.FindStringSubmatch(sfx); m != nil {
			n, err := strconv.ParseInt(m[1], 10, 64)
			if err == nil {
				num = append(num, cand{n, p})
			}
		} else if m := rotatedDated.FindStringSubmatch(sfx); m != nil {
			n, err := strconv.ParseInt(strings.ReplaceAll(m[1], "-", ""), 10, 64)
			if err == nil {
				dat = append(dat, cand{n, p})
			}
		}
	}
	sort.SliceStable(num, func(i, j int) bool { return num[i].key > num[j].key })
	sort.SliceStable(dat, func(i, j int) bool { return dat[i].key < dat[j].key })
	out := make([]string, 0, len(num)+len(dat))
	for _, c := range num {
		out = append(out, c.path)
	}
	for _, c := range dat {
		out = append(out, c.path)
	}
	if len(out) > maxRotatedCopies {
		out = out[len(out)-maxRotatedCopies:]
	}
	return out
}

// windowBanLogs returns the rotated copies (oldest first) that can hold an event at or after
// cutoff. BOUND: a copy is not written after its newest line (bans.log is rename+create; the
// .gz is written later still), so mtime >= its newest event; a copy with an older mtime holds
// nothing in the window and is not opened.
func windowBanLogs(live string, cutoff time.Time) []string {
	var out []string
	for _, p := range rotatedBanLogs(live) {
		st, err := os.Stat(p)
		if err != nil || st.ModTime().Before(cutoff) {
			continue
		}
		out = append(out, p)
	}
	return out
}

// openBanLog opens a plain or .gz bans.log copy for reading.
func openBanLog(path string) (io.Reader, func(), error) {
	f, err := os.Open(filepath.Clean(path)) // #nosec G304 -- rotated copy of the configured bans.log (cfg.BanLog + logrotate suffix grammar)
	if err != nil {
		return nil, nil, err
	}
	if !strings.HasSuffix(path, ".gz") {
		return f, func() { _ = f.Close() }, nil
	}
	zr, err := gzip.NewReader(f)
	if err != nil {
		_ = f.Close()
		return nil, nil, err
	}
	return zr, func() { _ = zr.Close(); _ = f.Close() }, nil
}

// countMatchingLines returns, per identical line, how many times it occurs in r among the
// lines keep accepts. Only accepted lines are stored, so memory follows the matches.
func countMatchingLines(r io.Reader, keep func(string) bool) (map[string]int, error) {
	counts := map[string]int{}
	sc := bufio.NewScanner(r)
	for sc.Scan() {
		line := sc.Text()
		if keep(line) {
			counts[line]++
		}
	}
	return counts, sc.Err()
}

// mergeMax applies the DEDUP RULE (v1.240 rotation; same rule as the shell reader
// nftban_banlog_window_rotated_events and the PortScan aggregate's journal+file merge):
// an identical line found in more than one file counts max(its count in each file) times.
// The same line in two copies (plain + .gz after an interrupted compression, both naming
// styles, a copytruncate copy whose truncate did not happen) is one event; identical lines
// inside ONE file (two bans in the same second) keep their count.
func mergeMax(into, file map[string]int) {
	for line, n := range file {
		if n > into[line] {
			into[line] = n
		}
	}
}
