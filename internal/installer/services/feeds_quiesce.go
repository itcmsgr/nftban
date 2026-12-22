// =============================================================================
// NFTBan v1.241 - Installer: bounded wait for a running feed refresh (FS-RUN-ROOT (d))
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-services-feeds-quiesce"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="DECISION-PENDING (owner): before the switch rebuild, wait (bounded) for a running nftban-core-feeds.service to finish. v1.241 moved feeds-update.lock to /run/nftban-writers; a feed refresh started by the pre-upgrade version holds only the old /run/nftban lock, so the two would not exclude each other. On timeout the switch is refused as REBUILD_REFUSED_BUSY (nothing changed)."
// meta:inventory.files=""
// meta:inventory.binaries="systemctl"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units="nftban-core-feeds.service"
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package services

import (
	"context"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

// FeedsRefreshUnit is the timer-started feed refresh (Type=oneshot).
const FeedsRefreshUnit = "nftban-core-feeds.service"

// Seams (tests replace them).
var (
	feedsQuiesceWait = 3 * time.Minute
	feedsQuiescePoll = 2 * time.Second
)

// feedsRefreshRunning reports whether the feed refresh unit is running. A oneshot that is
// running is "activating" (is-active exits non-zero then), so ActiveState is read instead.
func feedsRefreshRunning(exec executor.Executor) bool {
	st := strings.TrimSpace(exec.Run("systemctl", "show", "-p", "ActiveState", "--value", FeedsRefreshUnit).Stdout)
	switch st {
	case "activating", "active", "deactivating", "reloading":
		return true
	}
	return false
}

// QuiesceFeedRefresh waits, bounded, for a running feed refresh to finish before the switch.
// Returns true when none is running (or it finished in time), false on timeout or ctx end:
// the caller refuses the switch (REBUILD_REFUSED_BUSY). It never stops the unit: a refresh cut
// short mid-write is worse than a refused, retryable upgrade.
func QuiesceFeedRefresh(ctx context.Context, exec executor.Executor, log *logging.Logger) bool {
	if !feedsRefreshRunning(exec) {
		return true
	}
	log.Info("upgrade window: %s is running (it may hold the pre-v1.241 feeds lock) — waiting up to %s for it to finish", FeedsRefreshUnit, feedsQuiesceWait)
	deadline := time.Now().Add(feedsQuiesceWait)
	for time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			log.Warn("upgrade window: wait for %s cancelled: %v", FeedsRefreshUnit, ctx.Err())
			return false
		case <-time.After(feedsQuiescePoll):
		}
		if !feedsRefreshRunning(exec) {
			log.Info("upgrade window: %s finished — proceeding", FeedsRefreshUnit)
			return true
		}
	}
	log.Warn("upgrade window: %s still running after %s — switch refused (REBUILD_REFUSED_BUSY); nothing was changed, retry the upgrade", FeedsRefreshUnit, feedsQuiesceWait)
	return false
}
