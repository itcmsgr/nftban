// =============================================================================
// NFTBan v1.239 - LoginMon journal entries without SYSLOG_IDENTIFIER
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_journal_no_identifier_v1239_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Live replay finding on #1597 (srv2, 24 h journal): dovecot's auth worker logs PAM failures with NO SYSLOG_IDENTIFIER (MESSAGE 'auth worker: PASSV: pam_unix(dovecot:auth): authentication failure; logname=<x> uid=<x> euid=<x> tty=<x> ruser=<x> rhost=<IP>', all 26 of 26, _SYSTEMD_UNIT=dovecot.service, _EXE=/usr/libexec/dovecot/auth, _UID=0). The v1.239 reader dropped them silently. Asserts: such an entry selects the parser by its TRUSTED _EXE name ('auth'), passes provenance and scores dovecot_pam_fail (5 entries at 9 points reach the existing threshold 45, one ban; owner 2026-12-09, was 3 at 15); an entry with no identifier and an untrusted _EXE (/tmp) never scores and is counted once as untagged_auth_line; an unrelated entry without identifier is not counted; the PAM phrase is accepted after up to 3 server labels (each <=40 bytes, no '=', '(' or ':'), never after a label carrying '=' or '(' or after 4 labels, and two rhost= stay ambiguous. In-memory unit test, documentation-range addresses (RFC 5737), no traffic, no firewall change."
// meta:inventory.files="internal/loginmon/journal_provenance.go,internal/loginmon/module.go,internal/loginmon/detector/mail.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// noIdentEntry builds a journalctl -o json record WITHOUT SYSLOG_IDENTIFIER.
func noIdentEntry(t *testing.T, msg string, trusted map[string]string) string {
	t.Helper()
	e := map[string]string{"MESSAGE": msg, "_PID": "5151", "__CURSOR": "s=x;i=2"}
	for k, v := range trusted {
		e[k] = v
	}
	b, err := json.Marshal(e)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// pamAuthWorkerMsg is the exact srv2 shape (all 26 of 26 entries, values masked there):
// "auth worker: PASSV: pam_unix(dovecot:auth): authentication failure; logname=<x> uid=<x>
// euid=<x> tty=<x> ruser=<x> rhost=<IP>". Masked values filled with neutral ones.
func pamAuthWorkerMsg(ip string) string {
	return "auth worker: PASSV: pam_unix(dovecot:auth): authentication failure; logname=x uid=0 euid=0 tty=dovecot ruser=x rhost=" + ip
}

// srv2 shape: scored through the trusted _EXE name, provenance confirmed, one ban.
func TestJournalNoIdentifier_DovecotAuthWorkerPAMScores(t *testing.T) {
	const P = "203.0.113.91"
	m, bl := attrModule(t)
	// v1.240 (owner 2026-12-05): the PAM line scores only when it is the only Dovecot source
	// nftband reads (e.g. log_path=/dev/stderr); while Dovecot's own summary is readable it is
	// a 0-point detection (mail_sources_v1240_test.go). This scenario is the PAM-only case.
	m.registry.SetDovecotPamOnly(true)
	prov0 := errCount(t, "provenance_unconfirmed")
	unt0 := errCount(t, "untagged_auth_line")
	srv2 := map[string]string{"_UID": "0", "_EXE": "/usr/libexec/dovecot/auth", "_SYSTEMD_UNIT": "dovecot.service"}
	for i := 0; i < 5; i++ { // 5 x dovecot_pam_fail (9, owner 2026-12-09) = existing threshold 45
		feedJournal(m, noIdentEntry(t, pamAuthWorkerMsg(P), srv2))
	}
	if got := waitBan(bl, P, 2*time.Second); got != 1 {
		t.Fatalf("dovecot auth-worker PAM entries without SYSLOG_IDENTIFIER: %d bans of %s, want 1", got, P)
	}
	if d := errCount(t, "provenance_unconfirmed") - prov0; d != 0 {
		t.Fatalf("provenance_unconfirmed rose by %v for genuine dovecot entries", d)
	}
	if d := errCount(t, "untagged_auth_line") - unt0; d != 0 {
		t.Fatalf("untagged_auth_line rose by %v for entries named by their trusted _EXE", d)
	}
}

// No identifier and no trusted _EXE: never scores; counted once per auth line only.
func TestJournalNoIdentifier_UntrustedExeCountedNotScored(t *testing.T) {
	const S = "198.51.100.91"
	m, bl := attrModule(t)
	unt0 := errCount(t, "untagged_auth_line")
	for i := 0; i < 3; i++ {
		feedJournal(m, noIdentEntry(t, pamAuthWorkerMsg(S), map[string]string{"_UID": "1000", "_EXE": "/tmp/auth"}))
	}
	time.Sleep(30 * time.Millisecond)
	if bl.count(S) != 0 || tracked(m, S) {
		t.Fatalf("entry without identifier and with an untrusted _EXE scored %s", S)
	}
	if d := errCount(t, "untagged_auth_line") - unt0; d != 3 {
		t.Fatalf("untagged_auth_line rose by %v, want 3 (once per auth entry)", d)
	}
	// An unrelated entry without identifier is normal traffic: not counted.
	unt1 := errCount(t, "untagged_auth_line")
	feedJournal(m, noIdentEntry(t, "worker: cache flushed", map[string]string{"_UID": "1000", "_EXE": "/tmp/x"}))
	if d := errCount(t, "untagged_auth_line") - unt1; d != 0 {
		t.Fatalf("an unrelated entry without identifier was counted (%v)", d)
	}
}

// Parser level: the PAM phrase after up to 3 server labels; never after a label with '=' or
// '(', never after 4 labels, and the peer is still the ONLY rhost=.
func TestDovecotPAM_AfterProcessLabel(t *testing.T) {
	r := detector.NewRegistry()
	ok := r.DetectFrom(detector.SourceJournal, []byte("auth[5151]: "+pamAuthWorkerMsg("203.0.113.92")))
	if !ok.Matched || ok.Verdict.IP.String() != "203.0.113.92" || ok.Verdict.Reason != detector.ReasonDovecotPamFail {
		t.Fatalf("auth-worker PAM line: %+v, want dovecot_pam_fail for 203.0.113.92", ok)
	}
	for _, l := range []string{
		"auth[5151]: auth worker: x=y: pam_unix(dovecot:auth): authentication failure; ruser= rhost=198.51.100.92",
		"auth[5151]: auth worker: pam(u,1.2.3.4): pam_unix(dovecot:auth): authentication failure; ruser= rhost=198.51.100.92",
		"auth[5151]: a: b: c: d: pam_unix(dovecot:auth): authentication failure; ruser= rhost=198.51.100.92",
	} {
		if bad := r.DetectFrom(detector.SourceJournal, []byte(l)); bad.Matched {
			t.Fatalf("PAM phrase after a refused label sequence must not be a verdict: %+v\n  %s", bad, l)
		}
	}
	amb := r.DetectFrom(detector.SourceJournal, []byte("auth[5151]: auth worker: PASSV: pam_unix(dovecot:auth): authentication failure; logname=x uid=0 euid=0 tty=dovecot ruser=rhost=198.51.100.93 rhost=203.0.113.93"))
	if amb.Matched || amb.Reject != detector.RejectAmbiguousPeer {
		t.Fatalf("two rhost= after the labels must be ambiguous: %+v", amb)
	}
}
