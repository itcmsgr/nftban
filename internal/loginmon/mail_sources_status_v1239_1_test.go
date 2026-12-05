// =============================================================================
// NFTBan v1.239.1 D3 - LoginMon reports what it reads for each mail service
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// =============================================================================
package loginmon

import (
	"context"
	"encoding/json"
	"testing"
)

// Owner 2026-12-02 decision 3: since v1.239 postfix/dovecot are read from the journal
// only; the status must say so instead of a journald-only NOT_USED line. This drives the
// REAL startFileWatchers for a detected dovecot and checks the Status() payload the CLI
// reads (extra.mail_sources). In-memory; no file is watched (context cancelled).
func TestStartFileWatchers_RecordsDovecotJournalSource(t *testing.T) {
	// v1.240: installed/running and Dovecot's log settings come from systemctl and doveconf
	// (stubbed): an installed Dovecot on syslog, facility mail.
	stub := installMailStub(t)
	stub.set(func(s *mailStub) { s.units["dovecot"] = MailRunning })
	m := New()
	m.detectedServices = map[string]bool{"dovecot": true}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	m.startFileWatchers(ctx)

	st := m.Status()
	raw, err := json.Marshal(st.Extra["mail_sources"])
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]MailSource
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatalf("mail_sources not a map: %s", raw)
	}
	d, ok := got["dovecot"]
	if !ok {
		t.Fatalf("status extra has no mail_sources.dovecot: %s", raw)
	}
	if d.Source != MailSourceJournal {
		t.Fatalf("dovecot source = %q, want journal (a shared mail log is never read since v1.239)", d.Source)
	}
	// Host-dependent: a fallback mail log present on this host → NOT_USED with that file;
	// none → ACTIVE without a file. Both are the journal-only case.
	switch d.State {
	case MailStateNotUsed:
		if d.File == "" {
			t.Fatal("NOT_USED without the file that is not read")
		}
	case MailStateActive:
		if d.File != "" {
			t.Fatalf("journal ACTIVE must not name a file, got %q", d.File)
		}
	default:
		t.Fatalf("dovecot state = %q, want NOT_USED or ACTIVE", d.State)
	}
}

// The payload key is absent when no mail service is detected (wire format unchanged).
func TestStatusExtra_NoMailSourcesKeyWithoutMailService(t *testing.T) {
	m := New()
	if _, ok := m.Status().Extra["mail_sources"]; ok {
		t.Fatal("mail_sources present with no detected mail service")
	}
}

// Every recorded state reaches the payload unchanged.
func TestStatusExtra_MailSourcesRoundTrip(t *testing.T) {
	m := New()
	want := map[string]MailSource{
		"postfix": {Source: MailSourceFile, File: "/var/log/postfix.log", State: MailStateActive},
		"exim":    {State: MailStateMissing},
		"dovecot": {Source: MailSourceJournal, File: "/var/log/maillog", State: MailStateNotUsed},
	}
	for k, v := range want {
		m.recordMailSource(k, v)
	}
	raw, _ := json.Marshal(m.Status().Extra["mail_sources"])
	var got map[string]MailSource
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	for k, v := range want {
		if got[k] != v {
			t.Fatalf("%s: got %+v want %+v", k, got[k], v)
		}
	}
}
