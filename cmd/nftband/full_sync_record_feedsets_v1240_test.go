// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.240 BUG-FEEDS-ENABLE-REPORTS-APPLIED-WHILE-SET-REPLACE-TIMED-OUT /
// BUG-FEEDS-OVERSIZE-SYNC-WIPES-IPV6-SET-STATUS-SAYS-APPLIED: the full-sync record says the feed
// sets were applied only when they were. A partial sync whose blacklist replace timed out, or
// whose feed part was refused over the limit, is recorded not OK (the last applied time stays);
// a partial sync for an unrelated reason (manual hash sets) still applied them. Temp dirs only.

import (
	"os"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/feeds"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

func TestRecordFullSyncFeedSetsAppliedOnlyWhenTheyWere(t *testing.T) {
	old := feeds.FileOwner
	feeds.FileOwner = func() (int, int, bool) { return os.Getuid(), os.Getgid(), true }
	t.Cleanup(func() { feeds.FileOwner = old })
	fd := t.TempDir()
	at := time.Now().UTC().Truncate(time.Second)
	resp := func(effect string, reasons ...string) SocketResponse {
		d := map[string]any{ipc.KeyEffect: effect}
		if len(reasons) > 0 {
			d["partial_reasons"] = reasons
		}
		return SocketResponse{Success: true, Data: d}
	}

	recordFullSync(fd, resp(string(ipc.EffectApplied)), at)
	rec, _, _ := feeds.ReadSync(fd)
	if !rec.OK || !rec.LastOKAt.Equal(at) {
		t.Fatalf("applied: %+v", rec)
	}

	for i, c := range []struct {
		reasons []string
		ok      bool
		outcome string
	}{
		{[]string{"blacklist_ipv4_replace_failed", "blacklist_ipv6_replace_skipped_ipv4_failed"}, false, feeds.SyncOutcomePartial},
		{[]string{feeds.ReasonFeedsRefusedOversize}, false, feeds.SyncOutcomeRefused},
		{[]string{"blacklist_ipv4_timed_unreadable"}, false, feeds.SyncOutcomePartial},
		{[]string{"blacklist_manual_ip_not_verified_converged"}, true, feeds.SyncOutcomeApplied},
	} {
		when := at.Add(time.Duration(i+1) * time.Minute)
		recordFullSync(fd, resp(string(ipc.EffectPartial), c.reasons...), when)
		rec, found, err := feeds.ReadSync(fd)
		if err != nil || !found || rec.OK != c.ok || feeds.SyncOutcome(rec, found) != c.outcome {
			t.Fatalf("%v: ok=%v outcome=%q rec=%+v", c.reasons, rec.OK, feeds.SyncOutcome(rec, found), rec)
		}
		if !c.ok && !rec.LastOKAt.Equal(at) {
			t.Fatalf("%v: the last applied time must stay at the last real apply: %+v", c.reasons, rec)
		}
	}
}
