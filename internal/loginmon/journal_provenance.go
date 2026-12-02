// =============================================================================
// NFTBan v1.239 - LoginMon journal entry provenance
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="loginmon_journal_provenance"
// meta:type="package"
// meta:version="1.239.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-02"
// meta:description="Owner decision 2026-12-02 (service identity, two levels): the journal program name (SYSLOG_IDENTIFIER, chosen by whoever writes the entry) only SELECTS the parser; an automatic ban needs documented provenance from the fields journald adds itself (_SYSTEMD_UNIT from the sender's cgroup, _EXE from /proc/<pid>/exe, _UID from the socket credentials). A verdict whose service is not confirmed by those fields never scores and is counted as provenance_unconfirmed."
//
// meta:inventory.files="journal_provenance.go"
// meta:inventory.binaries="journalctl"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"bytes"
	"encoding/json"
	"path"
	"strconv"
	"strings"
)

// journalOutputFields is the bounded field set the journal watcher asks journalctl for
// (journalctl -o json --output-fields=...). MESSAGE and SYSLOG_IDENTIFIER are written by the
// sender. _PID, _UID, _EXE and _SYSTEMD_UNIT are trusted fields: journald adds them itself
// from the kernel socket credentials (_PID/_UID), /proc/<pid>/exe (_EXE) and the sender's
// cgroup (_SYSTEMD_UNIT); a sender cannot set them (systemd.journal-fields(7)). _COMM is not
// requested: a process can rename itself (prctl PR_SET_NAME), so it proves nothing.
const journalOutputFields = "MESSAGE,SYSLOG_IDENTIFIER,_PID,_UID,_EXE,_SYSTEMD_UNIT"

// journalEntry is one `journalctl -o json` record, restricted to journalOutputFields.
// MESSAGE is raw: journalctl prints a string, an array of byte values (non-UTF-8 or binary
// payload), or null (a field above the 4096-byte -o json limit).
type journalEntry struct {
	Message    json.RawMessage `json:"MESSAGE"`
	Identifier string          `json:"SYSLOG_IDENTIFIER"`
	PID        string          `json:"_PID"`
	UID        string          `json:"_UID"`
	Exe        string          `json:"_EXE"`
	Unit       string          `json:"_SYSTEMD_UNIT"`
}

// message decodes MESSAGE; ok is false when it is absent or null.
func (e *journalEntry) message() ([]byte, bool) {
	raw := bytes.TrimSpace(e.Message)
	if len(raw) == 0 || raw[0] == 'n' {
		return nil, false
	}
	if raw[0] == '"' {
		var s string
		if json.Unmarshal(raw, &s) != nil {
			return nil, false
		}
		return []byte(s), true
	}
	if raw[0] == '[' {
		var vals []int
		if json.Unmarshal(raw, &vals) != nil {
			return nil, false
		}
		b := make([]byte, 0, len(vals))
		for _, v := range vals {
			if v < 0 || v > 255 {
				return nil, false
			}
			b = append(b, byte(v))
		}
		return b, true
	}
	return nil, false
}

// program returns the name that selects the parser: SYSLOG_IDENTIFIER, or, when the entry
// has none, the file name of a TRUSTED _EXE (inside a root-owned system directory).
// v1.239 live replay (srv2): dovecot's auth worker logs PAM failures with no
// SYSLOG_IDENTIFIER (its tag "auth worker:" contains a space, so journald keeps it in
// MESSAGE), but with _EXE=/usr/libexec/dovecot/auth and _SYSTEMD_UNIT=dovecot.service.
// The name only SELECTS a parser; provenanceConfirmed still decides whether it may score.
func (e *journalEntry) program() string {
	if e.Identifier != "" {
		if strings.ContainsAny(e.Identifier, " :\n") {
			return ""
		}
		return e.Identifier
	}
	if inTrustedDir(e.Exe) {
		if b := path.Base(e.Exe); b != "" && !strings.ContainsAny(b, " :\n[]") {
			return b
		}
	}
	return ""
}

// parseJournalEntry renders one JSON record as "<program>[<pid>]: <message>", the form the
// detectors parse on SourceJournal. ok is false for a record that is not valid JSON, has no
// message, or has no program name (no SYSLOG_IDENTIFIER and no trusted _EXE): such a record
// cannot select a parser (the caller counts it when it is an auth line, see bareMessage).
func parseJournalEntry(raw []byte) (journalEntry, []byte, bool) {
	var e journalEntry
	if err := json.Unmarshal(raw, &e); err != nil {
		return e, nil, false
	}
	msg, ok := e.message()
	prog := e.program()
	if !ok || prog == "" {
		return e, nil, false
	}
	line := make([]byte, 0, len(prog)+len(e.PID)+4+len(msg))
	line = append(line, prog...)
	if e.PID != "" {
		line = append(line, '[')
		line = append(line, e.PID...)
		line = append(line, ']')
	}
	line = append(line, ':', ' ')
	line = append(line, msg...)
	return e, line, true
}

// trustedExecDirs are root-owned system directories. An _EXE outside them (a user's home,
// /tmp) never confirms a service, whatever its file name.
var trustedExecDirs = []string{
	"/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/",
	"/usr/lib/", "/usr/lib64/", "/usr/libexec/",
	"/usr/local/sbin/", "/usr/local/bin/", "/usr/local/lib/", "/usr/local/libexec/",
}

func inTrustedDir(exe string) bool {
	if exe == "" || strings.Contains(exe, "/../") || strings.Contains(exe, "/./") {
		return false
	}
	for _, d := range trustedExecDirs {
		if strings.HasPrefix(exe, d) {
			return true
		}
	}
	return false
}

// serviceProvenance is the documented provenance rule for one verdict service: the entry is
// attributed to the service when its _SYSTEMD_UNIT is one of the service's units, OR its
// _EXE is one of the service's binaries inside a root-owned system directory. rootOnly
// additionally requires _UID=0 (the daemon logs as root).
type serviceProvenance struct {
	units    []string // exact unit names; an entry ending in '*' is a prefix
	exeBases []string // binary file names (basename of _EXE)
	exeDirs  []string // binary directories (any file inside counts), e.g. dovecot's libexec
	rootOnly bool
}

// journalProvenance maps Verdict.Service to its rule. Observed on lab2 (Ubuntu 24.04 + Plesk)
// and lab4 (Rocky 9.8), 2026-12-02, journalctl -o json:
//
//	sshd          _SYSTEMD_UNIT=ssh.service      _EXE=/usr/sbin/sshd                         _UID=0  (lab2)
//	sshd-session  _SYSTEMD_UNIT=sshd.service     _EXE=/usr/libexec/openssh/sshd-session      _UID=0  (lab4)
//	dovecot       _SYSTEMD_UNIT=dovecot.service  _EXE=/usr/lib/dovecot/log                   _UID=0  (lab2)
//	postfix/smtpd _SYSTEMD_UNIT=postfix@-.service _EXE=/usr/lib/postfix/sbin/smtpd           _UID=111 (lab2)
//	proftpd       _SYSTEMD_UNIT=xinetd.service   _EXE=/usr/sbin/proftpd                      _UID=0  (lab2)
//
// A short-lived sshd process can exit before journald reads /proc: then _EXE or
// _SYSTEMD_UNIT is missing. sshd failure entries over 24 h, 2026-12-02: lab4 360 (355 with
// both, 4 without _EXE, 1 without _SYSTEMD_UNIT), lab2 1064 (1063 with both, 1 without
// _EXE); none lacked both, all _UID=0, so the rule below confirmed every one. pure-ftpd, vsftpd, exim and dovecot PAM had no live entry on either lab:
// their rules are from the packaged unit/binary names only (parser verified).
var journalProvenance = map[string]serviceProvenance{
	"ssh": {
		units:    []string{"ssh.service", "sshd.service", "ssh@*", "sshd@*"},
		exeBases: []string{"sshd", "sshd-session", "sshd-auth"},
		rootOnly: true,
	},
	"dovecot": {
		units:    []string{"dovecot.service"},
		exeBases: []string{"dovecot"},
		exeDirs:  []string{"/usr/lib/dovecot/", "/usr/libexec/dovecot/", "/usr/local/libexec/dovecot/"},
	},
	"postfix": {
		units:   []string{"postfix.service", "postfix@*"},
		exeDirs: []string{"/usr/lib/postfix/", "/usr/libexec/postfix/"},
	},
	"exim": {
		units:    []string{"exim.service", "exim4.service"},
		exeBases: []string{"exim", "exim4"},
	},
	"pure-ftpd": {
		units:    []string{"pure-ftpd*"},
		exeBases: []string{"pure-ftpd", "pure-ftpd-mysql", "pure-ftpd-postgresql", "pure-ftpd-ldap", "pure-ftpd-virtualchroot"},
	},
	"proftpd": {
		units:    []string{"proftpd*"},
		exeBases: []string{"proftpd"},
	},
	"vsftpd": {
		units:    []string{"vsftpd*"},
		exeBases: []string{"vsftpd"},
	},
}

// provenanceConfirmed reports whether the trusted fields of e attribute the entry to the
// verdict's service. Unknown services are never confirmed.
func provenanceConfirmed(e *journalEntry, service string) bool {
	rule, ok := journalProvenance[service]
	if !ok {
		return false
	}
	if rule.rootOnly {
		if uid, err := strconv.Atoi(e.UID); err != nil || uid != 0 {
			return false
		}
	}
	if e.Unit != "" {
		for _, u := range rule.units {
			if strings.HasSuffix(u, "*") {
				if strings.HasPrefix(e.Unit, strings.TrimSuffix(u, "*")) {
					return true
				}
			} else if e.Unit == u {
				return true
			}
		}
	}
	if inTrustedDir(e.Exe) {
		base := path.Base(e.Exe)
		for _, b := range rule.exeBases {
			if base == b {
				return true
			}
		}
		for _, d := range rule.exeDirs {
			if strings.HasPrefix(e.Exe, d) {
				return true
			}
		}
	}
	return false
}
