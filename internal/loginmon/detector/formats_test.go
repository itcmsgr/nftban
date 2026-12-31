// =============================================================================
// NFTBan v1.243 - Tests: the table of supported formats
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: Every format has its rule and its examples, every example gives the right result, and a format without a rule never scores.
//
// meta:name="detector_formats_test"
// meta:type="test"
// meta:version="1.243.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Each entry of Formats is checked alone with a clear message. A format without an entry, or an entry without a line that counts, without a hostile line for a field that a client can influence, or without a line that is no failure, is an error; every sshd format needs a hostile user name and a hostile service name. A verdict without a rule for its source is refused by the registry. A broken entry is reported by the self-test."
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

import (
	"net/netip"
	"regexp"
	"slices"
	"strings"
	"testing"
)

var formatField = regexp.MustCompile(`\{([^}]+)\}`)

// formatGaps says what an entry of the table does not have.
func formatGaps(f Format) (gaps []string) {
	need := func(ok bool, what string) {
		if !ok {
			gaps = append(gaps, what)
		}
	}
	need(f.ID > FormatNone && f.ID < formatCount && f.ID.String() != "", "name")
	need(f.Program != "" && f.Service != "" && f.Form != "" && f.Address != "", "rule")
	need(len(f.Count) > 0, "line that counts")
	need(len(f.Other) > 0, "line that is no failure")
	hostile := map[string]bool{}
	for _, e := range f.Hostile {
		hostile[e.What] = true
		need(strings.Contains(e.Line, "198.51.100.77") && e.IP != "198.51.100.77", "hostile address: "+e.Line)
	}
	fields := formatField.FindAllStringSubmatch(f.Form, -1)
	need(len(fields) > 0, "field of a client")
	for _, m := range fields {
		need(hostile[m[1]], "hostile "+m[1])
	}
	if f.Service == "ssh" {
		need(hostile["user name"], "hostile user name")
		need(hostile["service name"], "hostile service name")
	}
	return gaps
}

func TestFormats(t *testing.T) {
	r := NewRegistry()
	r.SetDovecotPamOnly(true) // the PAM line scores only then
	type key struct {
		id  FormatID
		src Source
	}
	seen := map[key]bool{}
	for _, f := range Formats {
		k := key{f.ID, f.Source}
		if seen[k] {
			t.Errorf("%s on %s is in the table twice", f.ID, f.Source)
		}
		seen[k] = true
		if gaps := formatGaps(f); gaps != nil {
			t.Errorf("%s on %s has no %s", f.ID, f.Source, strings.Join(gaps, ", no "))
		}
		for _, e := range f.Count {
			res := r.DetectFrom(f.Source, []byte(e.Line))
			v := res.Verdict
			if !res.Matched || v.Success || v.IP.String() != e.IP {
				t.Errorf("%s on %s, %s: matched=%v reject=%d ip=%s, want %s\n  %s", f.ID, f.Source, e.What, res.Matched, res.Reject, v.IP, e.IP, e.Line)
			} else if v.Format != f.ID || v.Service != f.Service || v.AlertOnly != f.AlertOnly || v.ScoreDelta <= 0 {
				t.Errorf("%s on %s, %s: %+v", f.ID, f.Source, e.What, v)
			}
		}
		for _, e := range f.Hostile {
			res := r.DetectFrom(f.Source, []byte(e.Line))
			if res.Matched != (e.IP != "") || res.Matched && (res.Verdict.IP.String() != e.IP || res.Verdict.Success) {
				t.Errorf("%s on %s, hostile %s: matched=%v ip=%s, want %q\n  %s", f.ID, f.Source, e.What, res.Matched, res.Verdict.IP, e.IP, e.Line)
			}
		}
		for _, line := range f.Other {
			if res := r.DetectFrom(f.Source, []byte(line)); res.Matched && !res.Verdict.Success {
				t.Errorf("%s on %s: a line that is no failure gives %s\n  %s", f.ID, f.Source, res.Verdict.IP, line)
			}
		}
	}
	for id := FormatNone + 1; id < formatCount; id++ {
		if formatSources[id] == 0 {
			t.Errorf("format %d (%s) has no entry", id, id)
		}
	}
	if bad := SelfTest(); bad != nil {
		t.Errorf("self-test: %v", bad)
	}
}

// The check of the table is not empty: an entry that lost one of its parts is reported.
func TestFormats_AMissingExampleIsReported(t *testing.T) {
	for name, lose := range map[string]func(*Format){
		"line that counts":        func(f *Format) { f.Count = nil },
		"line that is no failure": func(f *Format) { f.Other = nil },
		"hostile user name": func(f *Format) {
			f.Hostile = slices.DeleteFunc(slices.Clone(f.Hostile), func(e Example) bool { return e.What == "user name" })
		},
		"hostile service name": func(f *Format) {
			f.Hostile = slices.DeleteFunc(slices.Clone(f.Hostile), func(e Example) bool { return e.What == "service name" })
		},
		"rule": func(f *Format) { f.Address = "" },
		"name": func(f *Format) { f.ID = FormatNone },
	} {
		f := Formats[0]
		lose(&f)
		if gaps := formatGaps(f); !slices.Contains(gaps, name) {
			t.Errorf("no %s: reported %q", name, gaps)
		}
	}
}

// fixedDetector gives the same verdict for every line of every source.
type fixedDetector struct{ v Verdict }

func (d fixedDetector) Name() string                       { return "fixed" }
func (d fixedDetector) Detect([]byte) (Verdict, bool)      { return d.v, true }
func (d fixedDetector) accepts(Source) bool                { return true }
func (d fixedDetector) detectSource(Source, []byte) Result { return matched(d.v) }

// Only a format with a rule for the source of the line leaves the registry as a failure.
func TestFormats_WithoutARuleNothingScores(t *testing.T) {
	v := Verdict{IP: netip.MustParseAddr("203.0.113.10"), Reason: ReasonGenericAuthFail, ScoreDelta: 100, Service: "x"}
	for src := SourceNone; src < SourceCount; src++ {
		for id := FormatNone; id <= formatCount; id++ {
			v.Format = id
			res := (&Registry{detectors: []Detector{fixedDetector{v}}}).DetectFrom(src, []byte("x"))
			if want := slices.ContainsFunc(Formats, func(f Format) bool { return f.ID == id && f.Source == src }); res.Matched != want || !want && res.Reject != RejectUnsupportedForm {
				t.Errorf("%s on %s: %+v, want a verdict: %v", id, src, res, want)
			}
		}
	}
	if SourceCount > 32 {
		t.Error("formatSources has one bit for each source, at most 32")
	}
}

// Lines of the supported programs that have no rule, each with an address at the usual place.
func TestFormats_LinesOutsideTheTable(t *testing.T) {
	r := NewRegistry()
	for _, c := range []struct {
		src    Source
		line   string
		reject Reject
	}{
		{SourceJournal, "sshd[1]: Failed none for invalid user x from 203.0.113.10 port 22 ssh2", RejectNone},
		{SourceJournal, "sshd[1]: Failed keyboard-interactive/pam for invalid user x from 203.0.113.10 port 22 ssh2", RejectNone},
		{SourceJournal, "sshd[1]: Connection closed by invalid user x 203.0.113.10 port 22 [preauth]", RejectNone},
		{SourcePleskPanel, "[2026-12-02 12:54:28.323] 1:2 ERR [panel] Invalid request from IP 203.0.113.10", RejectNone},
		{SourcePleskPanel, "[2026-12-02 12:54:28.323] 1:2 ERR [panel] Invalid login from IP 203.0.113.10", RejectUnsupportedForm},
	} {
		if res := r.DetectFrom(c.src, []byte(c.line)); res.Matched || res.Reject != c.reject {
			t.Errorf("%+v, want reject %d\n  %s", res, c.reject, c.line)
		}
	}
}

// sshd cuts the reason of "Disconnecting" at 100 characters: a longer hostile line is no real one.
func TestFormats_HostileServiceNameFitsTheReason(t *testing.T) {
	for _, f := range Formats {
		for _, e := range f.Hostile {
			if e.What != "service name" {
				continue
			}
			_, reason, ok := strings.Cut(e.Line, " port 2222: ")
			if reason = strings.TrimSuffix(reason, " [preauth]"); !ok || len(reason) > 100 {
				t.Errorf("%s: %d characters: %q", f.ID, len(reason), reason)
			}
		}
	}
}

func TestFormats_DocumentationAddressesOnly(t *testing.T) {
	v4 := regexp.MustCompile(`\b\d{1,3}(\.\d{1,3}){3}\b`)
	doc := regexp.MustCompile(`^(192\.0\.2|198\.51\.100|203\.0\.113)\.|^0\.0\.0\.0$`)
	for _, f := range Formats {
		lines := slices.Clone(f.Other)
		for _, e := range slices.Concat(f.Count, f.Hostile) {
			lines = append(lines, e.Line)
		}
		for _, l := range lines {
			for _, a := range v4.FindAllString(l, -1) {
				if !doc.MatchString(a) {
					t.Errorf("%s: %s in %s", f.ID, a, l)
				}
			}
		}
	}
}

func TestSelfTest_ReportsABrokenFormat(t *testing.T) {
	f := Formats[0]
	f.Count = []Example{{f.Count[0].What, f.Count[0].Line, "192.0.2.99"}}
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
			if sd, ok := d.(sourceDetector); ok && sd.accepts(s) && !have[s] {
				t.Errorf("source %s is accepted by %s and has no format", s, d.Name())
			}
		}
	}
}

// The examples of the table through the registry, and the start of nftband.
func BenchmarkFormats_Count(b *testing.B) {
	r := NewRegistry()
	for i := 0; i < b.N; i++ {
		for _, f := range Formats {
			r.DetectFrom(f.Source, []byte(f.Count[0].Line))
		}
	}
}

func BenchmarkSelfTest(b *testing.B) {
	for i := 0; i < b.N; i++ {
		SelfTest()
	}
}
