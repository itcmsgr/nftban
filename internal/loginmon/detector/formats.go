// =============================================================================
// NFTBan v1.243 - The message formats LoginMon understands
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: One table: for each supported log format its written rule and its regression examples.
//
// meta:name="detector_formats"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="A format without an entry here is not supported: the registry refuses its verdict, so it cannot score or ban. Each entry says which program writes the line, which part a client can influence and where the address is, and has lines that must count and lines that must not. The Go tests, the self-test of nftband at its start and the coverage table read this one table. Addresses are documentation addresses."
//
// meta:inventory.files="formats.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package detector

// FormatID names a supported message format. A detector puts it in every failure verdict.
type FormatID uint8

const (
	// FormatNone is the zero value: a verdict without a format never scores.
	FormatNone FormatID = iota
	FormatSSHFailedPassword
	FormatSSHInvalidUser
	FormatSSHDisconnected
	FormatSSHMaxAttempts
	FormatSSHTooMany
	FormatSSHDisconnectingAuth
	FormatSSHDisconnectingInvalid
	FormatSSHConnectionClosed
	FormatSSHConnectionReset
	FormatDovecotAuthFailed
	FormatDovecotPAM
	FormatPostfixSASL
	FormatEximAuthFailed
	FormatPureFTPd
	FormatVsftpd
	FormatProftpdNoUser
	FormatProftpdLoginFailed
	FormatProftpdAuthFailed
	FormatDirectAdmin
	FormatDirectAdminLegacy
	FormatCPanelLogin
	FormatPlesk
	FormatHTTPBasic
	FormatWordPress
	FormatRoundcubeLogins
	FormatRoundcubeErrors
	FormatRoundcubeErrors13
	// formatCount is the number of formats; it stays last.
	formatCount
)

var formatNames = [formatCount]string{
	FormatNone:                    "none",
	FormatSSHFailedPassword:       "ssh_failed_password",
	FormatSSHInvalidUser:          "ssh_invalid_user",
	FormatSSHDisconnected:         "ssh_disconnected_preauth",
	FormatSSHMaxAttempts:          "ssh_max_attempts",
	FormatSSHTooMany:              "ssh_too_many_failures",
	FormatSSHDisconnectingAuth:    "ssh_disconnecting_authenticating_user",
	FormatSSHDisconnectingInvalid: "ssh_disconnecting_invalid_user",
	FormatSSHConnectionClosed:     "ssh_connection_closed",
	FormatSSHConnectionReset:      "ssh_connection_reset",
	FormatDovecotAuthFailed:       "dovecot_auth_failed",
	FormatDovecotPAM:              "dovecot_pam",
	FormatPostfixSASL:             "postfix_sasl",
	FormatEximAuthFailed:          "exim_authenticator_failed",
	FormatPureFTPd:                "pureftpd_auth_failed",
	FormatVsftpd:                  "vsftpd_fail_login",
	FormatProftpdNoUser:           "proftpd_no_such_user",
	FormatProftpdLoginFailed:      "proftpd_login_failed",
	FormatProftpdAuthFailed:       "proftpd_authentication_failed",
	FormatDirectAdmin:             "directadmin_failed_login",
	FormatDirectAdminLegacy:       "directadmin_failed_login_legacy",
	FormatCPanelLogin:             "cpanel_login_401",
	FormatPlesk:                   "plesk_failed_login",
	FormatHTTPBasic:               "http_basic_401",
	FormatWordPress:               "wordpress_login",
	FormatRoundcubeLogins:         "roundcube_userlogins",
	FormatRoundcubeErrors:         "roundcube_errors",
	FormatRoundcubeErrors13:       "roundcube_errors_1_3",
}

// String returns the stable name used in the coverage table and the tests.
func (id FormatID) String() string {
	if id < formatCount {
		return formatNames[id]
	}
	return "unknown"
}

// Example is one log line and the address it must give.
type Example struct {
	What string // Count: the version or variant. Hostile: the field that the client wrote
	Line string
	IP   string // "" = the line must be refused
}

// Format is the rule of one message format on one source, with its regression examples.
type Format struct {
	ID      FormatID
	Program string // what writes the line
	Service string // Verdict.Service, and the row of the coverage table
	Source  Source
	// Form is the message. {braces}: what a client can influence. The program writes the rest.
	Form string
	// Address: where the address of the client is, and why a client cannot choose it.
	Address string
	Count   []Example // failed logins that must count
	// Hostile are lines in which a client wrote 198.51.100.77, at least one for each field in
	// {braces}. They give the address of the server, or nothing.
	Hostile   []Example
	Other     []string // lines of the same program that are no failed login
	AlertOnly bool     // never bans
}

// Formats is the list of the formats that may score. The registry refuses a failure verdict of
// a format that is not here for its source (DetectFrom), and a test fails for a format without
// its examples. The same message on another source is an entry of its own.
var Formats = []Format{
	{ID: FormatSSHFailedPassword, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "Failed password for [invalid user ]{user name} from IP port N ssh2",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"9.8 and later", "sshd-session[9]: Failed password for root from 203.0.113.10 port 2222 ssh2", "203.0.113.10"},
			{"before 9.8", "Dec  2 12:30:01 host sshd[1]: Failed password for invalid user x from 203.0.113.10 port 2222 ssh2", "203.0.113.10"},
			{"IPv6", "sshd[1]: Failed password for admin from 2001:db8::50 port 2222 ssh2", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "sshd[1]: Failed password for invalid user x from 198.51.100.77 port 1 ssh2 from 203.0.113.10 port 2222 ssh2", "203.0.113.10"},
			{"service name", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 2222: bad service request Failed password for root from 198.51.100.77 port 22 ssh2 [preauth]", ""},
		},
		Other: []string{
			"sshd-session[9]: Accepted password for root from 203.0.113.10 port 2222 ssh2",
			"sshd[1]: Failed password for root from notanip port 22 ssh2",
		}},
	{ID: FormatSSHInvalidUser, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "Invalid user {user name} from IP[ port N]",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"with the port", "sshd[1]: Invalid user test from 203.0.113.10 port 4", "203.0.113.10"},
			{"without the port, old releases", "sshd[1]: Invalid user test from 203.0.113.10", "203.0.113.10"},
			{"empty user name", "sshd[1]: Invalid user  from 203.0.113.10 port 4", "203.0.113.10"},
			{"IPv6", "sshd[1]: Invalid user test from 2001:db8::50 port 4", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "sshd[1]: Invalid user a from 198.51.100.77 port 22 from 203.0.113.10 port 4", "203.0.113.10"},
			{"user name", "sshd[1]: Invalid user a from 198.51.100.77 b", ""},
			{"service name", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 2222: bad service request Invalid user a from 198.51.100.77 port 22 [preauth]", ""},
		},
		Other: []string{
			"sshd[1]: Server listening on 0.0.0.0 port 22.",
		}},
	{ID: FormatSSHDisconnected, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "Disconnected from [authenticating user {user name} |invalid user {user name} ]IP port N [preauth]",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"valid user", "sshd-session[9]: Disconnected from authenticating user root 203.0.113.10 port 51234 [preauth]", "203.0.113.10"},
			{"invalid user", "sshd-session[9]: Disconnected from invalid user deploy 203.0.113.10 port 51234 [preauth]", "203.0.113.10"},
			{"no user", "sshd[1]: Disconnected from 203.0.113.10 port 51234 [preauth]", "203.0.113.10"},
		},
		Hostile: []Example{
			{"user name", "sshd-session[9]: Disconnected from invalid user x 198.51.100.77 port 22 203.0.113.10 port 51234 [preauth]", "203.0.113.10"},
			{"service name", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 2222: bad service request Disconnected from authenticating user root 198.51.100.77 port 22 [preauth]", ""},
		},
		Other: []string{
			"sshd-session[9]: Disconnected from user root 203.0.113.10 port 5",
		}},
	{ID: FormatSSHMaxAttempts, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "error: maximum authentication attempts exceeded for [invalid user ]{user name} from IP port N ssh2 [preauth]",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"valid user", "sshd[1]: error: maximum authentication attempts exceeded for root from 203.0.113.10 port 28340 ssh2 [preauth]", "203.0.113.10"},
			{"IPv6", "sshd-session[9]: error: maximum authentication attempts exceeded for invalid user x from 2001:db8::50 port 28341 ssh2 [preauth]", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "sshd[1]: error: maximum authentication attempts exceeded for invalid user x from 198.51.100.77 port 1 ssh2 from 203.0.113.10 port 2 ssh2 [preauth]", "203.0.113.10"},
			{"service name", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 2222: bad service request error: maximum authentication attempts exceeded for a from 198.51.100.77 port 22 [preauth]", ""},
		},
		Other: []string{
			"sshd[1]: error: kex_exchange_identification: Connection closed by remote host",
		}},
	{ID: FormatSSHTooMany, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "Too many authentication failures for {user name} from IP port N ssh2",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"old releases", "sshd[1]: Too many authentication failures for admin from 203.0.113.10 port 52342 ssh2", "203.0.113.10"},
		},
		Hostile: []Example{
			{"user name", "sshd[1]: Too many authentication failures for x from 198.51.100.77 port 1 ssh2 from 203.0.113.10 port 2 ssh2", "203.0.113.10"},
			{"service name", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 2222: bad service request Too many authentication failures for a from 198.51.100.77 port 22 ssh2 [preauth]", ""},
		},
		Other: []string{
			"sshd[1]: Received disconnect from 203.0.113.10 port 5:11: disconnected by user",
		}},
	{ID: FormatSSHDisconnectingAuth, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "Disconnecting authenticating user {user name} IP port N: Too many authentication failures [preauth]",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"IPv4", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 28340: Too many authentication failures [preauth]", "203.0.113.10"},
			{"IPv6", "sshd[1]: Disconnecting authenticating user root 2001:db8::50 port 28341: Too many authentication failures [preauth]", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "sshd-session[9]: Disconnecting authenticating user x 198.51.100.77 port 22 203.0.113.10 port 28340: Too many authentication failures [preauth]", "203.0.113.10"},
			{"user name", "sshd[1]: Disconnecting authenticating user root 203.0.113.10 port 57260: Change of username or service not allowed: (root,ssh-connection) -> (xxxxxxxxxxxx 198.51.100.77 port 22 [preauth]", ""},
			{"service name", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 2222: bad service request x 198.51.100.77 port 22: Too many authentication failures [preauth]", ""},
		},
		Other: []string{
			"sshd[1]: Disconnecting authenticating user root 203.0.113.10 port 57260: Change of username or service not allowed: (root,ssh-connection) -> (admin,ssh-connection) [preauth]",
		}},
	{ID: FormatSSHDisconnectingInvalid, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "Disconnecting invalid user {user name} IP port N: Too many authentication failures [preauth]",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"IPv4", "sshd-session[9]: Disconnecting invalid user a 203.0.113.10 port 28340: Too many authentication failures [preauth]", "203.0.113.10"},
			{"IPv6", "sshd-session[9]: Disconnecting invalid user a 2001:db8:: port 32898: Too many authentication failures [preauth]", "2001:db8::"},
		},
		Hostile: []Example{
			{"user name", "sshd-session[9]: Disconnecting invalid user x 198.51.100.77 port 1 203.0.113.10 port 28340: Too many authentication failures [preauth]", "203.0.113.10"},
			{"service name", "sshd-session[9]: Disconnecting invalid user a 203.0.113.10 port 2222: bad service request x 198.51.100.77 port 22: Too many authentication failures [preauth]", ""},
		},
		Other: []string{
			"sshd[1]: Disconnecting invalid user root 203.0.113.10 port 57260: Change of username or service not allowed: (root,ssh-connection) -> (admin,ssh-connection) [preauth]",
		}},
	{ID: FormatSSHConnectionClosed, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "Connection closed by authenticating user {user name} IP port N [preauth]",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"IPv4", "sshd-session[9]: Connection closed by authenticating user root 203.0.113.10 port 6536 [preauth]", "203.0.113.10"},
			{"IPv6", "sshd[1]: Connection closed by authenticating user root 2001:db8::50 port 1292 [preauth]", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "sshd-session[9]: Connection closed by authenticating user x 198.51.100.77 port 22 203.0.113.10 port 6536 [preauth]", "203.0.113.10"},
			{"service name", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 2222: bad service request Connection closed by authenticating user a 198.51.100.77 port 22 [preauth]", ""},
		},
		Other: []string{
			"sshd[1]: Connection closed by 203.0.113.10 port 5 [preauth]",
			"sshd[1]: Connection closed by user root 203.0.113.10 port 5",
		}},
	{ID: FormatSSHConnectionReset, Program: "sshd", Service: "ssh", Source: SourceJournal,
		Form:    "Connection reset by authenticating user {user name} IP port N [preauth]",
		Address: `before the last " port N"; only text of sshd may follow it`,
		Count: []Example{
			{"IPv4", "sshd-session[9]: Connection reset by authenticating user root 203.0.113.10 port 6536 [preauth]", "203.0.113.10"},
			{"IPv6", "sshd[1]: Connection reset by authenticating user root 2001:db8::50 port 1292 [preauth]", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "sshd-session[9]: Connection reset by authenticating user x 198.51.100.77 port 22 203.0.113.10 port 6536 [preauth]", "203.0.113.10"},
			{"service name", "sshd-session[9]: Disconnecting authenticating user root 203.0.113.10 port 2222: bad service request Connection reset by authenticating user a 198.51.100.77 port 22 [preauth]", ""},
		},
		Other: []string{
			"sshd[1]: Connection reset by 203.0.113.10 port 5 [preauth]",
			"sshd[1]: Connection reset by user root 203.0.113.10 port 5",
		}},
	{ID: FormatDovecotAuthFailed, Program: "dovecot", Service: "dovecot", Source: SourceJournal,
		Form:    "PROTO-login: REASON (auth failed, N attempts in S secs): user=<{user name}>, method=M, rip=IP, lip=IP, ...",
		Address: `the last ", rip="; refused when another one stands before user=<`,
		Count: []Example{
			{"2.3", "dovecot: imap-login: Disconnected (auth failed, 1 attempts in 2 secs): user=<u@example.com>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1, session=<x>", "203.0.113.10"},
			{"2.3.21", "dovecot: imap-login: Disconnected: Aborted login by logging out (auth failed, 1 attempts in 2 secs): user=<u>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1, secured, session=<6N8HJuRjwqp/AAAB>", "203.0.113.10"},
			{"Login aborted", "dovecot: pop3-login: Login aborted: Logged out (auth failed, 1 attempts in 6 secs) (auth_failed): user=<u>, method=PLAIN, rip=2001:db8::50, lip=192.0.2.1, session=<x>", "2001:db8::50"},
			{"short form", "dovecot: auth failed, rip=203.0.113.10, lip=192.0.2.1", "203.0.113.10"},
		},
		Hostile: []Example{
			{"user name", "dovecot: imap-login: Disconnected (auth failed, 1 attempts in 2 secs): user=<x, rip=198.51.100.77, y>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1, session=<x>", "203.0.113.10"},
			{"user name", "dovecot: auth: plain(?,203.0.113.10,<x>): Username character disallowed by auth_username_chars: 0x20 (username: auth failed, rip=198.51.100.77, x)", ""},
			{"ID command", "dovecot: imap-login: ID sent: name=auth failed, rip=198.51.100.77, x, os=1: user=<>, rip=203.0.113.10, lip=192.0.2.1, session=<x>", ""},
			{"Message-ID of a mail", "dovecot: lda(u)<17130><x>: msgid=<auth failed, rip=198.51.100.77, x@example.net>: saved mail to INBOX", ""},
		},
		Other: []string{
			"dovecot: imap-login: Disconnected: Inactivity (no auth attempts in 180 secs): user=<>, rip=203.0.113.10, lip=192.0.2.1",
		}},
	{ID: FormatDovecotAuthFailed, Program: "dovecot, its own log file", Service: "dovecot", Source: SourceDovecotFile,
		Form:    "DATE PROTO-login: Info: REASON (auth failed, N attempts in S secs): user=<{user name}>, method=M, rip=IP, lip=IP, ...",
		Address: "as in the journal",
		Count: []Example{
			{"2.3", "Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, 1 attempts in 2 secs): user=<u>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1, session=<x>", "203.0.113.10"},
			{"without a date", "imap-login: Info: Disconnected (auth failed, 1 attempts in 2 secs): user=<u>, method=PLAIN, rip=2001:db8::50, lip=192.0.2.1, session=<x>", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, 1 attempts): user=<x, rip=198.51.100.77, y>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1, session=<x>", "203.0.113.10"},
			{"Message-ID of a mail", "Dec 31 01:43:05 lda(u)<17130><x>: Info: msgid=<auth failed, rip=198.51.100.77, x@example.net>: saved mail to INBOX", ""},
		},
		Other: []string{
			"Dec 05 20:51:43 master: Info: Dovecot v2.3.21 starting up for imap, pop3",
		}},
	{ID: FormatDovecotPAM, Program: "pam_unix in dovecot", Service: "dovecot", Source: SourceJournal,
		Form:    "[LABEL: ]pam_unix(dovecot:auth): authentication failure; ... ruser={user name} rhost=IP  user={user name}",
		Address: "the only rhost=; refused with a second one",
		Count: []Example{
			{"with a user", "dovecot[3]: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=u rhost=203.0.113.10  user=u", "203.0.113.10"},
			{"auth worker", "auth[3]: auth worker: PASSV: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=u rhost=203.0.113.10", "203.0.113.10"},
			{"IPv6", "dovecot[3]: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser= rhost=2001:db8::50", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "dovecot[3]: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=x rhost=198.51.100.77 rhost=203.0.113.10  user=x", ""},
			{"user name", "dovecot[3]: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=x rhost=203.0.113.10  user=a rhost=198.51.100.77", ""},
		},
		Other: []string{
			"dovecot[3]: pam_unix(dovecot:session): session opened for user u",
		}},
	{ID: FormatPostfixSASL, Program: "postfix smtpd", Service: "postfix", Source: SourceJournal,
		Form:    "warning: {host name of the reverse lookup}[IP][:PORT]: SASL MECHANISM authentication failed: REASON[, sasl_username={user name}]",
		Address: `the bracket of the first word after "warning: "; a host name has no bracket`,
		Count: []Example{
			{"smtp", "postfix/smtpd[5]: warning: unknown[203.0.113.10]: SASL LOGIN authentication failed: authentication failure", "203.0.113.10"},
			{"submission, IPv6", "postfix/submission/smtpd[5]: warning: unknown[2001:db8::50]: SASL PLAIN authentication failed: UGFzc3dvcmQ6", "2001:db8::50"},
			{"smtpd_client_port_logging = yes", "postfix/smtpd[5]: warning: unknown[203.0.113.10]:41234: SASL LOGIN authentication failed: x", "203.0.113.10"},
		},
		Hostile: []Example{
			{"host name of the reverse lookup", "postfix/smtpd[5]: warning: 198.51.100.77.example.net[203.0.113.10]: SASL LOGIN authentication failed: x", "203.0.113.10"},
			{"user name", "postfix/smtpd[5]: warning: unknown[203.0.113.10]: SASL LOGIN authentication failed: x, sasl_username=[198.51.100.77]", "203.0.113.10"},
		},
		Other: []string{
			"postfix/smtpd[5]: connect from unknown[203.0.113.10]",
		}},
	{ID: FormatPostfixSASL, Program: "postfix smtpd, its own log file", Service: "postfix", Source: SourcePostfixFile,
		Form:    "warning: {host name of the reverse lookup}[IP][:PORT]: SASL MECHANISM authentication failed: REASON[, sasl_username={user name}]",
		Address: "as in the journal",
		Count: []Example{
			{"smtp", "Dec  2 12:45:28 host postfix/smtpd[1]: warning: unknown[203.0.113.10]: SASL LOGIN authentication failed: x", "203.0.113.10"},
		},
		Hostile: []Example{
			{"host name of the reverse lookup", "Dec  2 12:45:28 host postfix/smtpd[1]: warning: 198.51.100.77.example.net[203.0.113.10]: SASL LOGIN authentication failed: x", "203.0.113.10"},
			{"user name", "Dec  2 12:45:28 host postfix/smtpd[1]: warning: unknown[203.0.113.10]: SASL LOGIN authentication failed: x, sasl_username=[198.51.100.77]", "203.0.113.10"},
		},
		Other: []string{
			"Dec  2 12:45:28 host postfix/smtpd[1]: disconnect from unknown[203.0.113.10] ehlo=1 auth=0/1 quit=1 commands=2/3",
		}},
	{ID: FormatEximAuthFailed, Program: "exim, mainlog", Service: "exim", Source: SourceEximMainlog,
		Form:    "DATE NAME authenticator failed for [H=]{host name of the reverse lookup} ({HELO name}) [IP][:PORT]...: 535 Incorrect authentication data (set_id={user name})",
		Address: "the bracket of the connection, not the HELO text in parentheses; refused when two are possible",
		Count: []Example{
			{"with port and interface", "2026-04-03 08:12:33 dovecot_plain authenticator failed for (User) [203.0.113.10]:58023 I=[192.0.2.1]:465: 535 Incorrect authentication data", "203.0.113.10"},
			{"without HELO", "2026-04-03 08:12:33 login authenticator failed for [203.0.113.10]: 535 Incorrect authentication data", "203.0.113.10"},
			{"IPv6", "2026-04-03 08:12:33 login authenticator failed for H=(h) [2001:db8::50]: 535 Incorrect authentication data (set_id=u)", "2001:db8::50"},
		},
		Hostile: []Example{
			{"HELO name", "2026-04-03 08:12:33 login authenticator failed for H=([198.51.100.77]) [203.0.113.10]: 535 Incorrect authentication data", "203.0.113.10"},
			{"host name of the reverse lookup", "2026-04-03 08:12:33 login authenticator failed for H=198.51.100.77.example.net (h) [203.0.113.10]: 535 Incorrect authentication data", "203.0.113.10"},
			{"user name", "2026-04-03 08:12:33 plain authenticator failed for (h) [203.0.113.10]:4: 535 Incorrect authentication data (set_id=Invalid user z from 198.51.100.77 x)", "203.0.113.10"},
			{"ETRN argument", "2026-04-03 08:12:33 ETRN authenticator failed for [198.51.100.77] received from H=(x) [203.0.113.10]", ""},
		},
		Other: []string{
			"2026-04-03 08:12:33 no host name found for IP address 203.0.113.10",
		}},
	{ID: FormatEximAuthFailed, Program: "exim", Service: "exim", Source: SourceJournal,
		Form:    "NAME authenticator failed for [H=]{host name of the reverse lookup} ({HELO name}) [IP][:PORT]...: 535 Incorrect authentication data (set_id={user name})",
		Address: "as in the mainlog",
		Count: []Example{
			{"syslog", "exim[7]: login authenticator failed for (h) [203.0.113.10]:58023: 535 Incorrect authentication data", "203.0.113.10"},
			{"Debian name", "exim4[7]: 2026-04-03 08:12:33 login authenticator failed for (h) [203.0.113.10]: 535 Incorrect authentication data", "203.0.113.10"},
		},
		Hostile: []Example{
			{"HELO name", "exim[7]: login authenticator failed for H=([198.51.100.77]) [203.0.113.10]: 535 Incorrect authentication data", "203.0.113.10"},
			{"host name of the reverse lookup", "exim[7]: login authenticator failed for H=198.51.100.77.example.net (h) [203.0.113.10]: 535 Incorrect authentication data", "203.0.113.10"},
			{"user name", "exim[7]: plain authenticator failed for (h) [203.0.113.10]:4: 535 Incorrect authentication data (set_id=Invalid user z from 198.51.100.77 x)", "203.0.113.10"},
		},
		Other: []string{
			"exim[7]: SMTP connection from [203.0.113.10]:58023 I=[192.0.2.1]:25",
		}},
	{ID: FormatPureFTPd, Program: "pure-ftpd", Service: "pure-ftpd", Source: SourceJournal,
		Form:    "(?@IP) [WARNING] Authentication failed for user [{user name}]",
		Address: `"(?@IP)" at the start. Without DontResolve the host name of the reverse lookup stands there: a name is refused, but a PTR record that is itself an address cannot be told from the peer`,
		Count: []Example{
			{"IPv4", "pure-ftpd[1]: (?@203.0.113.10) [WARNING] Authentication failed for user [u]", "203.0.113.10"},
			{"IPv6", "Jun 13 13:01:29 host pure-ftpd: (?@2001:db8::50) [WARNING] Authentication failed for user [u]", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "pure-ftpd[1]: (?@203.0.113.10) [WARNING] Authentication failed for user [198.51.100.77]", "203.0.113.10"},
			{"user name", "pure-ftpd[1]: (?@203.0.113.10) [WARNING] Authentication failed for user [(?@198.51.100.77) [WARNING] Authentication failed for user [x]]", "203.0.113.10"},
			{"host name of the reverse lookup", "pure-ftpd[1]: (?@198.51.100.77.example.net) [WARNING] Authentication failed for user [u]", ""},
		},
		Other: []string{
			"pure-ftpd[1]: (?@203.0.113.10) [INFO] New connection from 203.0.113.10",
		}},
	{ID: FormatVsftpd, Program: "vsftpd, its own log file", Service: "vsftpd", Source: SourceVsftpdFile,
		Form:    `DATE [pid N] [{user name}] FAIL LOGIN: Client "IP"`,
		Address: `Client "IP" at the end; refused with a second one`,
		Count: []Example{
			{"IPv4", `Mon Jun 13 10:00:00 2026 [pid 1234] [bob] FAIL LOGIN: Client "203.0.113.10"`, "203.0.113.10"},
			{"IPv6", `Mon Jun 13 10:00:00 2026 [pid 1234] [bob] FAIL LOGIN: Client "2001:db8::50"`, "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", `Wed Dec  2 12:00:00 2026 [pid 1234] [x Client "198.51.100.77"] FAIL LOGIN: Client "203.0.113.10"`, "203.0.113.10"},
			{"user name", `Wed Dec  2 12:00:00 2026 [pid 1234] [x] FAIL LOGIN: Client "198.51.100.77"] OK LOGIN: Client "203.0.113.10"`, ""},
			{"FTP command", `Wed Dec  2 12:00:00 2026 [pid 1234] FTP command: Client "203.0.113.10", "USER FAIL LOGIN: Client "198.51.100.77", x"`, ""},
		},
		Other: []string{
			`Mon Jun 13 10:00:00 2026 [pid 1234] CONNECT: Client "203.0.113.10"`,
		}},
	{ID: FormatVsftpd, Program: "vsftpd", Service: "vsftpd", Source: SourceJournal,
		Form:    `[{user name}] FAIL LOGIN: Client "IP"`,
		Address: "as in its own log file",
		Count: []Example{
			{"syslog_enable = YES", `vsftpd[4]: [bob] FAIL LOGIN: Client "203.0.113.10"`, "203.0.113.10"},
		},
		Hostile: []Example{
			{"user name", `vsftpd[4]: [x Client "198.51.100.77"] FAIL LOGIN: Client "203.0.113.10"`, "203.0.113.10"},
			{"user name", `vsftpd[4]: [x] FAIL LOGIN: Client "198.51.100.77"] OK LOGIN: Client "203.0.113.10"`, ""},
			{"FTP command", `vsftpd[4]: FTP command: Client "203.0.113.10", "USER FAIL LOGIN: Client "198.51.100.77", x"`, ""},
		},
		Other: []string{
			`vsftpd[4]: [bob] OK LOGIN: Client "203.0.113.10"`,
		}},
	{ID: FormatProftpdNoUser, Program: "proftpd, its own log file", Service: "proftpd", Source: SourceProftpdFile,
		Form:    "SERVER ({host name of the reverse lookup}[IP]) - USER {user name}: no such user found from HOST [IP] to IP:PORT",
		Address: `"(host[IP])" before USER; without it only the end of the line, "from HOST [IP]"`,
		Count: []Example{
			{"1.3", "192.0.2.1 (203.0.113.10[203.0.113.10]) - USER anonymous: no such user found from 203.0.113.10 [203.0.113.10] to 192.0.2.1:21", "203.0.113.10"},
			{"without the session part", "USER x: no such user found from 2001:db8::50 [2001:db8::50]", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "192.0.2.1 (203.0.113.10[203.0.113.10]) - USER x: no such user found from 198.51.100.77 [198.51.100.77] (Login failed): Incorrect password", "203.0.113.10"},
			{"user name", "USER a (x[198.51.100.77]): no such user found from 203.0.113.10 [203.0.113.10]", "203.0.113.10"},
			{"host name of the reverse lookup", "192.0.2.1 (198.51.100.77.example.net[203.0.113.10]) - USER u: no such user found from 198.51.100.77.example.net [203.0.113.10] to 192.0.2.1:21", "203.0.113.10"},
		},
		Other: []string{
			"192.0.2.1 (203.0.113.10[203.0.113.10]) - FTP session opened.",
		}},
	{ID: FormatProftpdLoginFailed, Program: "proftpd, its own log file", Service: "proftpd", Source: SourceProftpdFile,
		Form:    "SERVER ({host name of the reverse lookup}[IP]) - USER {user name} (Login failed): REASON",
		Address: `"(host[IP])" before USER`,
		Count: []Example{
			{"1.3", "192.0.2.1 (203.0.113.10[203.0.113.10]) - USER u (Login failed): Incorrect password", "203.0.113.10"},
			{"IPv6", "192.0.2.1 (2001:db8::50[2001:db8::50]) - USER u (Login failed): Incorrect password", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "192.0.2.1 (203.0.113.10[203.0.113.10]) - USER a (x[198.51.100.77]) (Login failed): Incorrect password", "203.0.113.10"},
			{"host name of the reverse lookup", "192.0.2.1 (198.51.100.77.example.net[203.0.113.10]) - USER u (Login failed): Incorrect password", "203.0.113.10"},
		},
		Other: []string{
			"192.0.2.1 (203.0.113.10[203.0.113.10]) - USER u: Login successful.",
		}},
	{ID: FormatProftpdAuthFailed, Program: "proftpd, its own log file", Service: "proftpd", Source: SourceProftpdFile, // no captured line; it counted before the table
		Form:    "SERVER ({host name of the reverse lookup}[IP]) - ... {user name} ... authentication failed",
		Address: `"(host[IP])" before USER`,
		Count: []Example{
			{"constructed", "192.0.2.1 (203.0.113.10[203.0.113.10]) - USER u: authentication failed", "203.0.113.10"},
		},
		Hostile: []Example{
			{"user name", "192.0.2.1 (203.0.113.10[203.0.113.10]) - USER a (x[198.51.100.77]): authentication failed", "203.0.113.10"},
			{"host name of the reverse lookup", "192.0.2.1 (198.51.100.77.example.net[203.0.113.10]) - USER u: authentication failed", "203.0.113.10"},
		},
		Other: []string{
			"SECURITY VIOLATION: authentication failed from 203.0.113.10",
			"192.0.2.1 (203.0.113.10[203.0.113.10]) - FTP session closed.",
		}},
	{ID: FormatProftpdNoUser, Program: "proftpd", Service: "proftpd", Source: SourceJournal,
		Form:    "SERVER ({host name of the reverse lookup}[IP]) - USER {user name}: no such user found from HOST [IP] to IP:PORT",
		Address: "as in its own log file",
		Count: []Example{
			{"1.3", "proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - USER anonymous: no such user found from 203.0.113.10 [203.0.113.10] to 192.0.2.1:21", "203.0.113.10"},
			{"without the session part", "proftpd[2]: USER x: no such user found from 2001:db8::50 [2001:db8::50]", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - USER x: no such user found from 198.51.100.77 [198.51.100.77] (Login failed): Incorrect password", "203.0.113.10"},
			{"user name", "proftpd[2]: USER a (x[198.51.100.77]): no such user found from 203.0.113.10 [203.0.113.10]", "203.0.113.10"},
			{"host name of the reverse lookup", "proftpd[2]: 192.0.2.1 (198.51.100.77.example.net[203.0.113.10]) - USER u: no such user found from 198.51.100.77.example.net [203.0.113.10] to 192.0.2.1:21", "203.0.113.10"},
		},
		Other: []string{
			"proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - FTP session opened.",
		}},
	{ID: FormatProftpdLoginFailed, Program: "proftpd", Service: "proftpd", Source: SourceJournal,
		Form:    "SERVER ({host name of the reverse lookup}[IP]) - USER {user name} (Login failed): REASON",
		Address: `"(host[IP])" before USER`,
		Count: []Example{
			{"1.3", "proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - USER u (Login failed): Incorrect password", "203.0.113.10"},
			{"IPv6", "proftpd[2]: 192.0.2.1 (2001:db8::50[2001:db8::50]) - USER u (Login failed): Incorrect password", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - USER a (x[198.51.100.77]) (Login failed): Incorrect password", "203.0.113.10"},
			{"host name of the reverse lookup", "proftpd[2]: 192.0.2.1 (198.51.100.77.example.net[203.0.113.10]) - USER u (Login failed): Incorrect password", "203.0.113.10"},
		},
		Other: []string{
			"proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - USER u: Login successful.",
		}},
	{ID: FormatProftpdAuthFailed, Program: "proftpd", Service: "proftpd", Source: SourceJournal, // no captured line; it counted before the table
		Form:    "SERVER ({host name of the reverse lookup}[IP]) - ... {user name} ... authentication failed",
		Address: `"(host[IP])" before USER`,
		Count: []Example{
			{"constructed", "proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - USER u: authentication failed", "203.0.113.10"},
		},
		Hostile: []Example{
			{"user name", "proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - USER a (x[198.51.100.77]): authentication failed", "203.0.113.10"},
			{"host name of the reverse lookup", "proftpd[2]: 192.0.2.1 (198.51.100.77.example.net[203.0.113.10]) - USER u: authentication failed", "203.0.113.10"},
		},
		Other: []string{
			"proftpd[2]: SECURITY VIOLATION: authentication failed from 203.0.113.10",
			"proftpd[2]: 192.0.2.1 (203.0.113.10[203.0.113.10]) - FTP session closed.",
		}},
	{ID: FormatDirectAdmin, Program: "directadmin", Service: "directadmin", Source: SourceDirectAdmin,
		Form:    "DATE: 'IP' N failed login attempts. Account '{user name}'",
		Address: "'IP' at the start of the message",
		Count: []Example{
			{"IPv4", "2026:12:02-12:00:00: '203.0.113.10' 1 failed login attempts. Account 'admin'", "203.0.113.10"},
			{"IPv6", "2026:12:02-12:00:00: '2001:db8::50' 3 failed login attempts. Account 'admin'", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "2026:12:02-12:00:00: '203.0.113.10' 1 failed login attempts. Account '198.51.100.77'", "203.0.113.10"},
		},
		Other: []string{
			"2026:12:02-12:00:00: '203.0.113.10' successful login to 'admin' after 1 attempts",
		}},
	{ID: FormatDirectAdminLegacy, Program: "directadmin, old releases", Service: "directadmin", Source: SourceDirectAdmin, // no captured line; it counted before the table
		Form:    "... FAILED LOGIN user={user name} IP=IP",
		Address: "the only IP= of the line; refused with a second one",
		Count: []Example{
			{"constructed", "directadmin: FAILED LOGIN user=admin IP=203.0.113.10", "203.0.113.10"},
		},
		Hostile: []Example{
			{"user name", "directadmin: FAILED LOGIN user=ip=198.51.100.77 IP=203.0.113.10", ""},
		},
		Other: []string{
			"directadmin: FAILED LOGIN user=admin",
		}},
	{ID: FormatCPanelLogin, Program: "cpsrvd, access_log", Service: "cpanel", Source: SourceCPanelAccess,
		Form:    `IP - {user name} [DATE] "{request}" 401 SIZE "{referer}" "{user agent}"; the request is POST /login/`,
		Address: "first field",
		Count: []Example{
			{"IPv4", `203.0.113.10 - x [02/Dec/2026:12:00:00 +0000] "POST /login/?login_only=1 HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"IPv6, HTTP/2", `2001:db8::50 - x [02/Dec/2026:12:00:00 +0000] "POST /login/?login_only=1 HTTP/2" 401 381 "-" "Mozilla/5.0"`, "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", `203.0.113.10 - 198.51.100.77 [02/Dec/2026:12:00:00 +0000] "POST /login/ HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"request", `203.0.113.10 - x [02/Dec/2026:12:00:00 +0000] "POST /login/?x=198.51.100.77 HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"referer", `203.0.113.10 - x [02/Dec/2026:12:00:00 +0000] "POST /login/ HTTP/1.1" 401 381 "http://198.51.100.77/" "Mozilla/5.0"`, "203.0.113.10"},
			{"user agent", `203.0.113.10 - x [02/Dec/2026:12:00:00 +0000] "POST /login/ HTTP/1.1" 401 381 "-" "Invalid user z from 198.51.100.77 port 1"`, "203.0.113.10"},
		},
		Other: []string{
			`203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "GET /img/logo.png HTTP/1.1" 200 10 "-" "Mozilla/5.0"`,
		}},
	{ID: FormatPlesk, Program: "plesk, panel.log", Service: "plesk", Source: SourcePleskPanel,
		Form:    "[DATE] PID:ID ERR [panel] [Action Log] Failed login attempt with login '{user name}' from IP IP",
		Address: `"from IP x" at the end of the line`,
		Count: []Example{
			{"18", "[2026-12-02 12:54:28.323] 1127965:6b1015044efb4 ERR [panel] [Action Log] Failed login attempt with login 'admin' from IP 203.0.113.10", "203.0.113.10"},
			{"IPv6", "[2026-12-02 12:54:28.323] 1:2 ERR [panel] [Action Log] Failed login attempt with login 'admin' from IP 2001:db8::50", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "[2026-12-02 12:54:28.323] 1:2 ERR [panel] [Action Log] Failed login attempt with login 'x from IP 198.51.100.77' from IP 203.0.113.10", "203.0.113.10"},
			{"user name", "[2026-12-02 12:54:28.323] 1:2 ERR [panel] [Action Log] Failed login attempt with login 'x' from IP 198.51.100.77 (via proxy)", ""},
		},
		Other: []string{
			"[2026-12-02 12:54:28.323] 1:2 INFO [panel] task done for 203.0.113.10",
			"[2026-12-02 12:54:28.323] 1:2 ERR [panel] Invalid request from IP 203.0.113.10",
		}},
	{ID: FormatHTTPBasic, Program: "apache or nginx, access log", Service: "http-auth", Source: SourceWebAccess,
		Form:    `IP - {user name} [DATE] "{request}" 401 SIZE "{referer}" "{user agent}"; the user name is not "-"`,
		Address: "first field",
		Count: []Example{
			{"IPv4", `203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"IPv6, HTTP/2", `2001:db8::50 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/2" 401 381 "-" "Mozilla/5.0"`, "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", `203.0.113.10 - 198.51.100.77 [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"request", `203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/?x=198.51.100.77 HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"referer", `203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "http://198.51.100.77/" "Mozilla/5.0"`, "203.0.113.10"},
			{"user agent", `203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "Invalid user z from 198.51.100.77 port 1"`, "203.0.113.10"},
		},
		Other: []string{
			`203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "Mozilla/5.0"`,
			`203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 200 401 "-" "Mozilla/5.0"`,
		}},
	{ID: FormatWordPress, Program: "apache or nginx, access log", Service: "wordpress", Source: SourceWebAccess,
		Form:    `IP - {user name} [DATE] "{request}" 200 SIZE "{referer}" "{user agent}"; the request is POST .../wp-login.php`,
		Address: "first field",
		Count: []Example{
			{"IPv4", `203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/1.1" 200 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"IPv6, HTTP/2", `2001:db8::50 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/2" 200 381 "-" "Mozilla/5.0"`, "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", `203.0.113.10 - 198.51.100.77 [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/1.1" 200 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"request", `203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php?x=198.51.100.77 HTTP/1.1" 200 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"referer", `203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/1.1" 200 381 "http://198.51.100.77/" "Mozilla/5.0"`, "203.0.113.10"},
			{"user agent", `203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/1.1" 200 381 "-" "Invalid user z from 198.51.100.77 port 1"`, "203.0.113.10"},
		},
		Other: []string{
			`203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "GET /wp-login.php HTTP/1.1" 200 1500 "-" "Mozilla/5.0"`,
			`203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php?action=lostpassword HTTP/1.1" 200 1500 "-" "Mozilla/5.0"`,
		}},
	{ID: FormatHTTPBasic, Program: "cpsrvd, access_log", Service: "http-auth", Source: SourceCPanelAccess,
		Form:    `IP - {user name} [DATE] "{request}" 401 SIZE "{referer}" "{user agent}"; the user name is not "-"`,
		Address: "first field",
		Count: []Example{
			{"IPv4", `203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"IPv6, HTTP/2", `2001:db8::50 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/2" 401 381 "-" "Mozilla/5.0"`, "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", `203.0.113.10 - 198.51.100.77 [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"request", `203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/?x=198.51.100.77 HTTP/1.1" 401 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"referer", `203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "http://198.51.100.77/" "Mozilla/5.0"`, "203.0.113.10"},
			{"user agent", `203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "Invalid user z from 198.51.100.77 port 1"`, "203.0.113.10"},
		},
		Other: []string{
			`203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "Mozilla/5.0"`,
			`203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] "GET /private/ HTTP/1.1" 200 401 "-" "Mozilla/5.0"`,
		}},
	{ID: FormatWordPress, Program: "cpsrvd, access_log", Service: "wordpress", Source: SourceCPanelAccess,
		Form:    `IP - {user name} [DATE] "{request}" 200 SIZE "{referer}" "{user agent}"; the request is POST .../wp-login.php`,
		Address: "first field",
		Count: []Example{
			{"IPv4", `203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/1.1" 200 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"IPv6, HTTP/2", `2001:db8::50 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/2" 200 381 "-" "Mozilla/5.0"`, "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", `203.0.113.10 - 198.51.100.77 [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/1.1" 200 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"request", `203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php?x=198.51.100.77 HTTP/1.1" 200 381 "-" "Mozilla/5.0"`, "203.0.113.10"},
			{"referer", `203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/1.1" 200 381 "http://198.51.100.77/" "Mozilla/5.0"`, "203.0.113.10"},
			{"user agent", `203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php HTTP/1.1" 200 381 "-" "Invalid user z from 198.51.100.77 port 1"`, "203.0.113.10"},
		},
		Other: []string{
			`203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "GET /wp-login.php HTTP/1.1" 200 1500 "-" "Mozilla/5.0"`,
			`203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] "POST /wp-login.php?action=lostpassword HTTP/1.1" 200 1500 "-" "Mozilla/5.0"`,
		}},
	{ID: FormatRoundcubeLogins, Program: "roundcube, userlogins.log", Service: "roundcube", Source: SourceRoundcube, AlertOnly: true,
		Form:    "[DATE]: <SESSION> Failed login for {user name} from IP[ (X-Forwarded-For: {forwarded address})] in session ID (error: -1 or 0)",
		Address: `the word after the only " from ADDRESS" before the last " in session "; behind a proxy also the address can come from the client`,
		Count: []Example{
			{"error 0", "[30-Dec-2026 10:54:37 +0200]: <s> Failed login for u@example.com from 203.0.113.10 in session 0a1b2c3d4e5f6789 (error: 0)", "203.0.113.10"},
			{"1.6.22 and 1.7.7", "[30-Dec-2026 10:54:37 +0200]: <s> Failed login for u@example.com from 2001:db8::50 in session q72r4p84ee42cd1v (error: -1)", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "[30-Dec-2026 10:54:37 +0200]: <s> Failed login for a from 198.51.100.77 in session z from 203.0.113.10 in session 0a1b2c3d4e5f6789 (error: 0)", ""},
			{"forwarded address", "[30-Dec-2026 10:54:37 +0200]: <s> Failed login for u from 203.0.113.10 (X-Forwarded-For: 198.51.100.77) in session e8viv7g7evi1c004 (error: -1)", "203.0.113.10"},
		},
		Other: []string{
			"[30-Dec-2026 10:54:37 +0200]: <s> Failed login for u@example.com from 203.0.113.10 in session 0a1b2c3d4e5f6789 (error: -2)",
		}},
	{ID: FormatRoundcubeErrors, Program: "roundcube, errors.log", Service: "roundcube", Source: SourceRoundcubeErrors, AlertOnly: true,
		Form:    "[DATE]: [<SESSION> ]IMAP Error: Login failed for {user name} against HOST from IP[ (X-Forwarded-For: {forwarded address})]. ... Authentication failed. in FILE",
		Address: `the word after " against HOST from "; refused with a second " from ADDRESS"`,
		Count: []Example{
			{"with a session", "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@example.com against localhost from 203.0.113.10. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", "203.0.113.10"},
			{"Plesk, 1.6.22", "[30-Dec-2026 18:31:07 +0000]: IMAP Error: Login failed for u@example.com against localhost from 2001:db8::50. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", "2001:db8::50"},
		},
		Hostile: []Example{
			{"user name", "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for x against localhost from 198.51.100.77. y against localhost from 203.0.113.10. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", ""},
			{"forwarded address", "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u against localhost from 203.0.113.10 (X-Forwarded-For: 198.51.100.77). AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", "203.0.113.10"},
		},
		Other: []string{
			"[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@example.com against localhost from 203.0.113.10. AUTHENTICATE PLAIN: Maximum number of connections from user+IP exceeded in /x/rcube_imap.php on line 211",
		}},
	{ID: FormatRoundcubeErrors13, Program: "roundcube up to 1.3, errors log", Service: "roundcube", Source: SourceRoundcubeErrors, AlertOnly: true, // from the source of 1.3.17, no captured line
		Form:    "[DATE]: <SESSION> IMAP Error: Login failed for {user name} from IP[ (X-Forwarded-For: {forwarded address})]. ... Authentication failed. in FILE",
		Address: `the word after the only " from ADDRESS"`,
		Count: []Example{
			{"1.3", "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@example.com from 203.0.113.10. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", "203.0.113.10"},
		},
		Hostile: []Example{
			{"user name", "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for x from 198.51.100.77. y from 203.0.113.10. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", ""},
			{"forwarded address", "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u from 203.0.113.10 (X-Forwarded-For: 198.51.100.77). AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", "203.0.113.10"},
		},
		Other: []string{
			"[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@example.com from 203.0.113.10. Could not connect to localhost:143: Connection refused in /x/rcube_imap.php on line 211",
		}},
}

// formatSources has, per format, one bit for each source where Formats lists it.
var formatSources = func() (m [formatCount]uint32) {
	for _, f := range Formats {
		m[f.ID] |= 1 << f.Source
	}
	return m
}()

// listed reports whether Formats has a rule for this format on src.
func listed(id FormatID, src Source) bool {
	return id < formatCount && formatSources[id]&(1<<src) != 0
}

// SelfTest runs every example through a new registry. It returns the names of the formats that
// do not give the expected result, per service; nil when all do. It takes about half a
// millisecond, once, and touches no state of the running detectors.
func SelfTest() map[string][]string {
	return selfTest(NewRegistry(), Formats)
}

func selfTest(r *Registry, formats []Format) map[string][]string {
	var bad map[string][]string
	for _, f := range formats {
		if formatWorks(r, f) {
			continue
		}
		if bad == nil {
			bad = make(map[string][]string)
		}
		bad[f.Service] = append(bad[f.Service], f.ID.String())
	}
	return bad
}

func formatWorks(r *Registry, f Format) bool {
	for _, list := range [][]Example{f.Count, f.Hostile} {
		for _, e := range list {
			if !exampleWorks(r, f, e) {
				return false
			}
		}
	}
	for _, line := range f.Other {
		if res := r.DetectFrom(f.Source, []byte(line)); res.Matched && !res.Verdict.Success {
			return false
		}
	}
	return true
}

func exampleWorks(r *Registry, f Format, e Example) bool {
	res := r.DetectFrom(f.Source, []byte(e.Line))
	if e.IP == "" {
		return !res.Matched
	}
	v := res.Verdict
	return res.Matched && !v.Success && v.Format == f.ID && v.IP.String() == e.IP && v.AlertOnly == f.AlertOnly
}
