// =============================================================================
// NFTBan v1.73 - Installer Daemon Start
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-services-daemon"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Enable and start nftband socket+service with retry"
// meta:inventory.files="internal/installer/services/daemon.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units="nftband.socket, nftband.service"
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package services

import (
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

const (
	daemonRetries  = 3
	daemonRetrySec = 1
)

// QuiesceReplacedDaemon (v1.236, design V1236_STAGE2_DESIGN_DRAFT.md §2.3 upgrade handover)
// stops nftband BEFORE the installer's rebuild replaces the ruleset when the running daemon
// executes a binary the package has already replaced (/proc/<pid>/exe "(deleted)"): that is
// the pre-upgrade daemon, which does not take the write boundary, so its writes could land
// between the rebuild's kernel read and its commit (a ban lost, an unban undone). The socket
// is stopped first so no request re-activates the old binary; stopping the service flushes
// its op queue. The rebuild starts the NEW daemon itself when it re-applies modules (step 8),
// and phaseConfigure's StartDaemon ensures it. A daemon running the current binary
// participates in the boundary and is left running.
//
// v1.242 UPDATE-12: the metrics exporter requires nftband.service, so systemd stops a running
// exporter first and holds the stop of the daemon back until it ends. The exporter of v1.241 and
// older ignores the stop signal (killed after its 30 s), and its timer can start it again, which
// cancels the pending stop of the daemon: the old daemon then worked beside the rebuild. The
// timer and the exporter are therefore stopped first, each for itself.
//
// Returns whether the daemon stopped, and a function that starts again what was active before and
// is not active now. The caller runs it when the switch ends, also when it failed.
func QuiesceReplacedDaemon(exec executor.Executor, log *logging.Logger) (stopped bool, restore func()) {
	restore = func() {}
	if !exec.ServiceActive("nftband.service") {
		return false, restore
	}
	pid := strings.TrimSpace(exec.Run("systemctl", "show", "-p", "MainPID", "--value", "nftband.service").Stdout)
	if pid == "" || pid == "0" {
		return false, restore
	}
	target := strings.TrimSpace(exec.Run("readlink", "/proc/"+pid+"/exe").Stdout)
	if !strings.HasSuffix(target, " (deleted)") {
		log.Info("upgrade handover: running nftband (pid %s) is the installed binary; it takes the write boundary — left running", pid)
		return false, restore
	}
	log.Info("upgrade handover: running nftband (pid %s, %s) predates this package and does not take the write boundary — stopping it before the rebuild", pid, target)

	var wasActive []string
	for _, unit := range []string{"nftband.socket", "nftband.service", ExporterTimer} {
		if exec.ServiceActive(unit) {
			wasActive = append(wasActive, unit)
		}
	}
	restore = func() {
		for _, unit := range wasActive {
			if exec.ServiceActive(unit) {
				continue
			}
			if err := exec.ServiceStart(unit); err != nil {
				log.Warn("upgrade handover: start %s again: %v", unit, err)
			} else {
				log.Info("upgrade handover: %s started again (it was active before)", unit)
			}
		}
	}
	for _, unit := range []string{ExporterTimer, ExporterService} {
		if err := exec.ServiceStop(unit); err != nil {
			log.Info("upgrade handover: stop %s: %v", unit, err)
		}
	}
	if err := exec.ServiceStop("nftband.socket"); err != nil {
		log.Warn("upgrade handover: stop nftband.socket: %v", err)
	}
	if err := exec.ServiceStop("nftband.service"); err != nil {
		log.Warn("upgrade handover: stop nftband.service: %v — the old daemon may still write during the rebuild", err)
		return false, restore
	}
	return true, restore
}

// The metrics exporter (see QuiesceReplacedDaemon).
const (
	ExporterTimer   = "nftban-unified-exporter.timer"
	ExporterService = "nftban-unified-exporter.service"
)

// StartDaemon enables nftband.socket and nftband.service.
// Retries up to 3 times with 1s delay. Non-fatal — logs warnings.
func StartDaemon(exec executor.Executor, log *logging.Logger) {
	// v1.185 INSTALL-UPGRADE-NO-DAEMON-RESTART: capture whether the daemon was ALREADY
	// running before we touch it. On an upgrade over a live daemon, the `start` below is
	// a no-op (systemd won't cycle an active unit), so the OLD binary would keep running
	// with the new files on disk (live-proven on dns2 during the v1.184 fleet rollout).
	// If it was already active, try-restart at the end to load the new binary. Fresh
	// installs (inactive here) just start — no redundant cycle.
	wasActive := exec.ServiceActive("nftband.service")

	// daemon-reload first to pick up any unit changes
	if err := exec.DaemonReload(); err != nil {
		log.Warn("daemon-reload: %v", err)
	}

	// Clear start-limit-hit before attempting start. During update/install
	// cycles the daemon may have been stopped/started repeatedly, exhausting
	// systemd's StartLimitBurst. Without reset-failed, all start attempts
	// will fail with "start request repeated too quickly."
	_ = exec.Run("systemctl", "reset-failed", "nftband.service")
	_ = exec.Run("systemctl", "reset-failed", "nftband.socket")

	// v1.100.4 (UPSTREAM-UNINSTALL-INCOMPLETE-001) — defensive unmask
	// symmetry. A prior uninstall may have left a phantom mask symlink
	// at /etc/systemd/system/nftband.service -> /dev/null (the
	// "Unit file is masked" reinstall failure surfaced by VANILLA_MATRIX
	// Round 1 RE-RUN cross-distro). Soft-fail: unmask of an unmasked
	// unit is a no-op on systemd >= 242, and a hard failure here should
	// not block install.
	_ = exec.ServiceUnmask("nftband.service")

	// Enable socket (primary activation method)
	if err := exec.ServiceEnable("nftband.socket"); err != nil {
		log.Warn("enable nftband.socket: %v", err)
	}

	// Start socket
	for i := 1; i <= daemonRetries; i++ {
		if err := exec.ServiceStart("nftband.socket"); err != nil {
			log.Warn("start nftband.socket attempt %d/%d: %v", i, daemonRetries, err)
			time.Sleep(time.Duration(daemonRetrySec) * time.Second)
			continue
		}
		log.Info("nftband.socket started (attempt %d)", i)
		break
	}

	// Enable service (direct start, belt-and-suspenders)
	if err := exec.ServiceEnable("nftband.service"); err != nil {
		log.Warn("enable nftband.service: %v", err)
	}

	for i := 1; i <= daemonRetries; i++ {
		if err := exec.ServiceStart("nftband.service"); err != nil {
			log.Warn("start nftband.service attempt %d/%d: %v", i, daemonRetries, err)
			time.Sleep(time.Duration(daemonRetrySec) * time.Second)
			continue
		}
		log.Info("nftband.service started (attempt %d)", i)
		break
	}

	// Verify daemon is running
	if exec.ServiceActive("nftband.service") {
		log.Info("nftband daemon verified active")
	} else {
		log.Warn("nftband.service not active after start attempts — non-fatal")
	}

	// v1.185 INSTALL-UPGRADE-NO-DAEMON-RESTART: if the daemon was already running when
	// this phase began, the `start` above was a no-op and the OLD binary is still live.
	// try-restart idempotently cycles it to load the freshly-installed binary. Only on
	// the upgrade-over-live-daemon path (wasActive) — fresh installs skip it (already a
	// clean first-start above). Non-fatal; covers DEB/RPM/source (one shared path).
	if wasActive {
		if err := exec.ServiceTryRestart("nftband.service"); err != nil {
			log.Warn("try-restart nftband.service (upgrade reload): %v — non-fatal", err)
		} else {
			log.Info("nftband.service try-restarted to load the upgraded binary")
		}
	}

	// Enable nftban-core.service (shell postinst parity — G5)
	if err := exec.ServiceEnable("nftban-core.service"); err != nil {
		log.Debug("enable nftban-core.service: %v (may not exist)", err)
	}

	// v1.241 BOOT-RULESET-LOAD-FAILURE stage d (owner Option 2): the recovery trigger. PID 1
	// starts nftban-rebuild-recovery.service when the recovery marker is written; the daemon
	// never starts a unit. Started now so a marker written before the next reboot is seen.
	// Non-fatal: without it a marker waits for an operator rebuild.
	if err := exec.ServiceEnable(RecoveryPathUnit); err != nil {
		log.Warn("enable %s: %v (non-fatal: a recovery marker then waits for an operator rebuild)", RecoveryPathUnit, err)
	} else if err := exec.ServiceStart(RecoveryPathUnit); err != nil {
		log.Warn("start %s: %v (non-fatal; active from the next boot)", RecoveryPathUnit, err)
	}
}

// RecoveryPathUnit is the marker-triggered rebuild recovery (v1.241, owner Option 2).
const RecoveryPathUnit = "nftban-rebuild-recovery.path"
