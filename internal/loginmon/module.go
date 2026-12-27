// =============================================================================
// NFTBan v1.0.30 - Login Monitor Module (High-Performance Go Implementation)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: Go module for login monitoring with signal-based detection
//
// meta:name="loginmon_module"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-01-12"
// meta:description="High-performance login monitor using signal-based detection"
//
// Architecture:
// - Implements the module.Module interface for daemon integration
// - Uses internal/loginmon/detector for high-performance signal-based detection
// - Uses internal/loginmon/detector.Scorer for threshold-based ban decisions
// - Every mode (classic, auto, suricata, hybrid) runs the journal watcher; the
//   Suricata EVE file is not read (v1.239: EVE feeds no LoginMon detector)
// - Publishes events to the central event bus
// - Runs log watchers as goroutines
//
// Performance:
// - 20M+ lines/sec on non-match (0 allocations)
// - 3M+ lines/sec on match (2 allocations)
// - 100x improvement over legacy regex-based detection
//
// This module provides automated, risk-based ban decisions
//
// meta:inventory.files="module.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/conf.d/login/main.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"log"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/itcmsgr/nftban/internal/constants"
	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
	"github.com/itcmsgr/nftban/internal/loginmon/distroconf"
	daparser "github.com/itcmsgr/nftban/internal/loginmon/pipeline/parser/directadmin"
	dovecotparser "github.com/itcmsgr/nftban/internal/loginmon/pipeline/parser/dovecot"
	eximparser "github.com/itcmsgr/nftban/internal/loginmon/pipeline/parser/exim"
	pipelineRuntime "github.com/itcmsgr/nftban/internal/loginmon/pipeline/runtime"
	pipelineSource "github.com/itcmsgr/nftban/internal/loginmon/pipeline/source"
	pipelineWatcher "github.com/itcmsgr/nftban/internal/loginmon/pipeline/watcher"
	"github.com/itcmsgr/nftban/internal/metrics"
	"github.com/itcmsgr/nftban/internal/module"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/procenv"
	"github.com/itcmsgr/nftban/internal/safeconv"
)

const (
	ModuleName    = "loginmon"
	ModuleVersion = "1.0.30"

	// Suricata paths (NFTBan alert-only output)
	DefaultEVEPath        = "/var/log/nftban/suricata/eve-alerts.json"
	DefaultSuricataBin    = "/usr/bin/suricata"
	EVEFreshnessThreshold = 60 // seconds

	// Detection intervals
	DefaultCheckInterval = constants.LoginmonCheckInterval
)

// getLoginmonPaths returns paths from central config
// NO FALLBACK - paths must come from /etc/nftban/nftban.conf
func getLoginmonPaths() (configDir, dataDir, cacheDir, logFile string) {
	cfg := nftbanconf.MustLoad()
	return cfg.ConfigDir + "/conf.d/login",
		cfg.DataDir + "/login",
		cfg.CacheDir + "/login",
		cfg.LogDir + "/login-monitor.log"
}

// Mode represents the operating mode
type Mode string

const (
	ModeAuto     Mode = "auto"
	ModeClassic  Mode = "classic"
	ModeSuricata Mode = "suricata"
	ModeHybrid   Mode = "hybrid"
)

// Module implements the login monitor module
type Module struct {
	bus    *eventbus.Bus
	status module.Status
	mu     sync.RWMutex
	cancel context.CancelFunc

	// High-performance detector (replaces legacy regex)
	registry *detector.Registry
	scorer   *detector.Scorer

	// Configuration
	config *Config
	mode   Mode

	// Runtime state
	suricataAvail    bool
	detectedServices map[string]bool

	// v1.182 HEALTH-NO-INPUT-AXIS: per-source input-state captured at watcher
	// startup so an enabled-but-starved detection source is observable instead of
	// reading healthy. Keyed by source label (webauth/ftpauth/exim/dovecot/...),
	// value is the state vocabulary (OK/WARN_NO_LOGS/NO_LOGS). Guarded by mu;
	// surfaced via Status().Extra.InputSources. The daemon (root nftband.service)
	// is the authority on its own watchers — the kernel-truth validator cannot see
	// watcher starvation, so this is the daemon-side observability foundation.
	inputSources map[string]string
	// v1.242 (UPDATE-15): why a source is not OK (same words as the journal line's reason=).
	// Guarded by mu; no entry when there is no reason. Surfaced as extra.input_reasons.
	inputReasons map[string]string

	// v1.239.1 D3 (owner 2026-12-02 decision 3): which source LoginMon reads for each
	// detected mail service, recorded where startFileWatchers decides it (until now only
	// a journald line). Guarded by mu; surfaced via Status().Extra.MailSources so
	// `nftban login status` can state a coverage limitation plainly.
	mailSources map[string]MailSource

	// v1.240: web access logs read and web log locations nftband cannot open. Guarded by
	// mu; surfaced via Status().Extra.WebSources (`nftban login status`).
	webSources *WebSources

	// v1.240: paths that already have a file watcher (a path is watched once, as its first
	// source). Module-level so the mail re-scan (runCleanup) never starts a second watcher
	// on a path. Guarded by mu.
	watchedPaths map[string]bool
	// v1.242: file watchers that do not run, per input source and path. Guarded by mu.
	downWatchers map[string]map[string]string
	// quietResolve silences resolveSourcePath's binding lines during a periodic re-scan
	// (set and read only by the goroutine running the scan).
	quietResolve bool

	// BUG-15: central distro config loader (single source of truth for log paths)
	// Loaded once at Init(); nil means loader unavailable (parser falls through
	// to authoritative tool query, then hard-coded fallback list).
	distroConf *distroconf.Loader

	// Log watchers
	journalCmd *exec.Cmd

	// v1.48.0: File watchers for services that don't log to journalctl
	// (DirectAdmin, cPanel, Plesk use their own log files)
	fileWatcherCmds []*exec.Cmd

	// v1.176 LOGINMON-WATCHER-NO-RESPAWN: supervise/respawn knobs. A file-watcher
	// child (tail -F) that dies while ctx is alive is respawned with bounded
	// exponential backoff so a detection source never silently goes dark.
	// newWatcherCmd is overridable in tests; nil → the default tail -F builder.
	newWatcherCmd func(ctx context.Context, logPath string) *exec.Cmd
	// v1.211 LOGINMON-JOURNAL-NO-RESPAWN: journal watcher is now supervised with
	// the same bounded-backoff respawn loop as the file watcher (it previously ran
	// `journalctl -f` once and went dark on EOF/error). newJournalCmd is overridable
	// in tests; nil → the default `journalctl -f` builder.
	newJournalCmd       func(ctx context.Context) *exec.Cmd
	watcherBackoffMin   time.Duration
	watcherBackoffMax   time.Duration
	watcherHealthyReset time.Duration // a run lasting ≥ this resets backoff to min

	// v1.80 Phase B: Go pipeline (runs alongside legacy when PipelineEnabled=true)
	pipeline *pipelineRuntime.Pipeline
}

// New creates a new login monitor module
func New() *Module {
	return &Module{
		status:           module.NewStatus(ModuleName),
		registry:         detector.NewRegistry(),
		scorer:           detector.NewScorerDefault(),
		config:           DefaultConfig(),
		mode:             ModeAuto,
		detectedServices: make(map[string]bool),
		inputSources:     make(map[string]string),
		// v1.176 watcher-respawn defaults (production): 1s → 60s, reset after 30s healthy.
		watcherBackoffMin:   1 * time.Second,
		watcherBackoffMax:   60 * time.Second,
		watcherHealthyReset: 30 * time.Second,
	}
}

// Name returns the module identifier
func (m *Module) Name() string {
	return ModuleName
}

// Init initializes the module with the event bus
func (m *Module) Init(bus *eventbus.Bus) error {
	m.bus = bus

	// Subscribe to login events from other sources (e.g., Suricata processor)
	bus.Subscribe(eventbus.EventLoginFailed, m.handleExternalLoginEvent)

	// Load configuration
	if err := m.loadConfig(); err != nil {
		return fmt.Errorf("failed to load config: %w", err)
	}

	// BUG-15: load central distro config (single source of truth for log paths).
	// Soft failure: if the loader can't be constructed, m.distroConf stays nil
	// and parser path resolution falls through to authoritative tools and the
	// hard-coded fallback lists. The doctor surfaces the loader failure as a
	// warning, not an error.
	if loader, err := distroconf.Load(distroconf.DefaultDir); err == nil {
		m.distroConf = loader
		log.Printf("[LOGINMON] distroconf loaded: distro=%s conf=%s family=%s",
			loader.DistroID(), loader.ConfPath(), loader.Family())
	} else {
		log.Printf("[LOGINMON] distroconf unavailable: %v (parsers will fall through to authoritative tools and fallback)", err)
	}

	// Detect available services
	m.detectServices()

	// Detect Suricata availability
	m.suricataAvail = m.checkSuricataAvailable()

	// Determine operating mode
	m.mode = m.detectMode()

	m.status.Enabled = m.config.Enabled

	m.followBanOutcome(bus)

	// v1.80 Phase E: subscribe to ban events for the pipeline aggregator.
	// When a ban is issued by the legacy scorer, the pipeline records it so
	// the Effective-axis ratio (bans/events) is computed against real data.
	// This subscription runs regardless of PipelineEnabled — the handler
	// checks m.pipeline != nil before forwarding.
	bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) {
		if m.pipeline == nil {
			return
		}
		banSource := "unknown"
		if s, ok := e.Data["service"].(string); ok {
			banSource = s
		} else if e.Source != "" {
			banSource = e.Source
		}
		m.pipeline.RecordBan(banSource, time.Now())
	})

	// v1.80 Phase B: initialize Go pipeline if feature flag is enabled.
	// The pipeline runs ALONGSIDE the legacy detector — both produce events,
	// and the pipeline's internal dedup prevents double-counting. The legacy
	// path is still the primary; the pipeline is observe-only in Phase B.
	if m.config.PipelineEnabled {
		m.initPipeline()
	}

	return nil
}

// followBanOutcome: a ban that was not applied, or that an operator removed, no longer holds back
// the next ban of the same address (v1.242; the window must only stop duplicates of a ban in force).
func (m *Module) followBanOutcome(bus *eventbus.Bus) {
	forget := func(e eventbus.Event) {
		if ip, err := netip.ParseAddr(e.IP); err == nil && m.scorer != nil {
			m.scorer.ForgetRecentBan(ip)
		}
	}
	bus.Subscribe(eventbus.EventBanFailed, forget)
	bus.Subscribe(eventbus.EventUnban, forget)
}

// initPipeline creates and registers sources/watchers/parsers for the Go
// pipeline. Only DirectAdmin is wired in Phase B.
func (m *Module) initPipeline() {
	m.pipeline = pipelineRuntime.NewPipeline(pipelineRuntime.PipelineOptions{})

	// DirectAdmin login.log
	if m.detectedServices["directadmin"] {
		daLoginSrc := pipelineSource.NewFileSource(pipelineSource.FileSourceOptions{
			Name:      "directadmin",
			Service:   "directadmin_login",
			DistroKey: "directadmin_login_log",
			Loader:    m.distroConf,
			Fallback:  panelLogPaths["directadmin"],
		})

		if daLoginSrc.Descriptor().State == pipelineSource.StateActive ||
			daLoginSrc.Descriptor().State == pipelineSource.StateStale {
			w := pipelineWatcher.NewPollingWatcher(pipelineWatcher.PollingWatcherOptions{
				Source: "directadmin",
				Path:   daLoginSrc.Descriptor().Path,
			})
			p := daparser.New()

			if err := m.pipeline.Register(pipelineRuntime.Registration{
				Source:  daLoginSrc,
				Watcher: w,
				Parser:  p,
			}); err != nil {
				log.Printf("[LOGINMON] pipeline: DA registration failed: %v", err)
			} else {
				log.Printf("[LOGINMON] pipeline: DA registered: path=%s resolved_by=%s",
					daLoginSrc.Descriptor().Path, daLoginSrc.Descriptor().ResolvedBy)
			}
		} else {
			log.Printf("[LOGINMON] pipeline: DA source state=%s, skipping registration",
				daLoginSrc.Descriptor().State)
		}
	}

	// Exim mainlog (Phase C)
	if m.detectedServices["exim"] {
		eximSrc := pipelineSource.NewFileSource(pipelineSource.FileSourceOptions{
			Name:      "exim",
			Service:   "exim_smtp",
			DistroKey: "exim_log",
			Loader:    m.distroConf,
			Fallback:  mailLogPaths["exim"],
		})

		if eximSrc.Descriptor().State == pipelineSource.StateActive ||
			eximSrc.Descriptor().State == pipelineSource.StateStale {
			w := pipelineWatcher.NewPollingWatcher(pipelineWatcher.PollingWatcherOptions{
				Source: "exim",
				Path:   eximSrc.Descriptor().Path,
			})
			p := eximparser.New()

			if err := m.pipeline.Register(pipelineRuntime.Registration{
				Source:  eximSrc,
				Watcher: w,
				Parser:  p,
			}); err != nil {
				log.Printf("[LOGINMON] pipeline: Exim registration failed: %v", err)
			} else {
				log.Printf("[LOGINMON] pipeline: Exim registered: path=%s resolved_by=%s",
					eximSrc.Descriptor().Path, eximSrc.Descriptor().ResolvedBy)
			}
		} else {
			log.Printf("[LOGINMON] pipeline: Exim source state=%s, skipping",
				eximSrc.Descriptor().State)
		}
	}

	// Dovecot (Phase D)
	if m.detectedServices["dovecot"] {
		dovecotSrc := pipelineSource.NewFileSource(pipelineSource.FileSourceOptions{
			Name:      "dovecot",
			Service:   "dovecot_imap",
			DistroKey: "dovecot_log",
			Loader:    m.distroConf,
			Fallback:  mailLogPaths["dovecot"],
		})

		if dovecotSrc.Descriptor().State == pipelineSource.StateActive ||
			dovecotSrc.Descriptor().State == pipelineSource.StateStale {
			w := pipelineWatcher.NewPollingWatcher(pipelineWatcher.PollingWatcherOptions{
				Source: "dovecot",
				Path:   dovecotSrc.Descriptor().Path,
			})
			p := dovecotparser.New()

			if err := m.pipeline.Register(pipelineRuntime.Registration{
				Source:  dovecotSrc,
				Watcher: w,
				Parser:  p,
			}); err != nil {
				log.Printf("[LOGINMON] pipeline: Dovecot registration failed: %v", err)
			} else {
				log.Printf("[LOGINMON] pipeline: Dovecot registered: path=%s resolved_by=%s",
					dovecotSrc.Descriptor().Path, dovecotSrc.Descriptor().ResolvedBy)
			}
		} else {
			log.Printf("[LOGINMON] pipeline: Dovecot source state=%s, skipping",
				dovecotSrc.Descriptor().State)
		}
	}

	log.Printf("[LOGINMON] pipeline: initialized (PipelineEnabled=true)")
}

// startPipelineSnapshot runs a periodic goroutine that logs the pipeline's
// aggregated snapshot to journald. This is the Phase E observability surface:
// operators can see pipeline event counts and Effective-axis state without
// any CLI/IPC changes. Runs every 5 minutes when pipeline is active.
func (m *Module) startPipelineSnapshot(ctx context.Context) {
	ticker := time.NewTicker(5 * time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if m.pipeline == nil {
				return
			}
			health := m.pipeline.EffectiveHealth()
			log.Printf("[PIPELINE] effective=%s sources=%d",
				health.Worst.String(), len(health.Snapshots))
			for _, s := range health.Snapshots {
				log.Printf("[PIPELINE]   %s/%s: events=%d bans=%d ratio=%.1f%% unique_ips=%d state=%s",
					s.Source, s.Window, s.EventsInWindow, s.BansInWindow,
					s.Ratio*100, s.UniqueAttackers, s.State.String())
			}
		}
	}
}

// bindingHeartbeatInterval is how often the source-binding heartbeat is emitted.
// It MUST stay below the health validator's bounded journal-evidence window
// (internal/validator/journal.go: 15 minutes) so the evidence never ages out on a
// quiet, long-running host. v1.216.2 health-truth hotfix.
const bindingHeartbeatInterval = 5 * time.Minute

// bindingHeartbeatLine builds the periodic heartbeat log payload. Extracted (pure,
// no receiver state beyond the count) so it is unit-testable without a running module.
// When sources are bound (n>0) it includes "resolved_by=" so the validator's binding
// evidence refreshes alongside the "loginmon_source_binding_heartbeat" registration
// marker; when n==0 it deliberately omits "resolved_by=" so a genuinely unbound module
// still trips VAL-LOGINMON-001's binding-evidence AND-condition. Never logs secrets —
// only a source count and running state.
func bindingHeartbeatLine(n int) string {
	if n > 0 {
		return fmt.Sprintf("loginmon_source_binding_heartbeat resolved_by=heartbeat sources=%d state=running", n)
	}
	return "loginmon_source_binding_heartbeat sources=0 state=running"
}

// startBindingHeartbeat periodically emits the source-binding heartbeat to journald so
// the health validator (VAL-LOGINMON-001) can confirm a quiet, long-running LoginMon is
// still running and bound. LoginMon logs its registration ("module_start: loginmon") and
// per-source binding ("resolved_by=...") lines only once, at Start/discovery; on a quiet
// host they age out of the validator's bounded 15-minute journal window (guaranteed on
// volatile-journald hosts), producing a benign-but-recurring INFO. This heartbeat keeps
// the evidence fresh. It changes no ban behavior and performs no source discovery — it
// only reflects the already-captured bound-source count. v1.216.2.
func (m *Module) startBindingHeartbeat(ctx context.Context) {
	ticker := time.NewTicker(bindingHeartbeatInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			m.mu.RLock()
			n := len(m.inputSources)
			m.mu.RUnlock()
			log.Printf("[LOGINMON] %s", bindingHeartbeatLine(n))
		}
	}
}

// Start begins the module's background work
func (m *Module) Start(ctx context.Context) error {
	// v1.229.11: consume durable intent, do not override it.
	//
	// Before this, LOGIN_ENABLED was parsed into config.Enabled whose ONLY
	// consumers were the status field (:222) and config reload (:729). There was
	// no gate in Start(), Registry.StartAll or the ban path, so the module was
	// registered and started unconditionally: `nftban login disable` changed the
	// REPORTED status and nothing else. Fail-OPEN.
	//
	//   A FLAG THAT ONLY REACHES THE STATUS FIELD IS A LABEL, NOT A CONTROL.
	//
	// This mirrors internal/ddos/module.go:308 (v1.229.7 PR-2) and
	// internal/botguard/guard.go, which have always gated correctly. The
	// population claim in the register named ddos and portscan as sharing the
	// defect; both were verified fixed on 2026-08-25 — loginmon was the last one.
	if !m.config.Enabled {
		log.Printf("[LOGINMON] Module disabled in config -- not starting runtime work")
		return nil
	}
	ctx, m.cancel = context.WithCancel(ctx)

	m.mu.Lock()
	m.status.MarkRunning()
	m.mu.Unlock()

	// Publish module start event
	m.bus.Publish(eventbus.NewEvent(eventbus.EventModuleStart, ModuleName).
		WithMessage("Login monitor started (high-performance detector)").
		WithData("mode", string(m.mode)).
		WithData("services", m.getServiceList()).
		WithData("detectors", strings.Join(m.registry.Detectors(), ",")))

	// Start appropriate watchers based on mode
	switch m.mode {
	case ModeClassic:
		go m.runJournalWatcher(ctx)
	case ModeSuricata:
		// v1.239 owner decision 2026-12-02: explicit LOGIN_MODE=suricata keeps the SSH
		// journal watcher too (same as auto, #1566). Suricata EVE feeds no LoginMon
		// detector, so without the journal watcher this mode detected nothing.
		// v1.239 (owner 2026-12-02, dead-code follow-up of #1597): the EVE watcher
		// that ran here and in hybrid fed no detector and is removed.
		go m.runJournalWatcher(ctx)
	case ModeHybrid:
		go m.runJournalWatcher(ctx)
	}

	// v1.48.0: Start file watchers for panel services that don't log to journalctl
	m.startFileWatchers(ctx)

	// v1.80 Phase B: start Go pipeline (if initialized)
	if m.pipeline != nil {
		if err := m.pipeline.Start(ctx); err != nil {
			log.Printf("[LOGINMON] pipeline: start failed: %v", err)
		} else {
			log.Printf("[LOGINMON] pipeline: started (dual-run mode)")
			// Phase E: periodic snapshot logging for observability
			go m.startPipelineSnapshot(ctx)
		}
	}

	// Start score decay goroutine
	go m.runScoreDecay(ctx)

	// Start cleanup goroutine
	go m.runCleanup(ctx)

	// v1.216.2 health-truth: periodic source-binding heartbeat so the health
	// validator can confirm a quiet, long-running LoginMon is still running+bound
	// without depending on one-shot startup lines aging out of its 15m journal window.
	go m.startBindingHeartbeat(ctx)

	return nil
}

// Stop gracefully shuts down the module
func (m *Module) Stop() error {
	// v1.229.11: symmetry with Start(). A module that never started has nothing
	// to tear down, and a service stop must not turn a module off durably.
	//   SERVICE RESTART MUST NOT CHANGE MODULE CONFIGURATION.
	// Mirrors internal/ddos/module.go:355 (v1.229.7 PR-2 C-7).
	if !m.config.Enabled {
		return nil
	}
	if m.cancel != nil {
		m.cancel()
	}

	// v1.80: stop Go pipeline
	if m.pipeline != nil {
		if err := m.pipeline.Stop(); err != nil {
			log.Printf("[LOGINMON] pipeline: stop error: %v", err)
		}
	}

	// Clean up journal command if running. Snapshot under the lock — the journal
	// supervisor (runJournalWatcherOnce) reassigns m.journalCmd on each respawn.
	// ctx cancellation already stops respawns; this reaps any child still live.
	m.mu.Lock()
	journalCmd := m.journalCmd
	m.mu.Unlock()
	if journalCmd != nil && journalCmd.Process != nil {
		_ = journalCmd.Process.Kill() // best-effort reap at shutdown; ctx already stopped respawns
	}

	// v1.48.0 / v1.176: Clean up file watcher commands. Snapshot under the lock —
	// the supervise loop (register/unregisterWatcherCmd) mutates this slice
	// concurrently. ctx cancellation already stops respawns; this reaps any
	// child still live at Stop().
	m.mu.Lock()
	watcherCmds := append([]*exec.Cmd(nil), m.fileWatcherCmds...)
	m.mu.Unlock()
	for _, cmd := range watcherCmds {
		if cmd != nil && cmd.Process != nil {
			cmd.Process.Kill()
		}
	}

	m.mu.Lock()
	m.status.MarkStopped()
	m.mu.Unlock()

	// Publish module stop event with final stats
	stats := m.scorer.GetStats()
	m.bus.Publish(eventbus.NewEvent(eventbus.EventModuleStop, ModuleName).
		WithMessage("Login monitor stopped").
		WithData("total_detections", stats.TotalDetections).
		WithData("total_bans", stats.TotalBans))

	return nil
}

// LoginMonStatusExtra is the typed status payload for the LoginMon
// module's Status().Extra field. Field names map to legacy
// map[string]any keys via JSON tags byte-for-byte; R-12 introduces
// type-safety without an API change.
type LoginMonStatusExtra struct {
	Mode                string           `json:"mode"`
	ActionMode          string           `json:"action_mode,omitempty"` // v1.241: LOGIN_ACTION_MODE as read (alert = no bans)
	SuricataAvailable   bool             `json:"suricata_available"`
	Services            string           `json:"services"`
	Detectors           []string         `json:"detectors"`
	TotalDetections     int64            `json:"total_detections"`
	TotalBans           int64            `json:"total_bans"`
	TotalEscalations    int64            `json:"total_escalations"`
	TotalPermanent      int64            `json:"total_permanent"`
	UniqueIPs           int64            `json:"unique_ips"`
	DetectionsIPv4      int64            `json:"detections_ipv4"`
	DetectionsIPv6      int64            `json:"detections_ipv6"`
	BansIPv4            int64            `json:"bans_ipv4"`
	BansIPv6            int64            `json:"bans_ipv6"`
	TrackedIPs          int              `json:"tracked_ips"`
	DetectionsByService map[string]int64 `json:"detections_by_service"`
	BansByService       map[string]int64 `json:"bans_by_service"`
	DetectionsByReason  map[string]int64 `json:"detections_by_reason"`
	BansByReason        map[string]int64 `json:"bans_by_reason"`

	// v1.113 subnet aggregation (D-LOGINMON-EXIM-SUBNET-ROTATION-GAP).
	// All fields zero-value-omittable on hosts where the feature is disabled,
	// so the wire format for existing readers stays byte-equivalent at zero.
	SubnetPressureCount int64 `json:"subnet_pressure_count,omitempty"` // Cumulative observe-mode pressure events.
	SubnetBansTotal     int64 `json:"subnet_bans_total,omitempty"`     // Cumulative CIDR bans (enforce mode).
	SubnetWatchActive   int64 `json:"subnet_watch_active,omitempty"`   // Active prefixes being watched (gauge).

	// v1.182 HEALTH-NO-INPUT-AXIS: per-source input-state (OK/WARN_NO_LOGS/NO_LOGS),
	// keyed by source label (webauth/ftpauth/...). omitempty so the wire format stays
	// byte-equivalent for existing readers when no input-state has been captured.
	// Makes an enabled-but-starved detection source observable via daemon status.
	InputSources map[string]string `json:"input_sources,omitempty"`
	// v1.242 (UPDATE-15): the reason of each source that is not OK. The health reader takes the
	// source states from this answer, not from the journal, so the reason must be here too.
	InputReasons map[string]string `json:"input_reasons,omitempty"`

	// v1.239.1 D3: per detected mail service (postfix/dovecot/exim), the source LoginMon
	// reads. omitempty: absent on hosts without a detected mail service.
	MailSources map[string]MailSource `json:"mail_sources,omitempty"`

	// v1.240: web access logs read, and web log locations nftband cannot open (status says
	// "LoginMon does not monitor this log"). nil before the web discovery ran.
	WebSources *WebSources `json:"web_sources,omitempty"`
}

// MailSource values, decided by startFileWatchers from facts the daemon holds.
const (
	MailSourceJournal = "journal"  // read from the systemd journal only
	MailSourceFile    = "file"     // read from the service's own log file
	MailStateActive   = "ACTIVE"   // the source above is read
	MailStateNotUsed  = "NOT_USED" // File exists but is a shared syslog file: not read
	MailStateDisabled = "DISABLED" // distro config says this source does not apply
	MailStateMissing  = "MISSING"  // no log file resolved for a file-only source
	// v1.240: the service writes its failures where nftband does not read them (Reason says
	// why: shared_file, stderr, syslog_facility, unreadable, unsupported_path).
	MailStateNotRead = "NOT_READ"
	// v1.240: a real Sendmail MTA runs; LoginMon has no Sendmail detector (v1.241).
	MailStateNotMonitored = "NOT_MONITORED"
)

// MailSource is what LoginMon reads for one mail service.
type MailSource struct {
	Source string `json:"source"`         // journal | file | "" (nothing read)
	File   string `json:"file,omitempty"` // file read (file) or file NOT read (NOT_USED, NOT_READ)
	State  string `json:"state"`          // ACTIVE | NOT_USED | NOT_READ | DISABLED | MISSING | NOT_MONITORED
	// v1.240 (owner clarification (a)): does the service run? running | stopped | unknown.
	Running string `json:"running,omitempty"`
	// v1.240: why a source is not read, or config_unreadable (MailReason* constants).
	Reason string `json:"reason,omitempty"`
	// v1.240 mail3 (Dovecot, config_unreadable only): a Dovecot failure summary with
	// confirmed provenance has been received, so it is the scoring source (PAM = 0).
	// Filled by Status from the detector; never stored by the scan.
	SummaryReceived bool `json:"summary_received,omitempty"`
}

// ToExtraInfo serializes the typed struct into the module.ExtraInfo
// map[string]any contract expected by module.Status.Extra.
func (e LoginMonStatusExtra) ToExtraInfo() module.ExtraInfo {
	out := module.ExtraInfo{
		"mode":                  e.Mode,
		"suricata_available":    e.SuricataAvailable,
		"services":              e.Services,
		"detectors":             e.Detectors,
		"total_detections":      e.TotalDetections,
		"total_bans":            e.TotalBans,
		"total_escalations":     e.TotalEscalations,
		"total_permanent":       e.TotalPermanent,
		"unique_ips":            e.UniqueIPs,
		"detections_ipv4":       e.DetectionsIPv4,
		"detections_ipv6":       e.DetectionsIPv6,
		"bans_ipv4":             e.BansIPv4,
		"bans_ipv6":             e.BansIPv6,
		"tracked_ips":           e.TrackedIPs,
		"detections_by_service": e.DetectionsByService,
		"bans_by_service":       e.BansByService,
		"detections_by_reason":  e.DetectionsByReason,
		"bans_by_reason":        e.BansByReason,
	}
	// v1.113 subnet-aggregation fields are emitted only when non-zero to keep
	// the wire format byte-identical on hosts with the feature disabled.
	if e.SubnetPressureCount != 0 {
		out["subnet_pressure_count"] = e.SubnetPressureCount
	}
	if e.SubnetBansTotal != 0 {
		out["subnet_bans_total"] = e.SubnetBansTotal
	}
	if e.SubnetWatchActive != 0 {
		out["subnet_watch_active"] = e.SubnetWatchActive
	}
	// v1.182 HEALTH-NO-INPUT-AXIS: emit per-source input-state only when captured,
	// keeping the wire format byte-identical for existing readers at zero.
	if len(e.InputSources) > 0 {
		out["input_sources"] = e.InputSources
	}
	if len(e.InputReasons) > 0 {
		out["input_reasons"] = e.InputReasons
	}
	if len(e.MailSources) > 0 {
		out["mail_sources"] = e.MailSources
	}
	if e.ActionMode != "" {
		out["action_mode"] = e.ActionMode
	}
	if e.WebSources != nil && (len(e.WebSources.Read) > 0 || len(e.WebSources.NotRead) > 0) {
		out["web_sources"] = e.WebSources
	}
	return out
}

// Status returns the current module status
func (m *Module) Status() module.Status {
	m.mu.RLock()
	defer m.mu.RUnlock()

	status := m.status // a copy: only the read lock is held, and several callers can ask at once
	status.UpdateUptime()
	stats := m.scorer.GetStats()
	extra := LoginMonStatusExtra{
		Mode:                string(m.mode),
		ActionMode:          m.config.ActionMode,
		SuricataAvailable:   m.suricataAvail,
		Services:            m.getServiceList(),
		Detectors:           m.registry.Detectors(),
		TotalDetections:     stats.TotalDetections,
		TotalBans:           stats.TotalBans,
		TotalEscalations:    stats.TotalEscalations,
		TotalPermanent:      stats.TotalPermanent,
		UniqueIPs:           stats.UniqueIPs,
		DetectionsIPv4:      stats.DetectionsIPv4,
		DetectionsIPv6:      stats.DetectionsIPv6,
		BansIPv4:            stats.BansIPv4,
		BansIPv6:            stats.BansIPv6,
		TrackedIPs:          m.scorer.TrackedIPs(),
		DetectionsByService: stats.DetectionsByService,
		BansByService:       stats.BansByService,
		DetectionsByReason:  stats.DetectionsByReason,
		BansByReason:        stats.BansByReason,
		// v1.113 subnet-aggregation gauges/counters from the Scorer.
		SubnetPressureCount: stats.SubnetPressureCount,
		SubnetBansTotal:     stats.SubnetBansTotal,
		SubnetWatchActive:   stats.SubnetWatchActive,
	}
	// v1.182: copy captured input-states (we already hold m.mu.RLock here, so read
	// m.inputSources directly rather than via inputStateSnapshot to avoid re-locking).
	if len(m.inputSources) > 0 {
		src := make(map[string]string, len(m.inputSources))
		for k, v := range m.inputSources {
			src[k] = v
		}
		extra.InputSources = src
	}
	if len(m.inputReasons) > 0 {
		rs := make(map[string]string, len(m.inputReasons))
		for k, v := range m.inputReasons {
			rs[k] = v
		}
		extra.InputReasons = rs
	}
	if len(m.mailSources) > 0 {
		ms := make(map[string]MailSource, len(m.mailSources))
		for k, v := range m.mailSources {
			ms[k] = v
		}
		// v1.240 mail3: read at status time from the detector (the one place the
		// transition is decided), so the re-scan and a transition cannot race the field.
		if dv, ok := ms["dovecot"]; ok && strings.HasPrefix(dv.Reason, MailReasonConfigFailed) {
			dv.SummaryReceived = m.registry.DovecotSummaryReceived()
			ms["dovecot"] = dv
		}
		extra.MailSources = ms
	}
	if m.webSources != nil {
		ws := WebSources{
			Read:    append([]string(nil), m.webSources.Read...),
			NotRead: append([]WebLogNotRead(nil), m.webSources.NotRead...),
		}
		extra.WebSources = &ws
	}
	status.Extra = extra.ToExtraInfo()

	return status
}

// loginmonConfigFiles is the ordered list of files LoginMon parses; the last definition of a key
// wins. v1.239.1 §3d(d): the shell reader of LOGIN_MODE (cli/lib/nftban/lib/module_authority.sh
// nftban_login_mode_resolve; since v1.241 row 1127, LOGIN_MODE deprecated, used only by the legacy
// `nftban login run` and the config validate key scope, no longer by `nftban modes` or
// `nftban login status`) reads the SAME list in the SAME order; TestLoginModePrecedence_SharedFixtures and
// tests/login_mode_central_override_v1239_1_test.sh replay one fixture table through both.
func loginmonConfigFiles(loginConfigDir, centralConfigDir string) []string {
	return []string{
		filepath.Join(loginConfigDir, "main.conf"),
		filepath.Join(loginConfigDir, "scorer.conf"),       // scorer-specific settings
		filepath.Join(loginConfigDir, "main.conf.local"),   // module overrides
		filepath.Join(loginConfigDir, "scorer.conf.local"), // scorer overrides
		// Central override (nftban.conf.local — highest priority; where `nftban config set` writes)
		filepath.Join(centralConfigDir, "nftban.conf.local"),
	}
}

// loadConfig loads configuration from files
func (m *Module) loadConfig() error {
	configDir, _, _, _ := getLoginmonPaths()
	cfg := nftbanconf.MustLoad()
	for _, f := range loginmonConfigFiles(configDir, cfg.ConfigDir) {
		if data, err := os.ReadFile(filepath.Clean(f)); err == nil { // #nosec G304 -- fixed config files from loginmonConfigFiles (login + central config dirs)
			m.parseShellConfig(string(data))
		}
	}
	switch m.config.ActionMode {
	case ActionModeAlert:
		log.Printf("[LOGINMON] LOGIN_ACTION_MODE=alert: login failures are detected and reported (login_alert events); nftband does not ban")
	case ActionModeBan, ActionModeBoth:
	default:
		// Owner 2026-12-20: an invalid value is information, never an implicit ban authorization.
		log.Printf("[LOGINMON] LOGIN_ACTION_MODE=%q is invalid (valid: alert, ban, both); LoginMon runs alert-only: login failures are reported (login_alert events), nothing is banned", m.config.ActionMode)
	}

	// Rebuild scorer with loaded configuration
	m.scorer = detector.NewScorer(m.buildScorerConfig())

	return nil
}

// parseShellConfig parses shell-style KEY=VALUE configuration
func (m *Module) parseShellConfig(content string) {
	lines := strings.Split(content, "\n")
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}

		parts := strings.SplitN(line, "=", 2)
		if len(parts) != 2 {
			continue
		}

		key := strings.TrimSpace(parts[0])
		value := strings.Trim(strings.TrimSpace(parts[1]), `"'`)

		switch key {
		// Module settings
		case "LOGIN_ENABLED":
			m.config.Enabled = value == "true"
		case "PIPELINE_ENABLED":
			m.config.PipelineEnabled = value == "true"
		case "LOGIN_MODE":
			m.mode = Mode(value)
		case "LOGIN_ACTION_MODE":
			m.config.ActionMode = value
		case "LOGIN_MAX_FAILED_ATTEMPTS":
			fmt.Sscanf(value, "%d", &m.config.MaxFailedAttempts)
		case "LOGIN_DEFAULT_BAN_DURATION":
			if d, err := time.ParseDuration(value + "s"); err == nil {
				m.config.MediumRiskDuration = d
			}

		// Scorer thresholds
		case "THRESHOLD_TEMP_BAN":
			fmt.Sscanf(value, "%d", &m.config.ThresholdTempBan)
		case "THRESHOLD_ESCALATE":
			fmt.Sscanf(value, "%d", &m.config.ThresholdEscalate)
		case "THRESHOLD_PERMANENT":
			fmt.Sscanf(value, "%d", &m.config.ThresholdPermanent)
		case "TEMP_BAN_DURATION":
			if d, err := time.ParseDuration(value); err == nil {
				m.config.TempBanDuration = d
			}
		case "SCORE_DECAY_INTERVAL":
			if d, err := time.ParseDuration(value); err == nil {
				m.config.ScoreDecayInterval = d
			}
		case "SCORE_DECAY_AMOUNT":
			fmt.Sscanf(value, "%d", &m.config.ScoreDecayAmount)
		case "IP_RETENTION_DURATION":
			if d, err := time.ParseDuration(value); err == nil {
				m.config.IPRetentionDuration = d
			}

		// SSH score deltas
		case "SSH_FAILED_PASSWORD_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.SSHFailedPassword = safeconv.ToInt16OrDefault(v, 10)
		case "SSH_INVALID_USER_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.SSHInvalidUser = safeconv.ToInt16OrDefault(v, 10)
		case "SSH_PREAUTH_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.SSHPreauth = safeconv.ToInt16OrDefault(v, 10)
		case "SSH_TOO_MANY_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.SSHTooMany = safeconv.ToInt16OrDefault(v, 10)
		case "SSH_ROOT_ATTEMPT_BONUS":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.SSHRootAttempt = safeconv.ToInt16OrDefault(v, 10)

		// Mail score deltas
		case "DOVECOT_AUTH_FAIL_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.DovecotAuthFail = safeconv.ToInt16OrDefault(v, 10)
		case "POSTFIX_SASL_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.PostfixSASL = safeconv.ToInt16OrDefault(v, 10)
		case "EXIM_AUTH_FAIL_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.EximAuthFail = safeconv.ToInt16OrDefault(v, 10)
		case "DOVECOT_PAM_FAIL_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.DovecotPamFail = safeconv.ToInt16OrDefault(v, 10)

		// FTP score deltas
		case "FTP_AUTH_FAIL_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.FTPAuthFail = safeconv.ToInt16OrDefault(v, 10)

		// Panel score deltas
		case "DIRECTADMIN_LOGIN_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.DirectAdminLogin = safeconv.ToInt16OrDefault(v, 10)
		case "CPANEL_LOGIN_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.CPanelLogin = safeconv.ToInt16OrDefault(v, 10)
		case "PLESK_LOGIN_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.PleskLogin = safeconv.ToInt16OrDefault(v, 10)

		// WordPress score deltas
		case "WORDPRESS_XMLRPC_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.WordPressXMLRPC = safeconv.ToInt16OrDefault(v, 10)
		case "WORDPRESS_WPLOGIN_SCORE":
			var v int
			fmt.Sscanf(value, "%d", &v)
			m.config.WordPressWPLogin = safeconv.ToInt16OrDefault(v, 10)

		// v1.113 subnet-aggregation knobs (D-LOGINMON-EXIM-SUBNET-ROTATION-GAP).
		// Closes the rotating-/24 brute-force blindspot exposed by a production incident
		// production incident 2026-05-13. Opt-in default-false.
		case "LOGINMON_EXIM_SUBNET_AGG_ENABLED":
			m.config.SubnetAggEnabled = strings.EqualFold(value, "true")
		case "LOGINMON_EXIM_SUBNET_AGG_MODE":
			lc := strings.ToLower(value)
			if lc == "enforce" || lc == "observe" {
				m.config.SubnetAggMode = lc
			}
		case "LOGINMON_EXIM_SUBNET_WINDOW":
			if d, err := time.ParseDuration(value); err == nil && d > 0 {
				m.config.SubnetWindow = d
			}
		case "LOGINMON_EXIM_SUBNET_UNIQUE_IPS":
			_, _ = fmt.Sscanf(value, "%d", &m.config.SubnetUniqueIPsMin)
		case "LOGINMON_EXIM_SUBNET_MIN_TOTAL_EVENTS":
			_, _ = fmt.Sscanf(value, "%d", &m.config.SubnetMinTotalEvents)
		case "LOGINMON_EXIM_SUBNET_IPV4_PREFIX":
			_, _ = fmt.Sscanf(value, "%d", &m.config.SubnetIPv4Prefix)
		case "LOGINMON_EXIM_SUBNET_IPV6_PREFIX":
			_, _ = fmt.Sscanf(value, "%d", &m.config.SubnetIPv6Prefix)
		case "LOGINMON_EXIM_SUBNET_ACTION":
			lc := strings.ToLower(value)
			// v1.113 ships only ban_cidr; pressure_score + dynamic_threshold
			// are accepted but currently behave as ban_cidr (reserved labels).
			if lc == "ban_cidr" || lc == "pressure_score" || lc == "dynamic_threshold" {
				m.config.SubnetAction = lc
			}
		case "LOGINMON_EXIM_SUBNET_CIDR_BAN_DURATION":
			if d, err := time.ParseDuration(value); err == nil && d >= 0 {
				m.config.SubnetCIDRBanDuration = d
			}
		}
	}
}

// buildScorerConfig creates a ScorerConfig from the loaded Config
func (m *Module) buildScorerConfig() detector.ScorerConfig {
	return detector.ScorerConfig{
		ThresholdTempBan:    m.config.ThresholdTempBan,
		ThresholdEscalate:   m.config.ThresholdEscalate,
		ThresholdPermanent:  m.config.ThresholdPermanent,
		TempBanDuration:     m.config.TempBanDuration,
		EscalateDurations:   m.config.EscalateDurations,
		ScoreDecayInterval:  m.config.ScoreDecayInterval,
		ScoreDecayAmount:    m.config.ScoreDecayAmount,
		IPRetentionDuration: m.config.IPRetentionDuration,
		// v1.242: without these two the window was 0, so the duplicate-ban suppression was off.
		RecentBanWindow:    constants.LoginmonRecentBanWindow,
		RecentBanMaxWindow: constants.LoginmonRecentBanMaxWindow,

		// v1.113 subnet aggregation
		SubnetAggEnabled:        m.config.SubnetAggEnabled,
		SubnetAggMode:           m.config.SubnetAggMode,
		SubnetWindow:            m.config.SubnetWindow,
		SubnetUniqueIPsMin:      m.config.SubnetUniqueIPsMin,
		SubnetMinTotalEvents:    m.config.SubnetMinTotalEvents,
		SubnetIPv4Prefix:        m.config.SubnetIPv4Prefix,
		SubnetIPv6Prefix:        m.config.SubnetIPv6Prefix,
		SubnetAction:            m.config.SubnetAction,
		SubnetCIDRBanDuration:   m.config.SubnetCIDRBanDuration,
		SubnetTriggerReasonOnly: true, // v1.113 ships restricted to EXIM_AUTH_FAIL
		SubnetMaxTracked:        10000,
	}
}

// detectServices detects which services are installed
func (m *Module) detectServices() {
	services := []string{
		"sshd", "ssh",
		"dovecot",
		"postfix", "exim", "exim4",
		"pure-ftpd", "vsftpd", "proftpd",
		"apache2", "httpd", "nginx",
	}

	for _, svc := range services {
		if m.serviceExists(svc) {
			// Normalize service names
			switch svc {
			case "sshd", "ssh":
				m.detectedServices["ssh"] = true
			case "exim", "exim4":
				m.detectedServices["exim"] = true
			case "apache2", "httpd":
				m.detectedServices["apache"] = true
			default:
				m.detectedServices[svc] = true
			}
		}
	}

	// Check for DirectAdmin
	if _, err := os.Stat("/usr/local/directadmin"); err == nil {
		m.detectedServices["directadmin"] = true
	}

	// Check for cPanel
	if _, err := os.Stat("/usr/local/cpanel"); err == nil {
		m.detectedServices["cpanel"] = true
	}

	// Check for Plesk
	if _, err := os.Stat("/usr/local/psa"); err == nil {
		m.detectedServices["plesk"] = true
	}

	// Check for WordPress (look for wp-config.php)
	if m.detectedServices["apache"] || m.detectedServices["nginx"] {
		if files, _ := filepath.Glob("/var/www/*/wp-config.php"); len(files) > 0 {
			m.detectedServices["wordpress"] = true
		}
	}
}

// serviceExists checks if a service is installed
func (m *Module) serviceExists(name string) bool {
	// Check systemd
	cmd := procenv.Command("systemctl", "list-unit-files", name+".service")
	if output, err := cmd.Output(); err == nil && strings.Contains(string(output), name) {
		return true
	}

	// Check SysV init
	if _, err := os.Stat("/etc/init.d/" + name); err == nil {
		return true
	}

	// Check binary
	if _, err := exec.LookPath(name); err == nil {
		return true
	}

	return false
}

// getServiceList returns list of detected services
func (m *Module) getServiceList() string {
	var services []string
	for svc := range m.detectedServices {
		services = append(services, svc)
	}
	return strings.Join(services, ",")
}

// suricataBinCandidates is the fixed search order for the Suricata executable. EL/EPEL
// installs /usr/sbin/suricata; only /usr/bin was checked, so on Rocky 9/10 `auto` resolved
// to classic while `nftban modes` said hybrid (v1.239.0 RC R1/R2). Same order as the shell
// rule lib/suricata_binary.sh. A variable only so tests can point it elsewhere.
var suricataBinCandidates = []string{DefaultSuricataBin, "/usr/sbin/suricata"}

// findSuricataBinary returns the first executable candidate, then a PATH lookup.
func findSuricataBinary() (string, bool) {
	for _, p := range suricataBinCandidates {
		if fi, err := os.Stat(p); err == nil && fi.Mode().IsRegular() && fi.Mode().Perm()&0o111 != 0 {
			return p, true
		}
	}
	if p, err := exec.LookPath("suricata"); err == nil {
		return p, true
	}
	return "", false
}

// checkSuricataAvailable checks if Suricata is available for login monitoring
func (m *Module) checkSuricataAvailable() bool {
	score := 0

	// Check binary (v1.239.1 O3: /usr/bin, /usr/sbin, then PATH)
	if _, ok := findSuricataBinary(); ok {
		score++
	}

	// Check if service is running
	cmd := procenv.Command("systemctl", "is-active", "suricata")
	if err := cmd.Run(); err == nil {
		score++
	}

	// Check if EVE file is fresh
	if info, err := os.Stat(DefaultEVEPath); err == nil {
		if time.Since(info.ModTime()).Seconds() < EVEFreshnessThreshold {
			score++
		}
	}

	return score >= 2
}

// detectMode determines which mode to use
func (m *Module) detectMode() Mode {
	switch m.mode {
	case ModeClassic:
		return ModeClassic
	case ModeSuricata:
		if m.suricataAvail {
			return ModeSuricata
		}
		return ModeClassic // Fallback
	case ModeHybrid:
		return ModeHybrid
	default: // Auto
		// v1.239 BUG-LOGINMON-AUTO-MODE-WITH-SURICATA-HAS-NO-JOURNAL-WATCHER:
		// `auto` must never leave LoginMon without a working detector. Suricata
		// does not replace auth-log detection: SSH auth is encrypted, the shipped
		// /etc/nftban/suricata/rules/local.rules carries no SSH-auth rule, and
		// the (since removed) EVE reader handed EVE JSON to log-line detectors that
		// need sshd text ("Failed password"). Returning ModeSuricata here made Start() run ONLY
		// the EVE watcher, so sshd failures were never banned (lab2 v1.234.0:
		// 721 failures in 30 min, 0 bans). With Suricata available, auto now runs
		// hybrid: the journal watcher stays (hybrid no longer adds an EVE watcher, v1.239). An
		// explicit LOGIN_MODE=suricata is operator intent and is unchanged.
		if m.suricataAvail {
			return ModeHybrid
		}
		return ModeClassic
	}
}

// journalAuthFacilities is the exact set of syslog facilities the LoginMon journal
// watcher consumes, by facility NAME (for the source-ownership guard) → numeric value:
//
//	mail (2, v1.239) · auth (4) · authpriv (10) · ftp (11, v1.180: pure-ftpd logs auth
//	failures here by default since SyslogFacility ftp; its dedicated AltLog is stats-only).
//
// v1.239 LOG_SOURCE_OWNERSHIP_DECLARATION (owner decision 2026-12-02, service identity):
// mail (2) REPLACES the shared maillog/mail.log file watcher for postfix and dovecot. That
// file carries several services (lab2: postfix, dovecot, plesk_saslauthd, postfix/anvil) and
// its name proves nothing; the journal entry of the same event carries trusted fields
// (_SYSTEMD_UNIT, _EXE) that do. The shared file is no longer tailed, so each mail event
// enters once (non-duplicate). Exim's own mainlog stays a dedicated file source.
//
// Changing this set feeds new input to the detector registry → requires a
// LOG_SOURCE_OWNERSHIP_DECLARATION (guarded by TestSourceOwnershipGuard_JournalFacilities).
var journalAuthFacilities = []string{"2", "4", "10", "11"}

// runJournalWatcher SUPERVISES the journalctl follow watcher: it (re)spawns the
// child via runJournalWatcherOnce and, if the child dies while ctx is still alive,
// respawns it with bounded exponential backoff. Without this, a `journalctl -f`
// child that ends (EOF, abnormal stream end, error) would leave the journal-based
// detection sources (auth/authpriv/ftp facilities) DARK until daemon restart — a
// silent detection-availability hole (v1.211 LOGINMON-JOURNAL-NO-RESPAWN; mirrors
// the v1.176 file-watcher supervisor in runFileWatcher).
//
// It also keeps the "journal" input-source state observable + non-stale via
// recordInputState: OK while a run is healthy, WATCHER_DEGRADED on a transient
// restart, WATCHER_DOWN after repeated short-lived failures. On ctx cancellation
// (clean shutdown) it returns without respawning.
func (m *Module) runJournalWatcher(ctx context.Context) {
	// Record OK initially when the watcher first starts a run (optimistic; the
	// failure path below flips it to DEGRADED/DOWN, and a healthy run re-affirms OK).
	m.recordInputState("journal", inputStateOK)

	backoff := m.watcherBackoffMin
	consecutiveShortFails := 0
	for attempt := 0; ; attempt++ {
		if ctx.Err() != nil {
			return
		}
		start := time.Now()
		// A run that survives to the healthy-reset threshold is "healthy" → mark OK
		// from inside the run (so OK only ever appears for a genuinely healthy run,
		// never flickering on a doomed short respawn).
		healthyTimer := time.AfterFunc(m.watcherHealthyReset, func() {
			if ctx.Err() == nil {
				m.recordInputState("journal", inputStateOK)
			}
		})
		err := m.runJournalWatcherOnce(ctx, attempt)
		healthyTimer.Stop()
		// Clean shutdown → do not respawn.
		if ctx.Err() != nil {
			return
		}
		// A run that lasted long enough is "healthy" → reset backoff + fail streak.
		if time.Since(start) >= m.watcherHealthyReset {
			backoff = m.watcherBackoffMin
			consecutiveShortFails = 0
		} else {
			consecutiveShortFails++
		}
		if m.stoppingWithinGrace(ctx) {
			return
		}
		// Input-state: transient restart → WATCHER_DEGRADED; repeated short-lived
		// failures (>=3 runs that never reached healthy-reset) → WATCHER_DOWN.
		state := inputStateWatcherDegraded
		if consecutiveShortFails >= 3 {
			state = inputStateWatcherDown
		}
		m.recordInputStateReason("journal", state, "watcher_respawn")
		m.status.RecordError(fmt.Errorf("journal watcher exited (ran %s): %v — respawning in %s",
			time.Since(start).Round(time.Millisecond), err, backoff))
		log.Printf("[LOGINMON] journal: state=%s reason=watcher_respawn ran=%s err=%v",
			state, time.Since(start).Round(time.Millisecond), err)
		m.bus.Publish(eventbus.NewEvent(eventbus.EventError, ModuleName).
			WithMessage(fmt.Sprintf("Journal watcher DOWN (state=%s) — respawning in %s", state, backoff)))
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff - m.watcherBackoffMin): // the grace is part of the backoff
		}
		if backoff *= 2; backoff > m.watcherBackoffMax {
			backoff = m.watcherBackoffMax
		}
	}
}

// runJournalWatcherOnce runs a single `journalctl -f` child and feeds its lines
// through the detector pipeline until the child dies or ctx is cancelled. Returns
// the reason the run ended (nil on clean ctx cancellation). The child cmd builder
// is overridable in tests via m.newJournalCmd.
func (m *Module) runJournalWatcherOnce(ctx context.Context, attempt int) error {
	var cmd *exec.Cmd
	if m.newJournalCmd != nil {
		cmd = m.newJournalCmd(ctx)
	} else {
		// Build journalctl command
		args := []string{
			"-f",      // Follow mode
			"-n", "0", // Don't show historical entries
			"--no-pager",
			// v1.239: JSON with a bounded field set, so every entry carries the trusted
			// fields journald adds (_SYSTEMD_UNIT, _EXE, _UID, _PID). short-iso printed only
			// the sender-chosen program name, which cannot prove who wrote the line.
			"-o", "json",
			"--output-fields=" + journalOutputFields,
		}
		for _, f := range journalAuthFacilities {
			args = append(args, "SYSLOG_FACILITY="+f)
		}
		cmd = procenv.CommandContext(ctx, "journalctl", args...)
	}
	// Publish the journalctl child reference for Stop() to reap (guarded).
	m.mu.Lock()
	m.journalCmd = cmd
	m.mu.Unlock()

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return fmt.Errorf("pipe: %w", err)
	}
	// CRITICAL: Close stdout pipe on exit to prevent FD/memory leak
	defer stdout.Close()

	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start: %w", err)
	}

	verb := "started"
	if attempt > 0 {
		verb = "RESPAWNED"
	}
	m.bus.Publish(eventbus.NewEvent(eventbus.EventModuleStart, ModuleName).
		WithMessage(fmt.Sprintf("Journal watcher %s", verb)))

	err = readLogLines(ctx, stdout, m.processJournalEntry)
	endWatcherChild(cmd)
	if ctx.Err() != nil {
		return nil
	}
	if err != nil {
		return fmt.Errorf("read: %w", err)
	}
	return fmt.Errorf("journal stream ended (child exited)")
}

// maxLogLine is the longest log line that is parsed.
const maxLogLine = 64 * 1024

// readLogLines gives every line of r to each, until the stream ends or ctx is cancelled. A line
// longer than maxLogLine is skipped and counted (error_type="line_too_long"); reading goes on with
// the next line (v1.242: before, such a line ended the reader).
func readLogLines(ctx context.Context, r io.Reader, each func([]byte)) error {
	br := bufio.NewReaderSize(r, maxLogLine)
	for {
		line, more, err := br.ReadLine()
		if err == io.EOF || ctx.Err() != nil {
			return nil
		}
		if err != nil {
			return err
		}
		if !more {
			each(line)
			continue
		}
		for more && err == nil {
			_, more, err = br.ReadLine()
		}
		metrics.RecordError(ModuleName, errLineTooLong)
	}
}

// endWatcherChild ends a watcher child whose output is no longer read and always waits for it,
// so no child is left behind, whatever the reason was (v1.242).
func endWatcherChild(cmd *exec.Cmd) {
	_ = cmd.Process.Kill() // already ended: no effect
	_ = cmd.Wait()
}

// panelLogPaths maps detected panel services to their log file paths.
// These services log to their own files, NOT to journalctl/syslog.
// v1.48.0: Verified against real servers (DirectAdmin, cPanel, and Plesk hosts)
var panelLogPaths = map[string][]string{
	"directadmin": {"/var/log/directadmin/login.log"},
	"cpanel":      {"/usr/local/cpanel/logs/access_log"}, // 401 on POST /login/
	"plesk":       {"/var/log/plesk/panel.log"},          // "[Action Log] Failed login attempt"
}

// mailLogPaths maps mail services to their log file paths.
// Mail services (Exim, Dovecot, Postfix) log to plain files, NOT journalctl.
// v1.69.0: Verified against Debian 13, Ubuntu 24.04/Plesk,
//
//	AlmaLinux 9/cPanel, AlmaLinux 9/DirectAdmin.
//
// Zero journal entries for SYSLOG_FACILITY=4+10 from mail on all 4 servers.
var mailLogPaths = map[string][]string{
	"exim": {
		"/var/log/exim_mainlog",  // cPanel (EL) — BUG-17: was missing
		"/var/log/exim/mainlog",  // DirectAdmin (EL9)
		"/var/log/exim4/mainlog", // Debian/Ubuntu
	},
	"dovecot": {
		"/var/log/maillog",  // EL9, Ubuntu via rsyslog
		"/var/log/mail.log", // Debian default
		"/var/log/secure",   // EL9 PAM auth (dovecot:auth)
		"/var/log/auth.log", // Debian/Ubuntu PAM auth
	},
	"postfix": {
		"/var/log/maillog",  // EL9, Ubuntu via rsyslog
		"/var/log/mail.log", // Debian default
	},
}

// sharedSyslogPaths are files that rsyslog fills from many programs. v1.239 owner decision:
// a line from such a file has no provenance (any local program can write a line there under
// any name), so no detector reads it; the same events are read from the journal.
var sharedSyslogPaths = map[string]bool{
	"/var/log/maillog": true, "/var/log/mail.log": true, "/var/log/mail.err": true,
	"/var/log/mail.warn": true, "/var/log/mail.info": true,
	"/var/log/secure": true, "/var/log/auth.log": true,
	"/var/log/messages": true, "/var/log/syslog": true,
}

// isSharedSyslogPath reports whether path is one of sharedSyslogPaths.
func isSharedSyslogPath(path string) bool {
	return sharedSyslogPaths[filepath.Clean(path)]
}

// isRegularFile reports whether path exists and is a regular file.
func isRegularFile(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && fi.Mode().IsRegular()
}

// resolveSourcePath implements the BUG-4/BUG-12/BUG-15 layered resolution
// order for any parser source:
//
//  1. distroconf.Resolve(key)            ← central truth surface (BUG-15)
//  2. authorityFn() (optional)           ← e.g. `exim -bP log_file_path`
//  3. ordered hard-coded fallback list   ← last-resort safety net
//  4. ""                                 ← MISSING (caller does not start watcher)
//
// Every successful resolution emits exactly one [LOGINMON] init line that
// records the chosen path AND the resolution origin, satisfying Rule 1 of
// the v1.79.2 truth foundation plan: no parser may bypass distroconf, and
// every binding must be observable in journald.
//
// Returns ("", false) if all layers fail (MISSING). Returns ("", true) if
// the distroconf marks the source as not-applicable on this distro (DISABLED;
// caller skips silently with no warning).
//
// authorityFn may be nil for sources with no authoritative tool query
// (e.g. dovecot, directadmin). authorityName is the human-readable label
// used in the init log line ("exim -bP", "postconf -h maillog_file", "").
func (m *Module) resolveSourcePath(
	service, key string,
	authorityFn func() (string, error),
	authorityName string,
	fallback []string,
) (path string, naSkip bool) {
	// v1.240: the periodic mail re-scan resolves again every minute; only the first
	// resolution (at Start) writes the binding lines (logMailDecision logs a change).
	logf := log.Printf
	if m.quietResolve {
		logf = func(string, ...any) {}
	}
	// Layer 1: distroconf
	r := m.distroConf.Resolve(key) // safe on nil receiver — returns LoaderUnavailable
	switch r.Outcome {
	case distroconf.Resolved:
		if _, err := os.Stat(r.Path); err == nil {
			logf("[LOGINMON] %s: %s=%s resolved_by=distroconf distro=%s",
				service, key, r.Path, r.DistroID)
			return r.Path, false
		}
		logf("[LOGINMON] %s: distroconf path %s not on disk (%s); falling through",
			service, r.Path, r.Reason)
		// fall through to layer 2
	case distroconf.NotApplicable:
		logf("[LOGINMON] %s: state=DISABLED reason=%s", service, r.Reason)
		return "", true
	case distroconf.Absent:
		if authorityFn != nil {
			logf("[LOGINMON] %s: distroconf=absent (%s); trying authoritative tool", service, r.Reason)
		} else {
			logf("[LOGINMON] %s: distroconf=absent (%s); trying fallback", service, r.Reason)
		}
	case distroconf.LoaderUnavailable:
		if authorityFn != nil {
			logf("[LOGINMON] %s: distroconf=unavailable; trying authoritative tool", service)
		} else {
			logf("[LOGINMON] %s: distroconf=unavailable; trying fallback", service)
		}
	}

	// Layer 2: authoritative tool query (optional)
	if authorityFn != nil {
		if p, err := authorityFn(); err == nil && p != "" {
			if _, err := os.Stat(p); err == nil {
				logf("[LOGINMON] %s: %s=%s resolved_by=authority(%s)", service, key, p, authorityName)
				return p, false
			}
			logf("[LOGINMON] %s: authority returned %s but file missing; falling through", service, p)
		} else if err != nil {
			logf("[LOGINMON] %s: authority probe failed: %v", service, err)
		}
	}

	// Layer 3: hard-coded fallback list (preserves legacy behavior)
	for _, p := range fallback {
		if _, err := os.Stat(p); err == nil {
			logf("[LOGINMON] %s: %s=%s resolved_by=fallback warning=hardcoded_probe", service, key, p)
			return p, false
		}
	}

	// Layer 4: MISSING
	logf("[LOGINMON] %s: state=MISSING reason=no candidate path resolved (distroconf, authority, fallback all failed)", service)
	return "", false
}

// resolveEximLogPath is the BUG-4 entry point: layered resolution for exim_log
// using `exim -bP log_file_path` as the authoritative tool.
func (m *Module) resolveEximLogPath() (path string, naSkip bool) {
	return m.resolveSourcePath("exim", "exim_log", queryEximLogPath, "exim -bP", mailLogPaths["exim"])
}

// resolvePostfixLogPath is the BUG-12 entry point: layered resolution for
// maillog using `postconf -h maillog_file` as the authoritative tool.
// Postfix and dovecot share the maillog key on most distros; deduplication
// happens in startFileWatchers.
func (m *Module) resolvePostfixLogPath() (path string, naSkip bool) {
	return m.resolveSourcePath("postfix", "maillog", queryPostfixMaillogPath, "postconf -h maillog_file", mailLogPaths["postfix"])
}

// v1.240: Dovecot's log destination comes from Dovecot itself (`doveconf -h log_path`,
// info_log_path, syslog_facility; mailsources.go decideDovecotSource), no longer from a
// fallback list of shared files. The v1.239 comment "Dovecot has no authoritative tool
// query" was wrong.

// resolveDirectAdminLoginLogPath is the BUG-2 entry point (login.log half):
// layered resolution for directadmin_login_log. No authoritative tool;
// distroconf or fallback only. Returns DISABLED on Debian family (n/a literal).
func (m *Module) resolveDirectAdminLoginLogPath() (path string, naSkip bool) {
	return m.resolveSourcePath("directadmin", "directadmin_login_log", nil, "", panelLogPaths["directadmin"])
}

// resolveDirectAdminSecurityLogPath is the BUG-2 entry point (security.log half):
// layered resolution for directadmin_security_log. This is the second DA source
// added by the BUG-2 fix — DA's BFM logs failed logins here, and the existing
// parser was missing it entirely. Returns DISABLED on Debian family.
func (m *Module) resolveDirectAdminSecurityLogPath() (path string, naSkip bool) {
	return m.resolveSourcePath("directadmin", "directadmin_security_log", nil, "",
		[]string{"/var/log/directadmin/security.log"})
}

// queryEximLogPath runs `exim -bP log_file_path` and parses the output.
// Returns the resolved path or an error. Empty path is returned without error
// if the binary is missing (which is expected on hosts where exim is not
// installed at all — caller should handle as Absent).
func queryEximLogPath() (string, error) {
	exim, err := exec.LookPath("exim")
	if err != nil {
		return "", nil // not installed; not an error
	}
	// #nosec G204 -- exim path comes from PATH lookup, not user input.
	// Arguments are hard-coded constants. This is a system tool query, not user dispatch.
	cmd := procenv.Command(exim, "-bP", "log_file_path")
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("exim -bP failed: %w", err)
	}
	// Output format: "log_file_path = /var/log/exim/main_%slog"
	// or sometimes just "/var/log/exim/main_%slog" — handle both.
	line := strings.TrimSpace(string(out))
	if eq := strings.IndexByte(line, '='); eq >= 0 {
		line = strings.TrimSpace(line[eq+1:])
	}
	// Exim's path may contain "%slog" which expands at runtime to mainlog/rejectlog/paniclog.
	// We want the mainlog form for our parser.
	line = strings.ReplaceAll(line, "%slog", "mainlog")
	if line == "" {
		return "", fmt.Errorf("exim -bP returned empty path")
	}
	return line, nil
}

// queryPostfixMaillogPath runs `postconf -h maillog_file` and parses the output.
// Returns the resolved path or an error. Empty path is returned without error
// if postconf is missing (caller should handle as Absent — most postfix
// installations log via syslog and do not set maillog_file). An empty string
// is also returned if the directive is unset, which is the common case.
func queryPostfixMaillogPath() (string, error) {
	postconf, err := exec.LookPath("postconf")
	if err != nil {
		return "", nil // not installed; not an error
	}
	// #nosec G204 -- postconf path comes from PATH lookup, not user input.
	// Arguments are hard-coded constants. This is a system tool query, not user dispatch.
	cmd := procenv.Command(postconf, "-h", "maillog_file")
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("postconf -h maillog_file failed: %w", err)
	}
	line := strings.TrimSpace(string(out))
	// Empty result means maillog_file directive is unset — postfix is logging
	// via syslog. Caller falls through to fallback paths.
	return line, nil
}

// startFileWatchers launches tail -F watchers for services
// that log to their own files instead of journalctl.
//
// All parser sources resolve their log paths through the layered resolver
// (resolveSourcePath) per Rule 1 of the v1.79.2 truth foundation plan:
// NO parser may bypass distroconf.
//
// Resolution order for every source:
//
//  1. distroconf.Resolve(<key>)         ← central truth surface
//  2. authoritative tool (if defined)   ← e.g. exim -bP, postconf -h
//  3. ordered hard-coded fallback list  ← legacy safety net
//  4. ""                                ← MISSING (watcher not started)
//
// Every binding emits a [LOGINMON] init line in journald that records the
// chosen path AND the resolution origin, so coverage is observable.
func (m *Module) startFileWatchers(ctx context.Context) {
	// v1.239: every watcher carries the SOURCE of its file; only the detectors of that
	// source parse its lines (detector.Registry.DetectFrom). v1.240: the dedup set is
	// module-level (m.watchedPaths) so the periodic mail re-scan shares it.
	startWatcher := func(service string, src detector.Source, path string) {
		m.startWatcherOnce(ctx, service, src, path)
	}

	// === exim / postfix / dovecot / sendmail (v1.240 mailsources.go) ===
	// Running state and the source read per service; exim's own mainlog, postfix's own
	// postlog file and Dovecot's own dedicated log file get a file watcher; a shared syslog
	// file is never read (v1.239 owner decision). Re-run every mailRescanInterval from
	// runCleanup, so a mail service started after nftband is picked up without a restart.
	m.scanMailSources(ctx)

	// === BUG-2: directadmin (login.log + security.log, both via distroconf) ===
	if m.detectedServices["directadmin"] {
		if p, na := m.resolveDirectAdminLoginLogPath(); !na {
			startWatcher("directadmin", detector.SourceDirectAdmin, p)
		}
		if p, na := m.resolveDirectAdminSecurityLogPath(); !na {
			startWatcher("directadmin", detector.SourceDirectAdmin, p)
		}
	}

	// === Other panel services (cPanel, Plesk) — still on legacy hard-coded list ===
	// These have no distroconf keys yet; they remain on the legacy resolution
	// path until added to the BUG-14 schema in a follow-up PR.
	for service, paths := range panelLogPaths {
		if service == "directadmin" {
			continue // handled above via layered resolver
		}
		if !m.detectedServices[service] {
			continue
		}
		src := detector.SourcePleskPanel
		if service == "cpanel" {
			src = detector.SourceCPanelAccess
		}
		for _, logPath := range paths {
			if _, err := os.Stat(logPath); err != nil {
				continue
			}
			startWatcher(service, src, logPath)
		}
	}

	// === v1.179: web access logs (auth_failure: HTTP basic-auth 401/403 + WordPress
	// wp-login failed-credential). LoginMon owns ONLY auth_failure on these logs;
	// web_abuse (xmlrpc/floods/scanners) stays with BotScan->BotGuard. The root daemon
	// (CAP_DAC_OVERRIDE) reads these DIRECTLY — no collector/spool. Health is journal-
	// visible (resolved_by=discovery state=...) so zero-input never looks healthy. ===
	// v1.240 (owner spec 2026-12-08, part 3): a web log location nftband cannot open (SELinux
	// or file permissions) is named, so status never shows it as watched with 0 failures.
	webGlobs := m.webAccessLogGlobs()
	webLogs, webNotRead := splitWebLogsByAccess(webGlobs, discoverFromGlobs(webGlobs))
	m.recordWebSources(WebSources{Read: webLogs, NotRead: webNotRead})
	for _, nr := range webNotRead {
		log.Printf("[LOGINMON] webauth: NOT_MONITORED path=%s reason=%s (nftband cannot open it; HTTP login failures in it are not counted)", nr.Path, nr.Reason)
	}
	switch {
	case len(webLogs) > 0:
		log.Printf("[LOGINMON] webauth: state=OK resolved_by=discovery files=%d not_monitored=%d", len(webLogs), len(webNotRead))
		m.recordInputState("webauth", inputStateOK)
		for _, p := range webLogs {
			startWatcher("webauth", detector.SourceWebAccess, p)
		}
	case len(webNotRead) > 0:
		log.Printf("[LOGINMON] webauth: state=WARN_NO_LOGS resolved_by=discovery files=0 not_monitored=%d reason=web_logs_unreadable", len(webNotRead))
		m.recordInputStateReason("webauth", inputStateWarnNoLogs, "web_logs_unreadable")
	case m.webStackDetected():
		log.Printf("[LOGINMON] webauth: state=WARN_NO_LOGS resolved_by=discovery files=0 reason=web_stack_present_no_access_logs")
		m.recordInputStateReason("webauth", inputStateWarnNoLogs, "web_stack_present_no_access_logs")
	default:
		log.Printf("[LOGINMON] webauth: state=NO_LOGS resolved_by=discovery files=0 reason=no_web_stack")
		m.recordInputStateReason("webauth", inputStateNoLogs, "no_web_stack")
	}

	// === v1.186: Roundcube webmail userlogins.log (auth_failure: interactive webmail
	// login failures → ReasonRoundcubeAuthFail via RoundcubeDetector). DirectAdmin-only
	// coverage claim (Gate-0 captured the real client IP in the central
	// /var/log/roundcube/userlogins.log). cPanel (per-user log) + Plesk are DEFERRED and
	// not discovered. The root daemon (CAP_DAC_OVERRIDE) reads the central log directly —
	// Option A; the webapps log dir is drwx--x--- so a cap-scoped nftban-user collector
	// cannot traverse it. The detector's mandatory public-IP-only guard keeps a proxied /
	// non-default host that logs 127.0.0.1 a safe no-op. Health is journal-visible so an
	// enabled-but-starved Roundcube source (log_logins off) never looks healthy. ===
	rcLogs := m.discoverRoundcubeLogs()
	switch {
	case len(rcLogs) > 0:
		log.Printf("[LOGINMON] roundcube: state=OK resolved_by=discovery files=%d", len(rcLogs))
		m.recordInputState("roundcube", inputStateOK)
		for _, p := range rcLogs {
			startWatcher("roundcube", detector.SourceRoundcube, p)
		}
	case m.roundcubeDetected():
		log.Printf("[LOGINMON] roundcube: state=WARN_NO_LOGS resolved_by=discovery files=0 reason=roundcube_present_log_logins_off_or_no_userlogins")
		m.recordInputStateReason("roundcube", inputStateWarnNoLogs, "roundcube_present_log_logins_off_or_no_userlogins")
	default:
		log.Printf("[LOGINMON] roundcube: state=NO_LOGS resolved_by=discovery files=0 reason=no_roundcube")
		m.recordInputStateReason("roundcube", inputStateNoLogs, "no_roundcube")
	}

	// === v1.180: FTP daemon logs (auth_failure: pure-ftpd / vsftpd / proftpd
	// authentication failures → ReasonFTPAuthFail via the existing FTPDetector).
	// LoginMon is the sole owner + ban authority for FTP auth_failure. The root daemon
	// (CAP_DAC_OVERRIDE) reads directly — no collector/spool. Two source paths, by how
	// each daemon actually logs (verified against live fleet traffic):
	//   - pure-ftpd → syslog facility ftp (11), consumed by runJournalWatcher (its
	//     dedicated file is stats-only). No file watcher → no double-count.
	//   - vsftpd / proftpd → their own log files, consumed by FTP file watchers below.
	// Health is journal-visible (state=...) so an enabled-but-starved FTP source never
	// looks healthy. ===
	ftpFileLogs := m.discoverFTPLogs() // vsftpd/proftpd files only (pure-ftpd is journal)
	journalCovered := m.ftpJournalDaemonDetected()
	switch {
	case len(ftpFileLogs) > 0 || journalCovered:
		log.Printf("[LOGINMON] ftpauth: state=OK resolved_by=journal+files files=%d journal_ftp=%t",
			len(ftpFileLogs), journalCovered)
		m.recordInputState("ftpauth", inputStateOK)
		// v1.239: one source per daemon, so one daemon's client text never reaches the
		// other daemon's parser.
		for _, p := range discoverFromGlobs(m.ftpDaemonLogGlobs("vsftpd")) {
			startWatcher("ftp", detector.SourceVsftpdFile, p)
		}
		for _, p := range discoverFromGlobs(m.ftpDaemonLogGlobs("proftpd")) {
			startWatcher("ftp", detector.SourceProftpdFile, p)
		}
	case m.ftpFileDaemonDetected():
		log.Printf("[LOGINMON] ftpauth: state=WARN_NO_LOGS resolved_by=discovery files=0 reason=ftp_file_daemon_present_no_logs")
		m.recordInputStateReason("ftpauth", inputStateWarnNoLogs, "ftp_file_daemon_present_no_logs")
	default:
		log.Printf("[LOGINMON] ftpauth: state=NO_LOGS resolved_by=discovery files=0 reason=no_ftp_daemon")
		m.recordInputStateReason("ftpauth", inputStateNoLogs, "no_ftp_daemon")
	}
}

// input-state vocabulary (v1.182) — aligned with the BotScan (v1.177) + LoginMon
// web/ftp (v1.179/v1.180) health line states so CLI + daemon agree.
const (
	inputStateOK         = "OK"
	inputStateWarnNoLogs = "WARN_NO_LOGS"
	inputStateNoLogs     = "NO_LOGS"
	// v1.211 LOGINMON-JOURNAL-NO-RESPAWN: watcher-supervision states for a
	// detection source whose child watcher is being respawned. healthy=OK,
	// transient restart=WATCHER_DEGRADED, repeated-failure/dead=WATCHER_DOWN.
	inputStateWatcherDegraded = "WATCHER_DEGRADED"
	inputStateWatcherDown     = "WATCHER_DOWN"
)

// recordWebSources stores what LoginMon reads from web access logs (v1.240).
func (m *Module) recordWebSources(ws WebSources) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.webSources = &ws
}

// recordMailSource stores what LoginMon reads for one mail service (v1.239.1 D3).
func (m *Module) recordMailSource(service string, s MailSource) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.mailSources == nil {
		m.mailSources = make(map[string]MailSource)
	}
	m.mailSources[service] = s
}

// recordInputState stores the input-state of a detection source (v1.182
// HEALTH-NO-INPUT-AXIS). Surfaced via Status().Extra.InputSources so an
// enabled-but-starved source is observable. Safe for concurrent use.
func (m *Module) recordInputState(source, state string) {
	m.recordInputStateReason(source, state, "")
}

// recordInputStateReason stores the input-state together with its reason (v1.242 UPDATE-15).
// Both are written under one lock, so a reader never sees a new state with an old reason; an
// empty reason removes the previous one.
func (m *Module) recordInputStateReason(source, state, reason string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.setInputStateLocked(source, state, reason)
}

// setInputStateLocked is recordInputStateReason for a caller that holds mu.
func (m *Module) setInputStateLocked(source, state, reason string) {
	if reason == "" {
		delete(m.inputReasons, source)
	} else {
		if m.inputReasons == nil {
			m.inputReasons = make(map[string]string)
		}
		m.inputReasons[source] = reason
	}
	if m.inputSources == nil {
		m.inputSources = make(map[string]string)
	}
	m.inputSources[source] = state
}

// recordFileWatcherState stores the state of one file watcher in the input-state of its source
// (v1.242); an empty state means that it runs. A source has one watcher per log file: it shows the
// worst state of them and is OK again only when all of them run.
func (m *Module) recordFileWatcherState(service, path, state string) {
	source := service
	if service == "ftp" {
		source = "ftpauth"
	}
	m.mu.Lock()
	down := m.downWatchers[source]
	if state == "" {
		if down[path] == "" {
			m.mu.Unlock()
			return // it was not down
		}
		delete(down, path)
	} else {
		if down == nil {
			if m.downWatchers == nil {
				m.downWatchers = make(map[string]map[string]string)
			}
			down = make(map[string]string)
			m.downWatchers[source] = down
		}
		down[path] = state
	}
	worst := inputStateOK
	for _, s := range down {
		if worst != inputStateWatcherDown {
			worst = s
		}
	}
	reason := ""
	if worst != inputStateOK {
		reason = "watcher_respawn"
	}
	m.setInputStateLocked(source, worst, reason)
	m.mu.Unlock()
}

// inputStateSnapshot returns a copy of the captured input-states (v1.182).
func (m *Module) inputStateSnapshot() map[string]string {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if len(m.inputSources) == 0 {
		return nil
	}
	out := make(map[string]string, len(m.inputSources))
	for k, v := range m.inputSources {
		out[k] = v
	}
	return out
}

// stoppingWithinGrace waits for the first part of the backoff after a watcher child ended and
// reports whether the module was stopped in that time. v1.242 LOGINMON-WATCHER-DOWN-AT-NORMAL-STOP:
// at a normal 'systemctl stop' systemd ends the child at the same moment as the daemon, before the
// daemon cancels ctx, so every stop was reported as a dead watcher. A child that really died is
// reported after this wait; its respawn is not later than before.
func (m *Module) stoppingWithinGrace(ctx context.Context) bool {
	select {
	case <-ctx.Done():
		return true
	case <-time.After(m.watcherBackoffMin):
		return false
	}
}

// runFileWatcher SUPERVISES a tail -F watcher: it (re)spawns the child via
// runFileWatcherOnce and, if the child dies while ctx is still alive, respawns
// it with bounded exponential backoff. Without this, a killed tail child (OOM,
// abnormal stream end) would leave that log source DARK until daemon restart —
// a silent detection-availability hole (v1.176 LOGINMON-WATCHER-NO-RESPAWN).
// On ctx cancellation (clean shutdown) it returns without respawning.
func (m *Module) runFileWatcher(ctx context.Context, service string, src detector.Source, logPath string) {
	backoff := m.watcherBackoffMin
	shortFails := 0
	for attempt := 0; ; attempt++ {
		if ctx.Err() != nil {
			return
		}
		start := time.Now()
		healthyTimer := time.AfterFunc(m.watcherHealthyReset, func() {
			if ctx.Err() == nil {
				m.recordFileWatcherState(service, logPath, "")
			}
		})
		err := m.runFileWatcherOnce(ctx, service, src, logPath, attempt)
		healthyTimer.Stop()
		// Clean shutdown → do not respawn.
		if ctx.Err() != nil {
			return
		}
		// A run that lasted long enough is "healthy" → reset backoff.
		if time.Since(start) >= m.watcherHealthyReset {
			backoff = m.watcherBackoffMin
			shortFails = 0
		} else {
			shortFails++
		}
		if m.stoppingWithinGrace(ctx) {
			return
		}
		// The same two states as the journal watcher.
		state := inputStateWatcherDegraded
		if shortFails >= 3 {
			state = inputStateWatcherDown
		}
		m.recordFileWatcherState(service, logPath, state)
		m.status.RecordError(fmt.Errorf("file watcher %s exited (ran %s): %v — respawning in %s",
			service, time.Since(start).Round(time.Millisecond), err, backoff))
		m.bus.Publish(eventbus.NewEvent(eventbus.EventError, ModuleName).
			WithMessage(fmt.Sprintf("File watcher DOWN: %s (%s) — respawning in %s", service, logPath, backoff)))
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff - m.watcherBackoffMin): // the grace is part of the backoff
		}
		if backoff *= 2; backoff > m.watcherBackoffMax {
			backoff = m.watcherBackoffMax
		}
	}
}

// runFileWatcherOnce runs a single tail -F child and feeds its lines through the
// detector pipeline until the child dies or ctx is cancelled. Returns the reason
// the run ended (nil on clean ctx cancellation). The child cmd is registered in
// fileWatcherCmds for the duration of the run and unregistered on exit so the
// slice always reflects the currently-live watchers (no leak across respawns).
func (m *Module) runFileWatcherOnce(ctx context.Context, service string, src detector.Source, logPath string, attempt int) error {
	var cmd *exec.Cmd
	if m.newWatcherCmd != nil {
		cmd = m.newWatcherCmd(ctx, logPath)
	} else {
		cmd = procenv.CommandContext(ctx, "tail", "-F", "-n", "0", logPath)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return fmt.Errorf("pipe: %w", err)
	}
	defer stdout.Close()

	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start: %w", err)
	}
	m.registerWatcherCmd(cmd)
	defer m.unregisterWatcherCmd(cmd)

	verb := "started"
	if attempt > 0 {
		verb = "RESPAWNED"
	}
	m.bus.Publish(eventbus.NewEvent(eventbus.EventModuleStart, ModuleName).
		WithMessage(fmt.Sprintf("File watcher %s: %s (%s)", verb, service, logPath)))

	err = readLogLines(ctx, stdout, func(line []byte) { m.processLine(src, line) })
	endWatcherChild(cmd)
	if ctx.Err() != nil {
		return nil
	}
	if err != nil {
		return fmt.Errorf("read: %w", err)
	}
	return fmt.Errorf("log stream ended (child exited)")
}

// registerWatcherCmd / unregisterWatcherCmd keep m.fileWatcherCmds equal to the
// set of currently-live watcher children so Stop() can reap them and respawns
// don't leak stale *exec.Cmd entries.
func (m *Module) registerWatcherCmd(cmd *exec.Cmd) {
	m.mu.Lock()
	m.fileWatcherCmds = append(m.fileWatcherCmds, cmd)
	m.mu.Unlock()
}

func (m *Module) unregisterWatcherCmd(cmd *exec.Cmd) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for i, c := range m.fileWatcherCmds {
		if c == cmd {
			m.fileWatcherCmds = append(m.fileWatcherCmds[:i], m.fileWatcherCmds[i+1:]...)
			return
		}
	}
}

// LoginMon rejection counters on the existing nftban_errors_total{module="loginmon"} family
// (v1.239 owner decision 4: fixed error_type values, counted ONCE per rejected candidate
// authentication event; unrelated lines are never counted).
const (
	// errAmbiguousPeer: a recognised failure line without one unambiguous server-written peer.
	errAmbiguousPeer = "ambiguous_peer"
	// errUntaggedAuthLine: a failure phrase with no program tag or another program's tag.
	errUntaggedAuthLine = "untagged_auth_line"
	// errProvenanceUnconfirmed: the program tag selected a parser and the line parsed, but
	// journald's trusted fields do not attribute the entry to that service (PROPOSED NAME,
	// pending lead approval).
	errProvenanceUnconfirmed = "provenance_unconfirmed"
	// errLineTooLong: a log line above maxLogLine, skipped without parsing (v1.242).
	errLineTooLong = "line_too_long"
)

// processJournalEntry handles one `journalctl -o json` record: the program name selects the
// parser, and a verdict may act only when the trusted fields confirm the service.
func (m *Module) processJournalEntry(raw []byte) {
	start := time.Now()
	entry, line, ok := parseJournalEntry(raw)
	if !ok {
		// No program name (no SYSLOG_IDENTIFIER, no trusted _EXE): no parser can be selected
		// and nothing may score. The coverage loss is made visible: counted once as
		// untagged_auth_line when a detector recognises an auth line in the bare message;
		// unrelated entries are not counted.
		if msg, has := entry.message(); has {
			if r := m.registry.DetectFrom(detector.SourceJournal, msg); r.Matched || r.Reject != detector.RejectNone {
				metrics.RecordError(ModuleName, errUntaggedAuthLine)
			}
		}
		return
	}
	res := m.registry.DetectFrom(detector.SourceJournal, line)
	if res.Matched && !provenanceConfirmed(&entry, res.Verdict.Service) {
		metrics.RecordError(ModuleName, errProvenanceUnconfirmed)
		return
	}
	m.handleResult(res, start)
}

// processLine processes a single line from a source whose provenance is the file itself.
func (m *Module) processLine(src detector.Source, line []byte) {
	start := time.Now()
	m.handleResult(m.registry.DetectFrom(src, line), start)
}

// handleResult acts on a routed detection result. A rejected candidate is counted and
// never reaches the scorer (owner decision 1: skipped BEFORE it counts toward the threshold).
func (m *Module) handleResult(res detector.Result, startTime time.Time) {
	switch res.Reject {
	case detector.RejectAmbiguousPeer:
		metrics.RecordError(ModuleName, errAmbiguousPeer)
		return
	case detector.RejectUntagged:
		metrics.RecordError(ModuleName, errUntaggedAuthLine)
		return
	}
	if !res.Matched {
		return // No match - fast path
	}
	verdict := res.Verdict

	// v1.238: a confirmed successful login clears the IP's score (bounded; never lifts a
	// ban). It is not a detection: no event, no detection metric.
	if verdict.Success {
		if m.scorer.RecordSuccess(verdict) {
			log.Printf("[LOGINMON] success ip=%s service=%s: accumulated score cleared (an existing ban is not lifted)", verdict.IP, verdict.Service)
		}
		return
	}

	// v1.241 (owner GO 2026-12-23): an AlertOnly detection is observed and alerted but never
	// enforces. It is recorded in the statistics and published as a login_alert, then returns
	// before the scorer: no score, no ban, no escalation, no subnet aggregation, and no scorer
	// state that could influence another detector. Roundcube uses this (untrustworthy webmail
	// log attribution); the underlying attribution problem is tracked for permanent remediation.
	if verdict.AlertOnly {
		m.status.RecordEvent()
		metrics.RecordLoginmonDetection(detector.ReasonName[verdict.Reason], verdict.Service)
		metrics.RecordLoginmonDetectionLatency(time.Since(startTime).Seconds())
		m.bus.Publish(eventbus.NewEvent(eventbus.EventLoginAlert, ModuleName).
			WithIP(verdict.IP.String()).
			WithUser(verdict.User).
			WithMessage(fmt.Sprintf("%s authentication failure from %s: monitored, not banned (alert-only source)", verdict.Service, verdict.IP)).
			WithSeverity(eventbus.SeverityWarning).
			WithData("service", verdict.Service).
			WithData("reason", detector.ReasonName[verdict.Reason]).
			WithData("enforcement", "alert_only"))
		return
	}

	// v1.240 mail3 (owner option (b)): a Dovecot failure reaches this point only with
	// confirmed provenance (processJournalEntry checks journald's trusted fields; a file
	// source is Dovecot's own file). Here one failure is counted once when the scoring source
	// moves from the PAM line to Dovecot's own summary.
	if verdict.Service == "dovecot" {
		var switched bool
		verdict, switched = m.registry.DovecotCountOnce(verdict, time.Now())
		if switched {
			m.dovecotSummaryReceived(verdict)
		}
	}

	m.status.RecordEvent()

	// Record detection metrics
	reasonName := detector.ReasonName[verdict.Reason]
	metrics.RecordLoginmonDetection(reasonName, verdict.Service)
	metrics.SetLoginmonTrackedIPs(m.scorer.TrackedIPs())

	// Record detection latency
	metrics.RecordLoginmonDetectionLatency(time.Since(startTime).Seconds())

	// Record in scorer and check for ban threshold
	banAction := m.scorer.RecordVerdict(verdict)
	if banAction != nil {
		m.triggerBan(banAction)
	} else {
		// Publish detection event (not yet banned). v1.240: the message carries the points
		// this line added and the IP's score, so one failure counted once is visible in the
		// journal ("+0" = a detection that does not score, e.g. the Dovecot PAM line).
		score := int32(0)
		if st, ok := m.scorer.GetIPState(verdict.IP); ok {
			score = st.Score
		}
		m.bus.Publish(eventbus.NewEvent(eventbus.EventLoginFailed, ModuleName).
			WithIP(verdict.IP.String()).
			WithUser(verdict.User).
			WithMessage(fmt.Sprintf("Login failure: %s (+%d points, score %d)", detector.ReasonName[verdict.Reason], verdict.ScoreDelta, score)).
			WithSeverity(eventbus.SeverityWarning).
			WithData("service", verdict.Service).
			WithData("reason", detector.ReasonName[verdict.Reason]).
			WithData("score_delta", verdict.ScoreDelta))
	}
}

// LOGIN_ACTION_MODE values (conf.d/login/main.conf; read through loginmonConfigFiles).
const (
	ActionModeAlert = "alert" // detect and report; never ban
	ActionModeBan   = "ban"   // ban
	ActionModeBoth  = "both"  // ban (default); same as ban in nftband, which delivers no login alert itself
)

// actionModeBans reports whether LoginMon publishes the ban for a LOGIN_ACTION_MODE value. Only
// "ban" and "both" ban (unset = DefaultConfig's "both"). "alert" and any invalid value (empty, a
// typo, another case) are alert-only (owner 2026-12-20: invalid = information, not a ban).
func actionModeBans(mode string) bool {
	return mode == ActionModeBan || mode == ActionModeBoth
}

// triggerBan initiates a ban based on scorer decision.
//
// v1.113: when action.IsSubnet is true, the ban target is action.Prefix
// (e.g., 203.0.113.0/24) rather than action.IP. The triggering IP stays in
// action.IP for audit-log attribution; downstream ban executor accepts CIDR
// strings via the canonical .WithIP() field per same path as manual
// `nftban ban <CIDR>`.
func (m *Module) triggerBan(action *detector.BanAction) {
	// v1.229.11 DEFENCE IN DEPTH. Start() is the primary gate; this is the last
	// point before an ENFORCEMENT action leaves the module. A disabled module must
	// not ban even if some path reached here — an in-flight detection after a
	// config reload flipped Enabled to false, a future caller, or a test harness.
	//
	//   THE GATE THAT MATTERS MOST IS THE ONE CLOSEST TO THE EFFECT.
	//
	// This is NOT a substitute for the Start() gate: a module that should not run
	// must not run, not merely decline to act.
	if !m.config.Enabled {
		return
	}

	// Determine severity based on duration
	severity := eventbus.SeverityCritical
	banType := "temporary"
	if action.Duration == 0 {
		banType = "permanent"
	}

	// Determine IP family — for subnet bans use the prefix's family.
	family := "ipv4"
	switch {
	case action.IsSubnet:
		if action.Prefix.Addr().Is6() && !action.Prefix.Addr().Is4In6() {
			family = "ipv6"
		}
	default:
		if !action.IP.Is4() {
			family = "ipv6"
		}
	}

	// Choose the ban target string. For subnet bans this is the CIDR; for
	// per-IP bans this is the IP address. Audit-log attribution always uses
	// action.IP (the triggering IP).
	target := action.IP.String()
	if action.IsSubnet {
		target = action.Prefix.String()
	}

	// v1.241 (owner GO 2026-12-20): LOGIN_ACTION_MODE=alert is monitor-only. The ban decision
	// is reported as a login_alert event (journal "[EVENT] login_alert" through the daemon's
	// SubscribeAll logger) and no EventBan is published, so nothing is banned, persisted,
	// escalated or counted as a ban. Before v1.241 nftband never read the key and banned.
	if !actionModeBans(m.config.ActionMode) {
		why := "LOGIN_ACTION_MODE=alert"
		if m.config.ActionMode != ActionModeAlert {
			why = fmt.Sprintf("LOGIN_ACTION_MODE=%q is invalid, alert-only", m.config.ActionMode)
		}
		m.bus.Publish(eventbus.NewEvent(eventbus.EventLoginAlert, ModuleName).
			WithIP(target).
			WithSeverity(eventbus.SeverityWarning).
			WithMessage(fmt.Sprintf("Would ban %s: score=%d reason=%s (%s, not banned)", target, action.Score, action.Reason, why)).
			WithData("service", action.Service).
			WithData("reason", action.Reason).
			WithData("score", action.Score).
			WithData("action_mode", ActionModeAlert))
		return
	}

	// Record ban metrics
	metrics.RecordLoginmonBan(family, action.Reason)
	metrics.RecordLoginmonScoreAtBan(float64(action.Score))
	// v1.239 (BUG-METRICS-LOGINMON-BANS-TOTAL-COUNTED-TWICE): nftban_bans_total is NOT
	// incremented here. The daemon's EventBan consumer counts it once, after the ban
	// is applied (cmd/nftband/daemon_init.go), the same place every module source is
	// counted; the IPC handler counts manual bans the same way. Counting here too gave
	// +2 per LoginMon ban.

	// Build event with extra fields when this is a subnet ban so downstream
	// readers (audit logs, portal) can distinguish.
	ev := eventbus.NewEvent(eventbus.EventBan, ModuleName).
		WithIP(target).
		WithSeverity(severity).
		WithData("service", action.Service).
		WithData("reason", action.Reason).
		WithData("score", action.Score).
		WithData("duration", action.Duration.String()).
		WithData("ban_type", banType).
		WithData("is_new", action.IsNew)

	if action.IsSubnet {
		ev = ev.
			WithMessage(fmt.Sprintf("Banning subnet %s (triggered by %s): unique_ips=%d reason=%s", action.Prefix, action.IP, action.Score, action.Reason)).
			WithData("is_subnet", true).
			WithData("subnet_prefix", action.Prefix.String()).
			WithData("trigger_ip", action.IP.String())
	} else {
		ev = ev.WithMessage(fmt.Sprintf("Banning %s: score=%d reason=%s", action.IP, action.Score, action.Reason))
	}

	m.bus.Publish(ev)
}

// handleExternalLoginEvent handles login events from other sources
func (m *Module) handleExternalLoginEvent(e eventbus.Event) {
	// External events are already processed, just log them
	m.status.RecordEvent()
}

// runScoreDecay periodically decays IP scores
func (m *Module) runScoreDecay(ctx context.Context) {
	ticker := time.NewTicker(constants.LoginmonScoreDecayInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			m.scorer.DecayScores()
		}
	}
}

// runCleanup periodically cleans up old IP entries. v1.240: the same goroutine re-runs the
// mail source scan (scanMailSources) every mailRescanInterval, so a mail service started or
// reconfigured after nftband gets its running state, its source and (for a dedicated file)
// its watcher without a daemon restart (design row 9; no new goroutine).
func (m *Module) runCleanup(ctx context.Context) {
	ticker := time.NewTicker(constants.LoginmonCleanupInterval)
	defer ticker.Stop()
	mailTicker := time.NewTicker(mailRescanInterval)
	defer mailTicker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			_ = m.scorer.Cleanup() // Periodically clean stale IP entries
		case <-mailTicker.C:
			m.quietResolve = true
			m.scanMailSources(ctx)
		}
	}
}

// Descriptor returns the module descriptor
func Descriptor() module.Descriptor {
	configDir, _, _, _ := getLoginmonPaths()
	return module.Descriptor{
		Name:        ModuleName,
		Version:     ModuleVersion,
		Description: "Login Monitor (High-Performance Signal-Based Detection)",
		Optional:    false,
		ConfigFile:  filepath.Join(configDir, "main.conf"),
	}
}
