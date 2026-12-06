// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="opqueue/stop_waits_final_drain_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.240 BUG-DAEMON-STOP-TIMEOUT-AND-INFLIGHT-BAN-LOSS: OpQueue.Stop returns only after the flush worker's final drain has applied the queued bans (before the fix Stop only closed stopCh and returned while the drain was still running), and the wait is bounded (a backend that never returns does not hang Stop). Hermetic: in-memory stub backend, reserved documentation IPs, no netlink/root, no traffic or firewall change."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package opqueue

import (
	"context"
	"sync/atomic"
	"testing"
	"time"
)

// slowAddBackend applies adds only after a delay (or never, when block is set), so the
// final drain is still running when Stop is called.
type slowAddBackend struct {
	delay   time.Duration
	block   chan struct{} // non-nil: AddElements waits on it
	applied atomic.Int64
}

func (b *slowAddBackend) FlushSet(table, set string) error { return nil }
func (b *slowAddBackend) AddElements(table, set string, e []SetElement) (int, error) {
	if b.block != nil {
		<-b.block
	} else {
		time.Sleep(b.delay)
	}
	b.applied.Add(int64(len(e)))
	return len(e), nil
}
func (b *slowAddBackend) DeleteElements(table, set string, e []SetElement) error { return nil }
func (b *slowAddBackend) GetSetElements(table, set string) ([]string, error)     { return nil, nil }
func (b *slowAddBackend) ReplaceSet(table, set string, e []SetElement) error     { return nil }

// quietConfig: no tick and no threshold flush before Stop, so only the final drain applies.
func quietConfig() QueueConfig {
	cfg := DefaultQueueConfig()
	cfg.FlushInterval = time.Hour
	cfg.FlushThreshold = 1 << 20
	return cfg
}

func TestOpQueueStop_WaitsForFinalDrain_V1240(t *testing.T) {
	be := &slowAddBackend{delay: 300 * time.Millisecond}
	q := NewOpQueue(be, quietConfig())
	q.Start(context.Background())

	for _, ip := range []string{"192.0.2.10", "198.51.100.20", "203.0.113.30"} {
		if err := q.EnqueueBan("blacklist_ipv4", ip, 3600, "test", "stop-drain"); err != nil {
			t.Fatalf("EnqueueBan(%s): %v", ip, err)
		}
	}
	if got := be.applied.Load(); got != 0 {
		t.Fatalf("precondition: nothing applied before Stop, got %d (non-vacuity)", got)
	}

	q.Stop()

	if got := be.applied.Load(); got != 3 {
		t.Fatalf("Stop returned before the final drain applied the queued bans: applied=%d want 3", got)
	}
	if err := q.EnqueueBan("blacklist_ipv4", "192.0.2.11", 3600, "test", "after-stop"); err != ErrQueueStopped {
		t.Fatalf("EnqueueBan after Stop: got %v want ErrQueueStopped", err)
	}
	q.Stop() // second Stop is a no-op (no double close)
}

func TestOpQueueStop_WaitIsBounded_V1240(t *testing.T) {
	be := &slowAddBackend{block: make(chan struct{})}
	t.Cleanup(func() { close(be.block) })
	q := NewOpQueue(be, quietConfig())
	q.stopDrainTimeout = 200 * time.Millisecond
	q.Start(context.Background())

	if err := q.EnqueueBan("blacklist_ipv4", "192.0.2.12", 3600, "test", "hung-drain"); err != nil {
		t.Fatalf("EnqueueBan: %v", err)
	}

	start := time.Now()
	q.Stop()
	elapsed := time.Since(start)

	if elapsed < 150*time.Millisecond {
		t.Fatalf("Stop returned after %s: it did not wait for the drain (non-vacuity)", elapsed)
	}
	if elapsed > 5*time.Second {
		t.Fatalf("Stop waited %s on a hung drain: the wait is not bounded", elapsed)
	}
}
