// =============================================================================
// NFTBan v1.240 - Mail-auth repeat offenders: capped escalation (24 h, never permanent)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="mail_auth"
// meta:type="package"
// meta:version="1.240.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Which bans.log rows are mail-auth bans, and the distinct mail-auth enforcement count that leads to one 24 h ban (owner GO 2026-12-08)"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package escalation

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/banlog"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// v1.240 mail-auth escalation cap (owner GO 2026-12-08, LAB_mail_401): a mail client with a
// stale password is banned for 15 min again and again (each real Dovecot failure = 15
// points, ban at 45). At the 10th such ban the general persistent escalation made the IP
// PERMANENT on all ports. Mail-auth bans now have their own rule:
//
//   - MailAuthEscalationThreshold DISTINCT mail-auth enforcements of one IP within
//     MailAuthEscalationPeriod → one ban of MailAuthEscalationBan (24 h). Never permanent.
//   - Mail-auth bans do not feed the general permanent counter (CountRecentBans).
//
// The values are constants, not config keys: 20 is the owner's proposed RC policy value and
// persistent.conf has no reader for a per-reason section (every config key needs a reader).
const (
	MailAuthEscalationThreshold = 20
	MailAuthEscalationPeriod    = 24 * time.Hour
	MailAuthEscalationBan       = 24 * time.Hour

	// MailAuthEscalationReasonPrefix starts the reason of the 24 h ban row (bans.log, kernel
	// ban request). Readers (CountRecentBans, MailAuthBanHistory, nftban search) key on it.
	MailAuthEscalationReasonPrefix = "mail-auth repeat offender"

	// rebanSlack: a bans.log row is written just after the kernel accepted the ban, so a
	// new ban right after the previous one expired can be logged up to about a second
	// "early" against the previous row's time + timeout.
	rebanSlack = 2 * time.Second
)

// mailAuthReasons are the LoginMon reasons (bans.log REASON of a source "login" row) that a
// mail login failure produces: internal/loginmon/detector/mail.go. Roundcube (webmail, an
// HTTP login, detector/roundcube.go) is not in the list; nor are the "_subnet" reasons (a
// subnet ban row names a prefix, never the per-IP rows counted here).
var mailAuthReasons = map[string]bool{
	detector.ReasonName[detector.ReasonDovecotAuthFail]: true, // dovecot_auth_fail (Dovecot summary line)
	detector.ReasonName[detector.ReasonDovecotPamFail]:  true, // dovecot_pam_fail  (PAM dovecot:auth)
	detector.ReasonName[detector.ReasonPostfixSASL]:     true, // postfix_sasl_fail (Postfix SASL)
	detector.ReasonName[detector.ReasonEximAuthFail]:    true, // exim_auth_fail    (Exim authenticator)
}

// MailAuthReasons returns the mail-auth reasons, sorted (documentation, tests).
func MailAuthReasons() []string {
	out := make([]string, 0, len(mailAuthReasons))
	for r := range mailAuthReasons {
		out = append(out, r)
	}
	sort.Strings(out)
	return out
}

// IsMailAuthBan reports whether a ban with this bans.log source and reason is a mail-auth
// ban: a LoginMon ban for a mail login failure, or the mail-auth 24 h ban itself.
func IsMailAuthBan(source, reason string) bool {
	if source != banlog.SourceLogin {
		return false
	}
	return mailAuthReasons[reason] || isMailAuthEscalationReason(reason)
}

func isMailAuthEscalationReason(reason string) bool {
	return strings.HasPrefix(reason, MailAuthEscalationReasonPrefix)
}

// MailAuthEscalationReason is the reason of the 24 h ban: it says it is a mail-auth ban,
// how long, and that it covers all ports (the global ban set has no port match).
func MailAuthEscalationReason(distinct int) string {
	return fmt.Sprintf("%s: %d mail-auth bans in %s - %s ban, all ports",
		MailAuthEscalationReasonPrefix, distinct, fmtHours(MailAuthEscalationPeriod), fmtHours(MailAuthEscalationBan))
}

func fmtHours(d time.Duration) string {
	return fmt.Sprintf("%dh", int(d/time.Hour))
}

// MailAuthHistory is what MailAuthBanHistory found for one IP.
type MailAuthHistory struct {
	// Distinct is the number of distinct mail-auth enforcements in the period: one per real
	// ban. A row written while the IP was still banned by an earlier mail-auth row (a re-ban
	// of an already-banned IP) is not a new enforcement. The 24 h ban rows are not counted.
	Distinct int
	// EscalatedUntil is when the latest mail-auth 24 h ban ends (zero if there is none, or
	// it was lifted by an UNBANNED row).
	EscalatedUntil time.Time
}

// MailAuthBanHistory reads bans.log (live + rotated copies, as CountRecentBans) for ip and
// returns its distinct mail-auth enforcements within period before now.
//
// Rows are read from one extra MailAuthEscalationBan before the period, so a row at the
// start of the period that re-bans an IP still banned from before is recognised as such.
// An UNBANNED row (operator unban) ends the active ban.
func MailAuthBanHistory(logPath, ip string, period time.Duration, now time.Time) (MailAuthHistory, error) {
	cutoff := now.Add(-period)
	readFrom := cutoff.Add(-MailAuthEscalationBan)

	keep := func(line string) bool {
		if !strings.Contains(line, ip) {
			return false
		}
		e, err := parseBanEntry(line)
		if err != nil || e.IP != ip || e.Timestamp.Before(readFrom) {
			return false
		}
		switch e.Status {
		case banlog.StatusBanned:
			return IsMailAuthBan(e.Jail, e.Reason)
		case banlog.StatusUnbanned:
			return true
		}
		return false
	}
	events, err := windowEvents(logPath, readFrom, keep)
	if err != nil {
		return MailAuthHistory{}, err
	}

	type row struct {
		e *BanEntry
		n int
	}
	rows := make([]row, 0, len(events))
	for line, n := range events {
		e, err := parseBanEntry(line)
		if err != nil {
			continue
		}
		rows = append(rows, row{e, n})
	}
	// Time order; at the same second a ban row before an unban row, a detector ban before
	// the 24 h ban, then by BAN_ID for a stable result.
	sort.SliceStable(rows, func(i, j int) bool {
		a, b := rows[i].e, rows[j].e
		if !a.Timestamp.Equal(b.Timestamp) {
			return a.Timestamp.Before(b.Timestamp)
		}
		if a.Status != b.Status {
			return a.Status == banlog.StatusBanned
		}
		// The 24 h ban is written right after the ban that reached the threshold.
		if ea, eb := isMailAuthEscalationReason(a.Reason), isMailAuthEscalationReason(b.Reason); ea != eb {
			return eb
		}
		return a.BanID < b.BanID
	})

	var h MailAuthHistory
	var activeUntil time.Time // end of the ban in force; far future for a permanent one
	forever := now.Add(100 * 365 * 24 * time.Hour)
	for _, r := range rows {
		e := r.e
		if e.Status == banlog.StatusUnbanned {
			activeUntil = e.Timestamp
			if h.EscalatedUntil.After(e.Timestamp) {
				h.EscalatedUntil = time.Time{}
			}
			continue
		}
		end := forever
		if e.Timeout > 0 {
			end = e.Timestamp.Add(time.Duration(e.Timeout) * time.Second)
		}
		esc := isMailAuthEscalationReason(e.Reason)
		for i := 0; i < r.n; i++ {
			fresh := !e.Timestamp.Add(rebanSlack).Before(activeUntil)
			if fresh && !esc && e.Timestamp.After(cutoff) {
				h.Distinct++
			}
			if end.After(activeUntil) {
				activeUntil = end
			}
		}
		if esc && end.After(h.EscalatedUntil) {
			h.EscalatedUntil = end
		}
	}
	return h, nil
}

// MailAuthShouldEscalate reports whether h calls for the 24 h ban at now: the distinct count
// reached the threshold and no mail-auth 24 h ban is in force.
func MailAuthShouldEscalate(h MailAuthHistory, now time.Time) bool {
	return h.Distinct >= MailAuthEscalationThreshold && !now.Before(h.EscalatedUntil)
}
