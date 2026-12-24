// =============================================================================
// NFTBan v1.0 - nftband Daemon
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftband"
// meta:type="cmd"
// meta:version="1.41.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Single daemon that runs all nftban modules with HTTP API and Unix socket"
//
// meta:inventory.files="/usr/lib/nftban/bin/nftband"
// meta:inventory.binaries="nftband"
// meta:inventory.env_vars="NFTBAN_CONFIG_DIR, NFTBAN_LOG_DIR"
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units="nftband.service, nftband.socket"
// meta:inventory.network="9580/tcp (HTTP API), /run/nftban/nftband.sock (Unix)"
// meta:inventory.privileges="root"
//
// Architecture:
// - Runs all modules as goroutines
// - Provides event bus for inter-module communication
// - Serves HTTP API for GUI and external access
// - Serves Unix socket for fast CLI communication
// - Handles graceful shutdown with SIGTERM/SIGINT
//
// Usage:
//   nftband              # Run daemon
//   nftband --version    # Show version
//   nftband --help       # Show help
//
// =============================================================================

package main

import (
	"context"
	"net"
	"net/http"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/module"
	"github.com/itcmsgr/nftban/internal/nftbackend"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/opqueue"
	"github.com/itcmsgr/nftban/internal/stats"
	"github.com/itcmsgr/nftban/internal/watchdog"
	"github.com/itcmsgr/nftban/pkg/version"
)

const (
	// HTTP API default (can be overridden via NFTBAN_API_ADDR config)
	// v1.52.0: Changed from 8080 to 9580 — 8080 conflicts with Apache/DA/cPanel/nginx
	DefaultHTTPAddr = "127.0.0.1:9580"

	// Profiling (pprof) - localhost only for security
	PprofAddr = "127.0.0.1:6060"

	// MaxConcurrentIPCConns limits simultaneous IPC socket connections
	MaxConcurrentIPCConns = 100
)

// validNFTBanTable checks table belongs to nftban
func validNFTBanTable(table string) bool {
	return table == "ip nftban" || table == "ip6 nftban"
}

// validNFTBanSet checks set is a known nftban set
var knownNFTBanSets = map[string]bool{
	"blacklist_ipv4": true, "blacklist_ipv6": true,
	"whitelist_ipv4": true, "whitelist_ipv6": true,
	"persistent_offenders_ipv4": true, "persistent_offenders_ipv6": true,
	"bogon_ipv4": true, "bogon_ipv6": true,
	"geoban_ipv4": true, "geoban_ipv6": true,
	"tcp_ports_in": true, "tcp_ports_out": true,
	"udp_ports_in": true, "udp_ports_out": true,
	// v1.145 PR-B2: ssh_ports is the set-driven SSH brute-force rate-limit set
	// (`tcp dport @ssh_ports ct count`). It MUST be daemon-writable so the
	// runtime union reconciliation (maintenance/health) can keep every detected
	// SSH listener port in BOTH tcp_ports_in AND ssh_ports. Without it the IPC
	// rejected ssh_ports ("invalid set") and multi-port hosts left extra SSH
	// ports out of the rate-limit set (and the runtime could not self-heal).
	"ssh_ports": true,
	// HTTP Bot Guard sets (v1.20.0)
	"http_bot_suspect": true, "http_bot_suspect6": true,
	"http_bot_allow": true, "http_bot_allow6": true,
	"http_bot_ban": true, "http_bot_ban6": true,
	"http_bot_grey": true, "http_bot_grey6": true,
	"http_bot_emergency": true, "http_bot_emergency6": true,
	"http_bot_pending": true, "http_bot_pending6": true,
	// BotScan HTTP campaign prefixes: flush on disable, delete_element for one prefix
	"campaign_prefix_ipv4": true,
	// Per-IP port access sets (v1.43.0 — BUG-008 fix: flush was silently failing)
	"port_allow_tcp_ipv4": true, "port_allow_tcp_ipv6": true,
	"port_allow_udp_ipv4": true, "port_allow_udp_ipv6": true,
	// v1.236: the DDoS (Suricata) block set. Without it flush_set refused it ("invalid set"),
	// so `nftban ddos` teardown / switch to classic and `nftban flush ddos` never flushed it.
	// Element adds stay under the never-ban guard (nftbackend.IsEnforcementSet).
	"ddos_blocked": true,
	// v1.240 (BUG-DDOS-PENALTY-SCAN-READS-NONEXISTENT-METER-NEVER-PENALISES): the DDoS
	// penalty ladder sets. The penalty scan promotes a source through add_element
	// (core/nftban_ddos_classic.sh); without these names the daemon refused every
	// promotion ("invalid set"). Adds stay under the never-ban guard (IsEnforcementSet).
	"ddos_limit_10s": true, "ddos_limit_10s6": true,
	"ddos_limit_5m": true, "ddos_limit_5m6": true,
	"ddos_drop_5m": true, "ddos_drop_5m6": true,
	"ddos_ban_1h": true, "ddos_ban_1h6": true,
}

func validNFTBanSet(set string) bool {
	return knownNFTBanSets[set]
}

// validFlushSet: the sets flush_set accepts. The two manual ban sets can be flushed but not written
// by raw add_element / delete_element / replace_set: single bans go through ban and unban. Without
// them `nftban flush blacklist` and `flush all` left every manual and BotScan ban in force.
func validFlushSet(set string) bool {
	return validNFTBanSet(set) || set == "blacklist_manual_ipv4" || set == "blacklist_manual_ipv6"
}

// getAPIAddr returns the HTTP API address from config or default
func getAPIAddr() string {
	cfg := nftbanconf.MustLoad()
	if cfg.APIAddr != "" {
		return cfg.APIAddr
	}
	return DefaultHTTPAddr
}

// Build-time variables (injected by -ldflags) — PR v1.100.4 H1.1:
// the canonical names live in pkg/version. Aliases are kept here for
// backwards-compatibility with tests that reference cmd-local symbols
// during the transition; they re-export the centralized values so the
// build-time injection path stays single-sourced.
var (
	GitCommit = version.GitCommit
	BuildDate = version.BuildDate
)

// Runtime flags
var profileEnabled = false

// banMutex protects concurrent ban operations during escalation
// to prevent race conditions when multiple goroutines attempt
// to escalate and ban the same IP simultaneously
var banMutex sync.Mutex

// syncMutex protects concurrent sync operations to prevent
// race conditions when multiple sync requests are issued simultaneously.
// v1.236: runSync holds it for the whole run; requests reach runSync only through
// the sync coordinator (daemon_sync_coord.go), which runs one sync at a time.
var syncMutex sync.Mutex

// getDaemonPaths returns paths from central config
// NO FALLBACK - paths must come from /etc/nftban/nftban.conf
func getDaemonPaths() (runDir, configDir, dataDir, logDir string) {
	cfg := nftbanconf.MustLoad()
	return cfg.RunDir, cfg.ConfigDir, cfg.DataDir, cfg.LogDir
}

// getSocketPath returns socket path from central config
func getSocketPath() string {
	runDir, _, _, _ := getDaemonPaths()
	return runDir + "/nftband.sock"
}

// reloadOutcome is the explicit result of a configuration reload.
//
// v1.229.2 TRACK B — reloadConfig refreshes the singleton configuration view and
// nothing else: it references no module, listener, timer or the registry. The
// previous code reported "Config reloaded successfully", which reads as "the
// running daemon now reflects the new configuration". A lab witness disproved
// that: after changing NFTBAN_API_ADDR and reloading, the listener stayed on the
// old port, and only a restart moved it.
//
// The accepted state is deliberately NOT named "applied" — whether a given change
// took effect is per-key runtime state this repository cannot currently establish,
// so the daemon reports what it does know instead of manufacturing that claim.
type reloadOutcome uint8

const (
	// reloadFailed means the configuration could not be reloaded.
	reloadFailed reloadOutcome = iota
	// reloadNoChange means the config source hash was unchanged; nothing was reparsed.
	reloadNoChange
	// reloadAccepted means the configuration source was reloaded and the singleton
	// view updated. Running components may retain previously materialized values
	// until restart.
	reloadAccepted
)

func (o reloadOutcome) String() string {
	switch o {
	case reloadNoChange:
		return "RELOAD_NO_CHANGE"
	case reloadAccepted:
		return "RELOAD_ACCEPTED"
	default:
		return "RELOAD_FAILED"
	}
}

// runtimeReconfigurationState is the single structurally-true statement the daemon
// can make about reload: it never reconfigures running components. It holds for the
// whole process lifetime and depends on no per-key classification.
const runtimeReconfigurationState = "not_performed"

// configReloadMode is the capability reported by status.
const configReloadMode = "singleton_only"

// daemonPidFile is the daemon's PID file.
// v1.241 FS-NOFOLLOW (D13 B, owner GO 2026-12-22): root writes it and root acts on it
// (health fix, memory restart, watchdog), so it lives in the root-owned /run/nftban-writers
// (2710 root:nftban, tmpfiles; build/fhs-spec.yaml), not in /run/nftban, which the nftban
// service account owns and where that account could replace it. The nftban group reads it
// by name (0640, group nftban from the setgid directory).
const daemonPidFile = "/run/nftban-writers/nftband.pid"

// getPidFile returns the daemon PID file path.
func getPidFile() string {
	return daemonPidFile
}

// getIPCSocketTimeout returns IPC socket timeout from NFTBAN_TIMEOUT_IPC_SOCKET
// Default: 300 seconds (5 minutes)
func getIPCSocketTimeout() time.Duration {
	val := os.Getenv("NFTBAN_TIMEOUT_IPC_SOCKET")
	if val == "" {
		return 300 * time.Second
	}
	secs, err := strconv.Atoi(val)
	if err != nil || secs <= 0 {
		return 300 * time.Second
	}
	return time.Duration(secs) * time.Second
}

// getAutoSyncDelay returns auto-sync startup delay from NFTBAN_AUTO_SYNC_DELAY
// Default: 60 seconds
func getAutoSyncDelay() time.Duration {
	val := os.Getenv("NFTBAN_AUTO_SYNC_DELAY")
	if val == "" {
		return 60 * time.Second
	}
	secs, err := strconv.Atoi(val)
	if err != nil || secs < 0 {
		return 60 * time.Second
	}
	return time.Duration(secs) * time.Second
}

// Daemon holds the main daemon state
type Daemon struct {
	bus       *eventbus.Bus
	registry  *module.Registry
	backend   *nftbackend.Backend       // AUTHORITATIVE nft writer
	stats     *stats.Collector          // Runtime stats collector
	watchdog  *watchdog.Watchdog        // Dynamic watchdog
	wdMetrics *watchdog.MetricsExporter // Watchdog metrics exporter
	ctx       context.Context
	cancel    context.CancelFunc
	socketLn  net.Listener
	httpSrv   *http.Server
	httpState httpLifecycleState // v1.229.2 TRACK A — see httpLifecycleState
	configDir string             // Config directory for whitelist loading

	// v1.13.0: Async IPC operation queue
	opQueue     *opqueue.OpQueue     // Async operation queue for batched netlink
	sourceIndex *opqueue.SourceIndex // Source tracking for shared sets

	// v1.32.0: In-memory set element counters (huge set management)
	setCounters *stats.SetCounters // Per-set element counts (O(1) reads)
	bgWg        sync.WaitGroup     // Tracks background goroutines for clean shutdown

	// v1.236: a daemon set write asks for a debounced kernel recount (startCountRefresh)
	countRefresh chan struct{}

	// v1.13.12: Config reload tracking
	configHash   string       // SHA256 of loaded config files
	lastReloadTs time.Time    // When config was last loaded/reloaded
	reloadMu     sync.RWMutex // Protects config reload operations

	// IPC rate limiting
	connSem chan struct{} // Semaphore for limiting concurrent IPC connections

	// IPC metrics tracking
	activeConns   int64      // Current active connections (atomic)
	peakConns     int64      // Peak connections since reset (atomic)
	activeConnsMu sync.Mutex // Protects peak calculation

	// v1.33.0: Daemon start time for uptime calculation
	startedAt time.Time // Set when daemon starts

	// Signal handling for PID cleanup
	sigCh           chan os.Signal // Signal channel for shutdown
	startupComplete bool           // True when initialization is complete
	sigMu           sync.Mutex     // Protects startupComplete

	// Startup lifecycle observability: ONE canonical, concurrency-safe state that
	// records startup phases, gates the systemd READY=1 notification on mandatory
	// prerequisites, and is rendered by the journal, sd_notify STATUS=, and status
	// IPC. See daemon_startup_lifecycle.go.
	lifecycle *startupLifecycle

	// IPC accept-loop serving acknowledgment: closed by acceptSocketConnections
	// when the loop reaches its serving state, so startSocket can distinguish
	// "socket bound" from "socket actually accepting" without an unbounded wait.
	acceptReady     chan struct{}
	acceptReadyOnce sync.Once

	// v1.41.0: Ban correlation ID tracking (IP → banID for BAN→UNBAN linking)
	banIDMap sync.Map // key: string (IP), value: string (banID)

	// v1.236: the one runner of full/quick syncs (daemon_sync_coord.go), created on first use.
	syncCoordOnce sync.Once
	syncCoord     *syncCoordinator
}

// SocketRequest is the format for CLI→daemon requests
type SocketRequest struct {
	Method string         `json:"method"`
	Params map[string]any `json:"params"`
}

// SocketResponse is the format for daemon→CLI responses
type SocketResponse struct {
	Success bool   `json:"success"`
	Data    any    `json:"data,omitempty"`
	Error   string `json:"error,omitempty"`
}

// httpLifecycleState is the authoritative state of the optional HTTP API component.
//
// The HTTP API is optional BY DESIGN: when another service already owns the
// configured port, startHTTP deliberately continues and the daemon runs IPC-only.
// Before v1.229.2 that intent was carried only by "d.httpSrv == nil", which two
// consumers read wrongly — shutdown dereferenced it (nil panic, aborting the whole
// ordered shutdown), and startup asserted HTTP readiness regardless.
//
// The three states are mutually exclusive and answer three different questions, so
// a pair of booleans cannot express them: "is there a server", "may the daemon still
// become ready", and "was this a real failure". httpStateUnknown is retained as the
// ZERO VALUE deliberately — an incompletely initialised Daemon must never be
// indistinguishable from a valid degraded one.
type httpLifecycleState uint8

const (
	// httpStateUnknown is the zero value: startHTTP has not yet classified the
	// component. It is NOT a synonym for disabled and must never satisfy readiness.
	httpStateUnknown httpLifecycleState = iota
	// httpStateRunning — the listener was established and httpSrv is non-nil.
	httpStateRunning
	// httpStateDisabledByDesign — the port is owned by another service
	// (errors.Is(err, syscall.EADDRINUSE)). httpSrv stays nil, the daemon runs
	// IPC-only, and this participates in the DEGRADED readiness tier.
	httpStateDisabledByDesign
	// httpStateFailed — any other initialisation failure. This is a genuine fault
	// (bad bind address, insufficient privilege, unknown errno) and startHTTP
	// returns the error so startup fails loudly rather than reporting health.
	httpStateFailed
)

func (h httpLifecycleState) String() string {
	switch h {
	case httpStateRunning:
		return "running"
	case httpStateDisabledByDesign:
		return "disabled-by-design"
	case httpStateFailed:
		return "failed"
	default:
		return "unknown"
	}
}
