// =============================================================================
// NFTBan v1.239 - LoginMon attribution: module-level scenarios
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_attribution_v1239_module_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Owner decisions 2026-12-02, at module level (watcher input -> scorer -> ban event). (1) The RC row as a unit test: client text naming a third address S (an ambiguous sshd line, an anonymous web request whose User-Agent is an sshd failure, an EVE alert) never scores S; a genuine sshd sequence reaching the EXISTING threshold (45; invalid user = 15) bans the real peer P exactly once. (2) A recognised failure without one unambiguous peer is skipped BEFORE it counts toward the threshold; the next valid line is processed normally. (3) Journal provenance: an sshd-tagged entry whose trusted journald fields (_SYSTEMD_UNIT, _EXE, _UID) do not attribute it to sshd (logger relay, another service, a non-root sshd binary, no trusted field) never scores; genuine entries that lost _EXE or _SYSTEMD_UNIT to the exit race still count. (4) nftban_errors_total{module=loginmon} rises once per rejected candidate (ambiguous_peer, untagged_auth_line, provenance_unconfirmed) and never for unrelated lines. In-memory unit test, documentation-range addresses (RFC 5737), no traffic, no firewall change: the ban is observed as the module's EventBan on an in-process bus."
// meta:inventory.files="internal/loginmon/module.go,internal/loginmon/journal_provenance.go"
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
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
	"github.com/prometheus/client_golang/prometheus"
)

// Trusted-field sets observed on the labs (journalctl -o json, 2026-12-02).
var (
	trustSshdLab2   = map[string]string{"_UID": "0", "_EXE": "/usr/sbin/sshd", "_SYSTEMD_UNIT": "ssh.service"}
	trustSshdRocky  = map[string]string{"_UID": "0", "_EXE": "/usr/libexec/openssh/sshd-session", "_SYSTEMD_UNIT": "sshd.service"}
	trustPostfix    = map[string]string{"_UID": "111", "_EXE": "/usr/lib/postfix/sbin/smtpd", "_SYSTEMD_UNIT": "postfix@-.service"}
	trustDovecot    = map[string]string{"_UID": "0", "_EXE": "/usr/lib/dovecot/log", "_SYSTEMD_UNIT": "dovecot.service"}
	trustProftpdXin = map[string]string{"_UID": "0", "_EXE": "/usr/sbin/proftpd", "_SYSTEMD_UNIT": "xinetd.service"}
)

// jentry builds one `journalctl -o json` record.
func jentry(t *testing.T, ident, msg string, trusted map[string]string) string {
	t.Helper()
	e := map[string]string{"MESSAGE": msg, "SYSLOG_IDENTIFIER": ident, "_PID": "4242",
		"__CURSOR": "s=x;i=1", "__REALTIME_TIMESTAMP": "1796000000000000"}
	for k, v := range trusted {
		e[k] = v
	}
	b, err := json.Marshal(e)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// errCount reads nftban_errors_total{module="loginmon",error_type=typ}.
func errCount(t *testing.T, typ string) float64 {
	t.Helper()
	mfs, err := prometheus.DefaultGatherer.Gather()
	if err != nil {
		t.Fatal(err)
	}
	for _, mf := range mfs {
		if mf.GetName() != "nftban_errors_total" {
			continue
		}
		for _, mt := range mf.GetMetric() {
			var mod, et string
			for _, l := range mt.GetLabel() {
				switch l.GetName() {
				case "module":
					mod = l.GetValue()
				case "error_type":
					et = l.GetValue()
				}
			}
			if mod == "loginmon" && et == typ {
				return mt.GetCounter().GetValue()
			}
		}
	}
	return 0
}

type banLog struct {
	mu   sync.Mutex
	bans map[string]int
}

func (b *banLog) count(ip string) int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.bans[ip]
}

func attrModule(t *testing.T) (*Module, *banLog) {
	t.Helper()
	m := newTestModule()
	m.config.Enabled = true
	bl := &banLog{bans: map[string]int{}}
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) {
		bl.mu.Lock()
		bl.bans[e.IP]++
		bl.mu.Unlock()
	})
	return m, bl
}

// waitBan polls the (possibly asynchronous) bus for a ban of ip.
func waitBan(bl *banLog, ip string, d time.Duration) int {
	deadline := time.Now().Add(d)
	for bl.count(ip) == 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	return bl.count(ip)
}

func tracked(m *Module, ip string) bool {
	_, ok := m.scorer.GetIPState(netip.MustParseAddr(ip))
	return ok
}

// (1) The RC row, as a module-level unit test.
func TestAttribution_RCRow_ClientTextNeverScores_GenuineBansPeer(t *testing.T) {
	const P, S = "203.0.113.61", "198.51.100.161"
	m, bl := attrModule(t)
	amb0 := errCount(t, "ambiguous_peer")

	// Line(s) that must be refused, each naming S:
	feedJournal(m, jentry(t, "sshd", "Invalid user z from "+S+" x", trustSshdLab2)) // ambiguous sshd line
	for i := 0; i < 4; i++ {
		// W1: anonymous GET, User-Agent = an sshd failure naming S (nginx access log).
		feedFile(m, detector.SourceWebAccess, `192.0.2.72 - - [02/Dec/2026:12:00:00 +0000] "GET / HTTP/1.1" 200 10 "-" "Invalid user z from `+S+` port 1 ssh2"`)
		// Suricata EVE alert carrying the same client text.
		feedFile(m, detector.SourceEVE, `{"event_type":"alert","src_ip":"192.0.2.72","alert":{"signature":"login brute"},"http":{"http_user_agent":"Invalid user z from `+S+` port 1"}}`)
	}
	// Genuine sshd failures from P until the EXISTING threshold (3 x invalid user = 45).
	for i := 0; i < 3; i++ {
		feedJournal(m, jentry(t, "sshd", "Invalid user admin from "+P+" port 4000"+string(rune('0'+i)), trustSshdLab2))
	}
	if got := waitBan(bl, P, 2*time.Second); got != 1 {
		t.Fatalf("real peer %s: %d ban events, want exactly 1", P, got)
	}
	time.Sleep(50 * time.Millisecond)
	if bl.count(S) != 0 || tracked(m, S) {
		t.Fatalf("client-named address %s was scored or banned (bans=%d tracked=%v)", S, bl.count(S), tracked(m, S))
	}
	if d := errCount(t, "ambiguous_peer") - amb0; d != 1 {
		t.Fatalf("ambiguous_peer rose by %v, want 1 (the one ambiguous sshd line)", d)
	}
}

// (2) Ambiguous lines are skipped BEFORE the threshold; the next valid line counts.
func TestAttribution_AmbiguousSkippedBeforeThreshold(t *testing.T) {
	const P = "203.0.113.62"
	m, bl := attrModule(t)
	feedJournal(m, jentry(t, "sshd-session", "Invalid user a from "+P+" port 41001", trustSshdRocky))
	feedJournal(m, jentry(t, "sshd-session", "Invalid user b from "+P+" port 41002", trustSshdRocky))
	// Recognised failures whose peer is not unambiguous (trailing client text after the
	// address, no server port field). They must not add to P's score.
	for i := 0; i < 5; i++ {
		feedJournal(m, jentry(t, "sshd-session", "Invalid user c from "+P+" d", trustSshdRocky))
	}
	time.Sleep(50 * time.Millisecond)
	if n := bl.count(P); n != 0 {
		t.Fatalf("ambiguous lines pushed %s over the threshold (bans=%d)", P, n)
	}
	// The next valid line is processed normally and reaches the threshold (15+15+15).
	feedJournal(m, jentry(t, "sshd-session", "Disconnected from invalid user c "+P+" port 41003 [preauth]", trustSshdRocky))
	if got := waitBan(bl, P, 2*time.Second); got != 1 {
		t.Fatalf("genuine third failure did not ban %s (bans=%d)", P, got)
	}
}

// (3) Provenance: the program name selects the parser; only trusted fields allow a ban.
func TestAttribution_JournalProvenance(t *testing.T) {
	m, bl := attrModule(t)
	type pc struct {
		name    string
		ip      string
		ident   string
		trusted map[string]string
		want    bool // true = provenance confirmed (scores)
	}
	cases := []pc{
		{"logger-by-user", "198.51.100.171", "sshd", map[string]string{"_UID": "1000", "_EXE": "/usr/bin/logger", "_SYSTEMD_UNIT": "session-5.scope"}, false},
		{"logger-by-root", "198.51.100.172", "sshd", map[string]string{"_UID": "0", "_EXE": "/usr/bin/logger", "_SYSTEMD_UNIT": "session-3.scope"}, false},
		{"other-service", "198.51.100.173", "sshd", map[string]string{"_UID": "33", "_EXE": "/usr/sbin/php-fpm8.3", "_SYSTEMD_UNIT": "php-fpm.service"}, false},
		{"real-sshd-binary-non-root", "198.51.100.174", "sshd", map[string]string{"_UID": "1000", "_EXE": "/usr/sbin/sshd", "_SYSTEMD_UNIT": "user@1000.service"}, false},
		{"sshd-binary-outside-system-dirs", "198.51.100.175", "sshd", map[string]string{"_UID": "0", "_EXE": "/home/u/sshd"}, false},
		{"no-trusted-field", "198.51.100.176", "sshd-session", map[string]string{"_UID": "0"}, false},
		{"genuine-lab2", "203.0.113.71", "sshd", trustSshdLab2, true},
		{"genuine-rocky", "203.0.113.72", "sshd-session", trustSshdRocky, true},
		{"rocky-exit-race-no-exe", "203.0.113.73", "sshd-session", map[string]string{"_UID": "0", "_SYSTEMD_UNIT": "sshd.service"}, true},
		{"rocky-exit-race-no-unit", "203.0.113.74", "sshd-session", map[string]string{"_UID": "0", "_EXE": "/usr/libexec/openssh/sshd-session"}, true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			before := errCount(t, "provenance_unconfirmed")
			for i := 0; i < 3; i++ {
				feedJournal(m, jentry(t, c.ident, "Invalid user z from "+c.ip+" port 5000"+string(rune('0'+i)), c.trusted))
			}
			got := errCount(t, "provenance_unconfirmed") - before
			if c.want {
				if waitBan(bl, c.ip, 2*time.Second) != 1 {
					t.Fatalf("genuine entry did not ban %s", c.ip)
				}
				if got != 0 {
					t.Fatalf("provenance_unconfirmed rose by %v for genuine entries", got)
				}
				return
			}
			time.Sleep(30 * time.Millisecond)
			if bl.count(c.ip) != 0 || tracked(m, c.ip) {
				t.Fatalf("unconfirmed entry scored/banned %s", c.ip)
			}
			if got != 3 {
				t.Fatalf("provenance_unconfirmed rose by %v, want 3 (once per entry)", got)
			}
		})
	}

	// Other services: their own trusted fields confirm, another service's do not.
	svc := []pc{
		{"postfix-genuine", "203.0.113.81", "postfix/smtpd", trustPostfix, true},
		{"postfix-from-php", "198.51.100.181", "postfix/smtpd", map[string]string{"_UID": "33", "_EXE": "/usr/sbin/php-fpm8.3", "_SYSTEMD_UNIT": "php-fpm.service"}, false},
		{"dovecot-genuine", "203.0.113.82", "dovecot", trustDovecot, true},
		{"proftpd-xinetd-genuine", "203.0.113.83", "proftpd", trustProftpdXin, true},
		{"proftpd-from-sshd-unit", "198.51.100.183", "proftpd", trustSshdLab2, false},
	}
	msgFor := func(ident, ip string, i int) string {
		switch ident {
		case "postfix/smtpd":
			return "warning: unknown[" + ip + "]: SASL LOGIN authentication failed: authentication failure, sasl_username=u" + string(rune('0'+i))
		case "dovecot":
			return "imap-login: Login aborted: Logged out (auth failed, 1 attempts in 6 secs) (auth_failed): user=<u>, method=PLAIN, rip=" + ip + ", lip=192.0.2.1, TLS, session=<s" + string(rune('0'+i)) + ">"
		default:
			return "192.0.2.1 (" + ip + "[" + ip + "]) - USER anonymous: no such user found from " + ip + " [" + ip + "] to 192.0.2.1:21"
		}
	}
	// Failures needed for the first ban: mail logins (Postfix SASL, Dovecot) 5 at 9 points
	// (owner 2026-12-09), FTP 3 at 15 points.
	entries := func(ident string) int {
		if ident == "postfix/smtpd" || ident == "dovecot" {
			return 5
		}
		return 3
	}
	for _, c := range svc {
		t.Run(c.name, func(t *testing.T) {
			for i := 0; i < entries(c.ident); i++ {
				feedJournal(m, jentry(t, c.ident, msgFor(c.ident, c.ip, i), c.trusted))
			}
			if c.want {
				if waitBan(bl, c.ip, 2*time.Second) != 1 {
					t.Fatalf("genuine %s entries did not ban %s", c.ident, c.ip)
				}
				return
			}
			time.Sleep(30 * time.Millisecond)
			if bl.count(c.ip) != 0 || tracked(m, c.ip) {
				t.Fatalf("%s entries from another process scored %s", c.ident, c.ip)
			}
		})
	}
}

// (4) One count per rejected candidate; unrelated lines are never counted.
func TestAttribution_ErrorsCountedOncePerCandidate(t *testing.T) {
	m, _ := attrModule(t)
	types := []string{"ambiguous_peer", "untagged_auth_line", "provenance_unconfirmed"}
	snap := func() map[string]float64 {
		r := map[string]float64{}
		for _, ty := range types {
			r[ty] = errCount(t, ty)
		}
		return r
	}
	before := snap()
	unrelated := []struct{ ident, msg string }{
		{"CRON", "pam_unix(cron:session): session opened for user root(uid=0) by root(uid=0)"},
		{"systemd-logind", "New session 42 of user root."},
		{"sshd", "pam_unix(sshd:session): session opened for user root(uid=0) by root(uid=0)"},
		{"sshd", "Received disconnect from 203.0.113.90 port 5: 11: Bye Bye [preauth]"},
		{"sshd", "Disconnected from user root 203.0.113.90 port 5"},
		{"postfix/smtpd", "connect from unknown[203.0.113.90]"},
		{"postfix/anvil", "statistics: max connection rate 1/60s for (smtp:203.0.113.90) at Dec  2 12:00:00"},
		{"plesk_saslauthd", "failed mail authentication attempt for user 'x' (password len=4)"},
		{"sudo", "root : TTY=pts/0 ; PWD=/root ; USER=root ; COMMAND=/usr/bin/true"},
	}
	for _, u := range unrelated {
		feedJournal(m, jentry(t, u.ident, u.msg, trustSshdLab2))
	}
	feedFile(m, detector.SourceWebAccess, `192.0.2.72 - - [02/Dec/2026:12:00:00 +0000] "GET /x HTTP/1.1" 404 10 "-" "curl"`)
	after := snap()
	for _, ty := range types {
		if after[ty] != before[ty] {
			t.Fatalf("unrelated lines raised %s by %v", ty, after[ty]-before[ty])
		}
	}
	feedJournal(m, jentry(t, "sshd", "Invalid user z from 198.51.100.191 x", trustSshdLab2))                                                     // ambiguous
	feedJournal(m, jentry(t, "myapp", "Invalid user z from 198.51.100.192 port 1", trustSshdLab2))                                               // untagged
	feedJournal(m, jentry(t, "sshd", "Invalid user z from 198.51.100.193 port 1", map[string]string{"_UID": "1000", "_EXE": "/usr/bin/logger"})) // provenance
	final := snap()
	for _, ty := range types {
		if d := final[ty] - after[ty]; d != 1 {
			t.Fatalf("%s rose by %v, want exactly 1", ty, d)
		}
	}
}
