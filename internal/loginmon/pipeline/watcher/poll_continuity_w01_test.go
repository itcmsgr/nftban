// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

// meta:name="loginmon_pollwatcher_continuity_w01_test"
// meta:type="test"
// meta:description="P12-W01 (v1.240; port of the v1.237 draft #1479 watcher part, without its EVE part: the EVE watcher was removed on main by #1599). PollingWatcher, the reader of the directadmin, exim and dovecot sources: an unterminated tail is held and delivered once when its newline lands (was re-emitted every poll); a copytruncate refill larger than the committed offset is detected by the continuity fingerprint (was read from the stale offset: a corrupted mid-line suffix); smaller-than-offset truncation, rename+create rotation without replay or duplicates, the logrotate absence window, and the fingerprint at initial open-at-EOF."
// =============================================================================
package watcher

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// collect drains lines until quiet for the given settle period.
func collect(t *testing.T, w *PollingWatcher, settle time.Duration) []string {
	t.Helper()
	var got []string
	deadline := time.After(10 * time.Second)
	for {
		select {
		case rl, ok := <-w.Lines():
			if !ok {
				return got
			}
			got = append(got, string(rl.Line))
		case <-time.After(settle):
			return got
		case <-deadline:
			return got
		}
	}
}

func TestPollingWatcher_A12_NoReplayNoDuplicatesAcrossRotation(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "mail.log")
	// Historical content that must NEVER be replayed on start.
	if err := os.WriteFile(p, []byte("{\"old\":1}\n{\"old\":2}\n"), 0644); err != nil {
		t.Fatalf("seed: %v", err)
	}

	w := NewPollingWatcher(PollingWatcherOptions{Source: "test", Path: p, PollInterval: 40 * time.Millisecond})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := w.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer w.Stop()

	// 1. No replay: nothing from the pre-existing file.
	if got := collect(t, w, 300*time.Millisecond); len(got) != 0 {
		t.Fatalf("start replayed historical alerts (must seek to EOF): %v", got)
	}

	// 2. Live append is delivered.
	f, err := os.OpenFile(p, os.O_APPEND|os.O_WRONLY, 0644)
	if err != nil {
		t.Fatalf("append open: %v", err)
	}
	if _, err := f.WriteString("{\"live\":1}\n"); err != nil {
		t.Fatalf("write: %v", err)
	}
	f.Close()
	if got := collect(t, w, 400*time.Millisecond); len(got) != 1 || got[0] != "{\"live\":1}" {
		t.Fatalf("live append: got %v", got)
	}

	// 3. logrotate rename+create: new file's content delivered exactly once,
	//    and the rotated file's content is NOT re-read.
	if err := os.Rename(p, p+".1"); err != nil {
		t.Fatalf("rename: %v", err)
	}
	if err := os.WriteFile(p, []byte("{\"post\":1}\n{\"post\":2}\n"), 0644); err != nil {
		t.Fatalf("recreate: %v", err)
	}
	got := collect(t, w, 800*time.Millisecond)
	if len(got) != 2 || got[0] != "{\"post\":1}" || got[1] != "{\"post\":2}" {
		t.Fatalf("post-rotation delivery wrong (duplicates or loss): %v", got)
	}
}

func TestPollingWatcher_A12_TruncationAndAbsenceWindow(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "mail.log")
	if err := os.WriteFile(p, []byte("{\"seed\":1}\n"), 0644); err != nil {
		t.Fatalf("seed: %v", err)
	}
	w := NewPollingWatcher(PollingWatcherOptions{Source: "test", Path: p, PollInterval: 40 * time.Millisecond})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := w.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer w.Stop()
	collect(t, w, 200*time.Millisecond) // drain start

	// copytruncate: truncate in place, then write fresh content.
	if err := os.Truncate(p, 0); err != nil {
		t.Fatalf("truncate: %v", err)
	}
	if err := os.WriteFile(p, []byte("{\"after_trunc\":1}\n"), 0644); err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	if got := collect(t, w, 800*time.Millisecond); len(got) != 1 || got[0] != "{\"after_trunc\":1}" {
		t.Fatalf("truncation handling: got %v", got)
	}

	// logrotate swap window: file briefly absent, then recreated.
	if err := os.Remove(p); err != nil {
		t.Fatalf("remove: %v", err)
	}
	time.Sleep(150 * time.Millisecond)
	if err := os.WriteFile(p, []byte("{\"after_absence\":1}\n"), 0644); err != nil {
		t.Fatalf("recreate: %v", err)
	}
	if got := collect(t, w, 1200*time.Millisecond); len(got) != 1 || got[0] != "{\"after_absence\":1}" {
		t.Fatalf("absence window handling: got %v", got)
	}
}

// W01 defect 1: a line still being written must NOT be emitted as a record, must
// not be re-emitted on subsequent polls, and must arrive exactly once — whole —
// after its newline lands.
//
// Before the fix the offset advanced by len+1 for an unterminated line, adding a
// phantom byte for a terminator never consumed. The offset then exceeded the file
// size, the size check read that as truncation, rewound to 0 and re-emitted the
// same partial every poll: one 9-byte partial produced ~200 emissions in 10s.
func TestPollingWatcher_W01_PartialLineHeldUntilTerminated(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "mail.log")
	if err := os.WriteFile(p, []byte(""), 0644); err != nil {
		t.Fatalf("seed: %v", err)
	}
	w := NewPollingWatcher(PollingWatcherOptions{Source: "test", Path: p, PollInterval: 40 * time.Millisecond})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := w.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer w.Stop()
	collect(t, w, 200*time.Millisecond)

	f, err := os.OpenFile(p, os.O_APPEND|os.O_WRONLY, 0644)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer f.Close()

	if _, err := f.WriteString("{\"split\":"); err != nil { // no terminator yet
		t.Fatalf("write head: %v", err)
	}
	// Several poll cycles must pass with NOTHING emitted and NO repetition.
	if got := collect(t, w, 500*time.Millisecond); len(got) != 0 {
		t.Fatalf("unterminated tail emitted (%d records) — must be held: %v", len(got), got)
	}
	if _, err := f.WriteString("1}\n"); err != nil {
		t.Fatalf("write tail: %v", err)
	}
	got := collect(t, w, 600*time.Millisecond)
	if len(got) != 1 || got[0] != "{\"split\":1}" {
		t.Fatalf("completed record: want exactly one whole line, got %v", got)
	}
}

// W01 defect 2, second arm: copytruncate that leaves the file SMALLER than the
// committed offset must be detected by the size check.
func TestPollingWatcher_W01_CopytruncateSmallerThanOffset(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "mail.log")
	if err := os.WriteFile(p, []byte("{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n"), 0644); err != nil {
		t.Fatalf("seed: %v", err)
	}
	w := NewPollingWatcher(PollingWatcherOptions{Source: "test", Path: p, PollInterval: 40 * time.Millisecond})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := w.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer w.Stop()
	collect(t, w, 200*time.Millisecond)

	// Truncate to a size well below the committed offset, then write one short record.
	if err := os.WriteFile(p, []byte("{\"x\":9}\n"), 0644); err != nil {
		t.Fatalf("truncate+write: %v", err)
	}
	if got := collect(t, w, 900*time.Millisecond); len(got) != 1 || got[0] != "{\"x\":9}" {
		t.Fatalf("copytruncate-smaller: want exactly one whole record, got %v", got)
	}
}

// W01 REGRESSION GUARD — the continuity fingerprint must exist immediately after
// the initial open-at-EOF, before any record has been committed.
//
// During development the fingerprint was captured only after a drain that
// advanced the offset. On first open the watcher seeks to EOF, so the offset was
// non-zero while the sample was still nil — and continuityOK() returns true when
// the sample is empty. The copytruncate protection was therefore SILENTLY
// DISABLED for exactly the window between start and the first committed record.
// A guard that turns itself off under a specific condition is the failure mode
// this test exists to prevent from returning.
func TestPollingWatcher_W01_FingerprintPresentAfterInitialOpenAtEOF(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "mail.log")
	// Enough seed content that open-at-EOF leaves a non-zero offset.
	seed := make([]byte, 0, 256)
	for i := 0; i < 16; i++ {
		seed = append(seed, []byte("{\"seed\":1}\n")...)
	}
	if err := os.WriteFile(p, seed, 0644); err != nil {
		t.Fatalf("seed: %v", err)
	}

	w := NewPollingWatcher(PollingWatcherOptions{Source: "test", Path: p, PollInterval: 40 * time.Millisecond})
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := w.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer w.Stop()

	// Let the first open complete; do NOT write anything, so no record is ever
	// committed and the sample can only come from open() itself.
	time.Sleep(300 * time.Millisecond)

	// v1.237 port: stop (Stop waits for the run goroutine) BEFORE reading the watcher's internal
	// state. Reading w.offset / w.sample while run() still writes them was a data race under -race
	// (the reader itself is unaffected: these fields are only touched by run()).
	if err := w.Stop(); err != nil {
		t.Fatalf("Stop: %v", err)
	}

	if w.offset <= 0 {
		t.Fatalf("precondition failed: open-at-EOF should leave a non-zero offset, got %d", w.offset)
	}
	if len(w.sample) == 0 {
		t.Fatal("continuity fingerprint is EMPTY after initial open-at-EOF — copytruncate detection is silently disabled in this window")
	}
	if want := len(seed); int64(want) != w.offset {
		t.Errorf("offset: want %d (EOF), got %d", want, w.offset)
	}
}

// W01 defect 2, first arm: copytruncate REFILLED past the committed offset keeps the inode and a
// size >= offset, so neither inode nor size reveals it. Before the fix the watcher read from the
// stale offset and delivered a corrupted mid-line suffix; the continuity fingerprint (bytes before
// the committed offset) now detects the refill and the watcher rereads from 0.
func TestPollingWatcher_W01_CopytruncateRefilledLargerThanOffset(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "mail.log")
	if err := os.WriteFile(p, []byte("old line one\nold line two\n"), 0644); err != nil {
		t.Fatalf("seed: %v", err)
	}
	w := NewPollingWatcher(PollingWatcherOptions{Source: "test", Path: p, PollInterval: 200 * time.Millisecond})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := w.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer w.Stop()
	collect(t, w, 500*time.Millisecond) // open-at-EOF, nothing delivered

	// same inode: truncate and refill through ONE handle, well inside one poll interval
	f, err := os.OpenFile(p, os.O_WRONLY, 0644)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	refill := "NEW record number one that is longer than the old content\nNEW record two\n"
	if err := f.Truncate(0); err != nil {
		t.Fatalf("truncate: %v", err)
	}
	if _, err := f.WriteAt([]byte(refill), 0); err != nil {
		t.Fatalf("refill: %v", err)
	}
	f.Close()

	got := collect(t, w, 1200*time.Millisecond)
	want := []string{"NEW record number one that is longer than the old content", "NEW record two"}
	if len(got) != len(want) || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("copytruncate refilled past the offset: want %q, got %q (a mid-line suffix = read from the stale offset)", want, got)
	}
}
