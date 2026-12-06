// =============================================================================
// NFTBan v1.240 - the escalation window is read across log rotation
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="escalation-rotation-v1240-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="BUG-EXPORTER-AND-ESCALATION-WINDOW-CUT-AT-LOG-ROTATION (owner GO 2026-12-06): CountRecentBans read only the live bans.log, so a rotation inside the period reset the count and the permanent-ban decision. Owner acceptance: the same history immediately BEFORE and AFTER a rotation gives the SAME count and the SAME permanent-ban decision, for numbered (bans.log.1, bans.log.2.gz) and dated (bans.log-YYYYMMDD, .gz) rotation; each event once when the same line is in two files (copytruncate copy not truncated, plain + .gz left by an interrupted compression, both naming styles); identical lines inside one file keep their count; copies whose mtime is older than the period are not opened. Temp dirs, reserved documentation IPs, no traffic or firewall change."
// meta:inventory.files="internal/escalation/escalation_rotation_v1240_test.go"
// meta:inventory.privileges="none"
// =============================================================================

package escalation

import (
	"bytes"
	"compress/gzip"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	rotIP        = "192.0.2.50"
	rotPeriod    = 30 * 24 * time.Hour
	rotThreshold = 6 // the history below holds exactly 6 in-period bans of rotIP
)

type rotLine struct {
	ago  time.Duration
	text string
}

// rotHistory is one bans.log history in time order (oldest first). In the period (30 days):
// six BANNED rows for rotIP, two of them identical (two bans in the same second: two events).
// Outside or not counted: a ban 40 days ago, an UNBANNED row, another address.
func rotHistory(now time.Time) []rotLine {
	row := func(ago time.Duration, src, ip, status, id string) rotLine {
		t := now.Add(-ago)
		return rotLine{ago, fmt.Sprintf("%s|%s|%s|%s|ZZ|%s|r|%s|900|temp", t.Format("2006-01-02"), t.Format("15:04:05"), src, ip, status, id)}
	}
	d := 24 * time.Hour
	same := row(12*d, "login", rotIP, "BANNED", "")
	return []rotLine{
		row(40*d, "login", rotIP, "BANNED", "a0"), // outside the period
		row(25*d, "login", rotIP, "BANNED", "a1"),
		row(24*d, "login", "198.51.100.7", "BANNED", "b1"),
		row(20*d, "portscan", rotIP, "BANNED", "a2"),
		row(19*d, "manual", rotIP, "UNBANNED", "a2"),
		same, same, // two bans in the same second, identical rows
		row(5*d, "login", rotIP, "BANNED", "a4"),
		row(2*d, "ddos", rotIP, "BANNED", "a5"),
		row(1*time.Hour, "login", "203.0.113.9", "BANNED", "c1"),
	}
}

func rotJoin(ls []rotLine) []byte {
	var b strings.Builder
	for _, l := range ls {
		b.WriteString(l.text)
		b.WriteByte('\n')
	}
	return []byte(b.String())
}

// rotWrite writes lines to path (gzip when it ends in .gz) and sets mtime to the newest
// line's time plus extra (logrotate compresses later, so a .gz is newer than its last line).
func rotWrite(t *testing.T, path string, ls []rotLine, now time.Time, extra time.Duration) {
	t.Helper()
	data := rotJoin(ls)
	if strings.HasSuffix(path, ".gz") {
		var buf bytes.Buffer
		zw := gzip.NewWriter(&buf)
		if _, err := zw.Write(data); err != nil {
			t.Fatal(err)
		}
		if err := zw.Close(); err != nil {
			t.Fatal(err)
		}
		data = buf.Bytes()
	}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	mt := now
	if len(ls) > 0 {
		mt = now.Add(-ls[len(ls)-1].ago).Add(extra)
	}
	if mt.After(now) {
		mt = now
	}
	if err := os.Chtimes(path, mt, mt); err != nil {
		t.Fatal(err)
	}
}

func rotCount(t *testing.T, live string) int {
	t.Helper()
	n, err := CountRecentBans(live, rotIP, rotPeriod)
	if err != nil {
		t.Fatalf("CountRecentBans(%s): %v", live, err)
	}
	return n
}

// TestEscalationSameDecisionBeforeAndAfterRotation is the owner acceptance test: one history,
// counted once with everything in bans.log (BEFORE) and once after rotation (AFTER), in each
// naming style, with and without duplicated copies. Count and decision must not change.
func TestEscalationSameDecisionBeforeAndAfterRotation(t *testing.T) {
	now := time.Now()
	h := rotHistory(now)
	day := 24 * time.Hour
	date := func(ago time.Duration) string { return now.Add(-ago).Format("20060102") }

	before := filepath.Join(t.TempDir(), "bans.log")
	rotWrite(t, before, h, now, 0)
	want := rotCount(t, before)
	if want != rotThreshold {
		t.Fatalf("BEFORE rotation: count = %d, want %d (fixture)", want, rotThreshold)
	}
	wantDecision := want >= rotThreshold

	// h[0:3] oldest part, h[3:7] middle (holds the same-second pair), h[7:] newest.
	cases := []struct {
		name  string
		files map[string][]rotLine // rotated name -> lines; "bans.log" = live
		gzOld time.Duration        // .gz written this long after its last line
	}{
		{"numbered+delaycompress (.2.gz, .1, live)", map[string][]rotLine{
			"bans.log.2.gz": h[0:3], "bans.log.1": h[3:7], "bans.log": h[7:]}, 7 * day},
		{"dated+delaycompress (-DATE.gz, -DATE, live)", map[string][]rotLine{
			"bans.log-" + date(24*day) + ".gz": h[0:3], "bans.log-" + date(12*day): h[3:7], "bans.log": h[7:]}, 7 * day},
		{"dated, dashed dateformat, all compressed", map[string][]rotLine{
			"bans.log-" + now.Add(-24*day).Format("2006-01-02") + ".gz": h[0:3],
			"bans.log-" + now.Add(-12*day).Format("2006-01-02") + ".gz": h[3:7], "bans.log": h[7:]}, 0},
		{"rotation just happened: live empty", map[string][]rotLine{
			"bans.log.2.gz": h[0:3], "bans.log.1": h[3:], "bans.log": nil}, 7 * day},
		// DEDUP: the same lines in two files are one event each.
		{"copytruncate copy not truncated (.1 = prefix of live)", map[string][]rotLine{
			"bans.log.1": h[0:7], "bans.log": h}, 0},
		{"interrupted compression (.1 and .1.gz both present)", map[string][]rotLine{
			"bans.log.2.gz": h[0:3], "bans.log.1": h[3:7], "bans.log.1.gz": h[3:7], "bans.log": h[7:]}, 0},
		{"same rotation under both naming styles", map[string][]rotLine{
			"bans.log.1": h[0:7], "bans.log-" + date(12*day): h[0:7], "bans.log": h[7:]}, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			for name, ls := range tc.files {
				extra := time.Duration(0)
				if strings.HasSuffix(name, ".gz") {
					extra = tc.gzOld
				}
				rotWrite(t, filepath.Join(dir, name), ls, now, extra)
			}
			got := rotCount(t, filepath.Join(dir, "bans.log"))
			if got != want {
				t.Fatalf("AFTER rotation: count = %d, BEFORE = %d (same history must give the same count)", got, want)
			}
			if (got >= rotThreshold) != wantDecision {
				t.Fatalf("AFTER rotation: permanent-ban decision %v, BEFORE %v", got >= rotThreshold, wantDecision)
			}
		})
	}
}

// TestEscalationRotationBound: a rotated copy whose mtime is older than the period is not
// opened (its events are all older than the period); newer copies are, oldest first.
func TestEscalationRotationBound(t *testing.T) {
	now := time.Now()
	dir := t.TempDir()
	live := filepath.Join(dir, "bans.log")
	day := 24 * time.Hour
	set := func(name string, ago time.Duration) {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte("x\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		mt := now.Add(-ago)
		if err := os.Chtimes(p, mt, mt); err != nil {
			t.Fatal(err)
		}
	}
	set("bans.log", 0)
	set("bans.log.3.gz", 45*day)
	set("bans.log.2.gz", 20*day)
	set("bans.log.1", 6*day)
	set("bans.log.lock", 1*day) // not a rotated copy
	set("bans.log.bak", 1*day)  // not a rotated copy
	got := windowBanLogs(live, now.Add(-rotPeriod))
	var names []string
	for _, p := range got {
		names = append(names, filepath.Base(p))
	}
	if strings.Join(names, " ") != "bans.log.2.gz bans.log.1" {
		t.Fatalf("windowBanLogs = %v, want [bans.log.2.gz bans.log.1] (45-day-old copy not opened, foreign names ignored)", names)
	}
}
