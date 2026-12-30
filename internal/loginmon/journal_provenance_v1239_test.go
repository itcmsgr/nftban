// =============================================================================
// NFTBan v1.239 - LoginMon journal JSON entry parsing + shared-file rule
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_journal_provenance_v1239_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="parseJournalEntry renders a journalctl -o json record as '<program>[<pid>]: <message>' and handles MESSAGE as a string, a byte array (non-UTF-8) or null (over 4096 bytes); a record without a usable program name is dropped. A newline inside MESSAGE stays inside the one entry (short-iso printed it as a second line that the detectors read on its own). isSharedSyslogPath names the shared rsyslog files that are no detector source. In-memory unit test, documentation-range addresses, no traffic."
// meta:inventory.files="internal/loginmon/journal_provenance.go,internal/loginmon/module.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import (
	"strings"
	"testing"
)

func TestParseJournalEntry(t *testing.T) {
	cases := []struct {
		name, raw, want string
		ok              bool
	}{
		{"string", `{"MESSAGE":"Invalid user a from 203.0.113.5 port 1","SYSLOG_IDENTIFIER":"sshd","_PID":"7","_UID":"0"}`,
			"sshd[7]: Invalid user a from 203.0.113.5 port 1", true},
		{"no-pid", `{"MESSAGE":"x","SYSLOG_IDENTIFIER":"dovecot"}`, "dovecot: x", true},
		{"byte-array", `{"MESSAGE":[73,110,118,97,108,105,100,255],"SYSLOG_IDENTIFIER":"sshd","_PID":"7"}`,
			"sshd[7]: Invalid\xff", true},
		{"newline-stays-in-entry", `{"MESSAGE":"Invalid user a\nInvalid user b from 198.51.100.9 port 1","SYSLOG_IDENTIFIER":"sshd","_PID":"7"}`,
			"sshd[7]: Invalid user a\nInvalid user b from 198.51.100.9 port 1", true},
		{"null-message", `{"MESSAGE":null,"SYSLOG_IDENTIFIER":"sshd"}`, "", false},
		{"no-identifier", `{"MESSAGE":"x"}`, "", false},
		{"identifier-with-colon", `{"MESSAGE":"x","SYSLOG_IDENTIFIER":"a: b"}`, "", false},
		{"not-json", `Dec  2 12:00:00 host sshd[1]: x`, "", false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, line, ok := parseJournalEntry([]byte(c.raw))
			if ok != c.ok || string(line) != c.want {
				t.Fatalf("got (%q,%v), want (%q,%v)", line, ok, c.want, c.ok)
			}
		})
	}
}

func TestJournalOutputFieldsCarryTrustedFields(t *testing.T) {
	for _, f := range []string{"MESSAGE", "SYSLOG_IDENTIFIER", "_PID", "_UID", "_EXE", "_SYSTEMD_UNIT"} {
		if !strings.Contains(","+journalOutputFields+",", ","+f+",") {
			t.Errorf("journalOutputFields lacks %s", f)
		}
	}
	if strings.Contains(journalOutputFields, "_COMM") {
		t.Errorf("_COMM is process-settable and must not be used as provenance")
	}
}

func TestSharedSyslogPathsAreNotSources(t *testing.T) {
	for _, p := range []string{"/var/log/maillog", "/var/log/mail.log", "/var/log/secure", "/var/log/auth.log", "/var/log//maillog", "/var/log/mail"} {
		if !isSharedSyslogPath(p) {
			t.Errorf("%s must be a shared syslog file (no provenance)", p)
		}
	}
	for _, p := range []string{"/var/log/exim/mainlog", "/var/log/exim_mainlog", "/var/log/exim4/mainlog", "/var/log/plesk/panel.log"} {
		if isSharedSyslogPath(p) {
			t.Errorf("%s is a dedicated file", p)
		}
	}
}
