// =============================================================================
// NFTBan v1.0 - Port Scan Detection Module (Go Wrapper)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="module"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Go module wrapper for portscan detection with event bus integration"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/conf.d/portscan/main.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package portscan

import (
	"context"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/itcmsgr/nftban/internal/constants"
	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/module"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/procenv"
	"github.com/itcmsgr/nftban/internal/util"
)

const (
	ModuleName    = "portscan"
	ModuleVersion = "1.0.0"

	// Check interval
	DefaultCheckInterval = constants.PortscanCheckInterval
)

// getPortscanScript returns the portscan script path from central config
// NO FALLBACK - path must come from /etc/nftban/nftban.conf
func getPortscanScript() string {
	cfg := nftbanconf.MustLoad()
	path := filepath.Join(cfg.LibDir, "core", "nftban_portscan.sh")
	// v1.33.0: Validate path exists and is under LibDir (P1-4)
	if !strings.HasPrefix(path, cfg.LibDir) {
		log.Printf("[portscan] suspicious script path: %s", path)
		return ""
	}
	return path
}

// portscanConfig holds module configuration loaded from config files
type portscanConfig struct {
	// From main.conf
	Enabled bool
	Mode    string // auto, classic, suricata, hybrid

	// Ban thresholds (from classic.conf or suricata.conf)
	BanThreshold int           // Number of detections before ban
	BanDuration  time.Duration // Default ban duration
	TrackWindow  time.Duration // Time window to track events
}

// ipTracker tracks portscan events per IP
type ipTracker struct {
	count     int
	firstSeen time.Time
	lastSeen  time.Time
}

// Module implements the portscan detection module
type Module struct {
	bus           *eventbus.Bus
	status        module.Status
	mu            sync.RWMutex
	cancel        context.CancelFunc
	checkInterval time.Duration

	// Configuration from files
	config portscanConfig

	// Runtime state
	mode          string // classic, suricata, hybrid, auto
	enabled       bool
	suricataAvail bool
	// v1.229.7 PR-4B: which mode config was actually loaded, and why.
	// Empty source means NONE was loaded (inactive or unknown).
	modeConfigSource string
	modeConfigBasis  string
	scansDetected    int64

	// IP tracking for ban decisions
	ipTrackers map[string]*ipTracker
	bannedIPs  map[string]time.Time // Track recently banned to avoid duplicates
}

// New creates a new portscan detection module
func New() *Module {
	m := &Module{
		status:        module.NewStatus(ModuleName),
		checkInterval: DefaultCheckInterval,
		mode:          "auto",
		enabled:       true,
		config: portscanConfig{
			Enabled:      true,
			Mode:         "auto",
			BanThreshold: 3,                             // Default: 3 detections
			BanDuration:  constants.PortscanBanDuration, // Default: 30 min ban
			TrackWindow:  constants.PortscanTrackWindow, // Default: 5 min window
		},
	}
	// Load config from files (will override defaults)
	m.loadConfig()
	return m
}

// loadConfig loads configuration from config files with .local overrides
func (m *Module) loadConfig() {
	cfg := nftbanconf.MustLoad()
	configDir := filepath.Join(cfg.ConfigDir, "conf.d", "portscan")

	// 1. Load main.conf
	mainPath := filepath.Join(configDir, "main.conf")
	if data, err := os.ReadFile(mainPath); err == nil {
		m.parseMainConfig(string(data))
	}

	// 2. Load main.conf.local overrides
	localMainPath := filepath.Join(configDir, "main.conf.local")
	if data, err := os.ReadFile(localMainPath); err == nil {
		m.parseMainConfig(string(data))
	}

	// 2b. Load central override (nftban.conf.local — highest priority)
	centralLocal := filepath.Join(cfg.ConfigDir, "nftban.conf.local")
	if data, err := os.ReadFile(centralLocal); err == nil {
		m.parseMainConfig(string(data))
	}

	// 3-5. Mode-specific configuration.
	//
	// ⛔ v1.229.7 PR-4B. This used to choose classic.conf vs suricata.conf with
	// `m.config.Mode == "auto" && m.suricataAvail` -- a SECOND, independent
	// resolution of `auto`, and one whose input did not exist yet: loadConfig()
	// runs from New(), while m.suricataAvail is first assigned in detectMode()
	// from Init(). Its Go zero value therefore made MODE=auto select classic.conf
	// DETERMINISTICALLY, and loadConfig() never re-ran to correct it. Because
	// PORTSCAN_CLASSIC_* and PORTSCAN_SURICATA_* keys populate the SAME struct
	// fields, an auto->suricata host ran on classic values.
	//
	//   THE DAEMON MUST NOT CHOOSE A MODE CONFIG FILE BY RE-RESOLVING AUTO.
	//
	// The plan is the only authority. It is published by the shell reconcile root,
	// which Start() invokes -- so at New() there is usually no plan yet and the
	// honest answer is UNKNOWN. loadModeConfig is therefore called again from
	// Start() once the plan exists. Nothing here probes availability.
	m.loadModeConfig(cfg.ConfigDir, nftbanconf.PlanRecordDir, configDir)

	m.enabled = m.config.Enabled
	m.mode = m.config.Mode
}

// loadModeConfig loads the mode-specific configuration for the EFFECTIVE mode,
// as reported by the shared plan reader. It resolves nothing.
//
//	effective_mode=classic   -> classic.conf
//	effective_mode=suricata  -> suricata.conf
//	effective_mode=inactive  -> no higher-tier mode config required
//	effective_mode=unknown   -> load NEITHER
//
// ⛔ For unknown it must not guess classic, must not probe Suricata, and must not
// silently choose either file. Loading neither leaves the New() defaults in
// place and is reported, so the daemon still starts far enough to surface the
// contract problem rather than running on another mode's values.
func (m *Module) loadModeConfig(rootConfigDir, runDir, moduleConfigDir string) {
	effective, basis := nftbanconf.ReadEffectiveMode("portscan", rootConfigDir, runDir)
	m.modeConfigSource = ""
	m.modeConfigBasis = basis

	var modeConfigFile string
	switch effective {
	case "classic":
		modeConfigFile = "classic.conf"
	case "suricata":
		modeConfigFile = "suricata.conf"
	case "inactive":
		return // no higher-tier mode config to load
	default: // unknown
		log.Printf("[portscan] effective mode UNKNOWN (%s) -- loading NO mode-specific config; "+
			"mode-specific values remain at defaults until a plan is published", basis)
		return
	}

	for _, p := range []string{
		filepath.Join(moduleConfigDir, modeConfigFile),
		filepath.Join(moduleConfigDir, modeConfigFile+".local"),
	} {
		if data, err := os.ReadFile(filepath.Clean(p)); err == nil { // #nosec G304 -- composed from trusted config dirs and a closed filename set
			m.parseModeConfig(string(data))
		}
	}
	m.modeConfigSource = modeConfigFile
}

// parseMainConfig parses main.conf settings
func (m *Module) parseMainConfig(content string) {
	for _, line := range strings.Split(content, "\n") {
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
		case "PORTSCAN_ENABLED":
			// v1.238 D1/D2: same truth table as the shell module gate (was "true" only).
			m.config.Enabled, _ = util.ModuleSwitchValue(value)
		case "PORTSCAN_MODE":
			m.config.Mode = value
		}
	}
}

// parseModeConfig parses classic.conf or suricata.conf settings
func (m *Module) parseModeConfig(content string) {
	for _, line := range strings.Split(content, "\n") {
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
		// Classic mode thresholds
		case "PORTSCAN_CLASSIC_MIN_PORTS":
			if v, err := strconv.Atoi(value); err == nil {
				m.config.BanThreshold = v
			}
		case "PORTSCAN_CLASSIC_TIME_WINDOW":
			if v, err := strconv.Atoi(value); err == nil {
				m.config.TrackWindow = time.Duration(v) * time.Second
			}
		case "PORTSCAN_CLASSIC_BAN_DEFAULT":
			if v, err := strconv.Atoi(value); err == nil {
				m.config.BanDuration = time.Duration(v) * time.Second
			}
		// Suricata mode thresholds
		case "PORTSCAN_SURICATA_BAN_DURATION_SHORT":
			if v, err := strconv.Atoi(value); err == nil {
				m.config.BanDuration = time.Duration(v) * time.Second
			}
		}
	}
}

// Name returns the module identifier
func (m *Module) Name() string {
	return ModuleName
}

// Init initializes the module with the event bus
func (m *Module) Init(bus *eventbus.Bus) error {
	m.bus = bus

	// Subscribe to relevant events
	bus.Subscribe(eventbus.EventPortscan, m.handlePortscanEvent)

	// Detect current mode
	m.detectMode()

	m.status.Enabled = m.enabled
	return nil
}

// Start begins the module's background work
func (m *Module) Start(ctx context.Context) error {
	// v1.229.7 PR-2 (C-0): consume durable intent, do not override it.
	// Before this, Start() called enable() with no gate, so every daemon start
	// rebuilt the module layer regardless of PORTSCAN_ENABLED -- RUNTIME_WITNESSED on
	// lab4 2026-08-21: 0 -> 10 module chains with config false on both modules.
	// Mirrors internal/botguard/guard.go, which has always gated correctly.
	if !m.config.Enabled {
		log.Printf("[portscan] Module disabled in config -- not applying runtime state")
		return nil
	}
	ctx, m.cancel = context.WithCancel(ctx)

	m.mu.Lock()
	m.status.MarkRunning()
	m.mu.Unlock()

	// Enable portscan detection
	if err := m.enable(); err != nil {
		m.status.RecordError(err)
	}

	// ⛔ v1.229.7 PR-4B: the plan exists NOW. m.enable() invokes the shell
	// reconcile root, which resolves once and publishes the record; before this
	// point loadConfig() had no authoritative effective mode and therefore loaded
	// NO mode-specific config. Re-read it here so the module runs on its own
	// mode's values instead of the New() defaults.
	//   OBTAIN THE PLAN -> SELECT MODE CONFIG -> INITIALISE MODE RUNTIME
	// This is a READ of the published plan, never a resolution: the daemon does
	// not become another authority while fixing the ordering.
	{
		cfg := nftbanconf.MustLoad()
		m.loadModeConfig(cfg.ConfigDir, nftbanconf.PlanRecordDir, filepath.Join(cfg.ConfigDir, "conf.d", "portscan"))
		if m.modeConfigSource == "" {
			log.Printf("[portscan] no mode-specific config loaded after reconcile (%s)", m.modeConfigBasis)
		}
	}

	// Start periodic detection goroutine
	go m.runDetectionCycle(ctx)

	// Publish module start event
	m.bus.Publish(eventbus.NewEvent(eventbus.EventModuleStart, ModuleName).
		WithMessage("Portscan detection module started").
		WithData("mode", m.mode))

	return nil
}

// Stop gracefully shuts down the module
func (m *Module) Stop() error {
	// v1.229.7 PR-2 (C-7): a service stop must not turn a module off durably.
	// SERVICE RESTART MUST NOT CHANGE MODULE CONFIGURATION.
	if !m.config.Enabled {
		return nil
	}
	if m.cancel != nil {
		m.cancel()
	}

	// ⛔ v1.235.1 — STOP() != DISABLE(), the rule DDoS adopted in v1.233.1.
	// This used to call m.disable(), which ran the SAME nftban_portscan_reconcile as
	// enable(): every graceful daemon stop with PORTSCAN_ENABLED=true RE-APPLIED the
	// classic rules over IPC to this very daemon. gracefulShutdown has already closed
	// the IPC listener when modules stop, so the request reached only the socket
	// backlog, socat returned an empty response after its 0.5 s close timeout, and
	// every stop/restart logged "Failed to apply fragment via IPC" / "Classic enable
	// FAILED" (witnessed lab4 + lab2 during the v1.235.1 upgrade, and on every
	// `systemctl restart nftband`). All portscan writes go through IPC, so the kernel
	// was not changed; the failure was noise that looked like a defect.
	//
	// Stop() stops userspace only. Kernel rules stay at the last converged state
	// while the daemon is offline; changing intent (and its teardown) belongs to
	// the operator path (nftban_portscan_disable -> nftban_portscan_reconcile), and
	// the next Start() re-converges from the persisted intent.

	m.mu.Lock()
	m.status.MarkStopped()
	m.mu.Unlock()

	// Publish module stop event
	m.bus.Publish(eventbus.NewEvent(eventbus.EventModuleStop, ModuleName).
		WithMessage("Portscan detection module stopped"))

	return nil
}

// PortscanStatusExtra is the typed status payload for the Portscan
// module's Status().Extra field. Field names map to legacy
// map[string]any keys via JSON tags byte-for-byte; R-12 introduces
// type-safety without an API change.
type PortscanStatusExtra struct {
	Mode              string `json:"mode"`
	SuricataAvailable bool   `json:"suricata_available"`
	ScansDetected     int64  `json:"scans_detected"`
}

// ToExtraInfo serializes the typed struct into the module.ExtraInfo
// map[string]any contract expected by module.Status.Extra.
func (e PortscanStatusExtra) ToExtraInfo() module.ExtraInfo {
	return module.ExtraInfo{
		"mode":               e.Mode,
		"suricata_available": e.SuricataAvailable,
		"scans_detected":     e.ScansDetected,
	}
}

// Status returns the current module status
func (m *Module) Status() module.Status {
	m.mu.RLock()
	defer m.mu.RUnlock()

	m.status.UpdateUptime()
	extra := PortscanStatusExtra{
		Mode:              m.mode,
		SuricataAvailable: m.suricataAvail,
		ScansDetected:     m.scansDetected,
	}
	m.status.Extra = extra.ToExtraInfo()

	return m.status
}

// detectMode detects the current portscan detection mode
func (m *Module) detectMode() {
	scriptPath := getPortscanScript()
	// Source the script and get mode (VULN-20: quote path via $1)
	out, err := procenv.Command("bash", "-c",
		"source \"$1\" 2>/dev/null && nftban_portscan_load_config && _nftban_portscan_detect_mode", "_", scriptPath).Output()
	if err != nil {
		m.mode = "classic" // Default fallback
		return
	}
	m.mode = strings.TrimSpace(string(out))

	// Check Suricata availability
	out, _ = procenv.Command("bash", "-c",
		"source \"$1\" 2>/dev/null && _nftban_portscan_suricata_is_available && echo yes || echo no", "_", scriptPath).Output()
	m.suricataAvail = strings.TrimSpace(string(out)) == "yes"
}

// enable enables portscan detection
func (m *Module) enable() error {
	cmd := procenv.Command("bash", "-c", "source \"$1\" && nftban_portscan_reconcile", "_", getPortscanScript())
	return cmd.Run()
}

// runDetectionCycle runs periodic detection cycles
func (m *Module) runDetectionCycle(ctx context.Context) {
	ticker := time.NewTicker(m.checkInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			m.runCycle()
		}
	}
}

// runCycle runs a single detection cycle
func (m *Module) runCycle() {
	// Run the bash detection script
	cmd := procenv.Command("bash", "-c", "source \"$1\" && nftban_portscan_run", "_", getPortscanScript())
	err := cmd.Run()

	m.mu.Lock()
	defer m.mu.Unlock()

	m.status.RecordEvent()
	if err != nil {
		m.status.RecordError(err)
	} else {
		m.status.ClearError()
	}
}

// handlePortscanEvent handles portscan events from other sources
func (m *Module) handlePortscanEvent(e eventbus.Event) {
	if e.IP == "" {
		return
	}

	m.mu.Lock()
	m.scansDetected++
	m.status.RecordEvent()

	// Track IP for ban threshold
	if m.ipTrackers == nil {
		m.ipTrackers = make(map[string]*ipTracker)
	}
	if m.bannedIPs == nil {
		m.bannedIPs = make(map[string]time.Time)
	}

	// Skip if recently banned
	if bannedAt, exists := m.bannedIPs[e.IP]; exists {
		if time.Since(bannedAt) < m.config.BanDuration {
			m.mu.Unlock()
			return
		}
		delete(m.bannedIPs, e.IP)
	}

	// Track this IP
	tracker, exists := m.ipTrackers[e.IP]
	if !exists || time.Since(tracker.firstSeen) > m.config.TrackWindow {
		tracker = &ipTracker{
			count:     0,
			firstSeen: time.Now(),
		}
		m.ipTrackers[e.IP] = tracker
	}
	tracker.count++
	tracker.lastSeen = time.Now()

	shouldBan := tracker.count >= m.config.BanThreshold
	scanCount := tracker.count
	banDuration := m.config.BanDuration
	if shouldBan {
		m.bannedIPs[e.IP] = time.Now()
	}
	m.mu.Unlock()

	// Trigger ban if threshold exceeded
	if shouldBan && m.bus != nil {
		m.bus.Publish(eventbus.NewEvent(eventbus.EventBan, ModuleName).
			WithIP(e.IP).
			WithMessage("Banning "+e.IP+": portscan threshold exceeded").
			WithSeverity(eventbus.SeverityCritical).
			WithData("duration", banDuration.String()).
			WithData("reason", "portscan_detection").
			WithData("scan_count", scanCount))
	}
}

// Descriptor returns the module descriptor
// NO FALLBACK - path must come from /etc/nftban/nftban.conf
func Descriptor() module.Descriptor {
	cfg := nftbanconf.MustLoad()
	return module.Descriptor{
		Name:        ModuleName,
		Version:     ModuleVersion,
		Description: "Port Scan Detection (Dual-Mode: Classic/Suricata/Hybrid)",
		Optional:    false,
		ConfigFile:  cfg.ConfigDir + "/conf.d/portscan/main.conf",
	}
}
