// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.239 BUG-ETC-TMPFILES-NFTBAN-CONF-MASKS-PACKAGED-FHS-SPEC (row 3): a sync whose record could
// not be written is shown as such, never as the previous record's age. Temp dirs only (no
// network, no firewall change).

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/feeds"
)

func captureFeedsStatusText(t *testing.T, rep feedsStatusReport) string {
	t.Helper()
	old := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stdout = w
	printFeedsStatus(rep, false)
	_ = w.Close()
	os.Stdout = old
	var buf bytes.Buffer
	_, _ = io.Copy(&buf, r)
	return buf.String()
}

func TestFeedsStatusShowsUnsavedSyncRecord(t *testing.T) {
	cfg, data, fd := partBSandbox(t, partBConf)
	now := time.Now().UTC().Truncate(time.Second)
	if _, err := feeds.WriteSync(fd, feeds.SyncRecord{At: now.Add(-18 * time.Hour), OK: true, Effect: "applied"}); err != nil {
		t.Fatal(err)
	}
	configs, err := parseFeedsConfig(filepath.Join(cfg, "conf.d", "feeds.conf"))
	if err != nil {
		t.Fatal(err)
	}

	// No note: nothing new is shown.
	rep, err := buildFeedsStatus(cfg, data, true, configs, now, "")
	if err != nil {
		t.Fatal(err)
	}
	if rep.LastFullSync.Unsaved != nil || strings.Contains(captureFeedsStatusText(t, rep), "could not save") {
		t.Fatalf("no note must add nothing: %+v", rep.LastFullSync)
	}

	// A later successful sync whose record could not be written.
	werr := errors.New("chown feed file: operation not permitted")
	if err := feeds.WriteSyncUnsaved(fd, feeds.SyncRecord{At: now.Add(-10 * time.Minute), OK: true, Effect: "applied"}, werr); err != nil {
		t.Fatal(err)
	}
	rep, err = buildFeedsStatus(cfg, data, true, configs, now, "")
	if err != nil {
		t.Fatal(err)
	}
	if rep.LastFullSync.Unsaved == nil {
		t.Fatal("a newer note must be reported")
	}
	out := captureFeedsStatusText(t, rep)
	want := "Feed sync completed. NFTBan could not save its status record.\n"
	rec := filepath.Join(fd, feeds.SyncRecordName)
	if !strings.Contains(out, want) || !strings.Contains(out, "Record: "+rec) || !strings.Contains(out, "operation not permitted") {
		t.Fatalf("operator lines missing:\n%s", out)
	}
	found := false
	for _, it := range rep.Attention {
		if it.Key == "feeds_sync_record_unsaved" && strings.Contains(it.Text, "Feed sync completed. NFTBan could not save its status record.") && strings.Contains(it.Text, rec) {
			found = true
		}
	}
	if !found {
		t.Fatalf("attention item missing: %+v", rep.Attention)
	}

	// A note older than the saved record is not shown (the record is the newer fact).
	if _, err := feeds.WriteSync(fd, feeds.SyncRecord{At: now.Add(-time.Minute), OK: true, Effect: "applied"}); err != nil {
		t.Fatal(err)
	}
	rep, err = buildFeedsStatus(cfg, data, true, configs, now, "")
	if err != nil {
		t.Fatal(err)
	}
	if rep.LastFullSync.Unsaved != nil {
		t.Fatalf("an older note must not be shown: %+v", rep.LastFullSync.Unsaved)
	}
}

func TestSyncUnsavedTextForFailedSync(t *testing.T) {
	u := &feeds.SyncUnsaved{SyncOK: false, Effect: "partial", Reason: "geoban"}
	if got := syncUnsavedText(u); got != "Feed sync did not complete (partial: geoban). NFTBan could not save its status record." {
		t.Fatalf("text: %q", got)
	}
}
