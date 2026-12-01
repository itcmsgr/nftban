// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.239 BUG-ETC-TMPFILES-NFTBAN-CONF-MASKS-PACKAGED-FHS-SPEC (row 3): when the full-sync record
// cannot be written, the daemon leaves a note with the sync outcome and the write error; the next
// successful write removes it (recovery). Temp dirs only (no firewall change).

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/feeds"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

func TestRecordFullSyncLeavesNoteWhenRecordUnwritable(t *testing.T) {
	old := feeds.FileOwner
	feeds.FileOwner = func() (int, int, bool) { return os.Getuid(), os.Getgid(), true }
	t.Cleanup(func() { feeds.FileOwner = old })
	fd := t.TempDir()
	ok := SocketResponse{Success: true, Data: map[string]any{ipc.KeyEffect: string(ipc.EffectApplied)}}

	// The record's temp name is taken by a non-empty directory: the write fails.
	blocker := filepath.Join(fd, feeds.SyncRecordName+".tmp")
	if err := os.MkdirAll(filepath.Join(blocker, "x"), 0o755); err != nil {
		t.Fatal(err)
	}
	at := time.Now().UTC().Truncate(time.Second)
	recordFullSync(fd, ok, at)
	if _, found, _ := feeds.ReadSync(fd); found {
		t.Fatal("precondition: the record must not have been written")
	}
	u, found, err := feeds.ReadSyncUnsaved(fd)
	if err != nil || !found || !u.SyncOK || !u.At.Equal(at) || u.Record != filepath.Join(fd, feeds.SyncRecordName) || !strings.Contains(u.Error, "temp file") {
		t.Fatalf("note: %+v found=%v err=%v", u, found, err)
	}

	// Recovery: the next successful write removes the note.
	if err := os.RemoveAll(blocker); err != nil {
		t.Fatal(err)
	}
	recordFullSync(fd, ok, at.Add(time.Minute))
	if _, found, _ := feeds.ReadSync(fd); !found {
		t.Fatal("the record must be written once possible")
	}
	if _, found, _ := feeds.ReadSyncUnsaved(fd); found {
		t.Fatal("a successful write must remove the note")
	}
}
