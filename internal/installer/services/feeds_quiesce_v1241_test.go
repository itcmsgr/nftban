// =============================================================================
// NFTBan v1.241 - upgrade window: bounded wait for a running feed refresh
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-services-feeds-quiesce-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="QuiesceFeedRefresh: idle unit = proceed at once; a running (activating) oneshot that finishes inside the bound = proceed; one still running at the bound or a cancelled context = refuse (caller records REBUILD_REFUSED_BUSY). The unit is never stopped."
// meta:inventory.files="internal/installer/services/feeds_quiesce_v1241_test.go"
// meta:inventory.privileges="none"
// =============================================================================
package services

import (
	"context"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

const feedsStateKey = "systemctl:show:-p:ActiveState:--value:" + FeedsRefreshUnit

func fastFeedsQuiesce(t *testing.T, wait time.Duration) {
	t.Helper()
	sw, sp := feedsQuiesceWait, feedsQuiescePoll
	t.Cleanup(func() { feedsQuiesceWait, feedsQuiescePoll = sw, sp })
	feedsQuiesceWait, feedsQuiescePoll = wait, 5*time.Millisecond
}

func stoppedUnits(m *executor.MockExecutor) []string {
	var out []string
	for _, c := range m.Commands {
		if c.Name == "systemctl" && len(c.Args) == 2 && (c.Args[0] == "stop" || c.Args[0] == "kill") && c.Args[1] == FeedsRefreshUnit {
			out = append(out, c.Args[0])
		}
	}
	return out
}

func TestFeedsQuiesce_IdleProceeds(t *testing.T) {
	fastFeedsQuiesce(t, time.Second)
	m := executor.NewMockExecutor()
	m.RunResults[feedsStateKey] = executor.Result{Stdout: "inactive\n"}
	if !QuiesceFeedRefresh(context.Background(), m, newTestLogger()) {
		t.Fatal("an idle feed refresh must not block the switch")
	}
}

func TestFeedsQuiesce_FinishesInsideBound(t *testing.T) {
	fastFeedsQuiesce(t, 2*time.Second)
	m := executor.NewMockExecutor()
	m.RunResultSeq = map[string][]executor.Result{feedsStateKey: {
		{Stdout: "activating\n"}, {Stdout: "activating\n"}, {Stdout: "inactive\n"},
	}}
	if !QuiesceFeedRefresh(context.Background(), m, newTestLogger()) {
		t.Fatal("a refresh that finishes inside the bound must let the switch proceed")
	}
	if s := stoppedUnits(m); len(s) != 0 {
		t.Fatalf("the feed refresh must never be stopped: %v", s)
	}
}

func TestFeedsQuiesce_TimeoutRefuses(t *testing.T) {
	fastFeedsQuiesce(t, 50*time.Millisecond)
	m := executor.NewMockExecutor()
	m.RunResults[feedsStateKey] = executor.Result{Stdout: "activating\n"}
	if QuiesceFeedRefresh(context.Background(), m, newTestLogger()) {
		t.Fatal("a refresh still running at the bound must refuse the switch")
	}
	if s := stoppedUnits(m); len(s) != 0 {
		t.Fatalf("the feed refresh must never be stopped: %v", s)
	}
}

func TestFeedsQuiesce_CancelledContextRefuses(t *testing.T) {
	fastFeedsQuiesce(t, time.Minute)
	m := executor.NewMockExecutor()
	m.RunResults[feedsStateKey] = executor.Result{Stdout: "activating\n"}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if QuiesceFeedRefresh(ctx, m, newTestLogger()) {
		t.Fatal("a cancelled installer context must refuse, not wait")
	}
}
