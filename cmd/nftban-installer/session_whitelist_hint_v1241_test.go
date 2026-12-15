// =============================================================================
// NFTBan v1.241 - installer session-whitelist hint tests
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="session_whitelist_hint_v1241_test"
// meta:type="test"
// meta:version="1.1.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-13"
// meta:description="v1.241 UX-OPERATOR-IP-ONLY-SESSION-WHITELISTED-NO-PERMANENT-HINT: the fresh-install summary prints the session-whitelist hint only when a session IP was seeded and has no permanent whitelist.d entry; silent on upgrade, no IP, permanent entry (comment/whitespace forms), and never matches a longer IP or 00-session.conf. Non-regular entries are never read: a symlinked *.conf (to a file outside the directory that lists the IP), a directory named *.conf and a FIFO named *.conf do not silence the hint and never block. Hermetic: temp dirs, documentation IPs, writes nothing outside t.TempDir()."
// meta:input="sessionWhitelistHintLines / report() with temp whitelist.d"
// meta:output="t.Error on mismatch"
// meta:depends="testing"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package main

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

const hintIP = "192.0.2.10" // RFC 5737 documentation address

func writeWL(t *testing.T, dir, name, body string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestSessionWhitelistHint_PrintsWhenOnlySessionEntry(t *testing.T) {
	dir := t.TempDir()
	writeWL(t, dir, "00-session.conf", hintIP+" # expires=2026-12-13T00:30:00Z\n")
	writeWL(t, dir, "99-manual.conf", "192.0.2.100\n198.51.100.0/24\n") // longer IP must not match
	got := sessionWhitelistHintLines("install", hintIP, 30*time.Minute, dir)
	if len(got) != 2 {
		t.Fatalf("want 2 hint lines, got %q", got)
	}
	if !strings.Contains(got[0], "Your SSH address 192.0.2.10 is whitelisted for 30 minutes only") {
		t.Errorf("line 1 wording: %q", got[0])
	}
	if !strings.Contains(got[1], "nftban whitelist add --static 192.0.2.10") {
		t.Errorf("line 2 command: %q", got[1])
	}
}

func TestSessionWhitelistHint_Silent(t *testing.T) {
	cases := []struct {
		name, mode, ip, file, body string
	}{
		{"upgrade", "upgrade", hintIP, "", ""},
		{"no-session-ip", "install", "", "", ""},
		{"permanent-plain", "install", hintIP, "99-manual.conf", hintIP + "\n"},
		{"permanent-comment", "install", hintIP, "50-ops.conf", "  " + hintIP + "#office\n"},
		{"permanent-trailing-text", "install", hintIP, "99-manual.conf", hintIP + " office vpn\n"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			writeWL(t, dir, "00-session.conf", hintIP+"\n")
			if c.file != "" {
				writeWL(t, dir, c.file, c.body)
			}
			if got := sessionWhitelistHintLines(c.mode, c.ip, 30*time.Minute, dir); got != nil {
				t.Errorf("expected silence, got %q", got)
			}
		})
	}
}

// Negative arm: a commented-out permanent entry is NOT permanent, so the hint prints.
func TestSessionWhitelistHint_CommentedEntryIsNotPermanent(t *testing.T) {
	dir := t.TempDir()
	writeWL(t, dir, "99-manual.conf", "# "+hintIP+"\n")
	if got := sessionWhitelistHintLines("install", hintIP, 30*time.Minute, dir); len(got) != 2 {
		t.Fatalf("commented entry must not silence the hint, got %q", got)
	}
}

// report() wiring: COMMITTED fresh install prints the hint; upgrade does not.
func TestSessionWhitelistHint_ReportWiring(t *testing.T) {
	for _, tc := range []struct {
		mode string
		want bool
	}{{"install", true}, {"upgrade", false}} {
		t.Run(tc.mode, func(t *testing.T) {
			dir := t.TempDir()
			origDir, origPD := sessionHintWhitelistDir, globalPhaseData
			t.Cleanup(func() { sessionHintWhitelistDir, globalPhaseData = origDir, origPD })
			sessionHintWhitelistDir = dir
			globalPhaseData = phaseData{sessionWhitelistedIP: hintIP, sessionWhitelistTTL: 30 * time.Minute}

			logPath := filepath.Join(dir, "installer.log")
			log := logging.New(logPath, false)
			sf := state.NewStateFile(dir)
			sf.State = state.StateCommitted
			sf.Mode = tc.mode
			_ = report(sf, log)
			log.Close()
			b, err := os.ReadFile(logPath)
			if err != nil {
				t.Fatal(err)
			}
			has := strings.Contains(string(b), "nftban whitelist add --static "+hintIP)
			if has != tc.want {
				t.Errorf("mode=%s hint present=%v want %v\n%s", tc.mode, has, tc.want, b)
			}
		})
	}
}

// #1704 review: a *.conf that is not a regular file is never read. The symlink points at a file
// OUTSIDE whitelist.d that lists the IP; following it would silence the hint.
func TestSessionWhitelistHint_NonRegularConfIgnored(t *testing.T) {
	outside := t.TempDir()
	writeWL(t, outside, "elsewhere.conf", hintIP+"\n")
	dir := t.TempDir()
	writeWL(t, dir, "00-session.conf", hintIP+"\n")
	if err := os.Symlink(filepath.Join(outside, "elsewhere.conf"), filepath.Join(dir, "50-link.conf")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(dir, "60-dir.conf"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(filepath.Join(dir, "70-fifo.conf"), 0o600); err != nil {
		t.Fatal(err)
	}
	done := make(chan []string, 1)
	go func() { done <- sessionWhitelistHintLines("install", hintIP, 30*time.Minute, dir) }()
	select {
	case got := <-done:
		if len(got) != 2 {
			t.Fatalf("a symlinked/non-regular *.conf silenced the hint: %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the reader blocked on a non-regular *.conf (FIFO)")
	}
	// Control: the same content as a regular file in the directory does silence it.
	writeWL(t, dir, "80-real.conf", hintIP+"\n")
	if got := sessionWhitelistHintLines("install", hintIP, 30*time.Minute, dir); got != nil {
		t.Fatalf("control: a regular permanent entry must silence the hint, got %q", got)
	}
	if fh := sessionHintOpenRegular(filepath.Join(dir, "50-link.conf")); fh != nil {
		_ = fh.Close()
		t.Error("sessionHintOpenRegular opened a symlink")
	}
}
