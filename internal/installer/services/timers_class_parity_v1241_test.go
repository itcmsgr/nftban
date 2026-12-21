// =============================================================================
// NFTBan v1.241 - Timer class parity: CLI class map vs installer lists (row 511)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-services-timers-class-parity-v1241-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-21"
// meta:description="cli/lib/nftban/cli/cmd_timers.sh TIMER_CLASS is the CLI copy of this package's classification (no binary exposes it). Pins: every allKnownTimers entry has exactly one class; class core == coreTimers; class panel == optionalTimers; no other name is classed; no core/panel timer is opt-in; nftban-update-check.timer is opt-in (v1.241 owner policy)."
// meta:inventory.files="cli/lib/nftban/cli/cmd_timers.sh"
// meta:inventory.privileges="none"
// =============================================================================
package services

import (
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"testing"
)

func cliTimerClasses(t *testing.T) map[string]string {
	t.Helper()
	_, filename, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("runtime.Caller(0) failed")
	}
	src := filepath.Join(filepath.Dir(filename), "..", "..", "..", "cli", "lib", "nftban", "cli", "cmd_timers.sh")
	data, err := os.ReadFile(src)
	if err != nil {
		t.Fatalf("read %s: %v", src, err)
	}
	text := string(data)
	loc := regexp.MustCompile(`(?m)^declare -g?A TIMER_CLASS=\(`).FindStringIndex(text)
	start := -1
	if loc != nil {
		start = loc[0]
	}
	if start < 0 {
		t.Fatal("TIMER_CLASS block not found in cmd_timers.sh")
	}
	end := strings.Index(text[start:], "\n)")
	if end < 0 {
		t.Fatal("TIMER_CLASS block not closed")
	}
	re := regexp.MustCompile(`\["([^"]+)"\]="([^"]+)"`)
	out := map[string]string{}
	for _, m := range re.FindAllStringSubmatch(text[start:start+end], -1) {
		if _, dup := out[m[1]]; dup {
			t.Errorf("%s classed twice", m[1])
		}
		out[m[1]] = m[2]
	}
	return out
}

func sortedOfClass(classes map[string]string, cls string) []string {
	var out []string
	for n, c := range classes {
		if c == cls {
			out = append(out, n)
		}
	}
	sort.Strings(out)
	return out
}

func sortedCopy(in []string) []string {
	out := append([]string(nil), in...)
	sort.Strings(out)
	return out
}

func TestTimerClassParityWithInstaller(t *testing.T) {
	classes := cliTimerClasses(t)

	known := map[string]bool{}
	for _, n := range allKnownTimers {
		known[n] = true
		if _, ok := classes[n]; !ok {
			t.Errorf("%s (allKnownTimers) has no class in cmd_timers.sh TIMER_CLASS", n)
		}
	}
	for n, c := range classes {
		if !known[n] {
			t.Errorf("TIMER_CLASS names %s (%s), which is not a shipped timer (allKnownTimers)", n, c)
		}
		switch c {
		case "core", "panel", "opt-in", "other":
		default:
			t.Errorf("%s has unknown class %q", n, c)
		}
	}
	if got, want := sortedOfClass(classes, "core"), sortedCopy(coreTimers); strings.Join(got, ",") != strings.Join(want, ",") {
		t.Errorf("class core = %v, coreTimers = %v", got, want)
	}
	if got, want := sortedOfClass(classes, "panel"), sortedCopy(optionalTimers); strings.Join(got, ",") != strings.Join(want, ",") {
		t.Errorf("class panel = %v, optionalTimers = %v", got, want)
	}
	if classes["nftban-update-check.timer"] != "opt-in" {
		t.Errorf("nftban-update-check.timer class = %q, want opt-in (v1.241 owner policy)", classes["nftban-update-check.timer"])
	}
}
