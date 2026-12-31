// =============================================================================
// NFTBan v1.179.0 - High-Performance Web Auth Detector (HTTP basic-auth + WordPress login)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: Signal-based AUTHENTICATION-failure detection from web access logs.
//
// meta:name="webauth_detector"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-06-13"
// meta:description="Signal-based web authentication-failure detection (HTTP basic-auth 401 only, WordPress wp-login.php failed credential). OWNS the auth_failure event class on web access logs only — per LOG_SOURCE_OWNERSHIP_AND_MODULE_BOUNDARY_AUDIT.md. Explicitly does NOT own web_abuse events (403 forbidden/deny, xmlrpc floods, wp-login high-rate floods, scanner/probe paths, bad bots) — those belong to BotScan->BotGuard. cPanel /login/ 401 stays owned by PanelDetector (registered first; first-match wins)."
//
// Detection patterns (combined/common access-log format: IP is the first token):
//   - WordPress failed credential: POST /wp-login.php with HTTP 200 (success = 302 redirect;
//     a 200 re-renders the login form = failed). xmlrpc.php is EXCLUDED (web_abuse).
//   - HTTP basic-auth failure: 401 Unauthorized ONLY (apache/nginx), and only when the log
//     names the tried user (v1.240: a "-" user = the challenge = 0 points). 403 Forbidden is
//     web_abuse (authz deny / scanner / WAF block) — NOT matched. xmlrpc.php EXCLUDED.
//
// meta:inventory.files="webauth.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package detector

import (
	"bytes"
	"net/netip"
	"net/url"
)

// Score deltas (REST_401_SCORING_DECISION = CONSERVATIVE_DEFAULT, operator 2026-06-13).
// wp-login failed-credential is a high-confidence auth attack → higher score. Ban threshold
// (scorer TempBan=45) is unchanged: wp-login 20×3=60 → ~3 hits; http-401 8×6=48 → ~6 wrong
// passwords.
//
// v1.240 (BUG-LOGINMON-HTTP401-CHALLENGE-SCORED, owner spec 2026-12-08): a 401 scores
// scoreHTTP401 ONLY when the access log names the user that was tried (the user field of the
// combined/common format is not "-"). Measured with Basic auth (lab, 2026-12-08): Apache httpd
// 2.4 and nginx write the user from the Authorization header on a wrong password and "-" on
// the challenge 401 a browser or client gets before it sends credentials. A "-" therefore
// means "no user recorded", not "no password sent": it scores 0. Before v1.240 every 401
// scored 8, so six normal logins (challenge 401 then 200) within a few minutes banned the
// client. A line whose user field cannot be read (unknown format, a user containing a space
// or a quote) also scores 0.
const (
	scoreWPLoginFail = 20 // POST /wp-login.php failed-credential
	scoreHTTP401     = 8  // HTTP 401 with the tried user logged (wrong password)
)

// WebAuthDetector detects authentication failures in web access logs.
// It owns ONLY the auth_failure event class; web_abuse (xmlrpc/floods/scanners/403)
// is intentionally left to BotScan -> BotGuard.
type WebAuthDetector struct {
	sigWpLogin   []byte // "/wp-login.php" (matched in the REQUEST LINE only)
	sigXmlrpc    []byte // "/xmlrpc.php" — EXCLUDED (web_abuse, BotScan-owned)
	sigPost      []byte // "POST " (matched in the REQUEST LINE only)
	sigLoginPath []byte // "/login/" — cPanel access_log path owned by PanelDetector
}

// NewWebAuthDetector creates a new web-auth detector.
func NewWebAuthDetector() *WebAuthDetector {
	return &WebAuthDetector{
		sigWpLogin:   []byte("/wp-login.php"),
		sigXmlrpc:    []byte("/xmlrpc.php"),
		sigPost:      []byte("POST "),
		sigLoginPath: []byte("/login/"),
	}
}

// Name returns the detector identifier.
func (d *WebAuthDetector) Name() string {
	return "webauth"
}

// extractAccessLogIP returns the IP at the start of a combined/common access-log
// line ("IP - user [date] \"...\" status ..."). Handles IPv4 and IPv6.
func extractAccessLogIP(line []byte) (netip.Addr, bool) {
	sp := bytes.IndexByte(line, ' ')
	if sp <= 0 {
		return netip.Addr{}, false
	}
	addr, err := netip.ParseAddr(string(line[:sp]))
	if err != nil {
		return netip.Addr{}, false
	}
	return addr, true
}

// accessLogUser returns the user field (the third space-separated field) of a common/combined
// access-log line `IP ident user [date] "REQUEST" ...`. ok is false when the line does not have
// exactly three fields before the "[date]" field, or when the user field holds a quote or a
// backslash (an escaped client-supplied name: the request line can no longer be located
// reliably). user is "" when the field is "-" (no user recorded).
func accessLogUser(line []byte) (user []byte, ok bool) {
	var fields [3][]byte
	rest := line
	for i := 0; i < 3; i++ {
		sp := bytes.IndexByte(rest, ' ')
		if sp <= 0 {
			return nil, false
		}
		fields[i] = rest[:sp]
		rest = rest[sp+1:]
	}
	if len(rest) == 0 || rest[0] != '[' {
		return nil, false
	}
	u := fields[2]
	if bytes.ContainsAny(u, "\"\\") {
		return nil, false
	}
	if len(u) == 1 && u[0] == '-' {
		return nil, true
	}
	return u, true
}

// parseRequestAndStatus STRUCTURALLY extracts the request-line content (between the
// first pair of double-quotes: `METHOD path HTTP/x`) and the HTTP status code (the
// numeric token immediately after the request line's closing quote) from a combined
// access-log line: `IP - user [date] "REQUEST" STATUS SIZE "ref" "ua"`.
// This avoids substring pitfalls: the SIZE field can never be read as the status, and
// method/path are checked in the REQUEST LINE only (not the referer/UA). Returns
// (request, status, true) or (nil, 0, false) if the line isn't a parseable access log.
func parseRequestAndStatus(line []byte) (request []byte, status int, ok bool) {
	q1 := bytes.IndexByte(line, '"')
	if q1 < 0 {
		return nil, 0, false
	}
	rel := bytes.IndexByte(line[q1+1:], '"')
	if rel < 0 {
		return nil, 0, false
	}
	q2 := q1 + 1 + rel // index of the closing quote
	req := line[q1+1 : q2]
	// status = first numeric token after the closing quote
	i := q2 + 1
	for i < len(line) && line[i] == ' ' {
		i++
	}
	start := i
	for i < len(line) && line[i] >= '0' && line[i] <= '9' {
		i++
	}
	if i == start {
		return req, 0, false
	}
	n := 0
	for _, c := range line[start:i] {
		n = n*10 + int(c-'0')
	}
	return req, n, true
}

// wpNonCredentialActions are the wp-login.php actions WordPress handles WITHOUT checking a
// password (wp-login.php switch on $action). Every other value, including an unknown one,
// falls through to WordPress's login branch (`default:`), so it IS a credential attempt:
// excluding "anything but empty/login" would let a brute-forcer add ?action=x and never be
// scored.
var wpNonCredentialActions = map[string]bool{
	"lostpassword": true, "retrievepassword": true, "rp": true, "resetpass": true,
	"register": true, "postpass": true, "logout": true, "confirm_admin_email": true,
	"confirmaction": true, "checkemail": true, "entered_recovery_mode": true,
}

// wpCredentialPost reports whether a POST request line to wp-login.php is a credential
// (login) attempt: its action query parameter (as PHP decodes it; the last one wins) is not
// one of the non-credential actions.
func wpCredentialPost(req []byte) bool {
	// request line: "POST <target> HTTP/x"
	rest := req[len("POST "):]
	if sp := bytes.IndexByte(rest, ' '); sp >= 0 {
		rest = rest[:sp]
	}
	q := bytes.IndexByte(rest, '?')
	if q < 0 {
		return true // no query: the login form
	}
	vals, _ := url.ParseQuery(string(rest[q+1:])) // keeps the pairs that decode
	acts := vals["action"]
	if len(acts) == 0 {
		return true
	}
	// exact match: WordPress compares $action case-sensitively, so "LostPassword" reaches
	// its login branch and must count
	return !wpNonCredentialActions[acts[len(acts)-1]]
}

// accepts: web server access logs, and the cPanel access_log (where the PanelDetector runs
// first and owns POST /login/ 401, exactly as the old first-match order did).
func (d *WebAuthDetector) accepts(src Source) bool {
	return src == SourceWebAccess || src == SourceCPanelAccess
}

func (d *WebAuthDetector) detectSource(src Source, line []byte) Result {
	if !d.accepts(src) {
		return Result{}
	}
	return fromBool(d.Detect(line))
}

// Detect matches AUTH-failure events only. web_abuse is excluded by design.
func (d *WebAuthDetector) Detect(line []byte) (Verdict, bool) {
	req, status, ok := parseRequestAndStatus(line)
	if !ok {
		return Verdict{}, false
	}
	// xmlrpc (in the REQUEST) is web_abuse (BotScan -> BotGuard), never auth_failure.
	if bytes.Contains(req, d.sigXmlrpc) {
		return Verdict{}, false
	}

	// WordPress failed credential: POST /wp-login.php (in the REQUEST line) with HTTP
	// status 200 (success = 302 redirect; a 200 re-renders the login form = failed).
	// Status is parsed structurally so the bytes-sent field can't be mistaken for it,
	// and method/path are checked in the request line so a referer/UA mentioning
	// /wp-login.php can't false-match. High-rate FLOODS are web_abuse (BotScan), not here.
	//
	// v1.238 (owner 2026-11-21, srv4 incident): only a CREDENTIAL post counts. A POST to
	// wp-login.php with a non-credential action (lost password, reset, register, ...) that
	// re-renders its form with 200 is not a failed login; scoring it banned an admin who
	// asked for a password reset three times. A credential POST answered 302 is a successful
	// login and is reported as such (Success verdict; it clears the score, never a ban).
	if bytes.HasPrefix(req, d.sigPost) && bytes.Contains(req, d.sigWpLogin) && (status == 200 || status == 302) {
		if !wpCredentialPost(req) {
			return Verdict{}, false
		}
		if addr, ok := extractAccessLogIP(line); ok {
			if status == 302 {
				return Verdict{IP: addr, Reason: ReasonWordPressWPLogin, Service: "wordpress", Success: true}, true
			}
			return Verdict{IP: addr, Format: FormatWordPress, Reason: ReasonWordPressWPLogin, ScoreDelta: scoreWPLoginFail, Service: "wordpress"}, true
		}
	}

	// HTTP basic-auth failure: status 401 ONLY. 403 Forbidden is NOT matched — it is
	// authorization/deny (scanner probes, WAF/IP blocks) = web_abuse (BotScan->BotGuard);
	// matching it would make LoginMon a second BotScan. cPanel /login/ 401 stays
	// PanelDetector-owned (registered first); the /login/ guard keeps this correct even
	// if called out of order.
	// v1.240: only a 401 whose access-log line names the tried user is a failed password
	// (see scoreHTTP401). A challenge 401 ("-"), and a line whose user field cannot be read,
	// produce no verdict: 0 points, no event. This also keeps form logins that answer 401
	// with no Basic-auth user (Roundcube, cPanel /login/) from being counted here a second
	// time next to their own detector.
	if status == 401 && !bytes.Contains(req, d.sigLoginPath) {
		if user, ok := accessLogUser(line); !ok || len(user) == 0 {
			return Verdict{}, false
		}
		if addr, ok := extractAccessLogIP(line); ok {
			return Verdict{IP: addr, Format: FormatHTTPBasic, Reason: ReasonGenericAuthFail, ScoreDelta: scoreHTTP401, Service: "http-auth"}, true
		}
	}

	return Verdict{}, false
}
