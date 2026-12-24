// =============================================================================
// NFTBan v1.241 - Exim failed-login line: the peer is never client text
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_detector_exim_peer_v1241_test"
// meta:type="test"
// meta:version="1.241.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Exim failed-login line: another line that carries the phrase in client text gives no verdict; a HELO that can be read in two ways gives no verdict; genuine lines in every header and host form keep the peer. In-memory unit test, documentation-range addresses, no traffic, no firewall change."
// meta:inventory.files="internal/loginmon/detector/mail.go,internal/loginmon/pipeline/parser/exim/exim.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package detector

import (
	"strings"
	"testing"
)

func TestEximPeer_NeverClientText(t *testing.T) {
	const h = "2026-12-02 12:30:05 "
	const f = "login authenticator failed for "
	const e = ": 535 Incorrect authentication data"
	for _, peer := range []string{attrP, attrP6} {
		for _, s := range []string{attrS, attrS6} {
			for name, l := range map[string]string{
				"command-argument":      h + "ETRN authenticator failed for [" + s + "] received from H=(x) [" + peer + "]",
				"command-argument-full": h + "ETRN authenticator failed for [" + s + "]:4" + e + " received from H=(x) [" + peer + "]:9",
				"command-lower-case":    h + "etrn authenticator failed for (h) [" + s + "]" + e + " received from [" + peer + "]",
				"command-with-word":     h + "ETRN login authenticator failed for [" + s + "]" + e + " received from [" + peer + "]",
				"helo-closed":           h + f + "(a) [" + s + "]" + e + ") [" + peer + "]:40000" + e,
				"helo-closed-H":         h + f + "H=(a) [" + s + "]) [" + peer + "]:40000" + e,
				"helo-closed-name":      h + f + "H=mail.example.test (a) [" + s + "]) [" + peer + "]:40000" + e,
				"line-cut":              h + f + "(a) [" + s + "]" + e + strings.Repeat("x", 4096),
			} {
				for _, src := range []Source{SourceEximMainlog, SourceJournal} {
					line := l
					if src == SourceJournal {
						line = "exim[7]: " + l
					}
					want := "" // no verdict
					if name == "helo-closed-H" || name == "helo-closed-name" {
						want = peer // only one address stands where Exim writes the peer
					}
					got := ""
					if r := NewRegistry().DetectFrom(src, []byte(line)); r.Matched {
						got = r.Verdict.IP.String()
					}
					if got != want {
						t.Errorf("%s source %d: ip=%q, want %q", name, src, got, want)
					}
				}
			}
		}
	}
}

func TestEximPeer_GenuineFormsKeepThePeer(t *testing.T) {
	heads := []string{"", "2026-12-02 12:30:05 ", "2026-12-02 12:30:05.123 ", "2026-12-02 12:30:05 +0200 ", "2026-12-02 12:30:05 [1234] ", "2026-12-02 12:30:05.123 -0500 [1234] "}
	names := []string{"login", "dovecot_plain", "PLAIN", "my_authenticator"}
	for _, peer := range []string{attrP, attrP6} {
		hosts := []string{
			"[" + peer + "]", "(h) [" + peer + "]", "H=(h) [" + peer + "]", "mail.example.test [" + peer + "]",
			"H=mail.example.test (h) [" + peer + "]", "([" + attrS + "]) [" + peer + "]",
			"(h (" + attrS + ") x) [" + peer + "]", "(h(h) [" + peer + "]", "([IPv6:" + attrS6 + "]) [" + peer + "]",
		}
		for _, head := range heads {
			for _, n := range names {
				for _, host := range hosts {
					for _, tail := range []string{": 535 Incorrect authentication data", ":4242 I=[192.0.2.1]:587 U=x: 535 Incorrect authentication data (set_id=a [" + attrS + "])"} {
						l := head + n + " authenticator failed for " + host + tail
						r := NewRegistry().DetectFrom(SourceEximMainlog, []byte(l))
						if !r.Matched || r.Verdict.IP.String() != peer || r.Verdict.Reason != ReasonEximAuthFail || r.Verdict.ScoreDelta != scoreDovecotFailure {
							t.Fatalf("matched=%v ip=%s reject=%d, want %s\n  %s", r.Matched, r.Verdict.IP, r.Reject, peer, l)
						}
					}
				}
			}
		}
	}
}
