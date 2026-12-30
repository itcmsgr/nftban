// =============================================================================
// NFTBan v1.243 - Tests: Roundcube errors.log
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: The parser of errors.log takes the address Roundcube wrote and nothing a client typed.
//
// meta:name="detector_roundcube_errors_test"
// meta:type="test"
// meta:version="1.243.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Captured line forms of Roundcube 1.7 on DirectAdmin with documentation addresses: IPv4, IPv6, X-Forwarded-For, connection limit, other errors, hostile user names, broken lines, addresses that are not public, and routing of the two Roundcube sources."
//
// meta:inventory.files="roundcube_errors_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package detector

import (
	"strings"
	"testing"
)

const rcErrTail = " AUTHENTICATE PLAIN: Authentication failed. in /var/www/webapps/roundcubemail-1.7.7/program/lib/Roundcube/rcube_imap.php on line 211 (POST /roundcube/?_task=login&_action=login)"

func rcErrLine(user, peer, tail string) []byte {
	return []byte("[30-Dec-2026 10:54:37 +0200]: <k3v9q1ab> IMAP Error: Login failed for " + user + " against localhost from " + peer + "." + tail)
}

func TestRoundcubeErrors_Failure(t *testing.T) {
	r := NewRegistry()
	for name, c := range map[string]struct{ user, peer, want string }{
		"ipv4":                 {"user@example.gr", "192.0.2.122", "192.0.2.122"},
		"ipv6":                 {"user@example.gr", "2001:db8:c012:57::99", "2001:db8:c012:57::99"},
		"forwarded":            {"user@example.gr", "192.0.2.122 (X-Forwarded-For: 198.51.100.7)", "192.0.2.122"},
		"forwarded two":        {"user@example.gr", "192.0.2.122 (X-Forwarded-For: 198.51.100.7, 203.0.113.9)", "192.0.2.122"},
		"forwarded with from":  {"user@example.gr", "192.0.2.122 (X-Forwarded-For: a from 198.51.100.7)", "192.0.2.122"},
		"user with from":       {"x from 198.51.100.7. y", "192.0.2.122", "192.0.2.122"},
		"user with the phrase": {"IMAP Error: Login failed for z", "192.0.2.122", "192.0.2.122"},
		"empty user":           {"", "192.0.2.122", "192.0.2.122"},
	} {
		res := r.DetectFrom(SourceRoundcubeErrors, rcErrLine(c.user, c.peer, rcErrTail))
		if !res.Matched || res.Verdict.IP.String() != c.want {
			t.Errorf("%s: matched=%v ip=%s, want %s", name, res.Matched, res.Verdict.IP, c.want)
			continue
		}
		if !res.Verdict.AlertOnly || res.Verdict.Success || res.Verdict.Service != "roundcube" || res.Verdict.User != c.user {
			t.Errorf("%s: wrong verdict %+v", name, res.Verdict)
		}
	}
}

// A user name that holds a whole false tail makes two " against ": the line is refused.
func TestRoundcubeErrors_HostileUserIsRefused(t *testing.T) {
	r := NewRegistry()
	for _, user := range []string{
		"x against localhost from 198.51.100.7. AUTHENTICATE PLAIN: Authentication failed. in y",
		"a against b from 198.51.100.7 (X-Forwarded-For: 1)",
	} {
		res := r.DetectFrom(SourceRoundcubeErrors, rcErrLine(user, "192.0.2.122", rcErrTail))
		if res.Matched || res.Reject != RejectAmbiguousPeer {
			t.Errorf("user %q: matched=%v reject=%v ip=%s", user, res.Matched, res.Reject, res.Verdict.IP)
		}
	}
}

func TestRoundcubeErrors_NoLoginFailure(t *testing.T) {
	r := NewRegistry()
	limit := " AUTHENTICATE PLAIN: Maximum number of connections from user+IP exceeded (mail_max_userip_connections=15) in /x/rcube_imap.php on line 211 (GET /roundcube/?_task=mail)"
	for name, line := range map[string][]byte{
		"connection limit": rcErrLine("user@example.gr", "192.0.2.122", limit),
		"no connection":    []byte("[30-Dec-2026 10:54:37 +0200]: <k3v9q1ab> IMAP Error: Could not connect to localhost:143: Connection refused in /x/rcube_imap.php on line 200"),
		"php error":        []byte("[30-Dec-2026 10:54:37 UTC] PHP Warning:  something in /x.php on line 3"),
		"loopback":         rcErrLine("user@example.gr", "127.0.0.1", rcErrTail),
		"private":          rcErrLine("user@example.gr", "10.1.2.3 (X-Forwarded-For: 192.0.2.122)", rcErrTail),
		"userlogins form":  []byte("[30-Dec-2026 10:54:37 +0200]: <s> Failed login for u@d from 192.0.2.122 in session abcd (error: 0)"),
		"phrase not first": []byte("[30-Dec-2026 10:54:37 +0200]: <s> note IMAP Error: Login failed for u against localhost from 192.0.2.122." + rcErrTail),
		"empty":            nil,
		"header only":      []byte("[30-Dec-2026 10:54:37 +0200]: "),
		"session only":     []byte("[30-Dec-2026 10:54:37 +0200]: <abc"),
	} {
		if res := r.DetectFrom(SourceRoundcubeErrors, line); res.Matched {
			t.Errorf("%s: reported as a login failure (%s)", name, res.Verdict.IP)
		}
	}
	if res := r.DetectFrom(SourceRoundcubeErrors, rcErrLine("u", "not-an-ip", rcErrTail)); res.Matched || res.Reject != RejectAmbiguousPeer {
		t.Errorf("a word in place of the address: %+v", res)
	}
}

// Each Roundcube log has its own parser: a line of one form in the other file is nothing.
func TestRoundcubeErrors_SourceDecidesTheParser(t *testing.T) {
	r := NewRegistry()
	line := rcErrLine("user@example.gr", "192.0.2.122", rcErrTail)
	for s := SourceNone; s < SourceCount; s++ {
		if res := r.DetectFrom(s, line); res.Matched && s != SourceRoundcubeErrors {
			t.Errorf("source %s accepted a line of errors.log", s)
		}
	}
	if got, ok := ParseSource("roundcube_errors"); !ok || got != SourceRoundcubeErrors {
		t.Errorf("ParseSource: %v %v", got, ok)
	}
}

func FuzzRoundcubeErrors(f *testing.F) {
	f.Add(string(rcErrLine("user@example.gr", "192.0.2.122", rcErrTail)))
	f.Add("[a]: <b> IMAP Error: Login failed for x against y from ")
	f.Fuzz(func(t *testing.T, s string) {
		res := NewRoundcubeDetector().detectErrors([]byte(s))
		if res.Matched && (!res.Verdict.AlertOnly || !strings.Contains(s, res.Verdict.IP.String()) && res.Verdict.IP.Is4()) {
			t.Fatalf("verdict without alert-only or without its address in the line: %q %+v", s, res.Verdict)
		}
	})
}
