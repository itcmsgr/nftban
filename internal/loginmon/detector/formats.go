// =============================================================================
// NFTBan v1.243 - The message formats LoginMon understands
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: One table: for each supported log format its rule, an example of a failure and a hostile line.
//
// meta:name="detector_formats"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="A format without an entry here is not supported. Each entry says which part the server writes and which part a client can influence, and has a failure line with its address and a hostile line that must not give the address a client typed. The Go tests, the self-test of nftband at its start and the coverage table read this one table. Addresses are documentation addresses."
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

// Format is one supported log line form.
type Format struct {
	ID      string // stable name
	Service string // Verdict.Service, and the row of the coverage table
	Source  Source
	// Rule: where the address is and why a client cannot choose it.
	Rule string
	// Client: what a client can influence in the line.
	Client string
	Line   string // a failed login
	IP     string // the address the server wrote
	// Hostile is a line in which a client typed 198.51.100.77. HostileIP is the right answer:
	// the address of the server, or "" when the line must be refused.
	Hostile, HostileIP string
	// Other is a line of the same program that is no failed login.
	Other     string
	AlertOnly bool // never bans
}

// Formats is the list of supported line forms. A test fails when a detector reason has none.
var Formats = []Format{
	{ID: "ssh_failed_password", Service: "ssh", Source: SourceJournal,
		Rule: "last 'from IP port N ssh2' of an sshd line", Client: "user name",
		Line: "sshd-session[9]: Failed password for root from 203.0.113.10 port 2222 ssh2", IP: "203.0.113.10",
		Hostile: "sshd[1]: Failed password for invalid user x from 198.51.100.77 port 1 ssh2 from 203.0.113.10 port 2222 ssh2", HostileIP: "203.0.113.10",
		Other: "sshd-session[9]: Disconnected from user root 203.0.113.10 port 5"},
	{ID: "ssh_invalid_user", Service: "ssh", Source: SourceJournal,
		Rule: "last 'from IP port N' of an sshd line", Client: "user name",
		Line: "sshd[1]: Invalid user test from 2001:db8::50 port 4", IP: "2001:db8::50",
		Hostile: "sshd[1]: Invalid user a from 198.51.100.77 b", HostileIP: "",
		Other: "sshd[1]: Server listening on 0.0.0.0 port 22."},
	{ID: "dovecot_auth_failed", Service: "dovecot", Source: SourceJournal,
		Rule: "rip= after the closed user=<...> field", Client: "user name",
		Line: "dovecot: imap-login: Disconnected (auth failed, 1 attempts in 2 secs): user=<u@example.com>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1, session=<x>", IP: "203.0.113.10",
		Hostile: "dovecot: imap-login: Disconnected (auth failed, 1 attempts in 2 secs): user=<x, rip=198.51.100.77, y>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1, session=<x>", HostileIP: "203.0.113.10",
		Other: "dovecot: imap-login: Disconnected: Inactivity (no auth attempts in 180 secs): user=<>, rip=203.0.113.10, lip=192.0.2.1"},
	{ID: "dovecot_file", Service: "dovecot", Source: SourceDovecotFile,
		Rule: "as dovecot_auth_failed, in Dovecot's own log file", Client: "user name",
		Line: "Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, 1 attempts in 2 secs): user=<u>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1, session=<x>", IP: "203.0.113.10",
		Hostile: "Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, 1 attempts): user=<x, rip=198.51.100.77, y>, method=PLAIN, rip=203.0.113.10, lip=192.0.2.1", HostileIP: "203.0.113.10",
		Other: "Dec 05 20:51:43 master: Info: Dovecot v2.3.21 starting up for imap, pop3"},
	{ID: "postfix_sasl", Service: "postfix", Source: SourceJournal,
		Rule: "host[IP] at the start of the smtpd message", Client: "sasl_username at the end",
		Line: "postfix/smtpd[5]: warning: unknown[203.0.113.10]: SASL LOGIN authentication failed: authentication failure", IP: "203.0.113.10",
		Hostile: "postfix/smtpd[5]: warning: unknown[203.0.113.10]: SASL LOGIN authentication failed: x, sasl_username=[198.51.100.77]", HostileIP: "203.0.113.10",
		Other: "postfix/smtpd[5]: connect from unknown[203.0.113.10]"},
	{ID: "exim_authenticator_failed", Service: "exim", Source: SourceEximMainlog,
		Rule: "the bracket of the connection, not the HELO text in parentheses", Client: "HELO name, set_id",
		Line: "2026-04-03 08:12:33 dovecot_plain authenticator failed for (User) [203.0.113.10]:58023 I=[192.0.2.1]:465: 535 Incorrect authentication data", IP: "203.0.113.10",
		Hostile: "2026-04-03 08:12:33 login authenticator failed for H=([198.51.100.77]) [203.0.113.10]: 535 Incorrect authentication data", HostileIP: "203.0.113.10",
		Other: "2026-04-03 08:12:33 no host name found for IP address 203.0.113.10"},
	{ID: "pureftpd_auth_failed", Service: "pure-ftpd", Source: SourceJournal,
		Rule: "(?@IP) at the start of the message", Client: "user name",
		Line: "pure-ftpd[1]: (?@203.0.113.10) [WARNING] Authentication failed for user [u]", IP: "203.0.113.10",
		Hostile: "pure-ftpd[1]: (?@203.0.113.10) [WARNING] Authentication failed for user [198.51.100.77]", HostileIP: "203.0.113.10",
		Other: "pure-ftpd[1]: (?@203.0.113.10) [INFO] New connection from 203.0.113.10"},
	{ID: "vsftpd_fail_login", Service: "vsftpd", Source: SourceVsftpdFile,
		Rule: "Client \"IP\" at the end of a FAIL LOGIN line", Client: "user name",
		Line: "Mon Jun 13 10:00:00 2026 [pid 1234] [bob] FAIL LOGIN: Client \"203.0.113.10\"", IP: "203.0.113.10",
		Hostile: "Wed Dec  2 12:00:00 2026 [pid 1234] [x Client \"198.51.100.77\"] FAIL LOGIN: Client \"203.0.113.10\"", HostileIP: "203.0.113.10",
		Other: "Mon Jun 13 10:00:00 2026 [pid 1234] CONNECT: Client \"203.0.113.10\""},
	{ID: "proftpd_no_such_user", Service: "proftpd", Source: SourceProftpdFile,
		Rule: "(host[IP]) of the session, before the message", Client: "user name",
		Line: "192.0.2.1 (203.0.113.10[203.0.113.10]) - USER anonymous: no such user found from 203.0.113.10 [203.0.113.10] to 192.0.2.1:21", IP: "203.0.113.10",
		Hostile: "0.0.0.0 (203.0.113.10[203.0.113.10]) - USER x: no such user found from 198.51.100.77 [198.51.100.77] (Login failed): Incorrect password", HostileIP: "203.0.113.10",
		Other: "192.0.2.1 (203.0.113.10[203.0.113.10]) - FTP session opened."},
	{ID: "directadmin_failed_login", Service: "directadmin", Source: SourceDirectAdmin,
		Rule: "'IP' at the start of the message", Client: "account name",
		Line: "2026:12:02-12:00:00: '203.0.113.10' 1 failed login attempts. Account 'admin'", IP: "203.0.113.10",
		Hostile: "2026:12:02-12:00:00: '203.0.113.10' 1 failed login attempts. Account '198.51.100.77'", HostileIP: "203.0.113.10",
		Other: "2026:12:02-12:00:00: '203.0.113.10' successful login to 'admin' after 1 attempts"},
	{ID: "cpanel_login_401", Service: "cpanel", Source: SourceCPanelAccess,
		Rule: "first field of the access log, POST /login/ with answer 401", Client: "request, referer, user agent",
		Line: "203.0.113.10 - x [02/Dec/2026:12:00:00 -0000] \"POST /login/?login_only=1 HTTP/1.1\" 401 0 \"-\" \"Mozilla/5.0\"", IP: "203.0.113.10",
		Hostile: "203.0.113.10 - x [02/Dec/2026:12:00:00 -0000] \"POST /login/?login_only=1 HTTP/1.1\" 401 0 \"-\" \"198.51.100.77\"", HostileIP: "203.0.113.10",
		Other: "203.0.113.10 - - [02/Dec/2026:12:00:00 -0000] \"GET /img/logo.png HTTP/1.1\" 200 10 \"-\" \"Mozilla/5.0\""},
	{ID: "plesk_failed_login", Service: "plesk", Source: SourcePleskPanel,
		Rule: "'from IP x' at the end of the line", Client: "login name",
		Line: "[2026-12-02 12:54:28.323] 1127965:6b1015044efb4 ERR [panel] [Action Log] Failed login attempt with login 'admin' from IP 203.0.113.10", IP: "203.0.113.10",
		Hostile: "[2026-12-02 12:54:28.323] 1:2 ERR [panel] [Action Log] Failed login attempt with login 'x' from IP 198.51.100.77 (via proxy)", HostileIP: "",
		Other: "[2026-12-02 12:54:28.323] 1:2 INFO [panel] task done for 203.0.113.10"},
	{ID: "http_basic_401", Service: "http-auth", Source: SourceWebAccess,
		Rule: "first field of the access log, answer 401 with a user name", Client: "user name, request, referer, user agent",
		Line: "203.0.113.10 - admin [02/Dec/2026:12:00:00 +0000] \"GET /private/ HTTP/1.1\" 401 381 \"-\" \"Mozilla/5.0\"", IP: "203.0.113.10",
		Hostile: "203.0.113.10 - 198.51.100.77 [02/Dec/2026:12:00:00 +0000] \"GET /private/ HTTP/1.1\" 401 381 \"-\" \"198.51.100.77\"", HostileIP: "203.0.113.10",
		Other: "203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] \"GET /private/ HTTP/1.1\" 401 381 \"-\" \"Mozilla/5.0\""},
	{ID: "wordpress_login", Service: "wordpress", Source: SourceWebAccess,
		Rule: "first field of the access log, POST wp-login.php with answer 200", Client: "request, referer, user agent",
		Line: "203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] \"POST /wp-login.php HTTP/1.1\" 200 1500 \"-\" \"Mozilla/5.0\"", IP: "203.0.113.10",
		Hostile: "203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] \"POST /wp-login.php HTTP/1.1\" 200 1500 \"-\" \"Invalid user z from 198.51.100.77 port 1\"", HostileIP: "203.0.113.10",
		Other: "203.0.113.10 - - [02/Dec/2026:12:00:00 +0000] \"GET /wp-login.php HTTP/1.1\" 200 1500 \"-\" \"Mozilla/5.0\""},
	{ID: "roundcube_userlogins", Service: "roundcube", Source: SourceRoundcube, AlertOnly: true,
		Rule: "the word after the only ' from ADDRESS' before the last ' in session '; error -1 or 0", Client: "user name; behind a proxy also the address",
		Line: "[02-Dec-2026 12:00:00 +0000]: <s> Failed login for u@example.com from 203.0.113.10 in session 0a1b2c3d4e5f6789 (error: 0)", IP: "203.0.113.10",
		Hostile: "[02-Dec-2026 12:00:00 +0000]: <s> Failed login for a from 198.51.100.77 in session z from 203.0.113.10 in session 0a1b2c3d4e5f6789 (error: 0)", HostileIP: "",
		Other: "[02-Dec-2026 12:00:00 +0000]: <s> Failed login for u@example.com from 203.0.113.10 in session 0a1b2c3d4e5f6789 (error: -2)"},
	{ID: "roundcube_errors", Service: "roundcube", Source: SourceRoundcubeErrors, AlertOnly: true,
		Rule: "the word after ' against HOST from '; refused with a second ' from ADDRESS'", Client: "user name, X-Forwarded-For",
		Line: "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@example.com against localhost from 203.0.113.10. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211 (POST /?_task=login)", IP: "203.0.113.10",
		Hostile: "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for x against localhost from 198.51.100.77. y against localhost from 203.0.113.10. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", HostileIP: "",
		Other: "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@example.com against localhost from 203.0.113.10. AUTHENTICATE PLAIN: Maximum number of connections from user+IP exceeded in /x/rcube_imap.php on line 211"},
	{ID: "roundcube_errors_1_3", Service: "roundcube", Source: SourceRoundcubeErrors, AlertOnly: true, // from the source of 1.3.17, no captured line
		Rule: "the word after the only ' from ADDRESS'", Client: "user name, X-Forwarded-For",
		Line: "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@example.com from 203.0.113.10. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211 (POST /?_task=login)", IP: "203.0.113.10",
		Hostile: "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for x against localhost from 198.51.100.77. y from 203.0.113.10. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211", HostileIP: "",
		Other: "[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@example.com from 203.0.113.10. Could not connect to localhost:143: Connection refused in /x/rcube_imap.php on line 211"},
}

// SelfTest runs every example through a new registry. It returns the names of the formats that
// do not give the expected result, per service; nil when all do. It takes well under a
// millisecond and touches no state of the running detectors.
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
		bad[f.Service] = append(bad[f.Service], f.ID)
	}
	return bad
}

func formatWorks(r *Registry, f Format) bool {
	failure := func(line, want string) bool {
		res := r.DetectFrom(f.Source, []byte(line))
		if want == "" {
			return !res.Matched
		}
		return res.Matched && !res.Verdict.Success && res.Verdict.IP.String() == want && res.Verdict.AlertOnly == f.AlertOnly
	}
	other := r.DetectFrom(f.Source, []byte(f.Other))
	return failure(f.Line, f.IP) && failure(f.Hostile, f.HostileIP) && (!other.Matched || other.Verdict.Success)
}
