// =============================================================================
// NFTBan v1.243 - Tests: the table of supported formats
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: Every format gives its address, refuses what a client typed, and every detector reason has a format.
//
// meta:name="detector_formats_test"
// meta:type="test"
// meta:version="1.243.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Each entry of Formats is checked alone with a clear message; the verdict service equals the entry; a broken entry is reported by the self-test; every reason that a detector can give has a format or is named here with its cause."
//
// meta:inventory.files="formats_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package detector

import "testing"

func TestFormats(t *testing.T) {
	r := NewRegistry()
	seen := map[string]bool{}
	for _, f := range Formats {
		if f.ID == "" || seen[f.ID] || f.Rule == "" || f.Client == "" || f.Other == "" || f.Hostile == "" {
			t.Errorf("%q: name twice or an empty field", f.ID)
		}
		seen[f.ID] = true
		res := r.DetectFrom(f.Source, []byte(f.Line))
		if !res.Matched || res.Verdict.IP.String() != f.IP {
			t.Errorf("%s failure: matched=%v ip=%s, want %s", f.ID, res.Matched, res.Verdict.IP, f.IP)
		} else if res.Verdict.Service != f.Service || res.Verdict.AlertOnly != f.AlertOnly {
			t.Errorf("%s: service=%q alert_only=%v", f.ID, res.Verdict.Service, res.Verdict.AlertOnly)
		}
		if res = r.DetectFrom(f.Source, []byte(f.Hostile)); (f.HostileIP == "") == res.Matched || res.Matched && res.Verdict.IP.String() != f.HostileIP {
			t.Errorf("%s hostile: matched=%v ip=%s, want %q", f.ID, res.Matched, res.Verdict.IP, f.HostileIP)
		}
		if res = r.DetectFrom(f.Source, []byte(f.Other)); res.Matched && !res.Verdict.Success {
			t.Errorf("%s: a line that is no failure gives %s", f.ID, res.Verdict.IP)
		}
	}
	if bad := SelfTest(); bad != nil {
		t.Errorf("self-test: %v", bad)
	}
}

func TestSelfTest_ReportsABrokenFormat(t *testing.T) {
	f := Formats[0]
	f.IP = "192.0.2.99"
	if bad := selfTest(NewRegistry(), []Format{f}); len(bad["ssh"]) != 1 {
		t.Errorf("a wrong result is not reported: %v", bad)
	}
}

// Every source that a detector accepts has a format.
func TestFormats_EverySourceIsCovered(t *testing.T) {
	have := map[Source]bool{}
	for _, f := range Formats {
		have[f.Source] = true
	}
	r := NewRegistry()
	for s := SourceNone; s < SourceCount; s++ {
		for _, d := range r.detectors {
			if sd, ok := d.(sourceDetector); ok && sd.accepts(s) && !have[s] && s != SourcePostfixFile { // same lines as postfix_sasl
				t.Errorf("source %s is accepted by %s and has no format", s, d.Name())
			}
		}
	}
}
