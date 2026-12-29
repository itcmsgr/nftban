// =============================================================================
// NFTBan v1.0 - nftband Daemon - Daemon initialization, configuration, and startup sequence
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftband"
// meta:type="cmd"
// meta:version="1.41.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Daemon initialization, configuration, and startup sequence"
//
// meta:inventory.files="/usr/lib/nftban/bin/nftband"
// meta:inventory.binaries="nftband"
// meta:inventory.env_vars="NFTBAN_CONFIG_DIR, NFTBAN_LOG_DIR"
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units="nftband.service, nftband.socket"
// meta:inventory.network="9580/tcp (HTTP API), /run/nftban/nftband.sock (Unix)"
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	goruntime "runtime"

	"github.com/itcmsgr/nftban/internal/constants"
	"github.com/itcmsgr/nftban/internal/nftlock"
	"github.com/itcmsgr/nftban/internal/stats"

	"github.com/itcmsgr/nftban/internal/banlog"
	"github.com/itcmsgr/nftban/internal/bansource"
	"github.com/itcmsgr/nftban/internal/botguard"
	"github.com/itcmsgr/nftban/internal/ddos"
	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon"
	"github.com/itcmsgr/nftban/internal/metrics"
	"github.com/itcmsgr/nftban/internal/nftbackend"
	"github.com/itcmsgr/nftban/internal/opqueue"
	"github.com/itcmsgr/nftban/internal/persistence"
	"github.com/itcmsgr/nftban/internal/portscan"
	"github.com/itcmsgr/nftban/internal/safeconv"
	"github.com/itcmsgr/nftban/internal/safety"
	"github.com/itcmsgr/nftban/internal/watchdog"
	"github.com/itcmsgr/nftban/pkg/version"
)

// detectorBanBusyRetries bounds the retries of a module ban refused busy by the write
// boundary (each attempt waits up to NFTBAN_NFT_WRITE_WAIT): 3 retries = about 2 minutes
// at the default. After that the ban is reported NOT applied (never dropped silently).
const detectorBanBusyRetries = 3

// Run starts the daemon and blocks until shutdown
func (d *Daemon) Run() error {
	log.Printf("nftband v%s starting...", version.Version)

	// Create context for lifecycle management
	d.ctx, d.cancel = context.WithCancel(context.Background())
	defer d.cancel()
	d.lifecycle.CompletePhase(PhaseProcessStart)

	// Arm the startup-pending diagnostic: if READY=1 is not sent before the systemd
	// start deadline, one structured `event=startup_pending` line names the blocked
	// phase in the journal. Cancelled automatically on ready/failure/shutdown.
	d.lifecycle.startPendingWatch(resolveStartupPendingDelay())

	// Ensure directories exist
	d.lifecycle.BeginPhase(PhaseRuntimePathsInit, "paths")

	// v1.239: a second nftband (not socket-activated) refuses BEFORE it writes the
	// PID file, sanitizes state or initializes modules, when a live listener already
	// owns the control socket. startSocket repeats the check before any unlink.
	if !socketActivated() {
		if _, err := checkSocketPathFree(daemonSocketPath()); err != nil {
			d.lifecycle.FailPhase(PhaseRuntimePathsInit, err)
			return err
		}
	}
	if err := d.ensureDirectories(); err != nil {
		d.lifecycle.FailPhase(PhaseRuntimePathsInit, err)
		return fmt.Errorf("failed to create directories: %w", err)
	}

	// v1.237 (state boundary, owner 2026-11-15): once state/ is root-owned, the tracking records written
	// while it was service-account writable are sanitized ONCE (age_source cleared, pending markers kept
	// as unverified) and the root-only trust marker is written. Under the shared reason-file lock set,
	// before any module can ban. Non-fatal: until it succeeds, cleanup refuses (fail closed).
	if err := persistence.WithAllReasonLocks(d.configDir, func() error {
		_, terr := safety.EstablishTrackingTrust()
		return terr
	}); err != nil {
		log.Printf("[TRACKING] trust boundary not established, cleanup will refuse: %v", err)
	}

	// v1.34.0: Pre-create nft lock file for early operations (LIVE-BUG-1 fix)
	// v1.238: 0600, root only (the lock lives in the root-only /run/nftban-writers).
	if _, err := os.OpenFile(nftlock.LockPath, os.O_CREATE|os.O_RDWR, 0600); err != nil {
		log.Printf("Warning: could not pre-create nft lock file: %v", err)
	}

	// Write PID file
	if err := d.writePidFile(); err != nil {
		d.lifecycle.FailPhase(PhaseRuntimePathsInit, err)
		return fmt.Errorf("failed to write PID file: %w", err)
	}
	d.lifecycle.setRuntimePathsReady(true)
	d.lifecycle.CompletePhase(PhaseRuntimePathsInit)

	// Set up signal handler IMMEDIATELY after PID file creation to ensure cleanup
	// even if a signal arrives during initialization. The handler checks startupComplete
	// to decide whether to do minimal cleanup (during startup) or full graceful shutdown.
	pidFile := getPidFile()
	d.sigCh = make(chan os.Signal, 1)
	signal.Notify(d.sigCh, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)

	// Start unified signal handler goroutine
	go d.handleSignals(pidFile)

	// Defer PID file removal for normal shutdown path (also handles panics)
	defer func() {
		if r := recover(); r != nil {
			log.Printf("PANIC during daemon operation: %v", r)
			removeOwnPidFile(pidFile, os.Getpid())
			panic(r) // Re-panic after cleanup
		}
		removeOwnPidFile(pidFile, os.Getpid())
	}()

	// Initialize OpQueue and SourceIndex (v1.13.0 async IPC). NFT_MANAGER_INIT and
	// OPQUEUE_INIT phases are recorded inside initOpQueue at their real boundaries;
	// both are DEGRADABLE (async operations disabled if they fail).
	if err := d.initOpQueue(); err != nil {
		log.Printf("Warning: OpQueue init failed: %v (async operations disabled)", err)
	}

	// Initialize config hash for reload tracking (v1.13.12)
	d.lifecycle.BeginPhase(PhaseConfigLoad, "config")
	d.initConfigHash()
	d.lifecycle.CompletePhase(PhaseConfigLoad)

	// BUG-008 FIX: Set CIDR limit metric based on server tier at startup
	cidrLimit, cidrTier := safety.GetMaxCIDRsHardWithTier()
	metrics.SetCIDRLimitHard(cidrLimit)
	log.Printf("Server tier: %s (max CIDRs: %d)", cidrTier, cidrLimit)

	// Register modules
	d.lifecycle.BeginPhase(PhaseModulesInit, "registry")
	d.registerModules()

	// Initialize all modules with event bus
	log.Println("Initializing modules...")
	if err := d.registry.InitAll(d.bus); err != nil {
		d.lifecycle.FailPhase(PhaseModulesInit, err)
		return fmt.Errorf("failed to initialize modules: %w", err)
	}
	d.lifecycle.setModulesInitialized(true)
	d.lifecycle.CompletePhase(PhaseModulesInit)

	// Wire OpQueue to bot guard module (needs OpQueue for set enforcement)
	if bgMod, ok := d.registry.Get(botguard.ModuleName); ok {
		if bg, ok := bgMod.(*botguard.Module); ok && d.opQueue != nil {
			bg.InitEnforcer(d.opQueue)
			bg.SetCampaignKernel(campaignKernel{backend: d.backend})
		}
	}

	// Subscribe event bus logger
	d.bus.SubscribeAll(func(e eventbus.Event) {
		log.Printf("[EVENT] %s: %s ip=%s user=%s msg=%s",
			e.Type, e.Source, e.IP, e.User, e.Message)
	})

	// Subscribe to ban events and actually execute the bans
	d.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) {
		if e.IP == "" {
			return
		}

		// SECURITY: Check whitelist before banning (defense-in-depth)
		if d.isWhitelisted(e.IP) {
			log.Printf("[BAN] BLOCKED: %s is whitelisted, refusing module ban from %s", e.IP, e.Source)
			return
		}

		// Extract timeout from event data (default 1 hour)
		timeout := 3600
		if dur, ok := e.Data["duration"].(string); ok {
			if parsed, err := time.ParseDuration(dur); err == nil {
				timeout = int(parsed.Seconds())
				if timeout == 0 && parsed != 0 {
					timeout = 1 // v1.242: less than a second is not 0 = permanent
				}
			}
		}

		reason := "module_ban"
		if r, ok := e.Data["reason"].(string); ok {
			reason = r
		}

		// Execute the ban via nftables backend
		banReq := nftbackend.BanRequest{
			IP:      e.IP,
			Timeout: timeout,
			Reason:  reason,
			Source:  e.Source,
			// v1.229.13 LANE-BST: this subscription only ever receives EventBan from a
			// DETECTOR MODULE, so the producer context is known here and must not be
			// re-derived downstream from the label. e.Source stays as provenance.
			Origin: bansource.OriginDetector,
		}
		// finish records the outcome of this module ban.
		finish := func(result *nftbackend.BanResult, err error) {
			defer d.noteSetWrite()
			d.reportBanNotApplied(e, err)
			switch {
			case errors.Is(err, nftlock.ErrBusy):
				log.Printf("[BAN] NOT applied %s (source=%s): write boundary still busy after %d retries", e.IP, e.Source, detectorBanBusyRetries)
				metrics.RecordBanError(e.Source, "busy")
			case err != nil:
				log.Printf("[BAN] Failed to ban %s: %v", e.IP, err)
				metrics.RecordBanError(e.Source, "nft_error")
			case result != nil && result.Exempt:
				// v1.209.x F2: the never-ban guard refused this ban (admin/management/
				// whitelist/system/live-SSH IP). Not an error, not a ban — log honestly.
				log.Printf("[BAN] Exempt (not banned) %s (source=%s): %s", e.IP, e.Source, result.Message)
			default:
				log.Printf("[BAN] Successfully banned %s (timeout=%ds, source=%s)", e.IP, timeout, e.Source)
				// Record in stats collector
				d.stats.RecordBan()
				// Record Prometheus metric
				family := "ipv4"
				if strings.Contains(e.IP, ":") {
					family = "ipv6"
				}
				metrics.RecordBanWithIP(e.Source, family, e.IP)
				// Log to bans.log with GeoIP country lookup
				// v1.238: label only (ban_label.go); class, duration and set below do not use it.
				eventDataSource, _ := e.Data["source"].(string)
				banSource, persistKey := subscriberBanLabel(e.Source, eventDataSource)
				country := lookupCountry(e.IP)
				// v1.41.0: Generate ban correlation ID to link BAN→UNBAN entries
				banID := banlog.GenerateBanID()
				d.banIDMap.Store(e.IP, banID)
				// BLC-1: determine ban class from event data
				banClass := eventBanClass(timeout, e.Data)
				_ = banlog.LogBanFull(e.IP, banSource, country, reason, banID, timeout, banClass)

				// v1.236 HANDLES:539 (reboot limb): a module's PERMANENT ban existed only in
				// the kernel, so every reboot dropped it (lab2 11, lab4 2 LoginMon bans).
				// Persist it through the canonical blacklist.d writer, as the escalation path
				// does; the boot sync restores blacklist.d. Timed bans are not persisted, and
				// `nftban unban` removes the entry (UnpersistBan), so a removed ban never returns.
				if timeout == 0 {
					if _, _, perr := persistence.PersistBan(d.configDir, e.IP, reason, persistKey); perr != nil {
						log.Printf("[BAN] Warning: permanent ban %s (source=%s) NOT persisted, lost at the next reboot: %v", e.IP, e.Source, perr)
					} else if terr := trackAtBanTime(d.configDir, e.IP, reason, persistKey, false); terr != nil {
						// v1.237 (BUG-PERMANENT-BANS-TRACKING-LIST-NOT-FED-BY-MODULE-PERMANENT-BANS): this is the
						// module ban event itself, so the age is the real ban time.
						log.Printf("[BAN] Warning: permanent ban %s persisted but not tracked: %v", e.IP, terr)
					}
				}

				// Check persistent offender escalation for temp bans
				// If this IP has been temp-banned too many times, escalate to permanent
				if timeout > 0 {
					go d.checkAndEscalate(e.IP, e.Source, reason, country)
				}
			}
		}

		result, err := d.backend.Ban(d.ctx, banReq)
		if errors.Is(err, nftlock.ErrBusy) {
			// v1.236 (design §2.2): a firewall replacement held the write boundary for the
			// whole wait. A detector ban must not be dropped for that: retry, bounded, off the
			// event bus (each attempt can wait the full boundary wait again).
			go func() {
				for i := 1; i <= detectorBanBusyRetries && errors.Is(err, nftlock.ErrBusy); i++ {
					log.Printf("[BAN] %s (source=%s): write boundary busy, retry %d/%d", e.IP, e.Source, i, detectorBanBusyRetries)
					result, err = d.backend.Ban(d.ctx, banReq)
				}
				finish(result, err)
			}()
			return
		}
		finish(result, err)
	})

	// v1.41.0: the attack rate tracker counts ban events. v1.240 (BUG-DDOS-GO-EVENT-BAN-PATH-DEAD):
	// the EventDDoSDetected/EventPortscan subscriptions are gone; nothing published them.
	attackTracker := metrics.GetAttackRateTracker()
	d.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) {
		attackTracker.RecordAttack()
	})

	// Start Unix socket
	log.Println("Starting Unix socket...")
	d.lifecycle.BeginPhase(PhaseIPCSocketInit, "ipc")
	if err := d.startSocket(); err != nil {
		d.lifecycle.FailPhase(PhaseIPCSocketInit, err)
		return fmt.Errorf("failed to start socket: %w", err)
	}
	// v1.147: guard the deferred close against a nil listener. Under MAC
	// confinement a systemd-passed socket fd can be mediated to nil (AppArmor
	// "disconnected path"); degrade gracefully instead of nil-panicking here.
	if d.socketLn == nil {
		err := fmt.Errorf("socket listener is nil after startSocket (socket activation may have been blocked by MAC confinement)")
		d.lifecycle.FailPhase(PhaseIPCSocketInit, err)
		return err
	}
	// startSocket set ipc_bound + ipc_accepting (accept loop reached serving state).
	d.lifecycle.CompletePhase(PhaseIPCSocketInit)
	defer func() {
		if d.socketLn != nil {
			_ = d.socketLn.Close() // best-effort close at shutdown; nothing actionable on error
		}
	}()

	// Start HTTP server
	log.Println("Starting HTTP API...")
	d.lifecycle.BeginPhase(PhaseHTTPInit, "http")
	if err := d.startHTTP(); err != nil {
		d.lifecycle.FailPhase(PhaseHTTPInit, err)
		return fmt.Errorf("failed to start HTTP: %w", err)
	}
	// v1.229.2 TRACK A — consume the CLASSIFIED state instead of asserting readiness
	// unconditionally. startHTTP returns nil both when a server was created and when
	// the port is legitimately owned by another service; asserting readiness for both
	// told systemd a mandatory prerequisite was satisfied by a component that did not
	// exist. A genuine failure never reaches this point — startHTTP returns an error
	// above and startup fails there.
	switch d.httpState {
	case httpStateRunning:
		d.lifecycle.setHTTPReady(true)
		d.lifecycle.CompletePhase(PhaseHTTPInit)
	case httpStateDisabledByDesign:
		d.lifecycle.setHTTPDisabledByDesign(true)
		d.lifecycle.DegradePhase(PhaseHTTPInit, "http api port owned by another service", nil)
		log.Println("HTTP API disabled by design (port owned by another service); daemon continues IPC-only")
	default:
		// httpStateUnknown must never satisfy readiness. Reaching here means
		// startHTTP returned without classifying, which is a wiring fault, not a
		// tolerated degraded mode.
		err := fmt.Errorf("HTTP lifecycle state not classified after startHTTP (state=%s)", d.httpState)
		d.lifecycle.FailPhase(PhaseHTTPInit, err)
		return err
	}

	// Start pprof server if profiling enabled
	if profileEnabled {
		log.Println("Starting pprof server...")
		d.startPprof()
	}

	// Start all modules
	log.Println("Starting modules...")
	d.lifecycle.BeginPhase(PhaseWorkersStart, "modules")
	if err := d.registry.StartAll(d.ctx); err != nil {
		d.lifecycle.FailPhase(PhaseWorkersStart, err)
		return fmt.Errorf("failed to start modules: %w", err)
	}
	d.lifecycle.setRequiredModulesStarted(true)

	// Initialize server info for stats
	hostname, _ := os.Hostname()
	var unameInfo syscall.Utsname
	syscall.Uname(&unameInfo)
	// Convert int8 array to string (Linux syscall returns []int8)
	kernelBytes := make([]byte, 0, len(unameInfo.Release))
	for _, b := range unameInfo.Release {
		if b == 0 {
			break
		}
		kernelBytes = append(kernelBytes, safeconv.Int8ToByte(b))
	}
	kernel := string(kernelBytes)
	arch := goruntime.GOARCH
	osName := goruntime.GOOS
	region := os.Getenv("NFTBAN_SERVER_REGION")
	if region == "" {
		region = "unknown"
	}
	d.stats.SetServerInfo(hostname, region, osName, kernel, arch)
	d.stats.SetDaemonMode("normal")

	// Start stats collector (respects enabled flag - no work if disabled)
	log.Println("Starting stats collector...")
	d.stats.Start(d.ctx)

	// Start dynamic watchdog. The watchdog is DEGRADABLE — if init failed earlier
	// (d.watchdog == nil) the daemon still reaches readiness, and the lifecycle
	// records it as a degraded component rather than blocking.
	if d.watchdog != nil {
		log.Println("Starting dynamic watchdog...")
		go d.watchdog.Run(d.ctx)
		d.lifecycle.setWatchdogReady(true)
	}
	// The end of a temporary whitelist network or network ban (internal/setsync/whitelist_spans.go).
	if nft := d.backend.GetNFTManager(); nft != nil {
		go nft.WatchTimedRanges(d.ctx, 5*time.Second)
	}
	d.lifecycle.CompletePhase(PhaseWorkersStart)

	// Publish startup event
	d.bus.Publish(eventbus.NewEvent(eventbus.EventModuleStart, "nftband").
		WithMessage("NFTBan daemon started").
		WithSeverity(eventbus.SeverityInfo))

	// v1.38.0: Log recommended WatchdogSec based on total set elements
	d.logWatchdogSecGuidance()

	log.Printf("nftband ready - HTTP %s, Socket %s", getAPIAddr(), getSocketPath())

	// Schedule auto-sync after startup
	// This ensures feeds and geoban are loaded even after quick postinst sync
	go func() {
		// Wait for system to stabilize after package install
		// Configurable via NFTBAN_AUTO_SYNC_DELAY (default 60s)
		time.Sleep(getAutoSyncDelay())

		// Check if context is still valid (daemon not shutting down)
		select {
		case <-d.ctx.Done():
			return
		default:
		}

		log.Println("[AUTO-SYNC] Running scheduled full sync (feeds + geoban)...")
		// v1.236: through the sync coordinator, so a full sync requested by a client in
		// the meantime is joined instead of run twice. No deadline: this goroutine waits
		// for its run (or for shutdown).
		c := d.syncCoordinator()
		s, gen := c.submit(true)
		resp := c.await(s, true, gen, time.Time{})
		if resp.Success {
			if data, ok := resp.Data.(map[string]any); ok {
				feedsV4 := data["feeds_ipv4_loaded"]
				feedsV6 := data["feeds_ipv6_loaded"]
				geoV4 := data["geoban_ipv4_loaded"]
				geoV6 := data["geoban_ipv6_loaded"]
				log.Printf("[AUTO-SYNC] Complete - feeds: %v/%v, geoban: %v/%v", feedsV4, feedsV6, geoV4, geoV6)
			}
		} else {
			log.Printf("[AUTO-SYNC] Warning: %s", resp.Error)
		}
	}()

	// Evaluate the readiness contract, send READY=1, then wait for shutdown. A
	// fatal readiness-prerequisite failure returns here WITHOUT READY=1 having been
	// sent, so systemd sees a start failure rather than a false "ready".
	return d.waitForShutdown()
}

// ensureDirectories creates required directories
func (d *Daemon) ensureDirectories() error {
	runDir, configDir, dataDir, logDir := getDaemonPaths()
	dirs := []string{
		runDir,
		configDir,
		dataDir,
		logDir,
	}

	for _, dir := range dirs {
		if err := os.MkdirAll(dir, 0755); err != nil {
			return fmt.Errorf("mkdir %s: %w", dir, err)
		}
	}

	return nil
}

// removeOwnPidFile removes the PID file only while it still names this process.
// v1.240 (BUG-DAEMON-MANUAL-EXIT-REMOVES-SERVICE-PIDFILE): a manually started nftband
// whose PID file was since rewritten by the service's nftband must leave the
// service's PID file in place when it exits. Returns true when the file was removed.
func removeOwnPidFile(pidFile string, pid int) bool {
	data, err := os.ReadFile(filepath.Clean(pidFile)) // #nosec G304 -- the daemon's own PID file path (getPidFile) or a test temp file
	if err != nil {
		return false
	}
	if strings.TrimSpace(string(data)) != fmt.Sprintf("%d", pid) {
		log.Printf("PID file %s names another process (%q); left in place", pidFile, strings.TrimSpace(string(data)))
		return false
	}
	return os.Remove(pidFile) == nil
}

// writePidFile writes the daemon PID
func (d *Daemon) writePidFile() error {
	return writePidFileAt(getPidFile(), os.Getpid())
}

// writePidFileAt writes pid to path through the safe writer (internal/safety): temp file
// in the same root-owned directory, renamed over the name; a link at the name is refused,
// never followed. 0640: the nftban group reads it by name.
func writePidFileAt(path string, pid int) error {
	return safety.SafeWriteFile(path, []byte(fmt.Sprintf("%d\n", pid)), 0640)
}

// registerModules registers all nftban modules
func (d *Daemon) registerModules() {
	// Register DDoS protection module
	d.registry.Register(ddos.New(), ddos.Descriptor())

	// Register Portscan detection module
	d.registry.Register(portscan.New(), portscan.Descriptor())

	// Register Login Monitor module (pure Go - replaces fail2ban)
	d.registry.Register(loginmon.New(), loginmon.Descriptor())

	// Register HTTP Bot Guard module (v1.20.0)
	d.registry.Register(botguard.New(), botguard.Descriptor())

	// TODO: Register more modules as they are implemented
	// d.registry.Register(suricata.NewWatcher(), suricata.Descriptor())

	log.Printf("Registered %d modules", len(d.registry.All()))
}

// initWatchdog initializes the dynamic watchdog
func (d *Daemon) initWatchdog() error {
	// Load watchdog configuration
	cfg := watchdog.LoadConfig("")

	// Create runtime controls
	controls := watchdog.NewRuntimeControls()

	// Create watchdog
	wd, err := watchdog.New(cfg, controls)
	if err != nil {
		return err
	}

	// Create metrics exporter
	d.wdMetrics = watchdog.NewMetricsExporter()

	// Wire up metrics callback
	wd.SetOnMetrics(func(snapshot *watchdog.Snapshot, state *watchdog.PressureState) {
		d.wdMetrics.Update(snapshot, state)

		// Update stats collector with watchdog state
		if d.stats != nil {
			status := 0
			if d.watchdog != nil && d.watchdog.IsRunning() {
				status = 1
			}
			cpuScore := state.Scores[watchdog.DimCPU]
			memScore := state.Scores[watchdog.DimMEM]
			ioScore := state.Scores[watchdog.DimIO]
			d.stats.SetWatchdogState(status, string(state.Mode), cpuScore, memScore, ioScore)
			d.stats.SetDaemonMode(string(state.Mode))
		}

		// v1.89 INV-M-008: Wire memory pressure → Prometheus gauges (call site 2 of 2).
		pressureLevel := safety.GetMemoryPressureLevel()
		metrics.SetMemoryPressureLevel(int(pressureLevel))
		budget := safety.GetMemoryBudget()
		metrics.SetMemoryBudgetBytes(budget)
		if budget > 0 {
			usedPct := float64(snapshot.Process.RSS) / float64(budget) * 100
			if usedPct > 100 {
				usedPct = 100
			}
			metrics.SetMemoryUsedPercent(usedPct)
		}
	})

	// Wire up action callback so nftban_watchdog_action_total and
	// nftban_watchdog_last_action_timestamp_seconds actually emit in production
	// (fixes D-METR-2 — registered-but-unwired emission).
	wd.SetOnAction(func(action watchdog.Action) {
		d.wdMetrics.RecordAction(action)
	})

	d.watchdog = wd
	return nil
}

// initOpQueue initializes the async operation queue (v1.13.0). It records the
// NFT_MANAGER_INIT and OPQUEUE_INIT lifecycle phases at their real boundaries; both
// are DEGRADABLE — a failure returns an error that Run() treats as non-fatal
// (async operations disabled) and the lifecycle marks the component degraded.
func (d *Daemon) initOpQueue() error {
	// Get the backend's NFTManager. v1.229.0: the old comment here said
	// "for shared netlink connection" — that was FALSE and was the premise that
	// designed in FSA-CONC-01. The manager never held a lasting netlink socket
	// (nftables.New without AsLasting dials per Flush); what was actually shared
	// was the Conn's message buffer, which let one writer's Flush commit another
	// writer's queued work and return nil to the owner. The manager now holds NO
	// connection: every mutating method owns a private per-transaction Conn
	// (INV-NFT-TX-01, internal/setsync). Sharing the MANAGER is fine — it
	// carries only the synchronized table cache.
	d.lifecycle.BeginPhase(PhaseNFTManagerInit, "nftbackend")
	nft := d.backend.GetNFTManager()
	if nft == nil {
		err := fmt.Errorf("nftbackend has no NFTManager")
		d.lifecycle.DegradePhase(PhaseNFTManagerInit, "nft", err)
		return err
	}
	d.lifecycle.setNFTReady(true)
	d.lifecycle.CompletePhase(PhaseNFTManagerInit)

	// Create backend wrapper for opqueue
	d.lifecycle.BeginPhase(PhaseOpQueueInit, "opqueue")
	wrapper, err := opqueue.NewNFTBackendWrapper(nft)
	if err != nil {
		err = fmt.Errorf("failed to create NFTBackendWrapper: %w", err)
		d.lifecycle.DegradePhase(PhaseOpQueueInit, "opqueue", err)
		return err
	}

	// Create OpQueue with default config
	d.opQueue = opqueue.NewOpQueue(wrapper, opqueue.DefaultQueueConfig())

	// L3b — inject the never-ban guard into the opqueue ban path. BotGuard state-set bans
	// (opqueue.EnqueueBan) bypass backend.Ban and the L3a backend.AddElement guard; this
	// makes the invariant hold there too. The closure combines the enforcement-set
	// classifier with the SAME authoritative resolver backend.Ban / L3a use.
	d.opQueue.SetExemptResolver(func(set, ip string) (bool, string) {
		if nftbackend.IsEnforcementSet(set) {
			return d.backend.IsExempt(ip)
		}
		return false, ""
	})

	// BotScan HTTP campaign: re-decide every campaign_prefix_ipv4 add at application time
	// (disable, a removed rule or a new never-ban overlap while it was queued refuses it).
	_, _, campaignDataDir, _ := getDaemonPaths()
	d.opQueue.SetApplyGuard(campaignKernel{backend: d.backend}.applyGuard(filepath.Join(campaignDataDir, constants.CampaignEnabledMarker)))

	// v1.32.0: Initialize set element counters for huge set management
	runDir, _, _, _ := getDaemonPaths()
	d.setCounters = stats.NewSetCounters(runDir)
	d.countRefresh = make(chan struct{}, 1)

	// Wire OpQueue flush callback to update set counters
	d.opQueue.SetOnFlush(func(setName string, applied int, opType string) {
		switch opType {
		case "add":
			d.setCounters.Add(setName, int64(applied))
		case "delete":
			d.setCounters.Add(setName, -int64(applied))
		case "replace":
			d.setCounters.Set(setName, int64(applied))
		case "flush":
			d.setCounters.Set(setName, 0)
		}
		d.noteSetWrite()
	})

	// Create SourceIndex for tracking element sources
	_, _, dataDir, _ := getDaemonPaths()
	d.sourceIndex = opqueue.NewSourceIndex(dataDir + "/source_index.jsonl")

	// Load persisted source index
	if err := d.sourceIndex.LoadFromDisk(); err != nil {
		log.Printf("[OpQueue] Warning: failed to load source index: %v", err)
	}

	// v1.209 — wire SourceIndex into the OpQueue so the apply boundary records provenance for
	// EVERY producer's bans (source=botscan/manual/...). Set BEFORE opQueue.Start (below) so no
	// flush ever runs without it — lifecycle-race-free, no per-module wiring.
	d.opQueue.SetSourceIndexer(d.sourceIndex)

	// Start async workers
	d.opQueue.Start(d.ctx)
	go d.sourceIndex.StartBackgroundSaver(d.ctx)

	// Start set counter cache file writer (v1.32.0)
	d.bgWg.Add(1)
	go func() {
		defer d.bgWg.Done()
		d.setCounters.CacheWriterLoop(d.ctx)
	}()

	// Reconcile source index with actual nft state, then start periodic loop
	go func() {
		time.Sleep(constants.DaemonStartupWait) // Wait for daemon to fully start
		d.sourceIndex.ReconcileWithBackend(wrapper)

		// v1.32.0: Reconcile set counters from kernel on startup (one-time full count)
		d.reconcileSetCountersFromKernel(wrapper, true)

		// v1.236: keep the active counts in step between reconciliations
		go d.startCountRefresh(wrapper)

		// v1.34.0: Start periodic reconciliation after initial startup
		d.startPeriodicReconciliation(wrapper)
	}()

	d.lifecycle.setOpQueueReady(true)
	d.lifecycle.CompletePhase(PhaseOpQueueInit)
	log.Println("[OpQueue] Async operation queue initialized")
	return nil
}

// reconcileSetCountersFromKernel counts elements in all nftban sets and sets the in-memory
// counters. full: the startup and periodic reconciliation (every set, logged, cache written).
// Not full: the light recount of startCountRefresh (v1.236) — quiet, and sets already at
// HUGE scale are left to the full reconciliation (GetSetCount reads every element; those are
// feed sets, written by replace with an exact count). (v1.32.0)
func (d *Daemon) reconcileSetCountersFromKernel(wrapper *opqueue.NFTBackendWrapper, full bool) {
	if full {
		log.Println("[set_counters] Reconciling set counts from kernel state...")
	}

	recount := func(setName string, logSkip bool) {
		if !full && d.setCounters.Get(setName) >= stats.ThresholdHuge {
			return
		}
		// Use GetSetCount instead of GetSetElements to avoid keeping all elements
		// in memory. On a 500K+ interval set, GetSetElements causes 1GB+ heap spike.
		count, err := wrapper.GetSetCount("nftban", setName)
		if err != nil {
			if full && logSkip {
				// Set might not exist yet (e.g. IPv6 not configured)
				log.Printf("[set_counters] %s: skipped (%v)", setName, err)
			}
			return
		}
		// v1.236 (COUNT-MECH-RECONCILE-SKIPS-ZERO): a successful read of 0 is a count.
		d.setCounters.SetReconciled(setName, int64(count))
		if full && count > 0 {
			log.Printf("[set_counters] %s: %d elements [%s]", setName, count, d.setCounters.Scale(setName))
		}
	}

	// Known set names in the nftban schema
	for _, setName := range []string{
		"blacklist_ipv4", "blacklist_ipv6",
		"blacklist_manual_ipv4", "blacklist_manual_ipv6", // v1.34.0: hash sets
		"whitelist_ipv4", "whitelist_ipv6",
		"tcp_ports_in", "tcp_ports_out",
		"udp_ports_in", "udp_ports_out",
		"ssh_ports", // v1.171 §3.6: was omitted → ssh_ports counter never seeded from kernel on startup
	} {
		recount(setName, true)
	}

	// v1.41.0: port_allow concat sets (may not exist on older schemas), and the botguard
	// sets (may not exist; GetSetCount never creates one)
	for _, setName := range []string{
		"port_allow_tcp_ipv4", "port_allow_udp_ipv4",
		"port_allow_tcp_ipv6", "port_allow_udp_ipv6",
		"http_bot_suspect", "http_bot_pending", "http_bot_allow",
		"http_bot_grey", "http_bot_ban", "http_bot_emergency",
		// v1.236: the IPv6 BotGuard sets were never counted
		"http_bot_suspect6", "http_bot_pending6", "http_bot_allow6",
		"http_bot_grey6", "http_bot_ban6", "http_bot_emergency6",
		// HTTP campaign prefixes (absent on a ruleset rendered before the set existed)
		"campaign_prefix_ipv4",
	} {
		recount(setName, false)
	}

	if !full {
		return // the cache writer loop publishes the change within 10 s
	}

	// Force immediate cache file write
	if err := d.setCounters.WriteCacheFile(); err != nil {
		log.Printf("[set_counters] Warning: cache write failed: %v", err)
	}

	globalScale := d.setCounters.GlobalScale()
	log.Printf("[set_counters] Reconciliation complete — global scale: %s, exporter interval: %ds",
		globalScale, int(d.setCounters.RecommendedExporterInterval().Seconds()))
}

// logWatchdogSecGuidance logs a recommended WatchdogSec value based on total set elements.
// Does NOT modify the service file — purely informational.
func (d *Daemon) logWatchdogSecGuidance() {
	if d.setCounters == nil {
		return
	}
	var total int64
	for _, name := range d.setCounters.AllSets() {
		total += d.setCounters.Get(name)
	}

	var recommended string
	switch {
	case total < 50000:
		recommended = "30s"
	case total < 200000:
		recommended = "60s"
	case total < 500000:
		recommended = "120s"
	default:
		recommended = "180s"
	}
	log.Printf("[WATCHDOG] Total set elements: %d — recommended WatchdogSec=%s", total, recommended)
}

func printHelp() {
	fmt.Println("nftband - NFTBan Daemon")
	fmt.Println()
	fmt.Println("Usage:")
	fmt.Println("  nftband              Run the daemon")
	fmt.Println("  nftband --profile    Run with pprof profiling enabled")
	fmt.Println("  nftband --version    Show version")
	fmt.Println("  nftband --help       Show this help")
	fmt.Println()
	fmt.Println("The daemon:")
	fmt.Println("  - Runs all nftban modules as goroutines")
	fmt.Println("  - Provides HTTP API on", getAPIAddr())
	fmt.Println("  - Provides Unix socket at", getSocketPath())
	fmt.Println("  - Handles graceful shutdown on SIGTERM/SIGINT")
	fmt.Println()
	fmt.Println("Profiling (--profile or NFTBAN_ENABLE_PPROF=true):")
	fmt.Println("  WARNING: Only enable for debugging - exposes runtime information")
	fmt.Println("  When enabled, pprof endpoints are available at", PprofAddr)
	fmt.Println("  Endpoints:")
	fmt.Println("    /debug/pprof/          - Index page")
	fmt.Println("    /debug/pprof/heap      - Heap profile")
	fmt.Println("    /debug/pprof/profile   - CPU profile (add ?seconds=N)")
	fmt.Println("    /debug/pprof/goroutine - Goroutine profile")
	fmt.Println("    /debug/pprof/block     - Block profile")
	fmt.Println("    /debug/pprof/trace     - Execution trace")
	fmt.Println()
	fmt.Println("  Example usage:")
	fmt.Println("    go tool pprof http://127.0.0.1:6060/debug/pprof/heap")
	fmt.Println("    go tool pprof http://127.0.0.1:6060/debug/pprof/profile?seconds=30")
	fmt.Println("    curl http://127.0.0.1:6060/debug/pprof/goroutine?debug=2")
	fmt.Println()
}
