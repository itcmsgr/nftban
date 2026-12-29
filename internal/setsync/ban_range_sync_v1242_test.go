// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="ban_range_sync_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: permanent network bans and unbans made while a full sync runs are applied to the list that the sync writes; an unban leaves what other bans need; the other family and changes from before the sync are left out."
// meta:inventory.privileges="none"
package setsync

import (
	"slices"
	"testing"
	"time"
)

func resetBanRangeLog(t *testing.T) {
	t.Helper()
	clear := func() { banRangeLog.changes, banRangeLog.syncs = nil, 0 }
	clear()
	t.Cleanup(clear)
}

func TestBanRangeSyncApply(t *testing.T) {
	resetBanRangeLog(t)
	s := BeginBanRangeSync()
	defer s.End()
	stored := []string{"11.1.0.0/24", "11.2.0.0/16", "11.3.0.0/24"}
	if got, changed := s.Apply(stored, true); changed || !slices.Equal(got, stored) {
		t.Fatalf("no change: got %v, %v", got, changed)
	}
	NotePermanentBanRange("11.9.0.0/24")
	NotePermanentBanRange("2a00:9::/48")
	NoteUnbannedRange("11.1.0.0/24", nil)
	NoteUnbannedRange("11.2.4.0/24", []string{"11.2.4.0/25", "2a00::/16"}) // a feed needs the first half
	NotePermanentBanRange("11.8.0.0/24")
	NoteUnbannedRange("11.8.0.0/24", nil)
	got, changed := s.Apply(stored, true)
	want := []string{"11.2.0.0-11.2.4.127", "11.2.5.0-11.2.255.255", "11.3.0.0/24", "11.9.0.0/24"}
	slices.Sort(got)
	if !changed || !slices.Equal(got, want) {
		t.Errorf("IPv4: got %v, want %v", got, want)
	}
	if got, _ := s.Apply([]string{"2a00:1::/48"}, false); !slices.Equal(got, []string{"2a00:1::/48", "2a00:9::/48"}) {
		t.Errorf("IPv6: got %v", got)
	}
}

// The command bans first and stores the ban with a second request, so a sync can start in between.
func TestBanRangeSyncBeforeItBegan(t *testing.T) {
	resetBanRangeLog(t)
	NotePermanentBanRange("11.7.0.0/24")
	NotePermanentBanRange("11.6.1.0/24")
	NoteUnbannedRange("11.6.0.0/16", nil)
	banRangeLog.changes = append(banRangeLog.changes, banRangeChange{at: time.Now().Add(-storedAfter - time.Second), cidr: "11.5.0.0/24"})
	s := BeginBanRangeSync()
	if got, _ := s.Apply(nil, true); !slices.Equal(got, []string{"11.7.0.0/24"}) {
		t.Errorf("got %v, want only the ban that may not be stored yet", got)
	}
	NoteUnbannedRange("11.7.0.0/24", nil)
	if got, _ := s.Apply(nil, true); len(got) != 0 {
		t.Errorf("unbanned during the sync: got %v", got)
	}
	s.End()
	NoteUnbannedRange("11.4.0.0/24", nil) // the stored bans know it: a later re-ban in the file must hold
	s = BeginBanRangeSync()
	defer s.End()
	if got, _ := s.Apply([]string{"11.4.0.0/24"}, true); !slices.Equal(got, []string{"11.4.0.0/24"}) {
		t.Errorf("after an unban before the sync: got %v", got)
	}
	if got, _ := s.Apply(nil, true); len(got) != 0 {
		t.Errorf("banned before, unbanned during the previous sync: got %v", got)
	}
}
