// =============================================================================
// NFTBan v1.239.1 O3 - Suricata at /usr/sbin (EPEL) is found by the daemon
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// =============================================================================
package loginmon

import (
	"os"
	"path/filepath"
	"testing"
)

// v1.239.0 RC R1 (Rocky 9) / R2 (Rocky 10): EPEL installs /usr/sbin/suricata, the daemon
// stat'ed only /usr/bin/suricata, so with the service running and a stale EVE file the
// availability score was 1 (< 2) and `auto` resolved to classic while `nftban modes` said
// hybrid. This drives the REAL checkSuricataAvailable + detectMode: the executable exists
// only at the second candidate ("/usr/sbin"), `systemctl is-active suricata` succeeds
// (fake on PATH), no EVE file. In-memory, no service, no traffic.
func TestSuricataAtSbin_AutoResolvesHybrid(t *testing.T) {
	dir := t.TempDir()
	usrBin := filepath.Join(dir, "usr-bin-suricata")   // absent (as on EL)
	usrSbin := filepath.Join(dir, "usr-sbin-suricata") // present (EPEL)
	if err := os.WriteFile(usrSbin, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	fakeBin := filepath.Join(dir, "bin")
	if err := os.Mkdir(fakeBin, 0o755); err != nil {
		t.Fatal(err)
	}
	// systemctl is-active suricata → 0 ; nothing named "suricata" on PATH.
	if err := os.WriteFile(filepath.Join(fakeBin, "systemctl"), []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", fakeBin)

	saved := suricataBinCandidates
	t.Cleanup(func() { suricataBinCandidates = saved })

	// Control: the v1.239.0 rule (first candidate only) → unavailable → auto = classic.
	suricataBinCandidates = []string{usrBin}
	m := New()
	m.mode = ModeAuto
	m.suricataAvail = m.checkSuricataAvailable()
	if m.suricataAvail {
		t.Fatalf("control: with only %s checked, Suricata must be unavailable (score 1: service only)", usrBin)
	}
	if got := m.detectMode(); got != ModeClassic {
		t.Fatalf("control: detectMode = %q, want classic", got)
	}

	// Fix: the second candidate (/usr/sbin) is found → available → auto = hybrid.
	suricataBinCandidates = []string{usrBin, usrSbin}
	if p, ok := findSuricataBinary(); !ok || p != usrSbin {
		t.Fatalf("findSuricataBinary = %q,%v; want %q,true", p, ok, usrSbin)
	}
	m2 := New()
	m2.mode = ModeAuto
	m2.suricataAvail = m2.checkSuricataAvailable()
	if !m2.suricataAvail {
		t.Fatal("binary at the /usr/sbin candidate + service active: Suricata must be available")
	}
	if got := m2.detectMode(); got != ModeHybrid {
		t.Fatalf("detectMode = %q, want hybrid (auto + Suricata available)", got)
	}
}

// The shipped order is the one the shell rule uses (lib/suricata_binary.sh).
func TestSuricataBinCandidates_ShippedOrder(t *testing.T) {
	want := []string{"/usr/bin/suricata", "/usr/sbin/suricata"}
	if len(suricataBinCandidates) != len(want) {
		t.Fatalf("candidates = %v, want %v", suricataBinCandidates, want)
	}
	for i := range want {
		if suricataBinCandidates[i] != want[i] {
			t.Fatalf("candidates = %v, want %v", suricataBinCandidates, want)
		}
	}
}

// A non-executable file at a candidate is not Suricata.
func TestFindSuricataBinary_NotExecutable(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "suricata")
	if err := os.WriteFile(p, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+"/none")
	saved := suricataBinCandidates
	t.Cleanup(func() { suricataBinCandidates = saved })
	suricataBinCandidates = []string{p}
	if got, ok := findSuricataBinary(); ok {
		t.Fatalf("non-executable %s accepted as %q", p, got)
	}
}
